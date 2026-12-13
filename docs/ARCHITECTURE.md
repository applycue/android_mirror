# Architecture & Wire Protocol

This document describes the internal design of **Android Mirror** across the on-device Android Java agent and the native macOS Swift client.

---

## 1. End-to-End Lifecycle

1. **USB Discovery (`AdbClient`)**:
   - Polls `adb devices -l` every 2 seconds to detect USB-attached devices and their authorization status (`device`, `unauthorized`, `offline`).
2. **Agent Deployment & Authenticated Tunneling**:
   - Generates a fresh 128-bit cryptographic one-time session token (`SecRandomCopyBytes`).
   - Pushes `android-mirror-server.jar` (a DEX archive containing `classes.dex`) to `/data/local/tmp/android-mirror-server.jar`.
   - Runs `adb -s <serial> forward tcp:0 localabstract:android_mirror` so ADB allocates a free local TCP port on `127.0.0.1` tunneled over USB directly to the Android abstract domain socket `android_mirror`.
   - Starts the agent as the `shell` user (`UID 2000`):
     ```sh
     CLASSPATH=/data/local/tmp/android-mirror-server.jar \
       app_process / com.mirror.server.MirrorServer <maxSize> <bitRate> <hexAuthToken>; \
       rm -f /data/local/tmp/android-mirror-server.jar
     ```
   - Waits for stdout marker `MIRROR_SERVER_LISTENING` before connecting the macOS TCP socket so startup is race-free. Once connected, `MirrorServer` immediately closes its `LocalServerSocket` listener and validates the 16-byte client auth token in constant time before initializing display capture or input injection.
3. **Low-Latency Socket (`LowLatencySocket`)**:
   - Connects to `127.0.0.1:<port>` with `TCP_NODELAY = 1` (disabling Nagle buffering so 14-byte touch/key packets transmit immediately) and `SO_NOSIGPIPE = 1`, and writes the 16-byte one-time session token as its first payload.
4. **Teardown**:
   - Closing the socket causes `MirrorServer` to exit cleanly, releasing the `VirtualDisplay` and `MediaCodec` encoder, deleting `/data/local/tmp/android-mirror-server.jar`, and leaving zero background processes on the phone. `AdbClient` also removes the `adb forward` rule and ensures remote JAR removal.

---

## 2. Android Screen Capture & Compatibility (`DisplayCapture`)

Running inside `app_process` as `com.android.shell` (`UID 2000`) requires reflection for hidden system APIs that changed between Android 9 and Android 16:

1. **Strategy 1 — `DisplayManager.createVirtualDisplay(String, int, int, int, Surface)`** *(Primary, Android 10–16+)*:
   - Uses AOSP's hidden static `DisplayManager` helper (the same API used by `/system/bin/screenrecord`) to mirror `displayId = 0` directly onto the `MediaCodec` input `Surface`.
2. **Strategy 2 — `SurfaceControl.createDisplay(String, boolean)`** *(Fallback, Android 9–13)*:
   - Creates a `SurfaceControl` display token and binds surface, projection rect, and `layerStack` inside an open/close transaction.
3. **Strategy 3 — `DisplayControl` via `ClassLoaderFactory`** *(Fallback, Android 14+ custom OEM ROMs)*:
   - Loads `com.android.server.display.DisplayControl` from `/system/framework/services.jar` and links `libandroid_servers.so` to allocate a non-secure virtual display token.

### Encoder Configuration & Rotation Handling
- **Codec**: Hardware `video/avc` (`MediaCodec`), `COLOR_FormatSurface`, 60 FPS, `KEY_MAX_B_FRAMES = 0` (zero frame-reordering latency), `KEY_REPEAT_PREVIOUS_FRAME_AFTER = 100_000` µs (ensures static screens emit an immediate initial frame).
- **Dimension Alignment**: Width and height preserve the physical display aspect ratio while rounding to multiples of 8 (`(dim + 4) & ~7`) for hardware encoder compatibility across Qualcomm, Tensor, Exynos, and MediaTek SoCs.
- **Rotation Watcher**: Polls `DisplayManagerGlobal.getDisplayInfo(0)` every 250 ms; when `logicalWidth`, `logicalHeight`, or `rotation` changes, it emits a `PKT_DISPLAY_CONFIG` (`0x02`) packet and rebuilds the `VirtualDisplay` and `MediaCodec` seamlessly.

