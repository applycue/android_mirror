import SwiftUI

public struct MainMirrorView: View {
    @ObservedObject var session: MirrorSession

    public init(session: MirrorSession) {
        self.session = session
    }

    private var videoAspectRatio: CGFloat {
        guard session.videoSize.width > 0, session.videoSize.height > 0 else {
            return 9.0 / 19.5
        }
        return session.videoSize.width / session.videoSize.height
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerToolbar

            Divider()
                .overlay(Color.white.opacity(0.08))

            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.07, green: 0.08, blue: 0.10),
                        Color(red: 0.04, green: 0.04, blue: 0.06)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()

                HStack(spacing: 16) {
                    Spacer(minLength: 4)

                    phoneViewportContainer

                    sideUtilityRail

                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)

                if let toast = session.toastMessage {
                    VStack {
                        Spacer()
                        Text(toast)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 1))
                            .shadow(radius: 10)
                            .padding(.bottom, 14)
                    }
                    .transition(.opacity)
                }
            }

            Divider()
                .overlay(Color.white.opacity(0.08))

            androidNavigationBar
        }
        .preferredColorScheme(.dark)
        .frame(minWidth: 440, minHeight: 580)
    }

    // MARK: - Top Toolbar

    private var headerToolbar: some View {
        HStack(spacing: 10) {
            statusBadge

            Spacer(minLength: 8)

            // USB Device Selector
            Menu {
                if session.devices.isEmpty {
                    Text("No USB devices detected")
                } else {
                    ForEach(session.devices) { device in
                        Button {
                            session.selectedDeviceSerial = device.serial
                            if device.state.isReady {
                                Task { await session.connect(to: device) }
                            }
                        } label: {
                            HStack {
                                Text("\(device.displayName) — \(device.state.statusLabel)")
                                if session.selectedDeviceSerial == device.serial {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
                Divider()
                Toggle("Auto-connect USB", isOn: $session.autoConnectUSB)
                Button("Refresh USB Devices") {
                    Task { await session.refreshDevices() }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "cable.connector")
                        .font(.system(size: 12, weight: .semibold))
                    Text(session.selectedDevice?.shortName ?? "No USB Device")
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))

            // Zoom & Window Size Control Group
            zoomToolbarControl

            // Quality Selector
            Menu {
                Picker("Quality", selection: $session.qualityPreset) {
                    ForEach(StreamQualityPreset.allCases) { preset in
                        Text(preset.rawValue).tag(preset)
                    }
                }
                .onChange(of: session.qualityPreset) { _, _ in
                    session.reconnectWithNewQuality()
                }
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 12, weight: .semibold))
                    .padding(6)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
            .help("Stream Resolution & Bitrate")

            // Connect / Disconnect Action
            if session.isStreaming {
                Button {
                    session.disconnect(manual: true)
                } label: {
                    Text("Disconnect")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                }
                .buttonStyle(.plain)
                .background(Color.red.opacity(0.24), in: RoundedRectangle(cornerRadius: 7))
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(Color.red.opacity(0.45), lineWidth: 1)
                )
            } else {
                Button {
                    session.connectSelected()
                } label: {
                    Text("Connect")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                }
                .buttonStyle(.plain)
                .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 7))
                .disabled(session.selectedDevice == nil)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(red: 0.10, green: 0.11, blue: 0.14))
    }

    @ViewBuilder
    private var statusBadge: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 8, height: 8)
                .shadow(color: statusDotColor.opacity(0.7), radius: 4)

            VStack(alignment: .leading, spacing: 1) {
                Text(statusPrimaryText)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                if let subtitle = statusSecondaryText {
                    Text(subtitle)
                        .font(.system(size: 10, weight: .regular, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                }
            }
        }
    }

    private var statusDotColor: Color {
        switch session.status {
        case .streaming:
            return .green
        case .connecting:
            return .yellow
        case .idle:
            if let dev = session.selectedDevice {
                return dev.state.isReady ? .blue : .orange
            }
            return .gray
        case .error:
            return .red
        }
    }

    private var statusPrimaryText: String {
        switch session.status {
        case .streaming(let name):
            return name
        case .connecting(let msg):
            return msg
        case .idle:
            if let dev = session.selectedDevice {
                return "\(dev.shortName) • \(dev.state.statusLabel)"
            }
            return "Connect Android via USB"
        case .error(let err):
            return err
        }
    }

    private var statusSecondaryText: String? {
        guard case .streaming = session.status else { return nil }
        let pw = Int(session.physicalSize.width)
        let ph = Int(session.physicalSize.height)
        return "\(pw)×\(ph) • \(session.currentFPS) FPS"
    }

    // MARK: - Zoom & Screen Size Toolbar Control

    private var zoomToolbarControl: some View {
        HStack(spacing: 2) {
            Button {
                session.zoomOut()
            } label: {
                Image(systemName: "minus.magnifyingglass")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .disabled(session.zoomScale <= 1.005)
            .opacity(session.zoomScale <= 1.005 ? 0.4 : 1.0)
            .help("Zoom Out (⌘-)")

            Menu {
                Section("Viewport Magnifier Zoom") {
                    ForEach([1.0, 1.25, 1.5, 2.0, 3.0, 4.0], id: \.self) { level in
                        Button {
                            session.setZoom(level)
                        } label: {
                            HStack {
                                Text("\(Int(level * 100))%\(level == 1.0 ? " (Actual)" : "")")
                                if abs(session.zoomScale - level) < 0.05 {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                    if session.isZoomedIn {
                        Button("Reset Zoom & Pan (⌘0)") {
                            session.resetZoom()
                        }
                    }
                }

                Divider()

                Section("Bigger Screen / Window Size") {
                    ForEach(WindowScalePreset.allCases) { preset in
                        Button(preset.rawValue) {
                            session.applyWindowScale(preset)
                        }
                    }
                    Button("Toggle Full Screen (⌃⌘F)") {
                        session.toggleFullScreen()
                    }
                }
            } label: {
                Text("\(session.zoomPercentage)%")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 3)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Zoom Level & Window Size Presets")

            Button {
                session.zoomIn()
            } label: {
                Image(systemName: "plus.magnifyingglass")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .disabled(session.zoomScale >= VideoViewportGeometry.maxZoomScale - 0.005)
            .opacity(session.zoomScale >= VideoViewportGeometry.maxZoomScale - 0.005 ? 0.4 : 1.0)
            .help("Zoom In (⌘+)")
        }
        .padding(.horizontal, 4)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
    }

    // MARK: - Phone Bezel & Interactive Screen

    private var phoneViewportContainer: some View {
        GeometryReader { geo in
            let availW = max(120, geo.size.width)
            let availH = max(120, geo.size.height)
            let aspect = max(0.2, videoAspectRatio)

            let baseH = min(availH, availW / aspect)
            let baseW = baseH * aspect

            let containerW = min(availW, baseW * session.zoomScale)
            let containerH = min(availH, baseH * session.zoomScale)

            ZStack {
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .fill(Color(white: 0.03))
                    .overlay(
                        RoundedRectangle(cornerRadius: 28, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.24), Color.white.opacity(0.07)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 2
                            )
                    )
                    .shadow(color: .black.opacity(0.65), radius: 22, x: 0, y: 12)

                InteractiveScreenView(session: session)
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .padding(7)

                if session.isZoomedIn {
                    VStack {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 10, weight: .bold))
                            Text("\(session.zoomPercentage)% • ⌥-Drag to pan")
                                .font(.system(size: 11, weight: .medium))
                            Button("Reset") {
                                session.resetZoom()
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(Color.accentColor)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                        .padding(.top, 14)

                        Spacer()
                    }
                }

                if !session.isStreaming {
                    emptyStateOverlay
                        .padding(24)
                }
            }
            .frame(width: containerW, height: containerH)
            .position(x: geo.size.width * 0.5, y: geo.size.height * 0.5)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyStateOverlay: some View {
        VStack(spacing: 14) {
            Image(systemName: emptyStateIcon)
                .font(.system(size: 38, weight: .light))
                .foregroundStyle(.white.opacity(0.75))

            Text(emptyStateTitle)
                .font(.system(size: 16, weight: .semibold))
                .multilineTextAlignment(.center)

            Text(emptyStateSubtitle)
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.65))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 260)

            if case .connecting = session.status {
                ProgressView()
                    .controlSize(.small)
                    .padding(.top, 4)
            } else if let device = session.selectedDevice, device.state.isReady {
                Button {
                    session.connectSelected()
                } label: {
                    Label("Start Mirroring \(device.shortName)", systemImage: "play.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .padding(.top, 4)
            } else {
                Button {
                    Task { await session.refreshDevices() }
                } label: {
                    Label("Scan USB Devices", systemImage: "arrow.clockwise")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.bordered)
                .padding(.top, 4)
            }
        }
        .padding(22)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.white.opacity(0.12), lineWidth: 1)
        )
    }

    private var emptyStateIcon: String {
        if case .connecting = session.status {
            return "bolt.horizontal.circle"
        }
        if let dev = session.selectedDevice, dev.state == .unauthorized {
            return "lock.iphone"
        }
        return "iphone.gen3"
    }

    private var emptyStateTitle: String {
        switch session.status {
        case .connecting:
            return "Connecting over USB…"
        case .error:
            return "Connection Issue"
        default:
            if let dev = session.selectedDevice {
                if dev.state == .unauthorized {
                    return "Authorize USB Debugging"
                }
                return dev.shortName
            }
            return "Waiting for USB Android Device"
        }
    }

    private var emptyStateSubtitle: String {
        switch session.status {
        case .connecting(let detail):
            return detail
        case .error(let message):
            return message
        default:
            if let dev = session.selectedDevice {
                if dev.state == .unauthorized {
                    return "Check your phone screen and tap “Allow” on the USB Debugging prompt."
                }
                return "Ready to stream 60 FPS video with live touch, swipe, scroll, and Mac keyboard input."
            }
            return "1. Plug in your Android device via USB\n2. Enable Developer Options → USB Debugging\n3. Approve the prompt on your phone"
        }
    }

    // MARK: - Side Hardware & Utility Buttons

    private var sideUtilityRail: some View {
        VStack(spacing: 10) {
            // Always-enabled bigger-screen & zoom buttons
            utilityIconButton(
                icon: "arrow.up.left.and.arrow.down.right",
                tooltip: "Fit Mac Screen Height (⌃⌘Z)"
            ) {
                session.applyWindowScale(.fitDisplay)
            }

            utilityIconButton(
                icon: "plus.magnifyingglass",
                tooltip: "Zoom In (⌘+ / ⌘-Scroll)"
            ) {
                session.zoomIn()
            }

            if session.isZoomedIn {
                utilityIconButton(
                    icon: "1.magnifyingglass",
                    tooltip: "Reset Zoom to 100% (⌘0)"
                ) {
                    session.resetZoom()
                }
            }

            Divider()
                .frame(width: 24)
                .overlay(Color.white.opacity(0.14))

            VStack(spacing: 10) {
                utilityIconButton(
                    icon: "power",
                    tooltip: "Power / Lock Button"
                ) {
                    session.togglePower()
                }

                utilityIconButton(
                    icon: "sun.max.fill",
                    tooltip: "Wake Screen (⌘K)"
                ) {
                    session.wakeScreen()
                }

                Divider()
                    .frame(width: 24)
                    .overlay(Color.white.opacity(0.14))

                utilityIconButton(
                    icon: "speaker.wave.3.fill",
                    tooltip: "Volume Up"
                ) {
                    session.volumeUp()
                }

                utilityIconButton(
                    icon: "speaker.wave.1.fill",
                    tooltip: "Volume Down"
                ) {
                    session.volumeDown()
                }

                Divider()
                    .frame(width: 24)
                    .overlay(Color.white.opacity(0.14))

                utilityIconButton(
                    icon: "bell.badge.fill",
                    tooltip: "Expand Notification Shade"
                ) {
                    session.expandNotifications()
                }

                utilityIconButton(
                    icon: "doc.on.clipboard.fill",
                    tooltip: "Paste Mac Clipboard to Device (⌘V)"
                ) {
                    session.pasteMacClipboard()
                }

                utilityIconButton(
                    icon: "camera.fill",
                    tooltip: "Save PNG Screenshot (⌘S)"
                ) {
                    session.saveScreenshot()
                }
            }
            .disabled(!session.isStreaming)
            .opacity(session.isStreaming ? 1.0 : 0.45)
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 8)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.white.opacity(0.09), lineWidth: 1)
        )
    }

    private func utilityIconButton(icon: String, tooltip: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.88))
                .frame(width: 32, height: 32)
                .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(TactileIconButtonStyle())
        .help(tooltip)
    }

    // MARK: - Bottom Android System Navigation Bar (Back • Home • Recents)

    private var androidNavigationBar: some View {
        HStack(spacing: 0) {
            navButton(
                title: "Back",
                icon: "play.fill",
                rotateDegrees: 180,
                shortcutHint: "Esc / Right-Click"
            ) {
                session.navigateBack()
            }

            navButton(
                title: "Home",
                icon: "circle.fill",
                rotateDegrees: 0,
                shortcutHint: "⇧⌘H"
            ) {
                session.navigateHome()
            }

            navButton(
                title: "Recents",
                icon: "square.fill",
                rotateDegrees: 0,
                shortcutHint: "⇧⌘R"
            ) {
                session.navigateRecents()
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(Color(red: 0.09, green: 0.10, blue: 0.13))
        .disabled(!session.isStreaming)
        .opacity(session.isStreaming ? 1.0 : 0.45)
    }

    private func navButton(
        title: String,
        icon: String,
        rotateDegrees: Double,
        shortcutHint: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .rotationEffect(.degrees(rotateDegrees))
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.72))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(TactileIconButtonStyle())
        .help("\(title) (\(shortcutHint))")
    }
}

private struct TactileIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(configuration.isPressed ? Color.white.opacity(0.18) : Color.clear)
            )
            .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}
