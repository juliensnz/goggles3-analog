import Foundation
import Testing
@testable import BridgeKit

/// The client against the fake bridge over real TCP on loopback.
@Suite(.serialized) struct SessionTests {
    private static func port() -> UInt16 { UInt16.random(in: 43000...48000) }

    @Test func videoIsNeverSentBeforeConfigureIsAcknowledged() async throws {
        let port = Self.port()
        let bridge = try FakeBridge(port: port)
        try bridge.start()
        defer { bridge.stop() }
        try await Task.sleep(for: .milliseconds(100))
        let client = BridgeClient(host: "127.0.0.1", port: port)
        _ = try await client.connect()
        #expect(!client.sendVideo(AccessUnit(bytes: [0, 0, 0, 1, 0x65], key: true)))
        client.quit()
    }

    @Test func badPanesAreRefusedBeforeTheyLeaveTheMac() async throws {
        let port = Self.port()
        let bridge = try FakeBridge(port: port)
        bridge.flags = [.paneOpaque]                        // a bridge without packed-alpha panes
        try bridge.start()
        defer { bridge.stop() }
        try await Task.sleep(for: .milliseconds(100))
        let client = BridgeClient(host: "127.0.0.1", port: port)
        _ = try await client.connect()
        await #expect(throws: BridgeClientError.missingCapability("pane packedAlpha")) {
            try await client.configure(Configure(codec: .h264, pane: Pane(x: 0, y: 0, width: 64, height: 64)))
        }
        await #expect(throws: BridgeClientError.self) {
            try await client.configure(Configure(codec: .h264, pane: Pane(x: 0, y: 0, width: 63, height: 64, format: .opaque)))
        }
        // The fake answers 3 to HEVC, like a bridge in a state that can't take it.
        await #expect(throws: BridgeClientError.rejected("Configure", status: 3)) {
            try await client.configure(Configure(codec: .hevc, pane: Pane(x: 0, y: 0, width: 64, height: 64, format: .opaque)))
        }
        client.quit()
    }

    @Test func guiOpacityNeedsTheCapability() async throws {
        let port = Self.port()
        let bridge = try FakeBridge(port: port)
        bridge.flags = [.paneBGRA]                          // a menu-started bridge has no GUI alpha for us
        try bridge.start()
        defer { bridge.stop() }
        try await Task.sleep(for: .milliseconds(100))
        let client = BridgeClient(host: "127.0.0.1", port: port)
        _ = try await client.connect()
        await #expect(throws: BridgeClientError.missingCapability("GUI alpha")) { try await client.setGuiAlpha(255) }
        client.quit()
    }

    @Test func connectTimesOutWithoutABridge() async throws {
        let client = BridgeClient(host: "127.0.0.1", port: Self.port())
        await #expect(throws: (any Error).self) { _ = try await client.connect(timeout: 0.5) }
    }
}
