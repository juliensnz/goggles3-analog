import Foundation

/// Glass-to-glass latency with no camera of our own: the drone's camera looks into a goggles eyepiece, and instead of
/// the live feed the Mac sends the goggles a full-screen black/white flash. Each flip goes Mac → goggles panel →
/// camera → VTX → T3U → kepyur → Mac, the whole real chain once, so the time from handing the flip to the pipeline
/// until a kp_live frame shows it is the latency a pilot gets. Paced by the incoming frames, like the live relay.
public final class LoopTest {
    public struct Sample: Sendable { public var ms: Double; public var rising: Bool }

    /// Hands a full-screen frame (white or black) to the pipeline; false when it was skipped (encoder busy).
    private let send: (Bool) -> Bool
    private let now: () -> UInt64
    public let period: Double
    public let flips: Int
    public var log: (String) -> Void = { print($0) }
    public var onDone: ([Sample]) -> Void = { _ in }
    public private(set) var samples = [Sample]()

    private var white = false
    private var phaseStart: UInt64 = 0
    private var flipSentAt: UInt64?        // the first frame of the current phase went into the pipeline then
    private var waiting = false
    /// Brightness of the last frame before the flip: the flip is seen when the picture has moved most of the way
    /// from there toward the other extreme. A fixed mid-point is fooled by the camera's auto-exposure, which dims a
    /// white screen (or lifts a black one) over a phase.
    private var lumaAtFlip = 0.0
    private var levels = [(t: UInt64, luma: Double)]()
    private var flipsDone = 0
    private var misses = 0
    private var lastNote: UInt64 = 0
    private var finished = false

    public init(period: Double = 0.7, flips: Int = 40, now: @escaping () -> UInt64 = AnalogRelay.uptimeUs,
                send: @escaping (Bool) -> Bool) {
        self.period = period
        self.flips = flips
        self.now = now
        self.send = send
    }

    /// Average brightness (0…255) of the frame's middle half, every 4th pixel.
    public static func luma(_ f: KpFrame) -> Double {
        var sum = 0, n = 0
        f.rgb0.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            for y in Swift.stride(from: f.height / 4, to: f.height * 3 / 4, by: 4) {
                for x in Swift.stride(from: f.width / 4, to: f.width * 3 / 4, by: 4) {
                    let o = (y * f.width + x) * 4
                    sum += (2 * Int(p[o]) + 5 * Int(p[o + 1]) + Int(p[o + 2])) / 8
                    n += 1
                }
            }
        }
        return n > 0 ? Double(sum) / Double(n) : 0
    }

    /// One kp_live frame: look for the last flip in it, then send the next frame of the pattern.
    public func handle(_ frame: KpFrame) {
        guard !finished else { return }
        let t = now()
        let y = Self.luma(frame)
        levels.append((t, y))
        levels.removeAll { t &- $0.t > 3_000_000 }
        let lo = levels.map(\.luma).min() ?? 0, hi = levels.map(\.luma).max() ?? 0
        let contrast = hi - lo

        if waiting, let sentAt = flipSentAt, contrast > 25 {
            let target = white ? hi : lo
            let threshold = lumaAtFlip + 0.6 * (target - lumaAtFlip)
            if abs(target - lumaAtFlip) > 20, white ? y > threshold : y < threshold {
                let ms = Double(t &- sentAt) / 1000
                samples.append(Sample(ms: ms, rising: white))
                waiting = false
                log(String(format: "flip %2d %@: %5.1f ms", samples.count, white ? "black→white" : "white→black", ms))
            }
        }
        if phaseStart == 0 { phaseStart = t }
        if Double(t &- phaseStart) / 1e6 >= period {
            if waiting { misses += 1 }
            flipsDone += 1
            if flipsDone > flips { finish(); return }
            white.toggle()
            lumaAtFlip = y
            phaseStart = t
            flipSentAt = nil
            waiting = flipsDone > 2          // the first flips let the camera's exposure and the levels settle
        }
        if contrast <= 25, t &- lastNote > 3_000_000, flipsDone > 2 {
            lastNote = t
            log(String(format: "no flash seen (brightness %.0f–%.0f): is the drone camera looking into the eyepiece?", lo, hi))
        }
        if send(white), flipSentAt == nil { flipSentAt = now() }
    }

    private func finish() {
        finished = true
        log(Self.summary(samples, misses: misses))
        onDone(samples)
    }

    public static func summary(_ samples: [Sample], misses: Int) -> String {
        guard !samples.isEmpty else { return "loop test: no flips came back (\(misses) missed)" }
        let all = samples.map(\.ms).sorted()
        func pct(_ v: [Double], _ p: Double) -> Double { v[min(v.count - 1, Int(Double(v.count) * p))] }
        let up = samples.filter(\.rising).map(\.ms).sorted(), down = samples.filter { !$0.rising }.map(\.ms).sorted()
        var s = String(format: "loop test: %d flips, %d missed | glass to glass median %.1f ms, p10 %.1f, p90 %.1f, min %.1f, max %.1f",
                       all.count, misses, pct(all, 0.5), pct(all, 0.1), pct(all, 0.9), all.first!, all.last!)
        if !up.isEmpty, !down.isEmpty {
            s += String(format: " | to white %.1f, to black %.1f", pct(up, 0.5), pct(down, 0.5))
        }
        return s
    }
}
