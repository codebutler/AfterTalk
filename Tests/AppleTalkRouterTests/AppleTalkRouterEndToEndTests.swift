// AppleTalkRouterEndToEndTests.swift
// AppleTalkRouterTests
//
// End-to-end multi-port AppleTalkRouter tests using deterministic in-memory
// switches (`RouterTestSwitch`), `LToUDPPacketBus`, and `AURPLoopbackWireLink`
// (zero root privileges required):
// 1. Two EtherTalk segments bridged by real `AppleTalkRouter` with real `AFPServerCore`
//    & `AFPClient` file read across zones (RTMP, ZIP GetNetInfo/GetZoneList, NBP BrRq->LkUp).
// 2. Two-router chain with non-seed port discovery, RTMP route learning, ZIP Query/Reply,
//    and NBP `BrRq -> FwdReq -> LkUp -> LkUp-Reply` across 3 networks.
// 3. Hop-count increment (14 -> 15 delivered) and hop-count 15 drop (`hopLimitDrops`).
// 4. EtherTalk <-> LToUDP multi-protocol bridging.
// 5. EtherTalk <-> AURP RFC 1504 tunnel bridging between two `AppleTalkRouter` instances.

import Foundation
import Testing
@testable import AFPServer
@testable import AFPProtocol
@testable import AppleTalkCore
import AppleTalkRouter

/// In-memory Ethernet L2 switch routing frames between `QueuedFrameDevice` ports.
private final class RouterTestSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var ports: [(mac: [UInt8], deliver: @Sendable (Data) -> Void)] = []
    private var taps: [@Sendable (Data) -> Void] = []

    func tap(_ observe: @escaping @Sendable (Data) -> Void) {
        lock.withLock { taps.append(observe) }
    }

    func add(mac: [UInt8], deliver: @escaping @Sendable (Data) -> Void) {
        lock.withLock { ports.append((mac, deliver)) }
    }

    func attachDevice(mac: [UInt8]) -> QueuedFrameDevice {
        let dev = QueuedFrameDevice { [weak self] frame in
            self?.forward(frame, from: mac)
        }
        add(mac: mac) { dev.deliver($0) }
        return dev
    }

    func forward(_ frame: Data, from source: [UInt8]) {
        guard frame.count >= 14 else { return }
        let destination = Array(frame.prefix(6))
        let multicast = (destination[0] & 0x01) != 0
        let (targets, observers) = lock.withLock {
            (
                ports.filter { $0.mac != source && (multicast || $0.mac == destination) },
                taps
            )
        }
        for observe in observers { observe(frame) }
        for port in targets { port.deliver(frame) }
    }
}

@Suite("AppleTalk Router End-to-End Tests", .timeLimit(.minutes(2)))
struct AppleTalkRouterEndToEndTests {

    // MARK: - 1. Real AppleTalkRouter + AFPServerCore + AFPClient Cross-Zone File Read

