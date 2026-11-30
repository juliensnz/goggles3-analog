import Foundation

public struct ADBDevice: Equatable, Sendable {
    public var serial: String
    /// "device", "unauthorized", "offline", "no permissions"…
    public var state: String
    public var model: String?
    public var ready: Bool { state == "device" }
}

/// `adb`, one device. Every goggles command goes through `shell`; nothing here writes outside tinkerglass's run dir.
public struct ADB {
    public let path: String
    public var serial: String?
    let runner: CommandRunner

    public init(path: String, serial: String? = nil, runner: CommandRunner) {
        self.path = path
        self.serial = serial
        self.runner = runner
    }

    private var target: [String] { serial.map { ["-s", $0] } ?? [] }

    public func devices() throws -> [ADBDevice] {
        try Self.parseDevices(runner.run(path, ["devices", "-l"], timeout: 10).stdout)
    }

    /// One command on the goggles. adb ≥ 1.0.40 returns the remote exit status.
    public func shell(_ command: String, timeout: TimeInterval = 10) throws -> CommandResult {
        try runner.run(path, target + ["shell", command], timeout: timeout)
    }

    public func forward(local: UInt16, remote: UInt16) throws -> CommandResult {
        try runner.run(path, target + ["forward", "tcp:\(local)", "tcp:\(remote)"], timeout: 10)
    }

    public func removeForward(local: UInt16) throws -> CommandResult {
        try runner.run(path, target + ["forward", "--remove", "tcp:\(local)"], timeout: 10)
    }

    /// `adb devices -l`: "List of devices attached", then `<serial> <state> key:value…` per line.
    static func parseDevices(_ text: String) -> [ADBDevice] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let s = line.trimmingCharacters(in: .whitespaces)
            guard !s.isEmpty, !s.hasPrefix("List of devices"), !s.hasPrefix("*") else { return nil }
            let parts = s.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard parts.count >= 2 else { return nil }
            // "no permissions (…)" is two words; key:value pairs follow the state.
            let state = parts[1] == "no" && parts.count > 2 ? "no permissions" : parts[1]
            let model = parts.first { $0.hasPrefix("model:") }.map { String($0.dropFirst(6)) }
            return ADBDevice(serial: parts[0], state: state, model: model)
        }
    }
}

/// Single-quotes a string for the goggles' `sh`.
func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

/// A DJI USB device seen by macOS (`ioreg`), before any ADB.
public struct USBDevice: Equatable, Sendable {
    public var vendorID: Int
    public var productID: Int
    public var bcdDevice: Int?
    public var name: String
    public static let djiVendor = 0x2CA3
}

public enum USBProbe {
    /// DJI devices on the Mac's USB bus.
    public static func djiDevices(runner: CommandRunner) throws -> [USBDevice] {
        let r = try runner.run("/usr/sbin/ioreg", ["-p", "IOUSB", "-l", "-w0"], timeout: 10)
        return parse(r.stdout).filter { $0.vendorID == USBDevice.djiVendor }
    }

    /// `ioreg -p IOUSB -l -w0`: a `+-o Name@…` line per device, then `"key" = value` lines.
    static func parse(_ text: String) -> [USBDevice] {
        var out = [USBDevice]()
        var name: String?
        var fields = [String: String]()
        func flush() {
            if let name, let v = fields["idVendor"].flatMap(Int.init), let p = fields["idProduct"].flatMap(Int.init) {
                out.append(USBDevice(vendorID: v, productID: p, bcdDevice: fields["bcdDevice"].flatMap(Int.init),
                                     name: fields["USB Product Name"]?.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) ?? name))
            }
            fields = [:]
        }
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: CharacterSet(charactersIn: " |"))
            if let r = line.range(of: "+-o ") {
                flush()
                let rest = line[r.upperBound...]
                name = String(rest.prefix { $0 != "@" && $0 != "<" }).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("\""), let eq = line.range(of: "\" = ") {
                fields[String(line[line.index(after: line.startIndex)..<eq.lowerBound])] = String(line[eq.upperBound...])
            }
        }
        flush()
        return out
    }
}
