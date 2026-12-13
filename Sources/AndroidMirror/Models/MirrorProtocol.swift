import AppKit
import CoreGraphics
import Foundation
import Security

public enum MirrorWireConstants {
    public static let magic: [UInt8] = [0x41, 0x4D, 0x49, 0x52] // "AMIR"
    public static let authTokenByteLength = 16
    public static let deviceNameLength = 64
    public static let handshakeByteLength = 4 + 64 + 4 + 4 + 4 + 4 + 1 // 85 bytes

    // Server -> Mac packet types
    public static let packetVideoFrame: UInt8 = 0x01
    public static let packetDisplayConfig: UInt8 = 0x02

    // Video packet flags
    public static let videoFlagConfig: UInt8 = 1 << 0
    public static let videoFlagKeyframe: UInt8 = 1 << 1

    // Mac -> Server control packet types
    public static let msgTouch: UInt8 = 0x10
    public static let msgScroll: UInt8 = 0x11
    public static let msgKey: UInt8 = 0x12
    public static let msgText: UInt8 = 0x13
    public static let msgClipboard: UInt8 = 0x14
    public static let msgCommand: UInt8 = 0x15
}

public enum TouchAction: UInt8, Sendable {
    case down = 0
    case up = 1
    case move = 2
    case cancel = 3
}

public enum KeyAction: UInt8, Sendable {
    case down = 0
    case up = 1
    case click = 2
}

public enum ServerCommand: UInt8, Sendable {
    case requestSyncFrame = 0
    case wakeScreen = 1
    case expandNotifications = 2
    case collapsePanels = 3
}

public enum AndroidKeyCode {
    public static let home: Int32 = 3
    public static let back: Int32 = 4
    public static let dpadUp: Int32 = 19
    public static let dpadDown: Int32 = 20
    public static let dpadLeft: Int32 = 21
    public static let dpadRight: Int32 = 22
    public static let volumeUp: Int32 = 24
    public static let volumeDown: Int32 = 25
    public static let power: Int32 = 26
    public static let a: Int32 = 29
    public static let c: Int32 = 31
    public static let v: Int32 = 50
    public static let x: Int32 = 52
    public static let z: Int32 = 54
    public static let tab: Int32 = 61
    public static let space: Int32 = 62
    public static let enter: Int32 = 66
    public static let backspace: Int32 = 67
    public static let pageUp: Int32 = 92
    public static let pageDown: Int32 = 93
    public static let escape: Int32 = 111
    public static let forwardDelete: Int32 = 112
    public static let moveHome: Int32 = 122
    public static let moveEnd: Int32 = 123
    public static let volumeMute: Int32 = 164
    public static let appSwitch: Int32 = 187 // Recents / Overview
    public static let wakeUp: Int32 = 224
    public static let sleep: Int32 = 223
    public static let cut: Int32 = 277
    public static let copy: Int32 = 278
    public static let paste: Int32 = 279

    // Android KeyEvent metaState masks
    public static let metaShiftOn: Int32 = 0x0001
    public static let metaAltOn: Int32 = 0x0002
    public static let metaCtrlOn: Int32 = 0x1000
}

public struct ServerHandshake: Equatable, Sendable {
    public let deviceName: String
    public let videoWidth: Int
    public let videoHeight: Int
    public let physicalWidth: Int
    public let physicalHeight: Int
    public let rotation: Int

    public static func parse(from data: Data) throws -> ServerHandshake {
        guard data.count >= MirrorWireConstants.handshakeByteLength else {
            throw ProtocolError.truncatedHandshake(data.count)
        }
        let bytes = [UInt8](data.prefix(MirrorWireConstants.handshakeByteLength))
        guard Array(bytes[0..<4]) == MirrorWireConstants.magic else {
            throw ProtocolError.invalidMagic
        }

        let nameSlice = bytes[4..<(4 + MirrorWireConstants.deviceNameLength)]
        let trimmedNameBytes = nameSlice.prefix { $0 != 0 }
        let deviceName = String(decoding: trimmedNameBytes, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let offset = 4 + MirrorWireConstants.deviceNameLength
        let videoW = Int(readUInt32BE(bytes, at: offset))
        let videoH = Int(readUInt32BE(bytes, at: offset + 4))
        let physW = Int(readUInt32BE(bytes, at: offset + 8))
        let physH = Int(readUInt32BE(bytes, at: offset + 12))
        let rotation = Int(bytes[offset + 16])

        return ServerHandshake(
            deviceName: deviceName.isEmpty ? "Android Device" : deviceName,
            videoWidth: videoW,
            videoHeight: videoH,
            physicalWidth: physW,
            physicalHeight: physH,
            rotation: rotation
        )
    }
}

public struct DisplayConfigPacket: Equatable, Sendable {
    public let videoWidth: Int
    public let videoHeight: Int
    public let physicalWidth: Int
    public let physicalHeight: Int
    public let rotation: Int

