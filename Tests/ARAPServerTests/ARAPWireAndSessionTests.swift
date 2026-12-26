// ARAPWireAndSessionTests.swift
// ARAPServerTests
//
// Unit and end-to-end integration tests for ARAP 1.0/2.0 wire codecs, DES
// mutual challenge-response auth, DDP encapsulation, virtual in-memory
// client <-> ARAPSession <-> ARAPRouterPort <-> AppleTalkRouter AEP echo
// forwarding, and live SwiftNIO TCP dial-in.

import Foundation
import Testing
import AppleTalkCore
import AppleTalkRouter
@testable import ARAPServer

// MARK: - In-Memory Test Client Driver

/// Deterministic virtual Classic Mac ARAP client used to exercise `ARAPSession`
/// and `ARAPServer` end-to-end over `VirtualSerialEndpoint`.
private final class VirtualARAPClient {
    let endpoint: VirtualSerialEndpoint
    private var framer = MNP4AsyncFramer()
    private var reassembler = ARAPStreamReassembler()
    private var incomingIterator: AsyncStream<Data>.AsyncIterator?
    private var nextSendSeq: UInt8 = 1
    private var lastRecvSeq: UInt8 = 0
    private var optimizedHeaders = false
    private var pendingLPDUs: [MNP4LPDU] = []
    private var pendingARAPPackets: [ARAPPacket] = []

    init(endpoint: VirtualSerialEndpoint) {
        self.endpoint = endpoint
    }

    func open() async throws {
        try await endpoint.open()
        let stream = await endpoint.incomingBytes()
        self.incomingIterator = stream.makeAsyncIterator()
    }

    /// Send an AT dial string and wait until `CONNECT` arrives on the virtual serial wire.
    func dialAT(_ command: String = "ATDT 5551234\r") async throws -> String {
        try await endpoint.write(Data(command.utf8))
        var received = ""
        while !received.contains("CONNECT") {
            guard let chunk = await incomingIterator?.next() else {
                throw SerialPortError.notOpen
            }
            received += String(decoding: chunk, as: UTF8.self)
        }
        return received
    }

    /// Initiate the MNP4 `LR` handshake and wait for the server's `LR` reply.
    func negotiateMNP4(params: MNP4LinkParameters = .arapDefault) async throws -> MNP4LinkParameters {
        let lrFrame = MNP4AsyncFramer.encodeFrame(MNP4LPDU.linkRequest(params).encode())
        try await endpoint.write(lrFrame)

        while true {
            guard let lpdu = try await readNextLPDU() else {
                throw SerialPortError.notOpen
            }
            if case .linkRequest(let negotiated) = lpdu {
                optimizedHeaders = negotiated.usesOptimizedHeaders
                return negotiated
            }
        }
    }

    /// Send an `ARAPPacket` encapsulated inside MNP4 `LT` frame(s).
    func sendARAPPacket(_ packet: ARAPPacket) async throws {
        let framed = packet.encodeFramed()
        let maxChunk = 256
        var offset = framed.startIndex
        while offset < framed.endIndex {
            let end = framed.index(offset, offsetBy: min(maxChunk, framed.distance(from: offset, to: framed.endIndex)))
            let chunk = Data(framed[offset..<end])
            let seq = nextSendSeq
            nextSendSeq = nextSendSeq &+ 1
            let lt = MNP4LPDU.linkTransfer(sequenceNumber: seq, payload: chunk)
                .encode(optimizedHeaders: optimizedHeaders)
            try await endpoint.write(MNP4AsyncFramer.encodeFrame(lt))
            offset = end
        }
    }

