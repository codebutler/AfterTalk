// WebBridgeTests.swift
// WebBridgeTests
//
// Comprehensive unit and integration tests for `Libraries/WebBridge`:
// 1. Virtual Ethernet Hub broadcast, unicast MAC learning/isolation, and room isolation
// 2. LToUDP & AURP ↔ EtherTalk Phase 2 encapsulation/decapsulation, AARP proxy, lapENQ defense
// 3. StaticFileResolver MIME types, WASM override, and canonical path-traversal/symlink protection
// 4. Live SwiftNIO HTTP + RFC 6455 WebSocket binary frame relay between two clients + LToUDP bus

import Foundation
import Testing
import AppleTalkCore
import WebBridge
#if !os(WASI)
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket
#endif

// MARK: - Helpers

private func sampleEtherTalkFrame(
    dst: MacAddress,
    src: MacAddress,
    srcAddr: AppleTalkAddress = AppleTalkAddress(network: 65280, node: 42, socket: 128),
    dstAddr: AppleTalkAddress = AppleTalkAddress(network: 65280, node: 0xFF, socket: 2),
    protocolType: UInt8 = DDPConstants.protocolNBP,
    payload: Data = Data([0x21, 0x07, 0x01, 0x02, 0x03])
) -> Data {
    let ddp = DDPHelper.buildLongHeader(
        destination: dstAddr,
        source: srcAddr,
        protocolType: protocolType,
        payload: payload
    )
    return EtherTalkFramer.buildAppleTalkFrame(destination: dst, source: src, payload: ddp)
}

private final class FrameCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [Data] = []
    private var waiters: [CheckedContinuation<Data, Never>] = []

    func push(_ data: Data) {
        let waiter: CheckedContinuation<Data, Never>? = lock.withLock {
            if !waiters.isEmpty {
                return waiters.removeFirst()
            }
            frames.append(data)
            return nil
        }
        waiter?.resume(returning: data)
    }

    func snapshot() -> [Data] {
        lock.withLock { frames }
    }

    func nextFrame() async -> Data {
        await withCheckedContinuation { cont in
            let existing: Data? = lock.withLock {
                if !frames.isEmpty {
                    return frames.removeFirst()
                }
                waiters.append(cont)
                return nil
            }
            if let existing {
                cont.resume(returning: existing)
            }
        }
    }
}

// MARK: - 1. Virtual Ethernet Hub Tests

@Suite("VirtualEthernetHub")
struct VirtualEthernetHubTests {
    @Test("Multicast frames flood to all other ports without echoing to sender")
    func multicastBroadcastNoEcho() async {
        let hub = VirtualEthernetHub(name: "test")
        let rxA = FrameCollector()
        let rxB = FrameCollector()
        let rxC = FrameCollector()

        let portA = await hub.attach(label: "A") { rxA.push($0) }
        _ = await hub.attach(label: "B") { rxB.push($0) }
        _ = await hub.attach(label: "C") { rxC.push($0) }

        let macA = MacAddress(bytes: [0x02, 0x00, 0x00, 0x00, 0x00, 0x0A])
        let frame = sampleEtherTalkFrame(dst: EtherTalkConstants.broadcastMac, src: macA)

        await hub.forward(frame, from: portA)

        #expect(rxA.snapshot().isEmpty)
        #expect(rxB.snapshot() == [frame])
        #expect(rxC.snapshot() == [frame])

        let stats = await hub.stats()
        #expect(stats.portCount == 3)
        #expect(stats.learnedMACCount == 1)
        #expect(stats.framesReceived == 1)
        #expect(stats.framesDelivered == 2)
    }

