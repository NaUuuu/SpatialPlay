package main

import (
	"context"
	"fmt"
	"os"
	"path"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"
)

// ============================================================================
// Windows Registry Auto-Start (HKCU\Software\Microsoft\Windows\CurrentVersion\Run)
// ============================================================================

var (
	advapi32            = syscall.NewLazyDLL("advapi32.dll")
	procRegSetValueExW  = advapi32.NewProc("RegSetValueExW")
	procRegDeleteValueW = advapi32.NewProc("RegDeleteValueW")
)

const (
	runRegPath = `Software\Microsoft\Windows\CurrentVersion\Run`
	runAppName = "TikTokLANServer"
)

func isAutoStartEnabled() bool {
	var hKey syscall.Handle
	err := syscall.RegOpenKeyEx(syscall.HKEY_CURRENT_USER, utf16Ptr(runRegPath), 0, syscall.KEY_READ, &hKey)
	if err != nil {
		return false
	}
	defer syscall.RegCloseKey(hKey)

	var typ uint32
	var bufLen uint32
	err = syscall.RegQueryValueEx(hKey, utf16Ptr(runAppName), nil, &typ, nil, &bufLen)
	return err == nil && bufLen > 0
}

func setAutoStart(enable bool) {
	var hKey syscall.Handle
	err := syscall.RegOpenKeyEx(syscall.HKEY_CURRENT_USER, utf16Ptr(runRegPath), 0, syscall.KEY_WRITE, &hKey)
	if err != nil {
		return
	}
	defer syscall.RegCloseKey(hKey)

	if enable {
		val := fmt.Sprintf(`"%s"`, state.ExePath)
		u16, _ := syscall.UTF16FromString(val)
		_, _, _ = procRegSetValueExW.Call(
			uintptr(hKey),
			uintptr(unsafe.Pointer(utf16Ptr(runAppName))),
			0,
			syscall.REG_SZ,
			uintptr(unsafe.Pointer(&u16[0])),
			uintptr(len(u16)*2),
		)
	} else {
		_, _, _ = procRegDeleteValueW.Call(
			uintptr(hKey),
			uintptr(unsafe.Pointer(utf16Ptr(runAppName))),
		)
	}
}

// ============================================================================
// Pure Win32 System Tray + Full Local & Rclone Native Settings GUI
// ============================================================================

var (
	user32               = syscall.NewLazyDLL("user32.dll")
	shell32              = syscall.NewLazyDLL("shell32.dll")
	kernel32             = syscall.NewLazyDLL("kernel32.dll")
	gdi32                = syscall.NewLazyDLL("gdi32.dll")
	comdlg32             = syscall.NewLazyDLL("comdlg32.dll")
	procRegisterClassExW = user32.NewProc("RegisterClassExW")
	procCreateWindowExW  = user32.NewProc("CreateWindowExW")
	procDestroyWindow    = user32.NewProc("DestroyWindow")
	procDefWindowProcW   = user32.NewProc("DefWindowProcW")
	procGetMessageW      = user32.NewProc("GetMessageW")
	procTranslateMessage = user32.NewProc("TranslateMessage")
	procDispatchMessageW = user32.NewProc("DispatchMessageW")
	procShowWindow       = user32.NewProc("ShowWindow")
	procSetForegroundWnd = user32.NewProc("SetForegroundWindow")
	procSendMessageW     = user32.NewProc("SendMessageW")
	procPostMessageW     = user32.NewProc("PostMessageW")
	procSetWindowTextW   = user32.NewProc("SetWindowTextW")
	procGetWindowTextW   = user32.NewProc("GetWindowTextW")
	procMessageBoxW      = user32.NewProc("MessageBoxW")
	procCreatePopupMenu  = user32.NewProc("CreatePopupMenu")
	procAppendMenuW      = user32.NewProc("AppendMenuW")
	procTrackPopupMenu   = user32.NewProc("TrackPopupMenu")
	procDestroyMenu      = user32.NewProc("DestroyMenu")
	procGetCursorPos     = user32.NewProc("GetCursorPos")
	procLoadIconW        = user32.NewProc("LoadIconW")
	procLoadImageW       = user32.NewProc("LoadImageW")
	procLoadCursorW      = user32.NewProc("LoadCursorW")
	procShellNotifyIconW = shell32.NewProc("Shell_NotifyIconW")
	procExtractIconW     = shell32.NewProc("ExtractIconW")
	procSHBrowseFolderW  = shell32.NewProc("SHBrowseForFolderW")
	procSHGetPathFromID  = shell32.NewProc("SHGetPathFromIDListW")
	procGetModuleHandleW = kernel32.NewProc("GetModuleHandleW")
	procGetStockObject   = gdi32.NewProc("GetStockObject")
	procCreateFontW      = gdi32.NewProc("CreateFontW")
	procGetOpenFileNameW = comdlg32.NewProc("GetOpenFileNameW")
)

