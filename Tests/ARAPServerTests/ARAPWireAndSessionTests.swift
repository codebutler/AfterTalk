// ARAPWireAndSessionTests.swift
// ARAPServerTests
//
// Comprehensive unit and end-to-end integration tests verifying all 11 authentic
// Classic Mac OS ARAP 1.0/2.0, OTLib$AR2, OTLib$ARAP, and OTLib$ServerFwd fixes:
// - 22-byte Startup Greeting (`0x0001`/`0x0002`, `0x02002008`/`0x01008000`, `\x0dRemote Access`)
// - Outer flags bit 6 (`0x10` internal control, `0x50` uncompressed AppleTalk data)
// - 4-byte reliable internal header (`[0x10, seq, opHi, opLo]`) + mandatory `[0x10, seq, 0x00, 0x00]` ACK
// - All opcodes `0x0000..0x000D` exact wire layouts (`0x0006` 100B, `0x0007` 24B, `0x000D` 24B, `0x000A` TIMELEFT)
// - Bit-exact DES (`byte << 1`) test vectors verified against `OTLib_ARAP.pef`
// - Data packet `[0x50, 0x00, 0x00, 0x02]` + Long DDP encapsulation
// - `OTLib_ServerFwd.pef` RTMP broadcast drop, echo suppression, and NBP BrRq<->LkUp & zone rewrites
// - End-to-end authentic Classic Mac client <-> ARAPSession <-> ARAPRouterPort <-> AppleTalkRouter.

import Foundation
import Testing
#if !os(WASI)
import NIOCore
import NIOPosix
#endif
import AppleTalkCore
import AppleTalkRouter
@testable import ARAPServer

// MARK: - Authentic Classic Mac ARAP 1.0/2.0 Virtual Client Driver

/// Deterministic virtual Classic Mac OS Open Transport Remote Access client speaking
/// authentic `OTLib$AR2` (`SOH ESC STX`, client `LT 0x84`, server `LT 0x04`, 3-way `LR/LR/LA`)
/// and `OTLib$ARAP` (22B Startup Greeting, `0x10` reliable internal commands + `0x0000` ACK,
/// `[0x50, 0x00, 0x00, 0x02]` + Long DDP).
private final class VirtualARAPClient {
    let endpoint: VirtualSerialEndpoint
    private var framer = MNP4AsyncFramer()
    private var reassembler = ARAPStreamReassembler()
    private var incomingIterator: AsyncStream<Data>.AsyncIterator?
    private var nextSendSeq: UInt8 = 1
    private var lastRecvSeq: UInt8 = 0
    private var optimizedHeaders = false
    private var pendingLPDUs: [MNP4LPDU] = []
    private var pendingRawPackets: [Data] = []

    /// Client's reliable ARAP internal control sequence numbers (`FUN_10006c4c`).
    var txInternalSeq: UInt8 = 0
    var rxExpectedInternalSeq: UInt8 = 0
    var receivedDisconnectLD = false

    init(endpoint: VirtualSerialEndpoint) {
        self.endpoint = endpoint
    }

    func open() async throws {
        try await endpoint.open()
        let stream = await endpoint.incomingBytes()
        self.incomingIterator = stream.makeAsyncIterator()
    }

    /// Forgets the call, like a Mac that crashed and calls again.
    func startOver() {
        reassembler = ARAPStreamReassembler()
        (nextSendSeq, lastRecvSeq, optimizedHeaders) = (1, 0, false)
        (pendingLPDUs, pendingRawPackets, deferredPackets) = ([], [], [])
        (txInternalSeq, rxExpectedInternalSeq) = (0, 0)
    }

    /// Send a multi-part `ATD...;` or any AT command and wait until `expectedSubstring` arrives.
    func sendAT(_ command: String, waitFor expectedSubstring: String) async throws -> String {
        try await endpoint.write(Data(command.utf8))
        var received = ""
        while !received.contains(expectedSubstring) {
            guard let chunk = await incomingIterator?.next() else {
                throw SerialPortError.notOpen
            }
            received += String(decoding: chunk, as: UTF8.self)
        }
        return received
    }

    /// Initiate the authentic 3-way Apple AR2 / MNP4 handshake:
    /// Client `LR` -> Server `LR` -> Client `LA(N(R)=0, N(k)=k)`.
    func negotiateMNP4(params: MNP4LinkParameters = .arapDefault) async throws -> MNP4LinkParameters {
        let lrFrame = MNP4AsyncFramer.encodeFrame(MNP4LPDU.linkRequest(params).encode())
        try await endpoint.write(lrFrame)

        while true {
            guard let lpdu = try await readNextLPDU() else {
                throw SerialPortError.notOpen
            }
            if case .linkRequest(let negotiated) = lpdu {
                optimizedHeaders = negotiated.usesOptimizedHeaders
                // Complete 3-way handshake with LA(N(R)=0, N(k)=k) per OTLib_AR2.pef FUN_10002290.
                let la = MNP4LPDU.linkAcknowledgement(receiveSequence: 0, receiveCredit: negotiated.windowSize)
                    .encode(optimizedHeaders: optimizedHeaders)
                try await endpoint.write(MNP4AsyncFramer.encodeFrame(la))
                return negotiated
            }
        }
    }

    /// Perform the mandatory 22-byte Startup Greeting (`0x0001` -> `0x0002`) per `OTLib_ARAP.pef`
    /// `FUN_100051f4` / `FUN_10005c4c`.
    func performStartupGreeting(version: ARAPVersion = .v2_0) async throws -> ARAPStartupGreeting {
        let req = ARAPStartupGreeting(packetType: .request, result: 0, version: version)
        try await sendRawARAPPacket(req.encodeRaw())
        let rawReply = try await readNextRawPacket()
        let reply = try ARAPStartupGreeting.decode(from: rawReply)
        txInternalSeq = 0
        rxExpectedInternalSeq = 0
        return reply
    }

    /// Send a raw 2-byte length-prefixed ARAP packet inside client `LT` (`0x84`) frame(s).
    func sendRawARAPPacket(_ rawPayload: Data) async throws {
        let framed = ARAPStreamReassembler.frameRawPacket(rawPayload)
        try await sendLTStreamBytes(framed)
    }

    /// Send an `ARAPPacket` inside client `LT` (`0x84`) frame(s).
    func sendARAPPacket(_ packet: ARAPPacket) async throws {
        try await sendLTStreamBytes(packet.encodeFramed())
    }

    /// Send an internal ARAP command (stamping `txInternalSeq++`) and wait for the server's
    /// mandatory 4-byte `[0x10, seq, 0x00, 0x00]` `INTERNAL_ACK`.
    func sendInternalCommandAndExpectAck(_ message: ARAPInternalMessage) async throws {
        let seq = txInternalSeq
        txInternalSeq = txInternalSeq &+ 1
        try await sendARAPPacket(message.encodePacket(sequenceNumber: seq))

        // Wait for the matching 4-byte INTERNAL_ACK (storing any interleaved packets).
        while true {
            let raw = try await readNextRawPacket()
            let pkt = try ARAPPacket.decodeRaw(raw)
            if pkt.isInternal {
                let (rxSeq, rxMsg) = try ARAPInternalMessage.decode(from: pkt)
                if case .ack = rxMsg, rxSeq == seq {
                    return
                }
            }
            // Put back non-matching packet at front? Keep a queue of deferred packets instead.
            deferredPackets.append(pkt)
        }
    }

    private var deferredPackets: [ARAPPacket] = []

