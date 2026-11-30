import Foundation

/// The eyepiece bridge protocol, version 4 (`eyepiece-pc/contract/eyepiece-rpc.proto`, spec in
/// `docs/protocol/bridge.md`). Only the bridge-side messages; the RPC ones never appear on a bridge link.
public enum BridgeProtocol {
    public static let version: UInt32 = 4
    public static let defaultPort: UInt16 = 42420
    public static let maxEnvelope = 4 << 20
    public static let panelWidth = 1920
    public static let panelHeight = 1080
}

public enum Codec: UInt32, Sendable { case h264 = 0, hevc = 1 }

public enum PaneFormat: UInt32, Sendable {
    /// Colour left, straight grayscale alpha right (twice the pane width). Luma 16 transparent, 235 opaque.
    case packedAlpha = 1
    case opaque = 2
}

public struct Capabilities: OptionSet, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static let stereo = Capabilities(rawValue: 1)
    public static let paneBGRA = Capabilities(rawValue: 4)
    public static let paneOpaque = Capabilities(rawValue: 8)
    public static let reconfig = Capabilities(rawValue: 32)
    public static let guiAlpha = Capabilities(rawValue: 64)
    public static let paneAlpha = Capabilities(rawValue: 256)
}

public struct Pane: Equatable, Sendable {
    public var x, y, width, height: UInt32
    public var format: PaneFormat
    public init(x: UInt32, y: UInt32, width: UInt32, height: UInt32, format: PaneFormat = .packedAlpha) {
        (self.x, self.y, self.width, self.height, self.format) = (x, y, width, height, format)
    }

    /// The encoded frame size the bridge derives from the pane (bridge.md, Configure).
    public var encodedWidth: Int { Int(width) * (format == .packedAlpha ? 2 : 1) }

    /// The bridge's status-1 checks (bridge.md, Validation), so a bad pane never leaves the Mac.
    public func validationError(panelWidth: Int = BridgeProtocol.panelWidth,
                                panelHeight: Int = BridgeProtocol.panelHeight) -> String? {
        if width == 0 || height == 0 || width % 2 != 0 || height % 2 != 0 { return "pane size must be even and non-zero" }
        if Int(x) + Int(width) > panelWidth || Int(y) + Int(height) > panelHeight { return "pane does not fit the panel" }
        if encodedWidth > 65535 { return "packed pane too wide" }
        return nil
    }
}

public struct Configure: Equatable, Sendable {
    public var codec: Codec
    public var stereo: Bool
    public var pane: Pane?
    public init(codec: Codec, stereo: Bool = false, pane: Pane?) {
        (self.codec, self.stereo, self.pane) = (codec, stereo, pane)
    }
}

public struct BridgeInfo: Equatable, Sendable {
    public var version: UInt32
    public var framebufferWidth, framebufferHeight: UInt32
    public var decoder: UInt32
    public var headtrack: UInt32
    public var flags: Capabilities
    public init(version: UInt32 = BridgeProtocol.version, framebufferWidth: UInt32 = 1920, framebufferHeight: UInt32 = 1080,
                decoder: UInt32 = 2, headtrack: UInt32 = 0, flags: Capabilities) {
        self.version = version
        self.framebufferWidth = framebufferWidth
        self.framebufferHeight = framebufferHeight
        self.decoder = decoder
        self.headtrack = headtrack
        self.flags = flags
    }
}

public struct FrameReport: Equatable, Sendable {
    public var ptsUs, receivedUs, shownUs: UInt64
    public var decodeUs, convertUs, queueDepth, dropped: UInt32
    public init(ptsUs: UInt64, receivedUs: UInt64 = 0, shownUs: UInt64 = 0, decodeUs: UInt32 = 0,
                convertUs: UInt32 = 0, queueDepth: UInt32 = 0, dropped: UInt32 = 0) {
        (self.ptsUs, self.receivedUs, self.shownUs) = (ptsUs, receivedUs, shownUs)
        (self.decodeUs, self.convertUs, self.queueDepth, self.dropped) = (decodeUs, convertUs, queueDepth, dropped)
    }
}

/// Acknowledgement statuses. Configure: 0 ready, 1 invalid, 2 failed (bridge closes), 3 unsupported.
/// Opacity: 0 applied, 1 invalid, 2 unavailable.
public enum AckStatus {
    public static let ok: UInt32 = 0
    public static let invalid: UInt32 = 1
    public static let failed: UInt32 = 2
    public static let unsupported: UInt32 = 3
}

public enum ControlOperation: UInt32, Sendable { case recenter = 1, quit = 2, headtrack = 3 }

public enum BridgeMessage: Equatable, Sendable {
    // PC -> bridge
    case configure(id: UInt32, Configure)
    case video(ptsUs: UInt64, codec: Codec, key: Bool, accessUnit: [UInt8])
    case ping(pcUs: UInt64)
    case control(ControlOperation, enabled: Bool)
    case guiAlpha(id: UInt32, alpha: UInt32)
    case paneAlpha(id: UInt32, alpha: UInt32)
    // bridge -> PC
    case info(BridgeInfo)
    case configureAck(id: UInt32, status: UInt32)
    case guiAlphaAck(id: UInt32, status: UInt32)
    case paneAlphaAck(id: UInt32, status: UInt32)
    case pong(pcUs: UInt64, deviceUs: UInt64)
    case frame(FrameReport)
    case log(String)
    case keyRequest(reason: UInt32)
    /// Head pose; this client ignores it but must not choke on it.
    case pose(yaw: Float, pitch: Float, roll: Float)
}

/// Envelope field numbers (permanent, shared with the RPC protocol).
enum Tag {
    static let id = 1, log = 32, pose = 33, video = 50, ping = 51, control = 52, guiAlpha = 56, pong = 57
    static let frame = 58, info = 59, keyRequest = 60, guiAlphaAck = 62, paneAlpha = 63, paneAlphaAck = 64
    static let configure = 65, configureAck = 66
}
