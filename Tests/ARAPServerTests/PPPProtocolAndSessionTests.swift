// PPPProtocolAndSessionTests.swift
// ARAPServerTests
//
// Comprehensive unit & end-to-end tests for AfterTalk's pure-Swift PPP dial-in
// stack: RFC 1662 HDLC framing + 16-bit CCITT FCS + ACCM byte-stuffing,
// RFC 1661 LCP negotiation, RFC 1334 PAP, RFC 1994 CHAP-MD5, RFC 1332 / 1877
// IPCP IPv4 + DNS assignment, Dial-In Auto-Detect (`ARAP` vs `PPP`), and
// end-to-end PPP -> `MacIPGateway.UserspaceNATEngine` ICMP & TCP loopback.

import Foundation
import Synchronization
import Testing
@testable import ARAPServer
import AppleTalkCore
import MacIPGateway
#if !os(WASI)
import NIOCore
import NIOPosix
#endif

// MARK: - Helper Utilities for Deterministic PPP Test Clients

/// Minimal in-memory loopback `PPPNetworkBridge` for pure protocol tests.
actor MockPPPNetworkBridge: PPPNetworkBridge {
    var pool: PPPIPAddressPool
    var receivedIPv4: [Data] = []
    var outboundBySession: [String: @Sendable (Data) async -> Void] = [:]

    init(
        subnet: IPv4Subnet = PPPIPAddressPool.defaultSubnet,
        primaryDNS: IPv4Address = IPv4Address(1, 1, 1, 1),
        secondaryDNS: IPv4Address? = IPv4Address(8, 8, 8, 8)
    ) {
        self.pool = PPPIPAddressPool(
            subnet: subnet,
            primaryDNS: primaryDNS,
            secondaryDNS: secondaryDNS
        )
    }

    func allocateIPv4(
        sessionID: String,
        requestedIP: IPv4Address?,
        deliverOutboundIPv4: @escaping @Sendable (Data) async -> Void
    ) async -> PPPIPAssignment? {
        outboundBySession[sessionID] = deliverOutboundIPv4
        return pool.allocate(forSessionID: sessionID, requestedIP: requestedIP)
    }

    func releaseIPv4(sessionID: String) async {
        outboundBySession.removeValue(forKey: sessionID)
        pool.release(sessionID: sessionID)
    }

    func forwardInboundIPv4(_ packetData: Data, fromSessionID sessionID: String) async {
        receivedIPv4.append(packetData)
    }

    func injectOutbound(_ packetData: Data, toSessionID sessionID: String) async {
        await outboundBySession[sessionID]?(packetData)
    }

    func activeLeaseCount() -> Int {
        pool.activeLeaseCount
    }
}

/// Async buffered PPP frame reader on a `VirtualSerialEndpoint`.
actor TestPPPClientPeer {
    let endpoint: VirtualSerialEndpoint
    var framer = PPPAsyncFramer()
    private var readTask: Task<Void, Never>?
    private var incomingChunks: [Data] = []
    private var chunkWaiters: [CheckedContinuation<Data?, Never>] = []
    private var eof = false
    private var pendingFrames: [PPPFrame] = []
    private var rawAccumulator = Data()

    init(endpoint: VirtualSerialEndpoint) {
        self.endpoint = endpoint
    }

    func open() async throws {
        try await endpoint.open()
        let stream = await endpoint.incomingBytes()
        readTask = Task { [weak self] in
            for await chunk in stream {
                await self?.enqueueChunk(chunk)
            }
            await self?.markEOF()
        }
    }

    private func enqueueChunk(_ chunk: Data) {
        if !chunkWaiters.isEmpty {
            let waiter = chunkWaiters.removeFirst()
            waiter.resume(returning: chunk)
        } else {
            incomingChunks.append(chunk)
        }
    }

    private func markEOF() {
        eof = true
        let waiters = chunkWaiters
        chunkWaiters.removeAll()
        for w in waiters { w.resume(returning: nil) }
    }

    private func nextChunk() async -> Data? {
        if !incomingChunks.isEmpty {
            return incomingChunks.removeFirst()
        }
        if eof { return nil }
        return await withCheckedContinuation { cont in
            chunkWaiters.append(cont)
        }
    }

    /// Sends the first byte of a call, a flag. On a line without modem commands the server waits for it.
    func beginCall() async throws {
        try await sendRaw(Data([0x7E]))
    }

    func sendRaw(_ data: Data) async throws {
        try await endpoint.write(data)
    }

    func sendFrame(protocolID: UInt16, information: Data) async throws {
        let wire = framer.encodeFrame(protocolID: protocolID, information: information)
        try await endpoint.write(wire)
    }

    func readRawUntilContains(_ needle: String, maxChunks: Int = 20) async -> String {
        let needleData = Data(needle.utf8)
        for _ in 0..<maxChunks {
            if rawAccumulator.range(of: needleData) != nil {
                break
            }
            guard let chunk = await nextChunk() else { break }
            rawAccumulator.append(chunk)
        }
        return String(decoding: rawAccumulator, as: UTF8.self)
    }

    func nextFrame(maxReads: Int = 40) async -> PPPFrame? {
        if !pendingFrames.isEmpty {
            return pendingFrames.removeFirst()
        }
        for _ in 0..<maxReads {
            guard let chunk = await nextChunk() else { return nil }
            let decoded = framer.feed(chunk)
            if !decoded.isEmpty {
                pendingFrames.append(contentsOf: decoded)
                return pendingFrames.removeFirst()
            }
        }
        return nil
    }

    func applyNegotiatedFraming(txACCM: UInt32 = 0, rxACCM: UInt32 = 0, pfc: Bool = false, acfc: Bool = false) {
        framer.txACCM = txACCM
        framer.rxACCM = rxACCM
        framer.txProtocolCompression = pfc
        framer.txAddressControlCompression = acfc
    }
}

#if !os(WASI)
/// Minimal SwiftNIO TCP echo handler for verifying PPP -> `UserspaceNATEngine` TCP connectivity.
private final class LocalTCPEchoHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        context.writeAndFlush(data, promise: nil)
    }
}
#endif

// MARK: - Test Suite

@Suite("PPP Framing, LCP, PAP/CHAP, IPCP, Auto-Detect & NAT")
struct PPPProtocolAndSessionTests {

