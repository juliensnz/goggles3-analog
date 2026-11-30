import Testing
@testable import BridgeKit

private func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }
private func bytes(_ h: String) -> [UInt8] {
    var out = [UInt8]()
    var i = h.startIndex
    while i < h.endIndex {
        let j = h.index(i, offsetBy: 2)
        out.append(UInt8(h[i..<j], radix: 16)!)
        i = j
    }
    return out
}

/// Expected bytes are tinkerglass's `mods/pcdisplay/test/wire.test.ts` vectors, which come from Google's protobuf
/// encoder run on eyepiece-rpc.proto.
@Suite struct WireTests {
    @Test func outgoingRecordsMatchGoogleEncoder() {
        #expect(hex(BridgeMessage.configure(id: 7, Configure(codec: .hevc, pane: nil)).record()) == "000000080a01378a04020801")
        #expect(hex(BridgeMessage.ping(pcUs: 300).record()) == "000000069a030308ac02")
        #expect(hex(BridgeMessage.control(.headtrack, enabled: true).record()) == "00000007a2030408031001")
        #expect(hex(BridgeMessage.video(ptsUs: 5, codec: .h264, key: true, accessUnit: [1, 2, 3]).record())
                == "0000000c920309080518012203010203")
    }

    @Test func incomingMessagesDecode() throws {
        let info = try BridgeMessage.decode(bytes("da030c080410800f18b80820023024")[...])
        #expect(info == .info(BridgeInfo(version: 4, framebufferWidth: 1920, framebufferHeight: 1080, decoder: 2,
                                         headtrack: 0, flags: Capabilities(rawValue: 36))))
        #expect(try BridgeMessage.decode(bytes("0a01319204021003")[...]) == .configureAck(id: 1, status: 3))
        #expect(try BridgeMessage.decode(bytes("8a020b0d0000c03f206328013003")[...]) == .pose(yaw: 1.5, pitch: 0, roll: 0))
        #expect(throws: BridgeCodingError.noMessage) { try BridgeMessage.decode([][...]) }
    }

    @Test func everyMessageRoundTrips() throws {
        let pane = Pane(x: 680, y: 48, width: 560, height: 128, format: .packedAlpha)
        let all: [BridgeMessage] = [
            .configure(id: 0, Configure(codec: .h264, pane: pane)),
            .configure(id: 4_294_967_295, Configure(codec: .hevc, stereo: true, pane: nil)),
            .video(ptsUs: 123_456_789, codec: .h264, key: false, accessUnit: [0, 0, 0, 1, 0x65]),
            .ping(pcUs: 1), .control(.quit, enabled: false), .guiAlpha(id: 3, alpha: 128), .paneAlpha(id: 9, alpha: 200),
            .info(BridgeInfo(flags: [.paneBGRA, .paneAlpha])), .configureAck(id: 2, status: 0),
            .guiAlphaAck(id: 3, status: 2), .paneAlphaAck(id: 9, status: 1), .pong(pcUs: 10, deviceUs: 99),
            .frame(FrameReport(ptsUs: 5, receivedUs: 6, shownUs: 7, decodeUs: 8, convertUs: 9, queueDepth: 1, dropped: 2)),
            .log("decode queue overflow"), .keyRequest(reason: 1), .pose(yaw: -2.5, pitch: 1, roll: 0.25),
        ]
        for m in all {
            #expect(try BridgeMessage.decode(m.envelope()[...]) == m)
        }
    }

    @Test func idsMustBeCanonical() throws {
        for bad in ["", "01", "4294967296", "1a", "-1"] {
            #expect(throws: BridgeCodingError.self) { try BridgeMessage.canonicalID(Array(bad.utf8)[...]) }
        }
        #expect(try BridgeMessage.canonicalID(Array("0".utf8)[...]) == 0)
    }

    @Test func recordReaderCutsAStreamAnywhere() throws {
        let all = BridgeMessage.ping(pcUs: 1).record() + BridgeMessage.ping(pcUs: 2).record()
        for chunk in 1...all.count {
            var reader = RecordReader()
            var got = [[UInt8]]()
            for start in stride(from: 0, to: all.count, by: chunk) {
                got += try reader.push(all[start..<min(all.count, start + chunk)])
            }
            #expect(try got.map { try BridgeMessage.decode($0[...]) } == [.ping(pcUs: 1), .ping(pcUs: 2)])
        }
        var r1 = RecordReader()
        #expect(throws: BridgeCodingError.badLength(0)) { try r1.push([0, 0, 0, 0]) }
        var r2 = RecordReader()
        #expect(throws: BridgeCodingError.self) { try r2.push([0x7F, 0, 0, 0]) }
    }

    @Test func paneValidationMatchesTheBridge() {
        #expect(Pane(x: 680, y: 48, width: 560, height: 128).validationError() == nil)
        #expect(Pane(x: 0, y: 0, width: 561, height: 128).validationError() != nil)
        #expect(Pane(x: 1400, y: 0, width: 560, height: 128).validationError() != nil)
        #expect(Pane(x: 0, y: 0, width: 1920, height: 1080).validationError() == nil)
        #expect(Pane(x: 0, y: 0, width: 1920, height: 1080).encodedWidth == 3840)
    }
}
