// P2PWebDemoWasm0BridgeTests.swift
// AppleTalkP2PTests
//
// End-to-end verification for GitHub Issue #397 (Bridge Web Demo virtual Macs
// `wasm0` across P2P peers):
// 1. Two independent virtual EtherTalk Phase 2 switches (`wasm0-A` and `wasm0-B`),
//    BOTH using the identical default cable range `100-105` (with distinct zones
//    `"Cobalt Quadra A7F2"` and `"Amber LC 3B91"`), bridged by two `AppleTalkRouter`
//    + `P2PRouterPort` (`PeerChannelLinkFanout`) instances over `InMemoryPeerNetwork`:
//    - Automatic `NetworkNumberRemapper` collision avoidance (`100-105` -> `40000-40005`)
//    - Live ZIP `GetNetInfo` + `GetZoneList` zone discovery from Mac A
//    - Routed NBP `BrRq -> FwdReq -> LkUp -> LkUp-Reply` discovering Browser B's
//      `"Quadra 650":AFPServer` at its remapped alias address
//    - Live AEP Echo (DDP type 4) round-trip across both routers
//    - Full real `AFPClient` <-> `AFPServerCore` session (Guest login, enumerate,
//      file read, file write verified on disk)
//    - Cross-fabric routed flow recording in `AppleTalkRouter.routedFlowSnapshot()`
//      and `AppleTalkInterfaceTrafficRegistry.shared.routedFlowSnapshot()`
// 2. Strict pairwise isolation (`p2p <-> p2p` forbidden) and `P2PPacketPolicyFilter`
//    enforcement across three independent virtual switches (`wasm0-A`, `wasm0-B`, `wasm0-C`).

import Foundation
import Testing
@testable import AppleTalkCore
@testable import AppleTalkRouter
@testable import AppleTalkP2P
import AFPProtocol
import AFPServer
import AFPSession

/// Minimal in-memory IEEE 802.1D L2 Ethernet switch mirroring `scripts/wasm/demo/l2-switch.mjs`
/// so two virtual `wasm0` switches can run completely independently in Swift tests.
private final class Wasm0VirtualSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var ports: [(mac: [UInt8], deliver: @Sendable (Data) -> Void)] = []

    func attach(mac: [UInt8]) -> QueuedFrameDevice {
        let device = QueuedFrameDevice(capacity: 512) { [weak self] frame in
            self?.forward(frame, from: mac)
        }
        lock.withLock {
            ports.append((mac: mac, deliver: { device.deliver($0) }))
        }
        return device
    }

    private func forward(_ frame: Data, from sourceMac: [UInt8]) {
        guard frame.count >= 14 else { return }
        let dst = Array(frame.prefix(6))
        let isGroup = (dst[0] & 0x01) != 0
        let targets = lock.withLock {
            ports.filter { $0.mac != sourceMac && (isGroup || $0.mac == dst) }
        }
        for port in targets {
            port.deliver(frame)
        }
    }
}

@Suite("P2P Web Demo wasm0 Bridge Tests", .timeLimit(.minutes(2)))
struct P2PWebDemoWasm0BridgeTests {