---

## 3. macOS Hardware Decoding & Rendering

1. **Annex-B → AVCC Conversion (`H264NALParser`)**:
   - Scans incoming `MediaCodec` buffers for 3-byte (`00 00 01`) and 4-byte (`00 00 00 01`) start codes.
   - Extracts SPS (`NAL type 7`) and PPS (`NAL type 8`) parameter sets to create/update a `CMVideoFormatDescription` (`CMVideoFormatDescriptionCreateFromH264ParameterSets`).
   - Converts slice and SEI NAL units (`types 1, 5, 6`) into 4-byte big-endian length-prefixed AVCC payloads wrapped in `CMBlockBuffer` and `CMSampleBuffer`.
2. **Hardware Decode (`VTDecompressionSession`)**:
   - Configured with `kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder`, `kVTDecompressionPropertyKey_RealTime`, and `kCVPixelBufferIOSurfacePropertiesKey`.
3. **Zero-Copy Display (`VideoCanvasNSView`)**:
   - Assigns `CVPixelBufferGetIOSurface(pixelBuffer)` directly to `CALayer.contents` (`contentsGravity = .resizeAspect`), avoiding CPU pixel copies and keeping SwiftUI out of the 60 FPS render loop.

---

## 4. Coordinate Normalization & Input Injection

- All touch and scroll packets send normalized `Float32` coordinates `(normX, normY)` in `[0.0, 1.0]` computed against the aspect-fitted video rectangle inside `VideoCanvasNSView`.
- Clicks in letterbox/pillarbox margins outside the fitted screen rectangle are ignored on `mouseDown`, while active drags clamp smoothly to `[0.0, 1.0]` so edge-swipe gestures complete reliably.
- On the Android side, `InputInjector` multiplies `(normX, normY)` by the latest `DisplayInfoSnapshot` (`logicalWidth - 1`, `logicalHeight - 1`), ensuring sub-pixel accuracy even across encoder downscaling and live screen rotations.
- `InputInjector` binds `InputManagerGlobal.getInstance()` (Android 14+) with fallback to `InputManager.getInstance()` (Android 8–13) and injects events asynchronously (`INJECT_INPUT_EVENT_MODE_ASYNC = 0`).

---

## 5. Binary Wire Protocol Specification

All multi-byte integers and IEEE-754 floats are **big-endian** (network byte order).

### Client → Server Initial Authentication (`16 bytes`, sent immediately on TCP connect)
| Offset | Size | Type | Description |
| :--- | :--- | :--- | :--- |
| `0` | `16` | `Bytes` | 128-bit one-time session token verified in constant time before server handshake |

### Server → Mac Stream

#### Initial Handshake (`85 bytes`, sent once upon connection)
| Offset | Size | Type | Description |
| :--- | :--- | :--- | :--- |
| `0` | `4` | `ASCII` | Magic bytes `"AMIR"` (`0x41 0x4D 0x49 0x52`) |
| `4` | `64` | `UTF-8` | Null-padded device manufacturer + model name |
| `68` | `4` | `UInt32` | Encoded video width |
| `72` | `4` | `UInt32` | Encoded video height |
| `76` | `4` | `UInt32` | Device logical display width |
| `80` | `4` | `UInt32` | Device logical display height |
| `84` | `1` | `UInt8` | Display rotation (`0..3`) |

