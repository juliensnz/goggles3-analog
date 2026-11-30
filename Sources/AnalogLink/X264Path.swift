import Accelerate
import CX264
import Foundation
import BridgeKit

/// kp_live's R G B 0 frame → I420 planes at the stream size, for x264. Converted to YCbCr (BT.709, video range) at the
/// source size first, then each plane scaled on its own: one byte a pixel instead of four, so cheaper than scaling
/// BGRA. The bars are painted once (black: Y 16, Cb/Cr 128); only the picture is rewritten each frame.
public final class I420Placer {
    public let width: Int, height: Int
    /// Bilinear on all cores (default) instead of vImage's Lanczos
    public var bilinear = true
    public private(set) var y: [UInt8], cb: [UInt8], cr: [UInt8]
    private let rect: (x: Int, y: Int, width: Int, height: Int)
    private var srcY = [UInt8](), srcCb = [UInt8](), srcCr = [UInt8](), temp = [UInt8]()
    private var info = vImage_ARGBToYpCbCr()

    public init(width: Int, height: Int, scaled: Bool) {
        self.width = width
        self.height = height
        y = [UInt8](repeating: 16, count: width * height)
        cb = [UInt8](repeating: 128, count: width * height / 4)
        cr = [UInt8](repeating: 128, count: width * height / 4)
        rect = scaled ? FramePlacer.pictureRect(outWidth: width, outHeight: height) : (0, 0, width, height)
        var range = vImage_YpCbCrPixelRange(Yp_bias: 16, CbCr_bias: 128, YpRangeMax: 235, CbCrRangeMax: 240,
                                            YpMax: 235, YpMin: 16, CbCrMax: 240, CbCrMin: 16)
        _ = vImageConvert_ARGBToYpCbCr_GenerateConversion(kvImage_ARGBToYpCbCrMatrix_ITU_R_709_2, &range, &info,
                                                         kvImageARGB8888, kvImage420Yp8_Cb8_Cr8, vImage_Flags(kvImageNoFlags))
    }

    /// Converts and scales a frame of `w`×`h` (even) into the planes.
    public func place(rgb0: Data, width w: Int, height h: Int) throws {
        let direct = rect.width == w && rect.height == h && rect.x == 0 && rect.y == 0
        if !direct, srcY.count != w * h {
            srcY = [UInt8](repeating: 0, count: w * h)
            srcCb = [UInt8](repeating: 0, count: w * h / 4)
            srcCr = [UInt8](repeating: 0, count: w * h / 4)
        }
        try rgb0.withUnsafeBytes { src in
            var s = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: src.baseAddress!), height: vImagePixelCount(h),
                                  width: vImagePixelCount(w), rowBytes: w * 4)
            if direct {
                try convert(&s, into: &y, &cb, &cr, w: w, h: h, stride: width)
                return
            }
            try convert(&s, into: &srcY, &srcCb, &srcCr, w: w, h: h, stride: w)
            try scale(srcY, w, h, into: &y, stride: width, x: rect.x, y: rect.y, rect.width, rect.height)
            try scale(srcCb, w / 2, h / 2, into: &cb, stride: width / 2, x: rect.x / 2, y: rect.y / 2, rect.width / 2, rect.height / 2)
            try scale(srcCr, w / 2, h / 2, into: &cr, stride: width / 2, x: rect.x / 2, y: rect.y / 2, rect.width / 2, rect.height / 2)
        }
    }

    private func convert(_ s: inout vImage_Buffer, into py: inout [UInt8], _ pcb: inout [UInt8], _ pcr: inout [UInt8],
                         w: Int, h: Int, stride: Int) throws {
        let permute: [UInt8] = [3, 0, 1, 2]   // R G B 0 read as A R G B
        try py.withUnsafeMutableBytes { yb in
            try pcb.withUnsafeMutableBytes { cbb in
                try pcr.withUnsafeMutableBytes { crb in
                    var dy = vImage_Buffer(data: yb.baseAddress!, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: stride)
                    var dcb = vImage_Buffer(data: cbb.baseAddress!, height: vImagePixelCount(h / 2), width: vImagePixelCount(w / 2), rowBytes: stride / 2)
                    var dcr = vImage_Buffer(data: crb.baseAddress!, height: vImagePixelCount(h / 2), width: vImagePixelCount(w / 2), rowBytes: stride / 2)
                    let e = vImageConvert_ARGB8888To420Yp8_Cb8_Cr8(&s, &dy, &dcb, &dcr, &info, permute, vImage_Flags(kvImageNoFlags))
                    if e != kvImageNoError { throw VideoError.vt("rgb→i420", OSStatus(e)) }
                }
            }
        }
    }

    private func scale(_ src: [UInt8], _ w: Int, _ h: Int, into dst: inout [UInt8], stride: Int, x: Int, y: Int,
                       _ dw: Int, _ dh: Int) throws {
        if bilinear {
            src.withUnsafeBufferPointer { sb in
                dst.withUnsafeMutableBufferPointer { db in
                    BilinearPlane.scale(sb.baseAddress!, w, h, into: db.baseAddress! + y * stride + x, dstStride: stride, dw, dh)
                }
            }
            return
        }
        var src = src
        try src.withUnsafeMutableBytes { sb in
            try dst.withUnsafeMutableBytes { db in
                var s = vImage_Buffer(data: sb.baseAddress!, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                var d = vImage_Buffer(data: db.baseAddress! + y * stride + x, height: vImagePixelCount(dh),
                                      width: vImagePixelCount(dw), rowBytes: stride)
                let need = vImageScale_Planar8(&s, &d, nil, vImage_Flags(kvImageGetTempBufferSize))
                if need > 0, temp.count < need { temp = [UInt8](repeating: 0, count: need) }
                let e = temp.withUnsafeMutableBytes { vImageScale_Planar8(&s, &d, $0.baseAddress, vImage_Flags(kvImageNoFlags)) }
                if e != kvImageNoError { throw VideoError.vt("scale plane", OSStatus(e)) }
            }
        }
    }
}

