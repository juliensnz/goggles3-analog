import Foundation

/// Frames from kp_live (`--frames --framed`, patched with kepyur/kepyur-macos.patch), either as a child process or from
/// stdin. Reads on its own thread with large reads and hands each frame over on that thread, so the consumer's
/// work is natural back-pressure: kp_live's writer keeps only the latest frame, a busy reader gets the freshest one.
public final class KpSource {
    public var onFrame: (KpFrame) -> Void = { _ in }
    public var onStatus: (KpStatus) -> Void = { _ in }
    public var onLog: (String) -> Void = { _ in }
    public var onEnd: (String) -> Void = { _ in }

    private var process: Process?
    /// Held open: kp_live with --control (and kp-fake) quits when its stdin closes.
    private var stdin: FileHandle?

    public init() {}

    /// Runs `kp --watch MHZ --rate 2 --frames --framed --control`.
    public func start(kp: URL, mhz: Int) throws {
        let p = Process()
        p.executableURL = kp
        p.arguments = ["--watch", String(mhz), "--rate", "2", "--frames", "--framed", "--control"]
        let out = Pipe(), err = Pipe(), inp = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = inp
        p.terminationHandler = { [weak self] proc in self?.onEnd("kp_live exited (\(proc.terminationStatus))") }
        try p.run()
        process = p
        stdin = inp.fileHandleForWriting
        readFrames(out.fileHandleForReading.fileDescriptor)
        readLines(err.fileHandleForReading)
    }

    /// Reads a framed stream from stdin (`kp_live … --frames --framed | goggles3-analog analog --stdin`).
    public func startStdin() {
        readFrames(FileHandle.standardInput.fileDescriptor)
    }

    public func stop() {
        guard let p = process else { return }
        process = nil
        try? stdin?.close()
        stdin = nil
        if p.isRunning {
            p.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
        }
    }

    private func readFrames(_ fd: Int32) {
        let thread = Thread { [weak self] in
            var stream = FrameStream()
            var chunk = [UInt8](repeating: 0, count: 1 << 20)
            while true {
                let n = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                if n <= 0 { self?.onEnd(n == 0 ? "frame stream ended" : "frame stream read error \(errno)"); return }
                do {
                    for frame in try stream.push(Data(chunk[0..<n])) { self?.onFrame(frame) }
                } catch {
                    self?.onEnd("corrupt frame stream (was kp_live started with --framed?)")
                    return
                }
            }
        }
        thread.name = "analog.kp-frames"
        // Below kp_live's own threads (user-interactive): its USB stream must never miss the chip's deadline, and
        // scaling + x264 on every core otherwise starve it (restarts).
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private func readLines(_ handle: FileHandle) {
        var buffer = Data()
        handle.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty else { h.readabilityHandler = nil; return }
            buffer.append(d)
            while let nl = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...nl)
                if let s = KpStatus.parse(line) { self?.onStatus(s) } else if !line.isEmpty { self?.onLog(line) }
            }
        }
    }
}
