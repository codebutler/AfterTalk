// Phase3ProtocolTunnelsTests.swift
// AfterTalkDaemonTests
//
// End-to-end tests for Phase 3 full protocol tunnel parity over Plane 2:
// - `TunneledAFPTransport` against a live `AFPServerCore` (guest login, enumerate, write, read)
// - `TunneledAppleTalkDatagramIO` (bidirectional DDP / AEP Echo round-trip)
// - `TunneledEPPCByteStream` against a real SwiftNIO TCP echo server
// - `TunneledANADatagramTransport` against a real SwiftNIO UDP echo server
// - `TunneledPacketMonitorStream` batched packet streaming from `DaemonSupervisor`

#if !os(WASI)

import Foundation
import Testing
import AFPProtocol
import AFPServer
import AppleTalkCore
import AppleTalkP2P
import AppleNetworkAssistant
import PPCToolbox
import TimbuktuProtocol
import NIOCore
import NIOPosix
@testable import AfterTalkDaemon

/// In-memory loopback `AppleTalkDatagramIO` echoing AEP (`protocolType == 4`, func `1 -> 2`)
/// back to the sender for deterministic Phase 3 DDP tunnel verification.
private actor AEPEchoDatagramIO: AppleTalkDatagramIO {
    private var queue: [AppleTalkDatagram] = []
    private var waiters: [CheckedContinuation<AppleTalkDatagram?, any Error>] = []
    private var closed = false

    func open(interface: String, promiscuous: Bool) async throws {}
    func close() async {
        closed = true
        let w = waiters; waiters.removeAll()
        for c in w { c.resume(returning: nil) }
    }
    func setLocalAddress(network: UInt16, node: UInt8) async throws {}

    func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {
        // Echo AEP Request (0x01) -> AEP Reply (0x02) per Inside AppleTalk Ch. 8
        var replyPayload = payload
        if protocolType == 4, !replyPayload.isEmpty, replyPayload[0] == 0x01 {
            replyPayload[0] = 0x02
        }
        let reply = AppleTalkDatagram(
            sourceNet: destination.network,
            sourceNode: destination.node,
            sourceSocket: destination.socket,
            destinationNet: 0,
            destinationNode: 0,
            destinationSocket: sourceSocket,
            protocolType: protocolType,
            payload: replyPayload
        )
        if !waiters.isEmpty {
            waiters.removeFirst().resume(returning: reply)
        } else {
            queue.append(reply)
        }
    }

    func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {
        for p in payloads {
            try await sendDDP(destination: destination, sourceSocket: sourceSocket, protocolType: protocolType, payload: p)
        }
    }

    func readDDP() async throws -> AppleTalkDatagram? {
        if !queue.isEmpty { return queue.removeFirst() }
        if closed { return nil }
        return try await withCheckedThrowingContinuation { cont in
            if !queue.isEmpty { cont.resume(returning: queue.removeFirst()) }
            else if closed { cont.resume(returning: nil) }
            else { waiters.append(cont) }
        }
    }
}

private final class TCPEchoHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        context.writeAndFlush(data, promise: nil)
    }
}

private final class UDPEchoHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        context.writeAndFlush(data, promise: nil)
    }
}

@Suite("Phase 3 Protocol Tunnels Tests")
struct Phase3ProtocolTunnelsTests {