    /// Read the next post-greeting `ARAPPacket`. If it is a non-ACK internal command,
    /// automatically transmit the mandatory 4-byte `[0x10, seq, 0x00, 0x00]` ACK per `FUN_10007120`.
    func readNextARAPPacket(autoAckInternal: Bool = true) async throws -> ARAPPacket {
        let pkt: ARAPPacket
        if !deferredPackets.isEmpty {
            pkt = deferredPackets.removeFirst()
        } else {
            let raw = try await readNextRawPacket()
            pkt = try ARAPPacket.decodeRaw(raw)
        }

        if autoAckInternal && pkt.isInternal {
            let (seq, msg) = try ARAPInternalMessage.decode(from: pkt)
            if case .ack = msg {
                // Skip stray ACKs
                return try await readNextARAPPacket(autoAckInternal: autoAckInternal)
            }
            if seq == rxExpectedInternalSeq {
                rxExpectedInternalSeq = rxExpectedInternalSeq &+ 1
            }
            // Send mandatory 4-byte INTERNAL_ACK ([0x10, seq, 0x00, 0x00]) without incrementing txInternalSeq.
            try await sendARAPPacket(ARAPInternalMessage.ack.encodePacket(sequenceNumber: seq))
        }
        return pkt
    }

    /// Wait until an AR2/MNP4 `LD` (Link Disconnect) frame arrives from the server.
    func waitForLinkDisconnect() async throws -> UInt8 {
        while true {
            guard let lpdu = try await readNextLPDU() else {
                throw SerialPortError.notOpen
            }
            if case .linkDisconnect(let reason, _) = lpdu {
                receivedDisconnectLD = true
                return reason
            }
        }
    }

    private func sendLTStreamBytes(_ framed: Data) async throws {
        let maxChunk = 256
        var offset = framed.startIndex
        while offset < framed.endIndex {
            let end = framed.index(offset, offsetBy: min(maxChunk, framed.distance(from: offset, to: framed.endIndex)))
            let chunk = Data(framed[offset..<end])
            let seq = nextSendSeq
            nextSendSeq = nextSendSeq &+ 1
            // Authentic Classic Mac client (Originator) transmits LT with type 0x84!
            let lt = MNP4LPDU.linkTransfer(sequenceNumber: seq, payload: chunk, isOriginator: true)
                .encode(optimizedHeaders: optimizedHeaders)
            try await endpoint.write(MNP4AsyncFramer.encodeFrame(lt))
            offset = end
        }
    }

    private func readNextRawPacket() async throws -> Data {
        if !pendingRawPackets.isEmpty {
            return pendingRawPackets.removeFirst()
        }
        while true {
            guard let lpdu = try await readNextLPDU() else {
                throw SerialPortError.notOpen
            }
            switch lpdu {
            case .linkTransfer(let seq, let payload, let isOriginator):
                // Authentic Classic Mac client ONLY accepts server LT with type 0x04 (isOriginator == false)!
                guard !isOriginator else { continue }
                if seq == lastRecvSeq &+ 1 {
                    lastRecvSeq = seq
                    let la = MNP4LPDU.linkAcknowledgement(receiveSequence: lastRecvSeq, receiveCredit: 8)
                        .encode(optimizedHeaders: optimizedHeaders)
                    try await endpoint.write(MNP4AsyncFramer.encodeFrame(la))
                    let packets = try reassembler.feedRawPackets(payload)
                    pendingRawPackets.append(contentsOf: packets)
                    if !pendingRawPackets.isEmpty {
                        return pendingRawPackets.removeFirst()
                    }
                }
            case .linkAcknowledgement:
                continue
            case .linkDisconnect:
                receivedDisconnectLD = true
                throw SerialPortError.notOpen
            default:
                continue
            }
        }
    }

    private func readNextLPDU() async throws -> MNP4LPDU? {
        if !pendingLPDUs.isEmpty {
            return pendingLPDUs.removeFirst()
        }
        while true {
            guard let chunk = await incomingIterator?.next() else { return nil }
            let events = framer.feed(chunk)
            for ev in events {
                if case .frame(let raw) = ev {
                    pendingLPDUs.append(try MNP4LPDU.decode(raw))
                }
            }
            if !pendingLPDUs.isEmpty {
                return pendingLPDUs.removeFirst()
            }
        }
    }
}

// MARK: - Hex Utility for Bit-Exact Test Vectors

private func hexData(_ hex: String) -> Data {
    let chars = Array(hex)
    var out = Data()
    var i = 0
    while i + 1 < chars.count {
        let pair = String(chars[i...i + 1])
        if let byte = UInt8(pair, radix: 16) {
            out.append(byte)
        }
        i += 2
    }
    return out
}

// MARK: - Wire, Crypto, ServerFwd & End-to-End Suites

@Suite("Authentic ARAP 1.0/2.0 Wire, DES, ServerFwd & End-to-End Tests")
struct ARAPWireAndSessionTests {

