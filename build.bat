@echo off
setlocal EnableDelayedExpansion

echo ============================================================
echo   Building SpatialPlay Server (Win11 Native Acrylic WPF)
echo ============================================================

taskkill /F /IM TikTokLAN.exe >nul 2>nul

where dotnet >nul 2>nul
if %ERRORLEVEL% neq 0 (
    echo [ERROR] .NET SDK not found in PATH.
    exit /b 1
)

for /f "tokens=1 delims=." %%v in ('dotnet --version') do set DOTNET_MAJOR=%%v
echo [INFO] Detected .NET SDK major version: !DOTNET_MAJOR!

if exist server\obj rmdir /s /q server\obj
if exist server\bin rmdir /s /q server\bin

powershell -NoProfile -Command "$p='server\SpatialPlayServer.csproj'; $c=Get-Content $p -Raw; $c=$c -replace '<TargetFramework>net[0-9]+\.0-windows</TargetFramework>', '<TargetFramework>net!DOTNET_MAJOR!.0-windows</TargetFramework>'; Set-Content $p $c -NoNewline"

echo [INFO] Publishing single-file TikTokLAN.exe (net!DOTNET_MAJOR!.0-windows)...
dotnet publish server\SpatialPlayServer.csproj -c Release -r win-x64 --self-contained false -p:PublishSingleFile=true -p:DebugType=None -p:DebugSymbols=false -o server\out
if %ERRORLEVEL% neq 0 (
    echo [ERROR] Build failed!
    exit /b 1
)

copy /Y server\out\TikTokLAN.exe TikTokLAN.exe >nul
rmdir /s /q server\out

:: Notify Windows Explorer/Taskbar to refresh cached icon
powershell -NoProfile -Command "Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public class IconRef { [DllImport(\"shell32.dll\")] public static extern void SHChangeNotify(int e, int f, IntPtr i1, IntPtr i2); }'; [IconRef]::SHChangeNotify(0x08000000, 0x0000, [IntPtr]::Zero, [IntPtr]::Zero)"

echo ============================================================
echo   [SUCCESS] Built TikTokLAN.exe successfully!
echo ============================================================
