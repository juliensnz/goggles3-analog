import Foundation

/// The status JSON kp_live prints on stderr once a second (`Radio::status_json`). Only the fields used here.
public struct KpStatus: Decodable, Equatable, Sendable {
    public var open: Bool
    public var usb3: Bool
    /// closed, opening, starting, streaming, lost, error
    public var rxState: String
    public var rxError: String
    public var mode: String
    public var watchHz: Double
    public var restarts: Int
    public var decodeDropped: Int
    /// Only in watch mode, once measured
    public var snrDb: Double?
    public var video: Video

    public struct Video: Decodable, Equatable, Sendable {
        public var locked: Bool
        public var lock: Double
        /// "NTSC", "PAL" or empty
        public var std: String
        public var fps: Double
    }

    enum CodingKeys: String, CodingKey {
        case open, usb3, mode, restarts, video
        case rxState = "rx_state", rxError = "rx_error", watchHz = "watch_hz", decodeDropped = "decode_dropped"
        case snrDb = "snr_db"
    }

    public var streaming: Bool { rxState == "streaming" }

    /// A stderr line: the status JSON, or nil for kp_live's log lines.
    public static func parse(_ line: String) -> KpStatus? {
        guard line.hasPrefix("{\"open\"") else { return nil }
        return try? JSONDecoder().decode(KpStatus.self, from: Data(line.utf8))
    }
}

/// kp_live's log lines worth reacting to.
public enum KpLog {
    /// devourer logs "USB adapter 0-1 locked for exclusive access": the bus and port `wsdr_usbmode` needs.
    public static func adapterLocation(_ line: String) -> (bus: Int, port: Int)? {
        guard let r = line.range(of: #"USB adapter (\d+)-(\d+) locked"#, options: .regularExpression) else { return nil }
        let parts = line[r].dropFirst("USB adapter ".count).prefix { $0 != " " }.split(separator: "-")
        guard parts.count == 2, let b = Int(parts[0]), let p = Int(parts[1]) else { return nil }
        return (b, p)
    }

    /// Another program holds the dongle (a second kp_live, the WebUSB page in Chrome)
    public static func adapterInUse(_ line: String) -> Bool { line.contains("USB adapter in use") }
}

/// The eight raceband channels, the usual analog channels for racing and whoops.
public enum Raceband {
    public static let mhz: [Int] = [5658, 5695, 5732, 5769, 5806, 5843, 5880, 5917]

    /// "R8" → 5917, "5917" → 5917
    public static func parse(_ s: String) -> Int? {
        let u = s.uppercased()
        if u.hasPrefix("R"), let n = Int(u.dropFirst()), (1...8).contains(n) { return mhz[n - 1] }
        if let f = Int(s), (5300...6100).contains(f) { return f }
        return nil
    }

    public static func name(_ mhz: Int) -> String {
        if let i = Self.mhz.firstIndex(of: mhz) { return "R\(i + 1)" }
        return "\(mhz) MHz"
    }
}