    @Test("Two EtherTalk segments bridged by real AppleTalkRouter: ZIP, NBP BrRq->LkUp, and AFP file read")
    func twoSegmentRealRouterAFPFileRead() async throws {
        let lanEng = RouterTestSwitch()
        let lanMedia = RouterTestSwitch()

        let cfgEng = RouterPortConfig(
            id: "ethEng",
            kind: .etherTalk,
            interface: "ethEng",
            seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 100, end: 105),
            zones: ["Engineering"],
            preferredNode: 1
        )
        let cfgMedia = RouterPortConfig(
            id: "ethMedia",
            kind: .etherTalk,
            interface: "ethMedia",
            seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 200, end: 205),
            zones: ["Media Lab"],
            preferredNode: 1
        )

        let macEng: [UInt8] = [0x02, 0xAA, 0x01, 0x00, 0x00, 0x01]
        let macMedia: [UInt8] = [0x02, 0xAA, 0x02, 0x00, 0x00, 0x01]
        let devEng = lanEng.attachDevice(mac: macEng)
        let devMedia = lanMedia.attachDevice(mac: macMedia)
        defer {
            devEng.close()
            devMedia.close()
        }

        let portEng = EtherTalkRouterPort(config: cfgEng, device: devEng, mac: macEng, probeCount: 2, probeInterval: .milliseconds(5))
        let portMedia = EtherTalkRouterPort(config: cfgMedia, device: devMedia, mac: macMedia, probeCount: 2, probeInterval: .milliseconds(5))

        let router = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [cfgEng, cfgMedia]),
            ports: [portEng, portMedia]
        )
        try await router.start()
        defer { Task { await router.stop() } }

        // Start AFPServer on Net 200 ("Media Lab")
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-router-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let expectedContents = Data("Routed through real AppleTalkRouter!".utf8)
        try expectedContents.write(to: tempRoot.appendingPathComponent("Routed.txt"))

        let serverMac: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x02, 0x10]
        let serverDev = lanMedia.attachDevice(mac: serverMac)
        defer { serverDev.close() }
        let serverService = LocalAppleTalkService(device: serverDev, mac: serverMac)

        let (serverAddr, serverDisc) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "ethMedia",
            io: serverService,
            replySocket: 0x20,
            fetchZoneList: false,
            probeTimeout: .seconds(2)
        )
        #expect((200...205).contains(serverAddr.network))
        #expect(serverDisc.myZone == "Media Lab")

        let volume = LocalFilesystemVolume(name: "Macintosh HD", volumeID: 1, rootPath: tempRoot)
        let afpConfig = AFPServerConfig(
            serverName: "MediaMac",
            interface: "ethMedia",
            localNode: serverAddr.node,
            network: serverAddr.network,
            allowGuest: true
        )
        let afpServer = try await AFPServerCore(config: afpConfig, volumes: [volume], ioFactory: { serverService })
        let serverTask = Task { try await afpServer.start() }
        defer {
            serverTask.cancel()
            Task { await afpServer.stop() }
        }
        await afpServer.waitUntilListening()

        // Client on Net 100 ("Engineering") discovers router, zones, and MediaMac via NBP BrRq
        let clientDiscMac: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x01, 0x20]
        let clientDiscDev = lanEng.attachDevice(mac: clientDiscMac)
        defer { clientDiscDev.close() }
        let discService = LocalAppleTalkService(device: clientDiscDev, mac: clientDiscMac)

        let (clientAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "ethEng",
            io: discService,
            replySocket: 0x20,
            fetchZoneList: true,
            probeTimeout: .seconds(2),
            queryTimeout: .seconds(2)
        )
        #expect((100...105).contains(clientAddr.network))
        #expect(discovery.myZone == "Engineering")
        #expect(discovery.zones == ["Engineering", "Media Lab"])

        // NBP lookup in "Engineering" should NOT find MediaMac
        let engServers = try await AppleTalkZoneDiscovery.nbpLookup(
            io: discService,
            localAddress: clientAddr,
            replySocket: 0x20,
            router: discovery.router,
            object: "=",
            type: "AFPServer",
            zone: "Engineering",
            timeout: .milliseconds(300),
            retryInterval: .milliseconds(150)
        )
        #expect(engServers.isEmpty)

        // NBP lookup in "Media Lab" MUST find MediaMac via router BrRq -> zone-multicast LkUp
        let mediaServers = try await AppleTalkZoneDiscovery.nbpLookup(
            io: discService,
            localAddress: clientAddr,
            replySocket: 0x20,
            router: discovery.router,
            object: "=",
            type: "AFPServer",
            zone: "Media Lab",
            timeout: .seconds(2),
            retryInterval: .milliseconds(250)
        )
        let remote = try #require(mediaServers.first)
        #expect(remote.object == "MediaMac")
        #expect(remote.zone == "Media Lab")
        #expect((200...205).contains(remote.network))

        // Real AFPClient connects across the router and reads Routed.txt
        let afpClientMac: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x01, 0x21]
        let afpClientDev = lanEng.attachDevice(mac: afpClientMac)
        defer { afpClientDev.close() }

        let transport = AppleTalkTransport(
            interface: "ethEng",
            serverSLS: AppleTalkAddress(network: remote.network, node: remote.node, socket: remote.socket),
            localNode: 42,
            ioFactory: { LocalAppleTalkService(device: afpClientDev, mac: afpClientMac) }
        )
        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.loginGuest()
        let volID = try await client.openVolume(name: "Macintosh HD")
        let files = try await client.enumerate(volumeID: volID, directoryID: 2)
        #expect(files.map(\.name) == ["Routed.txt"])

        let fork = try await client.openFork(volumeID: volID, directoryID: 2, path: "Routed.txt", resourceFork: false, accessMode: .readOnly)
        let data = try await client.read(forkRefNum: fork, offset: 0, length: 256)
        try await client.closeFork(fork)
        #expect(data == expectedContents)

        let snap = await router.snapshot()
        #expect(snap.isRunning)
        #expect(snap.ports.count == 2)
        #expect(snap.routes.count == 2)
        #expect(snap.zones.map(\.zoneName) == ["Engineering", "Media Lab"])
        #expect(snap.stats.totalForwarded > 0)

        await client.disconnect()
        await afpServer.stop()
        await router.stop()
    }

    // MARK: - 2. Two-Router Chain: Non-Seed Discovery, RTMP, ZIP Query, NBP BrRq -> FwdReq -> LkUp

    @Test("Two-router chain: non-seed port discovery, RTMP + ZIP propagation, and NBP BrRq -> FwdReq -> LkUp")
    func twoRouterChainAndNBPFwdReq() async throws {
        let lanAlpha = RouterTestSwitch()
        let lanBackbone = RouterTestSwitch()
        let lanGamma = RouterTestSwitch()

        // Router 1 seeds Alpha (100-105) and Backbone (150-155)
        let r1AlphaCfg = RouterPortConfig(
            id: "r1-alpha", kind: .etherTalk, interface: "r1-alpha", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 100, end: 105), zones: ["Alpha"], preferredNode: 1
        )
        let r1BackCfg = RouterPortConfig(
            id: "r1-backbone", kind: .etherTalk, interface: "r1-backbone", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 150, end: 155), zones: ["Backbone"], preferredNode: 1
        )
        let r1AlphaMac: [UInt8] = [0x02, 0xB1, 0x01, 0, 0, 1]
        let r1BackMac: [UInt8] = [0x02, 0xB1, 0x02, 0, 0, 1]
        let r1AlphaDev = lanAlpha.attachDevice(mac: r1AlphaMac)
        let r1BackDev = lanBackbone.attachDevice(mac: r1BackMac)
        defer { r1AlphaDev.close(); r1BackDev.close() }

        let router1 = AppleTalkRouter(
            config: AppleTalkRouterConfig(
                ports: [r1AlphaCfg, r1BackCfg],
                rtmpBroadcastInterval: .milliseconds(150),
                zipQueryInterval: .milliseconds(150)
            ),
            ports: [
                EtherTalkRouterPort(config: r1AlphaCfg, device: r1AlphaDev, mac: r1AlphaMac, probeCount: 2, probeInterval: .milliseconds(5)),
                EtherTalkRouterPort(config: r1BackCfg, device: r1BackDev, mac: r1BackMac, probeCount: 2, probeInterval: .milliseconds(5)),
            ]
        )

        // Router 2: Backbone port is NON-SEED; Gamma (200-205) is SEED!
        let r2BackCfg = RouterPortConfig(
            id: "r2-backbone", kind: .etherTalk, interface: "r2-backbone", seedMode: .nonSeed, preferredNode: 2
        )
        let r2GammaCfg = RouterPortConfig(
            id: "r2-gamma", kind: .etherTalk, interface: "r2-gamma", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 200, end: 205), zones: ["Gamma"], preferredNode: 1
        )
        let r2BackMac: [UInt8] = [0x02, 0xB2, 0x01, 0, 0, 2]
        let r2GammaMac: [UInt8] = [0x02, 0xB2, 0x02, 0, 0, 1]
        let r2BackDev = lanBackbone.attachDevice(mac: r2BackMac)
        let r2GammaDev = lanGamma.attachDevice(mac: r2GammaMac)
        defer { r2BackDev.close(); r2GammaDev.close() }

        let router2 = AppleTalkRouter(
            config: AppleTalkRouterConfig(
                ports: [r2BackCfg, r2GammaCfg],
                rtmpBroadcastInterval: .milliseconds(150),
                zipQueryInterval: .milliseconds(150)
            ),
            ports: [
                EtherTalkRouterPort(config: r2BackCfg, device: r2BackDev, mac: r2BackMac, probeCount: 2, probeInterval: .milliseconds(5)),
                EtherTalkRouterPort(config: r2GammaCfg, device: r2GammaDev, mac: r2GammaMac, probeCount: 2, probeInterval: .milliseconds(5)),
            ]
        )

        // Tap Backbone switch to verify FwdReq (NBP function 4) traverses between Router 1 and Router 2
        let sawFwdReqLock = NSLock()
        nonisolated(unsafe) var sawFwdReq = false
        lanBackbone.tap { frame in
            guard let parsed = EtherTalkFramer.parse(frame), parsed.isAppleTalk,
                  let ddp = DDPHelper.parse(parsed.payload, lapType: 2),
                  ddp.protocolType == DDPConstants.protocolNBP,
                  let fn = ddp.payload.first.map({ $0 >> 4 }),
                  fn == NBPConstants.fwdReq else { return }
            sawFwdReqLock.withLock { sawFwdReq = true }
        }

        try await router1.start()
        try await router2.start()
        defer {
            Task { await router2.stop() }
            Task { await router1.stop() }
        }

        // Wait for non-seed range learning + RTMP + ZIP Query convergence
        var converged = false
        let convergeDeadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < convergeDeadline {
            let s1 = await router1.snapshot()
            let s2 = await router2.snapshot()
            if s1.zones.map(\.zoneName) == ["Alpha", "Backbone", "Gamma"] &&
               s2.zones.map(\.zoneName) == ["Alpha", "Backbone", "Gamma"] {
                converged = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(converged)

        // Start a station on Gamma (Net 200) that responds to NBP LkUp with LkUp-Reply
        let gammaServerMac: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x03, 0x10]
        let gammaServerDev = lanGamma.attachDevice(mac: gammaServerMac)
        defer { gammaServerDev.close() }
        let gammaServerIO = LocalAppleTalkService(device: gammaServerDev, mac: gammaServerMac)
        let (gammaAddr, gammaDisc) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "gamma", io: gammaServerIO, replySocket: 0x20, fetchZoneList: false, probeTimeout: .seconds(2)
        )
        #expect(gammaDisc.myZone == "Gamma")

        let gammaResponder = Task {
            while !Task.isCancelled {
                guard let dgram = try? await gammaServerIO.readDDP(until: ContinuousClock.now + .milliseconds(50)) else { continue }
                if dgram.protocolType == DDPConstants.protocolNBP,
                   let (nbpID, tuple) = NBPParser.parseLookupRequest(dgram.payload),
                   AppleTalkNameCodec.equalsCaseInsensitive(tuple.zone, "Gamma") {
                    let replyTuple = NBPTuple(
                        network: gammaAddr.network, node: gammaAddr.node, socket: 250,
                        object: "GammaBox", type: "AFPServer", zone: "Gamma"
                    )
                    let reply = NBPBuilder.lookupReplyPacket(id: nbpID, tuples: [replyTuple])
                    let requestor = AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket)
                    try? await gammaServerIO.sendDDP(
                        destination: requestor,
                        sourceSocket: NBPConstants.nisSocket,
                        protocolType: DDPConstants.protocolNBP,
                        payload: reply
                    )
                }
            }
        }
        defer { gammaResponder.cancel() }

        // Client on Alpha (Net 100) discovers all 3 zones and finds GammaBox across 2 routers!
        let alphaClientMac: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x01, 0x30]
        let alphaClientDev = lanAlpha.attachDevice(mac: alphaClientMac)
        defer { alphaClientDev.close() }
        let alphaClientIO = LocalAppleTalkService(device: alphaClientDev, mac: alphaClientMac)

        let (alphaAddr, alphaDisc) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "alpha", io: alphaClientIO, replySocket: 0x21, fetchZoneList: true,
            probeTimeout: .seconds(2), queryTimeout: .seconds(2)
        )
        #expect(alphaDisc.zones == ["Alpha", "Backbone", "Gamma"])

        let found = try await AppleTalkZoneDiscovery.nbpLookup(
            io: alphaClientIO,
            localAddress: alphaAddr,
            replySocket: 0x21,
            router: alphaDisc.router,
            object: "=",
            type: "AFPServer",
            zone: "Gamma",
            timeout: .seconds(2),
            retryInterval: .milliseconds(250)
        )
        #expect(found.count == 1)
        #expect(found.first?.object == "GammaBox")
        #expect(sawFwdReqLock.withLock { sawFwdReq })

        await router2.stop()
        await router1.stop()
    }

    // MARK: - 3. Hop Count Increment & Drop at 15

    @Test("Hop count increments on forward and drops at hop count 15")
    func hopCountIncrementAndDropAt15() async throws {
        let lanA = RouterTestSwitch()
        let lanB = RouterTestSwitch()

        let cfgA = RouterPortConfig(
            id: "a", kind: .etherTalk, interface: "a", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 10, end: 10), zones: ["ZoneA"], preferredNode: 1
        )
        let cfgB = RouterPortConfig(
            id: "b", kind: .etherTalk, interface: "b", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 20, end: 20), zones: ["ZoneB"], preferredNode: 1
        )
        let macA: [UInt8] = [0x02, 0xCC, 0x01, 0, 0, 1]
        let macB: [UInt8] = [0x02, 0xCC, 0x02, 0, 0, 1]
        let devA = lanA.attachDevice(mac: macA)
        let devB = lanB.attachDevice(mac: macB)
        defer { devA.close(); devB.close() }

        let router = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [cfgA, cfgB]),
            ports: [
                EtherTalkRouterPort(config: cfgA, device: devA, mac: macA, probeCount: 2, probeInterval: .milliseconds(5)),
                EtherTalkRouterPort(config: cfgB, device: devB, mac: macB, probeCount: 2, probeInterval: .milliseconds(5)),
            ]
        )
        try await router.start()
        defer { Task { await router.stop() } }

        let observedLock = NSLock()
        nonisolated(unsafe) var observedHops: [(payload: Data, hopCount: UInt8)] = []
        lanB.tap { frame in
            guard let parsed = EtherTalkFramer.parse(frame), parsed.isAppleTalk,
                  let ddp = DDPHelper.parse(parsed.payload, lapType: 2),
                  ddp.protocolType == 0x2A else { return }
            observedLock.withLock { observedHops.append((ddp.payload, ddp.hopCount)) }
        }

        let senderMac: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x0A, 0x05]
        let src = AppleTalkAddress(network: 10, node: 5, socket: 128)
        let dst = AppleTalkAddress(network: 20, node: 9, socket: 128)

        // Packet with hopCount = 14 -> forwarded to LAN B with hopCount = 15
        let okDDP = DDPHelper.buildLongHeader(destination: dst, source: src, protocolType: 0x2A, payload: Data("hop14".utf8), hopCount: 14)
        lanA.forward(EtherTalkFramer.buildAppleTalkFrame(destination: MacAddress(bytes: macA), source: MacAddress(bytes: senderMac), payload: okDDP), from: senderMac)

        // Packet with hopCount = 15 -> MUST be dropped!
        let dropDDP = DDPHelper.buildLongHeader(destination: dst, source: src, protocolType: 0x2A, payload: Data("hop15".utf8), hopCount: 15)
        lanA.forward(EtherTalkFramer.buildAppleTalkFrame(destination: MacAddress(bytes: macA), source: MacAddress(bytes: senderMac), payload: dropDDP), from: senderMac)

        let hopDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < hopDeadline {
            let snap = await router.snapshot()
            let count = observedLock.withLock { observedHops.count }
            if count >= 1 && snap.stats.hopLimitDrops >= 1 { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        let captured = observedLock.withLock { observedHops }
        #expect(captured.count == 1)
        #expect(captured.first?.payload == Data("hop14".utf8))
        #expect(captured.first?.hopCount == 15)

        let snap = await router.snapshot()
        #expect(snap.stats.hopLimitDrops == 1)
        await router.stop()
    }

    // MARK: - 4. EtherTalk <-> LToUDP Bridging

    @Test("Bridge EtherTalk and LToUDP segments with ZIP discovery and cross-link DDP echo")
    func etherTalkToLToUDPBridging() async throws {
        let lanEth = RouterTestSwitch()
        let ltoBus = LToUDPPacketBus()

        let cfgEth = RouterPortConfig(
            id: "eth0", kind: .etherTalk, interface: "eth0", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 100, end: 105), zones: ["EtherZone"], preferredNode: 1
        )
        let cfgLto = RouterPortConfig(
            id: "ltoudp", kind: .ltoUDP, interface: "239.192.76.84:1954", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 200, end: 200), zones: ["LocalTalk"], preferredNode: 128
        )

        let ethMac: [UInt8] = [0x02, 0xDD, 0x01, 0, 0, 1]
        let ethDev = lanEth.attachDevice(mac: ethMac)
        defer { ethDev.close() }

        let router = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [cfgEth, cfgLto]),
            ports: [
                EtherTalkRouterPort(config: cfgEth, device: ethDev, mac: ethMac, probeCount: 2, probeInterval: .milliseconds(5)),
                LToUDPRouterPort(config: cfgLto, bus: ltoBus, probeCount: 2, probeInterval: .milliseconds(5)),
            ]
        )
        try await router.start()
        defer { Task { await router.stop() } }

        // Attach an EtherTalk echo station on Net 100 ("EtherZone")
        let ethPeerMac: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x01, 0x55]
        let ethPeerDev = lanEth.attachDevice(mac: ethPeerMac)
        defer { ethPeerDev.close() }
        let ethPeerIO = LocalAppleTalkService(device: ethPeerDev, mac: ethPeerMac)
        let (ethPeerAddr, ethDisc) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "eth0", io: ethPeerIO, replySocket: 0x30, fetchZoneList: false, probeTimeout: .seconds(2)
        )
        #expect(ethDisc.myZone == "EtherZone")

        let echoTask = Task {
            while !Task.isCancelled {
                guard let pkt = try? await ethPeerIO.readDDP(until: ContinuousClock.now + .milliseconds(40)) else { continue }
                if pkt.protocolType == DDPConstants.protocolAEP && pkt.payload.first == 0x01 {
                    var resp = Data(pkt.payload)
                    resp[0] = 0x02
                    try? await ethPeerIO.sendDDP(
                        destination: AppleTalkAddress(network: pkt.sourceNet, node: pkt.sourceNode, socket: pkt.sourceSocket),
                        sourceSocket: DDPConstants.aepSocket,
                        protocolType: DDPConstants.protocolAEP,
                        payload: resp
                    )
                }
            }
        }
        defer { echoTask.cancel() }

        // Attach an LToUDP client on the LToUDP bus -> discovers router, zones, and pings EtherTalk station!
        let ltoClient = LToUDPService(probeCount: 2, probeInterval: .milliseconds(5), bus: ltoBus)
        try await ltoClient.open(interface: "ltoudp", promiscuous: false)
        defer { Task { await ltoClient.close() } }

        let (ltoAddr, ltoDisc) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "ltoudp", io: ltoClient, replySocket: 0x31, fetchZoneList: true,
            probeTimeout: .seconds(2), queryTimeout: .seconds(2)
        )
        #expect(ltoAddr.network == 200)
        #expect(ltoDisc.myZone == "LocalTalk")
        #expect(ltoDisc.zones == ["EtherZone", "LocalTalk"])

        let echoReq = Data([0x01]) + Data("Hello from LocalTalk!".utf8)
        try await ltoClient.sendDDP(
            destination: AppleTalkAddress(network: ethPeerAddr.network, node: ethPeerAddr.node, socket: DDPConstants.aepSocket),
            sourceSocket: 0x31,
            protocolType: DDPConstants.protocolAEP,
            payload: echoReq
        )

        var gotEchoReply = false
        let echoDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < echoDeadline {
            if let dgram = try await ltoClient.readDDP(),
               dgram.protocolType == DDPConstants.protocolAEP,
               dgram.payload.first == 0x02,
               dgram.payload.dropFirst() == Data("Hello from LocalTalk!".utf8) {
                gotEchoReply = true
                break
            }
        }
        #expect(gotEchoReply)
        await router.stop()
    }

    // MARK: - 5. EtherTalk <-> AURP Tunnel Bridging Between Two Routers

    @Test("Bridge two AppleTalkRouters across an RFC 1504 AURP tunnel")
    func aurpTunnelBridging() async throws {
        let lanWest = RouterTestSwitch()
        let lanEast = RouterTestSwitch()
        let (linkWest, linkEast) = AURPLoopbackWireLink.makePair(
            diA: .ipv4(10, 1, 0, 1),
            diB: .ipv4(10, 2, 0, 1)
        )

        let westEthCfg = RouterPortConfig(
            id: "west-eth", kind: .etherTalk, interface: "west-eth", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 100, end: 105), zones: ["West"], preferredNode: 1
        )
        let westAurpCfg = RouterPortConfig(id: "aurp-east", kind: .aurp, interface: "10.2.0.1:387", seedMode: .nonSeed)

        let eastEthCfg = RouterPortConfig(
            id: "east-eth", kind: .etherTalk, interface: "east-eth", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 300, end: 305), zones: ["East"], preferredNode: 1
        )
        let eastAurpCfg = RouterPortConfig(id: "aurp-west", kind: .aurp, interface: "10.1.0.1:387", seedMode: .nonSeed)

        let westMac: [UInt8] = [0x02, 0xEE, 0x01, 0, 0, 1]
        let eastMac: [UInt8] = [0x02, 0xEE, 0x02, 0, 0, 1]
        let westDev = lanWest.attachDevice(mac: westMac)
        let eastDev = lanEast.attachDevice(mac: eastMac)
        defer { westDev.close(); eastDev.close() }

        let routerEast = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [eastEthCfg, eastAurpCfg]),
            ports: [
                EtherTalkRouterPort(config: eastEthCfg, device: eastDev, mac: eastMac, probeCount: 2, probeInterval: .milliseconds(5)),
                AURPRouterPort(config: eastAurpCfg, link: linkEast, passiveOnly: true),
            ]
        )
        let routerWest = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [westEthCfg, westAurpCfg]),
            ports: [
                EtherTalkRouterPort(config: westEthCfg, device: westDev, mac: westMac, probeCount: 2, probeInterval: .milliseconds(5)),
                AURPRouterPort(config: westAurpCfg, link: linkWest, passiveOnly: false, handshakeTimeout: .seconds(5)),
            ]
        )

        try await routerEast.start()
        try await routerWest.start()
        defer {
            Task { await routerWest.stop() }
            Task { await routerEast.stop() }
        }

        // West router must learn East's 300-305 route and "East" zone via RFC 1504 Open/RI/ZI handshake
        let snapWest = await routerWest.snapshot()
        #expect(snapWest.zones.map(\.zoneName) == ["East", "West"])
        #expect(snapWest.routes.contains { $0.networkRange == AppleTalkNetworkRange(start: 300, end: 305) })

        // Verify East router answers West station's AEP echo routed across the AURP tunnel!
        // First make East know West's route too by attaching a listener on East that echoes AEP
        let eastHostMac: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x0E, 0x10]
        let eastHostDev = lanEast.attachDevice(mac: eastHostMac)
        defer { eastHostDev.close() }

        let receivedLock = NSLock()
        nonisolated(unsafe) var receivedOnEast: Data?
        lanEast.tap { frame in
            guard let parsed = EtherTalkFramer.parse(frame), parsed.isAppleTalk,
                  let ddp = DDPHelper.parse(parsed.payload, lapType: 2),
                  ddp.protocolType == DDPConstants.protocolAEP,
                  ddp.destination.network == 300 else { return }
            receivedLock.withLock { receivedOnEast = ddp.payload }
        }

        let westClientMac: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x0A, 0x10]
        let westClientDev = lanWest.attachDevice(mac: westClientMac)
        defer { westClientDev.close() }
        let westClientIO = LocalAppleTalkService(device: westClientDev, mac: westClientMac)
        let (_, westDisc) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "west-eth", io: westClientIO, replySocket: 0x40, fetchZoneList: true,
            probeTimeout: .seconds(2), queryTimeout: .seconds(2)
        )
        #expect(westDisc.zones == ["East", "West"])

        let pingPayload = Data([0x01]) + Data("AURP Tunnel Ping".utf8)
        try await westClientIO.sendDDP(
            destination: AppleTalkAddress(network: 300, node: 10, socket: DDPConstants.aepSocket),
            sourceSocket: 0x40,
            protocolType: DDPConstants.protocolAEP,
            payload: pingPayload
        )

        let tunnelPingDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < tunnelPingDeadline {
            if receivedLock.withLock({ receivedOnEast != nil }) { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(receivedLock.withLock { receivedOnEast } == pingPayload)

        await routerWest.stop()
        await routerEast.stop()
    }

    // MARK: - 6. Soft-Seed Port Fallback & Adoption

    @Test("Soft-seed port seeds when alone and adopts existing router when one is present")
    func softSeedFallbackAndAdoption() async throws {
        // Case A: Soft-seed alone -> asserts configured seed range & zone after probe timeout
        let lanAlone = RouterTestSwitch()
        let aloneCfg = RouterPortConfig(
            id: "soft-alone", kind: .etherTalk, interface: "soft-alone", seedMode: .softSeed,
            networkRange: AppleTalkNetworkRange(start: 400, end: 405), zones: ["FallbackZone"], preferredNode: 1
        )
        let aloneMac: [UInt8] = [0x02, 0xF1, 0x01, 0, 0, 1]
        let aloneDev = lanAlone.attachDevice(mac: aloneMac)
        defer { aloneDev.close() }

        let routerAlone = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [aloneCfg], softSeedProbeTimeout: .milliseconds(120)),
            ports: [EtherTalkRouterPort(config: aloneCfg, device: aloneDev, mac: aloneMac, probeCount: 2, probeInterval: .milliseconds(5))]
        )
        try await routerAlone.start()
        defer { Task { await routerAlone.stop() } }

        var seeded = false
        let seedDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < seedDeadline {
            let s = await routerAlone.snapshot()
            if s.ports.first?.isSeeded == true && s.zones.map(\.zoneName) == ["FallbackZone"] {
                seeded = true
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(seeded)

        // Case B: Second soft-seed router joins the same LAN with different fallback config ->
        // must adopt routerAlone's range (400-405) & zone ("FallbackZone") instead of conflicting!
        let joinCfg = RouterPortConfig(
            id: "soft-join", kind: .etherTalk, interface: "soft-join", seedMode: .softSeed,
            networkRange: AppleTalkNetworkRange(start: 900, end: 905), zones: ["ConflictZone"], preferredNode: 2
        )
        let joinMac: [UInt8] = [0x02, 0xF2, 0x01, 0, 0, 2]
        let joinDev = lanAlone.attachDevice(mac: joinMac)
        defer { joinDev.close() }

        let routerJoin = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [joinCfg], softSeedProbeTimeout: .seconds(4)),
            ports: [EtherTalkRouterPort(config: joinCfg, device: joinDev, mac: joinMac, probeCount: 2, probeInterval: .milliseconds(5))]
        )
        try await routerJoin.start()
        defer { Task { await routerJoin.stop() } }

        var adopted = false
        var lastRange: AppleTalkNetworkRange?
        var lastZones: [String] = []
        let adoptDeadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < adoptDeadline {
            let s = await routerJoin.snapshot()
            lastRange = s.ports.first?.networkRange
            lastZones = s.zones.map(\.zoneName)
            if lastRange == AppleTalkNetworkRange(start: 400, end: 405) &&
               lastZones == ["FallbackZone"] {
                adopted = true
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(
            adopted,
            "Expected routerJoin to adopt 400-405 / FallbackZone; got range=\(String(describing: lastRange)), zones=\(lastZones)"
        )

        await routerJoin.stop()
        await routerAlone.stop()
    }

    // MARK: - 7. EtherTalk <-> TashTalk USB LocalTalk Bridging

    @Test("EtherTalk and TashTalk Phase 1 LocalTalk ports bridge RTMP, ZIP, and cross-zone DDP/AEP traffic")
    func etherTalkToTashTalkBridging() async throws {
        let lanEth = RouterTestSwitch()
        let ttBus = VirtualTashTalkBus()

        let cfgEth = RouterPortConfig(
            id: "ethEng",
            kind: .etherTalk,
            interface: "ethEng",
            seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 100, end: 105),
            zones: ["Engineering"],
            preferredNode: 1
        )
        let cfgTT = RouterPortConfig(
            id: "tashtalk:cu.usbserial-test",
            kind: .tashTalk,
            interface: "/dev/cu.usbserial-test",
            seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 300, end: 300),
            zones: ["LocalTalk"],
            preferredNode: 128
        )

        let ethMac: [UInt8] = [0x02, 0xCC, 0x01, 0, 0, 1]
        let ethDev = lanEth.attachDevice(mac: ethMac)
        defer { ethDev.close() }
        let routerTTStream = ttBus.attachPort(name: "router-tashtalk")

        let portEth = EtherTalkRouterPort(config: cfgEth, device: ethDev, mac: ethMac, probeCount: 2, probeInterval: .milliseconds(5))
        let portTT = TashTalkRouterPort(config: cfgTT, serialStream: routerTTStream, probeCount: 2, probeInterval: .milliseconds(5))

        let router = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [cfgEth, cfgTT]),
            ports: [portEth, portTT]
        )
        try await router.start()
        defer { Task { await router.stop() } }

        // Verify router programmed its server node (128) into TashTalk's 256-bit bitmap
        let routerBitmap = try #require(await ttBus.nodeBitmap(for: routerTTStream.id))
        #expect(routerBitmap.contains(128))
        #expect(!routerBitmap.contains(0))
        #expect(!routerBitmap.contains(255))

        // Classic Mac on TashTalk LocalTalk segment discovers router, learns Net 300 and zones!
        let macTTStream = ttBus.attachPort(name: "mac-se")
        let macTTService = TashTalkService(
            preferredNode: 42,
            probeCount: 2,
            probeInterval: .milliseconds(5),
            serialStream: macTTStream
        )
        try await macTTService.open(interface: "tashtalk:///dev/cu.usbserial-test", promiscuous: true)
        defer { Task { await macTTService.close() } }

        let (macAddr, ttDiscovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "tashtalk:///dev/cu.usbserial-test",
            io: macTTService,
            replySocket: 0x20,
            fetchZoneList: true,
            probeTimeout: .seconds(2),
            queryTimeout: .seconds(2)
        )
        #expect(macAddr.network == 300)
        #expect(macAddr.node == 42)
        #expect(ttDiscovery.myZone == "LocalTalk")
        #expect(Set(ttDiscovery.zones) == Set(["Engineering", "LocalTalk"]))

        // EtherTalk workstation on Net 100 discovers router and sends AEP Ping to Classic Mac on Net 300!
        let ethClientMac: [UInt8] = [0x02, 0xCC, 0x01, 0, 0, 0x42]
        let ethClientDev = lanEth.attachDevice(mac: ethClientMac)
        defer { ethClientDev.close() }
        let ethClientService = LocalAppleTalkService(device: ethClientDev, mac: ethClientMac)
        try await ethClientService.open(interface: "ethEng", promiscuous: true)
        defer { Task { await ethClientService.close() } }

        let (ethAddr, _) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "ethEng",
            io: ethClientService,
            replySocket: 0x22,
            fetchZoneList: false,
            probeTimeout: .seconds(2)
        )
        #expect((100...105).contains(ethAddr.network))

        // Keep macTTService's reader active so its built-in AEP echoer answers the routed ping!
        let pumpTask = Task {
            while !Task.isCancelled {
                _ = try? await macTTService.readDDP()
            }
        }
        defer { pumpTask.cancel() }

        let pingClient = AEPPingClient(io: ethClientService)
        let pingResult = try await pingClient.ping(
            target: AppleTalkAddress(network: 300, node: 42, socket: DDPConstants.aepSocket),
            configuration: AEPPingConfiguration(
                count: 2,
                interval: .milliseconds(30),
                timeout: .seconds(3),
                payloadSize: 16,
                sourceSocket: 0x55
            )
        )
        #expect(pingResult.replies.count == 2)
        #expect(pingResult.replies.allSatisfy { $0.responder == AppleTalkAddress(network: 300, node: 42, socket: DDPConstants.aepSocket) })

        let snap = await router.snapshot()
        #expect(snap.ports.contains(where: { $0.kind == .tashTalk && $0.isActive }))
        #expect(snap.stats.totalForwarded >= 4)

        await router.stop()
    }

    // MARK: - 8. Shared "AfterTalk" Zone Across Soft-Seed EtherTalk, LToUDP & TashTalk

    @Test("Share AfterTalk zone across soft-seed EtherTalk, LToUDP, and TashTalk with bidirectional NBP discovery")
    func sharedAfterTalkZoneAcrossEtherTalkLToUDPAndTashTalk() async throws {
        let lanEth = RouterTestSwitch()
        let ltoBus = LToUDPPacketBus()
        let ttBus = VirtualTashTalkBus()

        let cfgEth = RouterPortConfig(
            id: "eth0",
            kind: .etherTalk,
            interface: "eth0",
            seedMode: .softSeed,
            networkRange: AppleTalkNetworkRange(start: 100, end: 105),
            zones: [RouterPortConfig.defaultZoneName],
            preferredNode: 1
        )
        let cfgLto = RouterPortConfig(
            id: "ltoudp",
            kind: .ltoUDP,
            interface: "\(LToUDPConstants.defaultMulticastGroup):\(LToUDPConstants.defaultPort)",
            seedMode: .softSeed,
            networkRange: AppleTalkNetworkRange(start: 200, end: 200),
            zones: [RouterPortConfig.defaultZoneName],
            preferredNode: 128
        )
        let cfgTT = RouterPortConfig(
            id: "tashtalk:cu.usbserial-shared",
            kind: .tashTalk,
            interface: "/dev/cu.usbserial-shared",
            seedMode: .softSeed,
            networkRange: AppleTalkNetworkRange(start: 300, end: 300),
            zones: [RouterPortConfig.defaultZoneName],
            preferredNode: 129
        )

        let ethMac: [UInt8] = [0x02, 0xAF, 0x01, 0, 0, 1]
        let ethDev = lanEth.attachDevice(mac: ethMac)
        defer { ethDev.close() }
        let routerTTStream = ttBus.attachPort(name: "router-tt-shared")

        let router = AppleTalkRouter(
            config: AppleTalkRouterConfig(
                ports: [cfgEth, cfgLto, cfgTT],
                softSeedProbeTimeout: .milliseconds(80)
            ),
            ports: [
                EtherTalkRouterPort(config: cfgEth, device: ethDev, mac: ethMac, probeCount: 2, probeInterval: .milliseconds(5)),
                LToUDPRouterPort(config: cfgLto, bus: ltoBus, probeCount: 2, probeInterval: .milliseconds(5)),
                TashTalkRouterPort(config: cfgTT, serialStream: routerTTStream, probeCount: 2, probeInterval: .milliseconds(5)),
            ]
        )
        try await router.start()
        defer { Task { await router.stop() } }

        // Wait for soft-seed probe fallback to seed all three ports with "AfterTalk"
        var snap = await router.snapshot()
        let sharedSeedDeadline = ContinuousClock.now + .seconds(5)
        while !snap.ports.allSatisfy(\.isSeeded) && ContinuousClock.now < sharedSeedDeadline {
            try await Task.sleep(for: .milliseconds(20))
            snap = await router.snapshot()
        }
        #expect(snap.ports.count == 3)
        #expect(snap.ports.allSatisfy { $0.isSeeded })
        #expect(snap.zones.count == 1)
        #expect(snap.zones.first?.zoneName == "AfterTalk")
        #expect(snap.zones.first?.networks == [
            AppleTalkNetworkRange(start: 100, end: 105),
            AppleTalkNetworkRange(start: 200, end: 200),
            AppleTalkNetworkRange(start: 300, end: 300),
        ])
        #expect(Set(snap.zones.first?.portIDs ?? []) == Set(["eth0", "ltoudp", "tashtalk:cu.usbserial-shared"]))

        // 1. Start AFPServer "EtherMac" on EtherTalk (Net 100, zone "AfterTalk")
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-shared-zone-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let ethServerMac: [UInt8] = [0x02, 0xAF, 0x01, 0, 0, 0x10]
        let ethServerDev = lanEth.attachDevice(mac: ethServerMac)
        defer { ethServerDev.close() }
        let ethServerService = LocalAppleTalkService(device: ethServerDev, mac: ethServerMac)
        let (ethServerAddr, ethServerDisc) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "eth0",
            io: ethServerService,
            replySocket: 0x20,
            fetchZoneList: true,
            probeTimeout: .seconds(2),
            queryTimeout: .seconds(2)
        )
        #expect((100...105).contains(ethServerAddr.network))
        #expect(ethServerDisc.myZone == "AfterTalk")
        #expect(ethServerDisc.router?.onlyOneZone == true)
        #expect(ethServerDisc.zones == ["AfterTalk"])

        let ethAFP = try await AFPServerCore(
            config: AFPServerConfig(
                serverName: "EtherMac",
                interface: "eth0",
                localNode: ethServerAddr.node,
                network: ethServerAddr.network,
                allowGuest: true
            ),
            volumes: [LocalFilesystemVolume(name: "Shared", volumeID: 1, rootPath: tempRoot)],
            ioFactory: { ethServerService }
        )
        let ethAFPTask = Task { try await ethAFP.start() }
        defer {
            ethAFPTask.cancel()
            Task { await ethAFP.stop() }
        }

        // 2. Start AFPServer "ClassicSE" on TashTalk (Net 300, zone "AfterTalk")
        let ttServerStream = ttBus.attachPort(name: "classic-se-shared")
        let ttServerService = TashTalkService(
            preferredNode: 42,
            probeCount: 2,
            probeInterval: .milliseconds(5),
            serialStream: ttServerStream
        )
        try await ttServerService.open(interface: "tashtalk:///dev/cu.usbserial-shared", promiscuous: true)
        defer { Task { await ttServerService.close() } }
        let (ttServerAddr, ttServerDisc) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "tashtalk:///dev/cu.usbserial-shared",
            io: ttServerService,
            replySocket: 0x21,
            fetchZoneList: true,
            probeTimeout: .seconds(2),
            queryTimeout: .seconds(2)
        )
        #expect(ttServerAddr.network == 300)
        #expect(ttServerDisc.myZone == "AfterTalk")
        #expect(ttServerDisc.zones == ["AfterTalk"])

        let ttAFP = try await AFPServerCore(
            config: AFPServerConfig(
                serverName: "ClassicSE",
                interface: "tashtalk:///dev/cu.usbserial-shared",
                localNode: ttServerAddr.node,
                network: ttServerAddr.network,
                allowGuest: true
            ),
            volumes: [LocalFilesystemVolume(name: "SE HD", volumeID: 1, rootPath: tempRoot)],
            ioFactory: { ttServerService }
        )
        let ttAFPTask = Task { try await ttAFP.start() }
        defer {
            ttAFPTask.cancel()
            Task { await ttAFP.stop() }
        }
        await ethAFP.waitUntilListening()
        await ttAFP.waitUntilListening()

        // 3. LToUDP client on Net 200 queries zone "*" (Classic LocalTalk OOB Chooser behavior):
        //    Router rewrites "*" -> "AfterTalk" and fans out LkUp to EtherTalk + LToUDP + TashTalk!
        let ltoClient = LToUDPService(probeCount: 2, probeInterval: .milliseconds(5), bus: ltoBus)
        try await ltoClient.open(interface: "ltoudp", promiscuous: false)
        defer { Task { await ltoClient.close() } }

        let (ltoAddr, ltoDisc) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "ltoudp",
            io: ltoClient,
            replySocket: 0x31,
            fetchZoneList: true,
            probeTimeout: .seconds(2),
            queryTimeout: .seconds(2)
        )
        #expect(ltoAddr.network == 200)
        #expect(ltoDisc.myZone == "AfterTalk")
        #expect(ltoDisc.zones == ["AfterTalk"])

        let foundFromLToUDP = try await AppleTalkZoneDiscovery.nbpLookup(
            io: ltoClient,
            localAddress: ltoAddr,
            replySocket: 0x31,
            router: ltoDisc.router,
            object: "=",
            type: "AFPServer",
            zone: "*",
            timeout: .seconds(2),
            retryInterval: .milliseconds(250)
        )
        let ltoNames = Set(foundFromLToUDP.map(\.object))
        #expect(ltoNames.contains("EtherMac"))
        #expect(ltoNames.contains("ClassicSE"))

        // 4. EtherTalk client on Net 100 queries zone "AfterTalk" and finds both EtherMac and ClassicSE!
        let ethClientMac: [UInt8] = [0x02, 0xAF, 0x01, 0, 0, 0x20]
        let ethClientDev = lanEth.attachDevice(mac: ethClientMac)
        defer { ethClientDev.close() }
        let ethClientService = LocalAppleTalkService(device: ethClientDev, mac: ethClientMac)
        let (ethClientAddr, ethClientDisc) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "eth0",
            io: ethClientService,
            replySocket: 0x22,
            fetchZoneList: true,
            probeTimeout: .seconds(2),
            queryTimeout: .seconds(2)
        )
        #expect(ethClientDisc.myZone == "AfterTalk")
        #expect(ethClientDisc.zones == ["AfterTalk"])

        let foundFromEtherTalk = try await AppleTalkZoneDiscovery.nbpLookup(
            io: ethClientService,
            localAddress: ethClientAddr,
            replySocket: 0x22,
            router: ethClientDisc.router,
            object: "=",
            type: "AFPServer",
            zone: "AfterTalk",
            timeout: .seconds(2),
            retryInterval: .milliseconds(250)
        )
        let ethNames = Set(foundFromEtherTalk.map(\.object))
        #expect(ethNames.contains("EtherMac"))
        #expect(ethNames.contains("ClassicSE"))

        await router.stop()
    }
}
