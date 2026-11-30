import Foundation

public enum BridgeCodingError: Error, Equatable {
    case badLength(Int)
    case noMessage
    case badField(String)
}

extension BridgeMessage {
    /// The Envelope bytes, without the length prefix.
    public func envelope() -> [UInt8] {
        var w = ProtoWriter()
        switch self {
        case .configure(let id, let c):
            w.string(Tag.id, String(id))
            w.message(Tag.configure) { m in
                m.uint(1, UInt64(c.codec.rawValue))
                m.uint(2, c.stereo ? 1 : 0)
                if let p = c.pane {
                    m.message(3) { pm in
                        pm.uint(1, UInt64(p.x)); pm.uint(2, UInt64(p.y))
                        pm.uint(3, UInt64(p.width)); pm.uint(4, UInt64(p.height))
                        pm.uint(5, UInt64(p.format.rawValue))
                    }
                }
            }
        case .video(let pts, let codec, let key, let au):
            w.message(Tag.video) { m in
                m.uint(1, pts); m.uint(2, UInt64(codec.rawValue)); m.bool(3, key)
                m.data(4, au)   // last, as the spec wants (lets the sender write it without a copy)
            }
        case .ping(let pc): w.message(Tag.ping) { $0.uint(1, pc) }
        case .control(let op, let enabled):
            w.message(Tag.control) { $0.uint(1, UInt64(op.rawValue)); $0.bool(2, enabled) }
        case .guiAlpha(let id, let alpha):
            w.string(Tag.id, String(id))
            w.message(Tag.guiAlpha) { $0.uint(2, UInt64(alpha)) }
        case .paneAlpha(let id, let alpha):
            w.string(Tag.id, String(id))
            w.message(Tag.paneAlpha) { $0.uint(1, UInt64(alpha)) }
        case .info(let i):
            w.message(Tag.info) { m in
                m.uint(1, UInt64(i.version)); m.uint(2, UInt64(i.framebufferWidth))
                m.uint(3, UInt64(i.framebufferHeight)); m.uint(4, UInt64(i.decoder))
                m.uint(5, UInt64(i.headtrack)); m.uint(6, UInt64(i.flags.rawValue))
            }
        case .configureAck(let id, let s), .guiAlphaAck(let id, let s), .paneAlphaAck(let id, let s):
            let tag: Int
            switch self {
            case .configureAck: tag = Tag.configureAck
            case .guiAlphaAck: tag = Tag.guiAlphaAck
            default: tag = Tag.paneAlphaAck
            }
            w.string(Tag.id, String(id))
            w.message(tag) { $0.uint(2, UInt64(s)) }
        case .pong(let pc, let dev): w.message(Tag.pong) { $0.uint(1, pc); $0.uint(2, dev) }
        case .frame(let f):
            w.message(Tag.frame) { m in
                m.uint(1, f.ptsUs); m.uint(2, f.receivedUs); m.uint(3, f.shownUs)
                m.uint(4, UInt64(f.decodeUs)); m.uint(5, UInt64(f.convertUs))
                m.uint(6, UInt64(f.queueDepth)); m.uint(7, UInt64(f.dropped))
            }
        case .log(let line): w.message(Tag.log) { $0.string(1, line) }
        case .keyRequest(let r): w.message(Tag.keyRequest) { $0.uint(1, UInt64(r)) }
        case .pose(let yaw, let pitch, let roll):
            w.message(Tag.pose) { m in
                for (field, v) in [(1, yaw), (2, pitch), (3, roll)] where v != 0 {
                    m.tag(field, 5)
                    let bits = v.bitPattern
                    for shift in stride(from: 0, to: 32, by: 8) { m.raw(UInt8(truncatingIfNeeded: bits >> shift)) }
                }
            }
        }
        return w.bytes
    }

    /// One wire record: big-endian u32 length, then the Envelope.
    public func record() -> [UInt8] {
        let env = envelope()
        let n = UInt32(env.count)
        return [UInt8(n >> 24), UInt8(truncatingIfNeeded: n >> 16), UInt8(truncatingIfNeeded: n >> 8),
                UInt8(truncatingIfNeeded: n)] + env
    }

