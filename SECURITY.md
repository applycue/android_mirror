# Security Policy

## Scope & Project Status

**Android Mirror** is shared **as-is** under the [Apache License 2.0](LICENSE) for personal use and reference, with no warranty, SLA, or bug-bounty program.

---

## Security Architecture & Trust Model

Android Mirror is designed strictly for **local, physical USB debugging sessions** between a trusted macOS workstation and an unlocked, user-authorized Android device:

1. **Authenticated Loopback-Only Transport (`127.0.0.1` + 128-Bit One-Time Token)**
   - Communication between the macOS app and the Android device uses `adb forward tcp:0 localabstract:android_mirror`, bound exclusively to the Mac's local loopback interface (`127.0.0.1`)—never exposed to LAN or external networks.
   - Each session generates a fresh **128-bit cryptographic one-time token** (`SecRandomCopyBytes`). The Android agent closes its `LocalServerSocket` listener immediately after accepting a single connection and verifies the 16-byte token in constant time (`MessageDigest.isEqual`) within a 3-second timeout before waking the screen, capturing frames, or accepting input—preventing browser tabs or sandboxed local apps from probing the forwarded `localhost` port. See [docs/SESSION_AUTH.md](docs/SESSION_AUTH.md) for the step-by-step handshake flow.
2. **Explicit Physical Device Authorization & SELinux Isolation**
   - The on-device agent (`android-mirror-server.jar`) can only be deployed and executed after the user explicitly unlocks the Android phone and approves the host Mac's RSA debugging key prompt (*Developer options → USB debugging*).
   - Android SELinux isolates the `shell` (`UID 2000`) domain so third-party APKs on the phone (`untrusted_app`, even those with Android Accessibility enabled) cannot connect to the agent's abstract socket or invoke `VirtualDisplay` / `InputManager` privileges.
3. **Ephemeral On-Device Process & Automatic JAR Cleanup**
   - No APK is installed and no persistent service runs on the Android device. When a session ends, the `app_process` agent terminates immediately, removes the `adb forward` rule, and deletes `/data/local/tmp/android-mirror-server.jar` via both on-device shutdown hooks and host-side cleanup.
4. **Foreground-Only macOS App with Hardened Runtime**
   - `AndroidMirror.app` is signed with Apple's **Hardened Runtime** (`codesign --options runtime`) to block `DYLD_INSERT_LIBRARIES` code injection.
   - Unlike CLI tools with headless/stealth flags, Android Mirror operates strictly as a visible foreground GUI app and actively wakes the phone display on connect (no hidden-window or black-screen stealth modes).
5. **Zero Telemetry or External Network Access**
   - Neither the macOS client nor the Android agent makes outbound network requests, collects analytics, or persists screen recordings/clipboard data unless you explicitly click **Save Screenshot**.

---

## Safe Usage Recommendations

- **Lock your Mac** whenever an unlocked, USB-debugging-enabled Android device is plugged in, as anyone with local desktop access to your Mac user session can interact with the mirrored device and local `adb` daemon.
- **Disable USB debugging** (or use *"Revoke USB debugging authorizations"* in Android Developer options) when connecting your phone to untrusted or shared computers/charging kiosks.
- **Be mindful during screen-sharing calls** (Zoom, Meet, etc.) when mirroring notifications, password managers, or 2FA codes.

---

## Reporting a Vulnerability

Please **do not** disclose security vulnerabilities in public discussions, forks, or pull requests.

If you discover a verifiable security issue in this repository (for example, local privilege escalation, arbitrary remote exposure beyond `127.0.0.1`, or command injection in device serial parsing):

1. Navigate to the **Security** tab of this GitHub repository.
2. Click **Report a vulnerability** (GitHub Private Vulnerability Reporting) and include:
   - Affected component/file and macOS / Android versions
   - Minimal reproduction steps
   - Potential impact assessment

Reports are reviewed on a best-effort basis without guaranteed response timelines.
