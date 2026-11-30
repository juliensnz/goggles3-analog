import CLibUSB
import Foundation

public enum USBBulkError: Error, Equatable, CustomStringConvertible {
    case libusb(String, Int32)
    case notFound(String)

    public var description: String {
        switch self {
        case .libusb(let what, let code): return "\(what): \(String(cString: libusb_error_name(code)))"
        case .notFound(let what): return what
        }
    }
}

/// tinkerglass's video interface on the goggles (USB id 2CA3:0020, interface class/subclass/protocol ff/54/03, one bulk
/// endpoint each way): the same byte stream as the bridge's TCP port, without adbd's TCP relay in the middle
/// (eyepiece-pc `docs/transports.md`). Found by class, never by interface number. Only one program can hold it.
public final class USBBulkPipe {
    public static let vendor: UInt16 = 0x2CA3, product: UInt16 = 0x0020
    static let packet = 512   // the goggles are high-speed only

    private var context: OpaquePointer?
    private var handle: OpaquePointer?
    private let interface: Int32
    private let epIn: UInt8, epOut: UInt8
    private let sendQueue = DispatchQueue(label: "goggles3-analog.usb.send", qos: .userInteractive)
    private let stateLock = NSLock()
    private var stopped = false

    /// Opens and claims the video interface of the goggles (the first ones, or the ones with `serial`).
    public init(serial: String? = nil) throws {
        var ctx: OpaquePointer?
        var rc = libusb_init(&ctx)
        guard rc == 0, let ctx else { throw USBBulkError.libusb("init", rc) }
        context = ctx
        var list: UnsafeMutablePointer<OpaquePointer?>?
        let count = libusb_get_device_list(ctx, &list)
        defer { if let list { libusb_free_device_list(list, 1) } }
        var found: (OpaquePointer, Int32, UInt8, UInt8)?
        for i in 0..<max(count, 0) {
            guard let dev = list?[i] else { continue }
            var desc = libusb_device_descriptor()
            guard libusb_get_device_descriptor(dev, &desc) == 0, desc.idVendor == Self.vendor, desc.idProduct == Self.product,
                  let iface = Self.videoInterface(dev) else { continue }
            if let serial {
                var h: OpaquePointer?
                guard libusb_open(dev, &h) == 0, let h else { continue }
                var buf = [UInt8](repeating: 0, count: 128)
                let n = libusb_get_string_descriptor_ascii(h, desc.iSerialNumber, &buf, Int32(buf.count))
                libusb_close(h)
                guard n > 0, String(decoding: buf[0..<Int(n)], as: UTF8.self) == serial else { continue }
            }
            found = (dev, iface.0, iface.1, iface.2)
            break
        }
        guard let (dev, iface, inEp, outEp) = found else {
            libusb_exit(ctx)
            context = nil
            throw USBBulkError.notFound("no goggles with the tinkerglass video interface (2CA3:0020, ff/54/03): is tinkerglass's USB mode on?")
        }
        var h: OpaquePointer?
        rc = libusb_open(dev, &h)
        guard rc == 0, let h else { libusb_exit(ctx); context = nil; throw USBBulkError.libusb("open", rc) }
        rc = libusb_claim_interface(h, iface)
        guard rc == 0 else { libusb_close(h); libusb_exit(ctx); context = nil; throw USBBulkError.libusb("claim (another program holds it?)", rc) }
        handle = h
        interface = iface
        epIn = inEp
        epOut = outEp
    }

    deinit { stop() }

    /// The ff/54/03 interface and its bulk IN / OUT endpoints.
    static func videoInterface(_ dev: OpaquePointer) -> (Int32, UInt8, UInt8)? {
        var config: UnsafeMutablePointer<libusb_config_descriptor>?
        guard libusb_get_active_config_descriptor(dev, &config) == 0, let config else { return nil }
        defer { libusb_free_config_descriptor(config) }
        for i in 0..<Int(config.pointee.bNumInterfaces) {
            let iface = config.pointee.interface[i]
            for a in 0..<Int(iface.num_altsetting) {
                let alt = iface.altsetting[a]
                guard alt.bInterfaceClass == 0xFF, alt.bInterfaceSubClass == 0x54, alt.bInterfaceProtocol == 0x03 else { continue }
                var inEp: UInt8?, outEp: UInt8?
                for e in 0..<Int(alt.bNumEndpoints) {
                    let ep = alt.endpoint[e]
                    guard ep.bmAttributes & 0x03 == UInt8(LIBUSB_TRANSFER_TYPE_BULK.rawValue) else { continue }
                    if ep.bEndpointAddress & 0x80 != 0 { inEp = ep.bEndpointAddress } else { outEp = ep.bEndpointAddress }
                }
                if let inEp, let outEp { return (Int32(alt.bInterfaceNumber), inEp, outEp) }
            }
        }
        return nil
    }

    /// Starts reading on its own thread. `onData` and `onClose` are called on that thread.
    public func start(onData: @escaping (Data) -> Void, onClose: @escaping (Error?) -> Void) {
        let thread = Thread { [weak self] in
            var buf = [UInt8](repeating: 0, count: 1 << 16)
            while let self, !self.isStopped {
                var got: Int32 = 0
                let rc = buf.withUnsafeMutableBytes {
                    libusb_bulk_transfer(self.handle, self.epIn, $0.baseAddress!.assumingMemoryBound(to: UInt8.self),
                                         Int32($0.count), &got, 200)
                }
                if got > 0 { onData(Data(buf[0..<Int(got)])) }
                if rc == 0 || rc == LIBUSB_ERROR_TIMEOUT.rawValue { continue }
                if !self.isStopped { onClose(USBBulkError.libusb("bulk in", rc)) }
                return
            }
        }
        thread.name = "goggles3-analog.usb.read"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Queues bytes for the goggles, in order. A write that ends on a packet boundary is followed by a zero-length
    /// packet, so the goggles' read returns now instead of waiting for the next write.
    public func send(_ data: Data, onError: @escaping (Error) -> Void) {
        sendQueue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            var bytes = [UInt8](data)
            var sent: Int32 = 0
            var rc = libusb_bulk_transfer(self.handle, self.epOut, &bytes, Int32(bytes.count), &sent, 2000)
            if rc == 0, bytes.count % Self.packet == 0 {
                rc = libusb_bulk_transfer(self.handle, self.epOut, nil, 0, &sent, 2000)
            }
            if rc != 0 { onError(USBBulkError.libusb("bulk out", rc)) }
        }
    }

    private var isStopped: Bool { stateLock.withLock { stopped } }

    public func stop() {
        let first = stateLock.withLock { () -> Bool in defer { stopped = true }; return !stopped }
        guard first else { return }
        sendQueue.sync {}
        Thread.sleep(forTimeInterval: 0.25)   // let the reader's 200 ms transfer return before closing the handle
        if let handle { libusb_release_interface(handle, interface); libusb_close(handle) }
        if let context { libusb_exit(context) }
        handle = nil
        context = nil
    }
}