    public static let payloadByteLength = 17

    public static func parsePayload(_ data: Data) throws -> DisplayConfigPacket {
        guard data.count >= payloadByteLength else {
            throw ProtocolError.truncatedPacket
        }
        let b = [UInt8](data.prefix(payloadByteLength))
        return DisplayConfigPacket(
            videoWidth: Int(readUInt32BE(b, at: 0)),
            videoHeight: Int(readUInt32BE(b, at: 4)),
            physicalWidth: Int(readUInt32BE(b, at: 8)),
            physicalHeight: Int(readUInt32BE(b, at: 12)),
            rotation: Int(b[16])
        )
    }
}

public enum ProtocolError: LocalizedError {
    case invalidMagic
    case truncatedHandshake(Int)
    case truncatedPacket
    case unknownPacketType(UInt8)

    public var errorDescription: String? {
        switch self {
        case .invalidMagic:
            return "Invalid handshake header from Android mirror server."
        case .truncatedHandshake(let len):
            return "Truncated server handshake (\(len) bytes)."
        case .truncatedPacket:
            return "Truncated stream packet from device."
        case .unknownPacketType(let t):
            return String(format: "Unknown stream packet type 0x%02X.", t)
        }
    }
}

/// Generates cryptographically random 128-bit one-time tokens to authenticate
/// the `127.0.0.1` ADB-forwarded stream against local port scanners or sandboxed apps.
public enum SessionAuthToken {
    public static func generate() -> (rawBytes: Data, hexString: String) {
        var bytes = [UInt8](repeating: 0, count: MirrorWireConstants.authTokenByteLength)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for i in 0..<bytes.count {
                bytes[i] = UInt8.random(in: 0...255)
            }
        }
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        return (Data(bytes), hex)
    }
}

public enum ControlPacketEncoder {
    public static func touch(
        action: TouchAction,
        pointerId: Int32 = 0,
        normX: Float,
        normY: Float
    ) -> Data {
        var data = Data(capacity: 14)
        data.append(MirrorWireConstants.msgTouch)
        data.append(action.rawValue)
        appendInt32BE(&data, pointerId)
        appendFloat32BE(&data, normX)
        appendFloat32BE(&data, normY)
        return data
    }

    public static func scroll(
        normX: Float,
        normY: Float,
        hScroll: Float,
        vScroll: Float
    ) -> Data {
        var data = Data(capacity: 17)
        data.append(MirrorWireConstants.msgScroll)
        appendFloat32BE(&data, normX)
        appendFloat32BE(&data, normY)
        appendFloat32BE(&data, hScroll)
        appendFloat32BE(&data, vScroll)
        return data
    }

    public static func key(
        action: KeyAction,
        keyCode: Int32,
        metaState: Int32 = 0,
        repeatCount: Int32 = 0
    ) -> Data {
        var data = Data(capacity: 14)
        data.append(MirrorWireConstants.msgKey)
        data.append(action.rawValue)
        appendInt32BE(&data, keyCode)
        appendInt32BE(&data, metaState)
        appendInt32BE(&data, repeatCount)
        return data
    }

    public static func text(_ string: String) -> Data {
        let utf8 = Data(string.utf8)
        var data = Data(capacity: 5 + utf8.count)
        data.append(MirrorWireConstants.msgText)
        appendInt32BE(&data, Int32(utf8.count))
        data.append(utf8)
        return data
    }

    public static func clipboard(_ string: String, pasteImmediately: Bool) -> Data {
        let utf8 = Data(string.utf8)
        var data = Data(capacity: 6 + utf8.count)
        data.append(MirrorWireConstants.msgClipboard)
        data.append(pasteImmediately ? 1 : 0)
        appendInt32BE(&data, Int32(utf8.count))
        data.append(utf8)
        return data
    }

    public static func command(_ cmd: ServerCommand) -> Data {
        Data([MirrorWireConstants.msgCommand, cmd.rawValue])
    }
}

/// Maps fitted and zoomed aspect-ratio video viewport coordinates inside an NSView (top-left origin)
/// to normalized [0.0, 1.0] device coordinates.
public enum VideoViewportGeometry {
    public static let minZoomScale: CGFloat = 1.0
    public static let maxZoomScale: CGFloat = 4.0