    // MARK: 1. RFC 1662 Async HDLC Framing, FCS-16 & Byte Stuffing

    @Test("RFC 1662 16-bit CCITT FCS and async byte stuffing round-trip across 1-byte chunks")
    func testHDLCFramingAndFCS() {
        let txFramer = PPPAsyncFramer(txACCM: 0xFFFF_FFFF, rxACCM: 0xFFFF_FFFF)
        var rxFramer = PPPAsyncFramer(txACCM: 0xFFFF_FFFF, rxACCM: 0xFFFF_FFFF)

        // Payload containing every tricky control byte: 0x00, 0x03, 0x11 (XON), 0x13 (XOFF),
        // 0x1F, 0x7D (escape), 0x7E (flag), and high bytes.
        let payload = Data([0x00, 0x01, 0x03, 0x11, 0x13, 0x1F, 0x20, 0x7D, 0x7E, 0x7F, 0xFF])
        let wire = txFramer.encodeFrame(protocolID: PPPProtocol.lcp, information: payload)

        // Verify opening and closing flags, and zero raw 0x7E or < 0x20 inside the frame body.
        #expect(wire.first == PPPConstants.flagSequence)
        #expect(wire.last == PPPConstants.flagSequence)
        let inner = wire.dropFirst().dropLast()
        for b in inner {
            #expect(b != PPPConstants.flagSequence)
            #expect(b >= 0x20)
        }

        // Feed 1 byte at a time with leading garbage and an aborted frame (`0x7D 0x7E`) before it.
        var stream = Data([0xAA, 0xBB, 0x7E, 0xFF, 0x03, 0xC0, 0x21, 0x7D, 0x7E])
        stream.append(wire)

        var decoded: [PPPFrame] = []
        for b in stream {
            decoded.append(contentsOf: rxFramer.feed(Data([b])))
        }

        #expect(decoded.count == 1)
        #expect(decoded[0].protocolID == PPPProtocol.lcp)
        #expect(decoded[0].information == payload)
        #expect(rxFramer.abortedFrameCount == 1)
        #expect(rxFramer.badFCSCount == 0)
    }

    @Test("RFC 1662 FCS corruption drops frame and LCP always escapes 0x00..0x1F even when txACCM == 0")
    func testFCSRejectionAndLCPFullACCM() {
        let txFramer = PPPAsyncFramer(
            txACCM: 0x0000_0000,
            rxACCM: 0x0000_0000,
            txProtocolCompression: true,
            txAddressControlCompression: true
        )
        var rxFramer = PPPAsyncFramer(txACCM: 0, rxACCM: 0)

        // RFC 1662 §7.1: LCP frames MUST still escape all 0x00..0x1F and skip ACFC/PFC.
        let lcpWire = txFramer.encodeFrame(protocolID: PPPProtocol.lcp, information: Data([0x01, 0x01, 0x00, 0x04]))
        for b in lcpWire.dropFirst().dropLast() {
            #expect(b >= 0x20)
        }

        // Non-LCP IPv4 frame uses ACFC + PFC + ACCM=0 -> 1-byte protocol 0x21 and no 0xFF 0x03!
        let ipWire = txFramer.encodeFrame(protocolID: PPPProtocol.ipv4, information: Data([0x45, 0x00, 0x00, 0x14]))
        #expect(ipWire[1] == 0x21) // Compressed 1-byte IPv4 protocol with ACFC
        let parsed = rxFramer.feed(ipWire)
        #expect(parsed.count == 1)
        #expect(parsed[0].protocolID == PPPProtocol.ipv4)
        #expect(parsed[0].information == Data([0x45, 0x00, 0x00, 0x14]))

        // Corrupt a single payload bit -> must be rejected by 16-bit CCITT FCS.
        var corrupted = ipWire
        corrupted[2] ^= 0x01
        let bad = rxFramer.feed(corrupted)
        #expect(bad.isEmpty)
        #expect(rxFramer.badFCSCount == 1)
    }

    // MARK: 2. Wire Codecs & RFC 1994 CHAP-MD5 Vector

    @Test("PAP, CHAP-MD5, LCP, and IPCP wire codecs round-trip cleanly")
    func testPPPWireCodecs() {
        // PAP
        let papReq = PAPPacket.authenticateRequest(identifier: 7, peerID: "powerbook", password: "secret")
        #expect(PAPPacket.decode(papReq.encode()) == papReq)
        let papAck = PAPPacket.authenticateAck(identifier: 7, message: "OK")
        #expect(PAPPacket.decode(papAck.encode()) == papAck)

        // CHAP-MD5 (RFC 1994 §4.1: MD5(id || secret || challenge))
        let challenge = Data([0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80])
        let digest = CHAPMD5.computeResponse(identifier: 0x01, secret: "mysecret", challenge: challenge)
        #expect(digest.count == 16)
        #expect(CHAPMD5.verify(response: digest, identifier: 0x01, secret: "mysecret", challenge: challenge))
        #expect(!CHAPMD5.verify(response: digest, identifier: 0x01, secret: "wrong", challenge: challenge))

        let chapResp = CHAPPacket.response(identifier: 0x01, value: digest, name: "alice")
        #expect(CHAPPacket.decode(chapResp.encode()) == chapResp)

        // IPCP options
        let opts = [
            IPCPOptionCodec.ipAddress(IPv4Address(192, 168, 200, 10)),
            IPCPOptionCodec.primaryDNS(IPv4Address(1, 1, 1, 1)),
            IPCPOptionCodec.secondaryDNS(IPv4Address(8, 8, 8, 8)),
        ]
        let decodedOpts = PPPConfigOption.decodeList(PPPConfigOption.encodeList(opts))
        #expect(decodedOpts == opts)
    }

    // MARK: 3. Dial-In Auto-Detection (MNP4/AR2 vs PPP)

