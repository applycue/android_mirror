import AppKit
import CoreVideo
import IOSurface
import QuartzCore
import SwiftUI

/// SwiftUI wrapper around `VideoCanvasNSView` providing zero-copy GPU frame display
/// and real-time mouse tap/drag, trackpad scroll/pinch, and Mac keyboard forwarding.
public struct InteractiveScreenView: NSViewRepresentable {
    @ObservedObject var session: MirrorSession

    public init(session: MirrorSession) {
        self.session = session
    }

    public func makeNSView(context: Context) -> VideoCanvasNSView {
        let view = VideoCanvasNSView()
        view.session = session
        session.onDecodedFrame = { [weak view] pixelBuffer in
            view?.displayPixelBuffer(pixelBuffer)
        }
        return view
    }

    public func updateNSView(_ nsView: VideoCanvasNSView, context: Context) {
        nsView.session = session
        nsView.currentVideoSize = session.videoSize
        if session.onDecodedFrame == nil {
            session.onDecodedFrame = { [weak nsView] pixelBuffer in
                nsView?.displayPixelBuffer(pixelBuffer)
            }
        }
        if !session.isStreaming {
            nsView.clearFrame()
        }
    }
}

/// Custom AppKit view that renders IOSurface-backed CVPixelBuffers directly via CoreAnimation
/// and captures sub-millisecond mouse, trackpad, and keyboard events.
public final class VideoCanvasNSView: NSView {
    weak var session: MirrorSession?
    var currentVideoSize: CGSize = CGSize(width: 1080, height: 2400)