#### `0x01` — Video Frame Packet (`14 + N bytes`)
| Offset | Size | Type | Description |
| :--- | :--- | :--- | :--- |
| `0` | `1` | `UInt8` | Packet type `0x01` |
| `1` | `1` | `UInt8` | Bitflags (`bit 0`: codec config SPS/PPS, `bit 1`: keyframe) |
| `2` | `8` | `Int64` | Presentation timestamp in microseconds (`ptsUs`) |
| `10` | `4` | `UInt32` | Payload byte length `N` |
| `14` | `N` | `Bytes` | Raw H.264 Annex-B buffer |

#### `0x02` — Display Config Change Packet (`18 bytes`, sent on rotation/resize)
| Offset | Size | Type | Description |
| :--- | :--- | :--- | :--- |
| `0` | `1` | `UInt8` | Packet type `0x02` |
| `1` | `4` | `UInt32` | New encoded video width |
| `5` | `4` | `UInt32` | New encoded video height |
| `9` | `4` | `UInt32` | New logical display width |
| `13` | `4` | `UInt32` | New logical display height |
| `17` | `1` | `UInt8` | New display rotation (`0..3`) |

---

### Mac → Server Control Stream

#### `0x10` — Touch Event (`14 bytes`)
| Offset | Size | Type | Description |
| :--- | :--- | :--- | :--- |
| `0` | `1` | `UInt8` | Message type `0x10` |
| `1` | `1` | `UInt8` | Action (`0 = DOWN`, `1 = UP`, `2 = MOVE`, `3 = CANCEL`) |
| `2` | `4` | `Int32` | Pointer ID (`0` primary finger, `1` secondary pinch finger) |
| `6` | `4` | `Float32` | Normalized X (`0.0 ... 1.0`) |
| `10` | `4` | `Float32` | Normalized Y (`0.0 ... 1.0`) |

#### `0x11` — Scroll Event (`17 bytes`)
| Offset | Size | Type | Description |
| :--- | :--- | :--- | :--- |
| `0` | `1` | `UInt8` | Message type `0x11` |
| `1` | `4` | `Float32` | Normalized cursor X (`0.0 ... 1.0`) |
| `5` | `4` | `Float32` | Normalized cursor Y (`0.0 ... 1.0`) |
| `9` | `4` | `Float32` | Horizontal scroll delta (`AXIS_HSCROLL`) |
| `13` | `4` | `Float32` | Vertical scroll delta (`AXIS_VSCROLL`) |

#### `0x12` — Key Event (`14 bytes`)
| Offset | Size | Type | Description |
| :--- | :--- | :--- | :--- |
| `0` | `1` | `UInt8` | Message type `0x12` |
| `1` | `1` | `UInt8` | Action (`0 = DOWN`, `1 = UP`, `2 = CLICK`) |
| `2` | `4` | `Int32` | Android `KeyEvent` keyCode |
| `6` | `4` | `Int32` | Android `KeyEvent` metaState |
| `10` | `4` | `Int32` | Repeat count |

#### `0x13` — Text Injection (`5 + N bytes`)
| Offset | Size | Type | Description |
| :--- | :--- | :--- | :--- |
| `0` | `1` | `UInt8` | Message type `0x13` |
| `1` | `4` | `UInt32` | UTF-8 byte length `N` |
| `5` | `N` | `UTF-8` | Text string injected via `KeyCharacterMap` (with clipboard fallback) |

#### `0x14` — Clipboard Sync & Paste (`6 + N bytes`)
| Offset | Size | Type | Description |
| :--- | :--- | :--- | :--- |
| `0` | `1` | `UInt8` | Message type `0x14` |
| `1` | `1` | `UInt8` | `1` = set clipboard & inject `KEYCODE_PASTE`, `0` = set clipboard only |
| `2` | `4` | `UInt32` | UTF-8 byte length `N` |
| `6` | `N` | `UTF-8` | Clipboard text |

#### `0x15` — Device Command (`2 bytes`)
| Offset | Size | Type | Description |
| :--- | :--- | :--- | :--- |
| `0` | `1` | `UInt8` | Message type `0x15` |
| `1` | `1` | `UInt8` | `0 = requestSyncFrame`, `1 = wakeScreen`, `2 = expandNotifications`, `3 = collapsePanels` |
