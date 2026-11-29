package main

import (
	"bufio"
	"context"
	"crypto/sha1"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

// RcloneConfig represents one rclone.conf file with its optional custom rclone.exe and dedicated proxy.
type RcloneConfig struct {
	ID         string `json:"id"`
	Name       string `json:"name"`
	RcloneExe  string `json:"rcloneExe"`  // Optional; empty falls back to default rclone in PATH/exeDir
	ConfigPath string `json:"configPath"` // Full path to rclone.conf
	Proxy      string `json:"proxy"`      // Per-config proxy, e.g. "http://127.0.0.1:7890", "socks5://127.0.0.1:7890", or "" (direct)
	Enabled    bool   `json:"enabled"`
}

// RcloneSource represents a selected directory inside a remote defined by an RcloneConfig.
type RcloneSource struct {
	ID         string `json:"id"`
	ConfigID   string `json:"configId"`
	Remote     string `json:"remote"`     // Remote name without trailing ":"
	RemotePath string `json:"remotePath"` // Subdirectory inside remote, e.g. "Videos/Short" (empty = remote root)
	Label      string `json:"label"`      // Friendly display label
	Enabled    bool   `json:"enabled"`
}

type RcloneRemoteInfo struct {
	Name string `json:"name"`
	Type string `json:"type"`
}

type RcloneBrowseEntry struct {
	Name  string `json:"name"`
	Path  string `json:"path"`
	IsDir bool   `json:"isDir"`
	Size  int64  `json:"size"`
}

type rcloneServeInstance struct {
	key        string
	configID   string
	remote     string
	rcloneExe  string
	configPath string
	proxy      string
	port       int
	cmd        *exec.Cmd
	startedAt  time.Time
}

type rcloneManager struct {
	mu           sync.Mutex
	scanMu       sync.Mutex
	servers      map[string]*rcloneServeInstance
	cloudVideos  []*VideoItem
	scanning     bool
	lastScanTime time.Time
	lastScanErr  string
	directClient *http.Client
}

var rcloneMgr = &rcloneManager{
	servers: make(map[string]*rcloneServeInstance),
	directClient: &http.Client{
		// Explicitly disable proxy for loopback calls to internal `rclone serve http`
		Transport: &http.Transport{
			Proxy:                 nil,
			DialContext:           (&net.Dialer{Timeout: 10 * time.Second, KeepAlive: 30 * time.Second}).DialContext,
			MaxIdleConns:          64,
			MaxIdleConnsPerHost:   32,
			IdleConnTimeout:       90 * time.Second,
			ResponseHeaderTimeout: 30 * time.Second,
		},
	},
}

func makeShortID(seed string) string {
	h := sha1.Sum([]byte(seed))
	return hex.EncodeToString(h[:6])
}

// resolveRcloneExe returns the executable path for a config:
// 1) Explicit custom path, 2) Managed auto-updated bin\rclone.exe, 3) System PATH / exeDir.
func resolveRcloneExe(customExe string) (string, error) {
	customExe = strings.TrimSpace(customExe)
	if customExe != "" {
		if info, err := os.Stat(customExe); err == nil && !info.IsDir() {
			return customExe, nil
		}
		if p, err := exec.LookPath(customExe); err == nil {
			return p, nil
		}
		return "", fmt.Errorf("指定的 rclone.exe 不存在: %s", customExe)
	}
	managed := getManagedRclonePath()
	if info, err := os.Stat(managed); err == nil && !info.IsDir() {
		return managed, nil
	}
	localCandidate := filepath.Join(state.ExeDir, "rclone.exe")
	if info, err := os.Stat(localCandidate); err == nil && !info.IsDir() {
		return localCandidate, nil
	}
	if p, err := exec.LookPath("rclone"); err == nil {
		return p, nil
	}
	return "", errors.New("未找到 rclone.exe，请在「系统与更新」中点击自动下载")
}

func checkDefaultRclone() (bool, string) {
	p, err := resolveRcloneExe("")
	if err != nil {
		return false, ""
	}
	return true, p
}

// buildRcloneEnv strips inherited proxy variables and injects ONLY the config's dedicated proxy.
func buildRcloneEnv(proxy string) []string {
	proxy = strings.TrimSpace(proxy)
	env := make([]string, 0, len(os.Environ())+7)
	for _, kv := range os.Environ() {
		upper := strings.ToUpper(kv)
		if strings.HasPrefix(upper, "HTTP_PROXY=") ||
			strings.HasPrefix(upper, "HTTPS_PROXY=") ||
			strings.HasPrefix(upper, "ALL_PROXY=") ||
			strings.HasPrefix(upper, "NO_PROXY=") {
			continue
		}
		env = append(env, kv)
	}
	if proxy != "" {
		env = append(env,
			"HTTP_PROXY="+proxy,
			"HTTPS_PROXY="+proxy,
			"ALL_PROXY="+proxy,
			"http_proxy="+proxy,
			"https_proxy="+proxy,
			"all_proxy="+proxy,
			"NO_PROXY=127.0.0.1,localhost",
			"no_proxy=127.0.0.1,localhost",
		)
	}
	return env
}

func runRcloneCmd(ctx context.Context, cfg RcloneConfig, args ...string) ([]byte, error) {
	exe, err := resolveRcloneExe(cfg.RcloneExe)
	if err != nil {
		return nil, err
	}
	if strings.TrimSpace(cfg.ConfigPath) == "" {
		return nil, errors.New("未指定 rclone 配置文件路径")
	}
	fullArgs := append([]string{"--config", cfg.ConfigPath}, args...)
	cmd := exec.CommandContext(ctx, exe, fullArgs...)
	hideCmdWindow(cmd)
	cmd.Env = buildRcloneEnv(cfg.Proxy)
	out, err := cmd.CombinedOutput()
	if err != nil {
		msg := strings.TrimSpace(string(out))
		if msg == "" {
			msg = err.Error()
		}
		if len(msg) > 260 {
			msg = msg[:260] + "..."
		}
		return out, errors.New(msg)
	}
	return out, nil
}

// parseRcloneConfRemotes parses [remote] sections and their `type = ...` directly from rclone.conf,
// falling back to `rclone listremotes` if needed (e.g., encrypted/non-standard config).
func parseRcloneConfRemotes(cfg RcloneConfig) ([]RcloneRemoteInfo, error) {
	var remotes []RcloneRemoteInfo
	if f, err := os.Open(cfg.ConfigPath); err == nil {
		defer f.Close()
		scanner := bufio.NewScanner(f)
		var cur *RcloneRemoteInfo
		for scanner.Scan() {
			line := strings.TrimSpace(scanner.Text())
			if line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, ";") {
				continue
			}
			if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
				name := strings.TrimSpace(line[1 : len(line)-1])
				if name != "" {
					remotes = append(remotes, RcloneRemoteInfo{Name: name})
					cur = &remotes[len(remotes)-1]
				}
				continue
			}
			if cur != nil && cur.Type == "" {
				if idx := strings.IndexByte(line, '='); idx > 0 {
					k := strings.TrimSpace(strings.ToLower(line[:idx]))
					v := strings.TrimSpace(line[idx+1:])
					if k == "type" {
						cur.Type = v
					}
				}
			}
		}
	}
	if len(remotes) > 0 {
		return remotes, nil
	}

	// Fallback to `rclone listremotes`
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()
	out, err := runRcloneCmd(ctx, cfg, "listremotes")
	if err != nil {
		return nil, err
	}
	for _, line := range strings.Split(string(out), "\n") {
		name := strings.TrimSuffix(strings.TrimSpace(line), ":")
		if name != "" {
			remotes = append(remotes, RcloneRemoteInfo{Name: name})
		}
	}
	return remotes, nil
}