    @Test("DialInProtocolDetector cleanly distinguishes PPP 0x7E, Apple AR2 0x01 0x1B 0x02, and standard MNP4 0x16 0x10 0x02")
    func testProtocolAutoDetector() {
        // 1. PPP after leading CRLF noise
        var d1 = DialInProtocolDetector()
        let pppHit = d1.feed(Data([0x0D, 0x0A, 0x7E, 0xFF, 0x7D, 0x23, 0xC0, 0x21]))
        #expect(pppHit?.protocolKind == .ppp)
        #expect(pppHit?.replayBytes == Data([0x7E, 0xFF, 0x7D, 0x23, 0xC0, 0x21]))

        // 2. Apple OTLib$AR2 (0x01 0x1B 0x02) delivered byte-by-byte
        var d2 = DialInProtocolDetector()
        #expect(d2.feed(Data([0x01])) == nil)
        #expect(d2.feed(Data([0x1B])) == nil)
        let ar2Hit = d2.feed(Data([0x02, 0x1D, 0x01]))
        #expect(ar2Hit?.protocolKind == .arap)
        #expect(ar2Hit?.replayBytes == Data([0x01, 0x1B, 0x02, 0x1D, 0x01]))

        // 3. Standard ITU-T V.42 MNP4 (0x16 0x10 0x02) delivered byte-by-byte
        var d3 = DialInProtocolDetector()
        #expect(d3.feed(Data([0x16])) == nil)
        #expect(d3.feed(Data([0x10])) == nil)
        let mnpHit = d3.feed(Data([0x02, 0x1D, 0x01]))
        #expect(mnpHit?.protocolKind == .arap)
        #expect(mnpHit?.replayBytes == Data([0x16, 0x10, 0x02, 0x1D, 0x01]))
    }

    @Test("ATModemResponder auto-detects raw PPP 0x7E and standard MNP4 0x16 0x10 0x02 in null-modem mode")
    func testATModemDirectPPPAndMNP4Detection() {
        var pppModem = ATModemResponder(mode: .nullModemEmulator, advertisedBaudRate: 57_600)
        let pppStep = pppModem.feed(Data([0x7E, 0xFF, 0x7D, 0x23]))
        #expect(pppStep.enteredDataMode == true)
        #expect(pppStep.trailingDataBytes == Data([0x7E, 0xFF, 0x7D, 0x23]))

        var mnpModem = ATModemResponder(mode: .nullModemEmulator, advertisedBaudRate: 57_600)
        let mnpStep = mnpModem.feed(Data([0x16, 0x10, 0x02, 0x04]))
        #expect(mnpStep.enteredDataMode == true)
        #expect(mnpStep.trailingDataBytes == Data([0x16, 0x10, 0x02, 0x04]))
    }

    // MARK: 4. Full LCP + PAP + IPCP + Echo + Protocol-Reject Session

