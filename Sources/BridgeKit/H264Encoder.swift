import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

public enum VideoError: Error, Equatable {
    case vt(String, OSStatus)
    case noOutput
    case badStream(String)
}

/// One encoded access unit, Annex B (start codes; SPS and PPS in front of every keyframe), as the bridge wants it.
public struct AccessUnit: Sendable {
    public var bytes: [UInt8]
    public var key: Bool
    public init(bytes: [UInt8], key: Bool) { self.bytes = bytes; self.key = key }
}

/// VideoToolbox H.264 for the pane, set the way the bridge wants it: real time, no B-frames, BT.709 limited range.
/// A pane changes at most ten times a second, so frames are encoded one at a time, synchronously.
public final class H264Encoder {
    public let width: Int
    public let height: Int
    private var session: VTCompressionSession?
    private var frameIndex: Int64 = 0

    public init(width: Int, height: Int, bitRate: Int = 1_500_000) throws {
        self.width = width
        self.height = height
        var created: VTCompressionSession?
        // Low-latency rate control when the machine has it; a plain real-time session otherwise.
        let lowLatency = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary
        var status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: kCMVideoCodecType_H264, encoderSpecification: lowLatency,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        if status != noErr {
            status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        }
        guard status == noErr, let session = created else { throw VideoError.vt("create", status) }
        let props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_Main_AutoLevel,
            kVTCompressionPropertyKey_AverageBitRate: bitRate,
            // Keyframes are asked for explicitly (connect, Configure, bridge hints) plus one every 2 s as a safety net.
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 2,
            kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
            kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        ]
        for (key, value) in props {
            // Some keys are refused by some encoders; the stream is still valid without them.
            _ = VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
        }
        VTCompressionSessionPrepareToEncodeFrames(session)
        self.session = session
    }

    deinit {
        if let session { VTCompressionSessionInvalidate(session) }
    }

    public func encode(_ image: BGRAImage, forceKey: Bool) throws -> AccessUnit {
        precondition(image.width == width && image.height == height, "frame size must match the encoder")
        guard let session else { throw VideoError.noOutput }
        let buffer = try Self.pixelBuffer(image)
        let pts = CMTime(value: frameIndex, timescale: 1000)
        frameIndex += 100
        var result: Result<AccessUnit, Error> = .failure(VideoError.noOutput)
        let props = forceKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: buffer, presentationTimeStamp: pts,
                                                     duration: .invalid, frameProperties: props, infoFlagsOut: nil) { status, _, sample in
            guard status == noErr, let sample else { result = .failure(VideoError.vt("encode", status)); return }
            result = Result { try Self.annexB(sample) }
        }
        guard status == noErr else { throw VideoError.vt("encode", status) }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: pts)
        return try result.get()
    }

    static func pixelBuffer(_ image: BGRAImage) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        let status = CVPixelBufferCreate(nil, image.width, image.height, kCVPixelFormatType_32BGRA, attrs, &created)
        guard status == kCVReturnSuccess, let buffer = created else { throw VideoError.vt("pixel buffer", status) }
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        image.pixels.withUnsafeBufferPointer { src in
            for y in 0..<image.height {
                (base + y * stride).update(from: src.baseAddress! + y * image.bytesPerRow, count: image.bytesPerRow)
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        // sRGB-ish RGB in, BT.709 YCbCr out: tell the converter which matrix to use.
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        return buffer
    }

    /// AVCC sample (4-byte lengths) → Annex B, with the parameter sets in front of a keyframe.
    static func annexB(_ sample: CMSampleBuffer) throws -> AccessUnit {
        let startCode: [UInt8] = [0, 0, 0, 1]
        var out = [UInt8]()
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let key = (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) != true
        if key, let format = CMSampleBufferGetFormatDescription(sample) {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: &count,
                                                               nalUnitHeaderLengthOut: nil)
            for i in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &pointer,
                                                                   parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                                   nalUnitHeaderLengthOut: nil)
                if let pointer { out += startCode + UnsafeBufferPointer(start: pointer, count: size) }
            }
        }
        guard let block = CMSampleBufferGetDataBuffer(sample) else { throw VideoError.noOutput }
        var data = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(block))
        let status = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: data.count, destination: &data)
        guard status == noErr else { throw VideoError.vt("block copy", status) }
        var i = 0
        while i + 4 <= data.count {
            let n = Int(data[i]) << 24 | Int(data[i + 1]) << 16 | Int(data[i + 2]) << 8 | Int(data[i + 3])
            guard n > 0, i + 4 + n <= data.count else { throw VideoError.badStream("AVCC length") }
            out += startCode + data[i + 4..<i + 4 + n]
            i += 4 + n
        }
        return AccessUnit(bytes: out, key: key)
    }
}