    /// Decodes one Envelope. Unknown-only envelopes are an error, as the spec requires.
    public static func decode(_ envelope: ArraySlice<UInt8>) throws -> BridgeMessage {
        var reader = ProtoReader(envelope)
        var id: UInt32?
        var message: (Int, ArraySlice<UInt8>)?
        while let (field, value) = try reader.next() {
            if field == Tag.id { id = try canonicalID(value.data) } else if case .bytes(let b) = value { message = (field, b) }
        }
        guard let (tag, body) = message else { throw BridgeCodingError.noMessage }
        let f = try ProtoReader.fields(body)
        func u(_ n: Int) -> UInt64 { f[n]?.uint ?? 0 }
        func u32(_ n: Int) -> UInt32 { UInt32(truncatingIfNeeded: u(n)) }
        func needID() throws -> UInt32 {
            guard let id else { throw BridgeCodingError.badField("missing id") }
            return id
        }
        switch tag {
        case Tag.configure:
            guard let codec = Codec(rawValue: u32(1)) else { throw BridgeCodingError.badField("codec") }
            var pane: Pane?
            if let pb = f[3]?.data {
                let p = try ProtoReader.fields(pb)
                let raw = UInt32(truncatingIfNeeded: p[5]?.uint ?? 0)
                guard let format = PaneFormat(rawValue: raw) else { throw BridgeCodingError.badField("pane format \(raw)") }
                func pu(_ n: Int) -> UInt32 { UInt32(truncatingIfNeeded: p[n]?.uint ?? 0) }
                pane = Pane(x: pu(1), y: pu(2), width: pu(3), height: pu(4), format: format)
            }
            return .configure(id: try needID(), Configure(codec: codec, stereo: u(2) == 1, pane: pane))
        case Tag.video:
            guard let codec = Codec(rawValue: u32(2)) else { throw BridgeCodingError.badField("codec") }
            let au = Array(f[4]?.data ?? [])
            guard !au.isEmpty else { throw BridgeCodingError.badField("empty access unit") }
            return .video(ptsUs: u(1), codec: codec, key: u(3) != 0, accessUnit: au)
        case Tag.ping: return .ping(pcUs: u(1))
        case Tag.control:
            guard let op = ControlOperation(rawValue: u32(1)) else { throw BridgeCodingError.badField("control") }
            return .control(op, enabled: u(2) != 0)
        case Tag.guiAlpha: return .guiAlpha(id: try needID(), alpha: u32(2))
        case Tag.paneAlpha: return .paneAlpha(id: try needID(), alpha: u32(1))
        case Tag.info:
            return .info(BridgeInfo(version: u32(1), framebufferWidth: u32(2), framebufferHeight: u32(3),
                                    decoder: u32(4), headtrack: u32(5), flags: Capabilities(rawValue: u32(6))))
        case Tag.configureAck: return .configureAck(id: try needID(), status: u32(2))
        case Tag.guiAlphaAck: return .guiAlphaAck(id: try needID(), status: u32(2))
        case Tag.paneAlphaAck: return .paneAlphaAck(id: try needID(), status: u32(2))
        case Tag.pong: return .pong(pcUs: u(1), deviceUs: u(2))
        case Tag.frame:
            return .frame(FrameReport(ptsUs: u(1), receivedUs: u(2), shownUs: u(3), decodeUs: u32(4),
                                      convertUs: u32(5), queueDepth: u32(6), dropped: u32(7)))
        case Tag.log: return .log(String(decoding: f[1]?.data ?? [], as: UTF8.self))
        case Tag.keyRequest: return .keyRequest(reason: u32(1))
        case Tag.pose: return .pose(yaw: f[1]?.float ?? 0, pitch: f[2]?.float ?? 0, roll: f[3]?.float ?? 0)
        default: throw BridgeCodingError.noMessage
        }
    }

    /// "Canonical unsigned 32-bit decimal": digits only, no leading zero except "0".
    static func canonicalID(_ bytes: ArraySlice<UInt8>) throws -> UInt32 {
        let s = String(decoding: bytes, as: UTF8.self)
        guard !s.isEmpty, s.count <= 10, s.allSatisfy(\.isASCIIDigit), s == "0" || !s.hasPrefix("0"),
              let v = UInt32(s) else { throw BridgeCodingError.badField("id \(s)") }
        return v
    }
}

private extension Character {
    var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}

/// Cuts a byte stream into Envelopes. Push whatever the transport delivered; get whole records back.
public struct RecordReader {
    private var buffer = [UInt8]()
    public init() {}

    public mutating func push(_ data: some Collection<UInt8>) throws -> [[UInt8]] {
        buffer.append(contentsOf: data)
        var out = [[UInt8]]()
        var start = 0
        while buffer.count - start >= 4 {
            let n = Int(buffer[start]) << 24 | Int(buffer[start + 1]) << 16 | Int(buffer[start + 2]) << 8 | Int(buffer[start + 3])
            guard n > 0, n <= BridgeProtocol.maxEnvelope else { throw BridgeCodingError.badLength(n) }
            guard buffer.count - start - 4 >= n else { break }
            out.append(Array(buffer[start + 4..<start + 4 + n]))
            start += 4 + n
        }
        buffer.removeFirst(start)
        return out
    }
}
