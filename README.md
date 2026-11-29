# SpatialPlay

Windows 11 Native Acrylic LAN & Cloud (Rclone) video server + native iOS client (`MPVKit`).

## Components

- **Windows Server (`server/`)**: Single-file .NET WPF + Kestrel tray application with Win11 native DWM Acrylic Light/Dark UI, local directory watching, Rclone multi-config/per-config proxy VFS streaming, automatic `rclone.exe` updater, Bonjour/mDNS + UDP broadcast LAN discovery, and embedded PWA.
- **iOS Client (`ios/`)**: SwiftUI + UIKit vertical feed powered by `MPVKit` (`libmpv` + MoltenVK + VideoToolbox hardware decoding).
- **CI Build (`.github/workflows/build-ios.yml`)**: Automatically builds and publishes versioned unsigned `SpatialPlay.ipa` to GitHub Releases on `macos-latest`.
