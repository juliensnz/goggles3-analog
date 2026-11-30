import Foundation

/// tinkerglass's paths and values on the goggles (`tinkerglass/contract/device.json`, firmware.json).
public enum Tinkerglass {
    public static let current = "/vendor/tinkerglass/current"
    public static let tgd = "\(current)/bin/tgd"
    public static let bridge = "\(current)/mods/pcdisplay/bin/pcdisplay_bridge"
    public static let run = "/data/vendor/tinkerglass/run"
    /// core.menu starts `<entry> [args]` from this file as a tap in the menu does (the UI's SELinux domain).
    public static let launchRequest = "\(run)/menu/launch.req"
    public static let bridgeRun = "\(run)/pcdisplay"
    public static let bridgeMod = "pcdisplay"
    /// Firmware 01.00.1600, the one toolya, tinkerglass and the bridge are tested on.
    public static let supportedBuild = "10.00.67.17"
}

/// The part of `tgd status` the setup reads (tinkerglass `host/core/src/tgd.ts`, `TgdStatus`).
public struct TgdStatus: Decodable, Equatable, Sendable {
    public struct Mod: Decodable, Equatable, Sendable { public var id: String; public var version: String? }
    public struct Build: Decodable, Equatable, Sendable { public var current: String? }
    public struct Session: Decodable, Equatable, Sendable { public var running: Bool?; public var health: String? }
    public var installed: Bool?
    public var version: String?
    public var mods: [Mod]?
    public var build: Build?
    public var session: Session?

    /// tgd prints one JSON object; anything around it (warnings) is ignored.
    static func parse(_ text: String) -> TgdStatus? {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}") else { return nil }
        return try? JSONDecoder().decode(TgdStatus.self, from: Data(text[start...end].utf8))
    }
}

public struct SetupCheck: Equatable, Sendable {
    public enum Status: String, Sendable { case ok, warn, fail }
    public var name: String
    public var status: Status
    public var detail: String
    /// What to do about a warning or a failure.
    public var fix: String?
}

public struct SetupReport: Sendable {
    public var checks: [SetupCheck] = []
    public var ready: Bool { !checks.contains { $0.status == .fail } }
    public var text: String {
        checks.map { c in
            let mark = c.status == .ok ? "✓" : c.status == .warn ? "!" : "✗"
            return "\(mark) \(c.name): \(c.detail)" + (c.fix.map { "\n    → \($0)" } ?? "")
        }.joined(separator: "\n")
    }
}

/// Gets the goggles from "plugged in" to "ready for a bridge": adb, root (through `toolya` when ADB is off),
/// tinkerglass running with PC Display. It changes nothing on the goggles; the only action is toolya's enable.
public final class GogglesSetup {
    public struct Options {
        public var adbPath: String?
        public var toolyaPath: String?
        /// Run `toolya adb` when no ADB device shows up. Off: report how to do it instead.
        public var useToolya = true
        public var serial: String?
        /// How long to wait for ADB after toolya's enable (the goggles re-enumerate in ≈ 5 s).
        public var adbWait: TimeInterval = 20
        public init() {}
    }

    let runner: CommandRunner
    let options: Options
    public var log: (String) -> Void = { _ in }
    public private(set) var report = SetupReport()
    public private(set) var adb: ADB?
    public private(set) var status: TgdStatus?
    /// `dji.arhome_service` before the session, to put back if the bridge dies without doing it.
    public private(set) var arhomeBefore: String?

    public init(runner: CommandRunner = ProcessRunner(), options: Options = Options()) {
        self.runner = runner
        self.options = options
    }

    private func add(_ name: String, _ status: SetupCheck.Status, _ detail: String, fix: String? = nil) {
        report.checks.append(SetupCheck(name: name, status: status, detail: detail, fix: fix))
        log("\(status == .ok ? "✓" : status == .warn ? "!" : "✗") \(name): \(detail)")
    }

    /// Runs every check in order and stops at the first failure. `report.ready` says whether a bridge can start.
    @discardableResult
    public func prepare() -> SetupReport {
        report = SetupReport()
        guard let adbPath = options.adbPath ?? ToolLocator.find("adb") else {
            add("adb", .fail, "not found", fix: "brew install android-platform-tools")
            return report
        }
        add("adb", .ok, adbPath)
        probeUSB()
        guard let adb = connectADB(path: adbPath), checkRoot(adb), checkTinkerglass(adb) else { return report }
        self.adb = adb
        arhomeBefore = (try? adb.shell("getprop dji.arhome_service"))?.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if let pid = try? adb.shell(bridgePids), pid.ok, !pid.stdout.trimmingCharacters(in: .whitespaces).isEmpty {
            add("bridge", .warn, "already running (pid \(pid.stdout.trimmingCharacters(in: .whitespacesAndNewlines)))",
                fix: "a menu-started bridge hands over to the launch request; else press Back on the goggles")
        }
        return report
    }

