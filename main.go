package main

import (
	"bytes"
	"crypto/sha1"
	"embed"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"mime"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

//go:embed index.html desktop.html icon.png
var embeddedFiles embed.FS

const (
	ServerPort    = "25251"
	ServerPortInt = 25251
	AppVersion    = "2.1.0"
)

type VideoItem struct {
	ID           string  `json:"id"`
	Name         string  `json:"name"`
	RelPath      string  `json:"relPath"`
	Folder       string  `json:"folder"`
	FullPath     string  `json:"-"`
	SourceType   string  `json:"sourceType"`            // "local" or "rclone"
	SourceLabel  string  `json:"sourceLabel"`           // e.g. "本地" or rclone config name
	RcloneCfgID  string  `json:"rcloneCfgId,omitempty"` // present when sourceType == "rclone"
	RcloneRemote string  `json:"rcloneRemote,omitempty"`
	RclonePath   string  `json:"rclonePath,omitempty"`
	Ext          string  `json:"ext"`
	Size         int64   `json:"size"`
	ModTime      int64   `json:"modTime"`
	Watched      bool    `json:"watched"`
	Favorite     bool    `json:"favorite"`
	NeedsHLS     bool    `json:"needsHls"`
	Duration     float64 `json:"duration"`
}

type ServerState struct {
	mu                sync.RWMutex
	RootDirs          []string              `json:"rootDirs"`
	WatchedMap        map[string]bool       `json:"watched"`
	FavoriteMap       map[string]bool       `json:"favorites"`
	RcloneConfigs     []RcloneConfig        `json:"rcloneConfigs"`
	RcloneSources     []RcloneSource        `json:"rcloneSources"`
	RcloneAutoUpdate  bool                  `json:"rcloneAutoUpdate"`
	RcloneUpdateProxy string                `json:"rcloneUpdateProxy"`
	LastRcloneCheck   int64                 `json:"lastRcloneCheck"`
	LocalVideos       []*VideoItem          `json:"-"`
	Videos            []*VideoItem          `json:"-"`
	VideoByID         map[string]*VideoItem `json:"-"`
	StateFile         string                `json:"-"`
	ExePath           string                `json:"-"`
	ExeDir            string                `json:"-"`
	HasFFmpeg         bool                  `json:"hasFfmpeg"`
	HasRclone         bool                  `json:"hasRclone"`
}

var (
	state = &ServerState{
		WatchedMap:        make(map[string]bool),
		FavoriteMap:       make(map[string]bool),
		VideoByID:         make(map[string]*VideoItem),
		RcloneAutoUpdate:  true,
		RcloneUpdateProxy: "http://127.0.0.1:7890",
	}
	supportedExts = map[string]bool{
		".mp4": true, ".mov": true, ".m4v": true,
		".mkv": true, ".avi": true, ".wmv": true,
		".flv": true, ".webm": true, ".ts": true,
		".rmvb": true, ".mpg": true, ".mpeg": true, ".3gp": true,
	}
	nativeIOSExts = map[string]bool{
		".mp4": true, ".mov": true, ".m4v": true,
	}
)

func main() {
	runtime.LockOSThread()

	exePath, err := os.Executable()
	if err != nil {
		exePath, _ = filepath.Abs("TikTokLAN.exe")
	}
	exeDir := filepath.Dir(exePath)

	state.ExePath = exePath
	state.ExeDir = exeDir
	state.StateFile = filepath.Join(exeDir, "watched_state.json")
	state.HasFFmpeg = checkFFmpeg(exeDir)
	state.HasRclone, _ = checkDefaultRclone()

	loadWatchedState()
	if len(state.RootDirs) == 0 && len(state.RcloneSources) == 0 {
		state.RootDirs = []string{exeDir}
		saveWatchedState()
	}

	scanLocalVideos()
	go func() {
		if len(state.RcloneSources) > 0 {
			_ = scanRcloneSources()
		}
	}()

	go startHTTPServer()
	go startMDNSResponder(ServerPortInt)
	startRcloneAutoUpdateLoop()

	// Fast 3s watcher for local folders
	go func() {
		for range time.Tick(3 * time.Second) {
			scanLocalVideos()
		}
	}()

	// Gentle 15m background refresh for Rclone cloud drives (avoids cloud API rate limits)
	go func() {
		for range time.Tick(15 * time.Minute) {
			state.mu.RLock()
			hasCloud := len(state.RcloneSources) > 0
			state.mu.RUnlock()
			if hasCloud {
				_ = scanRcloneSources()
			}
		}
	}()

	runWin32TrayAndGUI()
}

func startHTTPServer() {
	mux := http.NewServeMux()
	mux.HandleFunc("/", handleIndex)
	mux.HandleFunc("/desktop", handleDesktopHTML)
	mux.HandleFunc("/manifest.json", handleManifest)
	mux.HandleFunc("/sw.js", handleServiceWorker)
	mux.HandleFunc("/icon.png", handleIcon)
	mux.HandleFunc("/api/info", handleServerInfo)
	mux.HandleFunc("/api/videos", handleGetVideos)
	mux.HandleFunc("/api/watched", handleMarkWatched)
	mux.HandleFunc("/api/favorite", handleMarkFavorite)
	mux.HandleFunc("/api/delete-watched", handleDeleteWatched)
	mux.HandleFunc("/api/delete-one", handleDeleteOne)
	mux.HandleFunc("/api/rescan", handleRescan)
	mux.HandleFunc("/api/dirs", handleDirs)
	mux.HandleFunc("/api/stream/", handleStream)
	mux.HandleFunc("/api/hls/", handleHLS)

	// Rclone cloud drive & auto-updater APIs
	mux.HandleFunc("/api/rclone/detect", handleRcloneDetect)
	mux.HandleFunc("/api/rclone/configs", handleRcloneConfigs)
	mux.HandleFunc("/api/rclone/remotes", handleRcloneRemotes)
	mux.HandleFunc("/api/rclone/browse", handleRcloneBrowse)
	mux.HandleFunc("/api/rclone/sources", handleRcloneSources)
	mux.HandleFunc("/api/rclone/rescan", handleRcloneRescan)
	mux.HandleFunc("/api/rclone/updater", handleRcloneUpdater)

	// Native desktop console helpers (loopback only)
	mux.HandleFunc("/api/desktop/pick-folder", handleDesktopPickFolder)
	mux.HandleFunc("/api/desktop/pick-file", handleDesktopPickFile)
	mux.HandleFunc("/api/desktop/autostart", handleDesktopAutoStart)
	mux.HandleFunc("/api/desktop/hide", handleDesktopHide)

	server := &http.Server{
		Addr:              "0.0.0.0:" + ServerPort,
		Handler:           corsMiddleware(mux),
		ReadHeaderTimeout: 10 * time.Second,
	}
	_ = server.ListenAndServe()
}

func checkFFmpeg(exeDir string) bool {
	pathEnv := os.Getenv("PATH")
	_ = os.Setenv("PATH", exeDir+string(os.PathListSeparator)+pathEnv)
	_, err1 := exec.LookPath("ffmpeg")
	_, err2 := exec.LookPath("ffprobe")
	return err1 == nil && err2 == nil
}

func corsMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Access-Control-Allow-Origin", "*")
		w.Header().Set("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
		w.Header().Set("Access-Control-Allow-Headers", "Content-Type, Range")
		if r.Method == http.MethodOptions {
			w.WriteHeader(http.StatusOK)
			return
		}
		next.ServeHTTP(w, r)
	})
}

