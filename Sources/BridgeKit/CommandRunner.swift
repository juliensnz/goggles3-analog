import Foundation

public struct CommandResult: Equatable, Sendable {
    public var status: Int32
    public var stdout: String
    public var stderr: String
    public init(status: Int32 = 0, stdout: String = "", stderr: String = "") {
        (self.status, self.stdout, self.stderr) = (status, stdout, stderr)
    }
    public var ok: Bool { status == 0 }
    /// stdout and stderr, trimmed: for messages.
    public var output: String { (stdout + stderr).trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// Runs external tools (adb, toolya, ioreg). Faked in tests, so the setup logic runs without goggles.
public protocol CommandRunner {
    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) throws -> CommandResult
    /// Waits between polls (instant in tests).
    func pause(_ seconds: TimeInterval)
}

public enum CommandError: Error, Equatable {
    case notFound(String)
    case timedOut(String)
}

/// The real runner: `Process`, with a timeout that terminates the child.
public struct ProcessRunner: CommandRunner {
    public init() {}

    public func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) throws -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { throw CommandError.notFound(executable) }
        // Read both pipes while the child runs, or a chatty child blocks on a full pipe.
        let group = DispatchGroup()
        var outData = Data(), errData = Data()
        group.enter()
        DispatchQueue.global().async { outData = out.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        group.enter()
        DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = done.wait(timeout: .now() + 2)
            throw CommandError.timedOut(([executable] + arguments).joined(separator: " "))
        }
        group.wait()
        return CommandResult(status: process.terminationStatus, stdout: String(decoding: outData, as: UTF8.self),
                             stderr: String(decoding: errData, as: UTF8.self))
    }

    public func pause(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }
}

/// Finds a tool the way a shell would, plus the places Homebrew and the Android SDK put it
/// (a Mac app launched from Finder has a bare PATH).
public enum ToolLocator {
    public static func find(_ name: String, extraDirs: [String] = [],
                            environment: [String: String] = ProcessInfo.processInfo.environment,
                            exists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> String? {
        let home = environment["HOME"] ?? NSHomeDirectory()
        let path = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let dirs = extraDirs + path + ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/Library/Android/sdk/platform-tools",
                                       "\(home)/.cargo/bin", "\(home)/bin"]
        return dirs.lazy.map { "\($0)/\(name)" }.first(where: exists)
    }
}
