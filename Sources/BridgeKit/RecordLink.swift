import Foundation
import Network

/// A TCP connection carrying bridge records, either end. Messages arrive on `queue`, in order.
/// TCP is what `adb forward tcp:42420 tcp:42420` gives on the Mac (USB bulk would need IOKit: later).
public final class RecordLink {
    public let queue: DispatchQueue
    private let connection: NWConnection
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
        self.queue = queue
    }

    public convenience init(host: String, port: UInt16) {
        let params = NWParameters.tcp
        (params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)?.noDelay = true
        self.init(connection: NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: params))
    }

    public func start() {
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
        connection.send(content: Data(message.record()), completion: .contentProcessed { [weak self] error in
            if let error { self?.finish(error) }
        })
    }

    public func close() {
        queue.async { [self] in
            guard !closed else { return }
            connection.cancel()
            finish(nil)
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                do {
                    for envelope in try self.reader.push(data) {
                        self.onMessage?(try BridgeMessage.decode(envelope[...]))
                    }
                } catch {
                    self.connection.cancel()
                    self.finish(error)
                    return
                }
            }
            if let error { self.finish(error); return }
            if isComplete { self.connection.cancel(); self.finish(nil); return }
            self.receive()
        }
    }

    private func finish(_ error: Error?) {
        guard !closed else { return }
        closed = true
        connection.cancel()
        onClose?(error)
    }
}
