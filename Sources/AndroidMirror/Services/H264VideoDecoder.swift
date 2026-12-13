import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import IOSurface
import VideoToolbox

/// Splits H.264 Annex-B byte streams (`00 00 01` or `00 00 00 01` start codes)
/// into raw NAL unit payloads and converts VCL/SEI slices into length-prefixed AVCC buffers.
public enum H264NALParser {
    public static func extractNALUnits(from annexB: Data) -> [Data] {
        let count = annexB.count
        guard count >= 4 else { return [] }

        return annexB.withUnsafeBytes { rawBuf -> [Data] in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else {
                return []
            }

            var nals: [Data] = []
            var nalStart = -1
            var i = 0

            while i < count {
                // Check for 00 00 01 or 00 00 00 01
                if i + 2 < count && base[i] == 0 && base[i + 1] == 0 {
                    if base[i + 2] == 1 {
                        if nalStart >= 0 && i > nalStart {
                            nals.append(Data(bytes: base.advanced(by: nalStart), count: i - nalStart))
                        }
                        nalStart = i + 3
                        i += 3
                        continue
                    } else if i + 3 < count && base[i + 2] == 0 && base[i + 3] == 1 {
                        if nalStart >= 0 && i > nalStart {
                            nals.append(Data(bytes: base.advanced(by: nalStart), count: i - nalStart))
                        }
                        nalStart = i + 4
                        i += 4
                        continue
                    }
                }
                i += 1
            }

            if nalStart >= 0 && count > nalStart {
                nals.append(Data(bytes: base.advanced(by: nalStart), count: count - nalStart))
            }
            return nals
        }
    }

    /// Converts one or more NAL units belonging to a single access unit into 4-byte big-endian
    /// length-prefixed AVCC format suitable for CMBlockBuffer / VideoToolbox.
    public static func toAVCCPayload(nals: [Data]) -> Data {
        let totalBytes = nals.reduce(0) { $0 + 4 + $1.count }
        var avcc = Data(capacity: totalBytes)
        for nal in nals where !nal.isEmpty {
            var lengthBE = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &lengthBE) { avcc.append(contentsOf: $0) }
            avcc.append(nal)
        }
        return avcc
    }
}

/// Hardware-accelerated H.264 decoder backed by Apple VideoToolbox (`VTDecompressionSession`).
/// Outputs `IOSurface`-backed `CVPixelBuffer` frames ready for zero-copy GPU presentation in CoreAnimation.
public final class H264VideoDecoder: @unchecked Sendable {
    public typealias FrameHandler = (_ pixelBuffer: CVPixelBuffer, _ ptsUs: Int64) -> Void

    private let lock = NSLock()
    private var sps: Data?
    private var pps: Data?
    private var formatDescription: CMVideoFormatDescription?
    private var decompressionSession: VTDecompressionSession?
    private var latestPixelBuffer: CVPixelBuffer?
    private let onFrame: FrameHandler

    public init(onFrame: @escaping FrameHandler) {
        self.onFrame = onFrame
    }

    deinit {
        invalidate()
    }

    public func invalidate() {
        lock.lock()
        let session = decompressionSession
        decompressionSession = nil
        formatDescription = nil
        sps = nil
        pps = nil
        lock.unlock()

        if let session {
            VTDecompressionSessionInvalidate(session)
        }
    }

    public func snapshotCGImage() -> CGImage? {
        lock.lock()
        guard let pixelBuffer = latestPixelBuffer else {
            lock.unlock()
            return nil
        }
        lock.unlock()

        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let context = CIContext(options: nil)
        return context.createCGImage(ciImage, from: ciImage.extent)
    }