func formatRemoteTarget(remote, remotePath string) string {
	remote = strings.TrimSuffix(strings.TrimSpace(remote), ":")
	remotePath = strings.Trim(strings.ReplaceAll(strings.TrimSpace(remotePath), "\\", "/"), "/")
	if remotePath == "" {
		return remote + ":"
	}
	return remote + ":" + remotePath
}

type rcloneLSItem struct {
	Path    string `json:"Path"`
	Name    string `json:"Name"`
	Size    int64  `json:"Size"`
	ModTime string `json:"ModTime"`
	IsDir   bool   `json:"IsDir"`
}

func browseRcloneDir(ctx context.Context, cfg RcloneConfig, remote, remotePath string) ([]RcloneBrowseEntry, error) {
	target := formatRemoteTarget(remote, remotePath)
	out, err := runRcloneCmd(ctx, cfg, "lsjson", "--dirs-only", "--no-modtime", "--no-mimetype", target)
	if err != nil {
		return nil, err
	}
	var raw []rcloneLSItem
	if err := json.Unmarshal(out, &raw); err != nil {
		return nil, fmt.Errorf("解析网盘目录失败: %w", err)
	}
	base := strings.Trim(strings.ReplaceAll(strings.TrimSpace(remotePath), "\\", "/"), "/")
	entries := make([]RcloneBrowseEntry, 0, len(raw))
	for _, item := range raw {
		if !item.IsDir {
			continue
		}
		full := item.Name
		if base != "" {
			full = base + "/" + item.Name
		}
		entries = append(entries, RcloneBrowseEntry{
			Name:  item.Name,
			Path:  full,
			IsDir: true,
		})
	}
	sort.Slice(entries, func(i, j int) bool {
		return strings.ToLower(entries[i].Name) < strings.ToLower(entries[j].Name)
	})
	return entries, nil
}