    @Test("Two colliding wasm0 switches bridge ZIP zones, NBP, AEP Echo, full AFP read/write, and routed flows across P2PRouterPort")
    func twoCollidingWasm0SwitchesEndToEnd() async throws {
        // 1. Create two completely independent virtual EtherTalk switches (Browser A & Browser B),
        //    both seeding the exact same default cable range `100-105` with unique zone names!
        let switchA = Wasm0VirtualSwitch()
        let switchB = Wasm0VirtualSwitch()

        let routerAMAC: [UInt8] = [0x02, 0xAF, 0x7B, 0x00, 0x01, 0x01]
        let macAMAC: [UInt8] = [0x02, 0xAF, 0x7A, 0x00, 0x01, 0x10]
        let routerBMAC: [UInt8] = [0x02, 0xAF, 0x7B, 0x00, 0x02, 0x01]
        let macBMAC: [UInt8] = [0x02, 0xAF, 0x7A, 0x00, 0x02, 0x20]

        let routerADev = switchA.attach(mac: routerAMAC)
        let macADev = switchA.attach(mac: macAMAC)
        let routerBDev = switchB.attach(mac: routerBMAC)
        let macBDev = switchB.attach(mac: macBMAC)
        defer {
            routerADev.close()
            macADev.close()
            routerBDev.close()
            macBDev.close()
        }

        let zoneA = "Cobalt Quadra A7F2"
        let zoneB = "Amber LC 3B91"
        let sharedRange = AppleTalkNetworkRange(start: 100, end: 105)

        let lanCfgA = RouterPortConfig(
            id: "wasm0",
            kind: .etherTalk,
            interface: "wasm0",
            seedMode: .softSeed,
            networkRange: sharedRange,
            zones: [zoneA],
            defaultZone: zoneA,
            preferredNode: 1
        )
        let lanCfgB = RouterPortConfig(
            id: "wasm0",
            kind: .etherTalk,
            interface: "wasm0",
            seedMode: .softSeed,
            networkRange: sharedRange,
            zones: [zoneB],
            defaultZone: zoneB,
            preferredNode: 1
        )

        let lanPortA = EtherTalkRouterPort(
            config: lanCfgA,
            device: routerADev,
            mac: routerAMAC,
            probeCount: 2,
            probeInterval: .milliseconds(10),
            aarpTimeout: .milliseconds(120)
        )
        let lanPortB = EtherTalkRouterPort(
            config: lanCfgB,
            device: routerBDev,
            mac: routerBMAC,
            probeCount: 2,
            probeInterval: .milliseconds(10),
            aarpTimeout: .milliseconds(120)
        )

        let routerA = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [lanCfgA], softSeedProbeTimeout: .milliseconds(100)),
            ports: [lanPortA]
        )
        let routerB = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [lanCfgB], softSeedProbeTimeout: .milliseconds(100)),
            ports: [lanPortB]
        )

        try await routerA.start()
        try await routerB.start()
        defer {
            Task {
                await routerA.stop()
                await routerB.stop()
            }
        }

        // Regression proof (live two-browser finding): `usedNetworkRanges()` MUST reserve
        // `.softSeed` local port cable ranges (`100-105`) immediately — even before the
        // `.softSeed` probe completes — so an incoming colliding peer `routesSync` can never
        // steal `100-105` as an identity mapping during boot!
        let earlyUsedA = await routerA.usedNetworkRanges()
        let earlyUsedB = await routerB.usedNetworkRanges()
        #expect(earlyUsedA.contains(sharedRange))
        #expect(earlyUsedB.contains(sharedRange))

        // Wait for both `.softSeed` wasm0 ports to finish seeding `100-105` (generous deadline for 3-core CI runners).
        let seedDeadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < seedDeadline {
            let snapA = await routerA.snapshot()
            let snapB = await routerB.snapshot()
            let seededA = snapA.ports.first?.isSeeded == true && snapA.ports.first?.networkRange == sharedRange
            let seededB = snapB.ports.first?.isSeeded == true && snapB.ports.first?.networkRange == sharedRange
            if seededA && seededB {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let initialSnapA = await routerA.snapshot()
        let initialSnapB = await routerB.snapshot()
        let routerAAddr = try #require(initialSnapA.ports.first?.address)
        let routerBAddr = try #require(initialSnapB.ports.first?.address)
        #expect(initialSnapA.ports.first?.networkRange == sharedRange)
        #expect(initialSnapB.ports.first?.networkRange == sharedRange)

        // 2. Boot Mac A on `wasm0-A` and Browser B's "Quadra 650" (`AFPServerCore`) on `wasm0-B`,
        //    both acquiring routable Phase 2 addresses inside their own `100-105` range!
        var nodeLimits = AppleTalkNode.Limits()
        nodeLimits.aarpProbeIntervalSeconds = 0.01
        let macA = AppleTalkNode(device: macADev, mac: macAMAC, limits: nodeLimits)
        let macB = AppleTalkNode(device: macBDev, mac: macBMAC, limits: nodeLimits)
        defer {
            macA.close()
            macB.close()
        }

        let addrA = try await macA.start(networkRange: 100...105)
        let addrB = try await macB.start(networkRange: 100...105)
        #expect(sharedRange.contains(addrA.network))
        #expect(sharedRange.contains(addrB.network))

        await macA.setRouter(AppleTalkRouterInfo(
            address: routerAAddr,
            networkRange: sharedRange,
            isExtended: true,
            defaultZone: zoneA
        ))
        await macB.setRouter(AppleTalkRouterInfo(
            address: routerBAddr,
            networkRange: sharedRange,
            isExtended: true,
            defaultZone: zoneB
        ))

        // Start a real writable `AFPServerCore` ("Quadra 650") on Browser B's `wasm0-B`!
        let shareDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-pr397-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: shareDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: shareDir) }

        let welcomePayload = Data("Hello from Browser B's Quadra 650 over P2P wasm0 bridge!".utf8)
        try welcomePayload.write(to: shareDir.appendingPathComponent("WelcomeFromB.txt"))

        let afpSockB = try await macB.openSocket(250, capacity: 256)
        let volumeB = LocalFilesystemVolume(name: "Macintosh HD", volumeID: 1, rootPath: shareDir, readOnly: false)
        var afpConfigB = AFPServerConfig(
            serverName: "Quadra 650",
            interface: "wasm0",
            localNode: addrB.node,
            network: addrB.network,
            supportedUAMs: AFPServerUAM.allNames,
            allowGuest: true
        )
        afpConfigB.machineType = "Macintosh"
        afpConfigB.enableAppleTalk = true
        afpConfigB.enableTCP = false
        let afpServerB = try await AFPServerCore(config: afpConfigB, volumes: [volumeB], ioFactory: { afpSockB })
        try afpSockB.registerNBPName(object: "Quadra 650", type: "AFPServer", zone: "*")
        let afpTask = Task { _ = try? await afpServerB.start() }
        await afpServerB.waitUntilListening()
        defer {
            afpTask.cancel()
            Task { await afpServerB.stop() }
        }

        // 3. Connect `routerA` <-> `routerB` via `InMemoryPeerNetwork` + `PeerChannelLinkFanout` + `P2PRouterPort`!
        let peerNet = InMemoryPeerNetwork()
        let idA = try NodeIdentity()
        let idB = try NodeIdentity()

        let rawLinkAtoB = await peerNet.connect(localPeerID: idA.peerID, remotePeerID: idB.peerID)
        let rawLinkBtoA = await peerNet.connect(localPeerID: idB.peerID, remotePeerID: idA.peerID)
        let fanoutA = PeerChannelLinkFanout(upstream: rawLinkAtoB)
        let fanoutB = PeerChannelLinkFanout(upstream: rawLinkBtoA)
        defer {
            Task {
                await fanoutA.close()
                await fanoutB.close()
            }
        }

        let bridgePolicy = PortForwardingPolicy.trustedPeer(
            allowAppleShare: true,
            allowPrinting: true,
            allowLocalLANBridge: true
        )
        let portA = P2PRouterPort(
            peerID: idB.peerID,
            displayName: zoneB,
            policy: bridgePolicy,
            link: fanoutA.makeSubscriber(replayControl: true),
            localPeerID: idA.peerID,
            localDisplayName: zoneA,
            localZoneName: zoneA,
            localVirtualNetwork: idA.defaultVirtualNetwork,
            closesLinkOnClose: false,
            occupiedRangesProvider: { await routerA.usedNetworkRanges() }
        )
        let portB = P2PRouterPort(
            peerID: idA.peerID,
            displayName: zoneA,
            policy: bridgePolicy,
            link: fanoutB.makeSubscriber(replayControl: true),
            localPeerID: idB.peerID,
            localDisplayName: zoneB,
            localZoneName: zoneB,
            localVirtualNetwork: idB.defaultVirtualNetwork,
            closesLinkOnClose: false,
            occupiedRangesProvider: { await routerB.usedNetworkRanges() }
        )

        try await routerA.attachPort(portA)
        try await routerB.attachPort(portB)

        // Wait for `"ctrl"` `routesSync` + automatic collision-avoiding remapping (`100-105 -> 40000-40005`).
        // Note: `P2PRouterPort` applies a transient 1-hop fallback alias on `hello` before `routesSync`
        // arrives with the local `wasm0` cable range `100-105`, so wait specifically for `sharedRange`.
        let syncDeadline = ContinuousClock.now + .seconds(10)
        var aliasesA: [NetworkRangeAlias] = []
        var aliasesB: [NetworkRangeAlias] = []
        var matchedAliasA: NetworkRangeAlias?
        var matchedAliasB: NetworkRangeAlias?
        while ContinuousClock.now < syncDeadline {
            aliasesA = await portA.activeAliases()
            aliasesB = await portB.activeAliases()
            matchedAliasA = aliasesA.first { $0.remoteRange == sharedRange }
            matchedAliasB = aliasesB.first { $0.remoteRange == sharedRange }
            if matchedAliasA != nil && matchedAliasB != nil {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let aliasA = try #require(
            matchedAliasA,
            "Router A must remap colliding remote 100-105 range, got: \(aliasesA)"
        )
        let aliasB = try #require(
            matchedAliasB,
            "Router B must remap colliding remote 100-105 range, got: \(aliasesB)"
        )
        #expect(aliasA.remoteRange == sharedRange)
        #expect(!aliasA.isIdentity, "Colliding 100-105 range must be remapped to non-overlapping alias pool")
        #expect(aliasA.localAliasRange.start >= NetworkNumberRemapper.aliasPoolStart)
        #expect(aliasB.remoteRange == sharedRange)
        #expect(!aliasB.isIdentity)

        // 4. Verify ZIP `GetNetInfo` + `GetZoneList` from Mac A discovers BOTH zones!
        let zoneDiscovery = try await macA.discoverRouterAndZones(
            probeTimeout: .milliseconds(500),
            queryTimeout: .milliseconds(1200)
        )
        let hasZoneA = zoneDiscovery.zones.contains { zone in
            AppleTalkNameCodec.equalsCaseInsensitive(zone, zoneA)
        }
        let hasZoneB = zoneDiscovery.zones.contains { zone in
            AppleTalkNameCodec.equalsCaseInsensitive(zone, zoneB)
        }
        #expect(hasZoneA)
        #expect(hasZoneB)

        // 5. Verify NBP `BrRq -> FwdReq -> LkUp -> LkUp-Reply` from Mac A discovers Browser B's "Quadra 650"!
        let nbpHits = try await macA.lookup(
            object: "=",
            type: "AFPServer",
            zone: zoneB,
            timeout: .milliseconds(1500),
            interval: .milliseconds(300),
            limit: 16
        )
        let matchedQuadra: NBPTuple? = nbpHits.first { tuple in
            tuple.object == "Quadra 650" && tuple.type == "AFPServer"
        }
        let remoteQuadra = try #require(
            matchedQuadra,
            "Mac A must discover Browser B's Quadra 650 in zone '\(zoneB)', got: \(nbpHits)"
        )
        #expect(aliasA.localAliasRange.contains(remoteQuadra.network))
        #expect(remoteQuadra.socket == 250)

        // 6. Verify live AEP Echo (DDP type 4) round-trip from Mac A -> remapped Mac B!
        let echoSock = try await macA.openSocket()
        defer { echoSock.closeNow() }
        let echoPayload = Data([0x01, 0xCA, 0xFE, 0xBA, 0xBE])
        try await echoSock.sendDDP(
            destination: AppleTalkAddress(network: remoteQuadra.network, node: remoteQuadra.node, socket: 4),
            sourceSocket: echoSock.number,
            protocolType: 4,
            payload: echoPayload
        )
        let echoReply: AppleTalkDatagram? = await withTaskGroup(of: AppleTalkDatagram?.self) { group in
            group.addTask { try? await echoSock.readDDP() }
            group.addTask {
                try? await Task.sleep(for: .seconds(3))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        let verifiedEcho = try #require(echoReply, "Expected AEP Echo Reply from remapped Mac B")
        #expect(verifiedEcho.protocolType == 4)
        #expect(verifiedEcho.payload.first == 0x02) // AEP Echo Reply function byte
        #expect(verifiedEcho.payload.dropFirst() == echoPayload.dropFirst())
        #expect(verifiedEcho.sourceNet == remoteQuadra.network)
        #expect(verifiedEcho.sourceNode == remoteQuadra.node)

        // 7. Verify full AFP 2.2 session round-trip (Guest login, list volumes, read & write) across colliding switches!
        let afpClientSock = try await macA.openSocket()
        let afpTransport = AppleTalkTransport(
            serverSLS: AppleTalkAddress(
                network: remoteQuadra.network,
                node: remoteQuadra.node,
                socket: remoteQuadra.socket
            ),
            socket: afpClientSock
        )
        let client = AFPClient(transport: afpTransport)
        try await client.connect()
        defer {
            Task {
                await client.disconnect()
                afpClientSock.closeNow()
            }
        }
        try await client.loginGuest()

        let vols = try await client.getVolumes()
        let hasMacHD = vols.contains { $0.name == "Macintosh HD" }
        #expect(hasMacHD)

        let volID = try await client.openVolume(name: "Macintosh HD")
        let items = try await client.enumerate(volumeID: volID, directoryID: 2)
        let hasWelcomeFile = items.contains { $0.name == "WelcomeFromB.txt" }
        #expect(hasWelcomeFile)

        let readFork = try await client.openFork(
            volumeID: volID,
            directoryID: 2,
            path: "WelcomeFromB.txt",
            resourceFork: false,
            accessMode: .readOnly
        )
        let downloaded = try await client.read(forkRefNum: readFork, offset: 0, length: 4096)
        try await client.closeFork(readFork)
        #expect(downloaded == welcomePayload)

        let uploadPayload = Data("Hello Browser B from Mac A across P2P wasm0!".utf8)
        try await client.createFile(volumeID: volID, directoryID: 2, name: "HelloFromA.txt")
        let writeFork = try await client.openFork(
            volumeID: volID,
            directoryID: 2,
            path: "HelloFromA.txt",
            resourceFork: false,
            accessMode: .readWrite
        )
        _ = try await client.write(forkRefNum: writeFork, offset: 0, data: uploadPayload)
        try await client.closeFork(writeFork)

        let writtenOnDisk = try Data(contentsOf: shareDir.appendingPathComponent("HelloFromA.txt"))
        #expect(writtenOnDisk == uploadPayload)

        // 8. Verify cross-fabric routed flow tracking recorded `Mac A -> Remote Quadra 650`
        //    so Network Map animates live pulses across `wasm0 -> Hub -> Remote Peer -> Remote Quadra 650`!
        let flowKey = AppleTalkFlowKey(
            source: AppleTalkPeerKey(network: addrA.network, node: addrA.node),
            destination: AppleTalkPeerKey(network: remoteQuadra.network, node: remoteQuadra.node)
        )
        let routerAFlows = await routerA.routedFlowSnapshot()
        #expect((routerAFlows.peerFlows[flowKey] ?? 0) > 0, "AppleTalkRouter must record cross-fabric routed flows for Network Map pulses")
        let globalFlows = AppleTalkInterfaceTrafficRegistry.shared.routedFlowSnapshot()
        #expect((globalFlows.peerFlows[flowKey] ?? 0) > 0, "Global routed flow registry must reflect cross-fabric P2P traffic")
    }

    @Test("Pairwise P2P isolation prevents wasm0-B and wasm0-C from transiting through wasm0-A and enforces packet policy")
    func pairwiseIsolationAcrossThreeWasm0Switches() async throws {
        let switchA = Wasm0VirtualSwitch()
        let switchB = Wasm0VirtualSwitch()
        let switchC = Wasm0VirtualSwitch()

        let routerAMAC: [UInt8] = [0x02, 0xAF, 0x7B, 0x10, 0x01, 0x01]
        let routerBMAC: [UInt8] = [0x02, 0xAF, 0x7B, 0x10, 0x02, 0x01]
        let routerCMAC: [UInt8] = [0x02, 0xAF, 0x7B, 0x10, 0x03, 0x01]
        let macBMAC: [UInt8] = [0x02, 0xAF, 0x7A, 0x10, 0x02, 0x20]

        let devA = switchA.attach(mac: routerAMAC)
        let devB = switchB.attach(mac: routerBMAC)
        let devC = switchC.attach(mac: routerCMAC)
        let macBDev = switchB.attach(mac: macBMAC)
        defer {
            devA.close()
            devB.close()
            devC.close()
            macBDev.close()
        }

        let cfgA = RouterPortConfig(
            id: "wasm0", kind: .etherTalk, interface: "wasm0", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 100, end: 100), zones: ["ZoneA"], defaultZone: "ZoneA", preferredNode: 1
        )
        let cfgB = RouterPortConfig(
            id: "wasm0", kind: .etherTalk, interface: "wasm0", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 100, end: 100), zones: ["ZoneB"], defaultZone: "ZoneB", preferredNode: 1
        )
        let cfgC = RouterPortConfig(
            id: "wasm0", kind: .etherTalk, interface: "wasm0", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 100, end: 100), zones: ["ZoneC"], defaultZone: "ZoneC", preferredNode: 1
        )

        let routerA = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [cfgA]),
            ports: [EtherTalkRouterPort(config: cfgA, device: devA, mac: routerAMAC, probeCount: 2, probeInterval: .milliseconds(10))]
        )
        let routerB = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [cfgB]),
            ports: [EtherTalkRouterPort(config: cfgB, device: devB, mac: routerBMAC, probeCount: 2, probeInterval: .milliseconds(10))]
        )
        let routerC = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [cfgC]),
            ports: [EtherTalkRouterPort(config: cfgC, device: devC, mac: routerCMAC, probeCount: 2, probeInterval: .milliseconds(10))]
        )
        try await routerA.start()
        try await routerB.start()
        try await routerC.start()
        defer {
            Task {
                await routerA.stop()
                await routerB.stop()
                await routerC.stop()
            }
        }

        let peerNet = InMemoryPeerNetwork()
        let idA = try NodeIdentity()
        let idB = try NodeIdentity()
        let idC = try NodeIdentity()

        let linkAB = await peerNet.connect(localPeerID: idA.peerID, remotePeerID: idB.peerID)
        let linkBA = await peerNet.connect(localPeerID: idB.peerID, remotePeerID: idA.peerID)
        let linkAC = await peerNet.connect(localPeerID: idA.peerID, remotePeerID: idC.peerID)
        let linkCA = await peerNet.connect(localPeerID: idC.peerID, remotePeerID: idA.peerID)

        let policy = PortForwardingPolicy.trustedPeer(allowAppleShare: true, allowPrinting: false, allowLocalLANBridge: true)
        let aliasRegistryA = NetworkAliasRegistry()
        // Both peers advertise network 100. Holding A's answer back makes its two ports act on the
        // same stale list every time, which used to give both peers one alias and drop a zone.
        // Like `P2PManager`, each port leaves its own routes out of the list.
        @Sendable func staleRangesA(excluding peerID: String) async -> [AppleTalkNetworkRange] {
            let ranges = await routerA.usedNetworkRanges(excludingPortID: "p2p-\(peerID.prefix(12))")
            try? await Task.sleep(for: .milliseconds(200))
            return ranges
        }
        let portAB = P2PRouterPort(
            peerID: idB.peerID, displayName: "ZoneB", policy: policy, link: linkAB,
            localPeerID: idA.peerID, localDisplayName: "ZoneA", localZoneName: "ZoneA",
            localVirtualNetwork: idA.defaultVirtualNetwork, aliasRegistry: aliasRegistryA,
            occupiedRangesProvider: { await staleRangesA(excluding: idB.peerID) }
        )
        let portBA = P2PRouterPort(
            peerID: idA.peerID, displayName: "ZoneA", policy: policy, link: linkBA,
            localPeerID: idB.peerID, localDisplayName: "ZoneB", localZoneName: "ZoneB",
            localVirtualNetwork: idB.defaultVirtualNetwork, occupiedRangesProvider: { await routerB.usedNetworkRanges() }
        )
        let portAC = P2PRouterPort(
            peerID: idC.peerID, displayName: "ZoneC", policy: policy, link: linkAC,
            localPeerID: idA.peerID, localDisplayName: "ZoneA", localZoneName: "ZoneA",
            localVirtualNetwork: idA.defaultVirtualNetwork, aliasRegistry: aliasRegistryA,
            occupiedRangesProvider: { await staleRangesA(excluding: idC.peerID) }
        )
        let portCA = P2PRouterPort(
            peerID: idA.peerID, displayName: "ZoneA", policy: policy, link: linkCA,
            localPeerID: idC.peerID, localDisplayName: "ZoneC", localZoneName: "ZoneC",
            localVirtualNetwork: idC.defaultVirtualNetwork, occupiedRangesProvider: { await routerC.usedNetworkRanges() }
        )

        try await routerA.attachPort(portAB)
        try await routerB.attachPort(portBA)
        try await routerA.attachPort(portAC)
        try await routerC.attachPort(portCA)

        // Wait for A to learn BOTH B and C, and for B and C to learn A.
        // The peers' `hello` alone already yields three zones through its fallback route, so also wait
        // until A has mapped the network 100 that each peer advertises afterwards.
        let lan = AppleTalkNetworkRange(start: 100, end: 100)
        func aliasOfLAN(_ port: P2PRouterPort) -> AppleTalkNetworkRange? {
            port.remapper.activeAliases.first { $0.remoteRange == lan }?.localAliasRange
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            let snapA = await routerA.snapshot()
            let snapB = await routerB.snapshot()
            let snapC = await routerC.snapshot()
            if aliasOfLAN(portAB) != nil && aliasOfLAN(portAC) != nil
                && snapA.zones.count == 3 && snapB.zones.count >= 2 && snapC.zones.count >= 2 {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        let aliasB = try #require(aliasOfLAN(portAB)), aliasC = try #require(aliasOfLAN(portAC))
        #expect(aliasB != aliasC)

        let snapA = await routerA.snapshot()
        let snapB = await routerB.snapshot()
        let snapC = await routerC.snapshot()

        // Hub A sees all 3 zones (A, B, C), but B MUST NEVER see ZoneC and C MUST NEVER see ZoneB!
        let zonesA = snapA.zones.map(\.zoneName).sorted()
        let zonesB = snapB.zones.map(\.zoneName).sorted()
        let zonesC = snapC.zones.map(\.zoneName).sorted()
        #expect(zonesA == ["ZoneA", "ZoneB", "ZoneC"])
        #expect(zonesB == ["ZoneA", "ZoneB"])
        #expect(zonesC == ["ZoneA", "ZoneC"])

        // Verify `P2PPacketPolicyFilter` rejects printing NBP queries when `allowPrinting == false`!
        let printerLookup = NBPBuilder.lookupPacket(
            object: "=", type: "LaserWriter", zone: "ZoneA", id: 7,
            address: AppleTalkAddress(network: 100, node: 5, socket: 2)
        )
        let ddpPrinter = DDPDatagram(
            source: AppleTalkAddress(network: 100, node: 5, socket: 2),
            destination: AppleTalkAddress(network: 100, node: 0xFF, socket: 2),
            protocolType: DDPConstants.protocolNBP,
            payload: printerLookup
        )
        #expect(!P2PPacketPolicyFilter.shouldAcceptInbound(ddpPrinter, policy: policy))
    }
}