func loadWatchedState() {
	state.mu.Lock()
	defer state.mu.Unlock()
	data, err := os.ReadFile(state.StateFile)
	if err != nil {
		return
	}
	var saved struct {
		RootDir           string          `json:"rootDir"`
		RootDirs          []string        `json:"rootDirs"`
		Watched           map[string]bool `json:"watched"`
		Favorites         map[string]bool `json:"favorites"`
		RcloneConfigs     []RcloneConfig  `json:"rcloneConfigs"`
		RcloneSources     []RcloneSource  `json:"rcloneSources"`
		RcloneAutoUpdate  *bool           `json:"rcloneAutoUpdate"`
		RcloneUpdateProxy *string         `json:"rcloneUpdateProxy"`
		LastRcloneCheck   int64           `json:"lastRcloneCheck"`
	}
	if err := json.Unmarshal(data, &saved); err == nil {
		if saved.Watched != nil {
			state.WatchedMap = saved.Watched
		}
		if saved.Favorites != nil {
			state.FavoriteMap = saved.Favorites
		}
		if saved.RcloneConfigs != nil {
			state.RcloneConfigs = saved.RcloneConfigs
		}
		if saved.RcloneSources != nil {
			state.RcloneSources = saved.RcloneSources
		}
		if saved.RcloneAutoUpdate != nil {
			state.RcloneAutoUpdate = *saved.RcloneAutoUpdate
		}
		if saved.RcloneUpdateProxy != nil {
			state.RcloneUpdateProxy = *saved.RcloneUpdateProxy
		}
		state.LastRcloneCheck = saved.LastRcloneCheck
		var dirs []string
		for _, d := range saved.RootDirs {
			d = filepath.Clean(strings.TrimSpace(d))
			if info, err := os.Stat(d); err == nil && info.IsDir() {
				dirs = appendUniqueDir(dirs, d)
			}
		}
		if len(dirs) == 0 && saved.RootDir != "" {
			if info, err := os.Stat(saved.RootDir); err == nil && info.IsDir() {
				dirs = appendUniqueDir(dirs, filepath.Clean(saved.RootDir))
			}
		}
		if len(dirs) > 0 {
			state.RootDirs = dirs
		}
	}
}