func getRcloneConfigByID(id string) (RcloneConfig, bool) {
	state.mu.RLock()
	defer state.mu.RUnlock()
	for _, c := range state.RcloneConfigs {
		if c.ID == id {
			return c, true
		}
	}
	return RcloneConfig{}, false
}

// scanRcloneSources scans all enabled RcloneSources in background or on demand and merges into state.
func scanRcloneSources() error {
	rcloneMgr.scanMu.Lock()
	rcloneMgr.scanning = true
	rcloneMgr.scanMu.Unlock()

	defer func() {
		rcloneMgr.scanMu.Lock()
		rcloneMgr.scanning = false
		rcloneMgr.lastScanTime = time.Now()
		rcloneMgr.scanMu.Unlock()
	}()

	state.mu.RLock()
	cfgMap := make(map[string]RcloneConfig, len(state.RcloneConfigs))
	for _, c := range state.RcloneConfigs {
		if c.Enabled {
			cfgMap[c.ID] = c
		}
	}
	sources := append([]RcloneSource(nil), state.RcloneSources...)
	state.mu.RUnlock()

	var collected []*VideoItem
	seen := make(map[string]bool)
	var firstErr string

	for _, src := range sources {
		if !src.Enabled {
			continue
		}
		cfg, ok := cfgMap[src.ConfigID]
		if !ok {
			continue
		}
		ctx, cancel := context.WithTimeout(context.Background(), 90*time.Second)
		target := formatRemoteTarget(src.Remote, src.RemotePath)
		out, err := runRcloneCmd(ctx, cfg, "lsjson", "-R", "--files-only", "--fast-list", "--no-mimetype", target)
		cancel()
		if err != nil {
			if firstErr == "" {
				firstErr = fmt.Sprintf("%s: %v", src.Label, err)
			}
			continue
		}
		var items []rcloneLSItem
		if err := json.Unmarshal(out, &items); err != nil {
			if firstErr == "" {
				firstErr = fmt.Sprintf("%s: %v", src.Label, err)
			}
			continue
		}

		basePath := strings.Trim(strings.ReplaceAll(strings.TrimSpace(src.RemotePath), "\\", "/"), "/")
		folderLabel := strings.TrimSpace(src.Label)
		if folderLabel == "" {
			if basePath == "" {
				folderLabel = src.Remote
			} else {
				folderLabel = src.Remote + ":" + path.Base(basePath)
			}
		}
		sourceLabel := cfg.Name
		if sourceLabel == "" {
			sourceLabel = src.Remote
		}

		for _, it := range items {
			if it.IsDir || it.Size <= 0 {
				continue
			}
			ext := strings.ToLower(path.Ext(it.Name))
			if !supportedExts[ext] {
				continue
			}
			relPath := strings.TrimLeft(strings.ReplaceAll(it.Path, "\\", "/"), "/")
			fullRemotePath := relPath
			if basePath != "" {
				fullRemotePath = basePath + "/" + relPath
			}
			dedupKey := strings.ToLower(cfg.ID + "|" + src.Remote + "|" + fullRemotePath)
			if seen[dedupKey] {
				continue
			}
			seen[dedupKey] = true

			id := makeID("rclone://" + cfg.ID + "/" + src.Remote + "/" + fullRemotePath)
			var modUnix int64
			if t, err := time.Parse(time.RFC3339Nano, it.ModTime); err == nil {
				modUnix = t.Unix()
			} else if t, err := time.Parse(time.RFC3339, it.ModTime); err == nil {
				modUnix = t.Unix()
			}

			state.mu.RLock()
			watched := state.WatchedMap[id]
			favorite := state.FavoriteMap[id]
			var oldDur float64
			if oldV, ok := state.VideoByID[id]; ok {
				oldDur = oldV.Duration
			}
			state.mu.RUnlock()

			collected = append(collected, &VideoItem{
				ID:           id,
				Name:         it.Name,
				RelPath:      relPath,
				Folder:       folderLabel,
				SourceType:   "rclone",
				SourceLabel:  sourceLabel,
				RcloneCfgID:  cfg.ID,
				RcloneRemote: src.Remote,
				RclonePath:   fullRemotePath,
				Ext:          ext,
				Size:         it.Size,
				ModTime:      modUnix,
				Watched:      watched,
				Favorite:     favorite,
				NeedsHLS:     !nativeIOSExts[ext],
				Duration:     oldDur,
			})
		}
	}

	rcloneMgr.scanMu.Lock()
	rcloneMgr.cloudVideos = collected
	rcloneMgr.lastScanErr = firstErr
	rcloneMgr.scanMu.Unlock()

	rebuildMergedVideos()
	if firstErr != "" {
		return errors.New(firstErr)
	}
	return nil
}