const (
	WM_CREATE        = 0x0001
	WM_DESTROY       = 0x0002
	WM_CLOSE         = 0x0010
	WM_COMMAND       = 0x0111
	WM_SETFONT       = 0x0030
	WM_SETICON       = 0x0080
	WM_USER          = 0x0400
	WM_TRAYICON      = WM_USER + 1
	WM_BROWSE_RESULT = WM_USER + 2
	WM_REFRESH_UI    = WM_USER + 3
	WM_LBUTTONUP     = 0x0202
	WM_LBUTTONDBLCLK = 0x0203
	WM_RBUTTONUP     = 0x0205

	WS_OVERLAPPED   = 0x00000000
	WS_CAPTION      = 0x00C00000
	WS_SYSMENU      = 0x00080000
	WS_MINIMIZEBOX  = 0x00020000
	WS_VISIBLE      = 0x10000000
	WS_CHILD        = 0x40000000
	WS_BORDER       = 0x00800000
	WS_VSCROLL      = 0x00200000
	WS_TABSTOP      = 0x00010000
	ES_AUTOHSCROLL  = 0x0080
	LBS_NOTIFY      = 0x0001
	BS_AUTOCHECKBOX = 0x0003
	CBS_DROPDOWNLIST = 0x0003

	SW_HIDE    = 0
	SW_SHOW    = 5
	SW_RESTORE = 9

	NIM_ADD     = 0x00000000
	NIM_MODIFY  = 0x00000001
	NIM_DELETE  = 0x00000002
	NIF_MESSAGE = 0x00000001
	NIF_ICON    = 0x00000002
	NIF_TIP     = 0x00000004

	LB_ADDSTRING    = 0x0180
	LB_RESETCONTENT = 0x0184
	LB_GETCURSEL    = 0x0188
	LB_SETCURSEL    = 0x0186
	LBN_SELCHANGE   = 1
	LBN_DBLCLK      = 2

	CB_ADDSTRING    = 0x0143
	CB_RESETCONTENT = 0x014B
	CB_GETCURSEL    = 0x0147
	CB_SETCURSEL    = 0x014E
	CBN_SELCHANGE   = 1

	BM_GETCHECK = 0x00F0
	BM_SETCHECK = 0x00F1
	BST_CHECKED = 1

	EM_SETCUEBANNER = 0x1501

	TPM_BOTTOMALIGN = 0x0020
	TPM_LEFTALIGN   = 0x0000
	MF_STRING       = 0x00000000
	MF_SEPARATOR    = 0x00000800

	OFN_FILEMUSTEXIST = 0x00001000
	OFN_PATHMUSTEXIST = 0x00000800
	OFN_NOCHANGEDIR   = 0x00000008

	MB_OK              = 0x00000000
	MB_ICONINFORMATION = 0x00000040
	MB_ICONWARNING     = 0x00000030

	// Main Window Control IDs
	idLblStatus       = 100
	idListDirs        = 101
	idBtnBrowseLocal  = 102
	idBtnRemoveLocal  = 103
	idEditLocalPath   = 104
	idBtnAddLocalPath = 105
	idBtnRescanAll    = 107

	idListRcConfigs   = 201
	idBtnRcBrowseDir  = 202
	idBtnRcNewForm    = 203
	idBtnRcDeleteCfg  = 204
	idEditRcName      = 205
	idEditRcProxy     = 206
	idEditRcConfPath  = 207
	idBtnRcPickConf   = 208
	idEditRcExePath   = 209
	idBtnRcPickExe    = 210
	idBtnRcSaveCfg    = 211

	idListRcSources   = 301
	idBtnRcRemoveSrc  = 302
	idBtnRcRescanOnly = 303

	idChkAutorun = 401
	idBtnHide    = 402

	// Cloud Directory Browser Window Control IDs
	idBrwComboRemote = 501
	idBrwLblPath     = 502
	idBrwBtnUp       = 503
	idBrwBtnRefresh  = 504
	idBrwListDirs    = 505
	idBrwBtnAddCur   = 506
	idBrwBtnAddSel   = 507
	idBrwBtnClose    = 508
	idBrwLblStatus   = 509

	// Tray Menu IDs
	idMenuOpen   = 1001
	idMenuRescan = 1002
	idMenuExit   = 1003
)

type WNDCLASSEXW struct {
	CbSize        uint32
	Style         uint32
	LpfnWndProc   uintptr
	CbClsExtra    int32
	CbWndExtra    int32
	HInstance     uintptr
	HIcon         uintptr
	HCursor       uintptr
	HbrBackground uintptr
	LpszMenuName  *uint16
	LpszClassName *uint16
	HIconSm       uintptr
}

type POINT struct {
	X, Y int32
}

type MSG struct {
	HWnd    uintptr
	Message uint32
	WParam  uintptr
	LParam  uintptr
	Time    uint32
	Pt      POINT
}

type NOTIFYICONDATAW struct {
	CbSize           uint32
	HWnd             uintptr
	UID              uint32
	UFlags           uint32
	UCallbackMessage uint32
	HIcon            uintptr
	SzTip            [128]uint16
	DwState          uint32
	DwStateMask      uint32
	SzInfo           [256]uint16
	UVersion         uint32
	SzInfoTitle      [64]uint16
	DwInfoFlags      uint32
	GuidItem         [16]byte
	HBalloonIcon     uintptr
}

type BROWSEINFOW struct {
	HwndOwner      uintptr
	PidlRoot       uintptr
	PszDisplayName *uint16
	LpszTitle      *uint16
	UlFlags        uint32
	Lpfn           uintptr
	LParam         uintptr
	IImage         int32
}

type OPENFILENAMEW struct {
	LStructSize       uint32
	HwndOwner         uintptr
	HInstance         uintptr
	LpstrFilter       *uint16
	LpstrCustomFilter *uint16
	NMaxCustFilter    uint32
	NFilterIndex      uint32
	LpstrFile         *uint16
	NMaxFile          uint32
	LpstrFileTitle    *uint16
	NMaxFileTitle     uint32
	LpstrInitialDir   *uint16
	LpstrTitle        *uint16
	Flags             uint32
	NFileOffset       uint16
	NFileExtension    uint16
	LpstrDefExt       *uint16
	LCustData         uintptr
	LpfnHook          uintptr
	LpTemplateName    *uint16
	PvReserved        unsafe.Pointer
	DwReserved        uint32
	FlagsEx           uint32
}

var (
	hAppInst       uintptr
	uiFont         uintptr
	uiFontBold     uintptr
	appIcon        uintptr
	nid            NOTIFYICONDATAW
	mainHwnd       uintptr
	hLblStatus     uintptr
	hListDirs      uintptr
	hEditLocalPath uintptr
	hListRcConfigs uintptr
	hEditRcName    uintptr
	hEditRcProxy   uintptr
	hEditRcConf    uintptr
	hEditRcExe     uintptr
	hBtnRcSave     uintptr
	hListRcSources uintptr
	hChkAuto       uintptr

	selectedCfgID string

	// Cloud Directory Browser Popup State
	brwMu          sync.Mutex
	brwHwnd        uintptr
	hBrwCombo      uintptr
	hBrwLblPath    uintptr
	hBrwListDirs   uintptr
	hBrwLblStatus  uintptr
	brwConfig      RcloneConfig
	brwRemotes     []RcloneRemoteInfo
	brwRemoteName  string
	brwCurrentPath string
	brwEntries     []RcloneBrowseEntry
	brwResultErr   string
	brwReqSeq      int
)

func utf16Ptr(s string) *uint16 {
	p, _ := syscall.UTF16PtrFromString(s)
	return p
}

func getControlText(hwnd uintptr) string {
	var buf [1024]uint16
	procGetWindowTextW.Call(hwnd, uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)))
	return strings.TrimSpace(syscall.UTF16ToString(buf[:]))
}

func setControlText(hwnd uintptr, text string) {
	if hwnd == 0 {
		return
	}
	procSetWindowTextW.Call(hwnd, uintptr(unsafe.Pointer(utf16Ptr(text))))
}

func setCueBanner(hwnd uintptr, hint string) {
	if hwnd == 0 {
		return
	}
	procSendMessageW.Call(hwnd, EM_SETCUEBANNER, 1, uintptr(unsafe.Pointer(utf16Ptr(hint))))
}

func showMsgBox(hwnd uintptr, title, text string, flags uintptr) {
	procMessageBoxW.Call(hwnd, uintptr(unsafe.Pointer(utf16Ptr(text))), uintptr(unsafe.Pointer(utf16Ptr(title))), flags)
}

