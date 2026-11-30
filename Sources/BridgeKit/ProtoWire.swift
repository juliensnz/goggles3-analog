import Foundation

/// The few protobuf wire rules the bridge protocol needs (proto3: zero scalars are omitted).
/// Hand-written like tinkerglass's `web/wire.ts`, so the package has no dependency.
struct ProtoWriter {
    private(set) var bytes = [UInt8]()

    mutating func varint(_ value: UInt64) {
        var v = value
        while v >= 0x80 {
            bytes.append(UInt8(v & 0x7F) | 0x80)
            v >>= 7
        }
        bytes.append(UInt8(v))
    }

    mutating func tag(_ field: Int, _ wireType: Int) { varint(UInt64(field << 3 | wireType)) }

    /// proto3 default: a zero is not written.
    mutating func uint(_ field: Int, _ value: UInt64) {
        guard value != 0 else { return }
        tag(field, 0)
        varint(value)
    }

    mutating func bool(_ field: Int, _ value: Bool) { uint(field, value ? 1 : 0) }

    mutating func raw(_ byte: UInt8) { bytes.append(byte) }

    mutating func data(_ field: Int, _ value: [UInt8]) {
        tag(field, 2)
        varint(UInt64(value.count))
        bytes.append(contentsOf: value)
    }

    mutating func string(_ field: Int, _ value: String) { data(field, Array(value.utf8)) }

    mutating func message(_ field: Int, _ build: (inout ProtoWriter) -> Void) {
        var inner = ProtoWriter()
        build(&inner)
        data(field, inner.bytes)
    }
}

enum ProtoError: Error, Equatable {
    case truncated
    case badWireType(Int)
    case malformed(String)
}

/// One decoded field. Length-delimited payloads are kept as byte ranges of the input.
enum ProtoValue {
    case varint(UInt64)
    case fixed32(UInt32)
    case fixed64(UInt64)
    case bytes(ArraySlice<UInt8>)

    var uint: UInt64 {
        switch self {
        case .varint(let v): return v
        case .fixed32(let v): return UInt64(v)
        case .fixed64(let v): return v
        case .bytes: return 0
        }
    }

    var data: ArraySlice<UInt8> {
        if case .bytes(let b) = self { return b }
        return []
    }

    var float: Float {
        if case .fixed32(let v) = self { return Float(bitPattern: v) }
        return 0
    }
}

struct ProtoReader {
    private let buffer: ArraySlice<UInt8>
    private var index: Int

    init(_ buffer: ArraySlice<UInt8>) {
        self.buffer = buffer
        index = buffer.startIndex
    }

    init(_ buffer: [UInt8]) { self.init(buffer[...]) }

    private mutating func varint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            guard index < buffer.endIndex else { throw ProtoError.truncated }
            let byte = buffer[index]
            index += 1
            guard shift < 64 else { throw ProtoError.malformed("varint too long") }
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
        }
    }

    private mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
        guard count >= 0, buffer.endIndex - index >= count else { throw ProtoError.truncated }
        defer { index += count }
        return buffer[index..<index + count]
    }

    /// The next field, or nil at the end of the buffer.
    mutating func next() throws -> (field: Int, value: ProtoValue)? {
        guard index < buffer.endIndex else { return nil }
        let key = try varint()
        let field = Int(key >> 3)
        guard field > 0 else { throw ProtoError.malformed("field 0") }
        switch Int(key & 7) {
        case 0: return (field, .varint(try varint()))
        case 1:
            let b = try take(8)
            let v = b.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            return (field, .fixed64(v))
        case 2:
            let length = try varint()
            guard length <= UInt64(Int.max) else { throw ProtoError.truncated }
            return (field, .bytes(try take(Int(length))))
        case 5:
            let b = try take(4)
            let v = b.reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            return (field, .fixed32(v))
        case let other: throw ProtoError.badWireType(other)
        }
    }

    /// Every field of the buffer, in order (later duplicates win when read into a dictionary).
    static func fields(_ buffer: ArraySlice<UInt8>) throws -> [Int: ProtoValue] {
        var reader = ProtoReader(buffer)
        var out = [Int: ProtoValue]()
        while let (field, value) = try reader.next() { out[field] = value }
        return out
    }
}