    public static func fittedRect(videoSize: CGSize, in containerBounds: CGRect) -> CGRect {
        guard videoSize.width > 0, videoSize.height > 0,
              containerBounds.width > 0, containerBounds.height > 0 else {
            return containerBounds
        }
        let scale = min(containerBounds.width / videoSize.width, containerBounds.height / videoSize.height)
        let width = videoSize.width * scale
        let height = videoSize.height * scale
        let x = containerBounds.minX + (containerBounds.width - width) * 0.5
        let y = containerBounds.minY + (containerBounds.height - height) * 0.5
        return CGRect(x: x, y: y, width: width, height: height)
    }

    public static func clampedPanOffset(
        _ panOffset: CGPoint,
        videoSize: CGSize,
        in containerBounds: CGRect,
        zoomScale: CGFloat
    ) -> CGPoint {
        let clampedZoom = min(maxZoomScale, max(minZoomScale, zoomScale))
        guard clampedZoom > 1.0001 else { return .zero }

        let base = fittedRect(videoSize: videoSize, in: containerBounds)
        let zoomedWidth = base.width * clampedZoom
        let zoomedHeight = base.height * clampedZoom

        let maxPanX = max(0.0, (zoomedWidth - containerBounds.width) * 0.5)
        let maxPanY = max(0.0, (zoomedHeight - containerBounds.height) * 0.5)

        return CGPoint(
            x: min(maxPanX, max(-maxPanX, panOffset.x)),
            y: min(maxPanY, max(-maxPanY, panOffset.y))
        )
    }

    public static func zoomedRect(
        videoSize: CGSize,
        in containerBounds: CGRect,
        zoomScale: CGFloat,
        panOffset: CGPoint
    ) -> CGRect {
        let clampedZoom = min(maxZoomScale, max(minZoomScale, zoomScale))
        let base = fittedRect(videoSize: videoSize, in: containerBounds)
        guard clampedZoom > 1.0001 else { return base }

        let width = base.width * clampedZoom
        let height = base.height * clampedZoom
        let clampedPan = clampedPanOffset(
            panOffset,
            videoSize: videoSize,
            in: containerBounds,
            zoomScale: clampedZoom
        )

        let centerX = containerBounds.midX + clampedPan.x
        let centerY = containerBounds.midY + clampedPan.y
        return CGRect(
            x: centerX - width * 0.5,
            y: centerY - height * 0.5,
            width: width,
            height: height
        )
    }

    public static func normalizedPoint(
        for viewPoint: CGPoint,
        videoSize: CGSize,
        in containerBounds: CGRect,
        zoomScale: CGFloat = 1.0,
        panOffset: CGPoint = .zero,
        clampToEdges: Bool
    ) -> CGPoint? {
        guard containerBounds.width > 0, containerBounds.height > 0 else {
            return nil
        }
        if !clampToEdges && !containsInclusive(containerBounds, viewPoint) {
            return nil
        }
        let rect = zoomedRect(
            videoSize: videoSize,
            in: containerBounds,
            zoomScale: zoomScale,
            panOffset: panOffset
        )
        guard rect.width > 0, rect.height > 0 else {
            return nil
        }
        if !clampToEdges && !containsInclusive(rect, viewPoint) {
            return nil
        }
        let rawX = (viewPoint.x - rect.minX) / rect.width
        let rawY = (viewPoint.y - rect.minY) / rect.height
        let clampedX = min(1.0, max(0.0, rawX))
        let clampedY = min(1.0, max(0.0, rawY))
        return CGPoint(x: clampedX, y: clampedY)
    }

    private static func containsInclusive(_ rect: CGRect, _ point: CGPoint) -> Bool {
        point.x >= rect.minX && point.x <= rect.maxX && point.y >= rect.minY && point.y <= rect.maxY
    }
}

/// Maps macOS NSEvent keyboard input to Android KeyEvent codes or printable text.
public enum MacKeyboardMapper {
    public enum MappedKeyAction: Equatable {
        case androidKey(code: Int32, meta: Int32)
        case text(String)
        case pasteClipboard
    }