    @Test("Learned unicast MAC isolates traffic to target port only")
    func unicastMACLearningAndIsolation() async {
        let hub = VirtualEthernetHub(name: "unicast")
        let rxA = FrameCollector()
        let rxB = FrameCollector()
        let rxC = FrameCollector()

        let portA = await hub.attach(label: "A") { rxA.push($0) }
        let portB = await hub.attach(label: "B") { rxB.push($0) }
        _ = await hub.attach(label: "C") { rxC.push($0) }

        let macA = MacAddress(bytes: [0x02, 0x00, 0x00, 0x00, 0x00, 0x11])
        let macB = MacAddress(bytes: [0x02, 0x00, 0x00, 0x00, 0x00, 0x22])

        // Station B announces itself via broadcast so the hub learns macB -> portB.
        let announceB = sampleEtherTalkFrame(dst: EtherTalkConstants.broadcastMac, src: macB)
        await hub.forward(announceB, from: portB)
        #expect(rxA.snapshot().count == 1)
        #expect(rxC.snapshot().count == 1)

        // Station A sends a unicast frame directly to macB; C must NOT receive it.
        let unicastAB = sampleEtherTalkFrame(dst: macB, src: macA, payload: Data("secret-afp".utf8))
        await hub.forward(unicastAB, from: portA)

        #expect(rxB.snapshot() == [unicastAB])
        #expect(rxC.snapshot().count == 1) // Still only the earlier broadcast
    }

    @Test("Invalid undersized and oversized frames are dropped and counted")
    func invalidFramesDropped() async {
        let hub = VirtualEthernetHub()
        let rxB = FrameCollector()
        let portA = await hub.attach(label: "A") { _ in }
        _ = await hub.attach(label: "B") { rxB.push($0) }

        await hub.forward(Data([0x01, 0x02, 0x03]), from: portA) // < 14 bytes
        await hub.forward(Data(repeating: 0xAA, count: 3000), from: portA) // > 2048 bytes

        #expect(rxB.snapshot().isEmpty)
        let stats = await hub.stats()
        #expect(stats.framesDropped == 2)
        #expect(stats.framesDelivered == 0)
    }

    @Test("VirtualHubRegistry isolates named hubs and sanitizes invalid hub names")
    func hubRegistryIsolation() async {
        let registry = VirtualHubRegistry()
        #expect(VirtualHubRegistry.sanitizeHubName("Lab_1-Test") == "lab_1-test")
        #expect(VirtualHubRegistry.sanitizeHubName("../escape") == "default")
        #expect(VirtualHubRegistry.sanitizeHubName("") == "default")

        let hub1 = await registry.hub(named: "room1")
        let hub2 = await registry.hub(named: "room2")
        let rx1 = FrameCollector()
        let rx2 = FrameCollector()

        let p1 = await hub1.attach(label: "p1") { _ in }
        _ = await hub1.attach(label: "p1b") { rx1.push($0) }
        _ = await hub2.attach(label: "p2") { rx2.push($0) }

        let frame = sampleEtherTalkFrame(
            dst: EtherTalkConstants.broadcastMac,
            src: MacAddress(bytes: [0x02, 0x11, 0x22, 0x33, 0x44, 0x55])
        )
        await hub1.forward(frame, from: p1)

        #expect(rx1.snapshot() == [frame])
        #expect(rx2.snapshot().isEmpty)
    }
}

// MARK: - 2. LToUDP & AURP Framing & Translation Tests

