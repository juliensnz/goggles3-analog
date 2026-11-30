import Accelerate
import CoreVideo
import Foundation
import BridgeKit

/// kp_live's R G B 0 frame (720×480 NTSC, 720×576 PAL) → a BGRA pixel buffer the size of the encoded stream.
/// The goggles have no scaler for this path, so the Mac scales: the 4:3 picture fills the height, black bars on
/// the sides. `native` sends the decoder's frame as it is (shown 1:1, small, centred, if the bridge accepts it).
public final class FramePlacer {
    public enum Size: Equatable {
        case native
        case fixed(width: Int, height: Int)

        public static let fullPanel = Size.fixed(width: BridgeProtocol.panelWidth, height: BridgeProtocol.panelHeight)

        /// "full", "native" or "WxH" (even numbers).
        public static func parse(_ s: String) -> Size? {
            switch s {
            case "full": return .fullPanel
            case "native": return .native
            default:
                let p = s.split(separator: "x").compactMap { Int($0) }
                guard p.count == 2, p[0] > 0, p[1] > 0, p[0] % 2 == 0, p[1] % 2 == 0 else { return nil }
                return .fixed(width: p[0], height: p[1])
            }
        }
    }

    public let size: Size
    private var pool: CVPixelBufferPool?
    private var poolSize = (0, 0)
    private var bgra = [UInt8]()
    private var scaleTemp = [UInt8]()

    public init(size: Size) { self.size = size }

    /// Output size for a source frame of `width`×`height`.
    public func outputSize(width: Int, height: Int) -> (width: Int, height: Int) {
        switch size {
        case .native: return (width & ~1, height & ~1)
        case .fixed(let w, let h): return (w, h)
        }
    }

    /// Where the 4:3 picture lands in an output of `w`×`h`: as large as fits, centred, even coordinates.
    public static func pictureRect(outWidth w: Int, outHeight h: Int) -> (x: Int, y: Int, width: Int, height: Int) {
        var pw = (h * 4 / 3) & ~1, ph = h
        if pw > w { pw = w; ph = (w * 3 / 4) & ~1 }
        return (((w - pw) / 2) & ~1, ((h - ph) / 2) & ~1, pw, ph)
    }

    public func place(rgb0: Data, width: Int, height: Int) throws -> CVPixelBuffer {
        precondition(rgb0.count >= width * height * 4, "short frame")
        let (ow, oh) = outputSize(width: width, height: height)
        let buffer = try makeBuffer(width: ow, height: oh)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = CVPixelBufferGetBaseAddress(buffer)!
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let map: [UInt8] = [2, 1, 0, 3]   // R G B 0 → B G R 0 (the encoder ignores the fourth byte)

        if case .native = size {
            try rgb0.withUnsafeBytes { src in
                var s = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: src.baseAddress!), height: vImagePixelCount(oh),
                                      width: vImagePixelCount(ow), rowBytes: width * 4)
                var d = vImage_Buffer(data: base, height: vImagePixelCount(oh), width: vImagePixelCount(ow), rowBytes: stride)
                try check(vImagePermuteChannels_ARGB8888(&s, &d, map, vImage_Flags(kvImageNoFlags)), "permute")
            }
            return buffer
        }

        // Black outside the picture (rows above/below, bars left/right), then the scaled picture inside.
        let r = Self.pictureRect(outWidth: ow, outHeight: oh)
        for y in 0..<oh {
            let row = base + y * stride
            if y < r.y || y >= r.y + r.height { memset(row, 0, ow * 4); continue }
            memset(row, 0, r.x * 4)
            memset(row + (r.x + r.width) * 4, 0, (ow - r.x - r.width) * 4)
        }
        if bgra.count != width * height * 4 { bgra = [UInt8](repeating: 0, count: width * height * 4) }
        try rgb0.withUnsafeBytes { src in
            try bgra.withUnsafeMutableBytes { tmp in
                var s = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: src.baseAddress!), height: vImagePixelCount(height),
                                      width: vImagePixelCount(width), rowBytes: width * 4)
                var t = vImage_Buffer(data: tmp.baseAddress!, height: vImagePixelCount(height), width: vImagePixelCount(width),
                                      rowBytes: width * 4)
                try check(vImagePermuteChannels_ARGB8888(&s, &t, map, vImage_Flags(kvImageNoFlags)), "permute")
                var d = vImage_Buffer(data: base + r.y * stride + r.x * 4, height: vImagePixelCount(r.height),
                                      width: vImagePixelCount(r.width), rowBytes: stride)
                let need = vImageScale_ARGB8888(&t, &d, nil, vImage_Flags(kvImageGetTempBufferSize))
                if need > 0, scaleTemp.count < need { scaleTemp = [UInt8](repeating: 0, count: need) }
                try scaleTemp.withUnsafeMutableBytes { scratch in
                    try check(vImageScale_ARGB8888(&t, &d, scratch.baseAddress, vImage_Flags(kvImageNoFlags)), "scale")
                }
            }
        }
        return buffer
    }

    private func check(_ e: vImage_Error, _ what: String) throws {
        if e != kvImageNoError { throw VideoError.vt(what, OSStatus(e)) }
    }

    private func makeBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        if pool == nil || poolSize != (width, height) {
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            ]
            var created: CVPixelBufferPool?
            let status = CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &created)
            guard status == kCVReturnSuccess, let created else { throw VideoError.vt("pool", status) }
            pool = created
            poolSize = (width, height)
        }
        var out: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool!, &out)
        guard status == kCVReturnSuccess, let buffer = out else { throw VideoError.vt("pool buffer", status) }
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        return buffer
    }
}