func createUIFont(height int32, weight int32) uintptr {
	f, _, _ := procCreateFontW.Call(
		uintptr(uint32(height)),
		0, 0, 0,
		uintptr(weight),
		0, 0, 0,
		1, // DEFAULT_CHARSET
		0, 0,
		5, // CLEARTYPE_QUALITY
		0,
		uintptr(unsafe.Pointer(utf16Ptr("Microsoft YaHei UI"))),
	)
	if f == 0 {
		f, _, _ = procGetStockObject.Call(17)
	}
	return f
}

func loadCustomIcon(hInstance uintptr) uintptr {
	hIcon, _, _ := procExtractIconW.Call(hInstance, uintptr(unsafe.Pointer(utf16Ptr(state.ExePath))), 0)
	if hIcon != 0 && hIcon != 1 {
		return hIcon
	}
	icoPath := filepath.Join(state.ExeDir, "icon.ico")
	hIcon, _, _ = procLoadImageW.Call(0, uintptr(unsafe.Pointer(utf16Ptr(icoPath))), 1, 0, 0, 0x00000010)
	if hIcon != 0 {
		return hIcon
	}
	hIcon, _, _ = procLoadIconW.Call(0, 32512)
	return hIcon
}

func pickFileDialog(hwnd uintptr, title string, filterPairs []string) string {
	// Build double-null-terminated UTF-16 filter string
	var filterU16 []uint16
	for _, s := range filterPairs {
		u, _ := syscall.UTF16FromString(s)
		filterU16 = append(filterU16, u...)
	}
	filterU16 = append(filterU16, 0)

	var fileBuf [1024]uint16
	ofn := OPENFILENAMEW{
		LStructSize: uint32(unsafe.Sizeof(OPENFILENAMEW{})),
		HwndOwner:   hwnd,
		LpstrFilter: &filterU16[0],
		LpstrFile:   &fileBuf[0],
		NMaxFile:    uint32(len(fileBuf)),
		LpstrTitle:  utf16Ptr(title),
		Flags:       OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST | OFN_NOCHANGEDIR,
	}
	ret, _, _ := procGetOpenFileNameW.Call(uintptr(unsafe.Pointer(&ofn)))
	if ret == 0 {
		return ""
	}
	return syscall.UTF16ToString(fileBuf[:])
}

func browseFolderDialog(hwnd uintptr) string {
	var displayBuf [260]uint16
	bi := BROWSEINFOW{
		HwndOwner:      hwnd,
		PszDisplayName: &displayBuf[0],
		LpszTitle:      utf16Ptr("请选择要添加的本地视频文件夹:"),
		UlFlags:        0x00000041,
	}
	pidl, _, _ := procSHBrowseFolderW.Call(uintptr(unsafe.Pointer(&bi)))
	if pidl == 0 {
		return ""
	}
	var pathBuf [260]uint16
	ok, _, _ := procSHGetPathFromID.Call(pidl, uintptr(unsafe.Pointer(&pathBuf[0])))
	if ok == 0 {
		return ""
	}
	return syscall.UTF16ToString(pathBuf[:])
}

func runWin32TrayAndGUI() {
	hAppInst, _, _ = procGetModuleHandleW.Call(0)
	appIcon = loadCustomIcon(hAppInst)
	hCursor, _, _ := procLoadCursorW.Call(0, 32512)
	uiFont = createUIFont(-13, 400)
	uiFontBold = createUIFont(-13, 700)

	// Register Main Window Class
	mainClass := utf16Ptr("TikTokLANTrayWndClass")
	wc := WNDCLASSEXW{
		CbSize:        uint32(unsafe.Sizeof(WNDCLASSEXW{})),
		LpfnWndProc:   syscall.NewCallback(wndProc),
		HInstance:     hAppInst,
		HIcon:         appIcon,
		HCursor:       hCursor,
		HbrBackground: 16,
		LpszClassName: mainClass,
		HIconSm:       appIcon,
	}
	procRegisterClassExW.Call(uintptr(unsafe.Pointer(&wc)))

	// Register Cloud Directory Browser Popup Class
	brwClass := utf16Ptr("TikTokLANCloudBrowserClass")
	wcBrw := WNDCLASSEXW{
		CbSize:        uint32(unsafe.Sizeof(WNDCLASSEXW{})),
		LpfnWndProc:   syscall.NewCallback(browserWndProc),
		HInstance:     hAppInst,
		HIcon:         appIcon,
		HCursor:       hCursor,
		HbrBackground: 16,
		LpszClassName: brwClass,
		HIconSm:       appIcon,
	}
	procRegisterClassExW.Call(uintptr(unsafe.Pointer(&wcBrw)))

	// Create hidden main settings window (starts silently in system tray)
	style := uintptr(WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX)
	mainHwnd, _, _ = procCreateWindowExW.Call(
		0,
		uintptr(unsafe.Pointer(mainClass)),
		uintptr(unsafe.Pointer(utf16Ptr("SpatialPlay / TikTokLAN 服务端管理 (端口: 25251)"))),
		style,
		220, 90, 770, 670,
		0, 0, hAppInst, 0,
	)

	if appIcon != 0 {
		procSendMessageW.Call(mainHwnd, WM_SETICON, 0, appIcon)
		procSendMessageW.Call(mainHwnd, WM_SETICON, 1, appIcon)
	}

	nid = NOTIFYICONDATAW{
		CbSize:           uint32(unsafe.Sizeof(NOTIFYICONDATAW{})),
		HWnd:             mainHwnd,
		UID:              1,
		UFlags:           NIF_MESSAGE | NIF_ICON | NIF_TIP,
		UCallbackMessage: WM_TRAYICON,
		HIcon:            appIcon,
	}
	tip, _ := syscall.UTF16FromString(fmt.Sprintf("SpatialPlay 服务端 (http://%s:%s)", getPrimaryLANIP(), ServerPort))
	copy(nid.SzTip[:], tip)
	procShellNotifyIconW.Call(NIM_ADD, uintptr(unsafe.Pointer(&nid)))

	var msg MSG
	for {
		ret, _, _ := procGetMessageW.Call(uintptr(unsafe.Pointer(&msg)), 0, 0, 0)
		if int32(ret) <= 0 {
			break
		}
		procTranslateMessage.Call(uintptr(unsafe.Pointer(&msg)))
		procDispatchMessageW.Call(uintptr(unsafe.Pointer(&msg)))
	}
}

func createChild(class, text string, style uintptr, x, y, w, h int, parent uintptr, id uintptr, font uintptr) uintptr {
	hwnd, _, _ := procCreateWindowExW.Call(
		0,
		uintptr(unsafe.Pointer(utf16Ptr(class))),
		uintptr(unsafe.Pointer(utf16Ptr(text))),
		WS_CHILD|WS_VISIBLE|style,
		uintptr(x), uintptr(y), uintptr(w), uintptr(h),
		parent, id, hAppInst, 0,
	)
	procSendMessageW.Call(hwnd, WM_SETFONT, font, 1)
	return hwnd
}

