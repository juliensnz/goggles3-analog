import Foundation
import Testing
@testable import BridgeKit

/// Answers commands from a script (first matching rule wins, rules can change as the "goggles" change state)
/// and records every call. Pauses are instant.
final class ScriptedRunner: CommandRunner, @unchecked Sendable {
    struct Rule {
        var match: (String, [String]) -> Bool
        var answer: () -> CommandResult
    }
    var rules = [Rule]()
    private(set) var calls = [String]()

    func on(_ needle: String, _ answer: @escaping @autoclosure () -> CommandResult) {
        rules.append(Rule(match: { exe, args in ([exe] + args).joined(separator: " ").contains(needle) }, answer: answer))
    }

    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) throws -> CommandResult {
        let line = ([executable] + arguments).joined(separator: " ")
        calls.append(line)
        guard let rule = rules.first(where: { $0.match(executable, arguments) }) else {
            return CommandResult(status: 127, stderr: "unscripted: \(line)")
        }
        return rule.answer()
    }

    /// Like `on`, but checked before every earlier rule.
    func first(_ needle: String, _ answer: @escaping @autoclosure () -> CommandResult) {
        rules.insert(Rule(match: { exe, args in ([exe] + args).joined(separator: " ").contains(needle) }, answer: answer), at: 0)
    }

    func pause(_ seconds: TimeInterval) {}

    func called(_ needle: String) -> Bool { calls.contains { $0.contains(needle) } }
}

private let ioreg = """
+-o Root  <class IORegistryEntry, id 0x100000100, retain 23>
  +-o AppleT8132USBXHCI@00000000  <class AppleT8132USBXHCI, id 0x1000003a1>
  | +-o DJI Goggles 3@01100000  <class IOUSBHostDevice, id 0x100045ab2>
  |   {
  |     "idProduct" = 32
  |     "bcdDevice" = 1024
  |     "USB Product Name" = "DJI Goggles 3"
  |     "idVendor" = 11427
  |   }
  | +-o Keyboard@02100000  <class IOUSBHostDevice, id 0x1000004b1>
  |   {
  |     "idProduct" = 591
  |     "idVendor" = 1452
  |   }
"""

private let tgdStatus = """
{"ok":true,"tgd":"1.4.0","installed":true,"version":"0.9.2","mods":[{"id":"core.display","version":"0.9.2","kind":"core"},\
{"id":"pcdisplay","version":"0.5.0","kind":"mod"}],"other_versions":[],"build":{"current":"10.00.67.17","installed":"10.00.67.17"},\
"session":{"running":true,"info":null,"health":"ok"},"stock_ui":"stopped"}
"""

/// A rooted Goggles 3 with tinkerglass running.
private func goggles() -> ScriptedRunner {
    let r = ScriptedRunner()
    r.on("ioreg", CommandResult(stdout: ioreg))
    r.on("devices -l", CommandResult(stdout: "List of devices attached\nZV902ABC device usb:1-1 product:zv902 model:E3T transport_id:3\n\n"))
    r.on("shell id -u", CommandResult(stdout: "0\n"))
    r.on("getprop ro.dji.build.version", CommandResult(stdout: "10.00.67.17\n"))
    r.on("tgd status", CommandResult(stdout: tgdStatus))
    r.on("test -x", CommandResult())
    r.on("getprop dji.arhome_service", CommandResult(stdout: "1\n"))
    r.on("pgrep pcdisplay_brid", CommandResult(status: 1))
    return r
}

private func options(toolya: String? = nil, useToolya: Bool = true) -> GogglesSetup.Options {
    var o = GogglesSetup.Options()
    o.adbPath = "/opt/homebrew/bin/adb"
    o.toolyaPath = toolya
    o.useToolya = useToolya
    return o
}

@Suite struct SetupTests {
    @Test func parsesAdbAndIoreg() {
        let devices = ADB.parseDevices("""
        List of devices attached
        * daemon started successfully
        ZV902ABC\tdevice usb:1-1 product:zv902 model:E3T transport_id:3
        XYZ unauthorized usb:2-1 transport_id:4
        ABC no permissions (missing udev rules? user is in the plugdev group); see [http://developer.android.com/tools/device.html]
        """)
        #expect(devices.map(\.state) == ["device", "unauthorized", "no permissions"])
        #expect(devices[0].model == "E3T" && devices[0].ready)
        let usb = USBProbe.parse(ioreg)
        #expect(usb.count == 2)
        #expect(usb[0] == USBDevice(vendorID: 0x2CA3, productID: 0x20, bcdDevice: 0x400, name: "DJI Goggles 3"))
    }

    @Test func readyGogglesPassEveryCheckWithoutToolya() {
        let runner = goggles()
        let setup = GogglesSetup(runner: runner, options: options(toolya: "/usr/local/bin/toolya"))
        let report = setup.prepare()
        #expect(report.ready, "\(report.text)")
        #expect(report.checks.map(\.name) == ["adb", "usb", "adb device", "root", "firmware", "tinkerglass", "PC Display"])
        #expect(!runner.called("toolya"))
        #expect(setup.adb?.serial == "ZV902ABC")
        #expect(setup.arhomeBefore == "1")
        #expect(runner.calls.allSatisfy { !$0.contains(" shell ") || $0.contains("-s ZV902ABC shell") })
    }

    @Test func toolyaEnablesAdbWhenItIsOff() {
        let runner = goggles()
        var enabled = false
        runner.rules.insert(ScriptedRunner.Rule(match: { _, a in a == ["devices", "-l"] && !enabled },
                                                answer: { CommandResult(stdout: "List of devices attached\n") }), at: 0)
        runner.rules.insert(ScriptedRunner.Rule(match: { e, _ in e.hasSuffix("toolya") },
                                                answer: { enabled = true; return CommandResult(stdout: "adb enable sent — wait ~5s\n") }), at: 0)
        let report = GogglesSetup(runner: runner, options: options(toolya: "/x/toolya")).prepare()
        #expect(report.ready, "\(report.text)")
        #expect(runner.called("/x/toolya adb --yes --no-telemetry"))
    }

