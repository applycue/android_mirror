# Security Policy

## Scope & Project Status

**Android Mirror** is shared **as-is** under the [Apache License 2.0](LICENSE) for personal use and reference, with no warranty, SLA, or bug-bounty program.

---

## Security Architecture & Trust Model

Android Mirror is designed strictly for **local, physical USB debugging sessions** between a trusted macOS workstation and an unlocked, user-authorized Android device:

1. **Loopback-Only Transport (`127.0.0.1`)**
   - Communication between the macOS app and the Android device uses `adb forward tcp:0 localabstract:android_mirror`, which binds exclusively to the Mac's local loopback interface (`127.0.0.1`). No TCP ports are exposed to LAN or external networks.
2. **Explicit Physical Device Authorization**
   - The on-device agent (`android-mirror-server.jar`) can only be deployed and executed after the user explicitly unlocks the Android phone and approves the host Mac's RSA debugging key prompt (*Developer options → USB debugging*).
3. **Ephemeral On-Device Process (`UID 2000 / shell`)**
   - No APK is installed and no persistent service runs on the Android device. The `app_process` agent terminates automatically as soon as the USB mirror session disconnects.
4. **Zero Telemetry or External Network Access**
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
