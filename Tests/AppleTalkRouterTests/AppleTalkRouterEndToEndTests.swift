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
@testable import AppleTalkRouter

/// In-memory Ethernet L2 switch routing frames between `QueuedFrameDevice` ports.
internal final class RouterTestSwitch: @unchecked Sendable {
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

    @Test("Hop count increments on forward, delivers hop 15 on directly connected net, and drops hop 15 to next IR (Ch. 4 p. 4-17, Ch. 5 Fig. 5-7)")
    func hopCountIncrementAndDropAt15() async throws {
        let lanA = RouterTestSwitch()
        let lanB = RouterTestSwitch()
        let lanC = RouterTestSwitch()

        let cfgA = RouterPortConfig(
            id: "a", kind: .etherTalk, interface: "a", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 10, end: 10), zones: ["ZoneA"], preferredNode: 1
        )
        let cfgB1 = RouterPortConfig(
            id: "b1", kind: .etherTalk, interface: "b1", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 20, end: 20), zones: ["ZoneB"], preferredNode: 1
        )
        let cfgB2 = RouterPortConfig(
            id: "b2", kind: .etherTalk, interface: "b2", seedMode: .nonSeed,
            networkRange: nil, zones: [], preferredNode: 2
        )
        let cfgC = RouterPortConfig(
            id: "c", kind: .etherTalk, interface: "c", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 30, end: 30), zones: ["ZoneC"], preferredNode: 1
        )
        let macA: [UInt8] = [0x02, 0xCC, 0x01, 0, 0, 1]
        let macB1: [UInt8] = [0x02, 0xCC, 0x02, 0, 0, 1]
        let macB2: [UInt8] = [0x02, 0xCC, 0x02, 0, 0, 2]
        let macC: [UInt8] = [0x02, 0xCC, 0x03, 0, 0, 1]
        let devA = lanA.attachDevice(mac: macA)
        let devB1 = lanB.attachDevice(mac: macB1)
        let devB2 = lanB.attachDevice(mac: macB2)
        let devC = lanC.attachDevice(mac: macC)
        defer { devA.close(); devB1.close(); devB2.close(); devC.close() }

        let router1 = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [cfgA, cfgB1], rtmpBroadcastInterval: .milliseconds(100)),
            ports: [
                EtherTalkRouterPort(config: cfgA, device: devA, mac: macA, probeCount: 2, probeInterval: .milliseconds(5)),
                EtherTalkRouterPort(config: cfgB1, device: devB1, mac: macB1, probeCount: 2, probeInterval: .milliseconds(5)),
            ]
        )
        let router2 = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [cfgB2, cfgC], rtmpBroadcastInterval: .milliseconds(100)),
            ports: [
                EtherTalkRouterPort(config: cfgB2, device: devB2, mac: macB2, probeCount: 2, probeInterval: .milliseconds(5)),
                EtherTalkRouterPort(config: cfgC, device: devC, mac: macC, probeCount: 2, probeInterval: .milliseconds(5)),
            ]
        )
        try await router1.start()
        try await router2.start()
        defer { Task { await router2.stop(); await router1.stop() } }

        // Wait until router1 learns net 30 (distance == 1 via router2)
        let routeDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < routeDeadline {
            let snap = await router1.snapshot()
            if snap.routes.contains(where: { $0.networkRange.start == 30 && $0.hops > 0 }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }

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
        let directDst = AppleTalkAddress(network: 20, node: 9, socket: 128)
        let remoteDst = AppleTalkAddress(network: 30, node: 9, socket: 128)

        // 1. Packet with hopCount = 14 to directly connected LAN B -> forwarded with hopCount = 15
        let okDDP = DDPHelper.buildLongHeader(destination: directDst, source: src, protocolType: 0x2A, payload: Data("hop14".utf8), hopCount: 14)
        lanA.forward(EtherTalkFramer.buildAppleTalkFrame(destination: MacAddress(bytes: macA), source: MacAddress(bytes: senderMac), payload: okDDP), from: senderMac)

        // 2. Packet with hopCount = 15 to directly connected LAN B (distance == 0) -> MUST be delivered (hopCount stays 15, Ch. 4 p. 4-17)
        let directHop15 = DDPHelper.buildLongHeader(destination: directDst, source: src, protocolType: 0x2A, payload: Data("hop15-direct".utf8), hopCount: 15)
        lanA.forward(EtherTalkFramer.buildAppleTalkFrame(destination: MacAddress(bytes: macA), source: MacAddress(bytes: senderMac), payload: directHop15), from: senderMac)

        // 3. Packet with hopCount = 15 to remote LAN C (distance > 0, nextIR) -> MUST be dropped!
        let dropDDP = DDPHelper.buildLongHeader(destination: remoteDst, source: src, protocolType: 0x2A, payload: Data("hop15-remote".utf8), hopCount: 15)
        lanA.forward(EtherTalkFramer.buildAppleTalkFrame(destination: MacAddress(bytes: macA), source: MacAddress(bytes: senderMac), payload: dropDDP), from: senderMac)

        let hopDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < hopDeadline {
            let snap = await router1.snapshot()
            let count = observedLock.withLock { observedHops.count }
            if count >= 2 && snap.stats.hopLimitDrops >= 1 { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        let captured = observedLock.withLock { observedHops }
        #expect(captured.count == 2)
        #expect(captured.contains(where: { $0.payload == Data("hop14".utf8) && $0.hopCount == 15 }))
        #expect(captured.contains(where: { $0.payload == Data("hop15-direct".utf8) && $0.hopCount == 15 }))

        let snap = await router1.snapshot()
        #expect(snap.stats.hopLimitDrops == 1)
        await router2.stop()
        await router1.stop()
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

        // Verify AppleTalkRouter recorded both directions of the cross-fabric unicast flow
        // (LocalTalk client <-> EtherTalk peer) for live Network Map Node A -> Node B pulses!
        let routedFlows = await router.routedFlowSnapshot()
        let reqFlow = AppleTalkFlowKey(
            source: AppleTalkPeerKey(network: ltoAddr.network, node: ltoAddr.node),
            destination: AppleTalkPeerKey(network: ethPeerAddr.network, node: ethPeerAddr.node)
        )
        let repFlow = AppleTalkFlowKey(
            source: AppleTalkPeerKey(network: ethPeerAddr.network, node: ethPeerAddr.node),
            destination: AppleTalkPeerKey(network: ltoAddr.network, node: ltoAddr.node)
        )
        #expect((routedFlows.peerFlows[reqFlow] ?? 0) >= 1)
        #expect((routedFlows.peerFlows[repFlow] ?? 0) >= 1)
        #expect(routedFlows.rxPackets == 0)
        #expect(routedFlows.txPackets == 0)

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
                AURPRouterPort(config: westAurpCfg, link: linkWest, passiveOnly: false, handshakeTimeout: .seconds(15)),
            ]
        )

        try await routerEast.start()
        try await routerWest.start()
        defer {
            Task { await routerWest.stop() }
            Task { await routerEast.stop() }
        }

        // West router must learn East's 300-305 route and "East" zone via RFC 1504 Open/RI/ZI handshake
        let aurpDeadline = ContinuousClock.now + .seconds(10)
        var snapWest = await routerWest.snapshot()
        while ContinuousClock.now < aurpDeadline &&
            (snapWest.zones.map(\.zoneName) != ["East", "West"] ||
             !snapWest.routes.contains { $0.networkRange == AppleTalkNetworkRange(start: 300, end: 305) }) {
            try await Task.sleep(for: .milliseconds(25))
            snapWest = await routerWest.snapshot()
        }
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
            probeTimeout: .seconds(6), queryTimeout: .seconds(6)
        )
        #expect(westDisc.zones == ["East", "West"])

        let pingPayload = Data([0x01]) + Data("AURP Tunnel Ping".utf8)
        try await westClientIO.sendDDP(
            destination: AppleTalkAddress(network: 300, node: 10, socket: DDPConstants.aepSocket),
            sourceSocket: 0x40,
            protocolType: DDPConstants.protocolAEP,
            payload: pingPayload
        )

        let tunnelPingDeadline = ContinuousClock.now + .seconds(10)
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
            // Upper bounds only: each query returns as soon as the router answers. If GetZoneList
            // times out, discovery falls back to just the node's own zone.
            probeTimeout: .seconds(10),
            queryTimeout: .seconds(20)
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
            probeTimeout: .seconds(10)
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

        // The router counts a datagram after its send returns, so the last echo reply can reach
        // the workstation before it is counted.
        var snap = await router.snapshot()
        let forwardedDeadline = ContinuousClock.now + .seconds(3)
        while snap.stats.totalForwarded < 4 && ContinuousClock.now < forwardedDeadline {
            try await Task.sleep(for: .milliseconds(15))
            snap = await router.snapshot()
        }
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

    // MARK: - 11. Strict Pairwise P2P Isolation vs. Local LAN Bridge & AURP <-> AURP Transit

    /// Minimal in-memory exterior (`kind == .p2p` or `.aurp`) `RouterPort` for router-layer isolation tests.
    private actor MockP2PExteriorPort: RouterPort {
        nonisolated let id: String
        nonisolated let config: RouterPortConfig
        nonisolated var isExtended: Bool { true }
        nonisolated var supportsMulticast: Bool { false }

        private var address: AppleTalkAddress
        private var onPacket: (@Sendable (IncomingRouterPacket) -> Void)?
        private var onExteriorEvent: (@Sendable (ExteriorPortRoutingEvent) async -> Void)?
        private var exportProvider: (@Sendable () async -> (routes: [AURPRouteTuple], zones: [UInt16: [String]]))?
        private var initialExportedRoutes: [AURPRouteTuple] = []
        private var initialExportedZones: [UInt16: [String]] = [:]
        private var sentDDPs: [DDPDatagram] = []
        private var pushedUpdates: [[AURPEventTuple]] = []

        init(
            id: String,
            kind: RouterPortKind = .p2p,
            address: AppleTalkAddress,
            policy: PortForwardingPolicy
        ) {
            self.id = id
            self.address = address
            self.config = RouterPortConfig(
                id: id,
                kind: kind,
                interface: "\(kind.rawValue)://\(id)",
                seedMode: .nonSeed,
                forwardingPolicy: policy
            )
        }

        func open(
            onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void,
            onExteriorEvent: @escaping @Sendable (ExteriorPortRoutingEvent) async -> Void,
            exportRoutesAndZones: @escaping @Sendable () async -> (routes: [AURPRouteTuple], zones: [UInt16: [String]])
        ) async throws -> AppleTalkAddress {
            self.onPacket = onPacket
            self.onExteriorEvent = onExteriorEvent
            self.exportProvider = exportRoutesAndZones
            // Mirror P2PRouterPort.open(): immediately pull routes during open() to catch any
            // registration-order race before `activePorts[port.id]` is populated.
            let exported = await exportRoutesAndZones()
            self.initialExportedRoutes = exported.routes
            self.initialExportedZones = exported.zones
            return address
        }

        func updateAddress(network: UInt16, node: UInt8) async throws {
            address = AppleTalkAddress(network: network, node: node, socket: 0)
        }

        func currentAddress() async -> AppleTalkAddress { address }

        func sendDDP(_ datagram: DDPDatagram, target: RouterPortDeliveryTarget) async throws {
            sentDDPs.append(datagram)
        }

        func pushExteriorUpdate(_ events: [AURPEventTuple]) async {
            pushedUpdates.append(events)
        }

        func close() async {}

        func advertise(range: AppleTalkNetworkRange, zone: String) async {
            let tuple = AURPRouteTuple(
                rangeStart: range.start,
                rangeEnd: range.end,
                isExtended: range.start != range.end,
                distance: 1
            )
            await onExteriorEvent?(.routesSynced(
                portID: id,
                routes: [tuple],
                zonesByNetwork: [range.start: [zone]]
            ))
        }

        func injectDDP(_ datagram: DDPDatagram) {
            onPacket?(IncomingRouterPacket(portID: id, datagram: datagram))
        }

        func fetchExportedNow() async -> [AURPRouteTuple] {
            guard let exportProvider else { return [] }
            return (await exportProvider()).routes
        }

        func fetchExportedRoutesAndZonesNow() async -> (routes: [AURPRouteTuple], zones: [UInt16: [String]]) {
            guard let exportProvider else { return ([], [:]) }
            return await exportProvider()
        }

        func initialExportSnapshot() -> [AURPRouteTuple] { initialExportedRoutes }
        func initialExportZonesSnapshot() -> [UInt16: [String]] { initialExportedZones }
        func receivedDDPs() -> [DDPDatagram] { sentDDPs }
        func receivedExteriorUpdates() -> [[AURPEventTuple]] { pushedUpdates }
    }

    @Test("Strict exterior-to-exterior isolation: forbids P2P<->P2P, P2P<->AURP, and AURP<->AURP routes & DDP, preserves Local LAN<->P2P and Local LAN<->AURP")
    func exteriorToExteriorIsolationAndLocalLANBridging() async throws {
        // Topology around central router (`hub`):
        //   - Local EtherTalk LAN: net 100-105, zone "LocalLAN"
        //   - P2P Peer A (`p2p-a`): net 200, zone "PeerAZone" (allowLocalLANBridge = true)
        //   - P2P Peer B (`p2p-b`): net 300, zone "PeerBZone" (allowLocalLANBridge = true)
        //   - P2P Peer C (`p2p-c`): net 350, zone "PeerCZone" (allowLocalLANBridge = false)
        //   - AURP East A (`aurp-a`): bridged to remote Router A (net 400-405, zone "AURPZoneA")
        //   - AURP East B (`aurp-b`): bridged to remote Router B (net 500-505, zone "AURPZoneB")

        let lanLocal = RouterTestSwitch()
        let lanAurpA = RouterTestSwitch()
        let lanAurpB = RouterTestSwitch()

        let (linkHubToAurpA, linkAurpAToHub) = AURPLoopbackWireLink.makePair(
            diA: .ipv4(10, 0, 0, 1),
            diB: .ipv4(10, 1, 0, 1)
        )
        let (linkHubToAurpB, linkAurpBToHub) = AURPLoopbackWireLink.makePair(
            diA: .ipv4(10, 0, 0, 1),
            diB: .ipv4(10, 2, 0, 1)
        )

        // Remote AURP Router A (net 400-405)
        let aurpAEthCfg = RouterPortConfig(
            id: "aurp-a-eth", kind: .etherTalk, interface: "aurp-a-eth", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 400, end: 405), zones: ["AURPZoneA"], preferredNode: 1
        )
        let aurpATunnelCfg = RouterPortConfig(id: "aurp-a-to-hub", kind: .aurp, interface: "10.0.0.1:387", seedMode: .nonSeed)
        let aurpAMac: [UInt8] = [0x02, 0xAA, 0x01, 0, 0, 1]
        let aurpADev = lanAurpA.attachDevice(mac: aurpAMac)
        defer { aurpADev.close() }
        let routerAurpA = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [aurpAEthCfg, aurpATunnelCfg]),
            ports: [
                EtherTalkRouterPort(config: aurpAEthCfg, device: aurpADev, mac: aurpAMac, probeCount: 1, probeInterval: .milliseconds(5)),
                AURPRouterPort(config: aurpATunnelCfg, link: linkAurpAToHub, passiveOnly: true),
            ]
        )

        // Remote AURP Router B (net 500-505) — actively connects to Hub via RFC 1504 AURP
        // AFTER Hub starts with LocalLAN (100-105), AURP A (400-405), and P2P peers (200/300/350),
        // proving Hub exports ONLY LocalLAN (100-105) and NEVER re-advertises AURP A or P2P routes!
        let aurpBEthCfg = RouterPortConfig(
            id: "aurp-b-eth", kind: .etherTalk, interface: "aurp-b-eth", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 500, end: 505), zones: ["AURPZoneB"], preferredNode: 1
        )
        let aurpBTunnelCfg = RouterPortConfig(id: "aurp-b-to-hub", kind: .aurp, interface: "10.0.0.1:387", seedMode: .nonSeed)
        let aurpBMac: [UInt8] = [0x02, 0xBB, 0x01, 0, 0, 1]
        let aurpBDev = lanAurpB.attachDevice(mac: aurpBMac)
        defer { aurpBDev.close() }
        let routerAurpB = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [aurpBEthCfg, aurpBTunnelCfg]),
            ports: [
                EtherTalkRouterPort(config: aurpBEthCfg, device: aurpBDev, mac: aurpBMac, probeCount: 1, probeInterval: .milliseconds(5)),
                AURPRouterPort(config: aurpBTunnelCfg, link: linkAurpBToHub, passiveOnly: false, handshakeTimeout: .seconds(5)),
            ]
        )

        // Central Router with Local EtherTalk LAN + AURP A (active to A) + AURP B (passive for B)
        let localEthCfg = RouterPortConfig(
            id: "local-eth", kind: .etherTalk, interface: "local-eth", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 100, end: 105), zones: ["LocalLAN"], preferredNode: 1
        )
        let hubAurpACfg = RouterPortConfig(id: "aurp-a", kind: .aurp, interface: "10.1.0.1:387", seedMode: .nonSeed)
        let hubAurpBCfg = RouterPortConfig(id: "aurp-b", kind: .aurp, interface: "10.2.0.1:387", seedMode: .nonSeed)
        let hubMac: [UInt8] = [0x02, 0xCC, 0x01, 0, 0, 1]
        let hubDev = lanLocal.attachDevice(mac: hubMac)
        defer { hubDev.close() }

        let routerHub = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [localEthCfg, hubAurpACfg, hubAurpBCfg]),
            ports: [
                EtherTalkRouterPort(config: localEthCfg, device: hubDev, mac: hubMac, probeCount: 1, probeInterval: .milliseconds(5)),
                AURPRouterPort(config: hubAurpACfg, link: linkHubToAurpA, passiveOnly: false, handshakeTimeout: .seconds(5)),
                AURPRouterPort(config: hubAurpBCfg, link: linkHubToAurpB, passiveOnly: true),
            ]
        )

        try await routerAurpA.start()
        try await routerHub.start()
        defer {
            Task { await routerAurpB.stop() }
            Task { await routerHub.stop() }
            Task { await routerAurpA.stop() }
        }

        // Hot-plug P2P Peer A (even with `.unrestricted`, router MUST unconditionally isolate exterior ports!)
        let portA = MockP2PExteriorPort(
            id: "p2p-a",
            address: AppleTalkAddress(network: 100, node: 1, socket: 0),
            policy: .unrestricted
        )
        try await routerHub.attachPort(portA)
        await portA.advertise(range: AppleTalkNetworkRange(start: 200, end: 200), zone: "PeerAZone")

        // Hot-plug P2P Peer B AFTER Peer A and AURP A are already in the routing table!
        let portB = MockP2PExteriorPort(
            id: "p2p-b",
            address: AppleTalkAddress(network: 100, node: 1, socket: 0),
            policy: .trustedPeer(allowLocalLANBridge: true)
        )
        try await routerHub.attachPort(portB)
        await portB.advertise(range: AppleTalkNetworkRange(start: 300, end: 300), zone: "PeerBZone")

        // Hot-plug P2P Peer C with allowLocalLANBridge == false
        let portC = MockP2PExteriorPort(
            id: "p2p-c",
            address: AppleTalkAddress(network: 100, node: 1, socket: 0),
            policy: .trustedPeer(allowLocalLANBridge: false)
        )
        try await routerHub.attachPort(portC)
        await portC.advertise(range: AppleTalkNetworkRange(start: 350, end: 350), zone: "PeerCZone")

        // Now start Router B so it pulls routes from Hub over real RFC 1504 AURP!
        try await routerAurpB.start()

        // 1. Verify route export isolation (including initial export during attachPort/open AND real AURP handshake!)
        let portBInitialStarts = Set(await portB.initialExportSnapshot().map(\.rangeStart))
        #expect(portBInitialStarts == [100], "P2P Peer B initial sync must ONLY see bridged LocalLAN (100), never Peer A (200) or AURP (400)")

        let portCInitialStarts = Set(await portC.initialExportSnapshot().map(\.rangeStart))
        #expect(portCInitialStarts.isEmpty, "P2P Peer C with allowLocalLANBridge == false must export zero routes")

        let exportForP2PA = Set(await portA.fetchExportedNow().map(\.rangeStart))
        #expect(exportForP2PA == [100], "P2P Peer A must NEVER receive Peer B (300), Peer C (350), or AURP (400) routes")

        let exportForP2PB = Set(await portB.fetchExportedNow().map(\.rangeStart))
        #expect(exportForP2PB == [100], "P2P Peer B must NEVER receive Peer A (200), Peer C (350), or AURP (400) routes")

        let exportForP2PC = Set(await portC.fetchExportedNow().map(\.rangeStart))
        #expect(exportForP2PC.isEmpty, "P2P Peer C without LAN bridge must receive zero routes")

        let exportForAurpA = Set(await routerHub.exportRoutesAndZones(forDestinationPort: "aurp-a").routes.map(\.rangeStart))
        #expect(exportForAurpA == [100], "AURP A must ONLY receive LocalLAN (100), NEVER P2P or other AURP routes")

        let exportForAurpB = Set(await routerHub.exportRoutesAndZones(forDestinationPort: "aurp-b").routes.map(\.rangeStart))
        #expect(exportForAurpB == [100], "AURP B must ONLY receive LocalLAN (100), NEVER AURP A (400) or P2P routes")

        // Verify Router B's live routing table learned ONLY LocalLAN (100-105) over AURP and NEVER AURP A or P2P!
        let snapAurpB = await routerAurpB.snapshot()
        let aurpBRouteStarts = Set(snapAurpB.routes.map(\.networkRange.start))
        #expect(aurpBRouteStarts.contains(100), "Router B must learn Hub's LocalLAN (100) over AURP")
        #expect(!aurpBRouteStarts.contains(400), "Router B must NEVER learn Router A's 400-405 (AURP <-> AURP transit is forbidden)")
        #expect(!aurpBRouteStarts.contains(200), "Router B must NEVER learn P2P Peer A (200)")
        #expect(!aurpBRouteStarts.contains(300), "Router B must NEVER learn P2P Peer B (300)")
        #expect(!aurpBRouteStarts.contains(350), "Router B must NEVER learn P2P Peer C (350)")

        // 2. Tap all three physical LAN switches to observe forwarded DDP packets
        let lock = NSLock()
        nonisolated(unsafe) var localLanPayloads: [Data] = []
        nonisolated(unsafe) var aurpALanPayloads: [Data] = []

        lanLocal.tap { frame in
            guard let parsed = EtherTalkFramer.parse(frame), parsed.isAppleTalk,
                  let ddp = DDPHelper.parse(parsed.payload, lapType: 2),
                  ddp.protocolType == DDPConstants.protocolAEP else { return }
            lock.withLock { localLanPayloads.append(ddp.payload) }
        }
        lanAurpA.tap { frame in
            guard let parsed = EtherTalkFramer.parse(frame), parsed.isAppleTalk,
                  let ddp = DDPHelper.parse(parsed.payload, lapType: 2),
                  ddp.protocolType == DDPConstants.protocolAEP else { return }
            lock.withLock { aurpALanPayloads.append(ddp.payload) }
        }

        // 2a. Peer A -> Peer B DDP MUST BE DROPPED
        let p2pAtoBPayload = Data([0x01]) + Data("FORBIDDEN-P2P-A-TO-B".utf8)
        await portA.injectDDP(DDPDatagram(
            source: AppleTalkAddress(network: 200, node: 10, socket: 0x40),
            destination: AppleTalkAddress(network: 300, node: 20, socket: DDPConstants.aepSocket),
            protocolType: DDPConstants.protocolAEP,
            payload: p2pAtoBPayload
        ))

        // 2b. Peer A -> AURP A DDP MUST BE DROPPED
        let p2pAtoAurpAPayload = Data([0x01]) + Data("FORBIDDEN-P2P-A-TO-AURP-A".utf8)
        await portA.injectDDP(DDPDatagram(
            source: AppleTalkAddress(network: 200, node: 10, socket: 0x40),
            destination: AppleTalkAddress(network: 400, node: 20, socket: DDPConstants.aepSocket),
            protocolType: DDPConstants.protocolAEP,
            payload: p2pAtoAurpAPayload
        ))

        // 2c. Peer C (allowLocalLANBridge == false) -> Local LAN MUST BE DROPPED
        let p2pCtoLanPayload = Data([0x01]) + Data("FORBIDDEN-P2P-C-TO-LAN".utf8)
        await portC.injectDDP(DDPDatagram(
            source: AppleTalkAddress(network: 350, node: 10, socket: 0x40),
            destination: AppleTalkAddress(network: 100, node: 42, socket: DDPConstants.aepSocket),
            protocolType: DDPConstants.protocolAEP,
            payload: p2pCtoLanPayload
        ))

        // 2d. Peer A (allowLocalLANBridge == true) -> Local EtherTalk LAN MUST SUCCEED
        let p2pAtoLanPayload = Data([0x01]) + Data("ALLOWED-P2P-A-TO-LAN".utf8)
        await portA.injectDDP(DDPDatagram(
            source: AppleTalkAddress(network: 200, node: 10, socket: 0x40),
            destination: AppleTalkAddress(network: 100, node: 42, socket: DDPConstants.aepSocket),
            protocolType: DDPConstants.protocolAEP,
            payload: p2pAtoLanPayload
        ))

        // 2e. Local EtherTalk LAN -> Peer A (allowLocalLANBridge == true) AND Local EtherTalk LAN -> AURP A MUST SUCCEED
        let localClientMac: [UInt8] = [0x02, 0xCC, 0x00, 0, 0, 0x42]
        let localClientDev = lanLocal.attachDevice(mac: localClientMac)
        defer { localClientDev.close() }
        let localClientIO = LocalAppleTalkService(device: localClientDev, mac: localClientMac)
        let (_, _) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "local-eth", io: localClientIO, replySocket: 0x41, fetchZoneList: false,
            probeTimeout: .seconds(2), queryTimeout: .seconds(2)
        )
        let lanToP2PAPayload = Data([0x01]) + Data("ALLOWED-LAN-TO-P2P-A".utf8)
        try await localClientIO.sendDDP(
            destination: AppleTalkAddress(network: 200, node: 10, socket: DDPConstants.aepSocket),
            sourceSocket: 0x41,
            protocolType: DDPConstants.protocolAEP,
            payload: lanToP2PAPayload
        )
        let lanToAurpAPayload = Data([0x01]) + Data("ALLOWED-LAN-TO-AURP-A".utf8)
        try await localClientIO.sendDDP(
            destination: AppleTalkAddress(network: 400, node: 20, socket: DDPConstants.aepSocket),
            sourceSocket: 0x41,
            protocolType: DDPConstants.protocolAEP,
            payload: lanToAurpAPayload
        )

        // 2f. AURP B -> Local EtherTalk LAN MUST SUCCEED
        let aurpBClientMac: [UInt8] = [0x02, 0xBB, 0x00, 0, 0, 0x20]
        let aurpBClientDev = lanAurpB.attachDevice(mac: aurpBClientMac)
        defer { aurpBClientDev.close() }
        let aurpBClientIO = LocalAppleTalkService(device: aurpBClientDev, mac: aurpBClientMac)
        let (_, _) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "aurp-b-eth", io: aurpBClientIO, replySocket: 0x42, fetchZoneList: false,
            probeTimeout: .seconds(2), queryTimeout: .seconds(2)
        )
        let aurpBToLocalLanPayload = Data([0x01]) + Data("ALLOWED-AURP-B-TO-LOCAL-LAN".utf8)
        try await aurpBClientIO.sendDDP(
            destination: AppleTalkAddress(network: 100, node: 42, socket: DDPConstants.aepSocket),
            sourceSocket: 0x42,
            protocolType: DDPConstants.protocolAEP,
            payload: aurpBToLocalLanPayload
        )

        // 2g. Spoofed AURP B -> AURP A AND AURP B -> P2P A injected directly onto the AURP wire link MUST BE DROPPED!
        let aurpBToAurpAPayload = Data([0x01]) + Data("FORBIDDEN-AURP-B-TO-AURP-A".utf8)
        let spoofedAurpToAurp = DDPHelper.buildLongHeader(
            destination: AppleTalkAddress(network: 400, node: 20, socket: DDPConstants.aepSocket),
            source: AppleTalkAddress(network: 500, node: 20, socket: 0x42),
            protocolType: DDPConstants.protocolAEP,
            payload: aurpBToAurpAPayload
        )
        try await linkAurpBToHub.send(AURPPacket.appleTalkDDP(
            destinationDI: .ipv4(10, 0, 0, 1),
            sourceDI: .ipv4(10, 2, 0, 1),
            ddpBytes: spoofedAurpToAurp
        ).encode())

        let aurpBToP2PAPayload = Data([0x01]) + Data("FORBIDDEN-AURP-B-TO-P2P-A".utf8)
        let spoofedAurpToP2P = DDPHelper.buildLongHeader(
            destination: AppleTalkAddress(network: 200, node: 10, socket: DDPConstants.aepSocket),
            source: AppleTalkAddress(network: 500, node: 20, socket: 0x42),
            protocolType: DDPConstants.protocolAEP,
            payload: aurpBToP2PAPayload
        )
        try await linkAurpBToHub.send(AURPPacket.appleTalkDDP(
            destinationDI: .ipv4(10, 0, 0, 1),
            sourceDI: .ipv4(10, 2, 0, 1),
            ddpBytes: spoofedAurpToP2P
        ).encode())

        // Wait for all allowed packets to arrive
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            let gotP2pToLan = lock.withLock { localLanPayloads.contains(p2pAtoLanPayload) }
            let gotAurpBToLan = lock.withLock { localLanPayloads.contains(aurpBToLocalLanPayload) }
            let gotLanToAurpA = lock.withLock { aurpALanPayloads.contains(lanToAurpAPayload) }
            let gotLanToP2PA = await portA.receivedDDPs().contains { $0.payload == lanToP2PAPayload }
            if gotP2pToLan && gotAurpBToLan && gotLanToAurpA && gotLanToP2PA { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        // Small settle window to verify forbidden packets never arrive
        try await Task.sleep(for: .milliseconds(100))

        // Assert allowed paths delivered
        let finalLocalLan = lock.withLock { localLanPayloads }
        let finalAurpALan = lock.withLock { aurpALanPayloads }
        let finalPortA = await portA.receivedDDPs().map(\.payload)
        let finalPortB = await portB.receivedDDPs().map(\.payload)

        #expect(finalLocalLan.contains(p2pAtoLanPayload), "Peer A -> Local EtherTalk LAN must succeed when allowLocalLANBridge == true")
        #expect(finalPortA.contains(lanToP2PAPayload), "Local EtherTalk LAN -> Peer A must succeed when allowLocalLANBridge == true")
        #expect(finalAurpALan.contains(lanToAurpAPayload), "Local EtherTalk LAN -> AURP A must succeed")
        #expect(finalLocalLan.contains(aurpBToLocalLanPayload), "AURP B -> Local EtherTalk LAN must succeed")

        // Assert ALL exterior-to-exterior and non-bridged paths NEVER delivered
        #expect(!finalPortB.contains(p2pAtoBPayload), "Peer A -> Peer B DDP must be unconditionally dropped")
        #expect(!finalAurpALan.contains(p2pAtoAurpAPayload), "Peer A -> AURP A DDP must be unconditionally dropped")
        #expect(!finalAurpALan.contains(aurpBToAurpAPayload), "AURP B -> AURP A DDP must be unconditionally dropped")
        #expect(!finalPortA.contains(aurpBToP2PAPayload), "AURP B -> Peer A DDP must be unconditionally dropped")
        #expect(!finalLocalLan.contains(p2pCtoLanPayload), "Peer C -> Local LAN must be dropped when allowLocalLANBridge == false")

        await routerAurpB.stop()
        await routerHub.stop()
        await routerAurpA.stop()
    }

    @Test("RFC 1504 exportRoutesAndZones increments hop count by +1 and drops routes reaching >= 15 for AURP while restricting P2P to directly connected segments")
    func exportRoutesIncrementsHopCountAndDropsHopLimit() async throws {
        let lan = RouterTestSwitch()
        let localEthCfg = RouterPortConfig(
            id: "local-eth", kind: .etherTalk, interface: "local-eth", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 100, end: 105), zones: ["LocalLAN"], preferredNode: 1
        )
        let hubMac: [UInt8] = [0x02, 0xDD, 0x01, 0, 0, 1]
        let hubDev = lan.attachDevice(mac: hubMac)
        defer { hubDev.close() }

        let router = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [localEthCfg]),
            ports: [
                EtherTalkRouterPort(config: localEthCfg, device: hubDev, mac: hubMac, probeCount: 1, probeInterval: .milliseconds(5)),
            ]
        )
        try await router.start()
        defer { Task { await router.stop() } }

        // Attach both an `.aurp` exterior port (RFC 1504 multi-hop) and a `.p2p` exterior port
        // (strictly directly-connected local segments only) to verify both invariants side-by-side.
        let aurpPort = MockP2PExteriorPort(
            id: "aurp-hop-test",
            kind: .aurp,
            address: AppleTalkAddress(network: 100, node: 1, socket: 0),
            policy: .unrestricted
        )
        let p2pPort = MockP2PExteriorPort(
            id: "p2p-hop-test",
            kind: .p2p,
            address: AppleTalkAddress(network: 100, node: 1, socket: 0),
            policy: .trustedPeer(allowLocalLANBridge: true)
        )
        try await router.attachPort(aurpPort)
        try await router.attachPort(p2pPort)

        // Inject a neighbor RTMP Data packet on `local-eth` (from downstream router 100.2) advertising:
        //   - net 600 at RTMP distance 0  -> learned at distance 1  -> AURP exports at distance 2; P2P omits
        //   - net 601 at RTMP distance 12 -> learned at distance 13 -> AURP exports at distance 14; P2P omits
        //   - net 602 at RTMP distance 13 -> learned at distance 14 -> AURP omits (14 + 1 == 15); P2P omits
        let rtmpTuples: [RTMPRouteTuple] = [
            RTMPRouteTuple(networkRange: AppleTalkNetworkRange(start: 600, end: 600), distance: 0, isExtended: false),
            RTMPRouteTuple(networkRange: AppleTalkNetworkRange(start: 601, end: 601), distance: 12, isExtended: false),
            RTMPRouteTuple(networkRange: AppleTalkNetworkRange(start: 602, end: 602), distance: 13, isExtended: false),
        ]
        let rtmpPayloads = RTMPBuilder.dataPackets(
            routerNet: 100,
            routerNode: 2,
            portRange: AppleTalkNetworkRange(start: 100, end: 105),
            isExtended: true,
            tuples: rtmpTuples
        )
        let neighborMac: [UInt8] = [0x02, 0xDD, 0x02, 0, 0, 2]
        for payload in rtmpPayloads {
            let ddpBytes = DDPHelper.buildLongHeader(
                destination: AppleTalkAddress(network: 0, node: 0xFF, socket: RTMPConstants.socket),
                source: AppleTalkAddress(network: 100, node: 2, socket: RTMPConstants.socket),
                protocolType: RTMPConstants.dataProtocolType,
                payload: payload
            )
            let frame = EtherTalkFramer.buildAppleTalkFrame(
                destination: MacAddress(bytes: hubMac),
                source: MacAddress(bytes: neighborMac),
                payload: ddpBytes
            )
            lan.forward(frame, from: neighborMac)
        }

        // Wait until router learns nets 600, 601, and 602 via RTMP
        let learnDeadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < learnDeadline {
            let routes = await router.snapshot().routes
            if routes.contains(where: { $0.networkRange.start == 600 }),
               routes.contains(where: { $0.networkRange.start == 601 }),
               routes.contains(where: { $0.networkRange.start == 602 }) {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }

        let snapRoutes = await router.snapshot().routes
        #expect(snapRoutes.first(where: { $0.networkRange.start == 100 })?.hops == 0)
        #expect(snapRoutes.first(where: { $0.networkRange.start == 600 })?.hops == 1)
        #expect(snapRoutes.first(where: { $0.networkRange.start == 601 })?.hops == 13)
        #expect(snapRoutes.first(where: { $0.networkRange.start == 602 })?.hops == 14)

        // Verify RFC 1504 AURP export increments each distance by +1 and drops net 602 (14 + 1 == 15)
        let aurpExported = await router.exportRoutesAndZones(forDestinationPort: aurpPort.id).routes
        let aurpDistByStart = Dictionary(uniqueKeysWithValues: aurpExported.map { ($0.rangeStart, $0.distance) })
        #expect(aurpDistByStart[100] == 1, "AURP: directly connected local LAN (distance 0) must export at distance 1")
        #expect(aurpDistByStart[600] == 2, "AURP: 1-hop local routed network (distance 1) must export at distance 2")
        #expect(aurpDistByStart[601] == 14, "AURP: 13-hop local routed network (distance 13) must export at distance 14")
        #expect(aurpDistByStart[602] == nil, "AURP: 14-hop local routed network (14 + 1 == 15 >= maxDistance) must be omitted")

        // Verify P2P export strictly includes ONLY directly connected local LAN (100), omitting ALL indirect RTMP routes
        let p2pExported = await router.exportRoutesAndZones(forDestinationPort: p2pPort.id).routes
        let p2pDistByStart = Dictionary(uniqueKeysWithValues: p2pExported.map { ($0.rangeStart, $0.distance) })
        #expect(p2pDistByStart == [100: 1], "P2P must ONLY export directly connected local LAN (100) and never indirect RTMP routes (600/601/602)")

        await router.stop()
    }

    // MARK: - 12. P2P Local LAN Bridging GlobalTalk / External Router Isolation

    @Test("P2P Local LAN Bridging strictly isolates external router (Apple Internet Router / GlobalTalk) routes, DDP, NBP, and exterior updates")
    func p2pLocalLANBridgeIsolatesExternalRouterGlobalTalk() async throws {
        // Topology simulating a home EtherTalk LAN that ALSO has an external router (Apple Internet
        // Router 3.0 / jrouter) connected to GlobalTalk:
        //   - Local EtherTalk `en0`: directly connected net 100-100, zone "Home", AfterTalk at 100.1
        //   - External AIR router on `en0` at 100.42: advertises GlobalTalk net 5000-5000 (distance 1,
        //     nextIR = 100.42, zone "GlobalTalk") over RTMP + ZIP
        //   - Directly connected local Mac on `en0` at 100.7 (plus unnumbered startup node 0.7)
        //   - P2P Trusted Peer `p2p-peer`: net 200-200, zone "PeerZone", allowLocalLANBridge = true
        //   - Auxiliary AURP port `aurp-peer`: verifies RFC 1504 multi-hop export & aging ND updates stay intact

        let lanEn0 = RouterTestSwitch()
        let en0Cfg = RouterPortConfig(
            id: "en0",
            kind: .etherTalk,
            interface: "en0",
            seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 100, end: 100),
            zones: ["Home"],
            preferredNode: 1
        )
        let hubMac: [UInt8] = [0x02, 0xAA, 0x10, 0, 0, 1]
        let airMac: [UInt8] = [0x02, 0xAA, 0x10, 0, 0, 0x42]
        let localMacAddr: [UInt8] = [0x02, 0xAA, 0x10, 0, 0, 0x07]

        let hubDev = lanEn0.attachDevice(mac: hubMac)
        let airDev = lanEn0.attachDevice(mac: airMac)
        let localMacDev = lanEn0.attachDevice(mac: localMacAddr)
        defer {
            hubDev.close()
            airDev.close()
            localMacDev.close()
        }

        // Answer AARP probes for external AIR (100.42) and local Mac (100.7) so EtherTalkRouterPort
        // can resolve their link MACs and transmit unicast DDP frames directly onto `lanEn0`.
        let responderLock = NSLock()
        nonisolated(unsafe) var framesToAIR: [DDPDatagram] = []
        nonisolated(unsafe) var framesToLocalMac: [DDPDatagram] = []
        nonisolated(unsafe) var nbpLkUpsOnEn0: [(zone: String, tuple: NBPTuple)] = []
        nonisolated(unsafe) var nbpFwdReqsOnEn0: [(dst: AppleTalkAddress, tuple: NBPTuple)] = []

        lanEn0.tap { frame in
            guard let parsed = EtherTalkFramer.parse(frame) else { return }
            if !parsed.isAppleTalk, let aarp = AARPHelper.parse(parsed.payload), aarp.function == 1 {
                let targetNet = UInt16(aarp.targetProto[1]) << 8 | UInt16(aarp.targetProto[2])
                let targetNode = aarp.targetProto[3]
                if targetNet == 100 && targetNode == 0x42 {
                    let resp = AARPHelper.buildResponse(
                        sourceMac: MacAddress(bytes: airMac),
                        sourceProto: AARPHelper.phase2ProtocolAddress(network: 100, node: 0x42),
                        targetMac: aarp.sourceMac,
                        targetProto: aarp.sourceProto
                    )
                    let respFrame = EtherTalkFramer.buildAARPFrame(
                        destination: aarp.sourceMac,
                        source: MacAddress(bytes: airMac),
                        payload: resp
                    )
                    lanEn0.forward(respFrame, from: airMac)
                } else if targetNet == 100 && targetNode == 0x07 {
                    let resp = AARPHelper.buildResponse(
                        sourceMac: MacAddress(bytes: localMacAddr),
                        sourceProto: AARPHelper.phase2ProtocolAddress(network: 100, node: 0x07),
                        targetMac: aarp.sourceMac,
                        targetProto: aarp.sourceProto
                    )
                    let respFrame = EtherTalkFramer.buildAARPFrame(
                        destination: aarp.sourceMac,
                        source: MacAddress(bytes: localMacAddr),
                        payload: resp
                    )
                    lanEn0.forward(respFrame, from: localMacAddr)
                }
                return
            }

            guard parsed.isAppleTalk, let ddp = DDPHelper.parse(parsed.payload, lapType: 2) else { return }
            let dstMAC = Array(frame.prefix(6))
            let srcMAC = Array(frame[6..<12])

            // Ignore frames originated by our simulated external AIR / local Mac
            guard srcMAC == hubMac else { return }

            // Answer AfterTalk's ZIP Query for GlobalTalk net 5000 from AIR (100.42)
            if ddp.protocolType == ZIPConstants.ddpProtocolType,
               ddp.destination.socket == ZIPConstants.socket,
               let queried = ZIPParser.parseQuery(ddp.payload),
               queried.contains(5000) {
                let zipReplies = ZIPBuilder.replyPackets(networkZones: [(network: 5000, zones: ["GlobalTalk"])])
                for replyPayload in zipReplies {
                    let replyDDP = DDPHelper.buildLongHeader(
                        destination: ddp.source,
                        source: AppleTalkAddress(network: 100, node: 0x42, socket: ZIPConstants.socket),
                        protocolType: ZIPConstants.ddpProtocolType,
                        payload: replyPayload
                    )
                    let replyFrame = EtherTalkFramer.buildAppleTalkFrame(
                        destination: MacAddress(bytes: hubMac),
                        source: MacAddress(bytes: airMac),
                        payload: replyDDP
                    )
                    lanEn0.forward(replyFrame, from: airMac)
                }
                return
            }

            responderLock.withLock {
                if dstMAC == airMac {
                    framesToAIR.append(ddp)
                }
                if dstMAC == localMacAddr {
                    framesToLocalMac.append(ddp)
                }
                if ddp.protocolType == DDPConstants.protocolNBP,
                   let nbp = NBPParser.parseSingleTupleRequest(ddp.payload) {
                    if nbp.function == NBPConstants.lookup {
                        nbpLkUpsOnEn0.append((nbp.tuple.zone, nbp.tuple))
                    } else if nbp.function == NBPConstants.fwdReq {
                        nbpFwdReqsOnEn0.append((ddp.destination, nbp.tuple))
                    }
                }
            }
        }

        let router = AppleTalkRouter(
            config: AppleTalkRouterConfig(
                ports: [en0Cfg],
                rtmpBroadcastInterval: .seconds(60),
                rtmpValidityInterval: .seconds(60),
                zipQueryInterval: .milliseconds(100)
            ),
            ports: [
                EtherTalkRouterPort(config: en0Cfg, device: hubDev, mac: hubMac, probeCount: 1, probeInterval: .milliseconds(5)),
            ]
        )
        try await router.start()
        defer { Task { await router.stop() } }

        // Attach P2P peer with allowLocalLANBridge = true, plus an AURP port for regression verification
        let p2pPort = MockP2PExteriorPort(
            id: "p2p-peer",
            kind: .p2p,
            address: AppleTalkAddress(network: 100, node: 1, socket: 0),
            policy: .trustedPeer(allowLocalLANBridge: true)
        )
        let aurpPort = MockP2PExteriorPort(
            id: "aurp-peer",
            kind: .aurp,
            address: AppleTalkAddress(network: 100, node: 1, socket: 0),
            policy: .unrestricted
        )
        try await router.attachPort(p2pPort)
        try await router.attachPort(aurpPort)
        await p2pPort.advertise(range: AppleTalkNetworkRange(start: 200, end: 200), zone: "PeerZone")

        // External Apple Internet Router (100.42 on en0) advertises remote GlobalTalk net 5000-5000
        let airRTMPPayloads = RTMPBuilder.dataPackets(
            routerNet: 100,
            routerNode: 0x42,
            portRange: AppleTalkNetworkRange(start: 100, end: 100),
            isExtended: true,
            tuples: [
                RTMPRouteTuple(networkRange: AppleTalkNetworkRange(start: 5000, end: 5000), distance: 0, isExtended: true),
            ]
        )
        for payload in airRTMPPayloads {
            let ddpBytes = DDPHelper.buildLongHeader(
                destination: AppleTalkAddress(network: 0, node: 0xFF, socket: RTMPConstants.socket),
                source: AppleTalkAddress(network: 100, node: 0x42, socket: RTMPConstants.socket),
                protocolType: RTMPConstants.dataProtocolType,
                payload: payload
            )
            let frame = EtherTalkFramer.buildAppleTalkFrame(
                destination: MacAddress(bytes: hubMac),
                source: MacAddress(bytes: airMac),
                payload: ddpBytes
            )
            lanEn0.forward(frame, from: airMac)
        }

        // Wait until AfterTalk learns net 5000 (distance = 1, nextIR = 100.42) AND zone "GlobalTalk" via ZIP
        let learnDeadline = ContinuousClock.now + .seconds(5)
        var learnedGlobalTalk = false
        while ContinuousClock.now < learnDeadline {
            let snap = await router.snapshot()
            if let gtRoute = snap.routes.first(where: { $0.networkRange == AppleTalkNetworkRange(start: 5000, end: 5000) }),
               gtRoute.hops == 1,
               gtRoute.nextHop?.network == 100,
               gtRoute.nextHop?.node == 0x42,
               gtRoute.zones == ["GlobalTalk"] {
                learnedGlobalTalk = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(learnedGlobalTalk, "Router must learn GlobalTalk net 5000 (dist 1, nextIR 100.42, zone GlobalTalk) via RTMP + ZIP")

        // 1. Route & Zone Export: P2P sees ONLY 100-100 ("Home"), NEVER 5000-5000 ("GlobalTalk");
        //    AURP preserves RFC 1504 multi-hop export (100-100 at dist 1 AND 5000-5000 at dist 2).
        let p2pExport = await p2pPort.fetchExportedRoutesAndZonesNow()
        #expect(p2pExport.routes.map(\.rangeStart) == [100], "P2P must ONLY export directly connected local net 100")
        #expect(p2pExport.routes.first?.distance == 1)
        #expect(p2pExport.zones == [100: ["Home"]], "P2P must ONLY export local zone Home, never GlobalTalk")

        let aurpExport = await aurpPort.fetchExportedRoutesAndZonesNow()
        #expect(Set(aurpExport.routes.map(\.rangeStart)) == [100, 5000], "AURP preserves RFC 1504 multi-hop local RTMP export")
        #expect(aurpExport.zones[5000] == ["GlobalTalk"])

        // 2. RTMP learning/updating 5000-5000 must NOT push exterior updates to P2P
        #expect(await p2pPort.receivedExteriorUpdates().isEmpty, "Learning GlobalTalk via RTMP must never push exterior updates to P2P")

        // 3. DDP P2P -> GlobalTalk (5000.10 via nextIR 100.42) MUST BE DROPPED
        let p2pToGlobalTalk = Data([0x01]) + Data("FORBIDDEN-P2P-TO-GLOBALTALK".utf8)
        await p2pPort.injectDDP(DDPDatagram(
            source: AppleTalkAddress(network: 200, node: 10, socket: 0x40),
            destination: AppleTalkAddress(network: 5000, node: 10, socket: DDPConstants.aepSocket),
            protocolType: DDPConstants.protocolAEP,
            payload: p2pToGlobalTalk
        ))

        // 4. DDP GlobalTalk (5000.10 arriving on en0 via AIR) -> P2P (200.10) MUST BE DROPPED
        let globalTalkToP2P = Data([0x01]) + Data("FORBIDDEN-GLOBALTALK-TO-P2P".utf8)
        let gtDDPBytes = DDPHelper.buildLongHeader(
            destination: AppleTalkAddress(network: 200, node: 10, socket: DDPConstants.aepSocket),
            source: AppleTalkAddress(network: 5000, node: 10, socket: 0x40),
            protocolType: DDPConstants.protocolAEP,
            payload: globalTalkToP2P
        )
        lanEn0.forward(
            EtherTalkFramer.buildAppleTalkFrame(
                destination: MacAddress(bytes: hubMac),
                source: MacAddress(bytes: airMac),
                payload: gtDDPBytes
            ),
            from: airMac
        )

        // 5. DDP Directly Connected Local Mac (100.7) <-> P2P (200.10) AND Unnumbered Local (0.7) -> P2P MUST SUCCEED
        let p2pToLocalMac = Data([0x01]) + Data("ALLOWED-P2P-TO-LOCAL-MAC".utf8)
        await p2pPort.injectDDP(DDPDatagram(
            source: AppleTalkAddress(network: 200, node: 10, socket: 0x40),
            destination: AppleTalkAddress(network: 100, node: 0x07, socket: DDPConstants.aepSocket),
            protocolType: DDPConstants.protocolAEP,
            payload: p2pToLocalMac
        ))

        let localMacToP2P = Data([0x01]) + Data("ALLOWED-LOCAL-MAC-TO-P2P".utf8)
        let localDDPBytes = DDPHelper.buildLongHeader(
            destination: AppleTalkAddress(network: 200, node: 10, socket: DDPConstants.aepSocket),
            source: AppleTalkAddress(network: 100, node: 0x07, socket: 0x41),
            protocolType: DDPConstants.protocolAEP,
            payload: localMacToP2P
        )
        lanEn0.forward(
            EtherTalkFramer.buildAppleTalkFrame(
                destination: MacAddress(bytes: hubMac),
                source: MacAddress(bytes: localMacAddr),
                payload: localDDPBytes
            ),
            from: localMacAddr
        )

        let unnumberedLocalToP2P = Data([0x01]) + Data("ALLOWED-UNNUMBERED-LOCAL-TO-P2P".utf8)
        let unnumberedDDPBytes = DDPHelper.buildLongHeader(
            destination: AppleTalkAddress(network: 200, node: 10, socket: DDPConstants.aepSocket),
            source: AppleTalkAddress(network: 0, node: 0x07, socket: 0x42),
            protocolType: DDPConstants.protocolAEP,
            payload: unnumberedLocalToP2P
        )
        lanEn0.forward(
            EtherTalkFramer.buildAppleTalkFrame(
                destination: MacAddress(bytes: hubMac),
                source: MacAddress(bytes: localMacAddr),
                payload: unnumberedDDPBytes
            ),
            from: localMacAddr
        )

        // 6a. NBP BrRq for "GlobalTalk" from P2P peer MUST NOT forward FwdReq to nextIR 100.42
        let p2pBrRqGlobalTalk = NBPBuilder.broadcastRequestPacket(
            object: "=", type: "AFPServer", zone: "GlobalTalk", id: 1,
            address: AppleTalkAddress(network: 200, node: 10, socket: 0x50)
        )
        await p2pPort.injectDDP(DDPDatagram(
            source: AppleTalkAddress(network: 200, node: 10, socket: 0x50),
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
            protocolType: DDPConstants.protocolNBP,
            payload: p2pBrRqGlobalTalk
        ))

        // 6b. NBP FwdReq targeting 5000.0 from P2P peer MUST BE DROPPED (never forwarded to 100.42)
        let p2pFwdReqGlobalTalk = NBPBuilder.forwardRequestPacket(
            object: "=", type: "AFPServer", zone: "GlobalTalk", id: 2,
            address: AppleTalkAddress(network: 200, node: 10, socket: 0x50)
        )
        await p2pPort.injectDDP(DDPDatagram(
            source: AppleTalkAddress(network: 200, node: 10, socket: 0x50),
            destination: AppleTalkAddress(network: 5000, node: 0x00, socket: NBPConstants.nisSocket),
            protocolType: DDPConstants.protocolNBP,
            payload: p2pFwdReqGlobalTalk
        ))

        // 6c. NBP BrRq for directly connected "Home" from P2P peer MUST emit LkUp on en0
        let p2pBrRqHome = NBPBuilder.broadcastRequestPacket(
            object: "=", type: "AFPServer", zone: "Home", id: 3,
            address: AppleTalkAddress(network: 200, node: 10, socket: 0x50)
        )
        await p2pPort.injectDDP(DDPDatagram(
            source: AppleTalkAddress(network: 200, node: 10, socket: 0x50),
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
            protocolType: DDPConstants.protocolNBP,
            payload: p2pBrRqHome
        ))

        // 6d. NBP BrRq from remote GlobalTalk host 5000.10 on en0 for "PeerZone" MUST NOT forward into P2P
        let gtBrRqPeer = NBPBuilder.broadcastRequestPacket(
            object: "=", type: "AFPServer", zone: "PeerZone", id: 4,
            address: AppleTalkAddress(network: 5000, node: 10, socket: 0x51)
        )
        let gtBrRqBytes = DDPHelper.buildLongHeader(
            destination: AppleTalkAddress(network: 100, node: 1, socket: NBPConstants.nisSocket),
            source: AppleTalkAddress(network: 5000, node: 10, socket: 0x51),
            protocolType: DDPConstants.protocolNBP,
            payload: gtBrRqPeer
        )
        lanEn0.forward(
            EtherTalkFramer.buildAppleTalkFrame(
                destination: MacAddress(bytes: hubMac),
                source: MacAddress(bytes: airMac),
                payload: gtBrRqBytes
            ),
            from: airMac
        )

        // 6e. NBP FwdReq sent by external AIR (ddp.source = 100.42 on en0!) to 200.0 on behalf of
        //     GlobalTalk host 5000.10 (nbp.tuple.network == 5000) MUST BE DROPPED and never enter P2P!
        let airProxiedFwdReq = NBPBuilder.forwardRequestPacket(
            object: "=", type: "AFPServer", zone: "PeerZone", id: 5,
            address: AppleTalkAddress(network: 5000, node: 10, socket: 0x52)
        )
        let airProxiedBytes = DDPHelper.buildLongHeader(
            destination: AppleTalkAddress(network: 200, node: 0x00, socket: NBPConstants.nisSocket),
            source: AppleTalkAddress(network: 100, node: 0x42, socket: NBPConstants.nisSocket),
            protocolType: DDPConstants.protocolNBP,
            payload: airProxiedFwdReq
        )
        lanEn0.forward(
            EtherTalkFramer.buildAppleTalkFrame(
                destination: MacAddress(bytes: hubMac),
                source: MacAddress(bytes: airMac),
                payload: airProxiedBytes
            ),
            from: airMac
        )

        // 6f. NBP BrRq from directly connected local Mac 100.7 on en0 for "PeerZone" MUST forward FwdReq into P2P
        let localBrRqPeer = NBPBuilder.broadcastRequestPacket(
            object: "=", type: "AFPServer", zone: "PeerZone", id: 6,
            address: AppleTalkAddress(network: 100, node: 0x07, socket: 0x53)
        )
        let localBrRqBytes = DDPHelper.buildLongHeader(
            destination: AppleTalkAddress(network: 100, node: 1, socket: NBPConstants.nisSocket),
            source: AppleTalkAddress(network: 100, node: 0x07, socket: 0x53),
            protocolType: DDPConstants.protocolNBP,
            payload: localBrRqPeer
        )
        lanEn0.forward(
            EtherTalkFramer.buildAppleTalkFrame(
                destination: MacAddress(bytes: hubMac),
                source: MacAddress(bytes: localMacAddr),
                payload: localBrRqBytes
            ),
            from: localMacAddr
        )

        // Wait for all allowed DDP & NBP deliveries AND rejected-packet drop accounting to complete
        // (on slow 3-core CI runners, individual `Task { await self?.handleIncomingPacket(...) }`
        // tasks for dropped packets may finish slightly after allowed deliveries).
        let deliverDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deliverDeadline {
            let p2pRx = await p2pPort.receivedDDPs()
            let hasLocalToP2P = p2pRx.contains { $0.payload == localMacToP2P }
            let hasUnnumberedToP2P = p2pRx.contains { $0.payload == unnumberedLocalToP2P }
            let hasLocalNbpToP2P = p2pRx.contains { ddp in
                ddp.protocolType == DDPConstants.protocolNBP &&
                NBPParser.parseSingleTupleRequest(ddp.payload).map {
                    $0.function == NBPConstants.fwdReq && $0.tuple.network == 100 && $0.tuple.node == 0x07
                } == true
            }
            let hasP2PToLocalMac = responderLock.withLock {
                framesToLocalMac.contains { $0.payload == p2pToLocalMac }
            }
            let hasP2PLkUpHome = responderLock.withLock {
                nbpLkUpsOnEn0.contains { $0.zone == "Home" && $0.tuple.network == 200 && $0.tuple.node == 10 }
            }
            let snapNow = await router.snapshot()
            let p2pDrops = snapNow.ports.first(where: { $0.id == "p2p-peer" })?.droppedPackets ?? 0
            let en0Drops = snapNow.ports.first(where: { $0.id == "en0" })?.droppedPackets ?? 0
            if hasLocalToP2P && hasUnnumberedToP2P && hasLocalNbpToP2P && hasP2PToLocalMac && hasP2PLkUpHome
                && p2pDrops >= 2 && en0Drops >= 2 {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        // Small settle window to confirm forbidden traffic never arrives
        try await Task.sleep(for: .milliseconds(100))

        let finalP2PRx = await p2pPort.receivedDDPs()
        let finalAIRFrames = responderLock.withLock { framesToAIR }
        let finalLocalMacFrames = responderLock.withLock { framesToLocalMac }
        let finalEn0LkUps = responderLock.withLock { nbpLkUpsOnEn0 }
        let finalEn0FwdReqs = responderLock.withLock { nbpFwdReqsOnEn0 }

        // Assert allowed directly connected local LAN <-> P2P traffic succeeded
        #expect(finalLocalMacFrames.contains { $0.payload == p2pToLocalMac }, "P2P -> directly connected local Mac 100.7 must succeed")
        #expect(finalP2PRx.contains { $0.payload == localMacToP2P }, "Directly connected local Mac 100.7 -> P2P must succeed")
        #expect(finalP2PRx.contains { $0.payload == unnumberedLocalToP2P }, "Unnumbered local node 0.7 -> P2P must succeed (Inside AppleTalk Ch. 4)")
        #expect(finalEn0LkUps.contains { $0.zone == "Home" && $0.tuple.network == 200 }, "P2P BrRq for directly connected Home zone must emit LkUp on en0")
        #expect(finalP2PRx.contains { ddp in
            ddp.protocolType == DDPConstants.protocolNBP &&
            NBPParser.parseSingleTupleRequest(ddp.payload).map {
                $0.function == NBPConstants.fwdReq && $0.tuple.network == 100 && $0.tuple.node == 0x07
            } == true
        }, "Local Mac 100.7 BrRq for PeerZone must forward FwdReq into P2P")

        // Assert ALL GlobalTalk / external-router paths were dropped
        #expect(!finalAIRFrames.contains { $0.payload == p2pToGlobalTalk }, "P2P -> GlobalTalk 5000.10 DDP must NEVER be sent to nextIR 100.42")
        #expect(!finalP2PRx.contains { $0.payload == globalTalkToP2P }, "GlobalTalk 5000.10 -> P2P DDP must be dropped")
        #expect(finalEn0FwdReqs.isEmpty, "P2P BrRq/FwdReq for GlobalTalk must NEVER emit FwdReq to nextIR 100.42")
        #expect(!finalP2PRx.contains { ddp in
            ddp.protocolType == DDPConstants.protocolNBP &&
            NBPParser.parseSingleTupleRequest(ddp.payload)?.tuple.network == 5000
        }, "GlobalTalk 5000.10 BrRq and AIR-proxied FwdReq must NEVER be forwarded into P2P")

        // Verify drop counters recorded the rejected packets
        let snapBeforeAging = await router.snapshot()
        let p2pPortSnap = try #require(snapBeforeAging.ports.first(where: { $0.id == "p2p-peer" }))
        let en0PortSnap = try #require(snapBeforeAging.ports.first(where: { $0.id == "en0" }))
        #expect(p2pPortSnap.droppedPackets >= 2, "P2P port must record drops for GlobalTalk DDP and FwdReq")
        #expect(en0PortSnap.droppedPackets >= 2, "en0 port must record drops for GlobalTalk DDP and AIR-proxied FwdReq")

        // 7. Age out indirect GlobalTalk route (5000-5000) via 4 validity ticks (Good -> Suspect -> Bad0 -> Bad1 -> Deleted):
        //    - P2P port MUST NOT receive any pushExteriorUpdate notification.
        //    - AURP port MUST receive the ND deletion event for 5000-5000.
        for _ in 0..<4 {
            await router.runAgingTickNow()
        }
        let snapAfterAging = await router.snapshot()
        #expect(!snapAfterAging.routes.contains { $0.networkRange.start == 5000 }, "GlobalTalk 5000-5000 must age out")
        #expect(await p2pPort.receivedExteriorUpdates().isEmpty, "Aging out indirect GlobalTalk RTMP route must NEVER push exterior updates to P2P")
        let aurpUpdates = await aurpPort.receivedExteriorUpdates().flatMap { $0 }
        #expect(aurpUpdates.contains { $0.eventCode == .netDeleted && $0.route?.rangeStart == 5000 },
                "AURP port must still receive ND deletion when an indirect local RTMP route ages out")

        await router.stop()
    }
}