    @Test("Tunnels live AFP read/write, AppleTalk AEP DDP, EPPC TCP, ANA UDP, and Packet Monitor batches")
    func fullProtocolTunnelParity() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-p3-\(UUID().uuidString)", isDirectory: true)
        let shareDir = dir.appendingPathComponent("Share", isDirectory: true)
        try FileManager.default.createDirectory(at: shareDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("Hello Classic Mac".utf8).write(to: shareDir.appendingPathComponent("hello.txt"))

        let cfg = DaemonConfig(hostName: "Tunnel Pi")
        let daemonID = try NodeIdentity()
        let clientID = try NodeIdentity()
        let supervisor = DaemonSupervisor(config: cfg)

        // Start a real live AFPServerCore under DaemonSupervisor on ephemeral localhost port.
        let afpStatus = try await supervisor.startService(
            kind: "afp_server",
            config: [
                "server_name": .string("Tunnel AFP"),
                "enable_tcp": .bool(true),
                "enable_appletalk": .bool(false),
                "tcp_host": .string("127.0.0.1"),
                "tcp_port": .int(0),
                "allow_guest": .bool(true),
                "guest_write": .bool(true),
                "volumes": .array([.object(["local_path": .string(shareDir.path), "name": .string("Share")])]),
            ],
            serviceID: "afp1"
        )
        let afpPort = UInt16(afpStatus["config"]?["tcp_port"]?.intValue ?? 0)
        #expect(afpPort > 0)

        let dispatcher = RemoteAdminDispatcher(supervisor: supervisor, daemonIdentity: daemonID, config: cfg)
        let tunnelHandler = DaemonProtocolTunnelHandler(
            supervisor: supervisor,
            customDDPFactory: { _, _, _ in AEPEchoDatagramIO() }
        )
        let server = LocalAdminControlServer(
            dispatcher: dispatcher,
            daemonIdentity: daemonID,
            bindHost: "127.0.0.1",
            port: 0,
            onOpenTunnelChannel: { ch, req, role in
                await tunnelHandler.accept(channel: ch, request: req, role: role)
            }
        )
        let adminPort = try await server.start()

        let invite = try await dispatcher.createInvite(role: .admin, label: "P3 Client")
        let (client, _) = try await LocalAdminControlClientConnector.connectAndPair(
            host: "127.0.0.1",
            port: adminPort,
            clientIdentity: clientID,
            clientLabel: "P3 Client",
            pairingKey: try AdminPairingKey.parse(invite.adminKey)
        )
        let mux = await client.makeBinaryTunnelMultiplexer()

        // 1. Live TunneledAFPTransport: enumerate, create+write, read back!
        let afpTx = TunneledAFPTransport(mux: mux, host: "127.0.0.1", port: afpPort)
        let afpClient = AFPClient(transport: afpTx)
        try await afpClient.connect()
        let info = await afpClient.serverInfo
        #expect(info?.serverName == "Tunnel AFP")
        try await afpClient.loginGuest()
        let volID = try await afpClient.openVolume(name: "Share")
        let items = try await afpClient.enumerate(volumeID: volID, directoryID: 2)
        #expect(items.contains(where: { $0.name == "hello.txt" }))
        try await afpClient.createFile(volumeID: volID, directoryID: 2, name: "written.txt")
        let wf = try await afpClient.openFork(volumeID: volID, directoryID: 2, path: "written.txt", resourceFork: false, accessMode: .readWrite)
        let writeBytes = Data("Written over Phase 3 AFP tunnel!".utf8)
        _ = try await afpClient.write(forkRefNum: wf, offset: 0, data: writeBytes)
        try await afpClient.closeFork(wf)
        let rf = try await afpClient.openFork(volumeID: volID, directoryID: 2, path: "written.txt", resourceFork: false, accessMode: .readOnly)
        let readBytes = try await afpClient.read(forkRefNum: rf, offset: 0, length: Int32(writeBytes.count))
        try await afpClient.closeFork(rf)
        #expect(readBytes == writeBytes)
        try await afpClient.closeVolume(volID)
        await afpClient.disconnect()

        // 2. Live TunneledAppleTalkDatagramIO: AEP Echo Request (0x01) -> Reply (0x02)
        let ddpIO = TunneledAppleTalkDatagramIO(mux: mux)
        try await ddpIO.open(interface: "eth0", promiscuous: true)
        try await ddpIO.sendDDP(
            destination: AppleTalkAddress(network: 100, node: 42, socket: 4),
            sourceSocket: 0x20,
            protocolType: 4,
            payload: Data([0x01, 0xCA, 0xFE, 0xBA, 0xBE])
        )
        let echoedDDP = try await ddpIO.readDDP()
        #expect(echoedDDP?.protocolType == 4)
        #expect(echoedDDP?.payload == Data([0x02, 0xCA, 0xFE, 0xBA, 0xBE]))
        await ddpIO.close()

        // 3. Live TunneledEPPCByteStream + TunneledTimbuktuStreamTransport over real NIO TCP echo
        let echoGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let tcpEchoServer = try await ServerBootstrap(group: echoGroup)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { ch in ch.pipeline.addHandler(TCPEchoHandler()) }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let tcpEchoPort = UInt16(tcpEchoServer.localAddress?.port ?? 0)

        let eppc = try await TunneledEPPCByteStream.connect(via: mux, host: "127.0.0.1", port: tcpEchoPort)
        let eppcMsg = Data("EPPC-REMOTE-APPLE-EVENT".utf8)
        try await eppc.write(eppcMsg)
        let eppcEcho = try await eppc.read()
        #expect(eppcEcho == eppcMsg)
        await eppc.close()

        let tbProvider = TunneledTimbuktuTransportProvider(mux: mux, host: "127.0.0.1", transactionPort: tcpEchoPort)
        let tbStream = try await tbProvider.openStream(port: tcpEchoPort, timeout: .seconds(2))
        let tbMsg = Data("TIMBUKTU-QDP-FRAME".utf8)
        try await tbStream.send(tbMsg)
        let tbEcho = try await tbStream.receive(maxBytes: 64)
        #expect(tbEcho == tbMsg)
        await tbStream.close()

        // 4. Live TunneledANADatagramTransport over real NIO UDP echo
        let udpEchoServer = try await DatagramBootstrap(group: echoGroup)
            .channelOption(.socketOption(.so_reuseaddr), value: 1)
            .channelInitializer { ch in ch.pipeline.addHandler(UDPEchoHandler()) }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let udpEchoPort = UInt16(udpEchoServer.localAddress?.port ?? 0)

        let ana = try await TunneledANADatagramTransport.connect(via: mux, host: "127.0.0.1", port: udpEchoPort, includeAudio: true)
        let anaSent = ANADatagram(handlerID: 0x0023, payload: Data([0x11, 0x22, 0x33]))
        try await ana.send(anaSent)
        let anaReply = try await ana.receive()
        #expect(anaReply == anaSent)
        await ana.close()

        // 5. Live TunneledPacketMonitorStream batched packet capture streaming
        let pmStream = try await TunneledPacketMonitorStream.subscribe(via: mux, protocols: ["AEP"], batchIntervalMs: 20)
        let samplePkt = DecodedAppleTalkPacket(
            id: 77,
            timestamp: Date(),
            interface: "en0",
            protocolKind: .aep,
            sourceAddress: "100.42:4",
            destinationAddress: "100.1:20",
            sourceMAC: "02:00:00:00:00:01",
            destinationMAC: "02:00:00:00:00:02",
            length: 5,
            summary: "AEP Echo Request",
            details: [],
            rawPayload: Data([0x01, 0xCA, 0xFE, 0xBA, 0xBE])
        )
        await supervisor.appendBufferedPacket(samplePkt)
        let batch = await pmStream.nextBatch()
        #expect(batch?.count == 1)
        #expect(batch?.first?.id == 77)
        #expect(batch?.first?.protocolLabel == "AEP")
        #expect(batch?.first?.summary == "AEP Echo Request")
        await pmStream.close()

        try? await tcpEchoServer.close().get()
        try? await udpEchoServer.close().get()
        try? await echoGroup.shutdownGracefully()

        await mux.closeAll()
        await client.close()
        await server.stop()
        await supervisor.shutdown()
    }