func refreshGUIDirList() {
	if mainHwnd != 0 {
		procPostMessageW.Call(mainHwnd, WM_REFRESH_UI, 0, 0)
	}
}

func refreshAllMainListsOnUIThread() {
	state.mu.RLock()
	dirs := append([]string(nil), state.RootDirs...)
	cfgs := append([]RcloneConfig(nil), state.RcloneConfigs...)
	srcs := append([]RcloneSource(nil), state.RcloneSources...)
	state.mu.RUnlock()

	// 1. Local directories
	if hListDirs != 0 {
		procSendMessageW.Call(hListDirs, LB_RESETCONTENT, 0, 0)
		for _, d := range dirs {
			procSendMessageW.Call(hListDirs, LB_ADDSTRING, 0, uintptr(unsafe.Pointer(utf16Ptr(d))))
		}
	}

	// 2. Rclone configs
	if hListRcConfigs != 0 {
		procSendMessageW.Call(hListRcConfigs, LB_RESETCONTENT, 0, 0)
		selIdx := -1
		for i, c := range cfgs {
			proxyTag := "[直连]"
			if strings.TrimSpace(c.Proxy) != "" {
				proxyTag = "[代理: " + c.Proxy + "]"
			}
			line := fmt.Sprintf("%s  %s  —  %s", c.Name, proxyTag, c.ConfigPath)
			procSendMessageW.Call(hListRcConfigs, LB_ADDSTRING, 0, uintptr(unsafe.Pointer(utf16Ptr(line))))
			if c.ID == selectedCfgID {
				selIdx = i
			}
		}
		if selIdx >= 0 {
			procSendMessageW.Call(hListRcConfigs, LB_SETCURSEL, uintptr(selIdx), 0)
		}
	}

	// 3. Rclone cloud sources
	if hListRcSources != 0 {
		procSendMessageW.Call(hListRcSources, LB_RESETCONTENT, 0, 0)
		cfgByID := make(map[string]RcloneConfig, len(cfgs))
		for _, c := range cfgs {
			cfgByID[c.ID] = c
		}
		for _, s := range srcs {
			proxyTag := "直连"
			if c, ok := cfgByID[s.ConfigID]; ok && strings.TrimSpace(c.Proxy) != "" {
				proxyTag = c.Proxy
			}
			rPath := s.RemotePath
			if rPath == "" {
				rPath = "/"
			}
			line := fmt.Sprintf("%s   (%s:%s)   [%s]", s.Label, s.Remote, rPath, proxyTag)
			procSendMessageW.Call(hListRcSources, LB_ADDSTRING, 0, uintptr(unsafe.Pointer(utf16Ptr(line))))
		}
	}

	updateGUIStatus()
}

func updateGUIStatus() {
	if hLblStatus == 0 {
		return
	}
	state.mu.RLock()
	total := len(state.Videos)
	watched := 0
	cloud := 0
	for _, v := range state.Videos {
		if v.Watched {
			watched++
		}
		if v.SourceType == "rclone" {
			cloud++
		}
	}
	state.mu.RUnlock()

	ip := getPrimaryLANIP()
	statusText := fmt.Sprintf("视频总数: %d（本地 %d / 网盘 %d · 已看 %d）  |  iPhone 地址: http://%s:%s", total, total-cloud, cloud, watched, ip, ServerPort)
	setControlText(hLblStatus, statusText)
}

func clearRcloneForm() {
	selectedCfgID = ""
	setControlText(hEditRcName, "")
	setControlText(hEditRcProxy, "")
	setControlText(hEditRcConf, "")
	setControlText(hEditRcExe, "")
	setControlText(hBtnRcSave, "添加 Rclone 配置")
	if hListRcConfigs != 0 {
		procSendMessageW.Call(hListRcConfigs, LB_SETCURSEL, ^uintptr(0), 0)
	}
}

func loadSelectedConfigIntoForm() {
	sel, _, _ := procSendMessageW.Call(hListRcConfigs, LB_GETCURSEL, 0, 0)
	idx := int32(sel)
	state.mu.RLock()
	defer state.mu.RUnlock()
	if idx < 0 || int(idx) >= len(state.RcloneConfigs) {
		return
	}
	c := state.RcloneConfigs[idx]
	selectedCfgID = c.ID
	setControlText(hEditRcName, c.Name)
	setControlText(hEditRcProxy, c.Proxy)
	setControlText(hEditRcConf, c.ConfigPath)
	setControlText(hEditRcExe, c.RcloneExe)
	setControlText(hBtnRcSave, "保存修改 (含代理)")
}

func saveRcloneConfigFromGUI(hwnd uintptr) {
	confPath := strings.TrimSpace(getControlText(hEditRcConf))
	if confPath == "" {
		showMsgBox(hwnd, "提示", "请先选择或输入 rclone.conf 配置文件路径。", MB_OK|MB_ICONWARNING)
		return
	}
	confPath = filepath.Clean(confPath)
	if info, err := os.Stat(confPath); err != nil || info.IsDir() {
		showMsgBox(hwnd, "路径无效", "找不到指定的 rclone.conf 配置文件:\n"+confPath, MB_OK|MB_ICONWARNING)
		return
	}

	exePath := strings.TrimSpace(getControlText(hEditRcExe))
	if _, err := resolveRcloneExe(exePath); err != nil {
		showMsgBox(hwnd, "未找到 rclone.exe", err.Error(), MB_OK|MB_ICONWARNING)
		return
	}

	name := strings.TrimSpace(getControlText(hEditRcName))
	if name == "" {
		name = strings.TrimSuffix(filepath.Base(confPath), filepath.Ext(confPath))
	}
	proxy := strings.TrimSpace(getControlText(hEditRcProxy))

	var savedID string
	isUpdate := selectedCfgID != ""

	state.mu.Lock()
	if isUpdate {
		found := false
		for i := range state.RcloneConfigs {
			if state.RcloneConfigs[i].ID == selectedCfgID {
				state.RcloneConfigs[i].Name = name
				state.RcloneConfigs[i].ConfigPath = confPath
				state.RcloneConfigs[i].RcloneExe = exePath
				state.RcloneConfigs[i].Proxy = proxy
				state.RcloneConfigs[i].Enabled = true
				savedID = state.RcloneConfigs[i].ID
				found = true
				break
			}
		}
		if !found {
			isUpdate = false
		}
	}
	if !isUpdate {
		cfg := RcloneConfig{
			ID:         makeShortID(fmt.Sprintf("%s|%d", confPath, time.Now().UnixNano())),
			Name:       name,
			RcloneExe:  exePath,
			ConfigPath: confPath,
			Proxy:      proxy,
			Enabled:    true,
		}
		state.RcloneConfigs = append(state.RcloneConfigs, cfg)
		savedID = cfg.ID
		selectedCfgID = cfg.ID
	}
	saveWatchedStateLocked()
	state.mu.Unlock()

	stopRcloneServersForConfig(savedID)
	refreshAllMainListsOnUIThread()
	go func() {
		_ = scanRcloneSources()
	}()
	if isUpdate {
		showMsgBox(hwnd, "已更新", "Rclone 配置及独立代理已保存生效。", MB_OK|MB_ICONINFORMATION)
	} else {
		showMsgBox(hwnd, "已添加", "Rclone 配置已添加！\n请点击「浏览选择网盘目录...」勾选要播放的网盘文件夹。", MB_OK|MB_ICONINFORMATION)
	}
}

