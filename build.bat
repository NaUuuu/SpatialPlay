@echo off
setlocal EnableDelayedExpansion

echo ============================================================
echo   Building TikTokLAN Video Server for Windows (amd64)
echo ============================================================

:: Stop running instance in tray if any
taskkill /F /IM TikTokLAN.exe >nul 2>nul

:: Configure local mixed proxy on port 7890 (HTTP + SOCKS5)
set HTTP_PROXY=http://127.0.0.1:7890
set HTTPS_PROXY=http://127.0.0.1:7890
set ALL_PROXY=socks5://127.0.0.1:7890
set GOPROXY=https://proxy.golang.org,direct

where go >nul 2>nul
if %ERRORLEVEL% neq 0 (
    echo [ERROR] Go compiler not found in PATH.
    pause
    exit /b 1
)

if not exist go.mod (
    echo [INFO] Initializing go.mod...
    go mod init tiktoklan
)

if exist icon.ico (
    echo [INFO] Found icon.ico. Embedding custom icon into EXE...
    for /f "delims=" %%i in ('go env GOPATH') do set GOPATH_DIR=%%i
    if not exist "!GOPATH_DIR!\bin\rsrc.exe" (
        echo [INFO] Downloading rsrc tool via proxy 127.0.0.1:7890...
        go install github.com/akavel/rsrc@latest
    )
    if exist "!GOPATH_DIR!\bin\rsrc.exe" (
        "!GOPATH_DIR!\bin\rsrc.exe" -ico icon.ico -arch amd64 -o rsrc.syso
        echo [INFO] Custom icon resource rsrc.syso generated.
    )
)

echo [INFO] Compiling TikTokLAN.exe (GUI + System Tray mode)...
set GOOS=windows
set GOARCH=amd64
go build -trimpath -ldflags="-s -w -H=windowsgui" -o TikTokLAN.exe .

if %ERRORLEVEL% neq 0 (
    echo [ERROR] Build failed!
    pause
    exit /b 1
)

if exist rsrc.syso del /q rsrc.syso

echo ============================================================
echo   [SUCCESS] Built TikTokLAN.exe successfully! (Port: 25251)
echo ============================================================
pause
