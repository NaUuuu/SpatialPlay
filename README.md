# SpatialPlay

LAN & Cloud (Rclone) short-video server for Windows + native iOS client (`MPVKit`).

## Components

- **Windows Server (`*.go`)**: Lightweight single-file Win32 tray app with local directory watching, Rclone multi-config/per-config proxy streaming, Bonjour/mDNS discovery, and built-in PWA.
- **iOS Client (`ios/`)**: SwiftUI + UIKit vertical feed powered by `MPVKit` (`libmpv` + MoltenVK + VideoToolbox hardware decoding).
- **CI Build (`.github/workflows/build-ios.yml`)**: Automatically builds an unsigned `.ipa` artifact on `macos-latest` via XcodeGen.
