import BridgeKit
import Foundation

let usage = """
goggles3-analog: an analog FPV feed in rooted DJI Goggles 3 (T3U Plus + kp_live → tinkerglass PC Display bridge)

  doctor [--serial S] [--adb PATH] [--toolya PATH] [--no-toolya]
        Checks the goggles over USB: adb, root (runs `toolya adb` when ADB is off), firmware, tinkerglass, PC Display.
  fake-bridge [--port 42420] [--out DIR]
        Stand-in for the goggles: speaks the bridge side, decodes the video, writes a PNG of it every second.
\(AnalogCommand.usage)
"""

setlinebuf(stdout)
var args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { print(usage); exit(0) }
args.removeFirst()

func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

func setupOptions() -> GogglesSetup.Options {
    var o = GogglesSetup.Options()
    o.serial = option("--serial")
    o.adbPath = option("--adb")
    o.toolyaPath = option("--toolya")
    o.useToolya = !args.contains("--no-toolya")
    return o
}

switch command {
case "doctor":
    let setup = GogglesSetup(options: setupOptions())
    setup.log = { print($0) }
    let report = setup.prepare()
    print(report.ready ? "\nready for a bridge" : "\nnot ready:\n" + report.text)
    exit(report.ready ? 0 : 1)
case "fake-bridge":
    let out = URL(fileURLWithPath: option("--out") ?? "fake-goggles", isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let port = UInt16(option("--port") ?? "") ?? BridgeProtocol.defaultPort
        let bridge = try FakeBridge(port: port, outDir: out)
        bridge.log = { print($0) }
        try bridge.start()
        print("fake bridge on 127.0.0.1:\(port), snapshots in \(out.path)")
        dispatchMain()
    } catch {
        FileHandle.standardError.write(Data("fake-bridge: \(error)\n".utf8))
        exit(1)
    }
case "analog":
    AnalogCommand.run(args, setup: setupOptions)
default:
    print(usage)
    exit(2)
}
