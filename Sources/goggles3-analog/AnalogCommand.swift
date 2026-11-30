import AnalogLink
import Foundation
import BridgeKit

/// `goggles3-analog analog`: the analog feed (T3U Plus through kp_live) full screen in the goggles, with per-stage timings.
enum AnalogCommand {
    static let usage = """
      analog [--channel R8|5917] [--kp PATH | --stdin] [--size 1440x1080|full|native|WxH] [--bitrate 15] [--fps 60]
             [--gui-opacity 0-255] [--seconds N] [--host 127.0.0.1 --port 42420 | --goggles [doctor options]]
             [--loop-test [--flips 40] [--no-dither]] [--encoder x264|vt] [--scaler bilinear|lanczos] [--threads 8] [--transport usb|tcp]
            The analog feed in the goggles: kp_live frames → low-latency H.264 → the bridge, full screen (no pane).
            --goggles runs doctor, starts the bridge and forwards the port, as fly does; without it, connects to a
            bridge already listening (fake-bridge, or a forwarded port). Prints timings every 2 s.
            --loop-test: glass-to-glass latency. Point the drone camera into a goggles eyepiece (props off, tape over
            the goggles' proximity sensor); the goggles flash black/white instead of the feed and each flip is timed
            until it comes back through the camera, the radio and kp_live.
            --noise adds grain to every frame, so kp-fake's still test picture costs bits like real analog.
    """