func removeCloudVideoFromCache(id string) {
	rcloneMgr.scanMu.Lock()
	defer rcloneMgr.scanMu.Unlock()
	next := make([]*VideoItem, 0, len(rcloneMgr.cloudVideos))
	for _, v := range rcloneMgr.cloudVideos {
		if v.ID != id {
			next = append(next, v)
		}
	}
	rcloneMgr.cloudVideos = next
}

func deleteRcloneVideo(v *VideoItem) error {
	cfg, ok := getRcloneConfigByID(v.RcloneCfgID)
	if !ok {
		return errors.New("找不到对应的 rclone 配置")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	target := formatRemoteTarget(v.RcloneRemote, v.RclonePath)
	_, err := runRcloneCmd(ctx, cfg, "deletefile", target)
	if err == nil {
		removeCloudVideoFromCache(v.ID)
	}
	return err
}

func findFreeLoopbackPort() (int, error) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return 0, err
	}
	port := ln.Addr().(*net.TCPAddr).Port
	_ = ln.Close()
	return port, nil
}

// ensureRcloneServer lazily starts a local loopback `rclone serve http` with VFS chunked cache and per-config proxy.
func ensureRcloneServer(cfgID, remote string) (*rcloneServeInstance, error) {
	cfg, ok := getRcloneConfigByID(cfgID)
	if !ok {
		return nil, errors.New("找不到对应的 rclone 配置")
	}
	exe, err := resolveRcloneExe(cfg.RcloneExe)
	if err != nil {
		return nil, err
	}

	key := cfg.ID + "|" + remote

	rcloneMgr.mu.Lock()
	if inst, exists := rcloneMgr.servers[key]; exists {
		// Check if config/proxy changed or process exited
		alive := inst.cmd != nil && inst.cmd.Process != nil && inst.cmd.ProcessState == nil
		same := inst.proxy == cfg.Proxy && inst.configPath == cfg.ConfigPath && inst.rcloneExe == exe
		if alive && same {
			rcloneMgr.mu.Unlock()
			return inst, nil
		}
		if inst.cmd != nil && inst.cmd.Process != nil {
			_ = inst.cmd.Process.Kill()
		}
		delete(rcloneMgr.servers, key)
	}

	port, err := findFreeLoopbackPort()
	if err != nil {
		rcloneMgr.mu.Unlock()
		return nil, err
	}

	cacheDir := filepath.Join(state.ExeDir, "rclone_cache", cfg.ID)
	_ = os.MkdirAll(cacheDir, 0755)

	addr := fmt.Sprintf("127.0.0.1:%d", port)
	args := []string{
		"serve", "http", strings.TrimSuffix(remote, ":") + ":",
		"--config", cfg.ConfigPath,
		"--addr", addr,
		"--read-only",
		"--vfs-cache-mode", "full",
		"--cache-dir", cacheDir,
		"--vfs-cache-max-size", "4G",
		"--vfs-cache-max-age", "24h",
		"--vfs-read-chunk-size", "16M",
		"--vfs-read-chunk-size-limit", "128M",
		"--vfs-read-ahead", "64M",
		"--buffer-size", "32M",
		"--dir-cache-time", "30m",
	}

	cmd := exec.Command(exe, args...)
	hideCmdWindow(cmd)
	cmd.Env = buildRcloneEnv(cfg.Proxy)
	if err := cmd.Start(); err != nil {
		rcloneMgr.mu.Unlock()
		return nil, fmt.Errorf("启动 rclone serve 失败: %w", err)
	}

	inst := &rcloneServeInstance{
		key:        key,
		configID:   cfg.ID,
		remote:     remote,
		rcloneExe:  exe,
		configPath: cfg.ConfigPath,
		proxy:      cfg.Proxy,
		port:       port,
		cmd:        cmd,
		startedAt:  time.Now(),
	}
	rcloneMgr.servers[key] = inst

	// Reap exited child process in background
	go func(i *rcloneServeInstance) {
		_ = i.cmd.Wait()
		rcloneMgr.mu.Lock()
		if cur, ok := rcloneMgr.servers[i.key]; ok && cur == i {
			delete(rcloneMgr.servers, i.key)
		}
		rcloneMgr.mu.Unlock()
	}(inst)
	rcloneMgr.mu.Unlock()

	// Wait until loopback HTTP port accepts connections (up to 10s)
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		conn, dialErr := net.DialTimeout("tcp", addr, 250*time.Millisecond)
		if dialErr == nil {
			_ = conn.Close()
			return inst, nil
		}
		time.Sleep(120 * time.Millisecond)
	}
	return nil, errors.New("等待 rclone 本地流媒体服务启动超时")
}