@Suite("WebBridgeFraming")
struct WebBridgeFramingTests {
    @Test("EtherTalk Long DDP encapsulates cleanly to LToUDP and decapsulates back")
    func etherTalkToLToUDPRoundTrip() async throws {
        let translator = LToUDPEtherTalkTranslator(senderID: 0x11223344, preferShortDDP: false)
        let browserMAC = MacAddress(bytes: [0x02, 0x41, 0x54, 0x00, 0x00, 0x01])
        let srcAddr = AppleTalkAddress(network: 100, node: 10, socket: 130)
        let dstAddr = AppleTalkAddress(network: 100, node: 200, socket: 250)
        let payload = Data("AFP-Hello".utf8)

        let ethFrame = sampleEtherTalkFrame(
            dst: EtherTalkConstants.broadcastMac,
            src: browserMAC,
            srcAddr: srcAddr,
            dstAddr: dstAddr,
            protocolType: DDPConstants.protocolATP,
            payload: payload
        )

        let outbound = await translator.translateFromEtherTalk(ethFrame)
        #expect(outbound.ltoUDPDatagrams.count == 1)
        #expect(outbound.localEthernetReplies.isEmpty)

        // Decode LToUDP wire format: [4B BE senderID][dstNode][srcNode][lapType][longDDP]
        let pkt = LToUDPPacket.decode(outbound.ltoUDPDatagrams[0])
        #expect(pkt != nil)
        #expect(pkt?.senderID == 0x11223344)
        #expect(pkt?.destinationNode == 200)
        #expect(pkt?.sourceNode == 10)
        #expect(pkt?.lapType == LToUDPConstants.lapDDPLong)

        // Self-echo suppression: same senderID must be dropped.
        let selfEcho = await translator.translateFromLToUDP(outbound.ltoUDPDatagrams[0])
        #expect(selfEcho.ethernetFrame == nil)

        // Simulate remote LToUDP reply from a different senderID using Short DDP (lapType 1).
        let remoteShortDDP = DDPHelper.buildShortHeader(
            destination: AppleTalkAddress(network: 0, node: 10, socket: 130),
            source: AppleTalkAddress(network: 0, node: 200, socket: 250),
            protocolType: DDPConstants.protocolATP,
            payload: Data("AFP-Reply".utf8)
        )
        let remotePkt = LToUDPPacket(
            senderID: 0xAABBCCDD,
            destinationNode: 10,
            sourceNode: 200,
            lapType: LToUDPConstants.lapDDPShort,
            payload: remoteShortDDP
        ).encode()

        let inbound = await translator.translateFromLToUDP(remotePkt)
        #expect(inbound.ltoUDPReply == nil)
        let replyEth = try #require(inbound.ethernetFrame)
        let parsedEth = try #require(ParsedEthernetHeader.parse(replyEth))

        // Destination MAC must match the learned browser station MAC; source MAC is proxy MAC.
        #expect(parsedEth.destination == browserMAC)
        #expect(parsedEth.source == LToUDPEtherTalkTranslator.proxyMAC(network: 0, node: 200))

        guard case .appleTalkDDP(let ddpBytes) = parsedEth.kind else {
            Issue.record("Expected AppleTalk DDP payload")
            return
        }
        let decodedDDP = try #require(DDPHelper.parse(ddpBytes, lapType: LToUDPConstants.lapDDPLong))
        #expect(decodedDDP.source.node == 200)
        #expect(decodedDDP.source.socket == 250)
        #expect(decodedDDP.destination.node == 10)
        #expect(decodedDDP.destination.socket == 130)
        #expect(decodedDDP.payload == Data("AFP-Reply".utf8))
    }