    @Test("Raw EtherTalk DDP tunnels are rejected cleanly in XPC mode and for single-socket transports")
    func testDDPTunnelRejectedInXPCModeAndSingleSocketIO() async throws {
        actor SingleSocketStubIO: AppleTalkDatagramIO {
            nonisolated var isSingleSocketBound: Bool { true }
            private(set) var closed = false
            func open(interface: String, promiscuous: Bool) async throws {}
            func close() async { closed = true }
            func setLocalAddress(network: UInt16, node: UInt8) async throws {}
            func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {}
            func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {}
            func readDDP() async throws -> AppleTalkDatagram? { nil }
        }

        // 1. Daemon running with useXPC: true rejects raw EtherTalk DDP tunnels upfront.
        let xpcSupervisor = DaemonSupervisor(
            config: DaemonConfig(hostName: "XPC-Tunnel-Test"),
            options: DaemonSupervisorOptions(useXPC: true)
        )
        let xpcHandler = DaemonProtocolTunnelHandler(supervisor: xpcSupervisor)
        let chXPC = BinaryTunnelChannel(
            channelID: 1,
            kind: .ddp,
            initialSendWindow: BinaryTunnelFrame.defaultWindowBytes,
            sendRawFrame: { _ in },
            onClosed: { _ in }
        )
        let xpcAck = await xpcHandler.accept(
            channel: chXPC,
            request: BinaryTunnelOpenRequest(
                kind: .ddp,
                params: [
                    "interface": .string("en0"),
                    "transport_type": .string("ethertalk"),
                ]
            ),
            role: .admin
        )
        #expect(xpcAck.ok == false)
        #expect(xpcAck.error?.contains("single-socket") == true)
        await xpcSupervisor.shutdown()

        // 2. Defense-in-depth: any single-socket AppleTalkDatagramIO returned by factory is closed and rejected.
        let singleStub = SingleSocketStubIO()
        let standaloneSupervisor = DaemonSupervisor(
            config: DaemonConfig(hostName: "SingleSocket-Tunnel-Test"),
            options: DaemonSupervisorOptions(useXPC: false)
        )
        let singleHandler = DaemonProtocolTunnelHandler(
            supervisor: standaloneSupervisor,
            customDDPFactory: { _, _, _ in singleStub }
        )
        let chSingle = BinaryTunnelChannel(
            channelID: 3,
            kind: .ddp,
            initialSendWindow: BinaryTunnelFrame.defaultWindowBytes,
            sendRawFrame: { _ in },
            onClosed: { _ in }
        )
        let singleAck = await singleHandler.accept(
            channel: chSingle,
            request: BinaryTunnelOpenRequest(
                kind: .ddp,
                params: [
                    "interface": .string("en0"),
                    "transport_type": .string("ethertalk"),
                ]
            ),
            role: .admin
        )
        #expect(singleAck.ok == false)
        #expect(singleAck.error?.contains("single-socket") == true)
        #expect(await singleStub.closed == true)

        await standaloneSupervisor.shutdown()
    }

