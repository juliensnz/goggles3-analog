import Foundation

/// The bridge's pid(s), by process name. Not `pidof pcdisplay_bridge`: Linux keeps 15 characters of a name
/// ("pcdisplay_bridg"), so it never matches; and the goggles' pgrep didn't match `-f "[p]cdisplay_bridge"`.
/// Matching the name (not `-f`) also keeps the shell running this command out.
let bridgePids = "pgrep pcdisplay_brid"

public enum LaunchError: Error, Equatable, CustomStringConvertible {
    case requestNotTaken
    case bridgeNotStarted(log: String)
    case forwardFailed(String)

    public var description: String {
        switch self {
        case .requestNotTaken: return "core.menu did not take the launch request: are the tinkerglass mods running?"
        case .bridgeNotStarted(let log): return "the bridge did not start. bridge.log:\n\(log)"
        case .forwardFailed(let s): return "adb forward failed: \(s)"
        }
    }
}

/// Starts `pcdisplay_bridge` for a PC session the way eyepiece-pc does (core.menu's launch request), with TCP on so
/// `adb forward` reaches it, and cleans up after. Writes only tinkerglass's run directory.
///
/// Bridge arguments (after the menu entry's own `-b`, Back ends it):
/// - `-1`: one client, exits with it. Needed for GFX1 panes.
/// - `-H`: no head tracking, so the bridge never asks for the MCU attitude stream: a video feed doesn't need it.
/// - `-p PORT`: listen on 127.0.0.1:PORT on the goggles (the bridge is USB-bulk only without it).
public final class BridgeLauncher {
    public let adb: ADB
    public let port: UInt16
    let runner: CommandRunner
    let arhomeBefore: String?
    public var log: (String) -> Void = { _ in }
    /// How long core.menu and the bridge get to start (seconds). On the goggles the request is taken at once but the
    /// bridge can come up more than 8 s later.
    public var startTimeout: TimeInterval = 25

    public init(adb: ADB, runner: CommandRunner, port: UInt16 = BridgeProtocol.defaultPort, arhomeBefore: String? = nil) {
        self.adb = adb
        self.runner = runner
        self.port = port
        self.arhomeBefore = arhomeBefore
    }

    public var requestLine: String { "\(Tinkerglass.bridgeMod) -1 -H -p \(port)" }

    /// Launches the bridge and forwards the port. Connect within 20 s: a `-1` bridge with no client quits then.
    public func launch() throws {
        let ready = "\(Tinkerglass.bridgeRun)/ready"
        _ = try adb.shell("rm -f \(ready)")   // the bridge's own marker; a stale one would lie
        // Written next to it, then renamed: core.menu polls every 100 ms and silently drops a request it finds empty,
        // which a plain `> launch.req` (create, then write) sometimes is. Same directory, so the rename is atomic.
        let tmp = Tinkerglass.launchRequest + ".tmp"
        let write = try adb.shell("printf '%s\\n' \(shellQuote(requestLine)) > \(tmp) && mv \(tmp) \(Tinkerglass.launchRequest)")
        guard write.ok else { throw LaunchError.forwardFailed("cannot write the launch request: \(write.output)") }
        log("launch request: \(requestLine)")

        var waited: TimeInterval = 0, taken = false, pid = "", isReady = false
        while waited < startTimeout {
            runner.pause(0.5)
            waited += 0.5
            let probe = try adb.shell("test -e \(Tinkerglass.launchRequest) || echo TAKEN; "
                                      + "echo PID=$(\(bridgePids)); test -e \(ready) && echo READY")
            taken = taken || probe.stdout.contains("TAKEN")
            pid = probe.stdout.split(separator: "\n").first { $0.hasPrefix("PID=") }.map { String($0.dropFirst(4)) } ?? ""
            isReady = probe.stdout.contains("READY")
            if waited.truncatingRemainder(dividingBy: 2) == 0 {
                log("  \(Int(waited)) s: request \(taken ? "taken" : "waiting"), pid \(pid.isEmpty ? "-" : pid)\(isReady ? ", ready" : "")")
            }
            // The bridge's own marker (a stale one was removed above) is the signal; the pid is for the log.
            if taken && isReady { break }
        }
        guard taken else {
            _ = try? adb.shell("rm -f \(Tinkerglass.launchRequest)")   // nobody will read it; don't let it fire later
            throw LaunchError.requestNotTaken
        }
        guard isReady || !pid.isEmpty else {
            let tail = (try? adb.shell("tail -n 20 \(Tinkerglass.bridgeRun)/bridge.log"))?.output ?? ""
            throw LaunchError.bridgeNotStarted(log: tail)
        }
        log("bridge " + (isReady ? "ready" : "running (no ready marker yet, trying anyway)") + (pid.isEmpty ? "" : ", pid \(pid)"))
        let fwd = try adb.forward(local: port, remote: port)
        guard fwd.ok else { throw LaunchError.forwardFailed(fwd.output) }
        log("forward tcp:\(port) → goggles tcp:\(port)")
    }

    /// After the session: drop the forward, make sure the bridge is gone, put `dji_arhome` back if it wasn't.
    public func stop() {
        _ = try? adb.removeForward(local: port)
        var waited: TimeInterval = 0
        func running() -> Bool {
            let r = try? adb.shell(bridgePids)
            return r?.ok == true && !(r?.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
        while running() && waited < 3 {
            runner.pause(0.5)
            waited += 0.5
        }
        if running() {
            log("bridge still running after the session: stopping it (SIGTERM, it cleans up)")
            _ = try? adb.shell("kill $(\(bridgePids))")
        }
        // The bridge stops dji_arhome while it holds GFX1 and restores it on exit; if it was killed first, do it.
        if arhomeBefore == "1" {
            let now = (try? adb.shell("getprop dji.arhome_service"))?.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if now != "1" {
                log("dji.arhome_service is \(now ?? "?"), was 1: restoring")
                _ = try? adb.shell("setprop dji.arhome_service 1")
            }
        }
    }
}
