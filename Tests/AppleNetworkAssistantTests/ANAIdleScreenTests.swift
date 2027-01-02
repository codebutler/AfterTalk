import Foundation
import Testing
@testable import AppleNetworkAssistant

/// Sends its screen once and then nothing, because nothing on it changes.
private actor IdleScreenMac: ANADatagramTransport {
    nonisolated var transportKind: ANATransportKind { .udpIPv4 }
    nonisolated var maxPayloadSize: Int { 1450 }
    nonisolated let localNetAddress: ANANetAddress = .ipv4(address: 0x7F00_0001, port: 3283)
    private var inbound: [ANADatagram] = []
    private var closed = false
    func send(_ d: ANADatagram) async throws {
        guard d.handlerID == ANAOpcodes.screenControl, let c = try? ANAWireCodec.decodeScreenControl(d.payload) else { return }
        if c.subcommandRaw == 9 {
            let s = ANAScreenShareControl(sessionID: 0, subcommandRaw: 0, isBusy: false,
                bounds: ANAQuickDrawRect(x: 0, y: 0, width: 64, height: 64), colorDepth: 16, isColor: true)
            inbound.append(ANAWireCodec.makeRPCReplyDatagram(echoedOpcode: ANAOpcodes.screenControl, body: ANAWireCodec.encodeScreenControl(s)))
            return
        }
        inbound.append(ANADatagram(handlerID: 0, payload: Data([0, UInt8(d.handlerID), 0, 0])))
        guard c.subcommandRaw == 1 else { return }
        let sid = c.sessionID
        push(.clutUpdate(sessionID: sid, frameSeq: 1, chunkIndex: 0, lastChunkIndex: 0, depth: 16, isColor: true, ctSeed: 0, rgbBytes: Data()))
        for i in 0..<8 {
            push(.legacyRect(subType: 2, sessionID: sid, chunkIndex: 0, isLargeMTU: true, frameSeq: 2, packetIndex: UInt16(i), lastPacketIndex: 7,
                rect: ANAQuickDrawRect(x: 0, y: i * 8, width: 64, height: 8), rowBytes: 128, endOfFrame: i == 7, depthShift: 4,
                cursor: ANAQuickDrawPoint(v: 1, h: 1), pixelData: Data(repeating: 0x11, count: 1024)))
        }
    }
    private func push(_ p: ANAScreenPacket) {
        inbound.append(ANADatagram(handlerID: ANAOpcodes.screenData, payload: ANAWireCodec.encodeScreenPacket(p)))
    }
    func receive() async throws -> ANADatagram? {
        while inbound.isEmpty, !closed, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
        return inbound.isEmpty ? nil : inbound.removeFirst()
    }
    func close() async { closed = true }
}

@Suite("Network Assistant: unchanged and very wide screens", .timeLimit(.minutes(1)))
struct ANAIdleScreenTests {
    @Test("A second screenshot of a screen that does not change is complete at once")
    func idleScreenshot() async throws {
        let session = ANASession(
            endpoint: ANAClientEndpoint(name: "Mac", host: "127.0.0.1"), transport: IdleScreenMac(), authTier: .classicANA4,
            loginReply: ANALoginReply(), sessionCipher: nil, requestTimeout: .seconds(20)
        )
        await session.startReaderLoop()
        for _ in 1...2 {
            let start = ContinuousClock.now
            let shot = try await session.captureScreenshot(useTileProtocol: false, timeout: .seconds(30), keepObserving: true)
            #expect(shot.isComplete)
            #expect(ContinuousClock.now - start < .seconds(20))
        }
        await session.disconnect()
    }

    @Test("A screen wider than 4,096 pixels is made smaller")
    func wideScreen() throws {
        let display = ANAHostDisplay(index: 1, name: "5K", width: 5120, height: 2880, nativeID: "DP-1")
        let target = ANAResolvedCaptureTarget(display: display, width: 5120, height: 2880, label: "5K")
        #expect(ANALinuxCaptureParser.grimScale(for: target, maxWidth: nil, maxHeight: nil) != nil)
        let ppm = Data("P6\n5120 2\n255\n".utf8) + Data(repeating: 0x40, count: 5120 * 2 * 3)
        #expect(try ANAPPMDecoder.decode(ppm).width <= 4096)
    }
}
