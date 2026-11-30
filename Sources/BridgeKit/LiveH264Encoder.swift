import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// VideoToolbox H.264 for a live full-screen feed (the analog relay): low-latency rate control, no reordering, no
/// frame delay, frames submitted without waiting. Each access unit comes back on VideoToolbox's thread through
/// `onOutput`, as soon as the hardware has it. Unlike `H264Encoder` (one still image at a time), it never blocks the caller.
/// Measured on an M-series Mac: ~7.5 ms a frame at 1080p, flat from 720p up, whatever the pixel format (BGRA or
/// 420v), H.264 or HEVC; ~5 ms at 640-720x480. That is the hardware's floor, not something a setting changes.
public final class LiveH264Encoder {
    public let width: Int
    public let height: Int
    /// Access unit, the pts it was submitted with (µs), and how long the encode took (s). On VideoToolbox's thread.
    public var onOutput: ((AccessUnit, UInt64, Double) -> Void)?
    public var onError: ((Error) -> Void)?
    /// A frame the rate control dropped (too many bits for the bit rate: noisy analog at a low rate). With the pts.
    public var onDrop: ((UInt64) -> Void)?
    /// True when the session got VideoToolbox's low-latency rate control (Apple silicon has it).
    public private(set) var lowLatency = true
    private var session: VTCompressionSession?
    private let lock = NSLock()
    private var pending = 0

    public init(width: Int, height: Int, bitRate: Int = 20_000_000, fps: Int = 60) throws {
        self.width = width
        self.height = height
        var created: VTCompressionSession?
        let spec = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
                    kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        var status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: kCMVideoCodecType_H264, encoderSpecification: spec,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        if status != noErr {
            lowLatency = false
            status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        }
        guard status == noErr, let session = created else { throw VideoError.vt("create", status) }
        let props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_MaxFrameDelayCount: 0,
            kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality: true,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_Main_AutoLevel,
            kVTCompressionPropertyKey_AverageBitRate: bitRate,
            // Keyframes when the bridge asks (connect, decode errors) plus one every 2 s, so a lost frame heals.
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 2,
            kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
            kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        ]
        for (key, value) in props {
            _ = VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
        }
        VTCompressionSessionPrepareToEncodeFrames(session)
        self.session = session
    }

    deinit {
        if let session { VTCompressionSessionInvalidate(session) }
    }

    /// Frames handed to VideoToolbox and not back yet.
    public var inFlight: Int { lock.withLock { pending } }

    /// Submits a frame and returns at once. `ptsUs` comes back with the access unit.
    public func encode(_ buffer: CVPixelBuffer, ptsUs: UInt64, forceKey: Bool) {
        guard let session else { return }
        let started = Date.timeIntervalSinceReferenceDate
        let props = forceKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        lock.withLock { pending += 1 }
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: buffer,
                                                     presentationTimeStamp: CMTime(value: Int64(ptsUs), timescale: 1_000_000),
                                                     duration: .invalid, frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard let self else { return }
            self.lock.withLock { self.pending -= 1 }
            guard status == noErr else { self.onError?(VideoError.vt("encode", status)); return }
            guard let sample else { self.onDrop?(ptsUs); return }   // dropped by the rate control
            do {
                let au = try H264Encoder.annexB(sample)
                self.onOutput?(au, ptsUs, Date.timeIntervalSinceReferenceDate - started)
            } catch {
                self.onError?(error)
            }
        }
        if status != noErr {
            lock.withLock { pending -= 1 }
            onError?(VideoError.vt("encode", status))
        }
    }
}
