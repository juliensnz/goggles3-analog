import Foundation

public enum BridgeClientError: Error, Equatable {
    case timeout(String)
    case closed(String)
    case versionMismatch(UInt32)
    case missingCapability(String)
    case rejected(String, status: UInt32)
}

/// The PC end of the bridge protocol (bridge.md "PC view"): waits for Info, one Configure and one opacity request
/// in flight at most, IDs from separate counters, no video until a Configure is acknowledged.
public final class BridgeClient {
    private let link: RecordLink
    private var queue: DispatchQueue { link.queue }
    public private(set) var info: BridgeInfo?
    public private(set) var configured: Configure?

    private var infoWaiter: CheckedContinuation<BridgeInfo, Error>?
    private var configureWaiter: (id: UInt32, CheckedContinuation<UInt32, Error>)?
    private var alphaWaiter: (id: UInt32, CheckedContinuation<UInt32, Error>)?
    private var nextConfigureID: UInt32 = 1
    private var nextAlphaID: UInt32 = 1
    private var closedError: Error?
    private var pinger: DispatchSourceTimer?
    private var pingsSent = 0
    /// Best clock offset (goggles minus Mac, µs) from the lowest-RTT pong of the last 16.
    public private(set) var clockOffsetUs: Int64?
    private var pongs = [(rtt: UInt64, offset: Int64)]()

    /// Anything the bridge says that isn't a reply: frame reports, logs, keyframe requests. On the link's queue.
    public var onEvent: ((BridgeMessage) -> Void)?
    public var onClose: ((Error?) -> Void)?

    public init(link: RecordLink) {
        self.link = link
    }

    public convenience init(host: String, port: UInt16 = BridgeProtocol.defaultPort) {
        self.init(link: RecordLink(host: host, port: port))
    }

    /// Over the goggles' USB bulk video interface instead of TCP.
    public convenience init(usb: USBBulkPipe) {
        self.init(link: RecordLink(usb: usb))
    }