func showTrayMenu(hwnd uintptr) {
	hMenu, _, _ := procCreatePopupMenu.Call()
	if hMenu == 0 {
		return
	}
	defer procDestroyMenu.Call(hMenu)

	ip := getPrimaryLANIP()
	addrLabel := fmt.Sprintf("iPhone 访问: http://%s:%s", ip, ServerPort)
	procAppendMenuW.Call(hMenu, MF_STRING, idMenuOpen, uintptr(unsafe.Pointer(utf16Ptr("打开服务端设置窗口 (本地 + 网盘管理)"))))
	procAppendMenuW.Call(hMenu, MF_STRING, idMenuOpen, uintptr(unsafe.Pointer(utf16Ptr(addrLabel))))
	procAppendMenuW.Call(hMenu, MF_STRING, idMenuRescan, uintptr(unsafe.Pointer(utf16Ptr("立即重新扫描本地与网盘视频"))))
	procAppendMenuW.Call(hMenu, MF_SEPARATOR, 0, 0)
	procAppendMenuW.Call(hMenu, MF_STRING, idMenuExit, uintptr(unsafe.Pointer(utf16Ptr("退出服务端"))))

	var pt POINT
	procGetCursorPos.Call(uintptr(unsafe.Pointer(&pt)))
	procSetForegroundWnd.Call(hwnd)
	procTrackPopupMenu.Call(hMenu, TPM_BOTTOMALIGN|TPM_LEFTALIGN, uintptr(pt.X), uintptr(pt.Y), 0, hwnd, 0)
}

// ============================================================================
// Main Window Procedure
// ============================================================================