    @Test("22-byte Startup Greeting matches OTLib_ARAP.pef FUN_100051f4 / FUN_10005c4c byte-for-byte")
    func startupGreetingWireFormat() throws {
        // ARAP 2.0 Client -> Server request (0x0001)
        let req20 = ARAPStartupGreeting(packetType: .request, result: 0, version: .v2_0)
        let raw20 = req20.encodeRaw()
        #expect(raw20.count == 22)
        #expect(raw20 == Data([
            0x00, 0x01,             // packetType = 0x0001
            0x00, 0x00,             // result = 0
            0x02, 0x00, 0x20, 0x08, // ARAP 2.0 = 0x02002008
            0x0D, 0x52, 0x65, 0x6D, 0x6F, 0x74, 0x65, 0x20, 0x41, 0x63, 0x63, 0x65, 0x73, 0x73, // "\x0dRemote Access"
        ]))
        #expect(try ARAPStartupGreeting.decode(from: raw20) == req20)

        // Framed with 2-byte AR2 length prefix 0x00 0x16
        let framed20 = req20.encodeFramed()
        #expect(framed20.count == 24)
        #expect(framed20.prefix(2) == Data([0x00, 0x16]))

        // ARAP 1.0 Server -> Client reply (0x0002, 0x01008000)
        let rep10 = ARAPStartupGreeting(packetType: .reply, result: 0, version: .v1_0)
        let raw10 = rep10.encodeRaw()
        #expect(raw10.count == 22)
        #expect(raw10.prefix(8) == Data([0x00, 0x02, 0x00, 0x00, 0x01, 0x00, 0x80, 0x00]))
        #expect(try ARAPStartupGreeting.decode(from: raw10) == rep10)

        // Reject invalid version or wrong protocol string
        var badStr = raw20
        badStr[9] = 0x58 // 'X' instead of 'R'
        #expect(throws: ARAPWireError.self) {
            _ = try ARAPStartupGreeting.decode(from: badStr)
        }
    }

    @Test("Version constants and outer flags bit 6 match OTLib_ARAP.pef FUN_100103a8")
    func versionConstantsAndOuterFlags() {
        #expect(ARAPVersion.v1_0.rawValue == 0x0100_8000)
        #expect(ARAPVersion.v2_0.rawValue == 0x0200_2008)

        // Bit 6 (0x40) CLEAR = Internal Control (0x10); Bit 6 SET = AppleTalk Data (0x50)
        #expect(ARAPConstants.flagsInternalPacket == 0x10)
        #expect(ARAPConstants.flagsDataPacket == 0x50)

        let internalPkt = ARAPPacket(flags: ARAPConstants.flagsInternalPacket, body: Data([0x00, 0x00, 0x00]))
        #expect(internalPkt.isInternal == true)
        #expect(internalPkt.isData == false)

        let dataPkt = ARAPPacket(flags: ARAPConstants.flagsDataPacket, body: Data([0x00, 0x00, 0x02]))
        #expect(dataPkt.isData == true)
        #expect(dataPkt.isInternal == false)
    }

    @Test("All internal opcodes 0x0000..0x000D match exact OTLib_ARAP.pef byte lengths and round-trip with seqNum")
    func internalMessageCodecRoundTripAndExactSizes() throws {
        let cases: [(seq: UInt8, expectedLen: Int, msg: ARAPInternalMessage)] = [
            (0, 4, .ack),
            (1, 12, .serverVersion(ARAPServerVersionMessage(lowestVersion: .v1_0, highestVersion: .v2_0))),
            (2, 10, .remoteVersion(ARAPRemoteVersionMessage(chosenVersion: .v2_0, result: 0))),
            (3, 20, .authChallenge(ARAPAuthChallengeMessage(
                authType: 1,
                serverRand: Data([1, 2, 3, 4, 5, 6, 7, 8]),
                serverAccessFlags: .guestAllowed
            ))),
            (4, 58, .authRequest(ARAPAuthRequestMessage(
                result: 0,
                clientRand: Data([8, 7, 6, 5, 4, 3, 2, 1]),
                encryptedServerRand: Data([0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x11, 0x22]),
                isGuest: false,
                username: "eric"
            ))),
            (5, 16, .authResult(ARAPAuthResultMessage(
                resultCode: .ok,
                encryptedClientRand: Data([0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80]),
                retryAction: .ok
            ))),
            (6, 100, .startInfoFromServer(ARAPStartInfoFromServerMessage(
                sendBufferSize: 0,
                receiveBufferSize: 0,
                serverNetwork: 500,
                serverNode: 1,
                connectTimeLimitSeconds: ARAPConstants.unlimitedConnectTime,
                appearNetwork: 500,
                appearNode: 12,
                serverZone: "Dial-In",
                serverName: "AfterTalk ARAP",
                option1: 1,
                option2: 1
            ))),
            (7, 24, .startInfoFromRemote(ARAPStartInfoFromRemoteMessage(
                sendBufferSize: 0,
                receiveBufferSize: 0,
                clientNetwork: 65280,
                clientNode: 128,
                option1: 1,
                option2: 1
            ))),
            (8, 5 + (1 + 7) + (1 + 11) + (1 + 2), .zoneListInfo(ARAPZoneListMessage(
                isLast: true,
                zones: ["Dial-In", "Engineering", "QA"]
            ))),
            (9, 10, .tickle(ARAPTickleMessage(network: 500, timeLeftSeconds: ARAPConstants.unlimitedConnectTime))),
            (10, 8, .timeLeft(ARAPTimeLeftMessage(secondsRemaining: 120))),
            (11, 8, .timeReset(ARAPTimeResetMessage(secondsRemaining: 3600))),
            (12, 6, .authRetry(ARAPAuthRetryMessage(result: 0))),
            (13, 24, .serverFeatureInfo(ARAPServerFeatureInfoMessage(
                featureFlags: 0,
                minPasswordLength: 6,
                passwordExpireDays: 90,
                passwordLastChanged: 0x1234_5678,
                passwordExpireInterval: 0x0001_5180,
                reserved: 0
            ))),
        ]

        // Encode all messages, verify exact flags (0x10) and wire sizes, concatenate, and reassemble in 5-byte chunks.
        var wire = Data()
        for entry in cases {
            let pkt = entry.msg.encodePacket(sequenceNumber: entry.seq)
            #expect(pkt.flags == 0x10)
            #expect(1 + pkt.body.count == entry.expectedLen, "Wire length mismatch for seq \(entry.seq)")
            #expect(pkt.body[0] == entry.seq)
            wire.append(pkt.encodeFramed())
        }

        // Verify exact 4-byte INTERNAL_ACK wire bytes: [0x10, 0x00, 0x00, 0x00]
        let ackPkt = ARAPInternalMessage.ack.encodePacket(sequenceNumber: 0x2A)
        #expect(Data([ackPkt.flags]) + ackPkt.body == Data([0x10, 0x2A, 0x00, 0x00]))

        // Verify STARTINFOFROMSERVER wildcard zone "*" is rewritten to empty Pascal string per FUN_1000a3c8
        let starStart = ARAPInternalMessage.startInfoFromServer(ARAPStartInfoFromServerMessage(
            serverNetwork: 500, serverNode: 1, appearNetwork: 500, appearNode: 2,
            serverZone: "*", serverName: "AfterTalk"
        )).encodePacket(sequenceNumber: 0)
        let (_, decodedStar) = try ARAPInternalMessage.decode(from: starStart)
        if case .startInfoFromServer(let info) = decodedStar {
            #expect(info.serverZone == "")
        } else {
            Issue.record("Expected startInfoFromServer")
        }

        // Reassemble chunked stream and decode every message
        var reassembler = ARAPStreamReassembler()
        var decodedPackets: [ARAPPacket] = []
        var offset = 0
        while offset < wire.count {
            let end = min(offset + 5, wire.count)
            decodedPackets.append(contentsOf: try reassembler.feed(Data(wire[offset..<end])))
            offset = end
        }

        #expect(decodedPackets.count == cases.count)
        for (idx, expected) in cases.enumerated() {
            let (rxSeq, actual) = try ARAPInternalMessage.decode(from: decodedPackets[idx])
            #expect(rxSeq == expected.seq)
            #expect(actual == expected.msg)
        }
    }

    @Test("Bit-exact OTLib_ARAP.pef DES (byte << 1) test vectors match FIPS 46-3 DES ECB")
    func desBitExactTestVectors() throws {
        // Verified directly from OTLib_ARAP.pef FUN_1000d4dc(..., 2) & FUN_1000df1c
        // against openssl enc -des-ecb -nopad (03-arap.md §4.5).
        let plaintext = hexData("0123456789abcdef")

        let stringVectors: [(password: String, expectedKeyHex: String, expectedCipherHex: String)] = [
            ("password", "e0c2e6e6eedee4c8", "555f1c40adfb14f9"),
            ("secret",   "e6cac6e4cae80000", "53765f7e8e61fb5d"),
            ("12345678", "626466686a6c6e70", "0876bc113a6dfd31"),
            ("",         "0000000000000000", "617b3a0ce8f07100"),
        ]

        for vec in stringVectors {
            let key = ARAPAuthCrypto.deriveDESKey(from: vec.password)
            #expect(key == hexData(vec.expectedKeyHex), "DES key mismatch for password '\(vec.password)'")

            let cipher = try ARAPAuthCrypto.computeResponse(challenge: plaintext, password: vec.password)
            #expect(cipher == hexData(vec.expectedCipherHex), "DES ciphertext mismatch for password '\(vec.password)'")
            #expect(try ARAPAuthCrypto.verifyResponse(cipher, forChallenge: plaintext, password: vec.password) == true)
            #expect(try ARAPAuthCrypto.verifyResponse(cipher, forChallenge: plaintext, password: "wrongpw") == false)
        }

        // 8-bit high-bit MacRoman password bytes 0x81..0x88 (03-arap.md §4.5)
        let rawHighBit = hexData("8182838485868788")
        #expect(ARAPAuthCrypto.deriveDESKey(fromRawPasswordBytes: rawHighBit) == hexData("020406080a0c0e10"))
        let highBitCipher = try ARAPAuthCrypto.computeResponse(challenge: plaintext, rawPasswordBytes: rawHighBit)
        #expect(highBitCipher == hexData("5523c7be986a4202"))
    }

    @Test("ARAPDataPacket encodes exact [0x50, 0x00, 0x00, 0x02] + Long DDP prefix per OTLib_ARAP.pef FUN_1000533c")
    func ddpEncapsulationRoundTrip() throws {
        let ddp = DDPDatagram(
            source: AppleTalkAddress(network: 500, node: 2, socket: 130),
            destination: AppleTalkAddress(network: 100, node: 42, socket: 4),
            protocolType: 4, // AEP
            payload: Data([0x01, 0xDE, 0xAD, 0xBE, 0xEF]),
            hopCount: 0,
            checksum: 0,
            isShortHeader: false
        )
        let packet = ARAPDataPacket.encode(datagram: ddp)
        // Verify exact 4-byte wire prefix: [0x50, 0x00, 0x00, 0x02] (FUN_1000533c / FUN_10005778..57ec)
        #expect(packet.flags == 0x50)
        #expect(packet.isData == true)
        #expect(packet.isInternal == false)
        #expect(packet.body.prefix(3) == Data([0x00, 0x00, 0x02]))

        let decoded = try ARAPDataPacket.decode(from: packet)
        #expect(decoded.source == ddp.source)
        #expect(decoded.destination == ddp.destination)
        #expect(decoded.protocolType == ddp.protocolType)
        #expect(decoded.payload == ddp.payload)

        // Oversized DDP (> 599 bytes) is rejected per FUN_10005820
        var hugeBody = Data([0x00, 0x00, 0x02])
        hugeBody.append(Data(repeating: 0, count: 600))
        #expect(throws: ARAPWireError.malformedDDPEnvelope) {
            _ = try ARAPDataPacket.decode(from: ARAPPacket(flags: 0x50, body: hugeBody))
        }
    }

    @Test("OTLib_ServerFwd drops RTMP broadcasts, suppresses client echoes, and rewrites NBP BrRq<->LkUp & zones")
    func serverForwarderRules() throws {
        let routerAddr = AppleTalkAddress(network: 500, node: 1, socket: 2)

        // 1. Outbound RTMP broadcast (destNode == 0xFF && ddpType == 1) MUST be dropped (FUN_10003e28)
        let rtmpBcast = DDPDatagram(
            source: AppleTalkAddress(network: 500, node: 1, socket: 1),
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: 1),
            protocolType: DDPConstants.protocolRTMPData,
            payload: Data([0x01, 0xF4, 0x08, 0x01])
        )
        #expect(ARAPServerForwarder.filterAndRewriteOutbound(
            rtmpBcast, clientNetwork: 500, clientNode: 12, localZone: "Dial-In"
        ) == nil)

        // 2. Outbound echo from client's own address MUST be dropped (FUN_10004f90)
        let selfEcho = DDPDatagram(
            source: AppleTalkAddress(network: 500, node: 12, socket: 130),
            destination: AppleTalkAddress(network: 500, node: 0xFF, socket: 4),
            protocolType: 4,
            payload: Data([0x01, 0xAA])
        )
        #expect(ARAPServerForwarder.filterAndRewriteOutbound(
            selfEcho, clientNetwork: 500, clientNode: 12, localZone: "Dial-In"
        ) == nil)

        // 3. Outbound NBP BrRq (1) for allowed zone "Dial-In" -> rewritten to LkUp (2) with zone "*" (FUN_10003fe4)
        func makeNBPPayload(funcCode: UInt8, id: UInt8, net: UInt16, node: UInt8, sock: UInt8, obj: String, type: String, zone: String) -> Data {
            var d = Data([((funcCode & 0x0F) << 4) | 1, id, UInt8(net >> 8), UInt8(net & 0xFF), node, sock, 0])
            for s in [obj, type, zone] {
                let bytes = Array(s.utf8)
                d.append(UInt8(bytes.count))
                d.append(contentsOf: bytes)
            }
            return d
        }

        let outNBPBrRq = DDPDatagram(
            source: AppleTalkAddress(network: 100, node: 5, socket: 2),
            destination: AppleTalkAddress(network: 500, node: 0xFF, socket: 2),
            protocolType: DDPConstants.protocolNBP,
            payload: makeNBPPayload(funcCode: NBPConstants.brRq, id: 7, net: 100, node: 5, sock: 130, obj: "=", type: "AFPServer", zone: "Dial-In")
        )
        let rewrittenOut = try #require(ARAPServerForwarder.filterAndRewriteOutbound(
            outNBPBrRq, clientNetwork: 500, clientNode: 12, localZone: "Dial-In", allowedZones: ["Dial-In", "Engineering"]
        ))
        #expect((rewrittenOut.payload[0] >> 4) == NBPConstants.lookup)
        let parsedOut = try #require(NBPParser.parseLookupRequest(rewrittenOut.payload))
        #expect(parsedOut.tuple.object == "=")
        #expect(parsedOut.tuple.type == "AFPServer")
        #expect(parsedOut.tuple.zone == "*")

        // 4. Outbound NBP for disallowed zone MUST be dropped
        let disallowedNBP = DDPDatagram(
            source: AppleTalkAddress(network: 100, node: 5, socket: 2),
            destination: AppleTalkAddress(network: 500, node: 0xFF, socket: 2),
            protocolType: DDPConstants.protocolNBP,
            payload: makeNBPPayload(funcCode: NBPConstants.brRq, id: 8, net: 100, node: 5, sock: 130, obj: "=", type: "AFPServer", zone: "SecretZone")
        )
        #expect(ARAPServerForwarder.filterAndRewriteOutbound(
            disallowedNBP, clientNetwork: 500, clientNode: 12, localZone: "Dial-In", allowedZones: ["Dial-In"]
        ) == nil)

        // 5. Outbound NBP LkUp-Reply (3) passes untouched
        let outReply = DDPDatagram(
            source: AppleTalkAddress(network: 100, node: 5, socket: 2),
            destination: AppleTalkAddress(network: 500, node: 12, socket: 130),
            protocolType: DDPConstants.protocolNBP,
            payload: makeNBPPayload(funcCode: NBPConstants.lookupReply, id: 7, net: 100, node: 5, sock: 254, obj: "Mac9", type: "AFPServer", zone: "Engineering")
        )
        let passedReply = try #require(ARAPServerForwarder.filterAndRewriteOutbound(
            outReply, clientNetwork: 500, clientNode: 12, localZone: "Dial-In"
        ))
        #expect(passedReply == outReply)

        // 6. Inbound NBP LkUp broadcast with "*" zone -> rewritten to BrRq (1) addressed to router with localZone "Dial-In" (FUN_10004604)
        let inNBPLkUp = DDPDatagram(
            source: AppleTalkAddress(network: 500, node: 12, socket: 130),
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: 2),
            protocolType: DDPConstants.protocolNBP,
            payload: makeNBPPayload(funcCode: NBPConstants.lookup, id: 9, net: 500, node: 12, sock: 130, obj: "=", type: "AFPServer", zone: "*")
        )
        let rewrittenIn = try #require(ARAPServerForwarder.filterAndRewriteInbound(
            inNBPLkUp, routerAddress: routerAddr, localZone: "Dial-In"
        ))
        #expect(rewrittenIn.destination == AppleTalkAddress(network: 500, node: 1, socket: 2))
        #expect((rewrittenIn.payload[0] >> 4) == NBPConstants.brRq)
        // Re-check zone bytes in payload by temporarily treating func as LkUp for parser
        var tempPayload = rewrittenIn.payload
        tempPayload[0] = (NBPConstants.lookup << 4) | (tempPayload[0] & 0x0F)
        let parsedIn = try #require(NBPParser.parseLookupRequest(tempPayload))
        #expect(parsedIn.tuple.zone == "Dial-In")

        // 7. Inbound NBP BrRq targeting explicit remote zone "Engineering" keeps "Engineering" and targets router
        let inExplicitZone = DDPDatagram(
            source: AppleTalkAddress(network: 500, node: 12, socket: 130),
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: 2),
            protocolType: DDPConstants.protocolNBP,
            payload: makeNBPPayload(funcCode: NBPConstants.brRq, id: 10, net: 500, node: 12, sock: 130, obj: "=", type: "AFPServer", zone: "Engineering")
        )
        let rewrittenExplicit = try #require(ARAPServerForwarder.filterAndRewriteInbound(
            inExplicitZone, routerAddress: routerAddr, localZone: "Dial-In"
        ))
        #expect(rewrittenExplicit.destination == AppleTalkAddress(network: 500, node: 1, socket: 2))
        var tempExplicit = rewrittenExplicit.payload
        tempExplicit[0] = (NBPConstants.lookup << 4) | (tempExplicit[0] & 0x0F)
        #expect(NBPParser.parseLookupRequest(tempExplicit)?.tuple.zone == "Engineering")
    }

    @Test("End-to-end authentic Classic Mac dial-in: ATD; -> ATDT -> AR2 3-way -> 22B Greeting -> DES(<<1) -> 0x000D -> 0x0006/0x0007 -> ZoneList -> AEP Echo -> LD")
    func endToEndAuthenticARAP20AndRouterAEPEcho() async throws {
        // 1. Stand up a real two-port AppleTalkRouter:
        //    - Port 1: Virtual EtherTalk LAN (net 100, zone "Engineering")
        //    - Port 2: ARAPRouterPort (net 500, zone "Dial-In")
        let lanDevice = QueuedFrameDevice(transmit: { _ in })
        let lanPort = EtherTalkRouterPort(
            config: RouterPortConfig(
                id: "lan0",
                kind: .etherTalk,
                interface: "lan0",
                seedMode: .seed,
                networkRange: AppleTalkNetworkRange(start: 100, end: 100),
                zones: ["Engineering"],
                defaultZone: "Engineering"
            ),
            device: lanDevice,
            mac: [0x02, 0xAA, 0xBB, 0xCC, 0xDD, 0x01],
            probeCount: 1,
            probeInterval: .milliseconds(5),
            aarpTimeout: .milliseconds(25)
        )
        let arapPort = ARAPRouterPort(id: "arap:500", network: 500, zone: "Dial-In")
        let router = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [lanPort.config, arapPort.config]),
            ports: [lanPort, arapPort]
        )
        try await router.start()

        // 2. Wire a fragmented virtual serial pair (16-byte chunks) between ARAPSession and VirtualARAPClient.
        let (serverEnd, clientEnd) = VirtualSerialEndpoint.makePair(label: "e2e-authentic", maxWriteChunkSize: 16)
        let sessionCfg = ARAPSessionConfiguration(
            serverName: "AfterTalk ARAP",
            authPolicy: ARAPAuthPolicy(
                allowGuest: false,
                users: [ARAPUserAccount(username: "powerbook", password: "mac84")]
            ),
            modemMode: .nullModemEmulator,
            baudRate: 57_600
        )
        let session = ARAPSession(
            id: "sess-des-1",
            stream: serverEnd,
            configuration: sessionCfg,
            routerBridge: arapPort
        )
        try await session.start()

        let client = VirtualARAPClient(endpoint: clientEnd)
        try await client.open()

        // 3. Stock Apple CCL multi-part AT dialing (`ATD...;` -> OK, then `ATDT` -> CONNECT 57600)
        let ok1 = try await client.sendAT("AT%A2=95\r", waitFor: "OK")
        #expect(ok1.contains("OK"))
        let ok2 = try await client.sendAT("ATDT 9,;\r", waitFor: "OK")
        #expect(ok2.contains("OK"))
        let connectText = try await client.sendAT("ATDT 555-0142\r", waitFor: "CONNECT")
        #expect(connectText.contains("CONNECT 57600"))

        // 4. Authentic 3-way Apple AR2 / MNP4 handshake (`LR` -> `LR` -> `LA`, `SOH ESC STX`, LT `0x84`/`0x04`)
        let negotiated = try await client.negotiateMNP4()
        #expect(negotiated.maxInfoLength == 256)

        // 5. Phase 1: Mandatory 22-byte Startup Greeting (`0x0001` -> `0x0002`, `0x02002008`, `Remote Access`)
        let greetingReply = try await client.performStartupGreeting(version: .v2_0)
        #expect(greetingReply.packetType == .reply)
        #expect(greetingReply.result == 0)
        #expect(greetingReply.version == .v2_0)
        #expect(greetingReply.protocolString == "Remote Access")

        // 6. Phase 2: SRVRVERSION (`0x0001`, seq 0) -> Client ACK + REMOTEVERS (`0x0002`, seq 0) -> Server ACK
        let srvrVerPkt = try await client.readNextARAPPacket()
        let (svSeq, svDecoded) = try ARAPInternalMessage.decode(from: srvrVerPkt)
        #expect(svSeq == 0)
        guard case .serverVersion(let sv) = svDecoded else {
            Issue.record("Expected serverVersion, got \(svDecoded)")
            return
        }
        #expect(sv.lowestVersion == .v1_0)
        #expect(sv.highestVersion == .v2_0)

        try await client.sendInternalCommandAndExpectAck(
            .remoteVersion(ARAPRemoteVersionMessage(chosenVersion: .v2_0, result: 0))
        )

        // 7. Mutual DES (`byte << 1`) Challenge-Response Authentication
        let challengePkt = try await client.readNextARAPPacket()
        let (chSeq, chDecoded) = try ARAPInternalMessage.decode(from: challengePkt)
        #expect(chSeq == 1)
        guard case .authChallenge(let ch) = chDecoded else {
            Issue.record("Expected authChallenge, got \(chDecoded)")
            return
        }
        #expect(ch.authType == 1)
        #expect(ch.serverAccessFlags.contains(.guestAllowed) == false)

        let clientNonce = Data([0xCA, 0xFE, 0xBA, 0xBE, 0x01, 0x02, 0x03, 0x04])
        let clientResp = try ARAPAuthCrypto.computeResponse(challenge: ch.serverRand, password: "mac84")
        try await client.sendInternalCommandAndExpectAck(
            .authRequest(ARAPAuthRequestMessage(
                result: 0,
                clientRand: clientNonce,
                encryptedServerRand: clientResp,
                isGuest: false,
                username: "PowerBook" // Case-insensitive match
            ))
        )

        // 8. Authentic back-to-back server sequence: AUTH_RESULT (0x0005) -> SERVER_FEATURE_INFO (0x000D) -> STARTINFOFROMSERVER (0x0006)
        let authResultPkt = try await client.readNextARAPPacket()
        let (arSeq, arDecoded) = try ARAPInternalMessage.decode(from: authResultPkt)
        #expect(arSeq == 2)
        guard case .authResult(let authRes) = arDecoded else {
            Issue.record("Expected authResult, got \(arDecoded)")
            return
        }
        #expect(authRes.resultCode == .ok)
        #expect(authRes.retryAction == .ok)
        #expect(try ARAPAuthCrypto.verifyResponse(authRes.encryptedClientRand, forChallenge: clientNonce, password: "mac84") == true)

        let featPkt = try await client.readNextARAPPacket()
        let (featSeq, featDecoded) = try ARAPInternalMessage.decode(from: featPkt)
        #expect(featSeq == 3)
        #expect(1 + featPkt.body.count == 24)
        guard case .serverFeatureInfo(let feat) = featDecoded else {
            Issue.record("Expected serverFeatureInfo (0x000D), got \(featDecoded)")
            return
        }
        #expect(feat.featureFlags == 0)

        let startSrvPkt = try await client.readNextARAPPacket()
        let (ssSeq, ssDecoded) = try ARAPInternalMessage.decode(from: startSrvPkt)
        #expect(ssSeq == 4)
        #expect(1 + startSrvPkt.body.count == 100)
        guard case .startInfoFromServer(let startInfo) = ssDecoded else {
            Issue.record("Expected startInfoFromServer (0x0006), got \(ssDecoded)")
            return
        }
        #expect(startInfo.sendBufferSize == 0)
        #expect(startInfo.receiveBufferSize == 0)
        #expect(startInfo.serverNetwork == 500)
        #expect(startInfo.serverNode == 1)
        #expect(startInfo.appearNetwork == 500)
        #expect(startInfo.appearNode == 2)
        #expect(startInfo.serverZone == "Dial-In")
        #expect(startInfo.serverName == "AfterTalk ARAP")

        // 9. Client replies with STARTINFOFROMREMOTE (0x0007, 24B) -> Server sends ZONELISTINFO (0x0008)
        try await client.sendInternalCommandAndExpectAck(
            .startInfoFromRemote(ARAPStartInfoFromRemoteMessage(
                sendBufferSize: 0,
                receiveBufferSize: 0,
                clientNetwork: 65280,
                clientNode: 128,
                option1: 1,
                option2: 1
            ))
        )

        let zoneListPkt = try await client.readNextARAPPacket()
        let (zlSeq, zlDecoded) = try ARAPInternalMessage.decode(from: zoneListPkt)
        #expect(zlSeq == 5)
        guard case .zoneListInfo(let zl) = zlDecoded else {
            Issue.record("Expected zoneListInfo (0x0008), got \(zlDecoded)")
            return
        }
        #expect(zl.isLast == true)
        #expect(zl.zones.contains("Dial-In"))
        #expect(zl.zones.contains("Engineering"))

        // 10. Server enters active state after ZONELISTINFO ACK and sends initial TICKLE (0x0009, 10B)
        let ticklePkt = try await client.readNextARAPPacket()
        let (tkSeq, tkDecoded) = try ARAPInternalMessage.decode(from: ticklePkt)
        #expect(tkSeq == 6)
        #expect(1 + ticklePkt.body.count == 10)
        guard case .tickle(let tk) = tkDecoded else {
            Issue.record("Expected initial tickle (0x0009), got \(tkDecoded)")
            return
        }
        #expect(tk.network == 500)
        #expect(tk.timeLeftSeconds == ARAPConstants.unlimitedConnectTime)

        // 11. Send an AEP Echo Request DDP packet ([0x50, 0x00, 0x00, 0x02] + Long DDP) to router (500.1:4)
        let echoPayload = Data([0x01]) + Data("ARAP-PING-1994".utf8)
        let echoReq = DDPDatagram(
            source: AppleTalkAddress(network: 500, node: 2, socket: 130),
            destination: AppleTalkAddress(network: 500, node: 1, socket: 4),
            protocolType: 4, // AEP
            payload: echoPayload
        )
        try await client.sendARAPPacket(ARAPDataPacket.encode(datagram: echoReq))

        // Because OTLib_ServerFwd drops RTMP broadcasts, the very next data packet MUST be our AEP Echo Reply!
        let replyPkt = try await client.readNextARAPPacket()
        #expect(replyPkt.flags == 0x50)
        #expect(replyPkt.body.prefix(3) == Data([0x00, 0x00, 0x02]))
        let reply = try ARAPDataPacket.decode(from: replyPkt)
        #expect(reply.source == AppleTalkAddress(network: 500, node: 1, socket: 4))
        #expect(reply.destination == AppleTalkAddress(network: 500, node: 2, socket: 130))
        #expect(reply.payload == Data([0x02]) + Data("ARAP-PING-1994".utf8))

        // 12. Graceful server stop disconnects cleanly via AR2 LD (NOT 0x000A TIMELEFT!)
        await session.stop()
        let ldReason = try await client.waitForLinkDisconnect()
        #expect(ldReason == MNP4DisconnectReason.userInitiated.rawValue)

        await clientEnd.close()
        await router.stop()
    }

    @Test("Wrong DES password (-5822), unknown user (the same), and disallowed Guest (-5826) return authentic error codes and close via AR2 LD")
    func authRejectionCases() async throws {
        // Case 1: Wrong password -> -5822 (0xE942)
        do {
            let (serverEnd, clientEnd) = VirtualSerialEndpoint.makePair(label: "bad-pass")
            let session = ARAPSession(
                stream: serverEnd,
                configuration: ARAPSessionConfiguration(
                    authPolicy: ARAPAuthPolicy(
                        allowGuest: false,
                        users: [ARAPUserAccount(username: "alice", password: "correct")]
                    ),
                    modemMode: .directRawMNP4
                )
            )
            try await session.start()
            let client = VirtualARAPClient(endpoint: clientEnd)
            try await client.open()
            _ = try await client.negotiateMNP4()
            _ = try await client.performStartupGreeting(version: .v2_0)
            _ = try await client.readNextARAPPacket() // SRVRVERSION
            try await client.sendInternalCommandAndExpectAck(.remoteVersion(.init(chosenVersion: .v2_0)))
            let chPkt = try await client.readNextARAPPacket()
            guard case .authChallenge(let ch) = try ARAPInternalMessage.decode(from: chPkt).message else {
                Issue.record("Expected authChallenge")
                return
            }
            let wrongResp = try ARAPAuthCrypto.computeResponse(challenge: ch.serverRand, password: "wrongpw")
            try await client.sendInternalCommandAndExpectAck(.authRequest(.init(
                encryptedServerRand: wrongResp,
                isGuest: false,
                username: "alice"
            )))
            let resPkt = try await client.readNextARAPPacket()
            guard case .authResult(let res) = try ARAPInternalMessage.decode(from: resPkt).message else {
                Issue.record("Expected authResult")
                return
            }
            #expect(res.resultCode == .invalidCredentials) // -5822
            #expect(res.retryAction == .failDisconnect)
            let ldReason = try await client.waitForLinkDisconnect()
            #expect(ldReason == MNP4DisconnectReason.userInitiated.rawValue)
            await session.waitForCompletion()
            await clientEnd.close()
        }

        // Case 2: Guest rejected when allowGuest == false -> -5826 (0xE93E)
        do {
            let (serverEnd, clientEnd) = VirtualSerialEndpoint.makePair(label: "no-guest")
            let session = ARAPSession(
                stream: serverEnd,
                configuration: ARAPSessionConfiguration(
                    authPolicy: ARAPAuthPolicy(allowGuest: false, users: []),
                    modemMode: .directRawMNP4
                )
            )
            try await session.start()
            let client = VirtualARAPClient(endpoint: clientEnd)
            try await client.open()
            _ = try await client.negotiateMNP4()
            _ = try await client.performStartupGreeting(version: .v2_0)
            _ = try await client.readNextARAPPacket() // SRVRVERSION
            try await client.sendInternalCommandAndExpectAck(.remoteVersion(.init(chosenVersion: .v2_0)))
            _ = try await client.readNextARAPPacket() // AUTH_CHALLENGE
            try await client.sendInternalCommandAndExpectAck(.authRequest(.init(isGuest: true, username: "<Guest>")))
            let resPkt = try await client.readNextARAPPacket()
            guard case .authResult(let res) = try ARAPInternalMessage.decode(from: resPkt).message else {
                Issue.record("Expected authResult")
                return
            }
            #expect(res.resultCode == .guestNotAllowed) // -5826
            #expect(res.retryAction == .failDisconnect)
            _ = try await client.waitForLinkDisconnect()
            await session.waitForCompletion()
            await clientEnd.close()
        }

        // Case 3: Unknown user -> the same answer as a wrong password
        do {
            let (serverEnd, clientEnd) = VirtualSerialEndpoint.makePair(label: "unknown-user")
            let session = ARAPSession(
                stream: serverEnd,
                configuration: ARAPSessionConfiguration(
                    authPolicy: ARAPAuthPolicy(
                        allowGuest: false,
                        users: [ARAPUserAccount(username: "alice", password: "correct")]
                    ),
                    modemMode: .directRawMNP4
                )
            )
            try await session.start()
            let client = VirtualARAPClient(endpoint: clientEnd)
            try await client.open()
            _ = try await client.negotiateMNP4()
            _ = try await client.performStartupGreeting(version: .v2_0)
            _ = try await client.readNextARAPPacket() // SRVRVERSION
            try await client.sendInternalCommandAndExpectAck(.remoteVersion(.init(chosenVersion: .v2_0)))
            _ = try await client.readNextARAPPacket() // AUTH_CHALLENGE
            try await client.sendInternalCommandAndExpectAck(.authRequest(.init(
                isGuest: false,
                username: "nobody"
            )))
            let resPkt = try await client.readNextARAPPacket()
            guard case .authResult(let res) = try ARAPInternalMessage.decode(from: resPkt).message else {
                Issue.record("Expected authResult")
                return
            }
            #expect(res.resultCode == .invalidCredentials)
            #expect(res.retryAction == .failDisconnect)
            _ = try await client.waitForLinkDisconnect()
            await session.waitForCompletion()
            await clientEnd.close()
        }
    }

    @Test("A client cannot ask for login challenges without end", .timeLimit(.minutes(1)))
    func loginChallengeLimit() async throws {
        let (serverEnd, clientEnd) = VirtualSerialEndpoint.makePair(label: "auth-retry")
        let session = ARAPSession(stream: serverEnd, configuration: ARAPSessionConfiguration(
            authPolicy: ARAPAuthPolicy(allowGuest: false, users: [ARAPUserAccount(username: "alice", password: "correct")]),
            modemMode: .directRawMNP4
        ))
        try await session.start()
        let client = VirtualARAPClient(endpoint: clientEnd)
        try await client.open()
        _ = try await client.negotiateMNP4()
        _ = try await client.performStartupGreeting(version: .v2_0)
        _ = try await client.readNextARAPPacket() // SRVRVERSION
        try await client.sendInternalCommandAndExpectAck(.remoteVersion(.init(chosenVersion: .v2_0)))
        _ = try await client.readNextARAPPacket() // AUTH_CHALLENGE
        for _ in 0..<10 {
            try await client.sendInternalCommandAndExpectAck(.authRetry(ARAPAuthRetryMessage(result: 0)))
            guard case .authChallenge = try ARAPInternalMessage.decode(from: try await client.readNextARAPPacket()).message else {
                Issue.record("Expected authChallenge")
                return
            }
        }
        try? await client.sendInternalCommandAndExpectAck(.authRetry(ARAPAuthRetryMessage(result: 0)))
        await session.waitForCompletion()
        #expect(await session.snapshot().phase == .disconnected)
        await clientEnd.close()
    }

    @Test("Duplicate reliable internal command sequence triggers re-ACK without double dispatch")
    func duplicateInternalSequenceReAck() async throws {
        let (serverEnd, clientEnd) = VirtualSerialEndpoint.makePair(label: "dup-seq")
        let session = ARAPSession(
            stream: serverEnd,
            configuration: ARAPSessionConfiguration(
                authPolicy: ARAPAuthPolicy(allowGuest: true, users: []),
                modemMode: .directRawMNP4
            )
        )
        try await session.start()

        let client = VirtualARAPClient(endpoint: clientEnd)
        try await client.open()
        _ = try await client.negotiateMNP4()
        _ = try await client.performStartupGreeting(version: .v2_0)
        _ = try await client.readNextARAPPacket() // SRVRVERSION (seq 0)

        // Send REMOTEVERS (seq 0) and receive its INTERNAL_ACK (seq 0)
        let rv = ARAPInternalMessage.remoteVersion(.init(chosenVersion: .v2_0))
        try await client.sendInternalCommandAndExpectAck(rv)
        // Server emits AUTH_CHALLENGE (seq 1)
        let chPkt = try await client.readNextARAPPacket()
        guard case .authChallenge = try ARAPInternalMessage.decode(from: chPkt).message else {
            Issue.record("Expected authChallenge")
            return
        }

        // Retransmit duplicate REMOTEVERS with same seq 0 (simulating lost ACK on serial wire)
        try await client.sendARAPPacket(rv.encodePacket(sequenceNumber: 0))
        // Server MUST re-ACK seq 0 ([0x10, 0x00, 0x00, 0x00]) without re-sending AUTH_CHALLENGE!
        let reAck = try await client.readNextARAPPacket(autoAckInternal: false)
        #expect(Data([reAck.flags]) + reAck.body == Data([0x10, 0x00, 0x00, 0x00]))

        await session.stop()
        await clientEnd.close()
    }

    @Test("A Mac that crashed can call again over the same cable")
    func secondCallWithoutDisconnect() async throws {
        let (serverEnd, clientEnd) = VirtualSerialEndpoint.makePair(label: "arap-again")
        let session = ARAPSession(
            stream: serverEnd,
            configuration: ARAPSessionConfiguration(authPolicy: ARAPAuthPolicy(allowGuest: true, users: []), modemMode: .directRawMNP4)
        )
        try await session.start()
        let client = VirtualARAPClient(endpoint: clientEnd)
        try await client.open()
        for _ in 0..<2 {
            client.startOver()
            _ = try await client.negotiateMNP4()
            #expect(try await client.performStartupGreeting(version: .v1_0).version == .v1_0)
            _ = try await client.readNextARAPPacket() // SRVRVERSION
            try await client.sendInternalCommandAndExpectAck(.remoteVersion(.init(chosenVersion: .v1_0)))
            _ = try await client.readNextARAPPacket() // AUTH_CHALLENGE
            try await client.sendInternalCommandAndExpectAck(.authRequest(.init(isGuest: true)))
            let result = try await client.readNextARAPPacket()
            guard case .authResult(let answer) = try ARAPInternalMessage.decode(from: result).message else {
                Issue.record("Expected authResult")
                return
            }
            #expect(answer.resultCode == .ok)
            _ = try await client.readNextARAPPacket() // STARTINFOFROMSERVER
            try await client.sendInternalCommandAndExpectAck(.startInfoFromRemote(.init()))
            let zones = try await client.readNextARAPPacket()
            guard case .zoneListInfo = try ARAPInternalMessage.decode(from: zones).message else {
                Issue.record("Expected zoneListInfo (0x0008)")
                return
            }
        }
        await session.stop()
        await clientEnd.close()
    }

    @Test("ARAP 1.0 (0x01008000) guest handshake echoes 0x01008000 in 22B greeting and omits 0x000D SERVER_FEATURE_INFO")
    func arap10GuestHandshake() async throws {
        let (serverEnd, clientEnd) = VirtualSerialEndpoint.makePair(label: "arap10")
        let session = ARAPSession(
            stream: serverEnd,
            configuration: ARAPSessionConfiguration(
                authPolicy: ARAPAuthPolicy(allowGuest: true, users: []),
                modemMode: .directRawMNP4
            )
        )
        try await session.start()

        let client = VirtualARAPClient(endpoint: clientEnd)
        try await client.open()
        _ = try await client.negotiateMNP4()

        let greeting = try await client.performStartupGreeting(version: .v1_0)
        #expect(greeting.version == .v1_0)

        _ = try await client.readNextARAPPacket() // SRVRVERSION
        try await client.sendInternalCommandAndExpectAck(.remoteVersion(.init(chosenVersion: .v1_0)))
        _ = try await client.readNextARAPPacket() // AUTH_CHALLENGE
        try await client.sendInternalCommandAndExpectAck(.authRequest(.init(isGuest: true)))

        let authResPkt = try await client.readNextARAPPacket()
        guard case .authResult(let res) = try ARAPInternalMessage.decode(from: authResPkt).message else {
            Issue.record("Expected authResult")
            return
        }
        #expect(res.resultCode == .ok)

        // ARAP 1.0 omits 0x000D SERVER_FEATURE_INFO and proceeds straight to 0x0006 STARTINFOFROMSERVER
        let startPkt = try await client.readNextARAPPacket()
        guard case .startInfoFromServer(let info) = try ARAPInternalMessage.decode(from: startPkt).message else {
            Issue.record("Expected startInfoFromServer (0x0006)")
            return
        }
        #expect(info.appearNetwork == ARAPConstants.defaultNetwork)
        #expect(info.appearNode == 2)

        try await client.sendInternalCommandAndExpectAck(.startInfoFromRemote(.init()))
        let zlPkt = try await client.readNextARAPPacket()
        guard case .zoneListInfo(let zl) = try ARAPInternalMessage.decode(from: zlPkt).message else {
            Issue.record("Expected zoneListInfo (0x0008)")
            return
        }
        #expect(zl.isLast == true)

        await session.stop()
        await clientEnd.close()
    }

    #if !os(WASI)
    /// Passes on what arrives until it has a whole `OK`, or fails when the connection closes.
    private final class FirstAnswer: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        private let promise: EventLoopPromise<String>
        private var text = ""
        init(promise: EventLoopPromise<String>) { self.promise = promise }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            text += String(buffer: unwrapInboundIn(data))
            if text.contains("OK") { promise.succeed(text) }
        }
        func channelInactive(context: ChannelHandlerContext) { promise.fail(ChannelError.eof) }
    }

    @Test("ARAPServer accepts TCP dial-in connections and binds ephemeral port cleanly")
    func tcpServerLifecycle() async throws {
        let cfg = ARAPServerConfiguration(
            serialDevicePath: nil,
            tcpBindHost: "127.0.0.1",
            tcpPort: 0, // Ephemeral port
            network: 505,
            zone: "Dial-In",
            authPolicy: ARAPAuthPolicy(allowGuest: true, users: [])
        )
        let server = ARAPServer(configuration: cfg)
        try await server.start()
        let answer = MultiThreadedEventLoopGroup.singleton.any().makePromise(of: String.self)

        let snap = await server.snapshot()
        #expect(snap.isRunning == true)
        #expect(snap.network == 505)
        #expect(snap.zone == "Dial-In")
        let port = try #require(snap.tcpBoundPort)

        // The caller gets an answer to a modem command.
        let call = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(FirstAnswer(promise: answer))
                }
            }
            .connect(host: "127.0.0.1", port: Int(port)).get()
        try await call.writeAndFlush(ByteBuffer(string: "AT\r")).get()
        #expect(try await answer.futureResult.get().contains("OK"))
        try? await call.close().get()

        await server.stop()
        let stopped = await server.snapshot()
        #expect(stopped.isRunning == false)
    }
    #endif

    @Test("ARAPDataPacket.decode accepts Classic Mac OpenTpt Remote Access zero-length Long DDP headers")
    func classicMacZeroLengthLongDDPDataPacket() throws {
        // Exact 53-byte body captured live over QEMU serial PTY from System 7.6.1
        // (`OpenTpt Remote Access 68K`) Chooser -> AppleShare NBP BrRq:
        // LLAP [00 00 02] + Long DDP header with length bits 0..1 == 0x0000 (because the
        // outer AR2 2-byte BE length frames the exact DDP datagram length = body.count - 3).
        let liveBody = Data([
            0x00, 0x00, 0x02,                               // LLAP: dst=0, src=0, type=Long DDP
            0x00, 0x00,                                     // DDP hopCount=0, length=0 (Classic Mac quirk!)
            0x00, 0x00,                                     // DDP checksum=0
            0x00, 0x00,                                     // destNet=0
            0x01, 0xF4,                                     // srcNet=500
            0xFF, 0x02,                                     // destNode=255, srcNode=2
            0x02, 0xFD,                                     // destSocket=2 (NIS), srcSocket=253
            0x02,                                           // protocolType=2 (NBP)
            0x11, 0x7B,                                     // NBP BrRq (1), tupleCount=1, id=0x7B
            0x01, 0xF4, 0x02, 0xFD, 0x00,                   // Requester: 500.2:253 enum=0
            0x01, 0x3D,                                     // Object: "="
            0x09, 0x41, 0x46, 0x50, 0x53, 0x65, 0x72, 0x76, 0x65, 0x72, // Type: "AFPServer"
            0x11, 0x41, 0x66, 0x74, 0x65, 0x72, 0x54, 0x61, 0x6C, 0x6B,
            0x20, 0x44, 0x69, 0x61, 0x6C, 0x2D, 0x49, 0x6E, // Zone: "AfterTalk Dial-In"
        ])
        let packet = ARAPPacket(flags: ARAPConstants.flagsDataPacket, body: liveBody)
        let datagram = try ARAPDataPacket.decode(from: packet)

        #expect(datagram.source == AppleTalkAddress(network: 500, node: 2, socket: 253))
        #expect(datagram.destination == AppleTalkAddress(network: 0, node: 255, socket: 2))
        #expect(datagram.protocolType == DDPConstants.protocolNBP)
        #expect(datagram.hopCount == 0)
        #expect(datagram.payload.count == 37)

        let parsedNBP = try #require(NBPParser.parseSingleTupleRequest(datagram.payload))
        #expect(parsedNBP.function == NBPConstants.brRq)
        #expect(parsedNBP.id == 0x7B)
        #expect(parsedNBP.tuple.object == "=")
        #expect(parsedNBP.tuple.type == "AFPServer")
        #expect(parsedNBP.tuple.zone == "AfterTalk Dial-In")

        // Verify non-zero hopCount (bits 13..10) is preserved when length bits 9..0 are zero.
        var hoppedBody = liveBody
        hoppedBody[3] = 0x0C // hopCount = 3 (3 << 2 = 0x0C), length = 0
        let hopped = try ARAPDataPacket.decode(from: ARAPPacket(flags: ARAPConstants.flagsDataPacket, body: hoppedBody))
        #expect(hopped.hopCount == 3)
        #expect(hopped.payload.count == 37)

        // Verify ServerFwd rewrites this inbound NBP BrRq cleanly to the router address.
        let routerAddr = AppleTalkAddress(network: 500, node: 1, socket: 0)
        let rewritten = try #require(ARAPServerForwarder.filterAndRewriteInbound(
            datagram,
            routerAddress: routerAddr,
            localZone: "AfterTalk Dial-In"
        ))
        #expect(rewritten.destination == AppleTalkAddress(network: 500, node: 1, socket: 2))
    }
}