    /// Read the next complete `ARAPPacket` delivered over MNP4 `LT` frames (sending `LA` ACKs).
    func readNextARAPPacket() async throws -> ARAPPacket {
        if !pendingARAPPackets.isEmpty {
            return pendingARAPPackets.removeFirst()
        }
        while true {
            guard let lpdu = try await readNextLPDU() else {
                throw SerialPortError.notOpen
            }
            switch lpdu {
            case .linkTransfer(let seq, let payload):
                if seq == lastRecvSeq &+ 1 {
                    lastRecvSeq = seq
                    let la = MNP4LPDU.linkAcknowledgement(receiveSequence: lastRecvSeq, receiveCredit: 8)
                        .encode(optimizedHeaders: optimizedHeaders)
                    try await endpoint.write(MNP4AsyncFramer.encodeFrame(la))
                    let packets = try reassembler.feed(payload)
                    pendingARAPPackets.append(contentsOf: packets)
                    if !pendingARAPPackets.isEmpty {
                        return pendingARAPPackets.removeFirst()
                    }
                }
            case .linkAcknowledgement:
                continue
            case .linkDisconnect:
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

// MARK: - Wire, Crypto & End-to-End Suites

@Suite("ARAP Wire, DES Auth & End-to-End Router Tests")
struct ARAPWireAndSessionTests {

    @Test("ARAP internal control messages round-trip through framed ARAPPacket and reassembler")
    func internalMessageCodecRoundTrip() throws {
        let messages: [ARAPInternalMessage] = [
            .serverVersion(ARAPServerVersionMessage(lowestVersion: .v1_0, highestVersion: .v2_0, capabilities: 0x0002)),
            .clientVersion(ARAPClientVersionMessage(chosenVersion: .v2_0, capabilities: 0x0001)),
            .authChallenge(ARAPAuthChallengeMessage(
                authMethod: .guestOrRegisteredUser,
                serverChallenge: Data([1, 2, 3, 4, 5, 6, 7, 8]),
                serverName: "AfterTalk ARAP",
                banner: "Welcome to Classic Mac Dial-In"
            )),
            .authResponse(ARAPAuthResponseMessage(
                isGuest: false,
                username: "eric",
                clientChallenge: Data([8, 7, 6, 5, 4, 3, 2, 1]),
                clientResponse: Data([0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x11, 0x22])
            )),
            .authResult(ARAPAuthResultMessage(
                resultCode: .ok,
                serverResponse: Data([0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80]),
                message: "Authenticated"
            )),
            .remoteConfig(ARAPRemoteConfigMessage(preferredNode: 42, maxPacketSize: 599, flags: 1)),
            .startInfo(ARAPStartInfoMessage(
                assignedNetwork: 500,
                assignedNode: 2,
                serverNetwork: 500,
                serverNode: 1,
                netRangeStart: 500,
                netRangeEnd: 500,
                defaultZone: "Dial-In",
                maxConnectTimeSeconds: 3600,
                flags: 1
            )),
            .zoneList(ARAPZoneListMessage(isLast: true, zones: ["Dial-In", "Engineering", "QA"])),
            .tickle(ARAPTickleMessage(sequence: 7, idleSeconds: 12)),
            .disconnect(ARAPDisconnectMessage(reasonCode: ARAPResultCode.serverDisconnect.rawValue, message: "Bye")),
        ]

        // Concatenate all framed packets, split into irregular 5-byte chunks, and reassemble.
        var wire = Data()
        for msg in messages {
            let pkt = msg.encodePacket()
            #expect(pkt.flags == ARAPConstants.flagsInternalPacket)
            wire.append(pkt.encodeFramed())
        }

        var reassembler = ARAPStreamReassembler()
        var decodedPackets: [ARAPPacket] = []
        var offset = 0
        while offset < wire.count {
            let end = min(offset + 5, wire.count)
            decodedPackets.append(contentsOf: try reassembler.feed(Data(wire[offset..<end])))
            offset = end
        }

        #expect(decodedPackets.count == messages.count)
        for (idx, expected) in messages.enumerated() {
            let actual = try ARAPInternalMessage.decode(from: decodedPackets[idx])
            #expect(actual == expected)
        }
    }

    @Test("ARAP 2.0 DES challenge-response verifies valid passwords and rejects wrong passwords")
    func desChallengeResponseCrypto() throws {
        let serverChallenge = Data([0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0])
        let clientChallenge = Data([0xFE, 0xDC, 0xBA, 0x98, 0x76, 0x54, 0x32, 0x10])

        let clientResp = try ARAPAuthCrypto.computeResponse(challenge: serverChallenge, password: "apple99")
        #expect(clientResp.count == 8)
        #expect(try ARAPAuthCrypto.verifyResponse(clientResp, forChallenge: serverChallenge, password: "apple99") == true)
        #expect(try ARAPAuthCrypto.verifyResponse(clientResp, forChallenge: serverChallenge, password: "wrongpw") == false)
        #expect(try ARAPAuthCrypto.verifyResponse(clientResp, forChallenge: clientChallenge, password: "apple99") == false)

        let serverResp = try ARAPAuthCrypto.computeResponse(challenge: clientChallenge, password: "apple99")
        #expect(try ARAPAuthCrypto.verifyResponse(serverResp, forChallenge: clientChallenge, password: "apple99") == true)
    }

    @Test("ARAPDataPacket round-trips Long DDP and expands Short DDP packets")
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
        #expect(packet.flags == ARAPConstants.flagsDataPacket)
        #expect(packet.isInternal == false)

        let decoded = try ARAPDataPacket.decode(from: packet)
        #expect(decoded.source == ddp.source)
        #expect(decoded.destination == ddp.destination)
        #expect(decoded.protocolType == ddp.protocolType)
        #expect(decoded.payload == ddp.payload)

        // Short DDP (lapType = 0x01) expands using defaultSourceNet / defaultDestNet and LAP nodes
        let shortDDP = DDPHelper.buildShortHeader(
            destination: AppleTalkAddress(network: 0, node: 0, socket: 4),
            source: AppleTalkAddress(network: 0, node: 0, socket: 140),
            protocolType: 4,
            payload: Data([0x01, 0x42])
        )
        var shortBody = Data([1, 2, ARAPConstants.lapTypeShortDDP])
        shortBody.append(shortDDP)
        let expanded = try ARAPDataPacket.decode(
            from: ARAPPacket(flags: ARAPConstants.flagsDataPacket, body: shortBody),
            defaultSourceNet: 500,
            defaultDestNet: 500
        )
        #expect(expanded.source == AppleTalkAddress(network: 500, node: 2, socket: 140))
        #expect(expanded.destination == AppleTalkAddress(network: 500, node: 1, socket: 4))
        #expect(expanded.payload == Data([0x01, 0x42]))
    }

    @Test("End-to-end dial-in: ATDT -> MNP4 -> ARAP 2.0 DES mutual auth -> AppleTalkRouter AEP Echo reply")
    func endToEndDESAuthAndRouterAEPEcho() async throws {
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
        let (serverEnd, clientEnd) = VirtualSerialEndpoint.makePair(label: "e2e-des", maxWriteChunkSize: 16)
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

        // 3. AT Modem Dial
        let connectText = try await client.dialAT("ATDT 555-0142\r")
        #expect(connectText.contains("CONNECT 57600"))

        // 4. MNP4 Link Request Negotiation
        let negotiated = try await client.negotiateMNP4()
        #expect(negotiated.maxInfoLength == 256)

        // 5. ARAP 2.0 Version Negotiation
        let srvrVerPkt = try await client.readNextARAPPacket()
        guard case .serverVersion(let sv) = try ARAPInternalMessage.decode(from: srvrVerPkt) else {
            Issue.record("Expected serverVersion")
            return
        }
        #expect(sv.highestVersion == .v2_0)
        try await client.sendARAPPacket(
            ARAPInternalMessage.clientVersion(ARAPClientVersionMessage(chosenVersion: .v2_0)).encodePacket()
        )

        // 6. Mutual DES Challenge-Response Authentication
        let challengePkt = try await client.readNextARAPPacket()
        guard case .authChallenge(let ch) = try ARAPInternalMessage.decode(from: challengePkt) else {
            Issue.record("Expected authChallenge")
            return
        }
        #expect(ch.authMethod == .desChallengeResponse)
        #expect(ch.serverName == "AfterTalk ARAP")

        let clientNonce = Data([0xCA, 0xFE, 0xBA, 0xBE, 0x01, 0x02, 0x03, 0x04])
        let clientResp = try ARAPAuthCrypto.computeResponse(challenge: ch.serverChallenge, password: "mac84")
        try await client.sendARAPPacket(
            ARAPInternalMessage.authResponse(ARAPAuthResponseMessage(
                isGuest: false,
                username: "PowerBook", // Case-insensitive match
                clientChallenge: clientNonce,
                clientResponse: clientResp
            )).encodePacket()
        )

        let authResultPkt = try await client.readNextARAPPacket()
        guard case .authResult(let authRes) = try ARAPInternalMessage.decode(from: authResultPkt) else {
            Issue.record("Expected authResult")
            return
        }
        #expect(authRes.resultCode == .ok)
        // Verify mutual server authentication!
        #expect(try ARAPAuthCrypto.verifyResponse(authRes.serverResponse, forChallenge: clientNonce, password: "mac84") == true)

        // 7. Remote Config -> START_INFO + ZONE_LIST (includes both Dial-In and Engineering!)
        try await client.sendARAPPacket(
            ARAPInternalMessage.remoteConfig(ARAPRemoteConfigMessage(preferredNode: 12)).encodePacket()
        )

        let startInfoPkt = try await client.readNextARAPPacket()
        guard case .startInfo(let startInfo) = try ARAPInternalMessage.decode(from: startInfoPkt) else {
            Issue.record("Expected startInfo")
            return
        }
        #expect(startInfo.assignedNetwork == 500)
        #expect(startInfo.assignedNode == 12)
        #expect(startInfo.serverNetwork == 500)
        #expect(startInfo.serverNode == 1)
        #expect(startInfo.defaultZone == "Dial-In")

        let zoneListPkt = try await client.readNextARAPPacket()
        guard case .zoneList(let zl) = try ARAPInternalMessage.decode(from: zoneListPkt) else {
            Issue.record("Expected zoneList")
            return
        }
        #expect(zl.isLast == true)
        #expect(zl.zones.contains("Dial-In"))
        #expect(zl.zones.contains("Engineering"))

        // 8. Send an AEP Echo Request DDP packet from dial-in Mac (500.12:130) to router (500.1:4)
        let echoPayload = Data([0x01]) + Data("ARAP-PING-1994".utf8)
        let echoReq = DDPDatagram(
            source: AppleTalkAddress(network: 500, node: 12, socket: 130),
            destination: AppleTalkAddress(network: 500, node: 1, socket: 4),
            protocolType: 4, // AEP
            payload: echoPayload
        )
        try await client.sendARAPPacket(ARAPDataPacket.encode(datagram: echoReq))

        // Wait for AEP Echo Reply (skipping any periodic RTMP broadcasts arriving on the ARAP port)
        var receivedEchoReply: DDPDatagram?
        for _ in 0..<8 {
            let pkt = try await client.readNextARAPPacket()
            if pkt.isInternal { continue }
            let ddp = try ARAPDataPacket.decode(from: pkt)
            if ddp.protocolType == 4 && ddp.payload.first == 0x02 {
                receivedEchoReply = ddp
                break
            }
        }

        let reply = try #require(receivedEchoReply)
        #expect(reply.source == AppleTalkAddress(network: 500, node: 1, socket: 4))
        #expect(reply.destination == AppleTalkAddress(network: 500, node: 12, socket: 130))
        #expect(reply.payload == Data([0x02]) + Data("ARAP-PING-1994".utf8))

        await session.stop()
        await clientEnd.close()
        await router.stop()
    }

    @Test("Wrong DES password and disallowed Guest logins are rejected cleanly")
    func authRejectionCases() async throws {
        // Case 1: Wrong password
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
            _ = try await client.readNextARAPPacket() // SRVRVERSION
            try await client.sendARAPPacket(ARAPInternalMessage.clientVersion(.init(chosenVersion: .v2_0)).encodePacket())
            let chPkt = try await client.readNextARAPPacket()
            guard case .authChallenge(let ch) = try ARAPInternalMessage.decode(from: chPkt) else {
                Issue.record("Expected authChallenge")
                return
            }
            let wrongResp = try ARAPAuthCrypto.computeResponse(challenge: ch.serverChallenge, password: "wrongpw")
            try await client.sendARAPPacket(ARAPInternalMessage.authResponse(.init(
                isGuest: false,
                username: "alice",
                clientResponse: wrongResp
            )).encodePacket())
            let resPkt = try await client.readNextARAPPacket()
            guard case .authResult(let res) = try ARAPInternalMessage.decode(from: resPkt) else {
                Issue.record("Expected authResult")
                return
            }
            #expect(res.resultCode == .invalidCredentials)
            await session.waitForCompletion()
            await clientEnd.close()
        }

        // Case 2: Guest rejected when allowGuest == false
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
            _ = try await client.readNextARAPPacket() // SRVRVERSION
            try await client.sendARAPPacket(ARAPInternalMessage.clientVersion(.init(chosenVersion: .v2_0)).encodePacket())
            _ = try await client.readNextARAPPacket() // AUTH_CHALLENGE
            try await client.sendARAPPacket(ARAPInternalMessage.authResponse(.init(isGuest: true)).encodePacket())
            let resPkt = try await client.readNextARAPPacket()
            guard case .authResult(let res) = try ARAPInternalMessage.decode(from: resPkt) else {
                Issue.record("Expected authResult")
                return
            }
            #expect(res.resultCode == .guestNotAllowed)
            await session.waitForCompletion()
            await clientEnd.close()
        }
    }

    @Test("ARAP 1.0 guest handshake sends START_INFO immediately without REMOTE_CONFIG")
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

        _ = try await client.readNextARAPPacket() // SRVRVERSION
        try await client.sendARAPPacket(ARAPInternalMessage.clientVersion(.init(chosenVersion: .v1_0)).encodePacket())
        _ = try await client.readNextARAPPacket() // AUTH_CHALLENGE
        try await client.sendARAPPacket(ARAPInternalMessage.authResponse(.init(isGuest: true)).encodePacket())

        let authResPkt = try await client.readNextARAPPacket()
        guard case .authResult(let res) = try ARAPInternalMessage.decode(from: authResPkt) else {
            Issue.record("Expected authResult")
            return
        }
        #expect(res.resultCode == .ok)

        // ARAP 1.0 proceeds straight to START_INFO + ZONE_LIST
        let startPkt = try await client.readNextARAPPacket()
        guard case .startInfo(let info) = try ARAPInternalMessage.decode(from: startPkt) else {
            Issue.record("Expected startInfo")
            return
        }
        #expect(info.assignedNetwork == ARAPConstants.defaultNetwork)
        #expect(info.assignedNode == 2)

        await session.stop()
        await clientEnd.close()
    }

    #if !os(WASI)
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

        let snap = await server.snapshot()
        #expect(snap.isRunning == true)
        #expect(snap.network == 505)
        #expect(snap.zone == "Dial-In")
        #expect((snap.tcpBoundPort ?? 0) > 0)

        await server.stop()
        let stopped = await server.snapshot()
        #expect(stopped.isRunning == false)
    }
    #endif
}