    public func decodeAnnexBPacket(_ annexB: Data, ptsUs: Int64) {
        let nals = H264NALParser.extractNALUnits(from: annexB)
        guard !nals.isEmpty else { return }

        var sliceNALs: [Data] = []
        var parameterSetsUpdated = false

        lock.lock()
        for nal in nals {
            guard let header = nal.first else { continue }
            let nalType = header & 0x1F
            switch nalType {
            case 7: // SPS
                if sps != nal {
                    sps = nal
                    parameterSetsUpdated = true
                }
            case 8: // PPS
                if pps != nal {
                    pps = nal
                    parameterSetsUpdated = true
                }
            case 1, 5, 6: // Non-IDR slice, IDR slice, SEI
                sliceNALs.append(nal)
            default:
                break
            }
        }

        if parameterSetsUpdated || (decompressionSession == nil && sps != nil && pps != nil) {
            rebuildDecompressionSessionLocked()
        }

        let activeSession = decompressionSession
        let activeFormat = formatDescription
        lock.unlock()

        guard !sliceNALs.isEmpty,
              let session = activeSession,
              let formatDesc = activeFormat else {
            return
        }

        let avccData = H264NALParser.toAVCCPayload(nals: sliceNALs)
        guard !avccData.isEmpty else { return }

        decodeAVCCAccessUnit(avccData, ptsUs: ptsUs, formatDesc: formatDesc, session: session)
    }

    private func rebuildDecompressionSessionLocked() {
        guard let spsData = sps, let ppsData = pps else { return }

        if let existing = decompressionSession {
            VTDecompressionSessionInvalidate(existing)
            decompressionSession = nil
        }
        formatDescription = nil

        var newFormatDesc: CMFormatDescription?
        let status: OSStatus = spsData.withUnsafeBytes { spsRaw in
            ppsData.withUnsafeBytes { ppsRaw in
                guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return kCMFormatDescriptionError_InvalidParameter
                }
                let pointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                let sizes: [Int] = [spsData.count, ppsData.count]
                return pointers.withUnsafeBufferPointer { ptrBuf in
                    sizes.withUnsafeBufferPointer { sizeBuf in
                        CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: ptrBuf.baseAddress!,
                            parameterSetSizes: sizeBuf.baseAddress!,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &newFormatDesc
                        )
                    }
                }
            }
        }

        guard status == noErr, let videoFormat = newFormatDesc else {
            return
        }

        let decoderSpec: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true
        ]
        let destBufferAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey: true
        ]

        var newSession: VTDecompressionSession?
        let sessionStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: videoFormat,
            decoderSpecification: decoderSpec as CFDictionary,
            imageBufferAttributes: destBufferAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )

        if sessionStatus == noErr, let createdSession = newSession {
            VTSessionSetProperty(
                createdSession,
                key: kVTDecompressionPropertyKey_RealTime,
                value: kCFBooleanTrue
            )
            self.formatDescription = videoFormat
            self.decompressionSession = createdSession
        }
    }

    private func decodeAVCCAccessUnit(
        _ avccData: Data,
        ptsUs: Int64,
        formatDesc: CMVideoFormatDescription,
        session: VTDecompressionSession
    ) {
        let dataCount = avccData.count
        var blockBuffer: CMBlockBuffer?

        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: dataCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: dataCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard createStatus == kCMBlockBufferNoErr, let block = blockBuffer else {
            return
        }

        let replaceStatus = avccData.withUnsafeBytes { rawBuf -> OSStatus in
            guard let base = rawBuf.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: dataCount
            )
        }
        guard replaceStatus == kCMBlockBufferNoErr else { return }

        var sampleBuffer: CMSampleBuffer?
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: ptsUs, timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = dataCount

        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sample = sampleBuffer else {
            return
        }

        var infoFlags = VTDecodeInfoFlags()
        VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sample,
            flags: [._1xRealTimePlayback],
            infoFlagsOut: &infoFlags
        ) { [weak self] decodeStatus, _, imageBuffer, _, _ in
            guard decodeStatus == noErr, let pixelBuffer = imageBuffer, let self else {
                return
            }
            self.lock.lock()
            self.latestPixelBuffer = pixelBuffer
            self.lock.unlock()
            self.onFrame(pixelBuffer, ptsUs)
        }
    }
}