    @Test("LToUDP translator synthesizes AARP Response for learned LToUDP peers and defends browser nodes on lapENQ")
    func aarpProxyAndLapENQDefense() async throws {
        let translator = LToUDPEtherTalkTranslator(senderID: 0x01020304)
        let browserMAC = MacAddress(bytes: [0x02, 0x41, 0x54, 0x00, 0x00, 0x09])

        // 1. Browser station sends a DDP frame so translator learns browser holds node 42.
        let browserFrame = sampleEtherTalkFrame(
            dst: EtherTalkConstants.broadcastMac,
            src: browserMAC,
            srcAddr: AppleTalkAddress(network: 0, node: 42, socket: 128)
        )
        _ = await translator.translateFromEtherTalk(browserFrame)

        // 2. Remote LToUDP peer probes node 42 via lapENQ (0x81) -> translator replies with lapACK (0x82).
        let enq = LToUDPPacket(senderID: 0x99887766, destinationNode: 42, sourceNode: 42, lapType: LToUDPConstants.lapENQ).encode()
        let defense = await translator.translateFromLToUDP(enq)
        let ackData = try #require(defense.ltoUDPReply)
        let ackPkt = try #require(LToUDPPacket.decode(ackData))
        #expect(ackPkt.lapType == LToUDPConstants.lapACK)
        #expect(ackPkt.destinationNode == 42)
        #expect(ackPkt.sourceNode == 42)

        // 3. Remote LToUDP server at node 142 sends a packet -> translator learns peer 142.
        let serverDDP = DDPHelper.buildShortHeader(
            destination: AppleTalkAddress(network: 0, node: 42, socket: 128),
            source: AppleTalkAddress(network: 0, node: 142, socket: 250),
            protocolType: DDPConstants.protocolNBP,
            payload: Data([0x31, 0x01])
        )
        let serverPkt = LToUDPPacket(
            senderID: 0x99887766,
            destinationNode: 42,
            sourceNode: 142,
            lapType: LToUDPConstants.lapDDPShort,
            payload: serverDDP
        ).encode()
        _ = await translator.translateFromLToUDP(serverPkt)

        // 4. Browser sends AARP Request for (0, 142) -> translator synthesizes AARP Response with proxy MAC!
        let aarpReq = AARPHelper.buildRequest(
            sourceMac: browserMAC,
            sourceProto: [0x00, 0x00, 0x00, 42],
            targetProto: [0x00, 0x00, 0x00, 142]
        )
        let aarpFrame = EtherTalkFramer.buildAARPFrame(
            destination: EtherTalkConstants.broadcastMac,
            source: browserMAC,
            payload: aarpReq
        )
        let out = await translator.translateFromEtherTalk(aarpFrame)
        #expect(out.localEthernetReplies.count == 1)

        let replyHeader = try #require(ParsedEthernetHeader.parse(out.localEthernetReplies[0]))
        let expectedProxyMAC = LToUDPEtherTalkTranslator.proxyMAC(network: 0, node: 142)
        #expect(replyHeader.source == expectedProxyMAC)
        #expect(replyHeader.destination == browserMAC)
        guard case .aarp(let replyPayload) = replyHeader.kind else {
            Issue.record("Expected AARP reply payload")
            return
        }
        let parsedReply = try #require(AARPHelper.parse(replyPayload))
        #expect(parsedReply.function == 2) // AARP Response
        #expect(parsedReply.sourceMac == expectedProxyMAC)
        #expect(parsedReply.sourceProto == [0x00, 0x00, 0x00, 142])
    }

    @Test("AURP translator wraps inbound datagrams with proxy MAC and answers AARP Requests")
    func aurpTranslationAndAARP() async throws {
        let translator = AURPEtherTalkTranslator()
        let browserMAC = MacAddress(bytes: [0x02, 0x41, 0x54, 0x00, 0x00, 0x55])

        // Inbound AURP datagram from remote GlobalTalk server 4001.10.250
        let dgram = AppleTalkDatagram(
            sourceNet: 4001,
            sourceNode: 10,
            sourceSocket: 250,
            destinationNet: 0,
            destinationNode: 0xFF,
            destinationSocket: 2,
            protocolType: DDPConstants.protocolNBP,
            payload: Data([0x31, 0x02])
        )
        let ethFrame = await translator.translateFromAURP(dgram)
        let parsed = try #require(ParsedEthernetHeader.parse(ethFrame))
        let expectedMAC = AURPEtherTalkTranslator.proxyMAC(network: 4001, node: 10)
        #expect(parsed.source == expectedMAC)

        // Browser sends AARP Request for 4001.10 -> translator synthesizes AARP Response
        let req = AARPHelper.buildRequest(
            sourceMac: browserMAC,
            sourceProto: [0x00, 0xFE, 0x01, 5],
            targetProto: [0x00, 0x0F, 0xA1, 10] // 4001 = 0x0FA1
        )
        let reqFrame = EtherTalkFramer.buildAARPFrame(
            destination: EtherTalkConstants.broadcastMac,
            source: browserMAC,
            payload: req
        )
        let res = await translator.translateFromEtherTalk(reqFrame)
        let replyFrame = try #require(res.localEthernetReply)
        let replyHdr = try #require(ParsedEthernetHeader.parse(replyFrame))
        #expect(replyHdr.source == expectedMAC)
        #expect(replyHdr.destination == browserMAC)
    }
}

