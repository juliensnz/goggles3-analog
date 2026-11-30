import Foundation
import Network

/// A connection carrying bridge records, either end. Messages arrive on `queue`, in order. Over TCP (what
/// `adb forward tcp:42420 tcp:42420` gives on the Mac, and the fake bridge) or tinkerglass's USB bulk video interface.
public final class RecordLink {
    public let queue: DispatchQueue
    private let connection: NWConnection?
    private let usb: USBBulkPipe?
    private var reader = RecordReader()
    private var closed = false

    /// One decoded message. Called on `queue`.
    public var onMessage: ((BridgeMessage) -> Void)?
    /// The link ended (nil: closed by us or cleanly by the peer). Called once, on `queue`.
    public var onClose: ((Error?) -> Void)?
    /// Called once the TCP connection is up (client side). On `queue`.
    public var onReady: (() -> Void)?

    public init(connection: NWConnection, queue: DispatchQueue = DispatchQueue(label: "goggles3-analog.link")) {
        self.connection = connection
        usb = nil
        self.queue = queue
    }

    /// The goggles' USB bulk video interface, already opened.
    public init(usb: USBBulkPipe, queue: DispatchQueue = DispatchQueue(label: "goggles3-analog.link")) {
        connection = nil
        self.usb = usb
        self.queue = queue
    }

    public convenience init(host: String, port: UInt16) {
        let params = NWParameters.tcp
        (params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)?.noDelay = true
        self.init(connection: NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: params))
    }

    public func start() {
        if let usb {
            usb.start(onData: { [weak self] d in self?.queue.async { self?.consume(d) } },
                      onClose: { [weak self] e in self?.queue.async { self?.finish(e) } })
            queue.async { [weak self] in self?.onReady?() }
            return
        }
        guard let connection else { return }
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.onReady?()
            case .failed(let error), .waiting(let error): self?.finish(error)
            case .cancelled: self?.finish(nil)
            default: break
            }
        }
        connection.start(queue: queue)
        receive()
    }

    public func send(_ message: BridgeMessage) {
        guard !closed else { return }
        if let usb {
            usb.send(Data(message.record())) { [weak self] e in self?.queue.async { self?.finish(e) } }
            return
        }
        connection?.send(content: Data(message.record()), completion: .contentProcessed { [weak self] error in
            if let error { self?.finish(error) }
        })
    }

    public func close() {
        queue.async { [self] in
            guard !closed else { return }
            connection?.cancel()
            finish(nil)
        }
    }

    private func receive() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty, !self.consume(data) { return }
            if let error { self.finish(error); return }
            if isComplete { self.finish(nil); return }
            self.receive()
        }
    }

    /// Decodes the records in `data`; false (and the link closed) on a protocol error. On `queue`.
    @discardableResult
    private func consume(_ data: Data) -> Bool {
        guard !closed else { return false }
        do {
            for envelope in try reader.push(data) { onMessage?(try BridgeMessage.decode(envelope[...])) }
            return true
        } catch {
            finish(error)
            return false
        }
    }

    private func finish(_ error: Error?) {
        guard !closed else { return }
        closed = true
        connection?.cancel()
        if let usb { DispatchQueue.global().async { usb.stop() } }
        onClose?(error)
    }
}
