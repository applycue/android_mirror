import AppKit
import CoreVideo
import Darwin
import Foundation
import UniformTypeIdentifiers

public enum StreamQualityPreset: String, CaseIterable, Identifiable, Sendable {
    case fast720 = "720p Ultra-Low Latency"
    case balanced1280 = "1080p+ Balanced"
    case sharp1920 = "Full HD Sharp"
    case nativeQHD = "Native QHD+ (Max Clarity)"

    public var id: String { rawValue }

    public var maxDimension: Int {
        switch self {
        case .fast720: return 960
        case .balanced1280: return 1280
        case .sharp1920: return 1920
        case .nativeQHD: return 3200
        }
    }

    public var bitRate: Int {
        switch self {
        case .fast720: return 5_000_000
        case .balanced1280: return 8_000_000
        case .sharp1920: return 14_000_000
        case .nativeQHD: return 20_000_000
        }
    }
}

public enum WindowScalePreset: String, CaseIterable, Identifiable, Sendable {
    case standard = "Standard Window (1×)"
    case large = "Large Window (1.25×)"
    case extraLarge = "Extra-Large Window (1.5×)"
    case fitDisplay = "Fit Mac Screen Height"

    public var id: String { rawValue }
}

public enum SessionStatus: Equatable {
    case idle
    case connecting(String)
    case streaming(deviceName: String)
    case error(String)
}

/// Low-latency POSIX TCP socket wrapper over `127.0.0.1:<adbForwardedPort>` with `TCP_NODELAY` enabled.
final class LowLatencySocket: @unchecked Sendable {
    private var fd: Int32 = -1
    private let writeQueue = DispatchQueue(label: "com.androidmirror.socket.write", qos: .userInteractive)
    private let stateLock = NSLock()
    private var closed = false

    func connectLocalhost(port: UInt16) throws {
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard sock >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        var one: Int32 = 1
        _ = Darwin.setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let connectResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connectResult != 0 {
            let err = errno
            Darwin.close(sock)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .ECONNREFUSED)
        }

        stateLock.lock()
        self.fd = sock
        self.closed = false
        stateLock.unlock()
    }

    func readExact(count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var buffer = Data(count: count)
        var offset = 0

        while offset < count {
            let currentFD: Int32 = {
                stateLock.lock()
                defer { stateLock.unlock() }
                return closed ? -1 : fd
            }()
            if currentFD < 0 {
                throw POSIXError(.ENOTCONN)
            }

            let bytesRead = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.recv(currentFD, base.advanced(by: offset), count - offset, 0)
            }

            if bytesRead == 0 {
                throw POSIXError(.ECONNRESET)
            } else if bytesRead < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            offset += bytesRead
        }
        return buffer
    }

    func sendExact(_ packet: Data) throws {
        let currentFD: Int32 = {
            stateLock.lock()
            defer { stateLock.unlock() }
            return closed ? -1 : fd
        }()
        guard currentFD >= 0 else {
            throw POSIXError(.ENOTCONN)
        }

        try packet.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < packet.count {
                let n = Darwin.send(currentFD, base.advanced(by: sent), packet.count - sent, 0)
                if n <= 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                sent += n
            }
        }
    }

    func sendAsync(_ packet: Data) {
        writeQueue.async { [weak self] in
            guard let self else { return }
            let currentFD: Int32 = {
                self.stateLock.lock()
                defer { self.stateLock.unlock() }
                return self.closed ? -1 : self.fd
            }()
            guard currentFD >= 0 else { return }

            packet.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var sent = 0
                while sent < packet.count {
                    let n = Darwin.send(currentFD, base.advanced(by: sent), packet.count - sent, 0)
                    if n <= 0 {
                        if errno == EINTR { continue }
                        break
                    }
                    sent += n
                }
            }
        }
    }

    func close() {
        stateLock.lock()
        guard !closed else {
            stateLock.unlock()
            return
        }
        closed = true
        let descriptor = fd
        fd = -1
        stateLock.unlock()

        if descriptor >= 0 {
            Darwin.shutdown(descriptor, SHUT_RDWR)
            Darwin.close(descriptor)
        }
    }
}