func wndProc(hwnd uintptr, msg uint32, wParam, lParam uintptr) uintptr {
	switch msg {
	case WM_CREATE:
		// Top Status Bar
		hLblStatus = createChild("STATIC", "", 0, 16, 12, 720, 22, hwnd, idLblStatus, uiFontBold)

		// Section 1: Local Video Directories
		createChild("STATIC", "一、本地视频目录（支持多个文件夹，每 3 秒自动同步新增/删除）:", 0, 16, 38, 560, 20, hwnd, 0, uiFontBold)
		hListDirs = createChild("LISTBOX", "", WS_BORDER|WS_VSCROLL|LBS_NOTIFY|WS_TABSTOP, 16, 60, 564, 86, hwnd, idListDirs, uiFont)
		createChild("BUTTON", "浏览添加本地目录...", WS_TABSTOP, 592, 60, 146, 26, hwnd, idBtnBrowseLocal, uiFont)
		createChild("BUTTON", "移除选中本地目录", WS_TABSTOP, 592, 91, 146, 26, hwnd, idBtnRemoveLocal, uiFont)
		createChild("BUTTON", "重扫本地 + 网盘", WS_TABSTOP, 592, 122, 146, 26, hwnd, idBtnRescanAll, uiFont)

		hEditLocalPath = createChild("EDIT", "", WS_BORDER|ES_AUTOHSCROLL|WS_TABSTOP, 16, 152, 564, 24, hwnd, idEditLocalPath, uiFont)
		setCueBanner(hEditLocalPath, "或手动粘贴本地文件夹路径，例如 D:\\Videos")
		createChild("BUTTON", "添加本地路径", WS_TABSTOP, 592, 151, 146, 26, hwnd, idBtnAddLocalPath, uiFont)

		// Section 2: Rclone Configs (Multi-config + Independent Per-Config Proxy)
		createChild("STATIC", "二、Rclone 网盘配置（可添加多个 rclone.conf，每个配置独立设置代理或直连）:", 0, 16, 190, 720, 20, hwnd, 0, uiFontBold)
		hListRcConfigs = createChild("LISTBOX", "", WS_BORDER|WS_VSCROLL|LBS_NOTIFY|WS_TABSTOP, 16, 212, 564, 86, hwnd, idListRcConfigs, uiFont)
		createChild("BUTTON", "浏览选择网盘目录...", WS_TABSTOP, 592, 212, 146, 28, hwnd, idBtnRcBrowseDir, uiFontBold)
		createChild("BUTTON", "清空表单 (新建配置)", WS_TABSTOP, 592, 245, 146, 25, hwnd, idBtnRcNewForm, uiFont)
		createChild("BUTTON", "删除选中配置", WS_TABSTOP, 592, 274, 146, 25, hwnd, idBtnRcDeleteCfg, uiFont)

		// Config Form Inputs
		createChild("STATIC", "配置名称:", 0, 16, 309, 64, 20, hwnd, 0, uiFont)
		hEditRcName = createChild("EDIT", "", WS_BORDER|ES_AUTOHSCROLL|WS_TABSTOP, 82, 306, 210, 24, hwnd, idEditRcName, uiFont)
		setCueBanner(hEditRcName, "如: 海外网盘 / 国内直连")

		createChild("STATIC", "独立代理:", 0, 306, 309, 64, 20, hwnd, 0, uiFont)
		hEditRcProxy = createChild("EDIT", "", WS_BORDER|ES_AUTOHSCROLL|WS_TABSTOP, 372, 306, 366, 24, hwnd, idEditRcProxy, uiFont)
		setCueBanner(hEditRcProxy, "留空=直连；支持 http://127.0.0.1:7890 或 socks5://127.0.0.1:7890")

		createChild("STATIC", "配置文件:", 0, 16, 340, 64, 20, hwnd, 0, uiFont)
		hEditRcConf = createChild("EDIT", "", WS_BORDER|ES_AUTOHSCROLL|WS_TABSTOP, 82, 337, 498, 24, hwnd, idEditRcConfPath, uiFont)
		setCueBanner(hEditRcConf, "选择或输入 rclone.conf 完整路径")
		createChild("BUTTON", "选择 .conf 文件...", WS_TABSTOP, 592, 336, 146, 26, hwnd, idBtnRcPickConf, uiFont)

		createChild("STATIC", "rclone.exe:", 0, 16, 371, 64, 20, hwnd, 0, uiFont)
		hEditRcExe = createChild("EDIT", "", WS_BORDER|ES_AUTOHSCROLL|WS_TABSTOP, 82, 368, 356, 24, hwnd, idEditRcExePath, uiFont)
		setCueBanner(hEditRcExe, "可选，留空自动使用系统 PATH 中的 rclone.exe")
		createChild("BUTTON", "选择 exe...", WS_TABSTOP, 446, 367, 134, 26, hwnd, idBtnRcPickExe, uiFont)
		hBtnRcSave = createChild("BUTTON", "添加 Rclone 配置", WS_TABSTOP, 592, 367, 146, 26, hwnd, idBtnRcSaveCfg, uiFontBold)

		// Section 3: Selected Cloud Directories
		createChild("STATIC", "三、已选中的网盘视频目录（选中上方配置并点「浏览选择网盘目录...」可继续添加）:", 0, 16, 408, 720, 20, hwnd, 0, uiFontBold)
		hListRcSources = createChild("LISTBOX", "", WS_BORDER|WS_VSCROLL|LBS_NOTIFY|WS_TABSTOP, 16, 430, 564, 114, hwnd, idListRcSources, uiFont)
		createChild("BUTTON", "移除选中网盘目录", WS_TABSTOP, 592, 430, 146, 30, hwnd, idBtnRcRemoveSrc, uiFont)
		createChild("BUTTON", "立即刷新网盘视频", WS_TABSTOP, 592, 468, 146, 30, hwnd, idBtnRcRescanOnly, uiFont)

		// Footer: Auto-start & Hide to Tray
		hChkAuto = createChild("BUTTON", "开机自动启动（登录 Windows 时静默运行并驻留任务栏托盘）", BS_AUTOCHECKBOX|WS_TABSTOP, 16, 560, 460, 24, hwnd, idChkAutorun, uiFont)
		if isAutoStartEnabled() {
			procSendMessageW.Call(hChkAuto, BM_SETCHECK, BST_CHECKED, 0)
		}
		createChild("BUTTON", "隐藏窗口到托盘 (点 X 不退出)", WS_TABSTOP, 520, 556, 218, 32, hwnd, idBtnHide, uiFont)

		refreshAllMainListsOnUIThread()
		return 0

	case WM_REFRESH_UI:
		refreshAllMainListsOnUIThread()
		return 0

	case WM_COMMAND:
		id := int(wParam & 0xFFFF)
		code := int((wParam >> 16) & 0xFFFF)

		if id == idListRcConfigs {
			if code == LBN_SELCHANGE {
				loadSelectedConfigIntoForm()
				return 0
			}
			if code == LBN_DBLCLK {
				loadSelectedConfigIntoForm()
				openSelectedCloudBrowser(hwnd)
				return 0
			}
		}

		switch id {
		case idBtnBrowseLocal:
			folder := browseFolderDialog(hwnd)
			if folder != "" {
				state.mu.Lock()
				state.RootDirs = appendUniqueDir(state.RootDirs, folder)
				saveWatchedStateLocked()
				state.mu.Unlock()
				refreshAllMainListsOnUIThread()
				go scanLocalVideos()
			}
		case idBtnAddLocalPath:
			entered := getControlText(hEditLocalPath)
			if entered != "" {
				if info, err := os.Stat(entered); err == nil && info.IsDir() {
					state.mu.Lock()
					state.RootDirs = appendUniqueDir(state.RootDirs, filepath.Clean(entered))
					saveWatchedStateLocked()
					state.mu.Unlock()
					setControlText(hEditLocalPath, "")
					refreshAllMainListsOnUIThread()
					go scanLocalVideos()
				} else {
					showMsgBox(hwnd, "路径无效", "文件夹不存在或无法访问:\n"+entered, MB_OK|MB_ICONWARNING)
				}
			}
		case idBtnRemoveLocal:
			sel, _, _ := procSendMessageW.Call(hListDirs, LB_GETCURSEL, 0, 0)
			idx := int32(sel)
			state.mu.Lock()
			if idx >= 0 && int(idx) < len(state.RootDirs) {
				state.RootDirs = append(state.RootDirs[:idx], state.RootDirs[idx+1:]...)
				saveWatchedStateLocked()
			}
			state.mu.Unlock()
			refreshAllMainListsOnUIThread()
			go scanLocalVideos()

		case idBtnRcPickConf:
			picked := pickFileDialog(hwnd, "选择 rclone.conf 配置文件", []string{"Rclone 配置文件 (*.conf)", "*.conf", "所有文件 (*.*)", "*.*"})
			if picked != "" {
				setControlText(hEditRcConf, picked)
				if getControlText(hEditRcName) == "" {
					setControlText(hEditRcName, strings.TrimSuffix(filepath.Base(picked), filepath.Ext(picked)))
				}
			}
		case idBtnRcPickExe:
			picked := pickFileDialog(hwnd, "选择 rclone.exe 可执行文件", []string{"可执行文件 (*.exe)", "*.exe", "所有文件 (*.*)", "*.*"})
			if picked != "" {
				setControlText(hEditRcExe, picked)
			}
		case idBtnRcNewForm:
			clearRcloneForm()
		case idBtnRcSaveCfg:
			saveRcloneConfigFromGUI(hwnd)
		case idBtnRcDeleteCfg:
			sel, _, _ := procSendMessageW.Call(hListRcConfigs, LB_GETCURSEL, 0, 0)
			idx := int32(sel)
			state.mu.Lock()
			var removedID string
			if idx >= 0 && int(idx) < len(state.RcloneConfigs) {
				removedID = state.RcloneConfigs[idx].ID
				state.RcloneConfigs = append(state.RcloneConfigs[:idx], state.RcloneConfigs[idx+1:]...)
				nextSrcs := make([]RcloneSource, 0, len(state.RcloneSources))
				for _, s := range state.RcloneSources {
					if s.ConfigID != removedID {
						nextSrcs = append(nextSrcs, s)
					}
				}
				state.RcloneSources = nextSrcs
				saveWatchedStateLocked()
			}
			state.mu.Unlock()
			if removedID != "" {
				stopRcloneServersForConfig(removedID)
				if selectedCfgID == removedID {
					clearRcloneForm()
				}
				refreshAllMainListsOnUIThread()
				go func() { _ = scanRcloneSources() }()
			}
		case idBtnRcBrowseDir:
			openSelectedCloudBrowser(hwnd)

		case idBtnRcRemoveSrc:
			sel, _, _ := procSendMessageW.Call(hListRcSources, LB_GETCURSEL, 0, 0)
			idx := int32(sel)
			state.mu.Lock()
			if idx >= 0 && int(idx) < len(state.RcloneSources) {
				state.RcloneSources = append(state.RcloneSources[:idx], state.RcloneSources[idx+1:]...)
				saveWatchedStateLocked()
			}
			state.mu.Unlock()
			refreshAllMainListsOnUIThread()
			go func() { _ = scanRcloneSources() }()

		case idBtnRcRescanOnly:
			setControlText(hLblStatus, "正在刷新网盘视频目录，请稍候...")
			go func() {
				_ = scanRcloneSources()
				refreshGUIDirList()
			}()

		case idBtnRescanAll, idMenuRescan:
			setControlText(hLblStatus, "正在重新扫描本地与网盘视频...")
			go func() {
				scanLocalVideos()
				_ = scanRcloneSources()
				refreshGUIDirList()
			}()

		case idChkAutorun:
			checked, _, _ := procSendMessageW.Call(hChkAuto, BM_GETCHECK, 0, 0)
			setAutoStart(checked == BST_CHECKED)
		case idBtnHide:
			procShowWindow.Call(hwnd, SW_HIDE)
		case idMenuOpen:
			refreshAllMainListsOnUIThread()
			procShowWindow.Call(hwnd, SW_RESTORE)
			procShowWindow.Call(hwnd, SW_SHOW)
			procSetForegroundWnd.Call(hwnd)
		case idMenuExit:
			stopAllRcloneServers()
			procShellNotifyIconW.Call(NIM_DELETE, uintptr(unsafe.Pointer(&nid)))
			os.Exit(0)
		}
		return 0

	case WM_TRAYICON:
		switch lParam {
		case WM_LBUTTONUP, WM_LBUTTONDBLCLK:
			go scanLocalVideos()
			refreshAllMainListsOnUIThread()
			procShowWindow.Call(hwnd, SW_RESTORE)
			procShowWindow.Call(hwnd, SW_SHOW)
			procSetForegroundWnd.Call(hwnd)
		case WM_RBUTTONUP:
			showTrayMenu(hwnd)
		}
		return 0

	case WM_CLOSE:
		procShowWindow.Call(hwnd, SW_HIDE)
		return 0
	}

	ret, _, _ := procDefWindowProcW.Call(hwnd, uintptr(msg), wParam, lParam)
	return ret
}

