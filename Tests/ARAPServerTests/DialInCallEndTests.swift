// DialInCallEndTests.swift
// ARAPServerTests
//
// Regression tests for the end of calls, repeated logins, names with accents, and the line speed.

import Foundation
import Testing
import AppleTalkCore
import MacIPGateway
@testable import ARAPServer

@Suite("Dial-In calls", .timeLimit(.minutes(2)))
struct DialInCallTests {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    private static let configureRequest = PPPControlPacket(code: .configureRequest, identifier: 1)

    /// Answers the server's LCP requests until both sides have agreed.
    private func openLCP(_ peer: TestPPPClientPeer) async throws {
        try await peer.sendFrame(protocolID: PPPProtocol.lcp, information: Self.configureRequest.encode())
        var isAccepted = false, hasAccepted = false
        while !(isAccepted && hasAccepted) {
            let frame = try #require(await peer.nextFrame())
            guard frame.protocolID == PPPProtocol.lcp, let packet = PPPControlPacket.decode(frame.information) else { continue }
            if packet.code == .configureRequest {
                let ack = PPPControlPacket(code: .configureAck, identifier: packet.identifier, data: packet.data)
                try await peer.sendFrame(protocolID: PPPProtocol.lcp, information: ack.encode())
                hasAccepted = true
            } else if packet.code == .configureAck {
                isAccepted = true
            }
        }
    }

    private func next(_ protocolID: UInt16, from peer: TestPPPClientPeer) async throws -> Data {
        while true {
            let frame = try #require(await peer.nextFrame())
            if frame.protocolID == protocolID { return frame.information }
        }
    }

    /// Runs `body` with a PPP session at the start of its login.
    private func withLogin(
        password: String, mode: PPPAuthMode, _ body: (TestPPPClientPeer) async throws -> Void
    ) async throws {
        let (server, client) = VirtualSerialEndpoint.makePair()
        let bridge = MockPPPNetworkBridge()
        let session = PPPSession(
            stream: server,
            configuration: PPPSessionConfiguration(
                authPolicy: ARAPAuthPolicy(allowGuest: false, users: [ARAPUserAccount(username: "bob", password: password)]),
                authMode: mode, modemMode: .directRawMNP4, restartTimerMilliseconds: 30_000
            ),
            networkBridge: bridge
        )
        let peer = TestPPPClientPeer(endpoint: client)
        try await peer.open()
        try await session.start()
        try await openLCP(peer)
        try await body(peer)
        await session.stop()
        withExtendedLifetime(bridge) {}
    }

    @Test("A call that just breaks off is reported as ended, once")
    func endIsReported() async throws {
        let ended = Counter()
        let calls = 60
        for _ in 0..<calls {
            let (server, client) = VirtualSerialEndpoint.makePair()
            let session = DialInAutoSession(
                stream: server, arapConfig: ARAPSessionConfiguration(), pppConfig: PPPSessionConfiguration(),
                routerBridge: nil, pppBridge: nil, onEnded: { _ in ended.increment() }
            )
            try await client.open()
            try await session.start()
            try await client.write(PPPAsyncFramer().encodeFrame(protocolID: PPPProtocol.lcp, information: Self.configureRequest.encode()))
            while await session.snapshot().dialInProtocol != .ppp { try await Task.sleep(for: .milliseconds(1)) }
            await client.close()
            await session.waitForCompletion()
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(ended.value == calls)
    }

    @Test("Stopping a call reports its end too")
    func stopIsReported() async throws {
        let ended = Counter()
        let (server, client) = VirtualSerialEndpoint.makePair()
        let session = DialInAutoSession(
            stream: server, arapConfig: ARAPSessionConfiguration(), pppConfig: PPPSessionConfiguration(),
            routerBridge: nil, pppBridge: nil, onEnded: { _ in ended.increment() }
        )
        try await client.open()
        try await session.start()
        try await client.write(PPPAsyncFramer().encodeFrame(protocolID: PPPProtocol.lcp, information: Self.configureRequest.encode()))
        while await session.snapshot().dialInProtocol != .ppp { try await Task.sleep(for: .milliseconds(1)) }
        await session.stop()
        try await Task.sleep(for: .milliseconds(100))
        #expect(ended.value == 1)
    }

    @Test("A repeated PAP login gets the same answer again")
    func repeatedPAP() async throws {
        try await withLogin(password: "pw", mode: .pap) { peer in
            let request = PAPPacket.authenticateRequest(identifier: 7, peerID: "bob", password: "pw").encode()
            for _ in 0..<2 {
                try await peer.sendFrame(protocolID: PPPProtocol.pap, information: request)
                guard case .authenticateAck(identifier: 7, message: _) = PAPPacket.decode(try await next(PPPProtocol.pap, from: peer)) else {
                    Issue.record("No Authenticate-Ack")
                    return
                }
            }
        }
    }

    @Test("PAP and CHAP take a password as a Classic Mac writes it, and CHAP answers a repeat", arguments: [true, false])
    func accentedPassword(isMacRoman: Bool) async throws {
        let password = isMacRoman ? [0x63, 0x61, 0x66, 0x8E] : Array("café".utf8)
        try await withLogin(password: "café", mode: .pap) { peer in
            let body = Data([3]) + Data("bob".utf8) + Data([UInt8(password.count)]) + Data(password)
            try await peer.sendFrame(protocolID: PPPProtocol.pap, information: PPPControlPacket(rawCode: 1, identifier: 7, data: body).encode())
            #expect(try await next(PPPProtocol.pap, from: peer).first == 2)
        }
        try await withLogin(password: "café", mode: .chap) { peer in
            guard case .challenge(let identifier, let value, _) = CHAPPacket.decode(try await next(PPPProtocol.chap, from: peer)) else {
                Issue.record("No Challenge")
                return
            }
            let digest = CHAPMD5.computeResponse(identifier: identifier, secretBytes: password, challenge: value)
            for _ in 0..<2 {
                try await peer.sendFrame(
                    protocolID: PPPProtocol.chap,
                    information: CHAPPacket.response(identifier: identifier, value: digest, name: "bob").encode()
                )
                #expect(try await next(PPPProtocol.chap, from: peer).first == 3)
            }
        }
    }

    @Test("An ARAP call found automatically knows the modem's speed")
    func modemSpeed() async throws {
        let (server, client) = VirtualSerialEndpoint.makePair()
        let session = DialInAutoSession(
            stream: server, arapConfig: ARAPSessionConfiguration(modemMode: .physicalModemAnswer, baudRate: 57_600),
            pppConfig: PPPSessionConfiguration(modemMode: .physicalModemAnswer), routerBridge: nil, pppBridge: nil
        )
        try await client.open()
        try await session.start()
        try await client.write(Data("RING\r\n".utf8))
        try await client.write(Data("CONNECT 9600\r\n".utf8))
        while await session.snapshot().connectSpeed == nil { try await Task.sleep(for: .milliseconds(1)) }
        try await client.write(MNP4AsyncFramer.encodeFrame(MNP4LPDU.linkRequest(.arapDefault).encode()))
        while await session.snapshot().phase == .detectingProtocol { try await Task.sleep(for: .milliseconds(1)) }
        #expect(await session.snapshot().connectSpeed == 9600)
        await session.stop()
    }
}
