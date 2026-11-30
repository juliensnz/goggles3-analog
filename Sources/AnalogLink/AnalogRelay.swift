import Foundation
import BridgeKit

/// The analog feed into the goggles: kp_live frames → scaled BGRA → low-latency H.264 → the bridge, full screen
/// (no pane, so the bridge puts it on VIDEO0 as eyepiece-pc's PC display does). Built for latency: a frame is
/// encoded the moment it's read, never queued behind another (at most one in the encoder, the rest skipped), and
/// every stage is timed against the bridge's Frame reports.
public final class AnalogRelay {
    public let client: BridgeClient
    public let stats = LatencyStats()
    public var log: (String) -> Void = { print($0) }

    private let placer: FramePlacer
    private let bitRate: Int
    private let fps: Int
    private let maxInFlight: Int
    private var encoder: LiveH264Encoder?
    /// x264 instead of VideoToolbox: synchronous, on the reader thread, with its own I420 placer
    private let useX264: Bool
    private var x264: (placer: I420Placer, encoder: X264Encoder)?
    private let bilinear: Bool
    private let threads: Int
    private let lock = NSLock()
    private var needKey = true
    private var lastKeyAt: TimeInterval = 0
    private var errors = 0

    public init(client: BridgeClient, size: FramePlacer.Size = .fullPanel, bitRate: Int = 20_000_000, fps: Int = 60,
                maxInFlight: Int = 1, x264: Bool = false, bilinear: Bool = true, threads: Int = 8) {
        self.client = client
        useX264 = x264
        self.bilinear = bilinear
        self.threads = threads
        placer = FramePlacer(size: size)
        self.bitRate = bitRate
        self.fps = fps
        self.maxInFlight = maxInFlight
    }

    public static func uptimeUs() -> UInt64 { BridgeClient.monotonicUs() }

    /// kp_live stamps frames on CLOCK_MONOTONIC_RAW; the bridge client's clock is CLOCK_UPTIME_RAW. Same rate while
    /// awake, so the difference is taken now.
    public static func uptimeUs(fromKp seconds: Double) -> UInt64 {
        let mono = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1000
        let up = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1000
        return UInt64(max(0, seconds * 1e6 - mono + up))
    }

    /// Full-screen configuration. `guiOpacity` shows DJI's UI over the feed (nil: hidden).
    public func start(guiOpacity: UInt32? = nil) async throws {
        client.onEvent = { [weak self] in self?.handle($0) }
        try await client.configure(Configure(codec: .h264, pane: nil))
        if let guiOpacity, guiOpacity > 0 { try await client.setGuiAlpha(guiOpacity) }
    }

    /// One decoded frame. Call from the reader thread; returns once the frame is in the encoder (true) or skipped.
    @discardableResult
    public func push(_ frame: KpFrame) -> Bool {
        let read = Self.uptimeUs()
        stats.frameIn()
        let pts = Self.uptimeUs(fromKp: frame.time)
        do {
            let (w, h) = placer.outputSize(width: frame.width, height: frame.height)
            if useX264 { return try pushX264(frame, w: w, h: h, pts: pts, read: read) }
            if encoder?.width != w || encoder?.height != h {
                let e = try LiveH264Encoder(width: w, height: h, bitRate: bitRate, fps: fps)
                e.onOutput = { [weak self] au, pts, took in self?.output(au, pts: pts, encodeSeconds: took) }
                e.onError = { [weak self] in self?.encodeError($0) }
                e.onDrop = { [weak self] _ in self?.stats.frameDropped() }
                log("encoder \(w)x\(h) from \(frame.width)x\(frame.height), \(bitRate / 1_000_000) Mbit/s, "
                    + (e.lowLatency ? "low-latency rate control" : "no low-latency mode on this Mac"))
                lock.withLock { encoder = e; needKey = true }
            }
            guard let encoder, encoder.inFlight < maxInFlight else { stats.frameSkipped(); return false }
            let buffer = try placer.place(rgb0: frame.rgb0, width: frame.width, height: frame.height)
            stats.placed(FrameTiming(decoded: pts, read: read, placed: Self.uptimeUs()))
            let key = lock.withLock { () -> Bool in
                defer { needKey = false }
                return needKey
            }
            encoder.encode(buffer, ptsUs: pts, forceKey: key)
            return true
        } catch {
            encodeError(error)
            return false
        }
    }

    private func pushX264(_ frame: KpFrame, w: Int, h: Int, pts: UInt64, read: UInt64) throws -> Bool {
        if x264?.encoder.width != w || x264?.encoder.height != h {
            let scaled = placer.size != .native
            let placer = I420Placer(width: w, height: h, scaled: scaled)
            placer.bilinear = bilinear
            x264 = (placer, try X264Encoder(width: w, height: h, bitRate: bitRate, fps: fps, threads: threads))
            log("x264 encoder \(w)x\(h) from \(frame.width)x\(frame.height), \(bitRate / 1_000_000) Mbit/s, ultrafast/zerolatency, \(threads) sliced threads, \(bilinear ? "bilinear" : "Lanczos") scaling")
            lock.withLock { needKey = true }
        }
        guard let x = x264 else { return false }
        try x.placer.place(rgb0: frame.rgb0, width: frame.width, height: frame.height)
        stats.placed(FrameTiming(decoded: pts, read: read, placed: Self.uptimeUs()))
        let key = lock.withLock { () -> Bool in
            defer { needKey = false }
            return needKey
        }
        guard let au = try x.encoder.encode(x.placer, ptsUs: pts, forceKey: key) else { stats.frameDropped(); return true }
        output(au, pts: pts, encodeSeconds: 0)
        return true
    }

    private func output(_ au: AccessUnit, pts: UInt64, encodeSeconds: Double) {
        let encoded = Self.uptimeUs()
        guard client.sendVideo(au, ptsUs: pts) else {
            if au.key { lock.withLock { needKey = true } }   // not configured yet: the next frame must be a keyframe
            return
        }
        if au.key { lock.withLock { lastKeyAt = Date.timeIntervalSinceReferenceDate } }
        stats.sent(pts: pts, encoded: encoded, at: Self.uptimeUs(), bytes: au.bytes.count)
    }

    private func encodeError(_ error: Error) {
        let n = lock.withLock { () -> Int in errors += 1; needKey = true; return errors }
        if n <= 5 || n % 100 == 0 { log("encode error #\(n): \(error)") }
    }

    private func handle(_ event: BridgeMessage) {
        switch event {
        case .frame(let r):
            guard let offset = client.clockOffsetUs, r.receivedUs > 0, r.shownUs > 0 else { return }
            func mac(_ t: UInt64) -> UInt64 { UInt64(bitPattern: Int64(bitPattern: t) - offset) }
            stats.shown(pts: r.ptsUs, received: mac(r.receivedUs), shown: mac(r.shownUs))
        case .keyRequest:
            requestKey()
        case .log(let line):
            log("bridge: \(line)")
            if line.contains("keyframe") || line.contains("overflow") { requestKey() }
        default:
            break
        }
    }

    /// At most one keyframe per 250 ms (bridge.md).
    private func requestKey() {
        lock.withLock {
            if Date.timeIntervalSinceReferenceDate - lastKeyAt >= 0.25 { needKey = true }
        }
    }
}
