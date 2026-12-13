import Foundation

public enum AdbError: LocalizedError {
    case adbNotFound
    case serverJarNotFound
    case commandFailed(command: String, exitCode: Int32, stderr: String)
    case serverStartupTimeout(stderr: String)
    case invalidForwardPort(String)

    public var errorDescription: String? {
        switch self {
        case .adbNotFound:
            return "Could not locate `adb`. Install Android Platform-Tools or set ANDROID_HOME."
        case .serverJarNotFound:
            return "Bundled `android-mirror-server.jar` resource is missing. Run `./scripts/build_server.sh`."
        case .commandFailed(let cmd, let code, let stderr):
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return "ADB command `\(cmd)` failed (code \(code))\(detail.isEmpty ? "" : ": \(detail)")"
        case .serverStartupTimeout(let stderr):
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return "Timed out starting mirror agent on device\(detail.isEmpty ? "." : ": \(detail)")"
        case .invalidForwardPort(let output):
            return "Failed to parse ADB forwarded TCP port from output: `\(output)`"
        }
    }
}

public struct RunningDeviceServer: @unchecked Sendable {
    public let process: Process
    public let localPort: UInt16
    public let deviceSerial: String
    public let sessionToken: Data
}

/// Manages USB device discovery, pushing the on-device agent JAR, setting up `adb forward`,
/// and launching `app_process` over ADB.
public final class AdbClient: Sendable {
    public static let remoteJarPath = "/data/local/tmp/android-mirror-server.jar"

    public let adbURL: URL

    public init(customAdbPath: String? = nil) throws {
        if let custom = customAdbPath, FileManager.default.isExecutableFile(atPath: custom) {
            self.adbURL = URL(fileURLWithPath: custom)
            return
        }
        guard let discovered = Self.discoverAdbExecutable() else {
            throw AdbError.adbNotFound
        }
        self.adbURL = discovered
    }

    public static func discoverAdbExecutable() -> URL? {
        let env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path

        var candidates: [String] = []
        if let explicit = env["ADB_PATH"], !explicit.isEmpty {
            candidates.append(explicit)
        }
        if let androidHome = env["ANDROID_HOME"], !androidHome.isEmpty {
            candidates.append("\(androidHome)/platform-tools/adb")
        }
        if let sdkRoot = env["ANDROID_SDK_ROOT"], !sdkRoot.isEmpty {
            candidates.append("\(sdkRoot)/platform-tools/adb")
        }

        candidates.append(contentsOf: [
            "\(home)/Library/Android/sdk/platform-tools/adb",
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            "/usr/bin/adb"
        ])

        if let pathEnv = env["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                candidates.append("\(dir)/adb")
            }
        }

        for path in candidates {
            if FileManager.default.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }

    public static func locateBundledServerJar() -> URL? {
        if let moduleURL = Bundle.module.url(forResource: "android-mirror-server", withExtension: "jar") {
            return moduleURL
        }
        if let mainURL = Bundle.main.url(forResource: "android-mirror-server", withExtension: "jar") {
            return mainURL
        }
        let cwdCandidate = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Sources/AndroidMirror/Resources/android-mirror-server.jar")
        if FileManager.default.fileExists(atPath: cwdCandidate.path) {
            return cwdCandidate
        }
        return nil
    }

    public func listDevices() async throws -> [AndroidDevice] {
        let output = try await runAdb(["devices", "-l"])
        return Self.parseDevicesOutput(output)
    }

