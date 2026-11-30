import Foundation

/// Glass-to-glass latency with no camera of our own: the drone's camera looks into a goggles eyepiece, and instead of
/// the live feed the Mac sends the goggles a full-screen black/white flash. Each flip goes Mac → goggles panel →
/// camera → VTX → T3U → kepyur → Mac, the whole real chain once, so the time from handing the flip to the pipeline
/// until a kp_live frame shows it is the latency a pilot gets. Paced by the incoming frames, like the live relay.
///
/// Dithering: the drone camera's fields and kp_live's frames run on one clock, so a flip sent right on a frame arrival
/// always meets the camera at the same point of its cycle and the readings move in whole 16.7 ms steps (a 10 ms gain
/// can stay invisible). With `dither`, each flip goes out after a random 0–16.7 ms, so flips land at every phase, as
/// real scene changes do, and the *mean* of many flips is the average latency a pilot gets, to a fraction of a field.
public final class LoopTest {
    public struct Sample: Sendable { public var ms: Double; public var rising: Bool }

    /// Hands a full-screen frame (white or black) to the pipeline; false when it was skipped (encoder busy).
    private let send: (Bool) -> Bool
    private let now: () -> UInt64
    private let dither: Bool
    private let schedule: (Double, @escaping () -> Void) -> Void
    /// The send closure is called from the reader thread and from the dither timer: one at a time.
    private let lock = NSLock()
    /// The colour actually going to the goggles (lags `white` while a dithered flip waits for its moment)
    private var committedWhite = false
    private var flipDue = false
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

    public init(period: Double = 0.7, flips: Int = 40, dither: Bool = true, now: @escaping () -> UInt64 = AnalogRelay.uptimeUs,
                schedule: @escaping (Double, @escaping () -> Void) -> Void = { delay, work in
                    DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + delay, execute: work)
                },
                send: @escaping (Bool) -> Bool) {
        self.period = period
        self.flips = flips
        self.dither = dither
        self.now = now
        self.schedule = schedule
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

        let sentAt = lock.withLock { flipSentAt }
        if waiting, let sentAt, contrast > 25 {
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
            waiting = flipsDone > 2          // the first flips let the camera's exposure and the levels settle
            let target = white
            lock.withLock { flipSentAt = nil; flipDue = !dither }
            if dither {
                schedule(Double.random(in: 0..<(1.0 / 60))) { [weak self] in
                    guard let self else { return }
                    self.lock.withLock {
                        guard self.white == target else { return }
                        self.flipDue = true
                        self.sendLocked()
                    }
                }
            }
        }
        if contrast <= 25, t &- lastNote > 3_000_000, flipsDone > 2 {
            lastNote = t
            log(String(format: "no flash seen (brightness %.0f–%.0f): is the drone camera looking into the eyepiece?", lo, hi))
        }
        lock.withLock { sendLocked() }
    }

    /// Sends the next pattern frame: the new colour once its flip is due, else the one already showing. Under `lock`.
    private func sendLocked() {
        let colour = flipDue ? white : committedWhite
        if send(colour), flipDue, flipSentAt == nil {
            flipSentAt = now()
            committedWhite = colour
        }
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
        // With dithered flips the mean is the average latency; black → white is the clean edge (white → black waits for
        // the camera's exposure to settle on dark). Standard error tells whether two runs really differ.
        func meanSE(_ v: [Double]) -> (Double, Double) {
            let m = v.reduce(0, +) / Double(v.count)
            let sd = v.count > 1 ? (v.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(v.count - 1)).squareRoot() : 0
            return (m, sd / Double(v.count).squareRoot())
        }
        if !up.isEmpty {
            let (m, se) = meanSE(up)
            // The camera's auto-exposure sometimes turns one flip into a 150–250 ms reading: drop the slowest and
            // fastest 10 % for the headline.
            let cut = up.count / 10
            let trimmed = up.count > 4 ? Array(up[cut..<(up.count - cut)]) : up
            let (tm, tse) = meanSE(trimmed)
            s += String(format: "\nloop test: black → white TRIMMED MEAN %.1f ± %.1f ms (n=%d; plain mean %.1f ± %.1f) ← the average glass to glass",
                        tm, tse, trimmed.count, m, se)
        }
        return s
    }
}