// MARK: - 3. Static File Resolver & Path-Traversal Security Tests

@Suite("StaticFileResolver")
struct StaticFileServerTests {
    @Test("Resolves index, MIME types, WASM override, and blocks all path-traversal and symlink escapes")
    func staticResolutionAndPathTraversalProtection() throws {
        let fm = FileManager.default
        let tempBase = fm.temporaryDirectory.appendingPathComponent("aftertalk-webbridge-test-\(UUID().uuidString)", isDirectory: true)
        let docRoot = tempBase.appendingPathComponent("web", isDirectory: true)
        let siblingSecret = tempBase.appendingPathComponent("web-secret", isDirectory: true)
        let externalWasm = tempBase.appendingPathComponent("AfterTalkEmbed.wasm")
        defer { try? fm.removeItem(at: tempBase) }

        try fm.createDirectory(at: docRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: siblingSecret, withIntermediateDirectories: true)

        try Data("<html>ok</html>".utf8).write(to: docRoot.appendingPathComponent("index.html"))
        try Data("body{}".utf8).write(to: docRoot.appendingPathComponent("platinum.css"))
        try Data("console.log(1);".utf8).write(to: docRoot.appendingPathComponent("app.js"))
        try Data("TOP-SECRET".utf8).write(to: siblingSecret.appendingPathComponent("leak.txt"))
        try Data([0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00]).write(to: externalWasm)

        // Create a symlink inside docRoot pointing to siblingSecret/leak.txt
        let symlinkURL = docRoot.appendingPathComponent("escape-link.txt")
        try fm.createSymbolicLink(at: symlinkURL, withDestinationURL: siblingSecret.appendingPathComponent("leak.txt"))

        let resolver = StaticFileResolver(rootDirectory: docRoot, wasmFileURL: externalWasm)

        // Valid resolutions
        if case .file(let url, let mime) = resolver.resolve(uri: "/") {
            #expect(url.lastPathComponent == "index.html")
            #expect(mime == "text/html; charset=utf-8")
        } else {
            Issue.record("Expected / to resolve to index.html")
        }

        if case .file(_, let mime) = resolver.resolve(uri: "/platinum.css?v=2") {
            #expect(mime == "text/css; charset=utf-8")
        } else {
            Issue.record("Expected /platinum.css to resolve")
        }

        if case .file(_, let mime) = resolver.resolve(uri: "/app.js") {
            #expect(mime == "application/javascript; charset=utf-8")
        } else {
            Issue.record("Expected /app.js to resolve")
        }

        if case .file(let wasmURL, let mime) = resolver.resolve(uri: "/AfterTalkEmbed.wasm") {
            #expect(wasmURL.lastPathComponent == "AfterTalkEmbed.wasm")
            #expect(mime == "application/wasm")
        } else {
            Issue.record("Expected /AfterTalkEmbed.wasm override to resolve")
        }

        #expect(resolver.resolve(uri: "/does-not-exist.js") == .notFound)

        // Path traversal & security attack vectors MUST all be .forbidden
        let attacks = [
            "/../web-secret/leak.txt",
            "/%2e%2e/web-secret/leak.txt",
            "/sub/../../web-secret/leak.txt",
            "/%2e%2e%2fweb-secret%2fleak.txt",
            "/..%5cweb-secret%5cleak.txt",
            "/index.html%00.txt",
            "/bad%ZZescape",
            "/escape-link.txt",
            "relative/no-slash",
        ]
        for uri in attacks {
            let res = resolver.resolve(uri: uri)
            guard case .forbidden = res else {
                Issue.record("Expected .forbidden for attack URI '\(uri)', got \(res)")
                return
            }
        }
    }
}