/// Coordinates USB device discovery, streaming lifecycle, hardware video decoding, and input forwarding.
@MainActor
public final class MirrorSession: ObservableObject {
    @Published public private(set) var devices: [AndroidDevice] = []
    @Published public var selectedDeviceSerial: String?
    @Published public var qualityPreset: StreamQualityPreset = .balanced1280
    @Published public var autoConnectUSB: Bool = true
    @Published public private(set) var status: SessionStatus = .idle
    @Published public private(set) var videoSize: CGSize = CGSize(width: 1080, height: 2400)
    @Published public private(set) var physicalSize: CGSize = CGSize(width: 1080, height: 2400)
    @Published public private(set) var currentFPS: Int = 0
    @Published public private(set) var toastMessage: String?

    // Viewport zoom (1.0x ... 4.0x) and pan offset (in top-left view coordinates)
    @Published public var zoomScale: CGFloat = 1.0
    @Published public var panOffset: CGPoint = .zero

    /// Direct low-overhead frame sink bound to `VideoCanvasNSView`.
    public var onDecodedFrame: ((CVPixelBuffer) -> Void)?

    private var adbClient: AdbClient?
    private var runningServer: RunningDeviceServer?
    private var socket: LowLatencySocket?
    private var decoder: H264VideoDecoder?
    private var pollTask: Task<Void, Never>?
    private var userManuallyDisconnectedSerial: String?

    // FPS counter state
    private var frameCounter: Int = 0
    private var lastFPSTick: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()

    // Pinch gesture state
    private var pinchActive = false
    private var pinchSpan: Float = 0.12

    public init() {
        do {
            self.adbClient = try AdbClient()
        } catch {
            self.status = .error(error.localizedDescription)
        }
        startDevicePolling()
    }

    public var isStreaming: Bool {
        if case .streaming = status { return true }
        return false
    }

    public var selectedDevice: AndroidDevice? {
        guard let serial = selectedDeviceSerial else { return devices.first }
        return devices.first(where: { $0.serial == serial })
    }

    public func startDevicePolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshDevices()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    public func refreshDevices() async {
        if adbClient == nil {
            adbClient = try? AdbClient()
        }
        guard let adb = adbClient else { return }

        do {
            let discovered = try await adb.listDevices()
            self.devices = discovered

            if let current = selectedDeviceSerial, !discovered.contains(where: { $0.serial == current }) {
                selectedDeviceSerial = discovered.first?.serial
            } else if selectedDeviceSerial == nil {
                selectedDeviceSerial = discovered.first?.serial
            }

            if let manual = userManuallyDisconnectedSerial,
               !discovered.contains(where: { $0.serial == manual }) {
                userManuallyDisconnectedSerial = nil
            }

            if autoConnectUSB,
               status == .idle,
               let target = selectedDevice,
               target.state.isReady,
               target.serial != userManuallyDisconnectedSerial {
                await connect(to: target)
            }
        } catch {
            if case .idle = status {
                status = .error(error.localizedDescription)
            }
        }
    }

    public func connectSelected() {
        guard let device = selectedDevice else {
            status = .error("No Android device detected over USB.")
            return
        }
        userManuallyDisconnectedSerial = nil
        Task {
            await connect(to: device)
        }
    }