func appendUniqueDir(list []string, dir string) []string {
	for _, existing := range list {
		if strings.EqualFold(filepath.Clean(existing), filepath.Clean(dir)) {
			return list
		}
	}
	return append(list, filepath.Clean(dir))
}

func saveWatchedStateLocked() {
	payload := struct {
		RootDirs          []string        `json:"rootDirs"`
		Watched           map[string]bool `json:"watched"`
		Favorites         map[string]bool `json:"favorites"`
		RcloneConfigs     []RcloneConfig  `json:"rcloneConfigs,omitempty"`
		RcloneSources     []RcloneSource  `json:"rcloneSources,omitempty"`
		RcloneAutoUpdate  bool            `json:"rcloneAutoUpdate"`
		RcloneUpdateProxy string          `json:"rcloneUpdateProxy"`
		LastRcloneCheck   int64           `json:"lastRcloneCheck,omitempty"`
	}{
		RootDirs:          state.RootDirs,
		Watched:           state.WatchedMap,
		Favorites:         state.FavoriteMap,
		RcloneConfigs:     state.RcloneConfigs,
		RcloneSources:     state.RcloneSources,
		RcloneAutoUpdate:  state.RcloneAutoUpdate,
		RcloneUpdateProxy: state.RcloneUpdateProxy,
		LastRcloneCheck:   state.LastRcloneCheck,
	}
	data, err := json.MarshalIndent(payload, "", "  ")
	if err == nil {
		_ = os.WriteFile(state.StateFile, data, 0644)
	}
}

func saveWatchedState() {
	state.mu.Lock()
	defer state.mu.Unlock()
	saveWatchedStateLocked()
}

func makeID(fullPath string) string {
	h := sha1.Sum([]byte(strings.ToLower(filepath.Clean(fullPath))))
	return hex.EncodeToString(h[:10])
}

var scanMu sync.Mutex

func scanLocalVideos() {
	scanMu.Lock()
	defer scanMu.Unlock()

	state.mu.RLock()
	dirs := append([]string(nil), state.RootDirs...)
	state.mu.RUnlock()

	var list []*VideoItem
	seenFiles := make(map[string]bool)

	for _, rootDir := range dirs {
		folderBase := filepath.Base(rootDir)
		_ = filepath.WalkDir(rootDir, func(p string, d os.DirEntry, err error) error {
			if err != nil {
				return nil
			}
			if d.IsDir() {
				name := d.Name()
				if strings.HasPrefix(name, ".") || strings.EqualFold(name, "$RECYCLE.BIN") || strings.EqualFold(name, "System Volume Information") {
					if p != rootDir {
						return filepath.SkipDir
					}
				}
				return nil
			}
			ext := strings.ToLower(filepath.Ext(d.Name()))
			if !supportedExts[ext] {
				return nil
			}
			cleanPath := strings.ToLower(filepath.Clean(p))
			if seenFiles[cleanPath] {
				return nil
			}
			info, err := d.Info()
			if err != nil || info.Size() == 0 {
				return nil
			}
			seenFiles[cleanPath] = true
			rel, err := filepath.Rel(rootDir, p)
			if err != nil {
				rel = d.Name()
			}
			id := makeID(p)

			state.mu.RLock()
			watched := state.WatchedMap[id]
			favorite := state.FavoriteMap[id]
			var oldDur float64
			if oldV, ok := state.VideoByID[id]; ok {
				oldDur = oldV.Duration
			}
			state.mu.RUnlock()

			v := &VideoItem{
				ID:          id,
				Name:        d.Name(),
				RelPath:     filepath.ToSlash(rel),
				Folder:      folderBase,
				FullPath:    p,
				SourceType:  "local",
				SourceLabel: "本地",
				Ext:         ext,
				Size:        info.Size(),
				ModTime:     info.ModTime().Unix(),
				Watched:     watched,
				Favorite:    favorite,
				NeedsHLS:    !nativeIOSExts[ext],
				Duration:    oldDur,
			}
			list = append(list, v)
			return nil
		})
	}

	state.mu.Lock()
	state.LocalVideos = list
	state.mu.Unlock()

	rebuildMergedVideos()
}