    @Test("Rootless udp:// and udp-eth:// DDP tunnels stay allowed in XPC mode and honor config.defaultReceiveInterface")
    func testUDPEthernetDDPTunnelAllowedInXPCModeAndReceiveInterfaceFallback() async throws {
        // 1. defaultReceiveInterface prefers runtime option and falls back to daemon.json config.
        var cfg = DaemonConfig(hostName: "RecvFallback-Test")
        cfg.defaultReceiveInterface = "pktap"
        let cfgOnlySupervisor = DaemonSupervisor(
            config: cfg,
            options: DaemonSupervisorOptions(useXPC: false, defaultReceiveInterface: nil)
        )
        #expect(await DaemonProtocolTunnelHandler.resolveDefaultReceiveInterface(supervisor: cfgOnlySupervisor) == "pktap")
        await cfgOnlySupervisor.shutdown()

        let optOverrideSupervisor = DaemonSupervisor(
            config: cfg,
            options: DaemonSupervisorOptions(useXPC: false, defaultReceiveInterface: "en9")
        )
        #expect(await DaemonProtocolTunnelHandler.resolveDefaultReceiveInterface(supervisor: optOverrideSupervisor) == "en9")
        await optOverrideSupervisor.shutdown()

        // 2. Rootless udp:// and udp-eth:// EtherTalk interfaces open cleanly even when
        // useXPC == true AND defaultReceiveInterface (e.g. pktap) is configured — the BPF
        // receiveInterface must not be attached to UDP Ethernet sockets.
        var xpcCfg = DaemonConfig(hostName: "XPC-UDPEth-Tunnel")
        xpcCfg.defaultReceiveInterface = "pktap"
        let xpcSupervisor = DaemonSupervisor(
            config: xpcCfg,
            options: DaemonSupervisorOptions(useXPC: true, defaultReceiveInterface: "pktap")
        )
        let xpcHandler = DaemonProtocolTunnelHandler(supervisor: xpcSupervisor)

        for iface in ["udp://127.0.0.1:0@127.0.0.1:19991", "udp-eth://127.0.0.1:0@127.0.0.1:19992"] {
            let ch = BinaryTunnelChannel(
                channelID: 5,
                kind: .ddp,
                initialSendWindow: BinaryTunnelFrame.defaultWindowBytes,
                sendRawFrame: { _ in },
                onClosed: { _ in }
            )
            let ack = await xpcHandler.accept(
                channel: ch,
                request: BinaryTunnelOpenRequest(
                    kind: .ddp,
                    params: [
                        "interface": .string(iface),
                        "transport_type": .string("ethertalk"),
                    ]
                ),
                role: .admin
            )
            #expect(ack.ok == true, "Expected rootless \(iface) to open in standalone mode without attaching receiveInterface even with useXPC=true and defaultReceiveInterface=pktap, got error: \(ack.error ?? "nil")")
            await ch.close()
        }

        await xpcSupervisor.shutdown()

        // 3. Also verify standalone daemon with config.defaultReceiveInterface = "nonexistent-rx0"
        // opens a udp:// tunnel cleanly without attempting to open a BPF receive interface.
        var standaloneCfg = DaemonConfig(hostName: "Standalone-UDPEth-Tunnel")
        standaloneCfg.defaultReceiveInterface = "nonexistent-rx0"
        let standaloneSupervisor = DaemonSupervisor(
            config: standaloneCfg,
            options: DaemonSupervisorOptions(useXPC: false, defaultReceiveInterface: nil)
        )
        let standaloneHandler = DaemonProtocolTunnelHandler(supervisor: standaloneSupervisor)
        let chStandalone = BinaryTunnelChannel(
            channelID: 6,
            kind: .ddp,
            initialSendWindow: BinaryTunnelFrame.defaultWindowBytes,
            sendRawFrame: { _ in },
            onClosed: { _ in }
        )
        let standaloneAck = await standaloneHandler.accept(
            channel: chStandalone,
            request: BinaryTunnelOpenRequest(
                kind: .ddp,
                params: [
                    "interface": .string("udp://127.0.0.1:0@127.0.0.1:19993"),
                    "transport_type": .string("ethertalk"),
                ]
            ),
            role: .admin
        )
        #expect(standaloneAck.ok == true, "Expected udp:// tunnel to ignore defaultReceiveInterface, got error: \(standaloneAck.error ?? "nil")")
        await chStandalone.close()
        await standaloneSupervisor.shutdown()
    }
}

#endif
