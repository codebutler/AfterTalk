// P2PPeerConnectionTests.swift
// AppleTalkP2PTests
//
// What a peer's offer and a peer that stops reading may cost this node, over real WebRTC on loopback.

import Testing
import Foundation
import Crypto
import HybridCrypto
import CLibDataChannel
@testable import AppleTalkP2P

private func poll(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<1500 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return false
}

private func text(_ buffer: [CChar]) -> String {
    String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
}

@Suite("Connections with peers")
struct P2PPeerConnectionTests {
    private func transport(_ local: String, _ remote: String, turn: TURNServerConfig? = nil) -> WebRTCDataChannelTransport {
        WebRTCDataChannelTransport(
            localPeerID: local, remotePeerID: remote, sessionNonce: "n", turnConfig: turn, enableSTUN: false,
            bindAddress: "127.0.0.1"
        )
    }

    private let secrets = SessionSecrets(sharedSecret: SymmetricKey(size: .bits256), transcriptHash: Data())

    @Test("Only addresses and a few hidden local names are kept of an offer's candidates")
    func candidates() {
        func line(_ address: String, port: String = "9") -> String {
            "a=candidate:1 1 UDP 1 \(address) \(port) typ host"
        }
        let names = (0..<6).map { _ in "\(UUID().uuidString.lowercased()).local" }
        let kept = ["v=0", line("192.0.2.1"), line("2001:db8::1"), "a=mid:0"]
        let dropped = [line("files.example.com"), line("printer.local"), line("192.0.2.1", port: "http"), line("192.0.2"), "a=candidate:1"]
        let sdp = (kept + dropped + names.map { line($0) } + ["a=end-of-candidates", ""]).joined(separator: "\r\n")

        let checked = RemoteCandidates.checked(sdp, allowsLocalNames: true)
        #expect(checked == (kept + names.prefix(4).map { line($0) } + ["a=end-of-candidates", ""]).joined(separator: "\r\n"))
        let withoutNames = RemoteCandidates.checked(sdp, allowsLocalNames: false)
        #expect(withoutNames == (kept + ["a=end-of-candidates", ""]).joined(separator: "\r\n"))

        let many = (0..<900).map { line("192.0.2.\($0 % 250)") }.joined(separator: "\n")
        #expect(RemoteCandidates.checked(many, allowsLocalNames: true).split(separator: "\n").count == RemoteCandidates.maxCandidates)
    }

    @Test("Relay Only never connects directly", .timeLimit(.minutes(1)))
    func relayOnly() async throws {
        // There is no relay at this address, so there must be no connection.
        let hidden = transport("aa", "bb", turn: TURNServerConfig(
            host: "127.0.0.1", port: 9, username: "u", password: "p", relayOnly: true
        ))
        let peer = transport("bb", "aa")
        await hidden.secure(with: secrets, as: .responder)
        await peer.secure(with: secrets, as: .initiator)
        let answer = try await hidden.acceptOfferAndCreateAnswerSDP(
            peer.createOfferSDP(gatherTimeoutMs: 1200), gatherTimeoutMs: 1200
        )
        #expect(!answer.contains("candidate:"))
        try await peer.applyAnswerSDP(answer)
        // Without Relay Only, this takes well under a second.
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(100))
            #expect(await !peer.connectionState().isConnected)
            #expect(await !hidden.connectionState().isConnected)
        }
        await hidden.close()
        await peer.close()
    }

    @Test("A peer that stops reading loses datagrams, and its connection when control messages wait", .timeLimit(.minutes(2)))
    func stalledReader() async throws {
        let node = transport("aa", "bb")
        await node.secure(with: secrets, as: .responder)
        // The library itself, without anything that takes the messages from it.
        let bindAddress = strdup("127.0.0.1")
        defer { free(bindAddress) }
        var configuration = rtcConfiguration()
        configuration.bindAddress = UnsafePointer(bindAddress)
        configuration.disableAutoNegotiation = true
        let peer = rtcCreatePeerConnection(&configuration)
        var unordered = rtcDataChannelInit()
        unordered.reliability.unordered = true
        _ = rtcCreateDataChannelEx(peer, "ddp", &unordered)
        _ = rtcCreateDataChannel(peer, "ctrl")
        rtcSetLocalDescription(peer, "offer")
        try await Task.sleep(for: .milliseconds(1200))
        var offer = [CChar](repeating: 0, count: 65536)
        rtcGetLocalDescription(peer, &offer, Int32(offer.count))
        let answer = try await node.acceptOfferAndCreateAnswerSDP(text(offer), gatherTimeoutMs: 1200)
        rtcSetRemoteDescription(peer, answer, "answer")
        #expect(await poll { await node.connectionState().isConnected })

        let datagram = Data(repeating: 7, count: WebRTCDataChannelTransport.maxDatagramBytes)
        for _ in 0..<20_000 { try await node.sendDDP(datagram) }
        #expect(await node.connectionState().isConnected)
        let waiting = await node.unsentDatagramBytes
        #expect(waiting > 0 && waiting <= WebRTCDataChannelTransport.maxUnsentBytes + 2 * datagram.count)

        let message = Data(repeating: 7, count: 100_000)
        await #expect(throws: PeerTransportError.self) {
            for _ in 0..<200 { try await node.sendControl(message) }
        }
        #expect(await node.connectionState() == .offline)
        rtcDeletePeerConnection(peer)
        await node.close()
    }
}
