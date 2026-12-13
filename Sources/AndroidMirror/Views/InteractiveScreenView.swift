import AppKit
import CoreVideo
import IOSurface
import QuartzCore
import SwiftUI

/// SwiftUI wrapper around `VideoCanvasNSView` providing zero-copy GPU frame display,
/// viewport zoom/pan, and real-time mouse tap/drag, trackpad scroll/pinch, and Mac keyboard forwarding.
public struct InteractiveScreenView: NSViewRepresentable {
    @ObservedObject var session: MirrorSession

    public init(session: MirrorSession) {
        self.session = session
    }

    public func makeNSView(context: Context) -> VideoCanvasNSView {
        let view = VideoCanvasNSView()
        view.session = session
        view.applyViewportTransform(
            videoSize: session.videoSize,
            zoomScale: session.zoomScale,
            panOffset: session.panOffset
        )
        session.onDecodedFrame = { [weak view] pixelBuffer in
            view?.displayPixelBuffer(pixelBuffer)
        }
        return view
    }

    public func updateNSView(_ nsView: VideoCanvasNSView, context: Context) {
        nsView.session = session
        nsView.applyViewportTransform(
            videoSize: session.videoSize,
            zoomScale: session.zoomScale,
            panOffset: session.panOffset
        )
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

/// Custom AppKit view that renders IOSurface-backed CVPixelBuffers directly via CoreAnimation,
/// supports smooth 1x-4x interactive zoom & pan, and captures sub-millisecond input events.
public final class VideoCanvasNSView: NSView {
    weak var session: MirrorSession?
    var currentVideoSize: CGSize = CGSize(width: 1080, height: 2400)
    var currentZoomScale: CGFloat = 1.0
    var currentPanOffset: CGPoint = .zero

    private let videoLayer = CALayer()
    private let touchDotLayer = CALayer()
    private var isDraggingTouch = false
    private var isPanningViewport = false
    private var lastPanTopLeftPoint: CGPoint = .zero
    private var pushedHandCursor = false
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
        rootLayer.masksToBounds = true

        videoLayer.contentsGravity = .resizeAspect
        videoLayer.magnificationFilter = .linear
        videoLayer.minificationFilter = .trilinear
        videoLayer.actions = [
            "contents": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull()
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

    public func applyViewportTransform(videoSize: CGSize, zoomScale: CGFloat, panOffset: CGPoint) {
        var needsUpdate = false
        if videoSize.width > 0 && videoSize.height > 0 && currentVideoSize != videoSize {
            currentVideoSize = videoSize
            needsUpdate = true
        }
        if abs(currentZoomScale - zoomScale) > 0.0001 {
            currentZoomScale = zoomScale
            needsUpdate = true
        }
        if currentPanOffset != panOffset {
            currentPanOffset = panOffset
            needsUpdate = true
        }
        if needsUpdate {
            updateVideoLayerFrame()
        }
    }

    override public func layout() {
        super.layout()
        updateVideoLayerFrame()
    }

    private func updateVideoLayerFrame() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let topLeftRect = VideoViewportGeometry.zoomedRect(
            videoSize: currentVideoSize,
            in: bounds,
            zoomScale: currentZoomScale,
            panOffset: currentPanOffset
        )
        let appKitRect = CGRect(
            x: topLeftRect.minX,
            y: bounds.height - topLeftRect.maxY,
            width: topLeftRect.width,
            height: topLeftRect.height
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.frame = appKitRect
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
        let newSize = CGSize(width: width, height: height)
        let sizeChanged = width > 0 && height > 0 && newSize != currentVideoSize
        if sizeChanged {
            currentVideoSize = newSize
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if sizeChanged {
            let topLeftRect = VideoViewportGeometry.zoomedRect(
                videoSize: currentVideoSize,
                in: bounds,
                zoomScale: currentZoomScale,
                panOffset: currentPanOffset
            )
            videoLayer.frame = CGRect(
                x: topLeftRect.minX,
                y: bounds.height - topLeftRect.maxY,
                width: topLeftRect.width,
                height: topLeftRect.height
            )
        }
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

    private func topLeftLocation(for event: NSEvent) -> (topLeft: CGPoint, local: CGPoint) {
        let local = convert(event.locationInWindow, from: nil)
        let topLeft = CGPoint(x: local.x, y: bounds.height - local.y)
        return (topLeft, local)
    }

    private func normalizedDevicePoint(for event: NSEvent, clampToEdges: Bool) -> (norm: CGPoint, viewPoint: CGPoint)? {
        let pts = topLeftLocation(for: event)
        guard let norm = VideoViewportGeometry.normalizedPoint(
            for: pts.topLeft,
            videoSize: currentVideoSize,
            in: bounds,
            zoomScale: currentZoomScale,
            panOffset: currentPanOffset,
            clampToEdges: clampToEdges
        ) else {
            return nil
        }
        return (norm, pts.local)
    }

    private func showTouchDot(at localPoint: CGPoint, visible: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        touchDotLayer.position = localPoint
        touchDotLayer.opacity = visible ? 1.0 : 0.0
        CATransaction.commit()
    }

    private func beginViewportPan(at topLeft: CGPoint) {
        isPanningViewport = true
        lastPanTopLeftPoint = topLeft
        if !pushedHandCursor {
            NSCursor.closedHand.push()
            pushedHandCursor = true
        }
    }

    private func updateViewportPan(to topLeft: CGPoint) {
        guard isPanningViewport, let session else { return }
        let delta = CGPoint(
            x: topLeft.x - lastPanTopLeftPoint.x,
            y: topLeft.y - lastPanTopLeftPoint.y
        )
        lastPanTopLeftPoint = topLeft
        session.pan(byDelta: delta, in: bounds)
    }

    private func endViewportPan() {
        isPanningViewport = false
        if pushedHandCursor {
            NSCursor.pop()
            pushedHandCursor = false
        }
    }

    // MARK: - Mouse -> Pan (Option-Drag / Middle-Drag) or Touch Tap / Drag / Long-Press

    override public func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let session else { return }

        // Option + Drag pans the zoomed viewport without sending touches to the phone
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.option) && session.isZoomedIn {
            beginViewportPan(at: topLeftLocation(for: event).topLeft)
            return
        }

        guard session.isStreaming else { return }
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
        if isPanningViewport {
            updateViewportPan(to: topLeftLocation(for: event).topLeft)
            return
        }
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
        if isPanningViewport {
            endViewportPan()
            return
        }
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

    override public func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let session, session.isZoomedIn else { return }
        beginViewportPan(at: topLeftLocation(for: event).topLeft)
    }

    override public func otherMouseDragged(with event: NSEvent) {
        if isPanningViewport {
            updateViewportPan(to: topLeftLocation(for: event).topLeft)
        }
    }

    override public func otherMouseUp(with event: NSEvent) {
        if isPanningViewport {
            endViewportPan()
        }
    }

    override public func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let session, session.isStreaming else { return }
        // Secondary click conveniently triggers Android Back navigation
        session.navigateBack()
    }

    // MARK: - Trackpad & Mouse Wheel Scroll (or Cmd/Option + Scroll to Zoom) + Pinch

    override public func scrollWheel(with event: NSEvent) {
        guard let session else { return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        // Cmd + Scroll or Option + Scroll zooms the Mac mirror viewport around the cursor
        if flags.contains(.command) || flags.contains(.option) {
            let pts = topLeftLocation(for: event)
            let sensitivity: CGFloat = event.hasPreciseScrollingDeltas ? 0.008 : 0.14
            let delta = event.scrollingDeltaY * sensitivity
            session.zoomAroundPoint(pts.topLeft, in: bounds, scaleDelta: delta)
            return
        }

        guard session.isStreaming else { return }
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
        guard let session else { return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        // Option + Pinch zooms the Mac viewport; regular Pinch forwards 2-finger pinch to Android
        if flags.contains(.option) || !session.isStreaming {
            let pts = topLeftLocation(for: event)
            session.zoomAroundPoint(pts.topLeft, in: bounds, scaleDelta: event.magnification * 1.4)
            return
        }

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
        if flags.contains(.command), !flags.contains(.shift), !flags.contains(.control) {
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