    private let videoLayer = CALayer()
    private let touchDotLayer = CALayer()
    private var isDraggingTouch = false
    private var trackingArea: NSTrackingArea?

    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupLayers()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupLayers()
    }

    private func setupLayers() {
        wantsLayer = true
        guard let rootLayer = self.layer else { return }
        rootLayer.backgroundColor = NSColor(calibratedWhite: 0.04, alpha: 1.0).cgColor

        videoLayer.contentsGravity = .resizeAspect
        videoLayer.magnificationFilter = .linear
        videoLayer.minificationFilter = .trilinear
        videoLayer.actions = [
            "contents": NSNull(),
            "bounds": NSNull(),
            "position": NSNull()
        ]
        rootLayer.addSublayer(videoLayer)

        let dotRadius: CGFloat = 14
        touchDotLayer.bounds = CGRect(x: 0, y: 0, width: dotRadius * 2, height: dotRadius * 2)
        touchDotLayer.cornerRadius = dotRadius
        touchDotLayer.backgroundColor = NSColor.white.withAlphaComponent(0.28).cgColor
        touchDotLayer.borderColor = NSColor.white.withAlphaComponent(0.75).cgColor
        touchDotLayer.borderWidth = 1.5
        touchDotLayer.opacity = 0.0
        touchDotLayer.actions = [
            "position": NSNull(),
            "opacity": NSNull()
        ]
        rootLayer.addSublayer(touchDotLayer)
    }

    override public func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.frame = bounds
        CATransaction.commit()
    }

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override public var acceptsFirstResponder: Bool { true }

    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public func displayPixelBuffer(_ pixelBuffer: CVPixelBuffer) {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        if width > 0 && height > 0 {
            currentVideoSize = CGSize(width: width, height: height)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let ioSurface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() {
            videoLayer.contents = ioSurface
        } else {
            videoLayer.contents = pixelBuffer
        }
        CATransaction.commit()
    }

    public func clearFrame() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.contents = nil
        touchDotLayer.opacity = 0.0
        CATransaction.commit()
    }

    // MARK: - Coordinate Conversion (AppKit bottom-left -> Android top-left normalized [0, 1])

    private func normalizedDevicePoint(for event: NSEvent, clampToEdges: Bool) -> (norm: CGPoint, viewPoint: CGPoint)? {
        let local = convert(event.locationInWindow, from: nil)
        let topLeftPoint = CGPoint(x: local.x, y: bounds.height - local.y)
        guard let norm = VideoViewportGeometry.normalizedPoint(
            for: topLeftPoint,
            videoSize: currentVideoSize,
            in: bounds,
            clampToEdges: clampToEdges
        ) else {
            return nil
        }
        return (norm, local)
    }

    private func showTouchDot(at localPoint: CGPoint, visible: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        touchDotLayer.position = localPoint
        touchDotLayer.opacity = visible ? 1.0 : 0.0
        CATransaction.commit()
    }

    // MARK: - Mouse -> Touch Tap / Drag / Long-Press / Right-Click Back

    override public func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let session, session.isStreaming else { return }
        guard let mapped = normalizedDevicePoint(for: event, clampToEdges: false) else {
            isDraggingTouch = false
            return
        }
        isDraggingTouch = true
        showTouchDot(at: mapped.viewPoint, visible: true)
        session.sendTouch(
            action: .down,
            pointerId: 0,
            normX: Float(mapped.norm.x),
            normY: Float(mapped.norm.y)
        )
    }

    override public func mouseDragged(with event: NSEvent) {
        guard isDraggingTouch, let session, session.isStreaming else { return }
        guard let mapped = normalizedDevicePoint(for: event, clampToEdges: true) else { return }
        showTouchDot(at: mapped.viewPoint, visible: true)
        session.sendTouch(
            action: .move,
            pointerId: 0,
            normX: Float(mapped.norm.x),
            normY: Float(mapped.norm.y)
        )
    }

    override public func mouseUp(with event: NSEvent) {
        guard isDraggingTouch else { return }
        isDraggingTouch = false
        showTouchDot(at: .zero, visible: false)

        guard let session, session.isStreaming else { return }
        if let mapped = normalizedDevicePoint(for: event, clampToEdges: true) {
            session.sendTouch(
                action: .up,
                pointerId: 0,
                normX: Float(mapped.norm.x),
                normY: Float(mapped.norm.y)
            )
        } else {
            session.sendTouch(action: .cancel, pointerId: 0, normX: 0.5, normY: 0.5)
        }
    }

    override public func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let session, session.isStreaming else { return }
        // Secondary click conveniently triggers Android Back navigation
        session.navigateBack()
    }

    // MARK: - Trackpad & Mouse Wheel Scroll + Pinch-to-Zoom

    override public func scrollWheel(with event: NSEvent) {
        guard let session, session.isStreaming else { return }
        let mapped = normalizedDevicePoint(for: event, clampToEdges: true)
        let normX = Float(mapped?.norm.x ?? 0.5)
        let normY = Float(mapped?.norm.y ?? 0.5)

        session.sendScroll(
            normX: normX,
            normY: normY,
            deltaX: -event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY,
            precise: event.hasPreciseScrollingDeltas
        )
    }

    override public func magnify(with event: NSEvent) {
        guard let session, session.isStreaming else { return }
        let center = normalizedDevicePoint(for: event, clampToEdges: true)?.norm ?? CGPoint(x: 0.5, y: 0.5)
        session.sendTrackpadPinch(
            centerNorm: center,
            magnificationDelta: event.magnification,
            phase: event.phase
        )
    }

    // MARK: - Mac Keyboard Typing & Command Shortcuts

    override public func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self,
              let session,
              session.isStreaming else {
            return super.performKeyEquivalent(with: event)
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command), !flags.contains(.shift) {
            let key = (event.charactersIgnoringModifiers ?? "").lowercased()
            if ["v", "a", "c", "x", "z", "["].contains(key) {
                handleKeyEvent(event, session: session)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override public func keyDown(with event: NSEvent) {
        guard let session, session.isStreaming else {
            super.keyDown(with: event)
            return
        }
        handleKeyEvent(event, session: session)
    }

    private func handleKeyEvent(_ event: NSEvent, session: MirrorSession) {
        guard let mapped = MacKeyboardMapper.mapKeyDown(
            keyCode: event.keyCode,
            characters: event.characters,
            charactersIgnoringModifiers: event.charactersIgnoringModifiers,
            modifierFlags: event.modifierFlags
        ) else {
            return
        }

        switch mapped {
        case .androidKey(let code, let meta):
            session.clickKey(code, meta: meta)
        case .text(let str):
            session.sendText(str)
        case .pasteClipboard:
            session.pasteMacClipboard()
        }
    }
}
