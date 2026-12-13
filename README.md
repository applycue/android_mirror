# Android Mirror for macOS

[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)
[![Platform](https://img.shields.io/badge/Platform-macOS_14%2B-black.svg)](#prerequisites)
[![Swift](https://img.shields.io/badge/Swift-5.10_%7C_6.0-orange.svg)](Package.swift)

A native, low-latency USB screen mirroring and device control application for macOS. Built with **SwiftUI + AppKit**, hardware **Apple VideoToolbox** H.264 decoding, zero-copy **IOSurface** GPU rendering, and a lightweight on-device Android agent (`app_process` + `MediaCodec` + `InputManager`).

---

## Highlights

- **60 FPS Hardware Video Over USB**: Encodes H.264 on the Android GPU (`MediaCodec` with zero B-frames), streams over an ADB-forwarded socket (`TCP_NODELAY`), decodes via Apple `VTDecompressionSession`, and presents `IOSurface`-backed frames directly in CoreAnimation.
- **Instant Taps, Swipes & Multi-Touch Gestures**:
  - Tap, long-press, drag, swipe between pages, and pull down the notification shade in real time.
  - Smooth two-finger Mac trackpad scrolling (vertical & horizontal) and two-finger pinch-to-zoom.
- **Full Android Navigation & Hardware Controls**:
  - Dedicated bottom bar for **Back**, **Home**, and **Recents (App Switcher)**.
  - Quick-action side rail for **Power / Lock**, **Wake Screen**, **Volume Up / Down**, **Notification Shade**, **Clipboard Paste**, and **PNG Screenshot**.
- **Mac Keyboard Typing & Clipboard Sync**:
  - Type directly into focused Android text inputs from your Mac keyboard.
  - Press `⌘V` to push your Mac clipboard to the phone and paste immediately (including URLs, multi-line text, and emojis).
- **Dynamic Orientation, Zoom & Bigger-Screen Scaling**:
  - **Window Size Presets & Full Screen**: One-click scaling (`1×`, `1.25×`, `1.5×`, **Fit Mac Screen Height** `⌃⌘Z`, and **Full Screen** `⌃⌘F`) to fill larger Mac monitors.
  - **Interactive Magnifier Zoom (`100%` – `400%`)**: Zoom in (`⌘+` / `⌘-` / `⌘0` or `⌘/⌥ + Scroll` anchored around your cursor), pan with `⌥ + Drag` or Middle-Mouse Drag, and keep clicking/swiping with sub-pixel accuracy while zoomed.
  - Automatically detects portrait ↔ landscape rotation and switches live between **720p Ultra-Low Latency**, **1080p+ Balanced**, **Full HD Sharp**, and **Native QHD+ (Max Clarity)**.

---

## Architecture Overview

```mermaid
flowchart LR
    subgraph Android["Android Device (USB / app_process)"]
        DC["DisplayCapture\n(VirtualDisplay + MediaCodec H.264)"]
        II["InputInjector\n(InputManager + IClipboard)"]
        LS["LocalServerSocket\n(localabstract:android_mirror)"]
        DC -->|Annex-B NALs| LS
        LS -->|Control Packets| II
    end

    subgraph Mac["macOS App (SwiftUI / AppKit)"]
        SOCK["LowLatencySocket\n(127.0.0.1 • TCP_NODELAY)"]
        VT["H264VideoDecoder\n(VideoToolbox -> IOSurface)"]
        VIEW["VideoCanvasNSView\n(CALayer + Mouse/Trackpad/Keys)"]
        SOCK -->|Framed H.264| VT
        VT -->|CVPixelBuffer| VIEW
        VIEW -->|Touch / Scroll / Key / Paste| SOCK
    end

    LS <-->|"adb forward (USB)"| SOCK
```

For byte-level wire protocol specs and Android API compatibility details, see [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

---

## Prerequisites

### On Your Mac
- **macOS 14.0 (Sonoma)** or newer
- **Swift 5.10 / 6.0+** (Xcode or Command Line Tools)
- **Android SDK Platform-Tools** (`adb`)
- *(To rebuild the Android server JAR from Java source)*:
  - **JDK 11+** (`javac`)
  - **Android SDK Build-Tools** (`d8`) and **Platform SDK** (`android.jar`) under `$ANDROID_HOME` or `~/Library/Android/sdk`

> **Note:** A precompiled `android-mirror-server.jar` is included in `Sources/AndroidMirror/Resources/`, so `swift build` and `swift run` work immediately even without re-running `d8`.

### On Your Android Device (Android 8.0 – 16+)
1. Open **Settings → About phone** and tap **Build number** 7 times to unlock **Developer options**.
2. Open **Settings → System → Developer options** and enable **USB debugging**.
   - *Xiaomi / Redmi / Poco (MIUI / HyperOS)*: Also enable **USB debugging (Security settings)** so touch and key injection are permitted.
   - *OPPO / Realme / OnePlus (ColorOS / OxygenOS)*: If taps are blocked, enable **Disable permission monitoring** in Developer options.
3. Connect the device to your Mac via a data-capable USB cable and tap **Allow** on the *"Allow USB debugging?"* prompt on the phone.

---

## Build & Run

### 1. Build & Launch Native `AndroidMirror.app` (Recommended)
```bash
make app
open build/AndroidMirror.app
```
You can also drag `build/AndroidMirror.app` into `/Applications`.

### 2. Run Directly via Swift Package Manager
```bash
make run
```

### 3. Rebuild Only the On-Device Android Agent JAR
```bash
make server
```

### 4. Run Unit Tests
```bash
make test
```

### Environment Variables (Optional)
| Variable | Purpose |
| :--- | :--- |
| `ADB_PATH` | Explicit path to the `adb` binary (auto-detected from `ANDROID_HOME`, `~/Library/Android/sdk/platform-tools/adb`, Homebrew, or `PATH` if unset) |
| `ANDROID_HOME` / `ANDROID_SDK_ROOT` | Android SDK location used by `scripts/build_server.sh` and `AdbClient` |

---

## Controls & Keyboard Shortcuts

### Mouse & Trackpad Gestures
| Action on Mac | Action on Android Device |
| :--- | :--- |
| **Left-Click** | Tap at cursor position |
| **Click & Hold** | Long-press at cursor position |
| **Click & Drag** | Live swipe / drag / gesture navigation |
| **Right-Click** | Navigate **Back** |
| **Two-Finger Scroll / Mouse Wheel** | Vertical & horizontal scroll at cursor position |
| **Two-Finger Pinch** | Two-finger pinch-to-zoom centered at cursor |
| **`⌘ + Scroll` / `⌥ + Scroll` / `⌥ + Pinch`** | **Zoom Mac mirror viewport (`100%`–`400%`)** anchored at cursor |
| **`⌥ + Drag` or Middle-Mouse Drag** | **Pan around zoomed viewport** without sending touches to phone |

### Keyboard Shortcuts & Navigation
| Shortcut / Control | Action on Android Device / Window |
| :--- | :--- |
| `⌘+` / `⌘-` / `⌘0` | **Zoom In / Zoom Out / Reset to 100%** |
| `⌘1` / `⌘2` / `⌘3` | Resize window to **Standard (1×)** / **Large (1.25×)** / **Extra-Large (1.5×)** |
| `⌃⌘Z` | **Fit Mac Screen Height** (maximizes phone height on your monitor) |
| `⌃⌘F` | **Toggle macOS Full Screen** |
| `Esc` or `⌘[` | **Back** button |
| `⇧⌘H` | **Home** button |
| `⇧⌘R` | **Recents** (App Switcher) |
| `⌘K` | **Wake Screen** |
| `⇧⌘N` | **Expand Notification Shade** |
| `⌘V` | **Sync Mac Clipboard & Paste** into active Android field |
| `⌘A` / `⌘C` / `⌘X` / `⌘Z` | Select All / Copy / Cut / Undo inside Android text fields |
| `⌘S` | **Save PNG Screenshot** of current video frame to Mac |
| `⌘R` | Refresh connected USB devices |
| **Direct Typing** | Forwards letters, numbers, symbols, `Return`, `Tab`, `Backspace`, and Arrow keys |

---

## Project Structure

```text
android_mirror/
├── LICENSE                                   # Apache License 2.0
├── Makefile                                  # Convenience targets: app, build, server, run, test, clean
├── Package.swift                             # SwiftPM manifest (macOS 14+)
├── README.md                                 # Usage, setup, and shortcut reference
├── SECURITY.md                               # Security model & private vulnerability reporting
├── docs/
│   ├── ARCHITECTURE.md                       # Wire protocol & subsystem internals
│   └── SESSION_AUTH.md                       # Step-by-step 128-bit session token handshake
├── scripts/
│   ├── build_server.sh                       # Compiles Java -> DEX into android-mirror-server.jar
│   └── package_app.sh                        # Builds release binary & packages build/AndroidMirror.app
├── android-server/
│   └── src/com/mirror/server/
│       ├── MirrorServer.java                 # Entrypoint launched via app_process over ADB
│       ├── DisplayCapture.java               # Display capture strategies, rotation watcher & MediaCodec H.264
│       ├── DisplayInfoSnapshot.java          # DisplayManagerGlobal geometry & encoder size alignment
│       ├── InputInjector.java                # Touch, pinch, scroll, key, text & clipboard injection
│       └── Protocol.java                     # Binary packet framing constants & writers
├── Sources/AndroidMirror/
│   ├── AndroidMirrorApp.swift                # App lifecycle, window sizing & menu bar shortcuts
│   ├── Resources/
│   │   └── android-mirror-server.jar         # Bundled DEX JAR pushed to /data/local/tmp/
│   ├── Models/
│   │   ├── AndroidDevice.swift               # Connected USB device model & authorization state
│   │   └── MirrorProtocol.swift              # Binary protocol codec, viewport math & keyboard mapper
│   ├── Services/
│   │   ├── AdbClient.swift                   # ADB discovery, USB polling, JAR push & port forwarding
│   │   ├── MirrorSession.swift               # Low-latency TCP session, quality presets & input dispatch
│   │   └── H264VideoDecoder.swift            # Annex-B parser & VideoToolbox hardware H.264 decoder
│   └── Views/
│       ├── MainMirrorView.swift              # Toolbar, smartphone bezel, side rail & navigation bar
│       └── InteractiveScreenView.swift       # IOSurface GPU layer & AppKit mouse/trackpad/key capture
└── Tests/AndroidMirrorTests/
    └── ProtocolAndParserTests.swift          # Unit tests for protocol, H.264 NAL parser & viewport math
```

---

## Troubleshooting

- **"Allow USB Debugging on phone"**: Unlock your phone screen, inspect the RSA fingerprint prompt, optionally check *"Always allow from this computer"*, and tap **Allow**.
- **Device not appearing**: Ensure your USB-C cable supports data transfer (some charging-only cables omit USB D+/D- lines) and verify `adb devices` lists your serial.
- **Video streams cleanly, but taps/clicks do nothing**: On Xiaomi (MIUI/HyperOS) or certain OPPO/Realme ROMs, open **Developer options** and enable **USB debugging (Security settings)** (or **Disable permission monitoring**), then reconnect.
- **Could not locate `adb`**: Install Android Platform-Tools (`brew install android-platform-tools` or via Android Studio) or launch with `ADB_PATH=/path/to/adb open build/AndroidMirror.app`.

---

## Project Status & Contributions

This project is shared **as-is** for reference and personal use, with no warranty or active support obligations. External issues, feature requests, and unsolicited pull requests are not currently accepted—if you need custom modifications, feel free to fork the repository under the terms of the license below.

---

## License

Licensed under the **Apache License, Version 2.0**. See [LICENSE](LICENSE) for full terms and conditions.

