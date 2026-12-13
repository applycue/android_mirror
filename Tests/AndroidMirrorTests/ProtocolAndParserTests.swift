import AppKit
import XCTest
@testable import AndroidMirror

final class ProtocolAndParserTests: XCTestCase {
    func testServerHandshakeParsing() throws {
        var raw = Data([0x41, 0x4D, 0x49, 0x52]) // "AMIR"
        var nameField = Data("Google Pixel 9 Pro".utf8)
        nameField.append(Data(repeating: 0, count: 64 - nameField.count))
        raw.append(nameField)

        // videoWidth = 576, videoHeight = 1280, physWidth = 1080, physHeight = 2400, rotation = 0
        for value: UInt32 in [576, 1280, 1080, 2400] {
            var be = value.bigEndian
            withUnsafeBytes(of: &be) { raw.append(contentsOf: $0) }
        }
        raw.append(0x00)

        let parsed = try ServerHandshake.parse(from: raw)
        XCTAssertEqual(parsed.deviceName, "Google Pixel 9 Pro")
        XCTAssertEqual(parsed.videoWidth, 576)
        XCTAssertEqual(parsed.videoHeight, 1280)
        XCTAssertEqual(parsed.physicalWidth, 1080)
        XCTAssertEqual(parsed.physicalHeight, 2400)
        XCTAssertEqual(parsed.rotation, 0)
    }

    func testH264AnnexBNALExtractionAndAVCCConversion() {
        let sps = Data([0x67, 0x42, 0xC0, 0x1F, 0xDA, 0x02, 0x40])
        let pps = Data([0x68, 0xCE, 0x3C, 0x80])
        let idr = Data([0x65, 0x88, 0x84, 0x21, 0xA0])

        var annexB = Data()
        annexB.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        annexB.append(sps)
        annexB.append(contentsOf: [0x00, 0x00, 0x01]) // 3-byte start code
        annexB.append(pps)
        annexB.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        annexB.append(idr)

        let extracted = H264NALParser.extractNALUnits(from: annexB)
        XCTAssertEqual(extracted.count, 3)
        XCTAssertEqual(extracted[0], sps)
        XCTAssertEqual(extracted[1], pps)
        XCTAssertEqual(extracted[2], idr)

        let avcc = H264NALParser.toAVCCPayload(nals: [idr])
        XCTAssertEqual(avcc.count, 4 + idr.count)
        XCTAssertEqual(Array(avcc.prefix(4)), [0x00, 0x00, 0x00, UInt8(idr.count)])
        XCTAssertEqual(avcc.dropFirst(4), idr)
    }

    func testViewportCoordinateMappingWithPillarbox() {
        // Container is 500x1000, video is 400x1000 -> fittedRect is x:50..450, y:0..1000
        let container = CGRect(x: 0, y: 0, width: 500, height: 1000)
        let videoSize = CGSize(width: 400, height: 1000)

        // Click outside video in left pillarbox margin (x = 20) -> nil when clampToEdges is false
        XCTAssertNil(
            VideoViewportGeometry.normalizedPoint(
                for: CGPoint(x: 20, y: 500),
                videoSize: videoSize,
                in: container,
                clampToEdges: false
            )
        )

        // Active drag outside margin clamps cleanly to x = 0.0
        let clamped = VideoViewportGeometry.normalizedPoint(
            for: CGPoint(x: 20, y: 500),
            videoSize: videoSize,
            in: container,
            clampToEdges: true
        )
        XCTAssertEqual(clamped?.x ?? -1, 0.0, accuracy: 0.0001)
        XCTAssertEqual(clamped?.y ?? -1, 0.5, accuracy: 0.0001)

        // Exact center tap (250, 250) -> (0.5, 0.25)
        let centerTap = VideoViewportGeometry.normalizedPoint(
            for: CGPoint(x: 250, y: 250),
            videoSize: videoSize,
            in: container,
            clampToEdges: false
        )
        XCTAssertEqual(centerTap?.x ?? -1, 0.5, accuracy: 0.0001)
        XCTAssertEqual(centerTap?.y ?? -1, 0.25, accuracy: 0.0001)
    }

