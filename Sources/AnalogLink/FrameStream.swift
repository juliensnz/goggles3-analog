import Foundation

/// One decoded video frame from `kp_live --frames --framed`.
public struct KpFrame: Sendable {
    public var width: Int
    public var height: Int
    /// Counts every frame the decoder produced; a gap means kp_live's writer skipped frames (slow reader).
    public var seq: UInt32
    /// When the decoder finished the frame, seconds on `KpClock` (CLOCK_MONOTONIC_RAW, as libc++ steady_clock on Apple).
    public var time: Double
    /// width × height × 4 bytes, R G B 0
    public var rgb0: Data

    public init(width: Int, height: Int, seq: UInt32, time: Double, rgb0: Data) {
        self.width = width; self.height = height; self.seq = seq; self.time = time; self.rgb0 = rgb0
    }
}

/// Splits kp_live's stdout into frames. Each frame is a 24-byte little-endian header then the pixels:
/// `"KPF1"`, width u32, height u32, seq u32, t_us u64. Bytes arrive in arbitrary chunks from the pipe.
public struct FrameStream {
    public static let headerSize = 24
    static let magic: [UInt8] = Array("KPF1".utf8)
    /// Above PAL's 720×576 with margin: anything bigger is a corrupt header
    static let maxPixels = 1024 * 1024

    public enum Failure: Error, Equatable { case badHeader }

    private var buffer = Data()

    public init() {}

    /// Appends bytes and returns the frames they complete. Throws on a corrupt stream (kp_live started without
    /// `--framed`, or the pipe lost bytes): the caller restarts the helper.
    public mutating func push(_ bytes: Data) throws -> [KpFrame] {
        buffer.append(bytes)
        var out: [KpFrame] = []
        while buffer.count >= Self.headerSize {
            let base = buffer.startIndex
            guard buffer[base..<base + 4].elementsEqual(Self.magic) else { throw Failure.badHeader }
            let w = Int(u32(base + 4)), h = Int(u32(base + 8))
            guard w > 0, h > 0, w * h <= Self.maxPixels else { throw Failure.badHeader }
            let size = Self.headerSize + w * h * 4
            guard buffer.count >= size else { break }
            let frame = KpFrame(width: w, height: h, seq: u32(base + 12), time: Double(u64(base + 16)) / 1e6,
                                rgb0: Data(buffer[(base + Self.headerSize)..<(base + size)]))
            out.append(frame)
            buffer.removeSubrange(base..<(base + size))
        }
        return out
    }

    private func u32(_ i: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(buffer[i + $1]) << (8 * UInt32($1)) }
    }

    private func u64(_ i: Int) -> UInt64 {
        (0..<8).reduce(UInt64(0)) { $0 | UInt64(buffer[i + $1]) << (8 * UInt64($1)) }
    }

    /// The header kp_live writes, for tests and `kp-fake`.
    public static func header(width: Int, height: Int, seq: UInt32, time: Double) -> Data {
        var d = Data(magic)
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        put(UInt32(width)); put(UInt32(height)); put(seq); put(UInt64((time * 1e6).rounded()))
        return d
    }
}

/// The clock kp_live stamps frames with: libc++'s steady_clock is CLOCK_UPTIME_RAW on macOS.
public enum KpClock {
    // kp_live stamps frames with libc++'s steady_clock, which is CLOCK_MONOTONIC_RAW on Apple (it counts sleep;
    // CLOCK_UPTIME_RAW doesn't, and was days behind on a Mac that had slept)
    public static func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }
}
