import Foundation
import Network

/// Stands in for `pcdisplay_bridge -1` on the goggles: same messages, same checks, a real H.264 decode, and PNGs of
/// what the panel would show (pane blended over a background). One client at a time, like the bridge.
public final class FakeBridge {
    public let port: UInt16
    public let outDir: URL?
    public var flags: Capabilities = [.paneBGRA, .paneOpaque, .reconfig, .guiAlpha, .paneAlpha]
    public var log: ((String) -> Void)?
    /// Every pane shown, as the bridge reconstructs it (straight BGRA), with its configuration. On the bridge queue.
    public var onShown: ((BGRAImage, Pane?) -> Void)?

    private let queue = DispatchQueue(label: "goggles3-analog.fake-bridge")
    private var listener: NWListener?
    private var link: RecordLink?
    private var background: BGRAImage
    private var session = Session()
    private var snapshots = 0
    private var lastSnapshotAt: TimeInterval = 0

    private struct Session {
        var config: Configure?
        var decoder = H264Decoder()
        var waitingKey = true
        var paneAlpha: UInt32 = 255
    }

    public init(port: UInt16 = BridgeProtocol.defaultPort, outDir: URL? = nil, background: URL? = nil) throws {
        self.port = port
        self.outDir = outDir
        let (w, h) = (BridgeProtocol.panelWidth, BridgeProtocol.panelHeight)
        self.background = background.flatMap { BGRAImage.load($0, width: w, height: h) } ?? FakeBridge.fpvBackground(width: w, height: h)
    }

    public func start() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state { self?.log?("listener failed: \(error)") }
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    public func stop() {
        queue.sync {
            listener?.cancel()
            link?.close()
        }
    }

    private func accept(_ connection: NWConnection) {
        guard link == nil else {
            log?("refused a second client")
            connection.cancel()
            return
        }
        let link = RecordLink(connection: connection, queue: queue)
        self.link = link
        session = Session()
        link.onMessage = { [weak self] in self?.handle($0) }
        link.onClose = { [weak self] error in
            self?.log?("client gone\(error.map { ": \($0)" } ?? "")")
            self?.link = nil
        }
        link.start()
        link.send(.info(BridgeInfo(flags: flags)))
        log?("client connected")
    }

    private func handle(_ message: BridgeMessage) {
        guard let link else { return }
        switch message {
        case .configure(let id, let config):
            let status = check(config)
            if status == AckStatus.ok {
                session.config = config
                session.decoder = H264Decoder()
                session.waitingKey = true
                log?("configure \(id): \(config.codec) pane \(config.pane.map { "\($0.width)x\($0.height)+\($0.x)+\($0.y) \($0.format)" } ?? "none")")
            }
            link.send(.configureAck(id: id, status: status))
        case .paneAlpha(let id, let alpha):
            let status = alpha > 255 ? AckStatus.invalid : (session.config?.pane == nil ? 2 : AckStatus.ok)
            if status == AckStatus.ok { session.paneAlpha = alpha }
            link.send(.paneAlphaAck(id: id, status: status))
        case .guiAlpha(let id, let alpha):
            link.send(.guiAlphaAck(id: id, status: alpha > 255 ? AckStatus.invalid : AckStatus.ok))
        case .ping(let pc):
            link.send(.pong(pcUs: pc, deviceUs: Self.deviceUs()))
        case .control(.quit, _):
            log?("quit")
            link.close()
        case .control:
            break
        case .video(let pts, let codec, let key, let au):
            guard let config = session.config, codec == config.codec else {
                log?("protocol error: video \(session.config == nil ? "before Configure" : "with another codec")")
                link.close()
                return
            }
            if session.waitingKey && !key { return }
            let received = Self.deviceUs()
            do {
                guard let decoded = try session.decoder.decode(au) else { return }
                session.waitingKey = false
                show(decoded, config: config)
                let shown = Self.deviceUs()
                link.send(.frame(FrameReport(ptsUs: pts, receivedUs: received, shownUs: shown,
                                             decodeUs: UInt32(shown - received))))
            } catch {
                log?("hwdec: cannot decode: \(error) → waiting for next keyframe")
                link.send(.log("decode error, waiting for next keyframe"))
                session.waitingKey = true
            }
        default:
            log?("protocol error: \(message) is not for a bridge")
            link.close()
        }
    }

    /// The goggles' clock: the Mac's, 5 s ahead, so a client that forgets the ping offset gets visibly wrong numbers.
    static func deviceUs() -> UInt64 { BridgeClient.monotonicUs() + 5_000_000 }

    /// bridge.md "Validation" (status 1) and the unsupported cases this fake has (status 3).
    private func check(_ c: Configure) -> UInt32 {
        if c.stereo && c.pane != nil { return AckStatus.invalid }
        if let pane = c.pane, pane.validationError() != nil { return AckStatus.invalid }
        if c.codec != .h264 { return AckStatus.unsupported }   // the Mac fake only decodes H.264
        if c.stereo { return AckStatus.unsupported }
        if let pane = c.pane {
            let need: Capabilities = pane.format == .packedAlpha ? .paneBGRA : .paneOpaque
            if !flags.contains(need) { return AckStatus.unsupported }
        }
        return AckStatus.ok
    }

    private func show(_ decoded: BGRAImage, config: Configure) {
        var pane: BGRAImage
        switch config.pane?.format {
        case .packedAlpha?: pane = AlphaPacking.unpack(decoded)
        default: pane = decoded
        }
        if session.paneAlpha < 255 {
            for i in stride(from: 3, to: pane.pixels.count, by: 4) {
                pane.pixels[i] = UInt8((UInt32(pane.pixels[i]) * session.paneAlpha + 127) / 255)
            }
        }
        onShown?(pane, config.pane)
        // A 1080p PNG costs more than a frame: a numbered snapshot a second at most, so reports keep up.
        let now = Date.timeIntervalSinceReferenceDate
        guard let outDir, now - lastSnapshotAt >= 1 else { return }
        lastSnapshotAt = now
        snapshots += 1
        let panel = config.pane.map { background.compositing(pane, x: Int($0.x), y: Int($0.y)) } ?? pane
        try? panel.writePNG(to: outDir.appendingPathComponent(String(format: "goggles-%04d.png", snapshots)))
        try? FileManager.default.removeItem(at: outDir.appendingPathComponent("goggles-latest.png"))
        try? FileManager.default.copyItem(at: outDir.appendingPathComponent(String(format: "goggles-%04d.png", snapshots)),
                                          to: outDir.appendingPathComponent("goggles-latest.png"))
    }

    /// A stand-in FPV view, worst case for white text: bright hazy sky over a dark field.
    public static func fpvBackground(width: Int, height: Int) -> BGRAImage {
        var img = BGRAImage(width: width, height: height)
        let horizon = height * 45 / 100
        for y in 0..<height {
            let (r, g, b): (Double, Double, Double)
            if y < horizon {
                let t = Double(y) / Double(horizon)
                (r, g, b) = (150 + 90 * t, 190 + 55 * t, 235 + 15 * t)   // deep blue → near-white at the horizon
            } else {
                let t = Double(y - horizon) / Double(height - horizon)
                (r, g, b) = (70 - 30 * t, 95 - 40 * t, 55 - 25 * t)
            }
            for x in 0..<width {
                let o = img.offset(x, y)
                img.pixels[o] = UInt8(b); img.pixels[o + 1] = UInt8(g); img.pixels[o + 2] = UInt8(r); img.pixels[o + 3] = 255
            }
        }
        return img
    }
}