func stopRcloneServersForConfig(cfgID string) {
	rcloneMgr.mu.Lock()
	defer rcloneMgr.mu.Unlock()
	for k, inst := range rcloneMgr.servers {
		if inst.configID == cfgID {
			if inst.cmd != nil && inst.cmd.Process != nil {
				_ = inst.cmd.Process.Kill()
			}
			delete(rcloneMgr.servers, k)
		}
	}
}

func stopAllRcloneServers() {
	rcloneMgr.mu.Lock()
	defer rcloneMgr.mu.Unlock()
	for k, inst := range rcloneMgr.servers {
		if inst.cmd != nil && inst.cmd.Process != nil {
			_ = inst.cmd.Process.Kill()
		}
		delete(rcloneMgr.servers, k)
	}
}

func escapeURLPathSegments(p string) string {
	p = strings.TrimLeft(strings.ReplaceAll(p, "\\", "/"), "/")
	parts := strings.Split(p, "/")
	for i, seg := range parts {
		parts[i] = url.PathEscape(seg)
	}
	return strings.Join(parts, "/")
}

func getRcloneInternalURL(v *VideoItem) (string, error) {
	inst, err := ensureRcloneServer(v.RcloneCfgID, v.RcloneRemote)
	if err != nil {
		return "", err
	}
	return fmt.Sprintf("http://127.0.0.1:%d/%s", inst.port, escapeURLPathSegments(v.RclonePath)), nil
}

// serveRcloneStream proxies HTTP 206 Byte-Range requests straight to the local VFS-cached rclone server.
func serveRcloneStream(w http.ResponseWriter, r *http.Request, v *VideoItem) {
	targetURL, err := getRcloneInternalURL(v)
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadGateway)
		return
	}

	req, err := http.NewRequestWithContext(r.Context(), r.Method, targetURL, nil)
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	for _, h := range []string{"Range", "If-Range", "If-Modified-Since", "If-None-Match"} {
		if val := r.Header.Get(h); val != "" {
			req.Header.Set(h, val)
		}
	}

	resp, err := rcloneMgr.directClient.Do(req)
	if err != nil {
		http.Error(w, "网盘流读取失败: "+err.Error(), http.StatusBadGateway)
		return
	}
	defer resp.Body.Close()

	for _, h := range []string{"Content-Length", "Content-Range", "Accept-Ranges", "Last-Modified", "ETag"} {
		if val := resp.Header.Get(h); val != "" {
			w.Header().Set(h, val)
		}
	}
	if w.Header().Get("Accept-Ranges") == "" {
		w.Header().Set("Accept-Ranges", "bytes")
	}
	w.Header().Set("Content-Type", detectVideoContentType(v.Ext))
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(resp.StatusCode)

	if r.Method != http.MethodHead {
		_, _ = io.Copy(w, resp.Body)
	}
}

