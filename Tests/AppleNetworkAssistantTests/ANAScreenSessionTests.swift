// ANAScreenSessionTests.swift
// AppleNetworkAssistantTests
//
// Screenshots and the end of a session, with a Mac that answers everything but never sends its screen.

import Foundation
import Testing
@testable import AppleNetworkAssistant

private actor SilentScreenMac: ANADatagramTransport {
    nonisolated var transportKind: ANATransportKind { .udpIPv4 }
    nonisolated var maxPayloadSize: Int { 1450 }
    nonisolated let localNetAddress: ANANetAddress = .ipv4(address: 0x7F00_0001, port: 3283)
    private var inbound: [ANADatagram] = []
    private var closed = false
    private(set) var lastInput: ContinuousClock.Instant?
    private(set) var firstStop: ContinuousClock.Instant?
    func send(_ d: ANADatagram) async throws {
        if d.handlerID == 0x20 { lastInput = .now }
        guard d.handlerID == ANAOpcodes.screenControl, let c = try? ANAWireCodec.decodeScreenControl(d.payload) else { return }
        if c.subcommandRaw == 3, firstStop == nil { firstStop = .now }
        if c.subcommandRaw == ANAScreenShareSubcommand.queryDisplay.rawValue {
            let s = ANAScreenShareControl(sessionID: 0, subcommandRaw: 0, isBusy: false,
                bounds: ANAQuickDrawRect(x: 0, y: 0, width: 64, height: 64), colorDepth: 16, isColor: true)
            inbound.append(ANAWireCodec.makeRPCReplyDatagram(echoedOpcode: ANAOpcodes.screenControl, body: ANAWireCodec.encodeScreenControl(s)))
            return
        }
        inbound.append(ANADatagram(handlerID: 0, payload: Data([0, UInt8(d.handlerID), 0, 0])))
    }
    func receive() async throws -> ANADatagram? {
        while inbound.isEmpty, !closed, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
        return inbound.isEmpty ? nil : inbound.removeFirst()
    }
    func close() async { closed = true }
}

@Suite("Network Assistant screen sessions", .timeLimit(.minutes(1)))
struct ANAScreenSessionTests {
    private func session() async -> (ANASession, SilentScreenMac) {
        let mac = SilentScreenMac()
        let session = ANASession(
            endpoint: ANAClientEndpoint(name: "Mac", host: "127.0.0.1"), transport: mac, authTier: .classicANA4,
            loginReply: ANALoginReply(), sessionCipher: nil, requestTimeout: .seconds(20)
        )
        await session.startReaderLoop()
        return (session, mac)
    }

    @Test("A screenshot of a Mac that sends nothing fails instead of being gray")
    func emptyScreenshot() async throws {
        let (session, _) = await session()
        await #expect(throws: (any Error).self) { try await session.captureScreenshot(timeout: .milliseconds(300)) }
        await session.disconnect()
    }

    /// The Mac drops input that arrives after the session has ended, and input is sent without an answer.
    @Test("The session ends only after the last click had time to arrive", arguments: [true, false])
    func clickBeforeTheEnd(stopsFirst: Bool) async throws {
        let (session, mac) = await session()
        _ = try await session.startObserving(controlMode: .controlShared, useTileProtocol: nil)
        try await session.sendClick(x: 5, y: 5)
        if stopsFirst { try await session.stopObserving() }
        await session.disconnect()
        let input = try #require(await mac.lastInput), stop = try #require(await mac.firstStop)
        #expect(stop - input >= .milliseconds(200))
    }
}
