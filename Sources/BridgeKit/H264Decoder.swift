import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Annex B H.264 → BGRA, for the fake bridge and the tests (the goggles decode with their VC8000D).
/// Opens on the first SPS/PPS pair and drops non-key frames until then, like the bridge.
public final class H264Decoder {
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var sps: [UInt8]?
    private var pps: [UInt8]?

    public init() {}

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    /// Splits an Annex B access unit into NAL units (without start codes).
    public static func nalUnits(_ au: [UInt8]) -> [ArraySlice<UInt8>] {
        var units = [ArraySlice<UInt8>]()
        var starts = [(Int, Int)]()   // (start of the start code, start of the NAL)
        var i = 0
        while i + 3 <= au.count {
            if au[i] == 0, au[i + 1] == 0, au[i + 2] == 1 {
                let codeStart = (i > 0 && au[i - 1] == 0) ? i - 1 : i
                starts.append((codeStart, i + 3))
                i += 3
            } else {
                i += 1
            }
        }
        for (k, (_, nal)) in starts.enumerated() {
            let end = k + 1 < starts.count ? starts[k + 1].0 : au.count
            if end > nal { units.append(au[nal..<end]) }
        }
        return units
    }

    /// Decodes one access unit. Nil when it was dropped (no decoder yet and not a keyframe).
    public func decode(_ au: [UInt8]) throws -> BGRAImage? {
        var slices = [ArraySlice<UInt8>]()
        var newParams = false
        for nal in Self.nalUnits(au) {
            switch nal.first.map({ $0 & 0x1F }) {
            case 7: if Array(nal) != sps { sps = Array(nal); newParams = true }
            case 8: if Array(nal) != pps { pps = Array(nal); newParams = true }
            case 9, 6: break   // access unit delimiter, SEI
            default: slices.append(nal)
            }
        }
        if newParams { try open() }
        guard let session, let format, !slices.isEmpty else { return nil }

        var avcc = [UInt8]()
        for s in slices {
            let n = UInt32(s.count)
            avcc += [UInt8(n >> 24), UInt8(truncatingIfNeeded: n >> 16), UInt8(truncatingIfNeeded: n >> 8), UInt8(truncatingIfNeeded: n)]
            avcc += s
        }
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: avcc.count,
                                                        blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                                        dataLength: avcc.count, flags: 0, blockBufferOut: &block)
        guard status == noErr, let block else { throw VideoError.vt("block", status) }
        status = CMBlockBufferReplaceDataBytes(with: avcc, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count)
        guard status == noErr else { throw VideoError.vt("block fill", status) }
        var sample: CMSampleBuffer?
        var size = avcc.count
        status = CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                           sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                                           sampleSizeArray: &size, sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw VideoError.vt("sample", status) }

        var result: Result<BGRAImage?, Error> = .success(nil)
        status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            guard status == noErr, let image else { result = .failure(VideoError.vt("decode", status)); return }
            result = .success(Self.image(image))
        }
        guard status == noErr else { throw VideoError.vt("decode", status) }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        return try result.get()
    }

    private func open() throws {
        guard let sps, let pps else { return }
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        var desc: CMVideoFormatDescription?
        let status = sps.withUnsafeBufferPointer { s in
            pps.withUnsafeBufferPointer { p in
                let pointers = [s.baseAddress!, p.baseAddress!]
                let sizes = [s.count, p.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2,
                                                                           parameterSetPointers: pointers,
                                                                           parameterSetSizes: sizes,
                                                                           nalUnitHeaderLength: 4, formatDescriptionOut: &desc)
            }
        }
        guard status == noErr, let desc else { throw VideoError.vt("format", status) }
        let attrs = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary
        var created: VTDecompressionSession?
        let s2 = VTDecompressionSessionCreate(allocator: nil, formatDescription: desc, decoderSpecification: nil,
                                              imageBufferAttributes: attrs, outputCallback: nil,
                                              decompressionSessionOut: &created)
        guard s2 == noErr, let created else { throw VideoError.vt("decoder", s2) }
        format = desc
        session = created
    }

    static func image(_ buffer: CVImageBuffer) -> BGRAImage {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        pixels.withUnsafeMutableBufferPointer { dst in
            for y in 0..<h { (dst.baseAddress! + y * w * 4).update(from: base + y * stride, count: w * 4) }
        }
        return BGRAImage(width: w, height: h, pixels: pixels)
    }
}