    @Test("PPPSession completes LCP (with CHAP->PAP fallback), PAP auth, IPCP IP/DNS assignment, Echo-Reply, and Protocol-Reject")
    func testPPPSessionLCPPAPIPCPFlow() async throws {
        let (serverEnd, clientEnd) = VirtualSerialEndpoint.makePair(label: "ppp-pap")
        let bridge = MockPPPNetworkBridge(
            subnet: IPv4Subnet(cidr: "192.168.200.0/24")!,
            primaryDNS: IPv4Address(1, 1, 1, 1),
            secondaryDNS: IPv4Address(8, 8, 8, 8)
        )
        let cfg = PPPSessionConfiguration(
            serverName: "AfterTalk PPP",
            authPolicy: ARAPAuthPolicy(
                allowGuest: false,
                users: [ARAPUserAccount(username: "quadra", password: "macintosh")]
            ),
            authMode: .auto, // Proposes CHAP-MD5 first; we'll Nak it with PAP to test fallback!
            modemMode: .directRawMNP4,
            restartTimerMilliseconds: 30_000
        )
        let published = Mutex<[ARAPClientSnapshot]>([])
        let session = PPPSession(
            id: "sess-pap", stream: serverEnd, configuration: cfg, networkBridge: bridge,
            onUpdate: { snapshot in published.withLock { $0.append(snapshot) } }
        )
        let peer = TestPPPClientPeer(endpoint: clientEnd)

        try await peer.open()
        try await session.start()
        try await peer.beginCall()

        // 1. Server sends initial LCP Configure-Request proposing CHAP-MD5.
        let srvLcp1 = try #require(await peer.nextFrame())
        #expect(srvLcp1.protocolID == PPPProtocol.lcp)
        let srvLcp1Pkt = try #require(PPPControlPacket.decode(srvLcp1.information))
        #expect(srvLcp1Pkt.code == .configureRequest)
        let srvOpts1 = try #require(PPPConfigOption.decodeList(srvLcp1Pkt.data))
        let proposedAuth1 = srvOpts1.first { $0.type == LCPOptionType.authenticationProtocol.rawValue }
        #expect(proposedAuth1.flatMap { LCPAuthProtocol.decode(value: $0.value) } == .chapMD5)

        // Client Naks Auth-Protocol requesting PAP instead of CHAP-MD5 (MacPPP compatibility).
        let nakPkt = PPPControlPacket(
            code: .configureNak,
            identifier: srvLcp1Pkt.identifier,
            data: LCPAuthProtocol.pap.toConfigOption().encode()
        )
        try await peer.sendFrame(protocolID: PPPProtocol.lcp, information: nakPkt.encode())

        // Server re-sends LCP Configure-Request proposing PAP.
        let srvLcp2 = try #require(await peer.nextFrame())
        let srvLcp2Pkt = try #require(PPPControlPacket.decode(srvLcp2.information))
        #expect(srvLcp2Pkt.code == .configureRequest)
        let srvOpts2 = try #require(PPPConfigOption.decodeList(srvLcp2Pkt.data))
        let proposedAuth2 = srvOpts2.first { $0.type == LCPOptionType.authenticationProtocol.rawValue }
        #expect(proposedAuth2.flatMap { LCPAuthProtocol.decode(value: $0.value) } == .pap)

        // Client Acks server's LCP Configure-Request and sends its own LCP Configure-Request.
        let ackSrvLcp = PPPControlPacket(code: .configureAck, identifier: srvLcp2Pkt.identifier, data: srvLcp2Pkt.data)
        try await peer.sendFrame(protocolID: PPPProtocol.lcp, information: ackSrvLcp.encode())

        let clientLcpOpts = PPPConfigOption.encodeList([
            LCPOptionCodec.accm(0x0000_0000),
            LCPOptionCodec.magicNumber(0x1122_3344),
            LCPOptionCodec.pfc(),
            LCPOptionCodec.acfc(),
        ])
        try await peer.sendFrame(
            protocolID: PPPProtocol.lcp,
            information: PPPControlPacket(code: .configureRequest, identifier: 10, data: clientLcpOpts).encode()
        )

        let peerLcpAck = try #require(await peer.nextFrame())
        let peerLcpAckPkt = try #require(PPPControlPacket.decode(peerLcpAck.information))
        #expect(peerLcpAckPkt.code == .configureAck)
        #expect(peerLcpAckPkt.identifier == 10)

        await peer.applyNegotiatedFraming(txACCM: 0, rxACCM: 0, pfc: true, acfc: true)

        // 2. LCP Echo-Request -> Echo-Reply and CCP Protocol-Reject checks.
        let echoReq = PPPControlPacket.echo(isReply: false, identifier: 42, magicNumber: 0x1122_3344, payload: Data("ping".utf8))
        try await peer.sendFrame(protocolID: PPPProtocol.lcp, information: echoReq.encode())
        let echoReplyFrame = try #require(await peer.nextFrame())
        let echoReplyPkt = try #require(PPPControlPacket.decode(echoReplyFrame.information))
        #expect(echoReplyPkt.code == .echoReply)
        #expect(echoReplyPkt.identifier == 42)
        #expect(Data(echoReplyPkt.data.dropFirst(4)) == Data("ping".utf8))

        // Unsupported CCP (0x80FD) -> LCP Protocol-Reject.
        try await peer.sendFrame(protocolID: PPPProtocol.ccp, information: Data([0x01, 0x01, 0x00, 0x04]))
        let protoRejFrame = try #require(await peer.nextFrame())
        #expect(protoRejFrame.protocolID == PPPProtocol.lcp)
        let protoRejPkt = try #require(PPPControlPacket.decode(protoRejFrame.information))
        #expect(protoRejPkt.code == .protocolReject)
        #expect(protoRejPkt.data.prefix(2) == Data([0x80, 0xFD]))

        // 3. PAP Authenticate-Request -> Authenticate-Ack.
        let papReq = PAPPacket.authenticateRequest(identifier: 1, peerID: "Quadra", password: "macintosh")
        try await peer.sendFrame(protocolID: PPPProtocol.pap, information: papReq.encode())

        let papAckFrame = try #require(await peer.nextFrame())
        #expect(papAckFrame.protocolID == PPPProtocol.pap)
        if case .authenticateAck(let id, _) = PAPPacket.decode(papAckFrame.information) {
            #expect(id == 1)
        } else {
            Issue.record("Expected PAP Authenticate-Ack")
        }

        // 4. IPCP: Server proposes gateway 192.168.200.1; Client proposes VJ + 0.0.0.0 + DNS 0.0.0.0.
        let srvIPCP = try #require(await peer.nextFrame())
        #expect(srvIPCP.protocolID == PPPProtocol.ipcp)
        let srvIPCPPkt = try #require(PPPControlPacket.decode(srvIPCP.information))
        #expect(srvIPCPPkt.code == .configureRequest)
        try await peer.sendFrame(
            protocolID: PPPProtocol.ipcp,
            information: PPPControlPacket(code: .configureAck, identifier: srvIPCPPkt.identifier, data: srvIPCPPkt.data).encode()
        )

        // First client IPCP req includes Van Jacobson compression -> server rejects Option 2.
        let vjOpt = PPPConfigOption(type: IPCPOptionType.ipCompressionProtocol.rawValue, value: Data([0x00, 0x2D, 0x0F, 0x01]))
        let clientIPCP1 = PPPConfigOption.encodeList([
            vjOpt,
            IPCPOptionCodec.ipAddress(.zero),
            IPCPOptionCodec.primaryDNS(.zero),
            IPCPOptionCodec.secondaryDNS(.zero),
        ])
        try await peer.sendFrame(
            protocolID: PPPProtocol.ipcp,
            information: PPPControlPacket(code: .configureRequest, identifier: 1, data: clientIPCP1).encode()
        )
        let ipcpRejFrame = try #require(await peer.nextFrame())
        let ipcpRejPkt = try #require(PPPControlPacket.decode(ipcpRejFrame.information))
        #expect(ipcpRejPkt.code == .configureReject)
        #expect(PPPConfigOption.decodeList(ipcpRejPkt.data) == [vjOpt])

        // Second client IPCP req drops VJ, still requests 0.0.0.0 -> server Naks with assigned IP + DNS!
        let clientIPCP2 = PPPConfigOption.encodeList([
            IPCPOptionCodec.ipAddress(.zero),
            IPCPOptionCodec.primaryDNS(.zero),
            IPCPOptionCodec.secondaryDNS(.zero),
        ])
        try await peer.sendFrame(
            protocolID: PPPProtocol.ipcp,
            information: PPPControlPacket(code: .configureRequest, identifier: 2, data: clientIPCP2).encode()
        )
        let ipcpNakFrame = try #require(await peer.nextFrame())
        let ipcpNakPkt = try #require(PPPControlPacket.decode(ipcpNakFrame.information))
        #expect(ipcpNakPkt.code == .configureNak)
        let nakOpts = try #require(PPPConfigOption.decodeList(ipcpNakPkt.data))
        #expect(nakOpts == [
            IPCPOptionCodec.ipAddress(IPv4Address(192, 168, 200, 10)),
            IPCPOptionCodec.primaryDNS(IPv4Address(1, 1, 1, 1)),
            IPCPOptionCodec.secondaryDNS(IPv4Address(8, 8, 8, 8)),
        ])

        // Third client IPCP req echoes server's Nak values -> server Acks and opens IPCP!
        try await peer.sendFrame(
            protocolID: PPPProtocol.ipcp,
            information: PPPControlPacket(code: .configureRequest, identifier: 3, data: ipcpNakPkt.data).encode()
        )
        let ipcpAckFrame = try #require(await peer.nextFrame())
        let ipcpAckPkt = try #require(PPPControlPacket.decode(ipcpAckFrame.information))
        #expect(ipcpAckPkt.code == .configureAck)

        // The server opens IPCP only after it has sent the ack. It handles frames in order, so its
        // answer to an echo means that it is done with that.
        try await peer.sendFrame(
            protocolID: PPPProtocol.lcp,
            information: PPPControlPacket(code: .echoRequest, identifier: 43, data: Data([0, 0, 0, 0])).encode()
        )
        let secondEcho = try #require(await peer.nextFrame())
        #expect(PPPControlPacket.decode(secondEcho.information)?.code == .echoReply)

        let snap = await session.snapshot()
        #expect(snap.phase == .active)
        #expect(snap.dialInProtocol == .ppp)
        #expect(snap.username == "quadra")
        #expect(snap.authMethod == "PAP")
        #expect(snap.assignedIPv4 == IPv4Address(192, 168, 200, 10))
        #expect(snap.addressDisplay == "192.168.200.10")

        // The traffic is published, but not for each packet.
        let before = published.withLock { $0.count }
        for _ in 0..<50 { try await peer.sendFrame(protocolID: PPPProtocol.ipv4, information: Data(count: 20)) }
        await bridge.injectOutbound(Data(count: 30), toSessionID: "sess-pap")
        #expect(await peer.nextFrame()?.protocolID == PPPProtocol.ipv4)
        var last = published.withLock { $0.last }
        let end = ContinuousClock.now + .seconds(30)
        while last?.rxPackets != 50 || last?.txPackets != 1, ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(20))
            last = published.withLock { $0.last }
        }
        #expect(last?.rxPackets == 50 && last?.rxBytes == 1000)
        #expect(last?.txPackets == 1 && last?.txBytes == 30)
        #expect(published.withLock { $0.count } - before < 25)

        // 5. Terminate-Request -> Terminate-Ack & lease released.
        try await peer.sendFrame(
            protocolID: PPPProtocol.lcp,
            information: PPPControlPacket(code: .terminateRequest, identifier: 99).encode()
        )
        let termAck = try #require(await peer.nextFrame())
        #expect(PPPControlPacket.decode(termAck.information)?.code == .terminateAck)
        await session.waitForCompletion()
        #expect(await bridge.activeLeaseCount() == 0)
    }

    // MARK: 5. CHAP-MD5 Authentication (Valid & Invalid)

    @Test("PPPSession enforces CHAP-MD5 authentication and rejects invalid secrets")
    func testPPPSessionCHAPAuth() async throws {
        let (serverEnd, clientEnd) = VirtualSerialEndpoint.makePair(label: "ppp-chap")
        let bridge = MockPPPNetworkBridge()
        let cfg = PPPSessionConfiguration(
            serverName: "AfterTalk CHAP",
            authPolicy: ARAPAuthPolicy(
                allowGuest: false,
                users: [ARAPUserAccount(username: "se30", password: "topsecret")]
            ),
            authMode: .chap,
            modemMode: .directRawMNP4,
            restartTimerMilliseconds: 30_000
        )
        let session = PPPSession(id: "sess-chap", stream: serverEnd, configuration: cfg, networkBridge: bridge)
        let peer = TestPPPClientPeer(endpoint: clientEnd)

        try await peer.open()
        try await session.start()
        try await peer.beginCall()

        // Complete LCP handshake
        let srvLcp = try #require(await peer.nextFrame())
        let srvLcpPkt = try #require(PPPControlPacket.decode(srvLcp.information))
        try await peer.sendFrame(
            protocolID: PPPProtocol.lcp,
            information: PPPControlPacket(code: .configureAck, identifier: srvLcpPkt.identifier, data: srvLcpPkt.data).encode()
        )
        try await peer.sendFrame(
            protocolID: PPPProtocol.lcp,
            information: PPPControlPacket(code: .configureRequest, identifier: 1, data: Data()).encode()
        )
        _ = await peer.nextFrame() // Server Configure-Ack for client LCP

        // Server sends CHAP Challenge immediately after LCP Opened.
        let chapChallengeFrame = try #require(await peer.nextFrame())
        #expect(chapChallengeFrame.protocolID == PPPProtocol.chap)
        guard case .challenge(let chapID, let challengeVal, let srvName) = CHAPPacket.decode(chapChallengeFrame.information) else {
            Issue.record("Expected CHAP Challenge")
            await session.stop(sendTerminate: false)
            return
        }
        #expect(srvName == "AfterTalk CHAP")
        #expect(challengeVal.count == 16)

        // Compute authentic RFC 1994 MD5 response and transmit CHAP Response.
        let responseMD5 = CHAPMD5.computeResponse(identifier: chapID, secret: "topsecret", challenge: challengeVal)
        let respPkt = CHAPPacket.response(identifier: chapID, value: responseMD5, name: "se30")
        try await peer.sendFrame(protocolID: PPPProtocol.chap, information: respPkt.encode())

        let chapSuccessFrame = try #require(await peer.nextFrame())
        #expect(chapSuccessFrame.protocolID == PPPProtocol.chap)
        if case .success(let succID, _) = CHAPPacket.decode(chapSuccessFrame.information) {
            #expect(succID == chapID)
        } else {
            Issue.record("Expected CHAP Success")
        }

        // Server immediately transitions to IPCP and sends its IPCP Configure-Request.
        let ipcpFrame = try #require(await peer.nextFrame())
        #expect(ipcpFrame.protocolID == PPPProtocol.ipcp)
        let snap = await session.snapshot()
        #expect(snap.username == "se30")
        #expect(snap.authMethod == "CHAP-MD5")

        await session.stop(sendTerminate: false)
    }

    // MARK: 6. End-to-End Auto-Detect (Hayes ATDT -> CONNECT -> PPP -> UserspaceNATEngine ICMP & TCP!)

    #if !os(WASI)
    @Test("DialInAutoSession auto-detects PPP after Hayes ATDT and routes ICMP + TCP end-to-end through UserspaceNATEngine")
    func testAutoDetectPPPAndUserspaceNATLoopback() async throws {
        // Start a local loopback SwiftNIO TCP echo server to test real PPP -> UserspaceNATEngine TCP flow!
        let echoGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let echoChannel = try await ServerBootstrap(group: echoGroup)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { ch in
                ch.pipeline.addHandler(LocalTCPEchoHandler())
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let echoPort = UInt16(echoChannel.localAddress!.port!)

        let natBridge = PPPNATBridge(
            subnet: IPv4Subnet(cidr: "192.168.200.0/24")!,
            primaryDNS: IPv4Address(1, 1, 1, 1),
            secondaryDNS: IPv4Address(8, 8, 8, 8),
            enableICMPProxy: true,
            hostServices: .standard(adding: [echoPort])
        )
        await natBridge.start()

        let (serverEnd, clientEnd) = VirtualSerialEndpoint.makePair(label: "auto-ppp-nat")
        let arapCfg = ARAPSessionConfiguration(
            serverName: "AfterTalk Dial-In",
            authPolicy: ARAPAuthPolicy(allowGuest: true, users: []),
            modemMode: .nullModemEmulator,
            baudRate: 57_600
        )
        let pppCfg = PPPSessionConfiguration(
            serverName: "AfterTalk Dial-In",
            authPolicy: ARAPAuthPolicy(allowGuest: true, users: []),
            authMode: .auto,
            modemMode: .nullModemEmulator,
            baudRate: 57_600,
            restartTimerMilliseconds: 30_000
        )
        let autoSession = DialInAutoSession(
            id: "auto-ppp-1",
            stream: serverEnd,
            arapConfig: arapCfg,
            pppConfig: pppCfg,
            routerBridge: nil,
            pppBridge: natBridge
        )
        let peer = TestPPPClientPeer(endpoint: clientEnd)

        try await peer.open()
        try await autoSession.start()

        // 1. Hayes AT dialing sequence (exactly like Open Transport PPP / FreePPP CCLs).
        try await peer.sendRaw(Data("ATE0\r".utf8))
        let okResp = await peer.readRawUntilContains("OK\r\n")
        #expect(okResp.contains("OK"))

        try await peer.sendRaw(Data("ATDT5551212\r".utf8))
        let connResp = await peer.readRawUntilContains("CONNECT 57600")
        #expect(connResp.contains("CONNECT 57600"))

        // 2. Client prepares to receive unescaped control bytes (matching ACCM=0 it proposes)
        //    and transmits its first PPP LCP Configure-Request (0x7E) -> triggers Auto-Detect -> PPPSession!
        await peer.applyNegotiatedFraming(txACCM: PPPConstants.defaultACCM, rxACCM: 0)
        let clientLcpReq = PPPControlPacket(
            code: .configureRequest,
            identifier: 1,
            data: PPPConfigOption.encodeList([LCPOptionCodec.accm(0), LCPOptionCodec.magicNumber(0xCAFE_BABE)])
        )
        try await peer.sendFrame(protocolID: PPPProtocol.lcp, information: clientLcpReq.encode())

        // Exchange LCP frames until both sides Ack.
        var clientAckedServerLCP = false
        var serverAckedClientLCP = false
        var serverIPCPReqPkt: PPPControlPacket?
        for _ in 0..<8 {
            guard let frame = await peer.nextFrame() else { break }
            if frame.protocolID == PPPProtocol.lcp, let pkt = PPPControlPacket.decode(frame.information) {
                if pkt.code == .configureRequest {
                    try await peer.sendFrame(
                        protocolID: PPPProtocol.lcp,
                        information: PPPControlPacket(code: .configureAck, identifier: pkt.identifier, data: pkt.data).encode()
                    )
                    clientAckedServerLCP = true
                } else if pkt.code == .configureAck {
                    serverAckedClientLCP = true
                }
            } else if frame.protocolID == PPPProtocol.ipcp, let pkt = PPPControlPacket.decode(frame.information), pkt.code == .configureRequest {
                serverIPCPReqPkt = pkt
            }
            if clientAckedServerLCP && serverAckedClientLCP && serverIPCPReqPkt != nil {
                break
            }
        }
        #expect(clientAckedServerLCP)
        #expect(serverAckedClientLCP)
        await peer.applyNegotiatedFraming(txACCM: 0, rxACCM: 0)

        let srvIPCP = try #require(serverIPCPReqPkt)
        try await peer.sendFrame(
            protocolID: PPPProtocol.ipcp,
            information: PPPControlPacket(code: .configureAck, identifier: srvIPCP.identifier, data: srvIPCP.data).encode()
        )

        // Negotiate client IP + DNS via IPCP
        let clientIPCP = PPPControlPacket(
            code: .configureRequest,
            identifier: 1,
            data: PPPConfigOption.encodeList([
                IPCPOptionCodec.ipAddress(IPv4Address(192, 168, 200, 10)),
                IPCPOptionCodec.primaryDNS(IPv4Address(1, 1, 1, 1)),
            ])
        )
        try await peer.sendFrame(protocolID: PPPProtocol.ipcp, information: clientIPCP.encode())
        let ipcpAck = try #require(await peer.nextFrame())
        #expect(ipcpAck.protocolID == PPPProtocol.ipcp)
        #expect(PPPControlPacket.decode(ipcpAck.information)?.code == .configureAck)

        let clientIP = IPv4Address(192, 168, 200, 10)
        let gatewayIP = IPv4Address(192, 168, 200, 1)

        // 3. End-to-End ICMP Echo Request to gatewayIP (192.168.200.1) over PPP -> UserspaceNATEngine!
        let icmpReq = ICMPPacket(
            type: ICMPPacket.typeEchoRequest,
            code: 0,
            identifier: 0x1234,
            sequence: 1,
            payload: Data("HelloPPP".utf8)
        )
        let ipICMP = IPv4Packet(
            identification: 1,
            ttl: 64,
            protocolNumber: IPProtocol.icmp.rawValue,
            source: clientIP,
            destination: gatewayIP,
            payload: icmpReq.serialize()
        )
        try await peer.sendFrame(protocolID: PPPProtocol.ipv4, information: ipICMP.serialize())

        let icmpReplyFrame = try #require(await peer.nextFrame())
        #expect(icmpReplyFrame.protocolID == PPPProtocol.ipv4)
        let replyIP = try #require(IPv4Packet.parse(icmpReplyFrame.information, validateChecksum: true))
        #expect(replyIP.source == gatewayIP)
        #expect(replyIP.destination == clientIP)
        let replyICMP = try #require(ICMPPacket.parse(replyIP.payload, validateChecksum: true))
        #expect(replyICMP.type == ICMPPacket.typeEchoReply)
        #expect(replyICMP.identifier == 0x1234)
        #expect(replyICMP.payload == Data("HelloPPP".utf8))

        // 4. End-to-End TCP loopback to gatewayIP:echoPort over PPP -> UserspaceNATEngine!
        let clientPort: UInt16 = 40_123
        let synTCP = TCPPacket(
            sourcePort: clientPort,
            destinationPort: echoPort,
            sequenceNumber: 1000,
            acknowledgmentNumber: 0,
            flags: [.syn],
            windowSize: 16_384,
            options: TCPPacket.mssOptionData(1460)
        )
        let synIP = IPv4Packet(
            identification: 2,
            ttl: 64,
            protocolNumber: IPProtocol.tcp.rawValue,
            source: clientIP,
            destination: gatewayIP,
            payload: synTCP.serialize(sourceIP: clientIP, destinationIP: gatewayIP)
        )
        try await peer.sendFrame(protocolID: PPPProtocol.ipv4, information: synIP.serialize())

        // Expect SYN-ACK from UserspaceNATEngine
        let synAckFrame = try #require(await peer.nextFrame())
        #expect(synAckFrame.protocolID == PPPProtocol.ipv4)
        let synAckIP = try #require(IPv4Packet.parse(synAckFrame.information, validateChecksum: true))
        let synAckTCP = try #require(TCPPacket.parse(synAckIP.payload, sourceIP: synAckIP.source, destinationIP: synAckIP.destination, validateChecksum: true))
        #expect(synAckTCP.flags.contains(.syn))
        #expect(synAckTCP.flags.contains(.ack))
        #expect(synAckTCP.acknowledgmentNumber == 1001)
        // PPP uses larger MSS (1460) than MacIP's 536!
        #expect((synAckTCP.mssOption ?? 0) == 1460)

        // Send ACK + HTTP-like payload through PPP -> UserspaceNATEngine -> LocalTCPEchoHandler
        let testMessage = Data("GET /retro HTTP/1.0\r\n\r\n".utf8)
        let dataTCP = TCPPacket(
            sourcePort: clientPort,
            destinationPort: echoPort,
            sequenceNumber: 1001,
            acknowledgmentNumber: synAckTCP.sequenceNumber &+ 1,
            flags: [.ack, .psh],
            windowSize: 16_384,
            payload: testMessage
        )
        let dataIP = IPv4Packet(
            identification: 3,
            ttl: 64,
            protocolNumber: IPProtocol.tcp.rawValue,
            source: clientIP,
            destination: gatewayIP,
            payload: dataTCP.serialize(sourceIP: clientIP, destinationIP: gatewayIP)
        )
        try await peer.sendFrame(protocolID: PPPProtocol.ipv4, information: dataIP.serialize())

        // Collect echoed TCP payload from UserspaceNATEngine back over PPP!
        var echoed = Data()
        for _ in 0..<6 {
            guard let frame = await peer.nextFrame() else { break }
            guard frame.protocolID == PPPProtocol.ipv4,
                  let pkt = IPv4Packet.parse(frame.information, validateChecksum: true),
                  pkt.protocolNumber == IPProtocol.tcp.rawValue,
                  let seg = TCPPacket.parse(pkt.payload, sourceIP: pkt.source, destinationIP: pkt.destination, validateChecksum: true) else {
                continue
            }
            if !seg.payload.isEmpty {
                echoed.append(seg.payload)
                if echoed.count >= testMessage.count { break }
            }
        }
        #expect(echoed == testMessage)

        let snap = await autoSession.snapshot()
        #expect(snap.dialInProtocol == .ppp)
        #expect(snap.rxBytes > 0)
        #expect(snap.txBytes > 0)

        await autoSession.stop()
        await natBridge.stop()
        try? await echoChannel.close().get()
        try? await echoGroup.shutdownGracefully()
    }

    @Test("A ping in fragments is answered, in packets that fit the link", .timeLimit(.minutes(1)))
    func fragmentedPing() async throws {
        let bridge = PPPNATBridge()
        let (packets, continuation) = AsyncStream<Data>.makeStream()
        let caller = try #require(
            await bridge.allocateIPv4(sessionID: "caller", requestedIP: nil) { continuation.yield($0) }
        )
        let data = Data((0..<4000).map { UInt8(truncatingIfNeeded: $0 * 7) })
        let request = IPv4Packet(
            identification: 6, protocolNumber: 1, source: caller.clientIP, destination: caller.gatewayIP,
            payload: ICMPPacket(type: 8, identifier: 6, sequence: 1, payload: data).serialize()
        )
        for fragment in request.fragment(mtu: 1500) {
            await bridge.forwardInboundIPv4(fragment, fromSessionID: "caller")
        }
        var reassembler = IPv4Reassembler()
        var answer: IPv4Packet?
        for await packet in packets {
            #expect(packet.count <= 1500)
            answer = reassembler.process(try #require(IPv4Packet.parse(packet)))
            if answer != nil { break }
        }
        let reply = try #require(answer.flatMap { ICMPPacket.parse($0.payload) })
        #expect(reply.type == ICMPPacket.typeEchoReply)
        #expect(reply.payload == data)
        await bridge.stop()
    }

    @Test("PPPNATBridge maps virtual gatewayIP HTTP TCP requests to host 127.0.0.1 and replies with gatewayIP source")
    func testPPPNATBridgeGatewayIPLoopbackHTTP() async throws {
        final class LocalHTTPResponderHandler: ChannelInboundHandler, @unchecked Sendable {
            typealias InboundIn = ByteBuffer
            typealias OutboundOut = ByteBuffer

            private var requestBytes = Data()
            private var sent = false

            func channelRead(context: ChannelHandlerContext, data: NIOAny) {
                var buf = unwrapInboundIn(data)
                if let bytes = buf.readBytes(length: buf.readableBytes) {
                    requestBytes.append(contentsOf: bytes)
                }
                guard !sent, requestBytes.range(of: Data("\r\n\r\n".utf8)) != nil else { return }
                sent = true
                let body = "PPP Gateway Retro Proxy OK"
                let resp = "HTTP/1.0 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                var out = context.channel.allocator.buffer(capacity: resp.utf8.count)
                out.writeString(resp)
                let channel = context.channel
                context.writeAndFlush(wrapOutboundOut(out)).whenComplete { _ in
                    channel.close(promise: nil)
                }
            }
        }

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let httpServer = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { ch in
                ch.pipeline.addHandler(LocalHTTPResponderHandler())
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let httpPort = UInt16(httpServer.localAddress!.port!)

        let natBridge = PPPNATBridge(
            subnet: IPv4Subnet(cidr: "192.168.223.0/24")!,
            primaryDNS: IPv4Address(1, 1, 1, 1),
            secondaryDNS: IPv4Address(8, 8, 8, 8),
            enableICMPProxy: false,
            hostServices: .standard(adding: [httpPort])
        )
        await natBridge.start()

        let (outStream, outCont) = AsyncStream<Data>.makeStream()
        var outIter = outStream.makeAsyncIterator()

        let assignment = try #require(
            await natBridge.allocateIPv4(sessionID: "ppp-gw-http", requestedIP: nil) { packet in
                outCont.yield(packet)
            }
        )
        let clientIP = assignment.clientIP
        let gatewayIP = assignment.gatewayIP
        #expect(gatewayIP == IPv4Address(192, 168, 223, 1))

        defer {
            outCont.finish()
            Task {
                await natBridge.releaseIPv4(sessionID: "ppp-gw-http")
                await natBridge.stop()
                try? await httpServer.close().get()
                try? await group.shutdownGracefully()
            }
        }

        let clientPort: UInt16 = 44_321
        var clientSeq: UInt32 = 5_000

        func sendClientTCP(flags: TCPFlags, ack: UInt32, options: Data = Data(), payload: Data = Data()) async {
            let tcp = TCPPacket(
                sourcePort: clientPort,
                destinationPort: httpPort,
                sequenceNumber: clientSeq,
                acknowledgmentNumber: ack,
                flags: flags,
                windowSize: 16_384,
                options: options,
                payload: payload
            )
            let ip = IPv4Packet(
                identification: UInt16.random(in: 1...60_000),
                ttl: 64,
                protocolNumber: IPProtocol.tcp.rawValue,
                source: clientIP,
                destination: gatewayIP,
                payload: tcp.serialize(sourceIP: clientIP, destinationIP: gatewayIP)
            )
            await natBridge.forwardInboundIPv4(ip.serialize(), fromSessionID: "ppp-gw-http")
        }

        // SYN -> gatewayIP:<httpPort>
        await sendClientTCP(flags: [.syn], ack: 0, options: TCPPacket.mssOptionData(1460))
        clientSeq &+= 1

        let synAckData = try #require(await outIter.next())
        let synAckIP = try #require(IPv4Packet.parse(synAckData, validateChecksum: true))
        #expect(synAckIP.source == gatewayIP)
        #expect(synAckIP.destination == clientIP)
        let synAckTCP = try #require(TCPPacket.parse(synAckIP.payload, sourceIP: gatewayIP, destinationIP: clientIP, validateChecksum: true))
        #expect(synAckTCP.flags.contains(.syn))
        #expect(synAckTCP.flags.contains(.ack))
        #expect(synAckTCP.acknowledgmentNumber == clientSeq)

        var serverSeq = synAckTCP.sequenceNumber &+ 1
        let httpReq = Data("GET http://classic.mac/ HTTP/1.0\r\nHost: classic.mac\r\n\r\n".utf8)
        await sendClientTCP(flags: [.ack, .psh], ack: serverSeq, payload: httpReq)
        clientSeq &+= UInt32(httpReq.count)

        var responseData = Data()
        for _ in 0..<10 {
            guard let pktData = await outIter.next() else { break }
            let ip = try #require(IPv4Packet.parse(pktData, validateChecksum: true))
            #expect(ip.source == gatewayIP)
            #expect(ip.destination == clientIP)
            let seg = try #require(TCPPacket.parse(ip.payload, sourceIP: gatewayIP, destinationIP: clientIP, validateChecksum: true))
            if !seg.payload.isEmpty && seg.sequenceNumber == serverSeq {
                responseData.append(seg.payload)
                serverSeq &+= UInt32(seg.payload.count)
                await sendClientTCP(flags: [.ack], ack: serverSeq)
            }
            if seg.flags.contains(.fin) {
                serverSeq &+= 1
                await sendClientTCP(flags: [.fin, .ack], ack: serverSeq)
                break
            }
        }
        let responseText = String(decoding: responseData, as: UTF8.self)
        #expect(responseText.contains("HTTP/1.0 200 OK"))
        #expect(responseText.contains("PPP Gateway Retro Proxy OK"))
    }
    #endif
}