    public func connect(to device: AndroidDevice) async {
        guard device.state.isReady else {
            status = .error("\(device.shortName): \(device.state.statusLabel)")
            return
        }
        guard let adb = adbClient else {
            status = .error(AdbError.adbNotFound.localizedDescription)
            return
        }

        tearDownActiveStream()
        selectedDeviceSerial = device.serial
        status = .connecting("Starting agent on \(device.shortName)…")

        do {
            let server = try await adb.startDeviceServer(
                serial: device.serial,
                maxSize: qualityPreset.maxDimension,
                bitRate: qualityPreset.bitRate
            )
            self.runningServer = server

            let sock = LowLatencySocket()
            try sock.connectLocalhost(port: server.localPort)
            // Immediately authenticate the localhost socket with the 128-bit one-time token
            try sock.sendExact(server.sessionToken)
            self.socket = sock

            let videoDecoder = H264VideoDecoder { [weak self] pixelBuffer, _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.onDecodedFrame?(pixelBuffer)
                    self.recordDecodedFrameTick()
                }
            }
            self.decoder = videoDecoder

            startStreamReaderLoop(socket: sock, decoder: videoDecoder, adb: adb, server: server)
        } catch {
            tearDownActiveStream()
            status = .error(error.localizedDescription)
        }
    }

    public func disconnect(manual: Bool = true) {
        if manual {
            userManuallyDisconnectedSerial = selectedDeviceSerial
        }
        tearDownActiveStream()
        status = .idle
        currentFPS = 0
    }

    public func reconnectWithNewQuality() {
        guard isStreaming, let device = selectedDevice else { return }
        Task {
            await connect(to: device)
        }
    }

    private func tearDownActiveStream() {
        socket?.close()
        socket = nil

        decoder?.invalidate()
        decoder = nil

        if let server = runningServer, let adb = adbClient {
            adb.stopDeviceServer(server)
        }
        runningServer = nil
    }

    private func startStreamReaderLoop(
        socket: LowLatencySocket,
        decoder: H264VideoDecoder,
        adb: AdbClient,
        server: RunningDeviceServer
    ) {
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            do {
                let handshakeData = try socket.readExact(count: MirrorWireConstants.handshakeByteLength)
                let handshake = try ServerHandshake.parse(from: handshakeData)

                DispatchQueue.main.async {
                    guard let self, self.socket === socket else { return }
                    self.videoSize = CGSize(width: handshake.videoWidth, height: handshake.videoHeight)
                    self.physicalSize = CGSize(width: handshake.physicalWidth, height: handshake.physicalHeight)
                    self.status = .streaming(deviceName: handshake.deviceName)
                }

                while true {
                    let typeData = try socket.readExact(count: 1)
                    let packetType = typeData[0]

                    switch packetType {
                    case MirrorWireConstants.packetVideoFrame:
                        // 1 byte flags + 8 bytes PTS + 4 bytes length = 13 bytes
                        let header = try socket.readExact(count: 13)
                        let headerBytes = [UInt8](header)
                        let ptsUs = readInt64BE(headerBytes, at: 1)
                        let length = Int(readUInt32BE(headerBytes, at: 9))
                        guard length >= 0 && length <= 16 * 1024 * 1024 else {
                            throw ProtocolError.truncatedPacket
                        }
                        if length > 0 {
                            let payload = try socket.readExact(count: length)
                            decoder.decodeAnnexBPacket(payload, ptsUs: ptsUs)
                        }

                    case MirrorWireConstants.packetDisplayConfig:
                        let configPayload = try socket.readExact(count: DisplayConfigPacket.payloadByteLength)
                        let config = try DisplayConfigPacket.parsePayload(configPayload)
                        DispatchQueue.main.async {
                            guard let self, self.socket === socket else { return }
                            self.videoSize = CGSize(width: config.videoWidth, height: config.videoHeight)
                            self.physicalSize = CGSize(width: config.physicalWidth, height: config.physicalHeight)
                            self.panOffset = .zero
                        }

                    default:
                        throw ProtocolError.unknownPacketType(packetType)
                    }
                }
            } catch {
                adb.stopDeviceServer(server)
                DispatchQueue.main.async {
                    guard let self, self.socket === socket else { return }
                    self.tearDownActiveStream()
                    self.status = .idle
                    self.currentFPS = 0
                }
            }
        }
    }

    private func recordDecodedFrameTick() {
        frameCounter += 1
        let now = CFAbsoluteTimeGetCurrent()
        let elapsed = now - lastFPSTick
        if elapsed >= 1.0 {
            currentFPS = Int(round(Double(frameCounter) / elapsed))
            frameCounter = 0
            lastFPSTick = now
        }
    }

    // MARK: - Device Input & Navigation Actions

    public func sendTouch(action: TouchAction, pointerId: Int32 = 0, normX: Float, normY: Float) {
        guard let socket else { return }
        socket.sendAsync(
            ControlPacketEncoder.touch(
                action: action,
                pointerId: pointerId,
                normX: normX,
                normY: normY
            )
        )
    }

    public func sendScroll(normX: Float, normY: Float, deltaX: CGFloat, deltaY: CGFloat, precise: Bool) {
        guard let socket else { return }
        let divisor: CGFloat = precise ? 18.0 : 2.5
        let hScroll = Float(deltaX / divisor).clamped(to: -8.0...8.0)
        let vScroll = Float(deltaY / divisor).clamped(to: -8.0...8.0)
        guard abs(hScroll) > 0.005 || abs(vScroll) > 0.005 else { return }

        socket.sendAsync(
            ControlPacketEncoder.scroll(
                normX: normX,
                normY: normY,
                hScroll: hScroll,
                vScroll: vScroll
            )
        )
    }

    public func sendTrackpadPinch(centerNorm: CGPoint, magnificationDelta: CGFloat, phase: NSEvent.Phase) {
        guard socket != nil else { return }
        let cx = Float(centerNorm.x)
        let cy = Float(centerNorm.y)

        if phase.contains(.began) {
            pinchActive = true
            pinchSpan = 0.12
            sendTouch(action: .down, pointerId: 0, normX: (cx - pinchSpan).clamped(to: 0.02...0.98), normY: cy)
            sendTouch(action: .down, pointerId: 1, normX: (cx + pinchSpan).clamped(to: 0.02...0.98), normY: cy)
        } else if phase.contains(.changed), pinchActive {
            pinchSpan = (pinchSpan + Float(magnificationDelta) * 0.22).clamped(to: 0.02...0.45)
            sendTouch(action: .move, pointerId: 0, normX: (cx - pinchSpan).clamped(to: 0.01...0.99), normY: cy)
            sendTouch(action: .move, pointerId: 1, normX: (cx + pinchSpan).clamped(to: 0.01...0.99), normY: cy)
        } else if phase.contains(.ended) || phase.contains(.cancelled) {
            if pinchActive {
                sendTouch(action: .up, pointerId: 1, normX: (cx + pinchSpan).clamped(to: 0.01...0.99), normY: cy)
                sendTouch(action: .up, pointerId: 0, normX: (cx - pinchSpan).clamped(to: 0.01...0.99), normY: cy)
                pinchActive = false
            }
        }
    }

    public func navigateBack() {
        clickKey(AndroidKeyCode.back)
    }

    public func navigateHome() {
        clickKey(AndroidKeyCode.home)
    }

    public func navigateRecents() {
        clickKey(AndroidKeyCode.appSwitch)
    }

    public func togglePower() {
        clickKey(AndroidKeyCode.power)
    }

    public func wakeScreen() {
        socket?.sendAsync(ControlPacketEncoder.command(.wakeScreen))
    }

    public func volumeUp() {
        clickKey(AndroidKeyCode.volumeUp)
    }

    public func volumeDown() {
        clickKey(AndroidKeyCode.volumeDown)
    }

    public func expandNotifications() {
        socket?.sendAsync(ControlPacketEncoder.command(.expandNotifications))
    }

    public func clickKey(_ keyCode: Int32, meta: Int32 = 0) {
        socket?.sendAsync(ControlPacketEncoder.key(action: .click, keyCode: keyCode, metaState: meta))
    }

    public func sendText(_ text: String) {
        guard !text.isEmpty else { return }
        socket?.sendAsync(ControlPacketEncoder.text(text))
    }

    public func pasteMacClipboard() {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            showToast("Mac clipboard is empty")
            return
        }
        socket?.sendAsync(ControlPacketEncoder.clipboard(text, pasteImmediately: true))
        showToast("Pasted clipboard to device")
    }

    public func saveScreenshot() {
        guard let cgImage = decoder?.snapshotCGImage() else {
            showToast("No video frame available yet")
            return
        }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        panel.nameFieldStringValue = "android_screenshot_\(formatter.string(from: Date())).png"

            if panel.runModal() == .OK, let destURL = panel.url {
            let bitmapRep = NSBitmapImageRep(cgImage: cgImage)
            if let pngData = bitmapRep.representation(using: .png, properties: [:]) {
                do {
                    try pngData.write(to: destURL)
                    showToast("Saved screenshot")
                } catch {
                    showToast("Failed to save screenshot")
                }
            }
        }
    }

    // MARK: - Viewport Zoom, Pan & Mac Window Scaling

    public var zoomPercentage: Int {
        Int(round(zoomScale * 100))
    }

    public var isZoomedIn: Bool {
        zoomScale > 1.005
    }

    public func zoomIn() {
        let stepped = (round(zoomScale * 4.0) + 1.0) / 4.0
        setZoom(stepped)
    }

    public func zoomOut() {
        let stepped = (round(zoomScale * 4.0) - 1.0) / 4.0
        setZoom(stepped)
    }

    public func resetZoom() {
        zoomScale = 1.0
        panOffset = .zero
    }

    public func setZoom(_ newScale: CGFloat) {
        let clamped = newScale.clamped(to: VideoViewportGeometry.minZoomScale...VideoViewportGeometry.maxZoomScale)
        zoomScale = clamped
        if clamped <= 1.005 {
            panOffset = .zero
        }
    }

    /// Smoothly zooms around a specific cursor location inside `containerBounds` (top-left coordinates)
    /// so the UI element under the cursor remains anchored in place.
    public func zoomAroundPoint(
        _ topLeftPoint: CGPoint,
        in containerBounds: CGRect,
        scaleDelta: CGFloat
    ) {
        let oldScale = zoomScale
        let newScale = (oldScale + scaleDelta)
            .clamped(to: VideoViewportGeometry.minZoomScale...VideoViewportGeometry.maxZoomScale)
        guard abs(newScale - oldScale) > 0.0005 else { return }

        if newScale <= 1.002 {
            resetZoom()
            return
        }

        let anchorNorm = VideoViewportGeometry.normalizedPoint(
            for: topLeftPoint,
            videoSize: videoSize,
            in: containerBounds,
            zoomScale: oldScale,
            panOffset: panOffset,
            clampToEdges: true
        ) ?? CGPoint(x: 0.5, y: 0.5)

        let base = VideoViewportGeometry.fittedRect(videoSize: videoSize, in: containerBounds)
        let newWidth = base.width * newScale
        let newHeight = base.height * newScale

        // Solve for center so topLeftPoint == newMin + anchorNorm * newSize
        let desiredMinX = topLeftPoint.x - anchorNorm.x * newWidth
        let desiredMinY = topLeftPoint.y - anchorNorm.y * newHeight
        let desiredCenterX = desiredMinX + newWidth * 0.5
        let desiredCenterY = desiredMinY + newHeight * 0.5
        let rawPan = CGPoint(
            x: desiredCenterX - containerBounds.midX,
            y: desiredCenterY - containerBounds.midY
        )

        zoomScale = newScale
        panOffset = VideoViewportGeometry.clampedPanOffset(
            rawPan,
            videoSize: videoSize,
            in: containerBounds,
            zoomScale: newScale
        )
    }

    public func pan(byDelta deltaTopLeft: CGPoint, in containerBounds: CGRect) {
        guard isZoomedIn else { return }
        let candidate = CGPoint(
            x: panOffset.x + deltaTopLeft.x,
            y: panOffset.y + deltaTopLeft.y
        )
        panOffset = VideoViewportGeometry.clampedPanOffset(
            candidate,
            videoSize: videoSize,
            in: containerBounds,
            zoomScale: zoomScale
        )
    }

    public func applyWindowScale(_ preset: WindowScalePreset) {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible }) else {
            return
        }
        if window.styleMask.contains(.fullScreen) {
            window.toggleFullScreen(nil)
            return
        }

        let visible = (window.screen ?? NSScreen.main)?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)

        let chromeWidth: CGFloat = 104
        let chromeHeight: CGFloat = 156

        let aspect: CGFloat = (videoSize.width > 0 && videoSize.height > 0)
            ? (videoSize.width / videoSize.height)
            : (9.0 / 19.5)

        let maxPhoneHeight = max(440, visible.height - chromeHeight - 8)
        let maxPhoneWidth = max(320, visible.width - chromeWidth - 8)

        let targetPhoneHeight: CGFloat
        switch preset {
        case .standard:
            targetPhoneHeight = min(720, maxPhoneHeight)
        case .large:
            targetPhoneHeight = min(900, maxPhoneHeight)
        case .extraLarge:
            targetPhoneHeight = min(1120, maxPhoneHeight)
        case .fitDisplay:
            targetPhoneHeight = maxPhoneHeight
        }

        let effectiveAspect = aspect * min(max(1.0, zoomScale), 2.0)
        var phoneHeight = targetPhoneHeight
        var phoneWidth = phoneHeight * effectiveAspect

        if phoneWidth > maxPhoneWidth {
            phoneWidth = maxPhoneWidth
            if aspect > 1.0 {
                phoneHeight = min(maxPhoneHeight, phoneWidth / effectiveAspect)
            }
        }

        let newWidth = max(430, min(visible.width, round(phoneWidth + chromeWidth)))
        let newHeight = max(580, min(visible.height, round(phoneHeight + chromeHeight)))

        let currentFrame = window.frame
        var originX = currentFrame.midX - newWidth * 0.5
        var originY = currentFrame.midY - newHeight * 0.5

        originX = min(max(visible.minX, originX), visible.maxX - newWidth)
        originY = min(max(visible.minY, originY), visible.maxY - newHeight)

        let targetFrame = CGRect(x: originX, y: originY, width: newWidth, height: newHeight)
        window.setFrame(targetFrame, display: true, animate: true)
        showToast(preset.rawValue)
    }

    public func toggleFullScreen() {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible }) else {
            return
        }
        window.toggleFullScreen(nil)
    }

    private func showToast(_ message: String) {
        toastMessage = message
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if self?.toastMessage == message {
                self?.toastMessage = nil
            }
        }
    }
}

private extension Comparable {
    func clamped(to limits: ClosedRange<Self>) -> Self {
        min(max(self, limits.lowerBound), limits.upperBound)
    }
}