    public static func monotonicUs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000 }

    /// Connects and returns the bridge's Info (2 s, as eyepiece-pc waits).
    public func connect(timeout: TimeInterval = 2) async throws -> BridgeInfo {
        link.onMessage = { [weak self] in self?.handle($0) }
        link.onClose = { [weak self] in self?.closed($0) }
        let info = try await withCheckedThrowingContinuation { (c: CheckedContinuation<BridgeInfo, Error>) in
            queue.async {
                self.infoWaiter = c
                self.link.start()
                // Over USB bulk there's no connection event: the bridge notices a client when the first bytes
                // arrive, then sends Info. A Ping is a valid first record on either transport.
                self.link.send(.ping(pcUs: Self.monotonicUs()))
                self.queue.asyncAfter(deadline: .now() + timeout) {
                    self.infoWaiter.take()?.resume(throwing: BridgeClientError.timeout("Info"))
                }
            }
        }
        guard info.version == BridgeProtocol.version else {
            link.close()
            throw BridgeClientError.versionMismatch(info.version)
        }
        queue.async { self.startPings() }
        return info
    }

    /// Sends a Configure and waits for its acknowledgement (5 s). Throws unless the status is 0.
    public func configure(_ config: Configure, timeout: TimeInterval = 5) async throws {
        if let pane = config.pane {
            if let problem = pane.validationError() { throw BridgeClientError.rejected(problem, status: AckStatus.invalid) }
            let need: Capabilities = pane.format == .packedAlpha ? .paneBGRA : .paneOpaque
            guard info?.flags.contains(need) == true else { throw BridgeClientError.missingCapability("pane \(pane.format)") }
        }
        let status = try await request(timeout: timeout, what: "Configure") { c in
            let id = self.nextConfigureID
            self.nextConfigureID &+= 1
            self.configured = nil   // no video until the new configuration is acknowledged
            self.configureWaiter = (id, c)
            return .configure(id: id, config)
        }
        guard status == AckStatus.ok else { throw BridgeClientError.rejected("Configure", status: status) }
        queue.sync { configured = config }
    }

    /// Pane opacity 0…255 (needs PANE_ALPHA and an active pane).
    public func setPaneAlpha(_ alpha: UInt32) async throws {
        guard info?.flags.contains(.paneAlpha) == true else { throw BridgeClientError.missingCapability("pane alpha") }
        let status = try await request(timeout: 5, what: "PaneAlpha") { c in
            let id = self.nextAlphaID
            self.nextAlphaID &+= 1
            self.alphaWaiter = (id, c)
            return .paneAlpha(id: id, alpha: alpha)
        }
        guard status == AckStatus.ok else { throw BridgeClientError.rejected("PaneAlpha", status: status) }
    }

    /// Opacity 0…255 of the goggles' own UI (DJI's menus and OSD), drawn above the video and the pane. A connection
    /// starts at 0 (hidden, no buttons); above 0 the UI gets the buttons too, except OK and Back while no menu is open.
    /// Needs GUI_ALPHA.
    public func setGuiAlpha(_ alpha: UInt32) async throws {
        guard info?.flags.contains(.guiAlpha) == true else { throw BridgeClientError.missingCapability("GUI alpha") }
        let status = try await request(timeout: 5, what: "GuiAlpha") { c in
            let id = self.nextAlphaID
            self.nextAlphaID &+= 1
            self.alphaWaiter = (id, c)
            return .guiAlpha(id: id, alpha: alpha)
        }
        guard status == AckStatus.ok else { throw BridgeClientError.rejected("GuiAlpha", status: status) }
    }

    /// One access unit of the configured stream. Dropped (false) while unconfigured.
    @discardableResult
    public func sendVideo(_ au: AccessUnit, ptsUs: UInt64 = BridgeClient.monotonicUs()) -> Bool {
        queue.sync {
            guard let configured, closedError == nil else { return false }
            link.send(.video(ptsUs: ptsUs, codec: configured.codec, key: au.key, accessUnit: au.bytes))
            return true
        }
    }

    /// Asks the bridge to quit (a `-1` bridge exits), then closes.
    public func quit() {
        queue.async {
            self.link.send(.control(.quit, enabled: false))
            self.queue.asyncAfter(deadline: .now() + 0.2) { self.link.close() }
        }
    }

    private func request(timeout: TimeInterval, what: String,
                         make: @escaping (CheckedContinuation<UInt32, Error>) -> BridgeMessage) async throws -> UInt32 {
        try await withCheckedThrowingContinuation { c in
            queue.async {
                if let e = self.closedError { c.resume(throwing: BridgeClientError.closed("\(e)")); return }
                let message = make(c)
                self.link.send(message)
                self.queue.asyncAfter(deadline: .now() + timeout) {
                    switch message {
                    case .configure(let id, _) where self.configureWaiter?.id == id:
                        self.configureWaiter.take()?.1.resume(throwing: BridgeClientError.timeout(what))
                    case .paneAlpha(let id, _) where self.alphaWaiter?.id == id,
                         .guiAlpha(let id, _) where self.alphaWaiter?.id == id:
                        self.alphaWaiter.take()?.1.resume(throwing: BridgeClientError.timeout(what))
                    default: break
                    }
                }
            }
        }
    }

    private func handle(_ message: BridgeMessage) {
        switch message {
        case .info(let i):
            info = i
            infoWaiter.take()?.resume(returning: i)
        case .configureAck(let id, let status):
            if configureWaiter?.id == id { configureWaiter.take()?.1.resume(returning: status) }
        case .paneAlphaAck(let id, let status):
            if alphaWaiter?.id == id { alphaWaiter.take()?.1.resume(returning: status) }
        case .guiAlphaAck(let id, let status):
            if alphaWaiter?.id == id { alphaWaiter.take()?.1.resume(returning: status) }
        case .pong(let pc, let device):
            let now = Self.monotonicUs()
            let rtt = now &- pc
            pongs.append((rtt, Int64(bitPattern: device) - Int64(bitPattern: pc + rtt / 2)))
            if pongs.count > 16 { pongs.removeFirst() }
            clockOffsetUs = pongs.min { $0.rtt < $1.rtt }?.offset
        default:
            onEvent?(message)
        }
    }

    /// Pings every 150 ms for 8 probes, then every second (also keeps a USB-bulk session from timing out at 5 s).
    private func startPings() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(150))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.link.send(.ping(pcUs: Self.monotonicUs()))
            self.pingsSent += 1
            if self.pingsSent == 8 { timer.schedule(deadline: .now() + 1, repeating: .seconds(1)) }
        }
        timer.resume()
        pinger = timer
    }

    private func closed(_ error: Error?) {
        let e = error ?? BridgeClientError.closed("by the bridge")
        closedError = e
        pinger?.cancel()
        configured = nil
        infoWaiter.take()?.resume(throwing: BridgeClientError.closed("\(e)"))
        configureWaiter.take()?.1.resume(throwing: BridgeClientError.closed("\(e)"))
        alphaWaiter.take()?.1.resume(throwing: BridgeClientError.closed("\(e)"))
        onClose?(error)
    }
}

extension Optional {
    /// Returns the value and leaves nil behind, so a continuation is resumed once.
    mutating func take() -> Wrapped? {
        defer { self = nil }
        return self
    }
}
