import CoreVideo
import Foundation
import Testing
@testable import AnalogLink
@testable import BridgeKit

@Suite struct FramePlacerTests {
    /// A 720×480 R G B 0 frame: left half red, right half blue.
    static func frame(width: Int = 720, height: Int = 480) -> Data {
        var d = Data(count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let o = (y * width + x) * 4
                if x < width / 2 { d[o] = 220 } else { d[o + 2] = 220 }
            }
        }
        return d
    }

    private func pixel(_ b: CVPixelBuffer, _ x: Int, _ y: Int) -> (b: UInt8, g: UInt8, r: UInt8) {
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let p = CVPixelBufferGetBaseAddress(b)!.assumingMemoryBound(to: UInt8.self) + y * CVPixelBufferGetBytesPerRow(b) + x * 4
        return (p[0], p[1], p[2])
    }

    @Test func fourByThreeFillsTheHeight() {
        #expect(FramePlacer.pictureRect(outWidth: 1920, outHeight: 1080) == (240, 0, 1440, 1080))
        #expect(FramePlacer.pictureRect(outWidth: 1280, outHeight: 1080) == (0, 60, 1280, 960))
    }

    @Test func fullPanelHasBarsAndTheRightColours() throws {
        let placer = FramePlacer(size: .fullPanel)
        let b = try placer.place(rgb0: Self.frame(), width: 720, height: 480)
        #expect(CVPixelBufferGetWidth(b) == 1920 && CVPixelBufferGetHeight(b) == 1080)
        #expect(pixel(b, 100, 540) == (0, 0, 0))            // left bar
        #expect(pixel(b, 1800, 540) == (0, 0, 0))           // right bar
        let red = pixel(b, 500, 540), blue = pixel(b, 1500, 540)
        #expect(red.r > 200 && red.b < 20)                  // R G B 0 became B G R
        #expect(blue.b > 200 && blue.r < 20)
        // A second frame from the pool: bars stay black.
        let again = try placer.place(rgb0: Self.frame(), width: 720, height: 480)
        #expect(pixel(again, 10, 10) == (0, 0, 0))
    }

    @Test func nativeKeepsTheDecoderSize() throws {
        let b = try FramePlacer(size: .native).place(rgb0: Self.frame(width: 720, height: 576), width: 720, height: 576)
        #expect(CVPixelBufferGetWidth(b) == 720 && CVPixelBufferGetHeight(b) == 576)
        #expect(pixel(b, 10, 10).r == 220)
    }

    @Test func sizeOption() {
        #expect(FramePlacer.Size.parse("full") == .fullPanel)
        #expect(FramePlacer.Size.parse("native") == .native)
        #expect(FramePlacer.Size.parse("960x540") == .fixed(width: 960, height: 540))
        #expect(FramePlacer.Size.parse("961x540") == nil)
    }
}

/// The relay against the fake bridge over TCP: frames reach the "goggles" full screen, and the timings line up
/// although the fake's clock is 5 s ahead.
@Suite(.serialized) struct AnalogRelayTests {
    @Test func framesReachTheGogglesWithSaneTimings() async throws {
        let port = UInt16.random(in: 48001...50000)
        let bridge = try FakeBridge(port: port)
        let shown = Counter()
        bridge.onShown = { image, pane in if pane == nil, image.width == 1920 { shown.add() } }
        try bridge.start()
        defer { bridge.stop() }
        try await Task.sleep(for: .milliseconds(100))

        let client = BridgeClient(host: "127.0.0.1", port: port)
        _ = try await client.connect()
        let relay = AnalogRelay(client: client)
        try await relay.start()
        try await Task.sleep(for: .milliseconds(1300))      // ping probes for the clock offset
        let base = FramePlacerTests.frame()
        for i in 0..<30 {
            var rgb = base
            rgb[i * 4] = 255                                  // a frame that differs from the last
            let now = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9
            relay.push(KpFrame(width: 720, height: 480, seq: UInt32(i), time: now, rgb0: rgb))
            try await Task.sleep(for: .milliseconds(16))
        }
        try await Task.sleep(for: .milliseconds(500))
        let s = relay.stats.take(now: AnalogRelay.uptimeUs())
        #expect(shown.value >= 20)
        #expect(s.framesShown >= 20)
        let total = try #require(s.total)
        #expect(total.median > 0 && total.median < 100, "decoded→shown \(total.median) ms")
        let toGoggles = try #require(s.toGoggles)
        #expect(abs(toGoggles.median) < 20, "the 5 s clock offset must cancel out")
        client.quit()
    }