    public static func parseDevicesOutput(_ output: String) -> [AndroidDevice] {
        var devices: [AndroidDevice] = []
        let lines = output.components(separatedBy: .newlines)

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("List of devices") || line.hasPrefix("*") {
                continue
            }

            let tokens = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard tokens.count >= 2 else { continue }

            let serial = tokens[0]
            // Skip mDNS / TCP-IP wireless entries if user specifically wants USB, or still list them with tag;
            // USB devices have serials without ":" (unlike ip:port). We list all ADB devices, prioritizing USB.
            let state = DeviceConnectionState(adbToken: tokens[1])

            var model = ""
            var product = ""
            var transportId: String?

            for token in tokens.dropFirst(2) {
                if token.hasPrefix("model:") {
                    model = String(token.dropFirst("model:".count))
                } else if token.hasPrefix("product:") {
                    product = String(token.dropFirst("product:".count))
                } else if token.hasPrefix("transport_id:") {
                    transportId = String(token.dropFirst("transport_id:".count))
                }
            }

            devices.append(
                AndroidDevice(
                    serial: serial,
                    state: state,
                    model: model,
                    product: product,
                    transportId: transportId
                )
            )
        }
        return devices
    }

    public func startDeviceServer(
        serial: String,
        maxSize: Int,
        bitRate: Int
    ) async throws -> RunningDeviceServer {
        guard let jarURL = Self.locateBundledServerJar() else {
            throw AdbError.serverJarNotFound
        }

        // 1. Terminate any lingering mirror server from an earlier unclean exit
        _ = try? await runAdb(["-s", serial, "shell", "pkill -f com.mirror.server.MirrorServer || true"])

        // 2. Push server DEX JAR to /data/local/tmp
        _ = try await runAdb(["-s", serial, "push", jarURL.path, Self.remoteJarPath])

        // 3. Allocate ephemeral local TCP forward to abstract domain socket
        let forwardOut = try await runAdb([
            "-s", serial,
            "forward", "tcp:0", "localabstract:android_mirror"
        ])
        let portString = forwardOut.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines)
            .last?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let port = UInt16(portString), port > 0 else {
            throw AdbError.invalidForwardPort(forwardOut)
        }

        // 4. Generate 128-bit one-time session token and spawn app_process
        let authToken = SessionAuthToken.generate()
        let remoteCmd = "CLASSPATH=\(Self.remoteJarPath) app_process / com.mirror.server.MirrorServer \(maxSize) \(bitRate) \(authToken.hexString); rm -f \(Self.remoteJarPath)"
        let process = Process()
        process.executableURL = adbURL
        process.arguments = ["-s", serial, "shell", remoteCmd]

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let collector = ServerStartupCollector()

        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            if let text = String(data: chunk, encoding: .utf8) {
                collector.appendStdout(text)
            }
        }

        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            if let text = String(data: chunk, encoding: .utf8) {
                collector.appendStderr(text)
            }
        }

        try process.run()

        // Wait up to 4.5s for MIRROR_SERVER_LISTENING
        let deadline = Date().addingTimeInterval(4.5)
        while Date() < deadline {
            if collector.isListening {
                return RunningDeviceServer(
                    process: process,
                    localPort: port,
                    deviceSerial: serial,
                    sessionToken: authToken.rawBytes
                )
            }
            if !process.isRunning {
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                _ = try? await runAdb(["-s", serial, "forward", "--remove", "tcp:\(port)"])
                _ = try? await runAdb(["-s", serial, "shell", "rm -f \(Self.remoteJarPath)"])
                throw AdbError.commandFailed(
                    command: "app_process MirrorServer",
                    exitCode: process.terminationStatus,
                    stderr: collector.stderrSnapshot
                )
            }
            try await Task.sleep(nanoseconds: 30_000_000) // 30ms
        }

        process.terminate()
        _ = try? await runAdb(["-s", serial, "forward", "--remove", "tcp:\(port)"])
        _ = try? await runAdb(["-s", serial, "shell", "rm -f \(Self.remoteJarPath)"])
        throw AdbError.serverStartupTimeout(stderr: collector.stderrSnapshot)
    }

    public func stopDeviceServer(_ server: RunningDeviceServer) {
        if server.process.isRunning {
            server.process.terminate()
        }
        let adb = adbURL
        let serial = server.deviceSerial
        let port = server.localPort
        let remoteJar = Self.remoteJarPath
        DispatchQueue.global(qos: .utility).async {
            for args in [
                ["-s", serial, "forward", "--remove", "tcp:\(port)"],
                ["-s", serial, "shell", "rm -f \(remoteJar)"]
            ] {
                let cleanup = Process()
                cleanup.executableURL = adb
                cleanup.arguments = args
                cleanup.standardOutput = Pipe()
                cleanup.standardError = Pipe()
                try? cleanup.run()
                cleanup.waitUntilExit()
            }
        }
    }

    @discardableResult
    public func runAdb(_ arguments: [String]) async throws -> String {
        let adb = adbURL
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = adb
                proc.arguments = arguments

                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe

                do {
                    try proc.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }

                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()

                let stdout = String(data: outData, encoding: .utf8) ?? ""
                let stderr = String(data: errData, encoding: .utf8) ?? ""

                if proc.terminationStatus == 0 {
                    continuation.resume(returning: stdout)
                } else {
                    continuation.resume(
                        throwing: AdbError.commandFailed(
                            command: "adb " + arguments.joined(separator: " "),
                            exitCode: proc.terminationStatus,
                            stderr: stderr.isEmpty ? stdout : stderr
                        )
                    )
                }
            }
        }
    }
}

private final class ServerStartupCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var stdoutBuffer = ""
    private var stderrBuffer = ""
    private var listening = false

    func appendStdout(_ chunk: String) {
        lock.lock()
        stdoutBuffer.append(chunk)
        if stdoutBuffer.contains("MIRROR_SERVER_LISTENING") {
            listening = true
        }
        lock.unlock()
    }

    func appendStderr(_ chunk: String) {
        lock.lock()
        stderrBuffer.append(chunk)
        lock.unlock()
    }

    var isListening: Bool {
        lock.lock()
        defer { lock.unlock() }
        return listening
    }

    var stderrSnapshot: String {
        lock.lock()
        defer { lock.unlock() }
        return stderrBuffer.isEmpty ? stdoutBuffer : stderrBuffer
    }
}