    @Test func withoutToolyaItSaysHowToEnableAdb() {
        let runner = goggles()
        runner.rules.insert(ScriptedRunner.Rule(match: { _, a in a == ["devices", "-l"] },
                                                answer: { CommandResult(stdout: "List of devices attached\n") }), at: 0)
        let report = GogglesSetup(runner: runner, options: options(useToolya: false)).prepare()
        #expect(!report.ready)
        let last = report.checks.last
        #expect(last?.name == "adb device" && last?.fix?.contains("toolya.dev") == true)
    }

    @Test func stoppedModsAndOtherFirmwareAreReported() {
        let runner = goggles()
        let stopped = tgdStatus.replacingOccurrences(of: "\"running\":true", with: "\"running\":false")
        runner.first("getprop ro.dji.build.version", CommandResult(stdout: "10.00.42.40\n"))
        runner.rules.insert(ScriptedRunner.Rule(match: { _, a in a.joined(separator: " ").contains("tgd status") },
                                                answer: { CommandResult(stdout: "warning: x\n" + stopped) }), at: 0)
        let report = GogglesSetup(runner: runner, options: options()).prepare()
        #expect(!report.ready)
        #expect(report.checks.first { $0.name == "firmware" }?.status == .warn)
        #expect(report.checks.last?.fix?.contains("start the mods") == true)
    }

    @Test func noTinkerglassStopsBeforeTheBridge() {
        let runner = goggles()
        runner.rules.insert(ScriptedRunner.Rule(match: { _, a in a.joined(separator: " ").contains("tgd status") },
                                                answer: { CommandResult(status: 127, stdout: "sh: tgd: not found") }), at: 0)
        let report = GogglesSetup(runner: runner, options: options()).prepare()
        #expect(report.checks.last?.name == "tinkerglass" && !report.ready)
        #expect(!runner.called("test -x"))
    }
}

@Suite struct LauncherTests {
    private func launcher(_ runner: ScriptedRunner) -> BridgeLauncher {
        BridgeLauncher(adb: ADB(path: "/adb", serial: "ZV902ABC", runner: runner), runner: runner, arhomeBefore: "1")
    }

    @Test func launchWritesTheMenuRequestThenForwards() throws {
        let runner = goggles()
        runner.first("TAKEN", CommandResult(stdout: "TAKEN\nPID=4242\nREADY\n"))
        runner.on("rm -f", CommandResult())
        runner.on("printf", CommandResult())
        runner.on("forward tcp:42420 tcp:42420", CommandResult())
        try launcher(runner).launch()
        #expect(runner.called("printf '%s\\n' 'pcdisplay -1 -H -p 42420' > /data/vendor/tinkerglass/run/menu/launch.req.tmp"
                              + " && mv /data/vendor/tinkerglass/run/menu/launch.req.tmp /data/vendor/tinkerglass/run/menu/launch.req"))
        let order = ["rm -f /data/vendor/tinkerglass/run/pcdisplay/ready", "printf", "TAKEN", "forward tcp:42420"]
        let idx = order.map { o in runner.calls.firstIndex { $0.contains(o) } ?? -1 }
        #expect(idx == idx.sorted() && !idx.contains(-1))
        // Never anything outside tinkerglass's run dir.
        #expect(!runner.calls.contains { $0.contains("/system") || $0.contains("mount") })
    }

    @Test func anUnreadRequestIsRemovedAndExplained() {
        let runner = goggles()
        runner.first("TAKEN", CommandResult(stdout: "PID=\n"))
        runner.on("rm -f", CommandResult())
        runner.on("printf", CommandResult())
        #expect(throws: LaunchError.requestNotTaken) { try launcher(runner).launch() }
        #expect(runner.called("rm -f /data/vendor/tinkerglass/run/menu/launch.req"))
        #expect(!runner.called("forward"))
    }

    @Test func aBridgeThatDiesShowsItsLog() {
        let runner = goggles()
        runner.first("TAKEN", CommandResult(stdout: "TAKEN\nPID=\n"))
        runner.on("rm -f", CommandResult())
        runner.on("printf", CommandResult())
        runner.on("tail -n 20", CommandResult(stdout: "hwdec: cannot open decoder\n"))
        #expect(throws: LaunchError.bridgeNotStarted(log: "hwdec: cannot open decoder")) { try launcher(runner).launch() }
    }

    @Test func stopRemovesTheForwardKillsALeftoverBridgeAndRestoresArhome() {
        let runner = goggles()
        runner.rules.removeAll { $0.match("/adb", ["-s", "ZV902ABC", "shell", "pgrep pcdisplay_brid"]) }
        runner.on("pgrep pcdisplay_brid", CommandResult(stdout: "4242\n"))
        runner.rules.insert(ScriptedRunner.Rule(match: { _, a in a.last == "getprop dji.arhome_service" },
                                                answer: { CommandResult(stdout: "0\n") }), at: 0)
        launcher(runner).stop()
        #expect(runner.called("forward --remove tcp:42420"))
        #expect(runner.called("kill $(pgrep pcdisplay_brid)"))
        #expect(runner.called("setprop dji.arhome_service 1"))
    }

    @Test func cleanStopTouchesNothing() {
        let runner = goggles()
        runner.on("forward --remove", CommandResult())
        launcher(runner).stop()
        #expect(!runner.called("kill"))
        #expect(!runner.called("setprop"))
    }
}