// rebuildMergedVideos combines LocalVideos + cached Rclone cloudVideos into state.Videos & VideoByID.
func rebuildMergedVideos() {
	rcloneMgr.scanMu.Lock()
	cloud := append([]*VideoItem(nil), rcloneMgr.cloudVideos...)
	rcloneMgr.scanMu.Unlock()

	state.mu.Lock()
	merged := make([]*VideoItem, 0, len(state.LocalVideos)+len(cloud))
	byID := make(map[string]*VideoItem, len(state.LocalVideos)+len(cloud))

	for _, v := range state.LocalVideos {
		v.Watched = state.WatchedMap[v.ID]
		v.Favorite = state.FavoriteMap[v.ID]
		merged = append(merged, v)
		byID[v.ID] = v
	}
	for _, v := range cloud {
		if _, dup := byID[v.ID]; dup {
			continue
		}
		v.Watched = state.WatchedMap[v.ID]
		v.Favorite = state.FavoriteMap[v.ID]
		merged = append(merged, v)
		byID[v.ID] = v
	}

	sort.Slice(merged, func(i, j int) bool {
		return merged[i].ModTime > merged[j].ModTime
	})

	state.Videos = merged
	state.VideoByID = byID
	state.mu.Unlock()

	updateGUIStatus()
}

func handleDesktopHTML(w http.ResponseWriter, r *http.Request) {
	data, err := embeddedFiles.ReadFile("desktop.html")
	if err != nil {
		http.Error(w, "Missing desktop.html", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-cache")
	_, _ = w.Write(data)
}

func handleIndex(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/" {
		http.NotFound(w, r)
		return
	}
	data, err := embeddedFiles.ReadFile("index.html")
	if err != nil {
		http.Error(w, "Missing index.html", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-cache")
	_, _ = w.Write(data)
}

func handleManifest(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/manifest+json; charset=utf-8")
	manifest := `{
  "name": "SpatialPlay · iOS 27",
  "short_name": "SpatialPlay",
  "start_url": "/",
  "display": "standalone",
  "background_color": "#000000",
  "theme_color": "#000000",
  "orientation": "any",
  "icons": [
    {
      "src": "/icon.png",
      "sizes": "192x192",
      "type": "image/png"
    },
    {
      "src": "/icon.png",
      "sizes": "512x512",
      "type": "image/png"
    }
  ]
}`
	_, _ = w.Write([]byte(manifest))
}

func handleServiceWorker(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/javascript; charset=utf-8")
	sw := `self.addEventListener('install', e => self.skipWaiting());
self.addEventListener('activate', e => e.waitUntil(self.clients.claim()));
self.addEventListener('fetch', e => {});`
	_, _ = w.Write([]byte(sw))
}

func handleIcon(w http.ResponseWriter, r *http.Request) {
	if data, err := embeddedFiles.ReadFile("icon.png"); err == nil {
		w.Header().Set("Content-Type", "image/png")
		w.Header().Set("Cache-Control", "public, max-age=86400")
		_, _ = w.Write(data)
		return
	}
	for _, name := range []string{"icon.png", "icon.ico"} {
		p := filepath.Join(state.ExeDir, name)
		if data, err := os.ReadFile(p); err == nil {
			if strings.HasSuffix(name, ".png") {
				w.Header().Set("Content-Type", "image/png")
			} else {
				w.Header().Set("Content-Type", "image/x-icon")
			}
			_, _ = w.Write(data)
			return
		}
	}
	w.WriteHeader(http.StatusNotFound)
}

func handleServerInfo(w http.ResponseWriter, r *http.Request) {
	host, _ := os.Hostname()
	state.mu.RLock()
	total := len(state.Videos)
	localCnt := len(state.LocalVideos)
	hasFF := state.HasFFmpeg
	hasRC := state.HasRclone
	cfgCnt := len(state.RcloneConfigs)
	srcCnt := len(state.RcloneSources)
	state.mu.RUnlock()

	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	_ = json.NewEncoder(w).Encode(map[string]interface{}{
		"name":          host,
		"app":           "TikTokLAN",
		"version":       AppVersion,
		"ip":            getPrimaryLANIP(),
		"port":          ServerPortInt,
		"totalVideos":   total,
		"localVideos":   localCnt,
		"cloudVideos":   total - localCnt,
		"hasFfmpeg":     hasFF,
		"hasRclone":     hasRC,
		"rcloneConfigs": cfgCnt,
		"rcloneSources": srcCnt,
	})
}

func handleGetVideos(w http.ResponseWriter, r *http.Request) {
	if r.URL.Query().Get("quick") != "1" {
		scanLocalVideos()
	}
	state.mu.RLock()
	defer state.mu.RUnlock()

	rcloneMgr.scanMu.Lock()
	cloudScanning := rcloneMgr.scanning
	rcloneMgr.scanMu.Unlock()

	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store, no-cache, must-revalidate, max-age=0")
	w.Header().Set("Pragma", "no-cache")

	rootDirs := state.RootDirs
	if rootDirs == nil {
		rootDirs = []string{}
	}
	rcCfgs := state.RcloneConfigs
	if rcCfgs == nil {
		rcCfgs = []RcloneConfig{}
	}
	rcSrcs := state.RcloneSources
	if rcSrcs == nil {
		rcSrcs = []RcloneSource{}
	}
	videos := state.Videos
	if videos == nil {
		videos = []*VideoItem{}
	}
	_ = json.NewEncoder(w).Encode(map[string]interface{}{
		"rootDirs":      rootDirs,
		"hasFfmpeg":     state.HasFFmpeg,
		"hasRclone":     state.HasRclone,
		"cloudScanning": cloudScanning,
		"rcloneConfigs": rcCfgs,
		"rcloneSources": rcSrcs,
		"videos":        videos,
	})
}

func handleMarkWatched(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "Method not allowed", http.StatusMethodNotAllowed)
		return
	}
	var req struct {
		ID      string `json:"id"`
		Watched bool   `json:"watched"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}

	state.mu.Lock()
	if req.Watched {
		state.WatchedMap[req.ID] = true
	} else {
		delete(state.WatchedMap, req.ID)
	}
	if v, ok := state.VideoByID[req.ID]; ok {
		v.Watched = req.Watched
	}
	saveWatchedStateLocked()
	state.mu.Unlock()

	updateGUIStatus()
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]interface{}{"ok": true})
}

func handleMarkFavorite(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "Method not allowed", http.StatusMethodNotAllowed)
		return
	}
	var req struct {
		ID       string `json:"id"`
		Favorite bool   `json:"favorite"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	state.mu.Lock()
	if req.Favorite {
		state.FavoriteMap[req.ID] = true
	} else {
		delete(state.FavoriteMap, req.ID)
	}
	if v, ok := state.VideoByID[req.ID]; ok {
		v.Favorite = req.Favorite
	}
	saveWatchedStateLocked()
	state.mu.Unlock()

	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]interface{}{"ok": true})
}