    @Test func kpTimesConvertToTheBridgeClock() {
        let mono = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9
        let up = AnalogRelay.uptimeUs(fromKp: mono)
        #expect(abs(Int64(up) - Int64(AnalogRelay.uptimeUs())) < 5_000)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func add() { lock.withLock { n += 1 } }
        var value: Int { lock.withLock { n } }
    }
}

/// The loop test against a simulated loop: what it sends comes back as camera frames 3 frames (50 ms) later.
@Suite struct LoopTestTests {
    @Test func measuresTheLoopDelay() {
        var clock: UInt64 = 1_000_000
        var sent = [Bool]()
        let test = LoopTest(period: 0.5, flips: 12, dither: false, now: { clock }) { white in sent.append(white); return true }
        test.log = { _ in }
        var done = false
        test.onDone = { _ in done = true }
        let frameUs: UInt64 = 16_667
        for _ in 0..<1000 where !done {
            // the camera sees what the goggles showed 3 frames ago, a bit noisy and never quite black or white
            let shown = sent.count >= 3 ? sent[sent.count - 3] : false
            // auto-exposure: white sags toward the middle over a phase, black lifts
            let age = Double(sent.count - (sent.lastIndex { $0 != shown } ?? 0))
            let base = shown ? 200 - min(age, 40) * 1.6 : 30 + min(age, 40) * 1.6
            let level = UInt8(base) &+ UInt8.random(in: 0...6)
            let frame = KpFrame(width: 64, height: 48, seq: 0, time: 0, rgb0: Data(repeating: level, count: 64 * 48 * 4))
            test.handle(frame)
            clock += frameUs
        }
        #expect(done)
        #expect(test.samples.count >= 8)
        for s in test.samples { #expect(abs(s.ms - 50) < 1, "loop \(s.ms) ms") }
        #expect(test.samples.contains { $0.rising } && test.samples.contains { !$0.rising })
    }

    @Test func lumaReadsTheMiddle() {
        var d = Data(count: 64 * 48 * 4)
        for i in Swift.stride(from: 0, to: d.count, by: 4) { d[i] = 255; d[i + 1] = 255; d[i + 2] = 255 }
        #expect(LoopTest.luma(KpFrame(width: 64, height: 48, seq: 0, time: 0, rgb0: d)) > 250)
    }
}

/// The dithered loop test against a simulated chain with sub-frame timing: the goggles show a colour 10 ms after it's
/// sent, the camera samples the screen at the start of each 16.67 ms field, and kp_live delivers that field 20 ms later.
/// The real average latency is then 10 + 8.33 (mean wait for the next field) + 20 = 38.3 ms; the mean of dithered flips
/// must find it, where undithered flips would all read one frame step.
@Suite struct DitheredLoopTests {
    @Test func meanFindsTheSubFrameLatency() {
        var clock: UInt64 = 0
        var shownChanges = [(at: UInt64, white: Bool)]()      // when the goggles start showing each colour
        var scheduled = [(at: UInt64, work: () -> Void)]()
        let test = LoopTest(period: 0.4, flips: 60, dither: true, now: { clock },
                            schedule: { delay, work in scheduled.append((clock + UInt64(delay * 1e6), work)) }) { white in
            if shownChanges.last?.white != white { shownChanges.append((clock + 10_000, white)) }
            return true
        }
        test.log = { _ in }
        var done = false
        test.onDone = { _ in done = true }
        let field = 16_667.0
        var nextField = 0.0
        while !done, clock < 60_000_000 {
            clock += 100
            for (i, s) in scheduled.enumerated().reversed() where s.at <= clock { scheduled.remove(at: i); s.work() }
            if Double(clock) >= nextField + 20_000 {           // deliver the field sampled at `nextField`
                let sampledAt = UInt64(nextField)
                let white = shownChanges.last { $0.at <= sampledAt }?.white ?? false
                let level: UInt8 = white ? 200 : 30
                test.handle(KpFrame(width: 64, height: 48, seq: 0, time: 0, rgb0: Data(repeating: level, count: 64 * 48 * 4)))
                nextField += field
            }
        }
        #expect(done)
        let up = test.samples.filter(\.rising).map(\.ms)
        #expect(up.count >= 20)
        let mean = up.reduce(0, +) / Double(up.count)
        #expect(abs(mean - 38.3) < 3, "dithered mean \(mean) ms")
    }
}