    func testZoomedAndPannedViewportCoordinateMapping() {
        // Container 800x1000, video 400x1000 -> baseRect is 400x1000.
        // At 2.0x zoom -> zoomedRect is 800x2000 (fills 800 width, maxPanY = (2000 - 1000)/2 = 500).
        let container = CGRect(x: 0, y: 0, width: 800, height: 1000)
        let videoSize = CGSize(width: 400, height: 1000)

        // Pan all the way to the top edge of the phone (panOffset.y = +500 shifts video center down by 500, so minY = 0)
        let pannedTop = VideoViewportGeometry.clampedPanOffset(
            CGPoint(x: 999, y: 999),
            videoSize: videoSize,
            in: container,
            zoomScale: 2.0
        )
        XCTAssertEqual(pannedTop.x, 0.0, accuracy: 0.0001)
        XCTAssertEqual(pannedTop.y, 500.0, accuracy: 0.0001)

        // Clicking top-left of container (0, 0) when panned to top maps to (0.0, 0.0) on device
        let topCornerTap = VideoViewportGeometry.normalizedPoint(
            for: CGPoint(x: 0, y: 0),
            videoSize: videoSize,
            in: container,
            zoomScale: 2.0,
            panOffset: pannedTop,
            clampToEdges: false
        )
        XCTAssertEqual(topCornerTap?.x ?? -1, 0.0, accuracy: 0.0001)
        XCTAssertEqual(topCornerTap?.y ?? -1, 0.0, accuracy: 0.0001)

        // Clicking bottom of container (400, 1000) when panned to top maps to middle of phone height (0.5, 0.5)
        let midPhoneTap = VideoViewportGeometry.normalizedPoint(
            for: CGPoint(x: 400, y: 1000),
            videoSize: videoSize,
            in: container,
            zoomScale: 2.0,
            panOffset: pannedTop,
            clampToEdges: false
        )
        XCTAssertEqual(midPhoneTap?.x ?? -1, 0.5, accuracy: 0.0001)
        XCTAssertEqual(midPhoneTap?.y ?? -1, 0.5, accuracy: 0.0001)
    }

    func testControlPacketEncodingLengths() {
        let touch = ControlPacketEncoder.touch(action: .down, pointerId: 0, normX: 0.25, normY: 0.75)
        XCTAssertEqual(touch.count, 14)
        XCTAssertEqual(touch[0], MirrorWireConstants.msgTouch)
        XCTAssertEqual(touch[1], TouchAction.down.rawValue)

        let scroll = ControlPacketEncoder.scroll(normX: 0.5, normY: 0.5, hScroll: 0.0, vScroll: -1.5)
        XCTAssertEqual(scroll.count, 17)
        XCTAssertEqual(scroll[0], MirrorWireConstants.msgScroll)

        let key = ControlPacketEncoder.key(action: .click, keyCode: AndroidKeyCode.back)
        XCTAssertEqual(key.count, 14)
        XCTAssertEqual(key[0], MirrorWireConstants.msgKey)

        let clip = ControlPacketEncoder.clipboard("hello", pasteImmediately: true)
        XCTAssertEqual(clip.count, 6 + 5)
        XCTAssertEqual(clip[0], MirrorWireConstants.msgClipboard)
        XCTAssertEqual(clip[1], 1)
    }

    func testAdbDevicesOutputParsing() {
        let sample = """
        List of devices attached
        MOCK_USB_SERIAL_01     device usb:1-1 product:husky model:Pixel_8_Pro device:husky transport_id:4
        MOCK_USB_SERIAL_02     unauthorized usb:1-2 transport_id:5

        """
        let parsed = AdbClient.parseDevicesOutput(sample)
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[0].serial, "MOCK_USB_SERIAL_01")
        XCTAssertEqual(parsed[0].state, .online)
        XCTAssertEqual(parsed[0].shortName, "Pixel 8 Pro")
        XCTAssertEqual(parsed[1].serial, "MOCK_USB_SERIAL_02")
        XCTAssertEqual(parsed[1].state, .unauthorized)
    }

    func testMacKeyboardMapping() {
        // Cmd+V -> pasteClipboard
        XCTAssertEqual(
            MacKeyboardMapper.mapKeyDown(
                keyCode: 9,
                characters: "v",
                charactersIgnoringModifiers: "v",
                modifierFlags: [.command]
            ),
            .pasteClipboard
        )

        // Escape -> Android Back
        XCTAssertEqual(
            MacKeyboardMapper.mapKeyDown(
                keyCode: 53,
                characters: "\u{1B}",
                charactersIgnoringModifiers: "\u{1B}",
                modifierFlags: []
            ),
            .androidKey(code: AndroidKeyCode.back, meta: 0)
        )

        // Printable text
        XCTAssertEqual(
            MacKeyboardMapper.mapKeyDown(
                keyCode: 0,
                characters: "A",
                charactersIgnoringModifiers: "a",
                modifierFlags: [.shift]
            ),
            .text("A")
        )
    }

    func testSessionAuthTokenGeneration() {
        let tokenA = SessionAuthToken.generate()
        let tokenB = SessionAuthToken.generate()

        XCTAssertEqual(tokenA.rawBytes.count, 16)
        XCTAssertEqual(tokenA.hexString.count, 32)
        XCTAssertNotEqual(tokenA.rawBytes, tokenB.rawBytes)
        XCTAssertNotEqual(tokenA.hexString, tokenB.hexString)
    }
}