// MARK: - 4. Live SwiftNIO HTTP + RFC 6455 WebSocket Binary Relay Tests

#if !os(WASI)

/// Minimal SwiftNIO RFC 6455 WebSocket binary test client.
private final class TestWSClient {
    private let group: MultiThreadedEventLoopGroup
    private var channel: Channel?
    let receivedBinary = FrameCollector()
    let receivedPong = FrameCollector()

    init() {
        self.group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    }

    func connect(host: String, port: Int, uri: String) async throws {
        let binCollector = self.receivedBinary
        let pongCollector = self.receivedPong

        let wsHandler = ClientWSFrameHandler(onBinary: { binCollector.push($0) }, onPong: { pongCollector.push($0) })
        let upgradePromise = group.next().makePromise(of: Void.self)

        let upgrader = NIOWebSocketClientUpgrader(
            requestKey: "dGhlIHNhbXBsZSBub25jZQ==",
            maxFrameSize: 1 << 16,
            automaticErrorHandling: true,
            upgradePipelineHandler: { channel, _ in
                channel.pipeline.addHandler(wsHandler).map {
                    upgradePromise.succeed(())
                }
            }
        )

        let reqHandler = ClientHTTPRequestHandler(host: "\(host):\(port)", uri: uri)
        let config: NIOHTTPClientUpgradeConfiguration = (
            upgraders: [upgrader],
            completionHandler: { ctx in
                ctx.pipeline.removeHandler(reqHandler, promise: nil)
            }
        )

        let bootstrap = ClientBootstrap(group: group)
            .channelInitializer { channel in
                channel.pipeline.addHTTPClientHandlers(withClientUpgrade: config).flatMap {
                    channel.pipeline.addHandler(reqHandler)
                }
            }

        self.channel = try await bootstrap.connect(host: host, port: port).get()
        try await upgradePromise.futureResult.get()
    }

    func sendBinary(_ data: Data) async throws {
        guard let channel else { return }
        var buf = channel.allocator.buffer(capacity: data.count)
        buf.writeBytes(data)
        let mask = WebSocketMaskingKey([0x12, 0x34, 0x56, 0x78])!
        let frame = WebSocketFrame(fin: true, opcode: .binary, maskKey: mask, data: buf)
        try await channel.writeAndFlush(frame).get()
    }

    func sendPing(_ payload: Data) async throws {
        guard let channel else { return }
        var buf = channel.allocator.buffer(capacity: payload.count)
        buf.writeBytes(payload)
        let mask = WebSocketMaskingKey([0xAA, 0xBB, 0xCC, 0xDD])!
        let frame = WebSocketFrame(fin: true, opcode: .ping, maskKey: mask, data: buf)
        try await channel.writeAndFlush(frame).get()
    }

    func close() async {
        try? await channel?.close().get()
        channel = nil
        try? await group.shutdownGracefully()
    }
}

private final class ClientHTTPRequestHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart
    private let host: String
    private let uri: String

    init(host: String, uri: String) {
        self.host = host
        self.uri = uri
    }

    func channelActive(context: ChannelHandlerContext) {
        var headers = HTTPHeaders()
        headers.add(name: "Host", value: host)
        let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: uri, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {}
}

private final class ClientWSFrameHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    private let onBinary: @Sendable (Data) -> Void
    private let onPong: @Sendable (Data) -> Void

    init(onBinary: @escaping @Sendable (Data) -> Void, onPong: @escaping @Sendable (Data) -> Void) {
        self.onBinary = onBinary
        self.onPong = onPong
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        var payload = frame.unmaskedData
        let bytes = payload.readBytes(length: payload.readableBytes) ?? []
        switch frame.opcode {
        case .binary:
            onBinary(Data(bytes))
        case .pong:
            onPong(Data(bytes))
        default:
            break
        }
    }
}