    static func run(_ args: [String], setup: () -> GogglesSetup.Options) -> Never {
        func option(_ name: String) -> String? {
            guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        func fail(_ message: String) -> Never {
            FileHandle.standardError.write(Data((message + "\n").utf8))
            exit(1)
        }

        let mhz = option("--channel").map { Raceband.parse($0) ?? 0 } ?? 5917
        guard mhz > 0 else { fail("analog: unknown channel \(option("--channel") ?? "")") }
        guard let size = FramePlacer.Size.parse(option("--size") ?? "1440x1080") else { fail("analog: --size full|native|WxH") }
        let bitRate = Int((Double(option("--bitrate") ?? "") ?? 15) * 1_000_000)
        let fps = Int(option("--fps") ?? "") ?? 60
        let gui = option("--gui-opacity").flatMap { UInt32($0) }.map { min($0, 255) }
        let seconds = Double(option("--seconds") ?? "")
        let port = UInt16(option("--port") ?? "") ?? BridgeProtocol.defaultPort
        let useStdin = args.contains("--stdin")
        let kp = option("--kp").map { URL(fileURLWithPath: $0) } ?? defaultKp()
        if !useStdin, kp == nil { fail("analog: kp_live not found (build it with kepyur/build.sh, or pass --kp)") }

        var launcher: BridgeLauncher?
        var host = option("--host") ?? "127.0.0.1"
        if args.contains("--goggles") {
            let goggles = GogglesSetup(options: setup())
            goggles.log = { print($0) }
            guard goggles.prepare().ready, let adb = goggles.adb else { fail("\nnot ready:\n" + goggles.report.text) }
            let l = BridgeLauncher(adb: adb, runner: ProcessRunner(), port: port, arhomeBefore: goggles.arhomeBefore)
            l.log = { print($0) }
            do { try l.launch() } catch { l.stop(); fail("analog: \(error)") }
            launcher = l
            host = "127.0.0.1"
        }

        let source = KpSource()
        // --transport usb: tinkerglass's USB bulk video interface instead of adb's forwarded TCP port
        let client: BridgeClient
        // USB by default with --goggles; TCP for a fake bridge (--host/--port) or with --transport tcp
        let useUSB = option("--transport") == "usb" || (option("--transport") == nil && args.contains("--goggles"))
        if useUSB {
            do { client = BridgeClient(usb: try USBBulkPipe(serial: option("--serial"))) } catch {
                launcher?.stop()
                fail("analog: \(error)")
            }
            print("transport: USB bulk (tinkerglass video interface)")
        } else {
            client = BridgeClient(host: host, port: port)
        }
        let relay = AnalogRelay(client: client, size: size, bitRate: bitRate, fps: fps, x264: option("--encoder") != "vt",
                                bilinear: option("--scaler") != "lanczos", threads: Int(option("--threads") ?? "") ?? 8)
        var lastStatus: KpStatus?
        let statusLock = NSLock()

        func finish(_ message: String?, code: Int32) -> Never {
            source.stop()
            client.quit()
            Thread.sleep(forTimeInterval: 0.3)
            launcher?.stop()
            if let message { print(message) }
            exit(code)
        }

        source.onStatus = { s in statusLock.withLock { lastStatus = s } }
        source.onLog = { line in
            print("kp_live: \(line)")
            if line.contains("USB 2") {
                print("  the dongle is on USB 2: 20 MS/s won't hold. Switch it with wsdr_usbmode (kepyur/README.md)")
            }
        }
        source.onEnd = { why in DispatchQueue.main.async { finish("analog: \(why)", code: 1) } }

        Task {
            do {
                let info = try await client.connect()
                print("bridge v\(info.version) \(info.framebufferWidth)x\(info.framebufferHeight) flags \(info.flags.rawValue)")
                try await relay.start(guiOpacity: gui)
                print("full-screen video configured\(gui.map { ", goggles UI at \($0)/255" } ?? "")")
                let noise = args.contains("--noise")
                if args.contains("--loop-test") {
                    let test = LoopTest(flips: Int(option("--flips") ?? "") ?? 40, dither: !args.contains("--no-dither")) { white in
                        let frame = white ? LoopFrames.white : LoopFrames.black
                        let t = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9
                        return relay.push(KpFrame(width: 720, height: 480, seq: 0, time: t, rgb0: frame))
                    }
                    test.onDone = { _ in DispatchQueue.main.async { finish(nil, code: 0) } }
                    source.onFrame = { test.handle($0) }
                    print("loop test: drone camera into the eyepiece; flipping every \(test.period) s, \(test.flips) flips")
                } else {
                    source.onFrame = { relay.push(noise ? Grain.add($0) : $0) }
                }
                if useStdin {
                    source.startStdin()
                } else {
                    try source.start(kp: kp!, mhz: mhz)
                    print("kp_live on \(Raceband.name(mhz))")
                }
            } catch {
                DispatchQueue.main.async { finish("analog: \(error)", code: 1) }
            }
        }

        let ticker = DispatchSource.makeTimerSource(queue: .main)
        ticker.schedule(deadline: .now() + 2, repeating: 2)
        ticker.setEventHandler {
            let summary = relay.stats.take(now: AnalogRelay.uptimeUs())
            let s = statusLock.withLock { lastStatus }
            let radio = s.map {
                "\($0.rxState) \($0.video.locked ? "locked \($0.video.std) \(Int($0.video.fps)) fps" : "no lock")"
                    + ($0.snrDb.map { String(format: " SNR %.0f dB", $0) } ?? "") + " restarts \($0.restarts)"
            } ?? "-"
            print("[\(radio)] \(summary.line)")
        }
        ticker.resume()
        if let seconds {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { finish("analog: done", code: 0) }
        }
        let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        signal(SIGINT, SIG_IGN)
        sigint.setEventHandler { finish("\nanalog: stopped", code: 0) }
        sigint.resume()
        withExtendedLifetime((ticker, sigint)) { dispatchMain() }
    }

    /// kepyur/.work/build/kp_live (kepyur/build.sh) from the current folder or a parent.
    static func defaultKp() -> URL? {
        var dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        for _ in 0..<8 {
            let kp = dir.appendingPathComponent("kepyur/.work/build/kp_live")
            if FileManager.default.isExecutableFile(atPath: kp.path) { return kp }
            dir.deleteLastPathComponent()
        }
        return nil
    }
}

/// The loop test's full-screen frames, in kp_live's R G B 0 layout.
enum LoopFrames {
    static let white = Data(repeating: 255, count: 720 * 480 * 4)
    static let black = Data(count: 720 * 480 * 4)
}

/// Analog-like grain on a kp-fake frame: real analog is noisy, and noise is what fills (or overflows) the bit rate.
enum Grain {
    private static var state: UInt32 = 0x9E3779B9

    static func add(_ frame: KpFrame) -> KpFrame {
        var f = frame
        f.rgb0.withUnsafeMutableBytes { raw in
            let words = raw.bindMemory(to: UInt32.self)
            var x = state
            for i in Swift.stride(from: 0, to: words.count, by: 3) {
                x ^= x << 13; x ^= x >> 17; x ^= x << 5
                words[i] ^= x & 0x000F0F0F
            }
            state = x
        }
        return f
    }
}