// ============================================================================
// Rclone HTTP API Handlers
// ============================================================================

func handleRcloneDetect(w http.ResponseWriter, r *http.Request) {
	ok, exePath := checkDefaultRclone()
	var confCandidates []string
	seen := make(map[string]bool)

	addConf := func(p string) {
		p = filepath.Clean(p)
		low := strings.ToLower(p)
		if seen[low] {
			return
		}
		if info, err := os.Stat(p); err == nil && !info.IsDir() {
			seen[low] = true
			confCandidates = append(confCandidates, p)
		}
	}

	scanDirForConfs := func(dir string) {
		if dir == "" {
			return
		}
		entries, err := os.ReadDir(dir)
		if err != nil {
			return
		}
		for _, e := range entries {
			if e.IsDir() {
				continue
			}
			ext := strings.ToLower(filepath.Ext(e.Name()))
			if ext == ".conf" {
				addConf(filepath.Join(dir, e.Name()))
			}
		}
	}

	if exePath != "" {
		scanDirForConfs(filepath.Dir(exePath))
	}
	scanDirForConfs(state.ExeDir)
	if appData := os.Getenv("APPDATA"); appData != "" {
		scanDirForConfs(filepath.Join(appData, "rclone"))
	}
	if home, err := os.UserHomeDir(); err == nil {
		scanDirForConfs(filepath.Join(home, ".config", "rclone"))
	}

	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	_ = json.NewEncoder(w).Encode(map[string]interface{}{
		"hasRclone":     ok,
		"defaultExe":    exePath,
		"detectedConfs": confCandidates,
	})
}