/// x264 set for the lowest latency: ultrafast, zerolatency (no lookahead, no B-frames, no frame threads), sliced
/// threads so one frame is split across cores, one-frame VBV so no frame is bigger than its share of the bit rate.
/// Synchronous: the access unit is ready when `encode` returns. GPL-2.0-or-later (x264).
public final class X264Encoder {
    public let width: Int, height: Int
    private var encoder: OpaquePointer?

    public init(width: Int, height: Int, bitRate: Int = 20_000_000, fps: Int = 60, threads: Int = 8) throws {
        self.width = width
        self.height = height
        var p = x264_param_t()
        guard x264_param_default_preset(&p, "ultrafast", "zerolatency") == 0 else { throw VideoError.vt("x264 preset", -1) }
        p.i_width = Int32(width)
        p.i_height = Int32(height)
        p.i_csp = X264_CSP_I420
        p.i_fps_num = UInt32(fps)
        p.i_fps_den = 1
        p.i_threads = Int32(threads)
        p.b_sliced_threads = 1
        p.b_vfr_input = 0
        let kbps = Int32(bitRate / 1000)
        p.rc.i_rc_method = X264_RC_ABR
        p.rc.i_bitrate = kbps
        p.rc.i_vbv_max_bitrate = kbps
        p.rc.i_vbv_buffer_size = max(kbps / Int32(fps) * 2, 1)
        p.i_keyint_max = Int32(fps * 2)
        p.b_repeat_headers = 1
        p.b_annexb = 1
        p.vui.b_fullrange = 0
        p.vui.i_colorprim = 1      // BT.709
        p.vui.i_transfer = 1
        p.vui.i_colmatrix = 1
        p.i_log_level = X264_LOG_WARNING
        guard let e = cx264_encoder_open(&p) else { throw VideoError.vt("x264 open", -1) }
        encoder = e
    }

    deinit { if let encoder { x264_encoder_close(encoder) } }

    /// Encodes the planes (I420, strides width, width/2). Nil when x264 held the frame back (it shouldn't, zerolatency).
    public func encode(_ planes: I420Placer, ptsUs: UInt64, forceKey: Bool) throws -> AccessUnit? {
        var pic = x264_picture_t()
        x264_picture_init(&pic)
        pic.i_type = forceKey ? X264_TYPE_IDR : X264_TYPE_AUTO
        pic.i_pts = Int64(ptsUs)
        pic.img.i_csp = X264_CSP_I420
        pic.img.i_plane = 3
        var nals: UnsafeMutablePointer<x264_nal_t>?
        var count: Int32 = 0
        var out = x264_picture_t()
        let size: Int32 = planes.withPlanes { y, cb, cr in
            pic.img.plane = (y, cb, cr, nil)
            pic.img.i_stride = (Int32(width), Int32(width / 2), Int32(width / 2), 0)
            return x264_encoder_encode(encoder, &nals, &count, &pic, &out)
        }
        if size < 0 { throw VideoError.vt("x264 encode", OSStatus(size)) }
        guard size > 0, let nals else { return nil }
        let bytes = Array(UnsafeBufferPointer(start: nals[0].p_payload, count: Int(size)))
        return AccessUnit(bytes: bytes, key: out.b_keyframe != 0)
    }
}

extension I420Placer {
    func withPlanes<T>(_ body: (UnsafeMutablePointer<UInt8>, UnsafeMutablePointer<UInt8>, UnsafeMutablePointer<UInt8>) -> T) -> T {
        y.withUnsafeMutableBufferPointer { yb in
            cb.withUnsafeMutableBufferPointer { cbb in
                cr.withUnsafeMutableBufferPointer { crb in body(yb.baseAddress!, cbb.baseAddress!, crb.baseAddress!) }
            }
        }
    }
}