func removeFileWithRetry(p string) error {
	var lastErr error
	for i := 0; i < 6; i++ {
		err := os.Remove(p)
		if err == nil || os.IsNotExist(err) {
			return nil
		}
		lastErr = err
		time.Sleep(120 * time.Millisecond)
	}
	return lastErr
}

func deleteVideoItem(v *VideoItem) error {
	if v.SourceType == "rclone" {
		return deleteRcloneVideo(v)
	}
	return removeFileWithRetry(v.FullPath)
}

func handleDeleteWatched(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "Method not allowed", http.StatusMethodNotAllowed)
		return
	}

	state.mu.RLock()
	var toDelete []*VideoItem
	for _, v := range state.Videos {
		if v.Watched && !v.Favorite {
			toDelete = append(toDelete, v)
		}
	}
	state.mu.RUnlock()

	deletedCount := 0
	var freedBytes int64
	var failedFiles []string

	for _, v := range toDelete {
		if err := deleteVideoItem(v); err == nil {
			deletedCount++
			freedBytes += v.Size
			state.mu.Lock()
			delete(state.WatchedMap, v.ID)
			state.mu.Unlock()
		} else {
			failedFiles = append(failedFiles, fmt.Sprintf("%s (%v)", v.Name, err))
		}
	}

	saveWatchedState()
	scanLocalVideos()

	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	_ = json.NewEncoder(w).Encode(map[string]interface{}{
		"ok":           true,
		"deletedCount": deletedCount,
		"freedBytes":   freedBytes,
		"failedFiles":  failedFiles,
	})
}