    /// Informational: a missing DJI device is reported, but adb has the last word.
    private func probeUSB() {
        guard let devices = try? USBProbe.djiDevices(runner: runner) else {
            add("usb", .warn, "ioreg failed")
            return
        }
        if devices.isEmpty {
            add("usb", .warn, "no DJI device (VID 2CA3) on USB",
                fix: "plug the goggles into the Mac with a data USB-C cable and power them on")
        } else {
            add("usb", .ok, devices.map { d in
                "\(d.name) \(String(format: "%04X:%04X", d.vendorID, d.productID))" + (d.bcdDevice.map { " bcd \(String(format: "%04X", $0))" } ?? "")
            }.joined(separator: ", "))
        }
    }

    private func connectADB(path: String) -> ADB? {
        var adb = ADB(path: path, serial: options.serial, runner: runner)
        func readyDevices() -> [ADBDevice] {
            let all = (try? adb.devices()) ?? []
            return all.filter { $0.ready && !$0.serial.hasPrefix("emulator-") && (options.serial == nil || $0.serial == options.serial) }
        }
        var ready = readyDevices()
        if ready.isEmpty {
            let toolya = options.toolyaPath ?? ToolLocator.find("toolya")
            guard options.useToolya, let toolya else {
                add("adb device", .fail, "none", fix: "enable ADB: toolya.dev in Chrome → Enable ADB (or install the toolya CLI). "
                    + "With tinkerglass booting with the goggles, ADB comes up by itself.")
                return nil
            }
            log("no ADB device: running toolya's enable (re-run after every power cycle)")
            // --no-telemetry: toolya otherwise posts a beacon to toolya.dev after rooting.
            let r: CommandResult
            do { r = try runner.run(toolya, ["adb", "--yes", "--no-telemetry"], timeout: 60) } catch {
                add("adb device", .fail, "toolya: \(error)", fix: "check the cable, power-cycle the goggles, retry; or use toolya.dev")
                return nil
            }
            guard r.ok else {
                // toolya's last line is its error ("toolya adb: …"); the lines before are the ToS warning.
                let why = r.output.split(separator: "\n").last.map(String.init) ?? "exit \(r.status)"
                add("adb device", .fail, why, fix: "check the cable, power-cycle the goggles, retry; or use toolya.dev")
                return nil
            }
            log("toolya: \(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines))")
            var waited: TimeInterval = 0
            while ready.isEmpty && waited < options.adbWait {
                runner.pause(1)
                waited += 1
                ready = readyDevices()
            }
        }
        guard !ready.isEmpty else {
            let states = ((try? adb.devices()) ?? []).map { "\($0.serial) \($0.state)" }.joined(separator: ", ")
            add("adb device", .fail, states.isEmpty ? "none after enable" : states,
                fix: "unplug/replug the goggles; `adb kill-server` if a device stays offline")
            return nil
        }
        guard ready.count == 1 else {
            add("adb device", .fail, "several: \(ready.map(\.serial).joined(separator: ", "))", fix: "pass --serial")
            return nil
        }
        adb.serial = ready[0].serial
        add("adb device", .ok, ready[0].model ?? "connected")
        return adb
    }

    private func checkRoot(_ adb: ADB) -> Bool {
        let uid = (try? adb.shell("id -u"))?.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard uid == "0" else {
            add("root", .fail, "adb shell runs as uid \(uid ?? "?")", fix: "the goggles' adbd should be root: wrong device?")
            return false
        }
        add("root", .ok, "uid 0")
        return true
    }

    private func checkTinkerglass(_ adb: ADB) -> Bool {
        // The firmware first, from DJI's own property: it decides whether installing tinkerglass makes sense.
        let build = (try? adb.shell("getprop ro.dji.build.version"))?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if build == Tinkerglass.supportedBuild {
            add("firmware", .ok, "\(build) (01.00.1600)")
        } else {
            add("firmware", .warn, build.isEmpty ? "unknown" : build,
                fix: "tinkerglass and the bridge are tested on \(Tinkerglass.supportedBuild) (01.00.1600) only: "
                    + "they warn on other builds and offer no boot start; never update past 01.00.1600")
        }
        let r = try? adb.shell("\(Tinkerglass.tgd) status 2>&1", timeout: 15)
        guard let r, let status = TgdStatus.parse(r.stdout), status.installed != false else {
            add("tinkerglass", .fail, "not installed",
                fix: "install tinkerglass with its web app (github.com/tinkerglass-org/tinkerglass), PC Display included")
            return false
        }
        self.status = status
        guard status.session?.running == true else {
            add("tinkerglass", .fail, "\(status.version ?? "installed"), mods not running",
                fix: "start the mods (tinkerglass web app → Start, or `tg start`)")
            return false
        }
        add("tinkerglass", .ok, "\(status.version ?? "?"), mods running")
        guard let mod = status.mods?.first(where: { $0.id == Tinkerglass.bridgeMod }) else {
            add("PC Display", .fail, "mod not installed", fix: "add PC Display in the tinkerglass web app")
            return false
        }
        guard (try? adb.shell("test -x \(Tinkerglass.bridge)"))?.ok == true else {
            add("PC Display", .fail, "no bridge binary at \(Tinkerglass.bridge)", fix: "reinstall PC Display")
            return false
        }
        add("PC Display", .ok, mod.version ?? "installed")
        return true
    }
}
