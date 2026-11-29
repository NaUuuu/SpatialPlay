package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"syscall"
	"unsafe"

	"github.com/jchv/go-webview2"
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
// Pure Win32 System Tray + Modern Windows 11 WebView2 Desktop Window
// ============================================================================

var (
	user32                  = syscall.NewLazyDLL("user32.dll")
	shell32                 = syscall.NewLazyDLL("shell32.dll")
	kernel32                = syscall.NewLazyDLL("kernel32.dll")
	comdlg32                = syscall.NewLazyDLL("comdlg32.dll")
	dwmapi                  = syscall.NewLazyDLL("dwmapi.dll")
	procRegisterClassExW    = user32.NewProc("RegisterClassExW")
	procCreateWindowExW     = user32.NewProc("CreateWindowExW")
	procDefWindowProcW      = user32.NewProc("DefWindowProcW")
	procCallWindowProcW     = user32.NewProc("CallWindowProcW")
	procSetWindowLongPtrW   = user32.NewProc("SetWindowLongPtrW")
	procShowWindow          = user32.NewProc("ShowWindow")
	procSetForegroundWnd    = user32.NewProc("SetForegroundWindow")
	procSendMessageW        = user32.NewProc("SendMessageW")
	procCreatePopupMenu     = user32.NewProc("CreatePopupMenu")
	procAppendMenuW         = user32.NewProc("AppendMenuW")
	procTrackPopupMenu      = user32.NewProc("TrackPopupMenu")
	procDestroyMenu         = user32.NewProc("DestroyMenu")
	procGetCursorPos        = user32.NewProc("GetCursorPos")
	procLoadIconW           = user32.NewProc("LoadIconW")
	procLoadImageW          = user32.NewProc("LoadImageW")
	procLoadCursorW         = user32.NewProc("LoadCursorW")
	procShellNotifyIconW    = shell32.NewProc("Shell_NotifyIconW")
	procExtractIconW        = shell32.NewProc("ExtractIconW")
	procSHBrowseFolderW     = shell32.NewProc("SHBrowseForFolderW")
	procSHGetPathFromID     = shell32.NewProc("SHGetPathFromIDListW")
	procGetModuleHandleW    = kernel32.NewProc("GetModuleHandleW")
	procGetOpenFileNameW    = comdlg32.NewProc("GetOpenFileNameW")
	procDwmSetWindowAttr    = dwmapi.NewProc("DwmSetWindowAttribute")
)

const (
	WM_CLOSE         = 0x0010
	WM_COMMAND       = 0x0111
	WM_SETICON       = 0x0080
	WM_USER          = 0x0400
	WM_TRAYICON      = WM_USER + 1
	WM_LBUTTONUP     = 0x0202
	WM_LBUTTONDBLCLK = 0x0203
	WM_RBUTTONUP     = 0x0205

	SW_HIDE    = 0
	SW_SHOW    = 5
	SW_RESTORE = 9

	NIM_ADD     = 0x00000000
	NIM_DELETE  = 0x00000002
	NIF_MESSAGE = 0x00000001
	NIF_ICON    = 0x00000002
	NIF_TIP     = 0x00000004

	TPM_BOTTOMALIGN = 0x0020
	TPM_LEFTALIGN   = 0x0000
	MF_STRING       = 0x00000000
	MF_SEPARATOR    = 0x00000800

	OFN_FILEMUSTEXIST = 0x00001000
	OFN_PATHMUSTEXIST = 0x00000800
	OFN_NOCHANGEDIR   = 0x00000008

	DWMWA_USE_IMMERSIVE_DARK_MODE = 20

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
	trayHwnd   uintptr
	wvHwnd     uintptr
	oldWvProc  uintptr
	wvInstance webview2.WebView
	appIcon    uintptr
	nid        NOTIFYICONDATAW
)