/// Simple raw HTTP/1.1 GET helper over SwiftNIO (avoids URLSession platform quirks on Linux).
private func httpGet(host: String, port: Int, uri: String) async throws -> (status: HTTPResponseStatus, headers: HTTPHeaders, body: Data) {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let promise = group.next().makePromise(of: (HTTPResponseStatus, HTTPHeaders, Data).self)

    final class RawHTTPClient: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = HTTPClientResponsePart
        typealias OutboundOut = HTTPClientRequestPart
        let host: String
        let uri: String
        let promise: EventLoopPromise<(HTTPResponseStatus, HTTPHeaders, Data)>
        var status: HTTPResponseStatus = .ok
        var headers = HTTPHeaders()
        var body = Data()

        init(host: String, uri: String, promise: EventLoopPromise<(HTTPResponseStatus, HTTPHeaders, Data)>) {
            self.host = host
            self.uri = uri
            self.promise = promise
        }

        func channelActive(context: ChannelHandlerContext) {
            var h = HTTPHeaders()
            h.add(name: "Host", value: host)
            h.add(name: "Connection", value: "close")
            context.write(wrapOutboundOut(.head(HTTPRequestHead(version: .http1_1, method: .GET, uri: uri, headers: h))), promise: nil)
            context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            switch unwrapInboundIn(data) {
            case .head(let head):
                status = head.status
                headers = head.headers
            case .body(var buf):
                if let bytes = buf.readBytes(length: buf.readableBytes) {
                    body.append(contentsOf: bytes)
                }
            case .end:
                promise.succeed((status, headers, body))
                context.close(promise: nil)
            }
        }

        func errorCaught(context: ChannelHandlerContext, error: Error) {
            promise.fail(error)
            context.close(promise: nil)
        }
    }

    let bootstrap = ClientBootstrap(group: group)
        .channelInitializer { ch in
            ch.pipeline.addHTTPClientHandlers().flatMap {
                ch.pipeline.addHandler(RawHTTPClient(host: "\(host):\(port)", uri: uri, promise: promise))
            }
        }

    _ = try await bootstrap.connect(host: host, port: port).get()
    let result = try await promise.futureResult.get()
    try? await group.shutdownGracefully()
    return result
}