func handleDeleteOne(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "Method not allowed", http.StatusMethodNotAllowed)
		return
	}
	var req struct {
		ID string `json:"id"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}

	state.mu.RLock()
	v, ok := state.VideoByID[req.ID]
	state.mu.RUnlock()
	if !ok {
		http.Error(w, "Not found", http.StatusNotFound)
		return
	}

	if err := deleteVideoItem(v); err != nil {
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		_ = json.NewEncoder(w).Encode(map[string]interface{}{
			"ok":    false,
			"error": err.Error(),
		})
		return
	}

	state.mu.Lock()
	delete(state.WatchedMap, req.ID)
	delete(state.FavoriteMap, req.ID)
	saveWatchedStateLocked()
	state.mu.Unlock()

	scanLocalVideos()

	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	_ = json.NewEncoder(w).Encode(map[string]interface{}{"ok": true})
}

func handleRescan(w http.ResponseWriter, r *http.Request) {
	scanLocalVideos()
	if r.URL.Query().Get("cloud") != "0" {
		_ = scanRcloneSources()
	}
	handleGetVideos(w, r)
}

func handleDirs(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "Method not allowed", http.StatusMethodNotAllowed)
		return
	}
	var req struct {
		Action string `json:"action"`
		Dir    string `json:"dir"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	cleanDir := filepath.Clean(strings.TrimSpace(req.Dir))

	if req.Action == "add" {
		info, err := os.Stat(cleanDir)
		if err != nil || !info.IsDir() {
			w.Header().Set("Content-Type", "application/json; charset=utf-8")
			_ = json.NewEncoder(w).Encode(map[string]interface{}{
				"ok":    false,
				"error": "文件夹路径不存在或无法访问",
			})
			return
		}
		state.mu.Lock()
		state.RootDirs = appendUniqueDir(state.RootDirs, cleanDir)
		saveWatchedStateLocked()
		state.mu.Unlock()
	} else if req.Action == "remove" {
		state.mu.Lock()
		var next []string
		for _, d := range state.RootDirs {
			if !strings.EqualFold(filepath.Clean(d), cleanDir) {
				next = append(next, d)
			}
		}
		state.RootDirs = next
		saveWatchedStateLocked()
		state.mu.Unlock()
	}

	scanLocalVideos()
	refreshGUIDirList()

	state.mu.RLock()
	dirs := state.RootDirs
	state.mu.RUnlock()

	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	_ = json.NewEncoder(w).Encode(map[string]interface{}{
		"ok":       true,
		"rootDirs": dirs,
	})
}

func detectVideoContentType(ext string) string {
	contentType := mime.TypeByExtension(ext)
	if contentType != "" {
		return contentType
	}
	switch strings.ToLower(ext) {
	case ".mp4", ".m4v":
		return "video/mp4"
	case ".mov":
		return "video/quicktime"
	case ".mkv":
		return "video/x-matroska"
	case ".webm":
		return "video/webm"
	case ".ts":
		return "video/mp2t"
	case ".flv":
		return "video/x-flv"
	case ".avi":
		return "video/x-msvideo"
	default:
		return "application/octet-stream"
	}
}

func handleStream(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimPrefix(r.URL.Path, "/api/stream/")
	state.mu.RLock()
	v, ok := state.VideoByID[id]
	state.mu.RUnlock()

	if !ok {
		http.NotFound(w, r)
		return
	}

	if v.SourceType == "rclone" {
		serveRcloneStream(w, r, v)
		return
	}

	f, err := os.Open(v.FullPath)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	defer f.Close()

	info, err := f.Stat()
	if err != nil {
		http.Error(w, "Stat error", http.StatusInternalServerError)
		return
	}

	w.Header().Set("Content-Type", detectVideoContentType(v.Ext))
	w.Header().Set("Accept-Ranges", "bytes")
	w.Header().Set("Cache-Control", "no-store")

	http.ServeContent(w, r, v.Name, info.ModTime(), f)
}

type videoMeta struct {
	Duration float64
	Codec    string
	PixFmt   string
}

type segCacheStore struct {
	mu      sync.Mutex
	items   map[string][]byte
	order   []string
	curSize int64
	maxSize int64
}

var (
	hwOnce    sync.Once
	hwEncoder = "libx264"
	metaMu    sync.Mutex
	metaCache = make(map[string]videoMeta)
	segCache  = &segCacheStore{
		items:   make(map[string][]byte),
		maxSize: 64 * 1024 * 1024,
	}
)

func (c *segCacheStore) get(k string) ([]byte, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	b, ok := c.items[k]
	return b, ok
}