// ============================================================================
// Native Win32 Rclone Cloud Directory Browser Window
// ============================================================================

func openSelectedCloudBrowser(parent uintptr) {
	sel, _, _ := procSendMessageW.Call(hListRcConfigs, LB_GETCURSEL, 0, 0)
	idx := int32(sel)
	state.mu.RLock()
	var cfg RcloneConfig
	valid := idx >= 0 && int(idx) < len(state.RcloneConfigs)
	if valid {
		cfg = state.RcloneConfigs[idx]
	}
	state.mu.RUnlock()

	if !valid {
		showMsgBox(parent, "请先选择配置", "请先在「Rclone 网盘配置」列表中选中一个配置，再浏览其网盘目录。", MB_OK|MB_ICONINFORMATION)
		return
	}

	remotes, err := parseRcloneConfRemotes(cfg)
	if err != nil || len(remotes) == 0 {
		msg := "未在该配置文件中找到可用的网盘节点。"
		if err != nil {
			msg = err.Error()
		}
		showMsgBox(parent, "读取配置失败", msg, MB_OK|MB_ICONWARNING)
		return
	}

	if brwHwnd != 0 {
		procDestroyWindow.Call(brwHwnd)
		brwHwnd = 0
	}

	brwMu.Lock()
	brwConfig = cfg
	brwRemotes = remotes
	brwRemoteName = remotes[0].Name
	brwCurrentPath = ""
	brwEntries = nil
	brwResultErr = ""
	brwMu.Unlock()

	proxyDesc := "直连"
	if strings.TrimSpace(cfg.Proxy) != "" {
		proxyDesc = "代理: " + cfg.Proxy
	}
	title := fmt.Sprintf("浏览网盘目录 — %s (%s)", cfg.Name, proxyDesc)
	style := uintptr(WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_VISIBLE)
	brwHwnd, _, _ = procCreateWindowExW.Call(
		0,
		uintptr(unsafe.Pointer(utf16Ptr("TikTokLANCloudBrowserClass"))),
		uintptr(unsafe.Pointer(utf16Ptr(title))),
		style,
		320, 150, 580, 480,
		parent, 0, hAppInst, 0,
	)
	if appIcon != 0 {
		procSendMessageW.Call(brwHwnd, WM_SETICON, 0, appIcon)
	}
	procSetForegroundWnd.Call(brwHwnd)
}

func triggerAsyncCloudBrowse(remote, subPath string) {
	brwMu.Lock()
	brwRemoteName = remote
	brwCurrentPath = strings.Trim(strings.ReplaceAll(subPath, "\\", "/"), "/")
	brwReqSeq++
	seq := brwReqSeq
	cfg := brwConfig
	curPath := brwCurrentPath
	brwMu.Unlock()

	setControlText(hBrwLblPath, fmt.Sprintf("%s:/%s", remote, curPath))
	setControlText(hBrwLblStatus, "正在通过 rclone 读取网盘目录，请稍候...")
	procSendMessageW.Call(hBrwListDirs, LB_RESETCONTENT, 0, 0)

	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
		defer cancel()
		entries, err := browseRcloneDir(ctx, cfg, remote, curPath)

		brwMu.Lock()
		if seq != brwReqSeq {
			brwMu.Unlock()
			return
		}
		brwEntries = entries
		if err != nil {
			brwResultErr = err.Error()
		} else {
			brwResultErr = ""
		}
		targetWnd := brwHwnd
		brwMu.Unlock()

		if targetWnd != 0 {
			procPostMessageW.Call(targetWnd, WM_BROWSE_RESULT, uintptr(seq), 0)
		}
	}()
}

func addCloudDirSourceFromBrowser(hwnd uintptr, remotePath, shortName string) {
	brwMu.Lock()
	cfg := brwConfig
	remote := brwRemoteName
	brwMu.Unlock()

	rPath := strings.Trim(strings.ReplaceAll(strings.TrimSpace(remotePath), "\\", "/"), "/")
	label := fmt.Sprintf("%s · %s", cfg.Name, shortName)
	if shortName == "" {
		if rPath == "" {
			label = fmt.Sprintf("%s · %s", cfg.Name, remote)
		} else {
			label = fmt.Sprintf("%s · %s", cfg.Name, path.Base(rPath))
		}
	}

	state.mu.Lock()
	dup := false
	for _, s := range state.RcloneSources {
		if s.ConfigID == cfg.ID && strings.EqualFold(s.Remote, remote) && strings.EqualFold(s.RemotePath, rPath) {
			dup = true
			break
		}
	}
	if !dup {
		state.RcloneSources = append(state.RcloneSources, RcloneSource{
			ID:         makeShortID(fmt.Sprintf("%s|%s|%s|%d", cfg.ID, remote, rPath, time.Now().UnixNano())),
			ConfigID:   cfg.ID,
			Remote:     remote,
			RemotePath: rPath,
			Label:      label,
			Enabled:    true,
		})
		saveWatchedStateLocked()
	}
	state.mu.Unlock()

	refreshGUIDirList()
	go func() {
		_ = scanRcloneSources()
		refreshGUIDirList()
	}()

	if dup {
		setControlText(hBrwLblStatus, "该网盘目录已在列表中。")
	} else {
		setControlText(hBrwLblStatus, "已添加目录「"+label+"」，正在后台扫描网盘视频...")
	}
}