func handleRcloneConfigs(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")

	if r.Method == http.MethodGet {
		state.mu.RLock()
		cfgs := make([]RcloneConfig, len(state.RcloneConfigs))
		copy(cfgs, state.RcloneConfigs)
		srcs := make([]RcloneSource, len(state.RcloneSources))
		copy(srcs, state.RcloneSources)
		state.mu.RUnlock()

		rcloneMgr.scanMu.Lock()
		scanning := rcloneMgr.scanning
		lastErr := rcloneMgr.lastScanErr
		cloudCount := len(rcloneMgr.cloudVideos)
		rcloneMgr.scanMu.Unlock()

		_ = json.NewEncoder(w).Encode(map[string]interface{}{
			"configs":    cfgs,
			"sources":    srcs,
			"scanning":   scanning,
			"lastError":  lastErr,
			"cloudCount": cloudCount,
		})
		return
	}

	if r.Method != http.MethodPost {
		http.Error(w, "Method not allowed", http.StatusMethodNotAllowed)
		return
	}

	var req struct {
		Action     string `json:"action"` // add, update, delete
		ID         string `json:"id"`
		Name       string `json:"name"`
		RcloneExe  string `json:"rcloneExe"`
		ConfigPath string `json:"configPath"`
		Proxy      string `json:"proxy"`
		Enabled    *bool  `json:"enabled"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}

	switch req.Action {
	case "add", "update":
		cfgPath := filepath.Clean(strings.TrimSpace(req.ConfigPath))
		info, err := os.Stat(cfgPath)
		if err != nil || info.IsDir() {
			_ = json.NewEncoder(w).Encode(map[string]interface{}{
				"ok":    false,
				"error": "rclone 配置文件路径不存在或无法读取",
			})
			return
		}
		if _, err := resolveRcloneExe(req.RcloneExe); err != nil {
			_ = json.NewEncoder(w).Encode(map[string]interface{}{
				"ok":    false,
				"error": err.Error(),
			})
			return
		}
		name := strings.TrimSpace(req.Name)
		if name == "" {
			name = strings.TrimSuffix(filepath.Base(cfgPath), filepath.Ext(cfgPath))
		}
		enabled := true
		if req.Enabled != nil {
			enabled = *req.Enabled
		}

		var savedCfg RcloneConfig
		state.mu.Lock()
		if req.Action == "update" && req.ID != "" {
			found := false
			for i := range state.RcloneConfigs {
				if state.RcloneConfigs[i].ID == req.ID {
					state.RcloneConfigs[i].Name = name
					state.RcloneConfigs[i].RcloneExe = strings.TrimSpace(req.RcloneExe)
					state.RcloneConfigs[i].ConfigPath = cfgPath
					state.RcloneConfigs[i].Proxy = strings.TrimSpace(req.Proxy)
					state.RcloneConfigs[i].Enabled = enabled
					savedCfg = state.RcloneConfigs[i]
					found = true
					break
				}
			}
			if !found {
				state.mu.Unlock()
				_ = json.NewEncoder(w).Encode(map[string]interface{}{"ok": false, "error": "配置 ID 不存在"})
				return
			}
		} else {
			savedCfg = RcloneConfig{
				ID:         makeShortID(fmt.Sprintf("%s|%d", cfgPath, time.Now().UnixNano())),
				Name:       name,
				RcloneExe:  strings.TrimSpace(req.RcloneExe),
				ConfigPath: cfgPath,
				Proxy:      strings.TrimSpace(req.Proxy),
				Enabled:    enabled,
			}
			state.RcloneConfigs = append(state.RcloneConfigs, savedCfg)
		}
		saveWatchedStateLocked()
		cfgs := append([]RcloneConfig(nil), state.RcloneConfigs...)
		state.mu.Unlock()

		stopRcloneServersForConfig(savedCfg.ID)
		remotes, _ := parseRcloneConfRemotes(savedCfg)
		go scanRcloneSources()

		_ = json.NewEncoder(w).Encode(map[string]interface{}{
			"ok":      true,
			"config":  savedCfg,
			"configs": cfgs,
			"remotes": remotes,
		})

	case "delete":
		state.mu.Lock()
		nextCfgs := make([]RcloneConfig, 0, len(state.RcloneConfigs))
		for _, c := range state.RcloneConfigs {
			if c.ID != req.ID {
				nextCfgs = append(nextCfgs, c)
			}
		}
		state.RcloneConfigs = nextCfgs

		nextSrcs := make([]RcloneSource, 0, len(state.RcloneSources))
		for _, s := range state.RcloneSources {
			if s.ConfigID != req.ID {
				nextSrcs = append(nextSrcs, s)
			}
		}
		state.RcloneSources = nextSrcs
		saveWatchedStateLocked()
		cfgs := append([]RcloneConfig(nil), state.RcloneConfigs...)
		srcs := append([]RcloneSource(nil), state.RcloneSources...)
		state.mu.Unlock()

		stopRcloneServersForConfig(req.ID)
		go scanRcloneSources()

		_ = json.NewEncoder(w).Encode(map[string]interface{}{
			"ok":      true,
			"configs": cfgs,
			"sources": srcs,
		})

	default:
		http.Error(w, "Unknown action", http.StatusBadRequest)
	}
}

func handleRcloneRemotes(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	cfgID := strings.TrimSpace(r.URL.Query().Get("configId"))
	cfg, ok := getRcloneConfigByID(cfgID)
	if !ok {
		_ = json.NewEncoder(w).Encode(map[string]interface{}{"ok": false, "error": "配置不存在"})
		return
	}
	remotes, err := parseRcloneConfRemotes(cfg)
	if err != nil {
		_ = json.NewEncoder(w).Encode(map[string]interface{}{"ok": false, "error": err.Error()})
		return
	}
	_ = json.NewEncoder(w).Encode(map[string]interface{}{
		"ok":      true,
		"remotes": remotes,
	})
}

func handleRcloneBrowse(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	cfgID := strings.TrimSpace(r.URL.Query().Get("configId"))
	remote := strings.TrimSpace(r.URL.Query().Get("remote"))
	subPath := strings.TrimSpace(r.URL.Query().Get("path"))

	cfg, ok := getRcloneConfigByID(cfgID)
	if !ok {
		_ = json.NewEncoder(w).Encode(map[string]interface{}{"ok": false, "error": "配置不存在"})
		return
	}
	if remote == "" {
		_ = json.NewEncoder(w).Encode(map[string]interface{}{"ok": false, "error": "缺少 remote 名称"})
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), 25*time.Second)
	defer cancel()
	entries, err := browseRcloneDir(ctx, cfg, remote, subPath)
	if err != nil {
		_ = json.NewEncoder(w).Encode(map[string]interface{}{"ok": false, "error": err.Error()})
		return
	}
	_ = json.NewEncoder(w).Encode(map[string]interface{}{
		"ok":      true,
		"path":    strings.Trim(strings.ReplaceAll(subPath, "\\", "/"), "/"),
		"entries": entries,
	})
}

func handleRcloneSources(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	if r.Method == http.MethodGet {
		state.mu.RLock()
		srcs := append([]RcloneSource(nil), state.RcloneSources...)
		state.mu.RUnlock()
		_ = json.NewEncoder(w).Encode(map[string]interface{}{"ok": true, "sources": srcs})
		return
	}
	if r.Method != http.MethodPost {
		http.Error(w, "Method not allowed", http.StatusMethodNotAllowed)
		return
	}

	var req struct {
		Action     string `json:"action"` // add, remove, toggle
		ID         string `json:"id"`
		ConfigID   string `json:"configId"`
		Remote     string `json:"remote"`
		RemotePath string `json:"remotePath"`
		Label      string `json:"label"`
		Enabled    *bool  `json:"enabled"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}

	switch req.Action {
	case "add":
		cfg, ok := getRcloneConfigByID(req.ConfigID)
		if !ok {
			_ = json.NewEncoder(w).Encode(map[string]interface{}{"ok": false, "error": "rclone 配置不存在"})
			return
		}
		remote := strings.TrimSuffix(strings.TrimSpace(req.Remote), ":")
		rPath := strings.Trim(strings.ReplaceAll(strings.TrimSpace(req.RemotePath), "\\", "/"), "/")
		if remote == "" {
			_ = json.NewEncoder(w).Encode(map[string]interface{}{"ok": false, "error": "未指定 remote"})
			return
		}
		label := strings.TrimSpace(req.Label)
		if label == "" {
			if rPath == "" {
				label = fmt.Sprintf("%s · %s", cfg.Name, remote)
			} else {
				label = fmt.Sprintf("%s · %s/%s", cfg.Name, remote, path.Base(rPath))
			}
		}

		state.mu.Lock()
		dup := false
		for _, s := range state.RcloneSources {
			if s.ConfigID == req.ConfigID && strings.EqualFold(s.Remote, remote) && strings.EqualFold(s.RemotePath, rPath) {
				dup = true
				break
			}
		}
		if !dup {
			state.RcloneSources = append(state.RcloneSources, RcloneSource{
				ID:         makeShortID(fmt.Sprintf("%s|%s|%s|%d", req.ConfigID, remote, rPath, time.Now().UnixNano())),
				ConfigID:   req.ConfigID,
				Remote:     remote,
				RemotePath: rPath,
				Label:      label,
				Enabled:    true,
			})
			saveWatchedStateLocked()
		}
		srcs := append([]RcloneSource(nil), state.RcloneSources...)
		state.mu.Unlock()

		go scanRcloneSources()
		_ = json.NewEncoder(w).Encode(map[string]interface{}{"ok": true, "sources": srcs})

	case "remove":
		state.mu.Lock()
		next := make([]RcloneSource, 0, len(state.RcloneSources))
		for _, s := range state.RcloneSources {
			if s.ID != req.ID {
				next = append(next, s)
			}
		}
		state.RcloneSources = next
		saveWatchedStateLocked()
		srcs := append([]RcloneSource(nil), state.RcloneSources...)
		state.mu.Unlock()

		go scanRcloneSources()
		_ = json.NewEncoder(w).Encode(map[string]interface{}{"ok": true, "sources": srcs})

	case "toggle":
		state.mu.Lock()
		for i := range state.RcloneSources {
			if state.RcloneSources[i].ID == req.ID {
				if req.Enabled != nil {
					state.RcloneSources[i].Enabled = *req.Enabled
				} else {
					state.RcloneSources[i].Enabled = !state.RcloneSources[i].Enabled
				}
				break
			}
		}
		saveWatchedStateLocked()
		srcs := append([]RcloneSource(nil), state.RcloneSources...)
		state.mu.Unlock()

		go scanRcloneSources()
		_ = json.NewEncoder(w).Encode(map[string]interface{}{"ok": true, "sources": srcs})

	default:
		http.Error(w, "Unknown action", http.StatusBadRequest)
	}
}

func handleRcloneRescan(w http.ResponseWriter, r *http.Request) {
	err := scanRcloneSources()
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	if err != nil {
		_ = json.NewEncoder(w).Encode(map[string]interface{}{
			"ok":    false,
			"error": err.Error(),
		})
		return
	}
	handleGetVideos(w, r)
}