func utf16Ptr(s string) *uint16 {
	p, _ := syscall.UTF16PtrFromString(s)
	return p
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

func showDesktopWindow() {
	if wvHwnd == 0 {
		return
	}
	procShowWindow.Call(wvHwnd, SW_RESTORE)
	procShowWindow.Call(wvHwnd, SW_SHOW)
	procSetForegroundWnd.Call(wvHwnd)
}

func hideDesktopWindow() {
	if wvHwnd == 0 {
		return
	}
	procShowWindow.Call(wvHwnd, SW_HIDE)
}

func wvSubclassProc(hwnd uintptr, msg uint32, wParam, lParam uintptr) uintptr {
	if msg == WM_CLOSE {
		procShowWindow.Call(hwnd, SW_HIDE)
		return 0
	}
	ret, _, _ := procCallWindowProcW.Call(oldWvProc, hwnd, uintptr(msg), wParam, lParam)
	return ret
}

func trayWndProc(hwnd uintptr, msg uint32, wParam, lParam uintptr) uintptr {
	switch msg {
	case WM_TRAYICON:
		switch lParam {
		case WM_LBUTTONUP, WM_LBUTTONDBLCLK:
			go scanLocalVideos()
			showDesktopWindow()
		case WM_RBUTTONUP:
			showTrayMenu(hwnd)
		}
		return 0

	case WM_COMMAND:
		switch int(wParam & 0xFFFF) {
		case idMenuOpen:
			showDesktopWindow()
		case idMenuRescan:
			go func() {
				scanLocalVideos()
				_ = scanRcloneSources()
			}()
		case idMenuExit:
			stopAllRcloneServers()
			procShellNotifyIconW.Call(NIM_DELETE, uintptr(unsafe.Pointer(&nid)))
			if wvInstance != nil {
				wvInstance.Terminate()
			}
			os.Exit(0)
		}
		return 0
	}

	ret, _, _ := procDefWindowProcW.Call(hwnd, uintptr(msg), wParam, lParam)
	return ret
}

func showTrayMenu(hwnd uintptr) {
	hMenu, _, _ := procCreatePopupMenu.Call()
	if hMenu == 0 {
		return
	}
	defer procDestroyMenu.Call(hMenu)

	ip := getPrimaryLANIP()
	addrLabel := fmt.Sprintf("iPhone 地址: http://%s:%s", ip, ServerPort)
	procAppendMenuW.Call(hMenu, MF_STRING, idMenuOpen, uintptr(unsafe.Pointer(utf16Ptr("打开 SpatialPlay 服务端控制台"))))
	procAppendMenuW.Call(hMenu, MF_STRING, idMenuOpen, uintptr(unsafe.Pointer(utf16Ptr(addrLabel))))
	procAppendMenuW.Call(hMenu, MF_STRING, idMenuRescan, uintptr(unsafe.Pointer(utf16Ptr("立即重新扫描本地与网盘"))))
	procAppendMenuW.Call(hMenu, MF_SEPARATOR, 0, 0)
	procAppendMenuW.Call(hMenu, MF_STRING, idMenuExit, uintptr(unsafe.Pointer(utf16Ptr("退出服务端"))))

	var pt POINT
	procGetCursorPos.Call(uintptr(unsafe.Pointer(&pt)))
	procSetForegroundWnd.Call(hwnd)
	procTrackPopupMenu.Call(hMenu, TPM_BOTTOMALIGN|TPM_LEFTALIGN, uintptr(pt.X), uintptr(pt.Y), 0, hwnd, 0)
}

func runWin32TrayAndGUI() {
	hInst, _, _ := procGetModuleHandleW.Call(0)
	appIcon = loadCustomIcon(hInst)
	hCursor, _, _ := procLoadCursorW.Call(0, 32512)

	// 1. Register invisible message window for System Tray icon
	trayClass := utf16Ptr("SpatialPlayTrayHostClass")
	wc := WNDCLASSEXW{
		CbSize:        uint32(unsafe.Sizeof(WNDCLASSEXW{})),
		LpfnWndProc:   syscall.NewCallback(trayWndProc),
		HInstance:     hInst,
		HIcon:         appIcon,
		HCursor:       hCursor,
		LpszClassName: trayClass,
		HIconSm:       appIcon,
	}
	procRegisterClassExW.Call(uintptr(unsafe.Pointer(&wc)))

	trayHwnd, _, _ = procCreateWindowExW.Call(
		0, uintptr(unsafe.Pointer(trayClass)), uintptr(unsafe.Pointer(utf16Ptr("SpatialPlayTray"))),
		0, 0, 0, 0, 0, 0, 0, hInst, 0,
	)

	nid = NOTIFYICONDATAW{
		CbSize:           uint32(unsafe.Sizeof(NOTIFYICONDATAW{})),
		HWnd:             trayHwnd,
		UID:              1,
		UFlags:           NIF_MESSAGE | NIF_ICON | NIF_TIP,
		UCallbackMessage: WM_TRAYICON,
		HIcon:            appIcon,
	}
	tip, _ := syscall.UTF16FromString(fmt.Sprintf("SpatialPlay 服务端 (http://%s:%s)", getPrimaryLANIP(), ServerPort))
	copy(nid.SzTip[:], tip)
	procShellNotifyIconW.Call(NIM_ADD, uintptr(unsafe.Pointer(&nid)))

	// 2. Create modern Windows 11 WebView2 desktop settings window (hidden on startup!)
	dataDir := filepath.Join(state.ExeDir, "webview_data")
	_ = os.MkdirAll(dataDir, 0755)

	w := webview2.NewWithOptions(webview2.WebViewOptions{
		Debug:     false,
		AutoFocus: true,
		DataPath:  dataDir,
		WindowOptions: webview2.WindowOptions{
			Title:  "SpatialPlay 服务端控制台",
			Width:  980,
			Height: 680,
			Center: true,
		},
	})
	if w == nil {
		// Fallback empty message loop if WebView2 unavailable
		select {}
	}
	wvInstance = w
	defer w.Destroy()

	wvHwnd = uintptr(w.Window())

	// Hide immediately so app boots silently into System Tray
	procShowWindow.Call(wvHwnd, SW_HIDE)

	// Enable Windows 11 Dark Title Bar + Custom Icon
	var dark int32 = 1
	procDwmSetWindowAttr.Call(wvHwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, uintptr(unsafe.Pointer(&dark)), unsafe.Sizeof(dark))
	if appIcon != 0 {
		procSendMessageW.Call(wvHwnd, WM_SETICON, 0, appIcon)
		procSendMessageW.Call(wvHwnd, WM_SETICON, 1, appIcon)
	}

	// Subclass WM_CLOSE to hide window to tray instead of exiting
	gwlpWndProc := ^uintptr(3) // -4 (GWLP_WNDPROC)
	oldWvProc, _, _ = procSetWindowLongPtrW.Call(wvHwnd, gwlpWndProc, syscall.NewCallback(wvSubclassProc))

	w.Navigate("http://127.0.0.1:" + ServerPort + "/desktop")
	w.Run()
}

// ============================================================================
// Native File & Folder Pickers + Desktop Control APIs
// ============================================================================

func browseFolderDialog(owner uintptr) string {
	var displayBuf [260]uint16
	bi := BROWSEINFOW{
		HwndOwner:      owner,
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

func pickFileDialog(owner uintptr, title string, filterPairs []string) string {
	var filterU16 []uint16
	for _, s := range filterPairs {
		u, _ := syscall.UTF16FromString(s)
		filterU16 = append(filterU16, u...)
	}
	filterU16 = append(filterU16, 0)

	var fileBuf [1024]uint16
	ofn := OPENFILENAMEW{
		LStructSize: uint32(unsafe.Sizeof(OPENFILENAMEW{})),
		HwndOwner:   owner,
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

func refreshGUIDirList() {}
func updateGUIStatus()   {}

func handleDesktopPickFolder(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	ch := make(chan string, 1)
	if wvInstance != nil {
		wvInstance.Dispatch(func() {
			ch <- browseFolderDialog(wvHwnd)
		})
	} else {
		ch <- browseFolderDialog(0)
	}
	_ = json.NewEncoder(w).Encode(map[string]interface{}{"path": <-ch})
}

func handleDesktopPickFile(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	var req struct {
		Kind string `json:"kind"`
	}
	_ = json.NewDecoder(r.Body).Decode(&req)

	title := "选择 rclone.conf 配置文件"
	filters := []string{"Rclone 配置文件 (*.conf)", "*.conf", "所有文件 (*.*)", "*.*"}
	if req.Kind == "exe" {
		title = "选择 rclone.exe 可执行文件"
		filters = []string{"可执行文件 (*.exe)", "*.exe", "所有文件 (*.*)", "*.*"}
	}

	ch := make(chan string, 1)
	if wvInstance != nil {
		wvInstance.Dispatch(func() {
			ch <- pickFileDialog(wvHwnd, title, filters)
		})
	} else {
		ch <- pickFileDialog(0, title, filters)
	}
	_ = json.NewEncoder(w).Encode(map[string]interface{}{"path": <-ch})
}

func handleDesktopAutoStart(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	if r.Method == http.MethodPost {
		var req struct {
			Enabled bool `json:"enabled"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err == nil {
			setAutoStart(req.Enabled)
		}
	}
	_ = json.NewEncoder(w).Encode(map[string]interface{}{"enabled": isAutoStartEnabled()})
}

func handleDesktopHide(w http.ResponseWriter, r *http.Request) {
	if wvInstance != nil {
		wvInstance.Dispatch(func() {
			hideDesktopWindow()
		})
	}
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	_ = json.NewEncoder(w).Encode(map[string]interface{}{"ok": true})
}
