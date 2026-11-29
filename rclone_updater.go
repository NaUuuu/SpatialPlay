package main

import (
	"archive/zip"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

type RcloneUpdaterStatus struct {
	InstalledPath    string `json:"installedPath"`
	ManagedPath      string `json:"managedPath"`
	InstalledVersion string `json:"installedVersion"`
	LatestVersion    string `json:"latestVersion"`
	HasUpdate        bool   `json:"hasUpdate"`
	Busy             bool   `json:"busy"`
	Stage            string `json:"stage"`
	Progress         int    `json:"progress"`
	LastCheck        int64  `json:"lastCheck"`
	AutoUpdate       bool   `json:"autoUpdate"`
	UpdateProxy      string `json:"updateProxy"`
	LastError        string `json:"lastError"`
}

type rcloneUpdaterManager struct {
	mu            sync.Mutex
	busy          bool
	stage         string
	progress      int
	latestVersion string
	lastError     string
}

var rcloneUpdater = &rcloneUpdaterManager{}

func getManagedRclonePath() string {
	return filepath.Join(state.ExeDir, "bin", "rclone.exe")
}

func getInstalledRcloneVersion(exePath string) string {
	if strings.TrimSpace(exePath) == "" {
		return ""
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, exePath, "version")
	hideCmdWindow(cmd)
	out, err := cmd.Output()
	if err != nil {
		return ""
	}
	firstLine := strings.Split(string(out), "\n")[0]
	fields := strings.Fields(firstLine)
	if len(fields) >= 2 && strings.HasPrefix(fields[1], "v") {
		return strings.TrimSpace(fields[1])
	}
	return strings.TrimSpace(firstLine)
}

func newUpdaterHTTPClient(proxyStr string, timeout time.Duration) *http.Client {
	tr := &http.Transport{
		Proxy: nil,
	}
	proxyStr = strings.TrimSpace(proxyStr)
	if proxyStr != "" {
		if u, err := url.Parse(proxyStr); err == nil {
			tr.Proxy = http.ProxyURL(u)
		}
	}
	return &http.Client{
		Transport: tr,
		Timeout:   timeout,
	}
}

func getRcloneUpdaterStatus() RcloneUpdaterStatus {
	ok, installedPath := checkDefaultRclone()
	installedVer := ""
	if ok {
		installedVer = getInstalledRcloneVersion(installedPath)
	}

	state.mu.RLock()
	autoUpdate := state.RcloneAutoUpdate
	updateProxy := state.RcloneUpdateProxy
	lastCheck := state.LastRcloneCheck
	state.mu.RUnlock()

	rcloneUpdater.mu.Lock()
	busy := rcloneUpdater.busy
	stage := rcloneUpdater.stage
	progress := rcloneUpdater.progress
	latest := rcloneUpdater.latestVersion
	lastErr := rcloneUpdater.lastError
	rcloneUpdater.mu.Unlock()

	hasUpdate := false
	if latest != "" && installedVer != "" && !strings.EqualFold(latest, installedVer) {
		hasUpdate = true
	} else if !ok && latest != "" {
		hasUpdate = true
	}

	return RcloneUpdaterStatus{
		InstalledPath:    installedPath,
		ManagedPath:      getManagedRclonePath(),
		InstalledVersion: installedVer,
		LatestVersion:    latest,
		HasUpdate:        hasUpdate,
		Busy:             busy,
		Stage:            stage,
		Progress:         progress,
		LastCheck:        lastCheck,
		AutoUpdate:       autoUpdate,
		UpdateProxy:      updateProxy,
		LastError:        lastErr,
	}
}

func startRcloneAutoUpdateLoop() {
	go func() {
		time.Sleep(3 * time.Second)

		ok, _ := checkDefaultRclone()
		state.mu.RLock()
		autoUpdate := state.RcloneAutoUpdate
		lastCheck := state.LastRcloneCheck
		state.mu.RUnlock()

		// Auto-download immediately if rclone.exe is missing
		if !ok {
			_, _ = checkOrUpdateRclone(true)
		} else if autoUpdate && time.Since(time.Unix(lastCheck, 0)) > 7*24*time.Hour {
			_, _ = checkOrUpdateRclone(true)
		}

		// Periodic check every 12 hours; triggers update when 7 days have passed
		ticker := time.NewTicker(12 * time.Hour)
		defer ticker.Stop()
		for range ticker.C {
			state.mu.RLock()
			au := state.RcloneAutoUpdate
			lc := state.LastRcloneCheck
			state.mu.RUnlock()
			if au && time.Since(time.Unix(lc, 0)) > 7*24*time.Hour {
				_, _ = checkOrUpdateRclone(true)
			}
		}
	}()
}

func checkOrUpdateRclone(downloadIfNeeded bool) (RcloneUpdaterStatus, error) {
	rcloneUpdater.mu.Lock()
	if rcloneUpdater.busy {
		rcloneUpdater.mu.Unlock()
		return getRcloneUpdaterStatus(), errors.New("正在检查或下载 rclone 中，请稍候")
	}
	rcloneUpdater.busy = true
	rcloneUpdater.stage = "正在检查 GitHub 最新版本..."
	rcloneUpdater.progress = 5
	rcloneUpdater.lastError = ""
	rcloneUpdater.mu.Unlock()

	defer func() {
		rcloneUpdater.mu.Lock()
		rcloneUpdater.busy = false
		rcloneUpdater.mu.Unlock()
	}()

	state.mu.RLock()
	proxyStr := state.RcloneUpdateProxy
	state.mu.RUnlock()

	apiClient := newUpdaterHTTPClient(proxyStr, 20*time.Second)
	req, err := http.NewRequest(http.MethodGet, "https://api.github.com/repos/rclone/rclone/releases/latest", nil)
	if err != nil {
		return finishUpdaterError(err)
	}
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("User-Agent", "SpatialPlay-Updater")

	resp, err := apiClient.Do(req)
	if err != nil {
		return finishUpdaterError(fmt.Errorf("连接 GitHub 失败 (请检查更新代理): %w", err))
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		return finishUpdaterError(fmt.Errorf("GitHub API 返回状态 %d", resp.StatusCode))
	}

	var release struct {
		TagName string `json:"tag_name"`
		Assets  []struct {
			Name               string `json:"name"`
			BrowserDownloadURL string `json:"browser_download_url"`
		} `json:"assets"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&release); err != nil {
		return finishUpdaterError(err)
	}

	var downloadURL string
	for _, a := range release.Assets {
		low := strings.ToLower(a.Name)
		if strings.HasSuffix(low, "-windows-amd64.zip") {
			downloadURL = a.BrowserDownloadURL
			break
		}
	}
	if downloadURL == "" {
		return finishUpdaterError(errors.New("未找到 windows-amd64 安装包"))
	}

	rcloneUpdater.mu.Lock()
	rcloneUpdater.latestVersion = release.TagName
	rcloneUpdater.progress = 15
	rcloneUpdater.mu.Unlock()

	state.mu.Lock()
	state.LastRcloneCheck = time.Now().Unix()
	saveWatchedStateLocked()
	state.mu.Unlock()

	ok, curExe := checkDefaultRclone()
	curVer := ""
	if ok {
		curVer = getInstalledRcloneVersion(curExe)
	}

	managedPath := getManagedRclonePath()
	_, managedErr := os.Stat(managedPath)
	alreadyUpToDate := ok && strings.EqualFold(curVer, release.TagName) && (managedErr == nil || !downloadIfNeeded)

	if !downloadIfNeeded || alreadyUpToDate {
		rcloneUpdater.mu.Lock()
		if alreadyUpToDate {
			rcloneUpdater.stage = fmt.Sprintf("已是最新版本 (%s)", release.TagName)
		} else {
			rcloneUpdater.stage = fmt.Sprintf("发现新版本 %s (当前 %s)", release.TagName, curVer)
		}
		rcloneUpdater.progress = 100
		rcloneUpdater.mu.Unlock()
		return getRcloneUpdaterStatus(), nil
	}

	// Download zip with progress reporting
	rcloneUpdater.mu.Lock()
	rcloneUpdater.stage = fmt.Sprintf("正在下载 rclone %s ...", release.TagName)
	rcloneUpdater.progress = 20
	rcloneUpdater.mu.Unlock()

	dlClient := newUpdaterHTTPClient(proxyStr, 5*time.Minute)
	dlReq, _ := http.NewRequest(http.MethodGet, downloadURL, nil)
	dlReq.Header.Set("User-Agent", "SpatialPlay-Updater")
	dlResp, err := dlClient.Do(dlReq)
	if err != nil {
		return finishUpdaterError(fmt.Errorf("下载 rclone 失败: %w", err))
	}
	defer dlResp.Body.Close()
	if dlResp.StatusCode != http.StatusOK {
		return finishUpdaterError(fmt.Errorf("下载返回 HTTP %d", dlResp.StatusCode))
	}

	binDir := filepath.Dir(managedPath)
	if err := os.MkdirAll(binDir, 0755); err != nil {
		return finishUpdaterError(err)
	}

	tmpZip := filepath.Join(binDir, "rclone_download.zip")
	fZip, err := os.Create(tmpZip)
	if err != nil {
		return finishUpdaterError(err)
	}

	totalLen := dlResp.ContentLength
	var written int64
	buf := make([]byte, 64*1024)
	for {
		n, readErr := dlResp.Body.Read(buf)
		if n > 0 {
			if _, wErr := fZip.Write(buf[:n]); wErr != nil {
				_ = fZip.Close()
				_ = os.Remove(tmpZip)
				return finishUpdaterError(wErr)
			}
			written += int64(n)
			if totalLen > 0 {
				pct := 20 + int((written*65)/totalLen)
				rcloneUpdater.mu.Lock()
				rcloneUpdater.progress = pct
				rcloneUpdater.stage = fmt.Sprintf("正在下载 rclone %s (%d%%)...", release.TagName, int((written*100)/totalLen))
				rcloneUpdater.mu.Unlock()
			}
		}
		if readErr == io.EOF {
			break
		}
		if readErr != nil {
			_ = fZip.Close()
			_ = os.Remove(tmpZip)
			return finishUpdaterError(readErr)
		}
	}
	_ = fZip.Close()
	defer os.Remove(tmpZip)

	// Extract rclone.exe from zip
	rcloneUpdater.mu.Lock()
	rcloneUpdater.stage = "正在解压并安装 rclone.exe..."
	rcloneUpdater.progress = 88
	rcloneUpdater.mu.Unlock()

	tmpExe := managedPath + ".new"
	if err := extractRcloneExeFromZip(tmpZip, tmpExe); err != nil {
		return finishUpdaterError(err)
	}

	// Stop active rclone serve instances so old binary isn't locked on Windows
	stopAllRcloneServers()
	time.Sleep(250 * time.Millisecond)

	bakExe := managedPath + ".bak"
	_ = os.Remove(bakExe)
	if _, err := os.Stat(managedPath); err == nil {
		_ = os.Rename(managedPath, bakExe)
	}
	if err := os.Rename(tmpExe, managedPath); err != nil {
		_ = os.Rename(bakExe, managedPath)
		return finishUpdaterError(fmt.Errorf("替换 rclone.exe 失败: %w", err))
	}
	_ = os.Remove(bakExe)

	state.mu.Lock()
	state.HasRclone = true
	state.LastRcloneCheck = time.Now().Unix()
	saveWatchedStateLocked()
	state.mu.Unlock()

	rcloneUpdater.mu.Lock()
	rcloneUpdater.stage = fmt.Sprintf("已更新到 rclone %s", release.TagName)
	rcloneUpdater.progress = 100
	rcloneUpdater.lastError = ""
	rcloneUpdater.mu.Unlock()

	return getRcloneUpdaterStatus(), nil
}

func extractRcloneExeFromZip(zipPath, dstExePath string) error {
	zr, err := zip.OpenReader(zipPath)
	if err != nil {
		return err
	}
	defer zr.Close()

	for _, f := range zr.File {
		if strings.EqualFold(filepath.Base(f.Name), "rclone.exe") {
			rc, err := f.Open()
			if err != nil {
				return err
			}
			defer rc.Close()

			out, err := os.Create(dstExePath)
			if err != nil {
				return err
			}
			_, copyErr := io.Copy(out, rc)
			closeErr := out.Close()
			if copyErr != nil {
				return copyErr
			}
			return closeErr
		}
	}
	return errors.New("压缩包中未找到 rclone.exe")
}

func finishUpdaterError(err error) (RcloneUpdaterStatus, error) {
	rcloneUpdater.mu.Lock()
	rcloneUpdater.lastError = err.Error()
	rcloneUpdater.stage = "更新失败"
	rcloneUpdater.progress = 0
	rcloneUpdater.mu.Unlock()
	return getRcloneUpdaterStatus(), err
}

func handleRcloneUpdater(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")

	if r.Method == http.MethodGet {
		_ = json.NewEncoder(w).Encode(getRcloneUpdaterStatus())
		return
	}
	if r.Method != http.MethodPost {
		http.Error(w, "Method not allowed", http.StatusMethodNotAllowed)
		return
	}

	var req struct {
		Action      string `json:"action"` // check, update, settings
		AutoUpdate  *bool  `json:"autoUpdate"`
		UpdateProxy string `json:"updateProxy"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}

	switch req.Action {
	case "settings":
		state.mu.Lock()
		if req.AutoUpdate != nil {
			state.RcloneAutoUpdate = *req.AutoUpdate
		}
		state.RcloneUpdateProxy = strings.TrimSpace(req.UpdateProxy)
		saveWatchedStateLocked()
		state.mu.Unlock()
		_ = json.NewEncoder(w).Encode(map[string]interface{}{
			"ok":     true,
			"status": getRcloneUpdaterStatus(),
		})
	case "check":
		go func() { _, _ = checkOrUpdateRclone(false) }()
		_ = json.NewEncoder(w).Encode(map[string]interface{}{
			"ok":     true,
			"status": getRcloneUpdaterStatus(),
		})
	case "update":
		go func() { _, _ = checkOrUpdateRclone(true) }()
		_ = json.NewEncoder(w).Encode(map[string]interface{}{
			"ok":     true,
			"status": getRcloneUpdaterStatus(),
		})
	default:
		http.Error(w, "Unknown action", http.StatusBadRequest)
	}
}