func (c *segCacheStore) put(k string, b []byte) {
	if len(b) == 0 || int64(len(b)) > c.maxSize/2 {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if _, exists := c.items[k]; exists {
		return
	}
	for c.curSize+int64(len(b)) > c.maxSize && len(c.order) > 0 {
		oldest := c.order[0]
		c.order = c.order[1:]
		if oldData, ok := c.items[oldest]; ok {
			c.curSize -= int64(len(oldData))
			delete(c.items, oldest)
		}
	}
	c.items[k] = b
	c.order = append(c.order, k)
	c.curSize += int64(len(b))
}

func hideCmdWindow(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
}

func getBestEncoder() string {
	hwOnce.Do(func() {
		candidates := []string{"h264_nvenc", "h264_qsv", "h264_amf"}
		for _, enc := range candidates {
			cmd := exec.Command("ffmpeg",
				"-hide_banner", "-loglevel", "error",
				"-f", "lavfi", "-i", "color=c=black:s=256x256:d=0.1",
				"-vframes", "1", "-c:v", enc, "-f", "null", "-",
			)
			hideCmdWindow(cmd)
			if err := cmd.Run(); err == nil {
				hwEncoder = enc
				return
			}
		}
		hwEncoder = "libx264"
	})
	return hwEncoder
}

func getVideoInputSpec(v *VideoItem) (string, error) {
	if v.SourceType == "rclone" {
		return getRcloneInternalURL(v)
	}
	return v.FullPath, nil
}

func probeVideoMeta(v *VideoItem) videoMeta {
	metaMu.Lock()
	if m, ok := metaCache[v.ID]; ok && m.Duration > 0 {
		metaMu.Unlock()
		return m
	}
	metaMu.Unlock()

	inputSpec, err := getVideoInputSpec(v)
	if err != nil {
		return videoMeta{Duration: 60.0}
	}

	cmd := exec.Command("ffprobe",
		"-v", "error",
		"-select_streams", "v:0",
		"-show_entries", "stream=codec_name,pix_fmt",
		"-show_entries", "format=duration",
		"-of", "json",
		inputSpec,
	)
	hideCmdWindow(cmd)
	out, err := cmd.Output()

	meta := videoMeta{Duration: 60.0}
	if err == nil {
		var parsed struct {
			Streams []struct {
				CodecName string `json:"codec_name"`
				PixFmt    string `json:"pix_fmt"`
			} `json:"streams"`
			Format struct {
				Duration string `json:"duration"`
			} `json:"format"`
		}
		if json.Unmarshal(out, &parsed) == nil {
			if d, err := strconv.ParseFloat(strings.TrimSpace(parsed.Format.Duration), 64); err == nil && d > 0 {
				meta.Duration = d
			}
			if len(parsed.Streams) > 0 {
				meta.Codec = strings.ToLower(parsed.Streams[0].CodecName)
				meta.PixFmt = strings.ToLower(parsed.Streams[0].PixFmt)
			}
		}
	}

	metaMu.Lock()
	metaCache[v.ID] = meta
	metaMu.Unlock()

	state.mu.Lock()
	v.Duration = meta.Duration
	state.mu.Unlock()
	return meta
}

func buildFFmpegArgs(inputSpec string, startTime, segLen float64, encoder string, copyVideo bool) []string {
	base := []string{
		"-hide_banner", "-loglevel", "error",
		"-ss", fmt.Sprintf("%.3f", startTime),
		"-i", inputSpec,
		"-t", fmt.Sprintf("%.3f", segLen),
		"-output_ts_offset", fmt.Sprintf("%.3f", startTime),
	}

	if copyVideo {
		return append(base,
			"-c:v", "copy", "-bsf:v", "h264_mp4toannexb",
			"-c:a", "aac", "-ac", "2", "-ar", "44100", "-b:a", "128k",
			"-f", "mpegts", "pipe:1",
		)
	}

	switch encoder {
	case "h264_nvenc":
		return append(base,
			"-vf", "scale=-2:'min(1080,ih)',format=nv12",
			"-c:v", "h264_nvenc", "-preset", "fast", "-cq", "24",
			"-b:v", "4M", "-maxrate", "6M", "-bufsize", "8M", "-g", "30",
			"-c:a", "aac", "-ac", "2", "-ar", "44100", "-b:a", "128k",
			"-f", "mpegts", "pipe:1",
		)
	case "h264_qsv":
		return append(base,
			"-vf", "scale=-2:'min(1080,ih)',format=nv12",
			"-c:v", "h264_qsv", "-preset", "veryfast", "-global_quality", "24",
			"-b:v", "4M", "-maxrate", "6M", "-g", "30",
			"-c:a", "aac", "-ac", "2", "-ar", "44100", "-b:a", "128k",
			"-f", "mpegts", "pipe:1",
		)
	case "h264_amf":
		return append(base,
			"-vf", "scale=-2:'min(1080,ih)',format=nv12",
			"-c:v", "h264_amf", "-quality", "speed",
			"-b:v", "4M", "-maxrate", "6M", "-g", "30",
			"-c:a", "aac", "-ac", "2", "-ar", "44100", "-b:a", "128k",
			"-f", "mpegts", "pipe:1",
		)
	default:
		return append(base,
			"-vf", "scale=-2:'min(1080,ih)',format=yuv420p",
			"-c:v", "libx264", "-preset", "ultrafast", "-tune", "zerolatency",
			"-crf", "24", "-maxrate", "5M", "-bufsize", "8M", "-g", "30", "-sc_threshold", "0",
			"-c:a", "aac", "-ac", "2", "-ar", "44100", "-b:a", "128k",
			"-f", "mpegts", "pipe:1",
		)
	}
}

func handleHLS(w http.ResponseWriter, r *http.Request) {
	trimmed := strings.TrimPrefix(r.URL.Path, "/api/hls/")
	parts := strings.Split(trimmed, "/")
	if len(parts) != 2 {
		http.NotFound(w, r)
		return
	}
	id, fileReq := parts[0], parts[1]
	mode := r.URL.Query().Get("mode")

	state.mu.RLock()
	v, ok := state.VideoByID[id]
	hasFF := state.HasFFmpeg
	state.mu.RUnlock()

	if !ok {
		http.NotFound(w, r)
		return
	}
	if !hasFF {
		http.Error(w, "FFmpeg not found on server", http.StatusServiceUnavailable)
		return
	}

	const segLen = 4.0

	if fileReq == "index.m3u8" {
		meta := probeVideoMeta(v)
		dur := meta.Duration
		w.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
		w.Header().Set("Cache-Control", "no-cache")

		q := ""
		if mode != "" {
			q = "?mode=" + mode
		}

		var sb strings.Builder
		sb.WriteString("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:4\n#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n")

		segIndex := 0
		for t := 0.0; t < dur; t += segLen {
			rem := dur - t
			curLen := segLen
			if rem < segLen {
				curLen = rem
			}
			sb.WriteString(fmt.Sprintf("#EXTINF:%.3f,\n/api/hls/%s/seg_%d.ts%s\n", curLen, id, segIndex, q))
			segIndex++
		}
		sb.WriteString("#EXT-X-ENDLIST\n")
		_, _ = w.Write([]byte(sb.String()))
		return
	}

	if strings.HasPrefix(fileReq, "seg_") && strings.HasSuffix(fileReq, ".ts") {
		numStr := strings.TrimSuffix(strings.TrimPrefix(fileReq, "seg_"), ".ts")
		segIdx, err := strconv.Atoi(numStr)
		if err != nil || segIdx < 0 {
			httpBadRequest(w, r)
			return
		}

		cacheKey := fmt.Sprintf("%s_%d_%s", id, segIdx, mode)
		w.Header().Set("Content-Type", "video/MP2T")
		w.Header().Set("Cache-Control", "public, max-age=3600")

		if cached, hit := segCache.get(cacheKey); hit {
			_, _ = w.Write(cached)
			return
		}

		inputSpec, err := getVideoInputSpec(v)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}

		startTime := float64(segIdx) * segLen
		meta := probeVideoMeta(v)
		enc := getBestEncoder()

		canCopy := (mode != "transcode") && (enc == "libx264") && (meta.Codec == "h264") && (meta.PixFmt == "yuv420p" || meta.PixFmt == "")

		var buf bytes.Buffer
		cmd := exec.CommandContext(r.Context(), "ffmpeg", buildFFmpegArgs(inputSpec, startTime, segLen, enc, canCopy)...)
		hideCmdWindow(cmd)
		cmd.Stdout = &buf
		err = cmd.Run()

		if (err != nil || buf.Len() == 0) && r.Context().Err() == nil && (enc != "libx264" || canCopy) {
			buf.Reset()
			fbCmd := exec.CommandContext(r.Context(), "ffmpeg", buildFFmpegArgs(inputSpec, startTime, segLen, "libx264", false)...)
			hideCmdWindow(fbCmd)
			fbCmd.Stdout = &buf
			_ = fbCmd.Run()
		}

		if buf.Len() > 0 {
			data := buf.Bytes()
			segCache.put(cacheKey, data)
			_, _ = w.Write(data)
		}
		return
	}

	http.NotFound(w, r)
}

func httpBadRequest(w http.ResponseWriter, r *http.Request) {
	http.Error(w, "Bad request", http.StatusBadRequest)
}

func getPrimaryLANIP() string {
	ifaces := getActiveLANInterfaces()
	bestScore := -9999
	bestIP := ""
	for _, info := range ifaces {
		if info.score > bestScore {
			bestScore = info.score
			bestIP = info.ip.String()
		}
	}
	if bestIP != "" {
		return bestIP
	}
	return "127.0.0.1"
}