#if !os(WASI)
@Suite("PPP callers")
struct PPPCallerFirewallTests {
    @Test("An attack from one caller does not reach another")
    func attacksBetweenCallers() async throws {
        let bridge = PPPNATBridge(subnet: IPv4Subnet(cidr: "192.168.200.0/24")!), log = PacketFirewallLog()
        await bridge.setFirewallLog(log)
        let (arrivals, arrived) = AsyncStream.makeStream(of: Data.self)
        let a = try #require(await bridge.allocateIPv4(sessionID: "a", requestedIP: nil) { _ in }).clientIP
        let b = try #require(await bridge.allocateIPv4(sessionID: "b", requestedIP: nil) { arrived.yield($0) }).clientIP
        func ping(offset: Int) -> Data {
            IPv4Packet(
                identification: 1, fragmentOffsetBytes: offset, protocolNumber: IPProtocol.icmp.rawValue, source: a, destination: b,
                payload: ICMPPacket(type: ICMPPacket.typeEchoRequest, identifier: 1, sequence: 1, payload: Data(count: 32)).serialize()
            ).serialize()
        }
        await bridge.forwardInboundIPv4(ping(offset: 65_504), fromSessionID: "a")
        await bridge.forwardInboundIPv4(ping(offset: 0), fromSessionID: "a")
        var iterator = arrivals.makeAsyncIterator()
        #expect(await iterator.next() == ping(offset: 0))
        #expect(log.snapshot().map(\.rule) == [.pingOfDeath])
        await bridge.stop()
    }
}
#endif
