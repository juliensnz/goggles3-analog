import Foundation

/// Per-frame timings of the analog relay, all in µs on the Mac's CLOCK_UPTIME_RAW (the bridge's times converted
/// with the ping clock offset). Summarised every few seconds as medians and 95th percentiles.
public struct FrameTiming: Sendable {
    /// kp_live finished decoding the frame (its own stamp; the frame's pts on the wire)
    public var decoded: UInt64
    /// the frame was parsed off the pipe
    public var read: UInt64
    /// scaled into the encoder's buffer
    public var placed: UInt64
    /// the encoder handed the access unit back
    public var encoded: UInt64 = 0
    /// it went to the link
    public var sent: UInt64 = 0
    public var bytes = 0
    /// on the goggles, from the bridge's Frame report
    public var received: UInt64?
    public var shown: UInt64?
}

public struct LatencySummary: Sendable {
    public struct Stat: Sendable {
        public var median: Double
        public var p95: Double
        public var text: String { String(format: "%.1f/%.1f", median, p95) }
    }
    public var seconds: Double
    public var framesIn = 0, framesSent = 0, framesShown = 0, skipped = 0, dropped = 0
    public var bytes = 0
    public var pipe, scale, encode, send, toGoggles, onGoggles, total: Stat?

    static func stat(_ values: [Double]) -> Stat? {
        guard !values.isEmpty else { return nil }
        let s = values.sorted()
        return Stat(median: s[s.count / 2], p95: s[min(s.count - 1, Int(Double(s.count) * 0.95))])
    }

    public var line: String {
        func f(_ n: Int) -> String { String(format: "%.1f", Double(n) / seconds) }
        func m(_ s: Stat?) -> String { s?.text ?? "-" }
        return "in \(f(framesIn)) fps, sent \(f(framesSent)), shown \(f(framesShown)), skipped \(skipped), encoder dropped \(dropped), "
            + String(format: "%.1f Mbit/s", Double(bytes) * 8 / seconds / 1e6)
            + " | ms median/p95: pipe \(m(pipe)), scale \(m(scale)), encode \(m(encode)), send \(m(send)), to goggles \(m(toGoggles)), "
            + "on goggles \(m(onGoggles)) | decoded→shown \(m(total))"
    }
}

/// Collects `FrameTiming`s by pts and reports a window at a time. Thread-safe.
public final class LatencyStats {
    private let lock = NSLock()
    private var frames = [UInt64: FrameTiming]()
    private var windowStart = Date.timeIntervalSinceReferenceDate
    private var framesIn = 0, skipped = 0, dropped = 0

    public init() {}

    public func frameIn() { lock.withLock { framesIn += 1 } }
    public func frameSkipped() { lock.withLock { skipped += 1 } }
    public func frameDropped() { lock.withLock { dropped += 1 } }

    public func placed(_ t: FrameTiming) { lock.withLock { frames[t.decoded] = t } }

    public func sent(pts: UInt64, encoded: UInt64, at: UInt64, bytes: Int) {
        lock.withLock { frames[pts]?.encoded = encoded; frames[pts]?.sent = at; frames[pts]?.bytes = bytes }
    }

    public func shown(pts: UInt64, received: UInt64, shown: UInt64) {
        lock.withLock { frames[pts]?.received = received; frames[pts]?.shown = shown }
    }

    /// Everything since the last call. Frames still waiting for a report stay for the next window (up to 2 s).
    public func take(now: UInt64) -> LatencySummary {
        lock.withLock {
            let t = Date.timeIntervalSinceReferenceDate
            var s = LatencySummary(seconds: max(t - windowStart, 0.001))
            s.framesIn = framesIn
            s.skipped = skipped
            s.dropped = dropped
            dropped = 0
            windowStart = t
            framesIn = 0
            skipped = 0
            var pipe = [Double](), scale = [Double](), encode = [Double](), send = [Double](), to = [Double](), on = [Double](), total = [Double]()
            func ms(_ a: UInt64, _ b: UInt64) -> Double { (Double(b) - Double(a)) / 1000 }
            for (pts, f) in frames {
                let done = f.shown != nil
                guard done || now &- f.decoded > 2_000_000 else { continue }
                frames[pts] = nil
                pipe.append(ms(f.decoded, f.read))
                scale.append(ms(f.read, f.placed))
                guard f.sent > 0 else { continue }
                s.framesSent += 1
                s.bytes += f.bytes
                encode.append(ms(f.placed, f.encoded))
                send.append(ms(f.encoded, f.sent))
                guard let received = f.received, let shown = f.shown else { continue }
                s.framesShown += 1
                to.append(ms(f.sent, received))
                on.append(ms(received, shown))
                total.append(ms(f.decoded, shown))
            }
            s.pipe = LatencySummary.stat(pipe)
            s.scale = LatencySummary.stat(scale)
            s.encode = LatencySummary.stat(encode)
            s.send = LatencySummary.stat(send)
            s.toGoggles = LatencySummary.stat(to)
            s.onGoggles = LatencySummary.stat(on)
            s.total = LatencySummary.stat(total)
            return s
        }
    }
}