@Suite("WebBridgeServer Integration")
struct WebBridgeServerTests {
    @Test("Relays RFC 6455 binary Ethernet frames between two WebSocket clients, bridges LToUDP bus, and serves HTTP safely")
    func endToEndWebSocketAndLToUDPRelay() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("aftertalk-ws-e2e-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempDir) }
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try Data("<!doctype html><title>Platinum</title>".utf8).write(to: tempDir.appendingPathComponent("index.html"))

        let ltoBus = LToUDPPacketBus()
        let busSub = await ltoBus.subscribe()

        let server = WebBridgeServer(config: WebBridgeConfig(
            host: "127.0.0.1",
            port: 0,
            webRootURL: tempDir,
            wasmFileURL: nil,
            uplink: .ltoUDP(preferShortDDP: false, bus: ltoBus)
        ))
        try await server.start()
        let port = await server.boundPort
        #expect(port > 0)

        let ws1 = TestWSClient()
        let ws2 = TestWSClient()
        let wsIsolated = TestWSClient()

        do {
            // 1. Verify HTTP static serving, status endpoint, and 403 traversal guard
            let indexResp = try await httpGet(host: "127.0.0.1", port: port, uri: "/")
            #expect(indexResp.status == .ok)
            #expect(String(decoding: indexResp.body, as: UTF8.self).contains("Platinum"))

            let statusResp = try await httpGet(host: "127.0.0.1", port: port, uri: "/api/status")
            #expect(statusResp.status == .ok)
            let decodedStatus = try JSONDecoder().decode(WebBridgeStatusResponse.self, from: statusResp.body)
            #expect(decodedStatus.mode == "ltoudp")
            #expect(decodedStatus.wsPath == "/ws")

            let forbiddenResp = try await httpGet(host: "127.0.0.1", port: port, uri: "/%2e%2e/Package.swift")
            #expect(forbiddenResp.status == .forbidden)

            let missingResp = try await httpGet(host: "127.0.0.1", port: port, uri: "/nonexistent.js")
            #expect(missingResp.status == .notFound)

            // 2. Connect two WebSocket clients on default hub + one on an isolated hub
            try await ws1.connect(host: "127.0.0.1", port: port, uri: "/ws")
            try await ws2.connect(host: "127.0.0.1", port: port, uri: "/ws")
            try await wsIsolated.connect(host: "127.0.0.1", port: port, uri: "/ws?hub=isolated")

            // Give handlerAdded Tasks a brief moment to attach to the hub
            try await Task.sleep(for: .milliseconds(50))

            // 3. Ping -> Pong check (RFC 6455 Section 5.5.2/5.5.3)
            try await ws1.sendPing(Data("ping!".utf8))
            let pong = await ws1.receivedPong.nextFrame()
            #expect(pong == Data("ping!".utf8))

            // 4. Binary EtherTalk frame sent by ws1 reaches ws2 AND is encapsulated onto LToUDPPacketBus!
            let mac1 = MacAddress(bytes: [0x02, 0x41, 0x54, 0x00, 0x00, 0x01])
            let frame = sampleEtherTalkFrame(
                dst: EtherTalkConstants.broadcastMac,
                src: mac1,
                srcAddr: AppleTalkAddress(network: 0, node: 55, socket: 128),
                dstAddr: AppleTalkAddress(network: 0, node: 0xFF, socket: 2),
                protocolType: DDPConstants.protocolNBP,
                payload: Data("NBP-Lookup-Test".utf8)
            )
            try await ws1.sendBinary(frame)

            let deliveredToWS2 = await ws2.receivedBinary.nextFrame()
            #expect(deliveredToWS2 == frame)

            // Verify LToUDPPacketBus received the encapsulated LToUDP packet
            var busIterator = busSub.stream.makeAsyncIterator()
            let ltoRaw = try #require(await busIterator.next())
            let ltoPkt = try #require(LToUDPPacket.decode(ltoRaw))
            #expect(ltoPkt.sourceNode == 55)
            #expect(ltoPkt.destinationNode == 0xFF)
            #expect(ltoPkt.lapType == LToUDPConstants.lapDDPLong)

            // 5. Inbound LToUDP Short DDP packet from a remote emulator arrives at ws1 & ws2 as EtherTalk Long DDP
            let remoteShort = DDPHelper.buildShortHeader(
                destination: AppleTalkAddress(network: 0, node: 55, socket: 128),
                source: AppleTalkAddress(network: 0, node: 199, socket: 250),
                protocolType: DDPConstants.protocolATP,
                payload: Data("HelloFromMiniVMac".utf8)
            )
            let remoteLToUDP = LToUDPPacket(
                senderID: 0xDEADBEEF,
                destinationNode: 55,
                sourceNode: 199,
                lapType: LToUDPConstants.lapDDPShort,
                payload: remoteShort
            ).encode()
            await ltoBus.broadcast(remoteLToUDP)

            let deliveredToWS1 = await ws1.receivedBinary.nextFrame()
            let parsedIn = try #require(ParsedEthernetHeader.parse(deliveredToWS1))
            #expect(parsedIn.destination == mac1)
            #expect(parsedIn.source == LToUDPEtherTalkTranslator.proxyMAC(network: 0, node: 199))

            // Isolated hub client must NOT have received any default-hub traffic
            #expect(wsIsolated.receivedBinary.snapshot().isEmpty)
        } catch {
            await ws1.close()
            await ws2.close()
            await wsIsolated.close()
            await ltoBus.unsubscribe(busSub.id)
            await server.stop()
            throw error
        }

        await ws1.close()
        await ws2.close()
        await wsIsolated.close()
        await ltoBus.unsubscribe(busSub.id)
        await server.stop()
    }
}

#endif