func browserWndProc(hwnd uintptr, msg uint32, wParam, lParam uintptr) uintptr {
	switch msg {
	case WM_CREATE:
		createChild("STATIC", "选择网盘节点 (Remote):", 0, 14, 15, 148, 20, hwnd, 0, uiFontBold)
		hBrwCombo = createChild("COMBOBOX", "", CBS_DROPDOWNLIST|WS_VSCROLL|WS_TABSTOP, 166, 11, 386, 220, hwnd, idBrwComboRemote, uiFont)

		hBrwLblPath = createChild("STATIC", "/", 0, 14, 47, 360, 22, hwnd, idBrwLblPath, uiFont)
		createChild("BUTTON", "返回上级", WS_TABSTOP, 382, 43, 82, 26, hwnd, idBrwBtnUp, uiFont)
		createChild("BUTTON", "刷新目录", WS_TABSTOP, 470, 43, 82, 26, hwnd, idBrwBtnRefresh, uiFont)

		createChild("STATIC", "子文件夹列表（双击进入下一级目录）:", 0, 14, 76, 300, 18, hwnd, 0, uiFont)
		hBrwListDirs = createChild("LISTBOX", "", WS_BORDER|WS_VSCROLL|LBS_NOTIFY|WS_TABSTOP, 14, 98, 538, 250, hwnd, idBrwListDirs, uiFont)

		createChild("BUTTON", "添加当前目录到视频库", WS_TABSTOP, 14, 358, 178, 32, hwnd, idBrwBtnAddCur, uiFontBold)
		createChild("BUTTON", "添加选中子目录到视频库", WS_TABSTOP, 202, 358, 194, 32, hwnd, idBrwBtnAddSel, uiFont)
		createChild("BUTTON", "关闭窗口", WS_TABSTOP, 452, 358, 100, 32, hwnd, idBrwBtnClose, uiFont)

		hBrwLblStatus = createChild("STATIC", "准备就绪", 0, 14, 402, 538, 22, hwnd, idBrwLblStatus, uiFont)

		brwMu.Lock()
		remotes := append([]RcloneRemoteInfo(nil), brwRemotes...)
		firstRemote := brwRemoteName
		brwMu.Unlock()

		for _, r := range remotes {
			label := r.Name
			if r.Type != "" {
				label = fmt.Sprintf("%s  (%s)", r.Name, r.Type)
			}
			procSendMessageW.Call(hBrwCombo, CB_ADDSTRING, 0, uintptr(unsafe.Pointer(utf16Ptr(label))))
		}
		if len(remotes) > 0 {
			procSendMessageW.Call(hBrwCombo, CB_SETCURSEL, 0, 0)
			triggerAsyncCloudBrowse(firstRemote, "")
		}
		return 0

	case WM_BROWSE_RESULT:
		brwMu.Lock()
		entries := append([]RcloneBrowseEntry(nil), brwEntries...)
		errMsg := brwResultErr
		brwMu.Unlock()

		procSendMessageW.Call(hBrwListDirs, LB_RESETCONTENT, 0, 0)
		if errMsg != "" {
			setControlText(hBrwLblStatus, "读取失败: "+errMsg)
			return 0
		}
		for _, e := range entries {
			procSendMessageW.Call(hBrwListDirs, LB_ADDSTRING, 0, uintptr(unsafe.Pointer(utf16Ptr("📁  "+e.Name))))
		}
		if len(entries) == 0 {
			setControlText(hBrwLblStatus, "当前目录下没有子文件夹，可直接点击「添加当前目录到视频库」。")
		} else {
			setControlText(hBrwLblStatus, fmt.Sprintf("已加载 %d 个子文件夹（双击进入，或直接选用）。", len(entries)))
		}
		return 0

	case WM_COMMAND:
		id := int(wParam & 0xFFFF)
		code := int((wParam >> 16) & 0xFFFF)

		if id == idBrwComboRemote && code == CBN_SELCHANGE {
			sel, _, _ := procSendMessageW.Call(hBrwCombo, CB_GETCURSEL, 0, 0)
			idx := int32(sel)
			brwMu.Lock()
			valid := idx >= 0 && int(idx) < len(brwRemotes)
			var rName string
			if valid {
				rName = brwRemotes[idx].Name
			}
			brwMu.Unlock()
			if valid {
				triggerAsyncCloudBrowse(rName, "")
			}
			return 0
		}

		if id == idBrwListDirs && code == LBN_DBLCLK {
			sel, _, _ := procSendMessageW.Call(hBrwListDirs, LB_GETCURSEL, 0, 0)
			idx := int32(sel)
			brwMu.Lock()
			valid := idx >= 0 && int(idx) < len(brwEntries)
			var rName, nextPath string
			if valid {
				rName = brwRemoteName
				nextPath = brwEntries[idx].Path
			}
			brwMu.Unlock()
			if valid {
				triggerAsyncCloudBrowse(rName, nextPath)
			}
			return 0
		}

		switch id {
		case idBrwBtnUp:
			brwMu.Lock()
			rName := brwRemoteName
			cur := brwCurrentPath
			brwMu.Unlock()
			if cur != "" {
				parts := strings.Split(cur, "/")
				parts = parts[:len(parts)-1]
				triggerAsyncCloudBrowse(rName, strings.Join(parts, "/"))
			}
		case idBrwBtnRefresh:
			brwMu.Lock()
			rName := brwRemoteName
			cur := brwCurrentPath
			brwMu.Unlock()
			triggerAsyncCloudBrowse(rName, cur)
		case idBrwBtnAddCur:
			brwMu.Lock()
			cur := brwCurrentPath
			brwMu.Unlock()
			addCloudDirSourceFromBrowser(hwnd, cur, "")
		case idBrwBtnAddSel:
			sel, _, _ := procSendMessageW.Call(hBrwListDirs, LB_GETCURSEL, 0, 0)
			idx := int32(sel)
			brwMu.Lock()
			valid := idx >= 0 && int(idx) < len(brwEntries)
			var p, n string
			if valid {
				p = brwEntries[idx].Path
				n = brwEntries[idx].Name
			}
			brwMu.Unlock()
			if !valid {
				showMsgBox(hwnd, "提示", "请先在列表中单击选中一个子文件夹。", MB_OK|MB_ICONINFORMATION)
				return 0
			}
			addCloudDirSourceFromBrowser(hwnd, p, n)
		case idBrwBtnClose:
			procDestroyWindow.Call(hwnd)
		}
		return 0

	case WM_DESTROY:
		brwHwnd = 0
		return 0
	}

	ret, _, _ := procDefWindowProcW.Call(hwnd, uintptr(msg), wParam, lParam)
	return ret
}