    public static func mapKeyDown(
        keyCode: UInt16,
        characters: String?,
        charactersIgnoringModifiers: String?,
        modifierFlags: NSEvent.ModifierFlags
    ) -> MappedKeyAction? {
        let flags = modifierFlags.intersection(.deviceIndependentFlagsMask)
        let hasCommand = flags.contains(.command)
        let hasControl = flags.contains(.control)
        let hasShift = flags.contains(.shift)
        let hasOption = flags.contains(.option)

        var androidMeta: Int32 = 0
        if hasShift { androidMeta |= AndroidKeyCode.metaShiftOn }
        if hasOption { androidMeta |= AndroidKeyCode.metaAltOn }
        if hasControl { androidMeta |= AndroidKeyCode.metaCtrlOn }

        // Mac Command shortcuts inside the mirror view
        if hasCommand {
            let base = (charactersIgnoringModifiers ?? "").lowercased()
            switch base {
            case "v":
                return .pasteClipboard
            case "a":
                return .androidKey(code: AndroidKeyCode.a, meta: AndroidKeyCode.metaCtrlOn)
            case "c":
                return .androidKey(code: AndroidKeyCode.c, meta: AndroidKeyCode.metaCtrlOn)
            case "x":
                return .androidKey(code: AndroidKeyCode.x, meta: AndroidKeyCode.metaCtrlOn)
            case "z":
                return .androidKey(code: AndroidKeyCode.z, meta: AndroidKeyCode.metaCtrlOn | (hasShift ? AndroidKeyCode.metaShiftOn : 0))
            case "[":
                return .androidKey(code: AndroidKeyCode.back, meta: 0)
            default:
                return nil
            }
        }

        // Special navigation & editing keys by macOS virtual keyCode
        switch keyCode {
        case 36, 76: // Return / Numpad Enter
            return .androidKey(code: AndroidKeyCode.enter, meta: androidMeta)
        case 51: // Delete (Backspace)
            return .androidKey(code: AndroidKeyCode.backspace, meta: androidMeta)
        case 117: // Forward Delete
            return .androidKey(code: AndroidKeyCode.forwardDelete, meta: androidMeta)
        case 48: // Tab
            return .androidKey(code: AndroidKeyCode.tab, meta: androidMeta)
        case 53: // Escape -> Android Back
            return .androidKey(code: AndroidKeyCode.back, meta: 0)
        case 123: // Left Arrow
            return .androidKey(code: AndroidKeyCode.dpadLeft, meta: androidMeta)
        case 124: // Right Arrow
            return .androidKey(code: AndroidKeyCode.dpadRight, meta: androidMeta)
        case 125: // Down Arrow
            return .androidKey(code: AndroidKeyCode.dpadDown, meta: androidMeta)
        case 126: // Up Arrow
            return .androidKey(code: AndroidKeyCode.dpadUp, meta: androidMeta)
        case 115: // Home
            return .androidKey(code: AndroidKeyCode.moveHome, meta: androidMeta)
        case 119: // End
            return .androidKey(code: AndroidKeyCode.moveEnd, meta: androidMeta)
        case 116: // Page Up
            return .androidKey(code: AndroidKeyCode.pageUp, meta: androidMeta)
        case 121: // Page Down
            return .androidKey(code: AndroidKeyCode.pageDown, meta: androidMeta)
        default:
            break
        }

        // Ctrl+<letter> combinations
        if hasControl, let raw = charactersIgnoringModifiers?.lowercased(), let scalar = raw.unicodeScalars.first {
            if scalar.value >= 97 && scalar.value <= 122 {
                let code = AndroidKeyCode.a + Int32(scalar.value - 97)
                return .androidKey(code: code, meta: androidMeta)
            }
        }

        // Printable text characters
        if let chars = characters, !chars.isEmpty {
            let filtered = chars.filter { scalar in
                guard let first = scalar.unicodeScalars.first else { return false }
                return first.value >= 0x20 && first.value != 0x7F && !(0xF700...0xF8FF).contains(first.value)
            }
            if !filtered.isEmpty {
                return .text(filtered)
            }
        }
        return nil
    }
}

// MARK: - Big-Endian Binary Helpers

@inline(__always)
public func readUInt32BE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
    (UInt32(bytes[offset]) << 24)
        | (UInt32(bytes[offset + 1]) << 16)
        | (UInt32(bytes[offset + 2]) << 8)
        | UInt32(bytes[offset + 3])
}

@inline(__always)
public func readInt64BE(_ bytes: [UInt8], at offset: Int) -> Int64 {
    var result: UInt64 = 0
    for i in 0..<8 {
        result = (result << 8) | UInt64(bytes[offset + i])
    }
    return Int64(bitPattern: result)
}

@inline(__always)
private func appendInt32BE(_ data: inout Data, _ value: Int32) {
    var big = value.bigEndian
    withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
}

@inline(__always)
private func appendFloat32BE(_ data: inout Data, _ value: Float) {
    var big = value.bitPattern.bigEndian
    withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
}
