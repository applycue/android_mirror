# Per-Session Socket Authentication Handshake

This document explains how **Android Mirror** authenticates its `127.0.0.1` ADB-forwarded stream using a one-time 128-bit cryptographic token.

---

## 1. Threat Model & Purpose

When `adb -s <serial> forward tcp:0 localabstract:android_mirror` executes, `adb` binds an ephemeral TCP port on `127.0.0.1:<port>` on the host Mac that tunnels over USB to the on-device abstract Unix domain socket `android_mirror`.

Without socket-level authentication, any local process on the Mac capable of making outbound loopback (`127.0.0.1`) connections—such as:
- A malicious webpage/script in a browser tab probing `localhost` ports, or
- A sandboxed macOS application (which has `network.client` entitlement, even though it has **no** access to `adb`, `~/.android/adbkey`, or the user's filesystem)

could attempt to race the connection to `127.0.0.1:<port>` to read screen frames or inject synthetic touch/key events.

---

## 2. Step-by-Step Handshake Flow

```text
Mac App (Swift)                                        Android Agent (Java / app_process)
───────────────                                        ──────────────────────────────────
1. Generates 16 random bytes (SecRandomCopyBytes)
   e.g. hex "9f4c...a812"
        │
        ├─── Spawns over USB (adb shell app_process ... 9f4c...a812) ──► 2. Parses 32-char hex token into
        │                                                                   expectedAuthToken (16 bytes) &
        │                                                                   opens LocalServerSocket
        │◄────────────────── Prints "MIRROR_SERVER_LISTENING" ───────────┤
        │
3. Connects TCP to 127.0.0.1:<port>
   & immediately sends raw 16-byte token ───────────────────────────────► 4. Accepts 1st socket & IMMEDIATELY
                                                                            closes LocalServerSocket listener
                                                                         5. Reads 16 bytes (3s timeout) & checks
                                                                            MessageDigest.isEqual(expected, got)
                                                                            • Mismatch/timeout → deletes JAR & exits
                                                                            • Match → wakes screen & starts H.264
        ◄─────────────────── Sends 85-byte "AMIR" Handshake + H.264 ─────┤
```

### Step 1 — Generate Per-Session 128-Bit Secret on macOS
- Source: [`Sources/AndroidMirror/Models/MirrorProtocol.swift`](../Sources/AndroidMirror/Models/MirrorProtocol.swift) (`SessionAuthToken.generate()`)
- Before spawning the Android process, the Mac app generates **16 cryptographically random bytes (128 bits)** via Apple's `SecRandomCopyBytes(kSecRandomDefault, 16, &bytes)` and formats a 32-character lowercase hex string.
- A brand-new token is generated for every connection or quality-preset reconnect.

### Step 2 — Deliver Expected Token Over Authenticated USB ADB Shell
- Source: [`Sources/AndroidMirror/Services/AdbClient.swift`](../Sources/AndroidMirror/Services/AdbClient.swift) (`startDeviceServer`)
- `AdbClient` passes the 32-character hex token to `MirrorServer` over the authenticated USB `adb shell` channel (a channel that browser tabs and sandboxed Mac apps cannot observe or invoke).
- `MirrorServer` validates and decodes the hex string into `expectedAuthToken` (`byte[16]`) before opening `LocalServerSocket("android_mirror")`, then prints `MIRROR_SERVER_LISTENING` to stdout.

### Step 3 — Immediate Single-Client Listener Closure
- Source: [`android-server/src/com/mirror/server/MirrorServer.java`](../android-server/src/com/mirror/server/MirrorServer.java) (`main`)
- As soon as `serverSocket.accept()` returns the first `LocalSocket` connection, `MirrorServer` **immediately closes `serverSocket`** inside a `finally` block.
- No second client can queue on or attach to `localabstract:android_mirror` for the remainder of the session.

### Step 4 — Constant-Time 16-Byte Token Verification (With 3-Second Timeout)
- Sources:
  - [`Sources/AndroidMirror/Services/MirrorSession.swift`](../Sources/AndroidMirror/Services/MirrorSession.swift) (`connect(to:)`)
  - [`android-server/src/com/mirror/server/MirrorServer.java`](../android-server/src/com/mirror/server/MirrorServer.java) (`handleSession`)
- Immediately after connecting `LowLatencySocket` (`TCP_NODELAY`) to `127.0.0.1:<port>`, the Mac client synchronously transmits the raw 16-byte `sessionToken` (`sock.sendExact(server.sessionToken)`) before starting the stream reader or allowing any user input writes.
- On the Android side, `handleSession` enforces a **3,000 ms read timeout** (`socket.setSoTimeout(3_000)`), reads exactly 16 bytes (`in.readFully(receivedToken)`), and verifies equality in **constant time** via `java.security.MessageDigest.isEqual(expectedAuthToken, receivedToken)`:
  - **On timeout, EOF, or token mismatch:** Throws `SecurityException`, unlinks `/data/local/tmp/android-mirror-server.jar`, and terminates the process (`System.exit(1)`) without waking the display, creating a `VirtualDisplay`, or initializing `InputInjector`.
  - **On match:** Clears the read timeout (`socket.setSoTimeout(0)`), initializes `InputInjector` and `DisplayCapture`, wakes the screen if asleep, writes the 85-byte `"AMIR"` server handshake, and begins streaming H.264 frames.
