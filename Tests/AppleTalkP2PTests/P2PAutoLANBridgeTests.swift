// P2PAutoLANBridgeTests.swift
// AppleTalkP2PTests
//
// End-to-end verification of Issue #399: Automatic safe `.softSeed` local AppleTalk LAN
// bridge for bridged P2P Trusted Peers:
// 1. Shared `P2PAutoLANBridgeBuilder` `.softSeed`, disjoint-range, and non-extended invariants.
// 2. Auto-start `.softSeed` bridge when a peer has `allowRouterBridge == true` and no router
//    is running: simulated local Classic Mac discovers remote peer zone/entity via ZIP + NBP
//    and exchanges live DDP/AEP Echo traffic automatically with zero manual router setup.
// 3. Existing LAN router (Apple Internet Router seeding 300-305 + advertising GlobalTalk 5000):
//    auto-bridge probes in startup range, emits zero conflicting seed packets, joins non-seed,
//    and strictly blocks GlobalTalk 5000 from leaking to P2P.
// 4. User-managed `AppleTalkRouter`: P2P attaches cleanly without replacing user ports and
//    never stops the user's router when peers disconnect or P2P stops.
// 5. Auto-teardown, opt-out (`autoLANBridge.enabled = false`), and graceful standalone fallback
//    when local interfaces cannot be opened.

import Foundation
import Testing
@testable import AppleTalkCore
@testable import AppleTalkRouter
@testable import AppleTalkP2P
import AFPServer

/// How long to wait for a step that normally takes milliseconds. GitHub's macOS runners have stopped
/// the whole test process for more than 20 seconds, during which the clock goes on.
private let patience = Duration.seconds(60)

/// Deterministic in-memory L2 Ethernet switch connecting `QueuedFrameDevice` ports for
/// zero-root end-to-end EtherTalk + AppleTalkRouter + P2PManager tests.
private final class AutoBridgeTestSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var ports: [(mac: [UInt8], deliver: @Sendable (Data) -> Void)] = []
    private var taps: [@Sendable (Data, [UInt8]) -> Void] = []

    func tap(_ observe: @escaping @Sendable (Data, [UInt8]) -> Void) {
        lock.withLock { taps.append(observe) }
    }

    func attachDevice(mac: [UInt8]) -> QueuedFrameDevice {
        let dev = QueuedFrameDevice { [weak self] frame in
            self?.forward(frame, from: mac)
        }
        lock.withLock {
            ports.append((mac: mac, deliver: { dev.deliver($0) }))
        }
        return dev
    }

    func forward(_ frame: Data, from source: [UInt8]) {
        guard frame.count >= 14 else { return }
        let dst = Array(frame.prefix(6))
        let isMulticast = (dst[0] & 0x01) != 0
        let (targets, observers) = lock.withLock {
            (
                ports.filter { $0.mac != source && (isMulticast || $0.mac == dst) },
                taps
            )
        }
        for obs in observers { obs(frame, source) }
        for port in targets { port.deliver(frame) }
    }
}

private enum MockInterfaceOpenError: Error, LocalizedError {
    case bpfPermissionDenied(String)

    var errorDescription: String? {
        switch self {
        case .bpfPermissionDenied(let iface):
            return "BPF permission denied on \(iface)"
        }
    }
}

@Suite("P2P Auto LAN Bridge Tests", .timeLimit(.minutes(2)))
struct P2PAutoLANBridgeTests {

    // MARK: - 1. Shared Builder & Platinum Copy Invariants

    @Test("Shared soft-seed builder enforces .softSeed, disjoint ranges, non-extended rules, and comma-only status text")
    func softSeedBuilderUnitInvariants() throws {
        let ports = P2PAutoLANBridgeBuilder.buildSoftSeedPorts(
            interfaces: [
                "en0",
                "en0", // duplicate must be collapsed
                "vmenet0",
                "ltoudp",
                "tashtalk@/dev/cu.usbserial-FT1234",
                "aurp:air.globaltalk.example:387", // exterior must be ignored
                "p2p:deadbeef",                    // exterior must be ignored
                "arap:serial",                     // exterior must be ignored
                "(none)",                          // placeholder must be ignored
                "lo0",                             // loopback must be ignored
            ],
            fallbackZone: "MyLab",
            fallbackNetworkBase: 100
        )

        #expect(ports.count == 4)
        #expect(ports.allSatisfy { $0.seedMode == .softSeed })

        let eth0 = try #require(ports.first { $0.interface == "en0" })
        #expect(eth0.kind == .etherTalk)
        #expect(eth0.networkRange == AppleTalkNetworkRange(start: 100, end: 105))
        #expect(eth0.zones == ["MyLab"])

        let eth1 = try #require(ports.first { $0.interface == "vmenet0" })
        #expect(eth1.kind == .etherTalk)
        #expect(eth1.networkRange != nil)
        #expect(eth1.networkRange!.start > eth0.networkRange!.end)

        let lto = try #require(ports.first { $0.kind == .ltoUDP })
        #expect(lto.networkRange!.start == lto.networkRange!.end)
        #expect(lto.zones == ["MyLab"])

        let tt = try #require(ports.first { $0.kind == .tashTalk })
        #expect(tt.networkRange!.start == tt.networkRange!.end)
        #expect(tt.zones == ["MyLab"])

        let routerConfig = try P2PAutoLANBridgeBuilder.buildRouterConfig(
            interfaces: ["en0", "ltoudp", "tashtalk@/dev/cu.usbserial-FT1234"],
            fallbackZone: "MyLab"
        )
        try routerConfig.validate()

        // Verify Classic Mac Platinum HIG comma-delimiter rule (never middots) across all bridge states
        let allStatuses: [P2PAutoLANBridgeStatus] = [
            P2PAutoLANBridgeStatus(state: .active, autoEnabled: true, bridgedInterfaces: ["en0"], joinedExistingRouter: false),
            P2PAutoLANBridgeStatus(state: .active, autoEnabled: true, bridgedInterfaces: ["en0"], joinedExistingRouter: true),
            P2PAutoLANBridgeStatus(state: .starting, autoEnabled: true, bridgedInterfaces: ["en0"]),
            P2PAutoLANBridgeStatus(state: .usingUserRouter, autoEnabled: true, bridgedInterfaces: ["en0", "ltoudp"]),
            P2PAutoLANBridgeStatus(state: .fallbackStandalone, autoEnabled: true, detail: "BPF permission denied."),
            .standby,
            .disabled,
        ]
        for st in allStatuses {
            #expect(!st.summaryText.contains("·"), "Platinum HIG forbids middots in '\(st.summaryText)'")
        }
    }

    // MARK: - 2. Auto-Start Soft-Seed Bridge E2E: Local Classic Mac <-> P2P Peer Discovery & AEP Echo

    @Test("Auto-started soft-seed LAN bridge lets a local Classic Mac discover and exchange NBP + AEP DDP with a remote P2P peer")
    func autoStartSoftSeedBridgeEndToEndDiscoveryAndDDP() async throws {
        let lanSwitchA = AutoBridgeTestSwitch()
        let hubAMac: [UInt8] = [0x02, 0x39, 0x90, 0x00, 0x00, 0x01]
        let classicMacAddr: [UInt8] = [0x02, 0x39, 0x90, 0x00, 0x00, 0x10]

        let hubADev = lanSwitchA.attachDevice(mac: hubAMac)
        let classicMacDev = lanSwitchA.attachDevice(mac: classicMacAddr)
        defer {
            hubADev.close()
            classicMacDev.close()
        }

        // Peer B also runs an in-memory local switch so Peer B hosts a real responder Classic Mac
        // in "PeerBZone" (Net 220-220) bridged through Peer B's own auto-started soft-seed router!
        let lanSwitchB = AutoBridgeTestSwitch()
        let hubBMac: [UInt8] = [0x02, 0x39, 0x91, 0x00, 0x00, 0x01]
        let remoteMacAddr: [UInt8] = [0x02, 0x39, 0x91, 0x00, 0x00, 0x20]
        let hubBDev = lanSwitchB.attachDevice(mac: hubBMac)
        let remoteMacDev = lanSwitchB.attachDevice(mac: remoteMacAddr)
        defer {
            hubBDev.close()
            remoteMacDev.close()
        }

        let signalingHub = InMemorySignalingHub()
        let peerNetwork = InMemoryPeerNetwork()

        let idA = try NodeIdentity()
        let idB = try NodeIdentity()
        let storeA = TrustStore(storageURL: nil)
        let storeB = TrustStore(storageURL: nil)

        // Pre-establish mutual trust with allowRouterBridge = true on both sides (zero manual router setup!)
        _ = storeA.recordIncomingRequest(
            peerID: idB.peerID,
            encryptionPublicKeyHex: idB.encryptionPublicKey.p2pHexString,
            displayName: "Peer B Hub",
            zoneName: "PeerBZone",
            note: "",
            inviteToken: nil,
            privacyPolicy: .directoryAndCodes
        )
        _ = storeA.approveIncoming(
            peerID: idB.peerID,
            permissions: PeerPermissions(allowAppleShare: true, allowPrinting: false, allowRouterBridge: true)
        )
        _ = storeB.recordIncomingRequest(
            peerID: idA.peerID,
            encryptionPublicKeyHex: idA.encryptionPublicKey.p2pHexString,
            displayName: "Host A Hub",
            zoneName: "HostAZone",
            note: "",
            inviteToken: nil,
            privacyPolicy: .directoryAndCodes
        )
        _ = storeB.approveIncoming(
            peerID: idA.peerID,
            permissions: PeerPermissions(allowAppleShare: true, allowPrinting: false, allowRouterBridge: true)
        )

        let managerA = P2PManager(
            identity: idA,
            trustStore: storeA,
            config: P2PNodeConfig(
                displayName: "Host A Hub",
                zoneName: "HostAZone",
                visibility: .unlisted,
                powDifficulty: 4,
                autoLANBridge: P2PAutoLANBridgeConfig(
                    enabled: true,
                    interfaces: ["enA"],
                    fallbackZoneName: "HostAZone",
                    fallbackNetworkBase: 110
                )
            ),
            signaling: InMemorySignalingClient(hub: signalingHub),
            inMemoryPeerNetwork: peerNetwork,
            enableSTUN: false,
            autoLANBridgeRouterFactory: { routerConfig in
                let ethCfg = try #require(routerConfig.ports.first)
                #expect(ethCfg.seedMode == .softSeed)
                let port = EtherTalkRouterPort(
                    config: ethCfg,
                    device: hubADev,
                    mac: hubAMac,
                    probeCount: 2,
                    probeInterval: .milliseconds(5),
                    aarpTimeout: .milliseconds(60)
                )
                return AppleTalkRouter(config: routerConfig, ports: [port])
            },
            autoLANBridgeSoftSeedTimeout: .milliseconds(80)
        )

        let managerB = P2PManager(
            identity: idB,
            trustStore: storeB,
            config: P2PNodeConfig(
                displayName: "Peer B Hub",
                zoneName: "PeerBZone",
                visibility: .unlisted,
                powDifficulty: 4,
                autoLANBridge: P2PAutoLANBridgeConfig(
                    enabled: true,
                    interfaces: ["enB"],
                    fallbackZoneName: "PeerBZone",
                    fallbackNetworkBase: 220
                )
            ),
            signaling: InMemorySignalingClient(hub: signalingHub),
            inMemoryPeerNetwork: peerNetwork,
            enableSTUN: false,
            autoLANBridgeRouterFactory: { routerConfig in
                let ethCfg = try #require(routerConfig.ports.first)
                #expect(ethCfg.seedMode == .softSeed)
                let port = EtherTalkRouterPort(
                    config: ethCfg,
                    device: hubBDev,
                    mac: hubBMac,
                    probeCount: 2,
                    probeInterval: .milliseconds(5),
                    aarpTimeout: .milliseconds(60)
                )
                return AppleTalkRouter(config: routerConfig, ports: [port])
            },
            autoLANBridgeSoftSeedTimeout: .milliseconds(80)
        )

        await managerA.start()
        await managerB.start()
        defer {
            Task {
                await managerA.stop()
                await managerB.stop()
            }
        }

        // Wait for BOTH auto-started soft-seed routers to seed their local cables and exchange P2P routes
        var bridgeReady = false
        let readyDeadline = ContinuousClock.now + patience
        while ContinuousClock.now < readyDeadline {
            let snapA = await managerA.snapshot()
            let routerSnapA = await managerA.activeBridgeRouterSnapshot()
            let routerSnapB = await managerB.activeBridgeRouterSnapshot()
            let aZones = routerSnapA?.zones.map(\.zoneName) ?? []
            let bZones = routerSnapB?.zones.map(\.zoneName) ?? []
            let aHasZones = aZones.contains("HostAZone") && aZones.contains("PeerBZone")
            let bHasZones = bZones.contains("PeerBZone") && bZones.contains("HostAZone")
            if snapA.autoLANBridgeStatus.state == .active && aHasZones && bHasZones {
                bridgeReady = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(bridgeReady, "Both auto-started soft-seed bridges must seed locally and exchange P2P zones")

        let snapA = await managerA.snapshot()
        let statusA = snapA.autoLANBridgeStatus
        #expect(statusA.state == .active)
        #expect(statusA.bridgedInterfaces == ["enA"])
        #expect(statusA.joinedExistingRouter == false)

        // Boot a simulated remote Classic Mac on Peer B's LAN ("RemoteQuadra:AFPServer@PeerBZone")
        // responding to NBP LkUp and AEP Echo (DDP protocol 4).
        let remoteMacService = LocalAppleTalkService(device: remoteMacDev, mac: remoteMacAddr)
        let (remoteMacAT, remoteDisc) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "enB",
            io: remoteMacService,
            replySocket: 0x30,
            fetchZoneList: false,
            probeTimeout: .seconds(2)
        )
        #expect((220...225).contains(remoteMacAT.network))
        #expect(remoteDisc.myZone == "PeerBZone")

        let remoteResponderTask = Task {
            while !Task.isCancelled {
                guard let pkt = try? await remoteMacService.readDDP() else { break }
                // NBP LkUp -> NBP LkUp-Reply advertising "RemoteQuadra:AFPServer@PeerBZone"
                if pkt.protocolType == DDPConstants.protocolNBP,
                   let parsed = NBPParser.parseSingleTupleRequest(pkt.payload),
                   parsed.function == NBPConstants.lookup {
                    let replyTuple = NBPTuple(
                        network: remoteMacAT.network,
                        node: remoteMacAT.node,
                        socket: 0x42,
                        enumerator: 1,
                        object: "RemoteQuadra",
                        type: "AFPServer",
                        zone: "PeerBZone"
                    )
                    let replyPayload = NBPBuilder.lookupReplyPacket(id: parsed.id, tuples: [replyTuple])
                    let requestor = AppleTalkAddress(
                        network: parsed.tuple.network,
                        node: parsed.tuple.node,
                        socket: parsed.tuple.socket
                    )
                    try? await remoteMacService.sendDDP(
                        destination: requestor,
                        sourceSocket: NBPConstants.nisSocket,
                        protocolType: DDPConstants.protocolNBP,
                        payload: replyPayload
                    )
                }
                // AEP Echo Request (fn 1) -> AEP Echo Reply (fn 2)
                if pkt.protocolType == AEPConstants.protocolType,
                   let echoReply = AEPPacketBuilder.buildReplyFromRequest(pkt.payload) {
                    try? await remoteMacService.sendDDP(
                        destination: AppleTalkAddress(network: pkt.sourceNet, node: pkt.sourceNode, socket: pkt.sourceSocket),
                        sourceSocket: AEPConstants.echoerSocket,
                        protocolType: AEPConstants.protocolType,
                        payload: echoReply
                    )
                }
            }
        }
        defer { remoteResponderTask.cancel() }

        // Boot a simulated local Classic Mac on Host A's LAN: discover zones, find RemoteQuadra via NBP,
        // and ping it with a live AEP Echo across Host A's auto-started soft-seed LAN bridge!
        let localMacService = LocalAppleTalkService(device: classicMacDev, mac: classicMacAddr)
        let (localMacAT, localDisc) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "enA",
            io: localMacService,
            replySocket: 0x25,
            fetchZoneList: true,
            probeTimeout: .seconds(2),
            queryTimeout: .seconds(2)
        )
        #expect((110...115).contains(localMacAT.network))
        #expect(localDisc.myZone == "HostAZone")
        #expect(localDisc.zones.contains("PeerBZone"), "Local Classic Mac must see PeerBZone via ZIP GetZoneList")

        let routerAddr = try #require(localDisc.router?.address)
        // Send NBP BrRq to Host A's auto-started router for "=:AFPServer@PeerBZone"
        let brRq = NBPBuilder.broadcastRequestPacket(
            object: "=",
            type: "AFPServer",
            zone: "PeerBZone",
            id: 77,
            address: AppleTalkAddress(network: localMacAT.network, node: localMacAT.node, socket: 0x25)
        )
        try await localMacService.sendDDP(
            destination: AppleTalkAddress(network: routerAddr.network, node: routerAddr.node, socket: NBPConstants.nisSocket),
            sourceSocket: 0x25,
            protocolType: DDPConstants.protocolNBP,
            payload: brRq
        )

        var discoveredRemoteAddr: AppleTalkAddress?
        let nbpDeadline = ContinuousClock.now + patience
        while ContinuousClock.now < nbpDeadline && discoveredRemoteAddr == nil {
            let nextPkt = try await withThrowingTaskGroup(of: AppleTalkDatagram?.self) { group in
                group.addTask { try await localMacService.readDDP() }
                group.addTask {
                    try await Task.sleep(for: .milliseconds(400))
                    return nil
                }
                let first = try await group.next() ?? nil
                group.cancelAll()
                return first
            }
            if let pkt = nextPkt,
               pkt.protocolType == DDPConstants.protocolNBP,
               let match = NBPParser.parseLookupReply(pkt.payload).first(where: { $0.object == "RemoteQuadra" && $0.type == "AFPServer" }) {
                discoveredRemoteAddr = AppleTalkAddress(network: match.network, node: match.node, socket: match.socket)
            }
        }
        let remoteTarget = try #require(discoveredRemoteAddr, "Local Classic Mac must discover RemoteQuadra via NBP over auto LAN bridge")

        // Exchange live AEP Echo (DDP protocol 4) between local Classic Mac and RemoteQuadra!
        let echoToken = Data("AUTO-LAN-BRIDGE-PING-399".utf8)
        let echoReq = Data([AEPConstants.echoRequest]) + echoToken
        try await localMacService.sendDDP(
            destination: AppleTalkAddress(network: remoteTarget.network, node: remoteTarget.node, socket: AEPConstants.echoerSocket),
            sourceSocket: 0x25,
            protocolType: AEPConstants.protocolType,
            payload: echoReq
        )

        var gotEchoReply = false
        let echoDeadline = ContinuousClock.now + patience
        while ContinuousClock.now < echoDeadline && !gotEchoReply {
            let nextPkt = try await withThrowingTaskGroup(of: AppleTalkDatagram?.self) { group in
                group.addTask { try await localMacService.readDDP() }
                group.addTask {
                    try await Task.sleep(for: .milliseconds(400))
                    return nil
                }
                let first = try await group.next() ?? nil
                group.cancelAll()
                return first
            }
            if let pkt = nextPkt,
               pkt.protocolType == AEPConstants.protocolType,
               pkt.payload.first == AEPConstants.echoReply,
               Data(pkt.payload.dropFirst()) == echoToken {
                gotEchoReply = true
            }
        }
        #expect(gotEchoReply, "Local Classic Mac must receive AEP Echo Reply from RemoteQuadra over auto-started soft-seed bridge")
    }

    // MARK: - 3. Existing LAN Router (AIR + GlobalTalk 5000): Join Non-Seed Without Conflicts & Block GlobalTalk

    @Test("Auto-bridge joins existing LAN seed router non-seed with zero conflicting seed frames and blocks GlobalTalk 5000 from P2P")
    func existingLANRouterJoinedNonSeedAndBlocksGlobalTalk() async throws {
        let lanSwitch = AutoBridgeTestSwitch()
        let airMac: [UInt8] = [0x02, 0xAA, 0x30, 0x00, 0x00, 0x42]
        let hostAMac: [UInt8] = [0x02, 0xAA, 0x30, 0x00, 0x00, 0x01]
        let airDev = lanSwitch.attachDevice(mac: airMac)
        let hostADev = lanSwitch.attachDevice(mac: hostAMac)
        defer {
            airDev.close()
            hostADev.close()
        }

        // Pre-existing Apple Internet Router on the LAN:
        // - Authoritatively seeds `300-305` ("HomeLAN") on en0
        // - Also routes external GlobalTalk net `5000-5000` ("GlobalTalk") on a second port!
        let globalTalkSwitch = AutoBridgeTestSwitch()
        let airGlobalMac: [UInt8] = [0x02, 0xAA, 0x50, 0x00, 0x00, 0x42]
        let airGlobalDev = globalTalkSwitch.attachDevice(mac: airGlobalMac)
        defer { airGlobalDev.close() }

        let airHomeCfg = RouterPortConfig(
            id: "air-home",
            kind: .etherTalk,
            interface: "en0",
            seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 300, end: 305),
            zones: ["HomeLAN"],
            preferredNode: 0x42
        )
        let airGlobalCfg = RouterPortConfig(
            id: "air-globaltalk",
            kind: .etherTalk,
            interface: "gt0",
            seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 5000, end: 5000),
            zones: ["GlobalTalk"],
            preferredNode: 1
        )
        let airRouter = AppleTalkRouter(
            config: AppleTalkRouterConfig(
                ports: [airHomeCfg, airGlobalCfg],
                rtmpBroadcastInterval: .milliseconds(250)
            ),
            ports: [
                EtherTalkRouterPort(config: airHomeCfg, device: airDev, mac: airMac, probeCount: 2, probeInterval: .milliseconds(5)),
                EtherTalkRouterPort(config: airGlobalCfg, device: airGlobalDev, mac: airGlobalMac, probeCount: 2, probeInterval: .milliseconds(5)),
            ]
        )
        try await airRouter.start()
        defer { Task { await airRouter.stop() } }

        // Tap EVERY frame emitted by Host A's MAC to prove it NEVER emits conflicting fallback
        // seed traffic (AARP, RTMP, or ZIP claiming fallback range 100-105 or "FallbackZone")!
        let conflictLock = NSLock()
        nonisolated(unsafe) var hostAConflictViolations: [String] = []
        lanSwitch.tap { frame, srcMac in
            guard srcMac == hostAMac, let parsed = EtherTalkFramer.parse(frame) else { return }
            if !parsed.isAppleTalk, let aarp = AARPHelper.parse(parsed.payload) {
                let srcNet = (UInt16(aarp.sourceProto[1]) << 8) | UInt16(aarp.sourceProto[2])
                let tgtNet = (UInt16(aarp.targetProto[1]) << 8) | UInt16(aarp.targetProto[2])
                if (100...105).contains(srcNet) || (100...105).contains(tgtNet) {
                    conflictLock.withLock {
                        hostAConflictViolations.append("AARP claimed fallback range: src=\(srcNet) tgt=\(tgtNet)")
                    }
                }
            } else if parsed.isAppleTalk, let ddp = DDPHelper.parse(parsed.payload, lapType: 2) {
                if (100...105).contains(ddp.source.network) {
                    conflictLock.withLock {
                        hostAConflictViolations.append("DDP used fallback source net \(ddp.source.network)")
                    }
                }
                if ddp.protocolType == RTMPConstants.dataProtocolType,
                   let rtmp = RTMPParser.parseDataPacket(ddp.payload),
                   (100...105).contains(rtmp.header.networkRange.start) {
                    conflictLock.withLock {
                        hostAConflictViolations.append("RTMP Data seeded conflicting range \(rtmp.header.networkRange)")
                    }
                }
            }
        }

        // Set up Host A + Peer B over in-memory P2P with allowRouterBridge = true
        let signalingHub = InMemorySignalingHub()
        let peerNetwork = InMemoryPeerNetwork()
        let idA = try NodeIdentity()
        let idB = try NodeIdentity()
        let storeA = TrustStore(storageURL: nil)
        let storeB = TrustStore(storageURL: nil)

        _ = storeA.recordIncomingRequest(
            peerID: idB.peerID,
            encryptionPublicKeyHex: idB.encryptionPublicKey.p2pHexString,
            displayName: "Peer B",
            zoneName: "PeerBZone",
            note: "",
            inviteToken: nil,
            privacyPolicy: .directoryAndCodes
        )
        _ = storeA.approveIncoming(
            peerID: idB.peerID,
            permissions: PeerPermissions(allowAppleShare: true, allowPrinting: false, allowRouterBridge: true)
        )
        _ = storeB.recordIncomingRequest(
            peerID: idA.peerID,
            encryptionPublicKeyHex: idA.encryptionPublicKey.p2pHexString,
            displayName: "Host A",
            zoneName: "FallbackZone",
            note: "",
            inviteToken: nil,
            privacyPolicy: .directoryAndCodes
        )
        _ = storeB.approveIncoming(
            peerID: idA.peerID,
            permissions: PeerPermissions(allowAppleShare: true, allowPrinting: false, allowRouterBridge: true)
        )

        // Peer B runs an in-memory router so we can inspect the exact routes/zones Host A exports to Peer B!
        let peerBSwitch = AutoBridgeTestSwitch()
        let peerBMac: [UInt8] = [0x02, 0xBB, 0x40, 0x00, 0x00, 0x01]
        let peerBDev = peerBSwitch.attachDevice(mac: peerBMac)
        defer { peerBDev.close() }

        let managerA = P2PManager(
            identity: idA,
            trustStore: storeA,
            config: P2PNodeConfig(
                displayName: "Host A",
                zoneName: "FallbackZone",
                visibility: .unlisted,
                powDifficulty: 4,
                autoLANBridge: P2PAutoLANBridgeConfig(
                    enabled: true,
                    interfaces: ["en0"],
                    fallbackZoneName: "FallbackZone",
                    fallbackNetworkBase: 100
                )
            ),
            signaling: InMemorySignalingClient(hub: signalingHub),
            inMemoryPeerNetwork: peerNetwork,
            enableSTUN: false,
            autoLANBridgeRouterFactory: { routerConfig in
                let ethCfg = try #require(routerConfig.ports.first)
                #expect(ethCfg.seedMode == .softSeed)
                let port = EtherTalkRouterPort(
                    config: ethCfg,
                    device: hostADev,
                    mac: hostAMac,
                    probeCount: 2,
                    probeInterval: .milliseconds(5),
                    aarpTimeout: .milliseconds(150)
                )
                var fastConfig = routerConfig
                fastConfig.zipQueryInterval = .milliseconds(300)
                return AppleTalkRouter(config: fastConfig, ports: [port])
            },
            autoLANBridgeSoftSeedTimeout: .seconds(5)
        )

        let managerB = P2PManager(
            identity: idB,
            trustStore: storeB,
            config: P2PNodeConfig(
                displayName: "Peer B",
                zoneName: "PeerBZone",
                visibility: .unlisted,
                powDifficulty: 4,
                autoLANBridge: P2PAutoLANBridgeConfig(
                    enabled: true,
                    interfaces: ["enB"],
                    fallbackZoneName: "PeerBZone",
                    fallbackNetworkBase: 700
                )
            ),
            signaling: InMemorySignalingClient(hub: signalingHub),
            inMemoryPeerNetwork: peerNetwork,
            enableSTUN: false,
            autoLANBridgeRouterFactory: { routerConfig in
                let ethCfg = try #require(routerConfig.ports.first)
                let port = EtherTalkRouterPort(
                    config: ethCfg,
                    device: peerBDev,
                    mac: peerBMac,
                    probeCount: 2,
                    probeInterval: .milliseconds(5),
                    aarpTimeout: .milliseconds(150)
                )
                return AppleTalkRouter(config: routerConfig, ports: [port])
            },
            autoLANBridgeSoftSeedTimeout: .milliseconds(80)
        )

        await managerA.start()
        await managerB.start()
        defer {
            Task {
                await managerA.stop()
                await managerB.stop()
            }
        }

        // Wait until Host A joins AIR's 300-305 ("HomeLAN"), learns indirect GlobalTalk 5000 ("GlobalTalk"),
        // and Peer B receives Host A's exported HomeLAN route!
        var converged = false
        var lastDiagnostics = ""
        let deadline = ContinuousClock.now + .seconds(12)
        while ContinuousClock.now < deadline {
            let snapA = await managerA.snapshot()
            let rSnapA = await managerA.activeBridgeRouterSnapshot()
            let rSnapB = await managerB.activeBridgeRouterSnapshot()
            let aPort = rSnapA?.ports.first { $0.id == "en0" }
            let aRoutes = rSnapA?.routes ?? []
            let aLearnedGlobalTalk = aRoutes.contains { route in
                route.networkRange.start == 5000 && route.hops >= 1 && route.zones == ["GlobalTalk"]
            }
            let bZones = rSnapB?.zones ?? []
            let bSawHomeLAN = bZones.contains { $0.zoneName == "HomeLAN" }
            lastDiagnostics = "joined=\(snapA.autoLANBridgeStatus.joinedExistingRouter), aRange=\(String(describing: aPort?.networkRange)), aRoutes=\(aRoutes.map { "\($0.networkDisplay)(h=\($0.hops),z=\($0.zones))" }), bZones=\(bZones.map(\.zoneName))"
            if snapA.autoLANBridgeStatus.joinedExistingRouter,
               aPort?.networkRange == AppleTalkNetworkRange(start: 300, end: 305),
               aLearnedGlobalTalk,
               bSawHomeLAN {
                converged = true
                break
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(converged, "Host A must join AIR non-seed (300-305 HomeLAN), learn GlobalTalk 5000 locally, and export HomeLAN to Peer B [\(lastDiagnostics)]")

        // 1. ZERO conflicting fallback seed frames emitted on the existing LAN!
        let violations = conflictLock.withLock { hostAConflictViolations }
        #expect(violations.isEmpty, "Soft-seed auto-bridge must never emit conflicting fallback packets on an existing LAN: \(violations)")

        // 2. Host A's bridge status reports joinedExistingRouter == true
        let snapA = await managerA.snapshot()
        let statusA = snapA.autoLANBridgeStatus
        #expect(statusA.state == .active)
        #expect(statusA.joinedExistingRouter == true)

        // 3. Peer B MUST NEVER learn GlobalTalk net 5000 or zone "GlobalTalk"!
        let finalRouterSnapB = try #require(await managerB.activeBridgeRouterSnapshot())
        #expect(finalRouterSnapB.zones.contains { $0.zoneName == "HomeLAN" })
        #expect(!finalRouterSnapB.zones.contains { $0.zoneName == "GlobalTalk" }, "GlobalTalk zone must NEVER leak over P2P")
        #expect(!finalRouterSnapB.routes.contains { $0.networkRange.start == 5000 }, "GlobalTalk net 5000 must NEVER leak over P2P")
    }

    // MARK: - 4. User-Managed Router Precedence & Survival

    @Test("User-managed AppleTalkRouter takes precedence and is NOT stopped when P2P disconnects or stops")
    func userManagedRouterTakesPrecedenceAndSurvivesP2PDisconnect() async throws {
        let userSwitch = AutoBridgeTestSwitch()
        let userMac: [UInt8] = [0x02, 0xCC, 0x10, 0x00, 0x00, 0x01]
        let userDev = userSwitch.attachDevice(mac: userMac)
        defer { userDev.close() }

        let userPortCfg = RouterPortConfig(
            id: "user-en0",
            kind: .etherTalk,
            interface: "en0",
            seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 250, end: 255),
            zones: ["UserZone"],
            preferredNode: 1
        )
        let userRouter = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [userPortCfg]),
            ports: [EtherTalkRouterPort(config: userPortCfg, device: userDev, mac: userMac, probeCount: 2, probeInterval: .milliseconds(5))]
        )
        try await userRouter.start()
        defer { Task { await userRouter.stop() } }

        let factoryCallsLock = NSLock()
        nonisolated(unsafe) var factoryCalls = 0

        let signalingHub = InMemorySignalingHub()
        let peerNetwork = InMemoryPeerNetwork()
        let idA = try NodeIdentity()
        let idB = try NodeIdentity()
        let storeA = TrustStore(storageURL: nil)
        let storeB = TrustStore(storageURL: nil)

        _ = storeA.recordIncomingRequest(
            peerID: idB.peerID,
            encryptionPublicKeyHex: idB.encryptionPublicKey.p2pHexString,
            displayName: "Peer B",
            zoneName: "PeerBZone",
            note: "",
            inviteToken: nil,
            privacyPolicy: .directoryAndCodes
        )
        _ = storeA.approveIncoming(
            peerID: idB.peerID,
            permissions: PeerPermissions(allowAppleShare: true, allowPrinting: false, allowRouterBridge: true)
        )
        _ = storeB.recordIncomingRequest(
            peerID: idA.peerID,
            encryptionPublicKeyHex: idA.encryptionPublicKey.p2pHexString,
            displayName: "Host A",
            zoneName: "UserZone",
            note: "",
            inviteToken: nil,
            privacyPolicy: .directoryAndCodes
        )
        _ = storeB.approveIncoming(
            peerID: idA.peerID,
            permissions: PeerPermissions(allowAppleShare: true, allowPrinting: false, allowRouterBridge: false)
        )

        let managerA = P2PManager(
            identity: idA,
            trustStore: storeA,
            config: P2PNodeConfig(displayName: "Host A", zoneName: "UserZone", visibility: .unlisted, powDifficulty: 4),
            signaling: InMemorySignalingClient(hub: signalingHub),
            inMemoryPeerNetwork: peerNetwork,
            enableSTUN: false,
            localInterfacesProvider: { ["en0"] },
            autoLANBridgeRouterFactory: { cfg in
                factoryCallsLock.withLock { factoryCalls += 1 }
                return AppleTalkRouter(config: cfg, ports: [])
            }
        )
        let managerB = P2PManager(
            identity: idB,
            trustStore: storeB,
            config: P2PNodeConfig(
                displayName: "Peer B",
                zoneName: "PeerBZone",
                visibility: .unlisted,
                powDifficulty: 4,
                autoLANBridge: P2PAutoLANBridgeConfig(enabled: false)
            ),
            signaling: InMemorySignalingClient(hub: signalingHub),
            inMemoryPeerNetwork: peerNetwork,
            enableSTUN: false
        )

        // Attach user's already-running router BEFORE starting P2P
        await managerA.attachRouter(userRouter)
        await managerA.start()
        await managerB.start()
        defer { Task { await managerB.stop() } }

        // Wait for P2PRouterPort to attach onto userRouter
        var attachedToUserRouter = false
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            let rSnap = await userRouter.snapshot()
            if rSnap.ports.contains(where: { $0.kind == .p2p }) {
                attachedToUserRouter = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(attachedToUserRouter, "P2PRouterPort must attach to the user's running router")
        #expect(await managerA.isAutoManagedBridgeActive() == false)
        #expect(factoryCallsLock.withLock { factoryCalls } == 0, "Must never spawn a competing auto-bridge when user router is running")
        #expect(await managerA.snapshot().autoLANBridgeStatus.state == .usingUserRouter)

        // Disconnect peer and stop P2P completely -> userRouter MUST stay running untouched!
        await managerA.disconnectPeer(peerID: idB.peerID)
        await managerA.stop()

        let userSnapAfter = await userRouter.snapshot()
        #expect(userSnapAfter.isRunning == true, "Stopping P2P must NEVER stop the user's router")
        #expect(userSnapAfter.ports.contains { $0.id == "user-en0" && $0.networkRange == AppleTalkNetworkRange(start: 250, end: 255) })
        #expect(!userSnapAfter.ports.contains { $0.kind == .p2p }, "P2PRouterPort must be cleanly detached when P2P stops")
    }

    @Test("Rapid start/disconnect/stop races never leave a lingering P2PRouterPort on a user router")
    func rapidTeardownNeverLeavesLingeringP2PRouterPort() async throws {
        let lanSwitch = AutoBridgeTestSwitch()
        let userMac: [UInt8] = [0x02, 0xCC, 0x10, 0x00, 0x00, 0x02]
        let userDev = lanSwitch.attachDevice(mac: userMac)
        defer { userDev.close() }

        let userPortCfg = RouterPortConfig(
            id: "user-en0",
            kind: .etherTalk,
            interface: "en0",
            seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 260, end: 265),
            zones: ["UserZone"],
            defaultZone: "UserZone"
        )
        let userRouter = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [userPortCfg]),
            ports: [EtherTalkRouterPort(config: userPortCfg, device: userDev, mac: userMac, probeCount: 2, probeInterval: .milliseconds(5))]
        )
        try await userRouter.start()
        defer { Task { await userRouter.stop() } }

        let signalingHub = InMemorySignalingHub()
        let peerNetwork = InMemoryPeerNetwork()
        let idA = try NodeIdentity()
        let idB = try NodeIdentity()
        let storeA = TrustStore(storageURL: nil)
        let storeB = TrustStore(storageURL: nil)

        _ = storeA.recordIncomingRequest(
            peerID: idB.peerID,
            encryptionPublicKeyHex: idB.encryptionPublicKey.p2pHexString,
            displayName: "Peer B",
            zoneName: "PeerBZone",
            note: "",
            inviteToken: nil,
            privacyPolicy: .directoryAndCodes
        )
        _ = storeA.approveIncoming(
            peerID: idB.peerID,
            permissions: PeerPermissions(allowAppleShare: true, allowPrinting: false, allowRouterBridge: true)
        )
        _ = storeB.recordIncomingRequest(
            peerID: idA.peerID,
            encryptionPublicKeyHex: idA.encryptionPublicKey.p2pHexString,
            displayName: "Host A",
            zoneName: "UserZone",
            note: "",
            inviteToken: nil,
            privacyPolicy: .directoryAndCodes
        )
        _ = storeB.approveIncoming(
            peerID: idA.peerID,
            permissions: PeerPermissions(allowAppleShare: true, allowPrinting: false, allowRouterBridge: false)
        )

        let managerA = P2PManager(
            identity: idA,
            trustStore: storeA,
            config: P2PNodeConfig(displayName: "Host A", zoneName: "UserZone", visibility: .unlisted, powDifficulty: 4),
            signaling: InMemorySignalingClient(hub: signalingHub),
            inMemoryPeerNetwork: peerNetwork,
            enableSTUN: false
        )
        let managerB = P2PManager(
            identity: idB,
            trustStore: storeB,
            config: P2PNodeConfig(
                displayName: "Peer B",
                zoneName: "PeerBZone",
                visibility: .unlisted,
                powDifficulty: 4,
                autoLANBridge: P2PAutoLANBridgeConfig(enabled: false)
            ),
            signaling: InMemorySignalingClient(hub: signalingHub),
            inMemoryPeerNetwork: peerNetwork,
            enableSTUN: false
        )

        await managerA.attachRouter(userRouter)
        defer { Task { await managerB.stop() } }

        // Exercise repeated concurrent start + immediate disconnect/stop teardown races.
        for iteration in 0..<15 {
            async let startA: Void = managerA.start()
            async let startB: Void = managerB.start()
            _ = await (startA, startB)

            if iteration % 2 == 0 {
                let deadline = ContinuousClock.now + .seconds(2)
                while ContinuousClock.now < deadline {
                    if (await userRouter.snapshot()).ports.contains(where: { $0.kind == .p2p }) {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(2))
                }
            }

            // Race disconnectPeer and stop against any in-flight router port attachment.
            async let disc: Void = managerA.disconnectPeer(peerID: idB.peerID)
            async let stopA: Void = managerA.stop()
            _ = await (disc, stopA)
            await managerB.stop()

            let immediateSnap = await userRouter.snapshot()
            #expect(immediateSnap.isRunning == true)
            #expect(!immediateSnap.ports.contains { $0.kind == .p2p }, "Iteration \(iteration): P2PRouterPort lingered immediately after stop()")

            // Ensure no delayed/in-flight task re-attaches a port after stop() returned.
            try await Task.sleep(for: .milliseconds(10))
            let settledSnap = await userRouter.snapshot()
            #expect(!settledSnap.ports.contains { $0.kind == .p2p }, "Iteration \(iteration): P2PRouterPort re-attached after stop()")
        }
    }

    // MARK: - 5. Auto-Teardown, Opt-Out & Graceful Standalone Fallback

    @Test("Auto-bridge tears down when Bridge is turned off on all peers, respects opt-out, and falls back gracefully on interface open failure")
    func autoTeardownOptOutAndGracefulFallback() async throws {
        // Case A: Auto-start & auto-teardown when last bridged peer turns off allowRouterBridge
        let lanSwitch = AutoBridgeTestSwitch()
        let mac: [UInt8] = [0x02, 0xDD, 0x10, 0x00, 0x00, 0x01]
        let dev = lanSwitch.attachDevice(mac: mac)
        defer { dev.close() }

        let idA = try NodeIdentity()
        let idPeer = try NodeIdentity()
        let storeA = TrustStore(storageURL: nil)
        _ = storeA.recordIncomingRequest(
            peerID: idPeer.peerID,
            encryptionPublicKeyHex: idPeer.encryptionPublicKey.p2pHexString,
            displayName: "Friend Mac",
            zoneName: "FriendZone",
            note: "",
            inviteToken: nil,
            privacyPolicy: .directoryAndCodes
        )
        _ = storeA.approveIncoming(
            peerID: idPeer.peerID,
            permissions: PeerPermissions(allowAppleShare: true, allowPrinting: false, allowRouterBridge: true)
        )

        let hub = InMemorySignalingHub()
        let managerA = P2PManager(
            identity: idA,
            trustStore: storeA,
            config: P2PNodeConfig(
                displayName: "Host A",
                zoneName: "Lab",
                visibility: .unlisted,
                powDifficulty: 4,
                autoLANBridge: P2PAutoLANBridgeConfig(enabled: true, interfaces: ["en0"])
            ),
            signaling: InMemorySignalingClient(hub: hub),
            inMemoryPeerNetwork: InMemoryPeerNetwork(),
            enableSTUN: false,
            autoLANBridgeRouterFactory: { cfg in
                let ethCfg = try #require(cfg.ports.first)
                return AppleTalkRouter(
                    config: cfg,
                    ports: [EtherTalkRouterPort(config: ethCfg, device: dev, mac: mac, probeCount: 2, probeInterval: .milliseconds(5))]
                )
            },
            autoLANBridgeSoftSeedTimeout: .milliseconds(60)
        )

        await managerA.start()
        #expect(await managerA.isAutoManagedBridgeActive() == true)
        #expect(await managerA.snapshot().autoLANBridgeStatus.state == .active)

        // Turn off allowRouterBridge on the only bridged peer -> auto-bridge must cleanly tear down!
        await managerA.updatePeerPermissions(peerID: idPeer.peerID) { $0.allowRouterBridge = false }
        #expect(await managerA.isAutoManagedBridgeActive() == false)
        #expect(await managerA.snapshot().autoLANBridgeStatus.state == .standby)

        // Re-enable allowRouterBridge -> auto-bridge restarts automatically
        await managerA.updatePeerPermissions(peerID: idPeer.peerID) { $0.allowRouterBridge = true }
        #expect(await managerA.isAutoManagedBridgeActive() == true)
        #expect(await managerA.snapshot().autoLANBridgeStatus.state == .active)

        // Case B: Opt-out (`autoLANBridge.enabled = false`) tears down auto-bridge immediately
        await managerA.updateConfig { $0.autoLANBridge.enabled = false }
        #expect(await managerA.isAutoManagedBridgeActive() == false)
        #expect(await managerA.snapshot().autoLANBridgeStatus.state == .disabled)
        await managerA.stop()

        // Case C: Interface open failure (e.g. BPF permission denied) -> graceful standalone fallback
        let managerFallback = P2PManager(
            identity: idA,
            trustStore: storeA,
            config: P2PNodeConfig(
                displayName: "Host A",
                zoneName: "Lab",
                visibility: .unlisted,
                powDifficulty: 4,
                autoLANBridge: P2PAutoLANBridgeConfig(enabled: true, interfaces: ["en0"])
            ),
            signaling: InMemorySignalingClient(hub: hub),
            inMemoryPeerNetwork: InMemoryPeerNetwork(),
            enableSTUN: false,
            autoLANBridgeRouterFactory: { _ in
                throw MockInterfaceOpenError.bpfPermissionDenied("en0")
            }
        )
        await managerFallback.start()
        defer { Task { await managerFallback.stop() } }

        let fallbackSnap = await managerFallback.snapshot()
        #expect(fallbackSnap.isRunning == true, "P2P must stay running in standalone mode when LAN interface fails to open")
        #expect(await managerFallback.isAutoManagedBridgeActive() == false)
        #expect(fallbackSnap.autoLANBridgeStatus.state == .fallbackStandalone)
        #expect(fallbackSnap.autoLANBridgeStatus.detail?.contains("BPF permission denied") == true)
        #expect(!fallbackSnap.autoLANBridgeStatus.summaryText.contains("·"))
    }

    // MARK: - 6. Standalone Remote P2P Peer Hosting AFPServerCore Across Auto-Bridge

    @Test("Auto soft-seed bridge discovers standalone remote Peer B AFPServerCore via routed NBP FwdReq -> LkUp")
    func standaloneRemotePeerAFPServerDiscoveryAcrossAutoBridge() async throws {
        // Host A bridges a local EtherTalk LAN via auto soft-seed (no manual router).
        // Peer B is a standalone P2P node (no local AppleTalkRouter) hosting AFPServerCore
        // on its P2PAppleTalkService in zone "RemoteFriend".
        let lanSwitch = AutoBridgeTestSwitch()
        let hostAMac: [UInt8] = [0x02, 0xEE, 0x10, 0x00, 0x00, 0x01]
        let classicMac: [UInt8] = [0x02, 0xEE, 0x10, 0x00, 0x00, 0x02]
        let hostADev = lanSwitch.attachDevice(mac: hostAMac)
        let classicMacDev = lanSwitch.attachDevice(mac: classicMac)
        defer {
            hostADev.close()
            classicMacDev.close()
        }

        let idA = try NodeIdentity()
        let idB = try NodeIdentity()
        let storeA = TrustStore(storageURL: nil)
        let storeB = TrustStore(storageURL: nil)
        _ = storeA.recordIncomingRequest(
            peerID: idB.peerID,
            encryptionPublicKeyHex: idB.encryptionPublicKey.p2pHexString,
            displayName: "PeerB-Server",
            zoneName: "RemoteFriend",
            note: "",
            inviteToken: nil,
            privacyPolicy: .directoryAndCodes
        )
        _ = storeA.approveIncoming(
            peerID: idB.peerID,
            permissions: PeerPermissions(allowAppleShare: true, allowPrinting: false, allowRouterBridge: true)
        )
        _ = storeB.recordIncomingRequest(
            peerID: idA.peerID,
            encryptionPublicKeyHex: idA.encryptionPublicKey.p2pHexString,
            displayName: "PeerA-Bridge",
            zoneName: "HomeLAN",
            note: "",
            inviteToken: nil,
            privacyPolicy: .directoryAndCodes
        )
        _ = storeB.approveIncoming(
            peerID: idA.peerID,
            permissions: PeerPermissions(allowAppleShare: true, allowPrinting: false, allowRouterBridge: false)
        )

        let signalingHub = InMemorySignalingHub()
        let peerNetwork = InMemoryPeerNetwork()

        let managerA = P2PManager(
            identity: idA,
            trustStore: storeA,
            config: P2PNodeConfig(
                displayName: "PeerA-Bridge",
                zoneName: "HomeLAN",
                visibility: .unlisted,
                powDifficulty: 4,
                autoLANBridge: P2PAutoLANBridgeConfig(enabled: true, interfaces: ["en0"])
            ),
            signaling: InMemorySignalingClient(hub: signalingHub),
            inMemoryPeerNetwork: peerNetwork,
            enableSTUN: false,
            autoLANBridgeRouterFactory: { cfg in
                let ethCfg = try #require(cfg.ports.first)
                return AppleTalkRouter(
                    config: cfg,
                    ports: [EtherTalkRouterPort(config: ethCfg, device: hostADev, mac: hostAMac, probeCount: 2, probeInterval: .milliseconds(5))]
                )
            },
            autoLANBridgeSoftSeedTimeout: .milliseconds(60)
        )

        let managerB = P2PManager(
            identity: idB,
            trustStore: storeB,
            config: P2PNodeConfig(
                displayName: "PeerB-Server",
                zoneName: "RemoteFriend",
                visibility: .unlisted,
                powDifficulty: 4,
                autoLANBridge: P2PAutoLANBridgeConfig(enabled: false)
            ),
            signaling: InMemorySignalingClient(hub: signalingHub),
            inMemoryPeerNetwork: peerNetwork,
            enableSTUN: false
        )

        // Host a real AFPServerCore directly on standalone Peer B's P2PAppleTalkService!
        let shareDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-p2p-standalone-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: shareDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: shareDir) }
        try Data("Hello from standalone Peer B!".utf8)
            .write(to: shareDir.appendingPathComponent("HelloFromPeerB.txt"))

        let serverCfg = AFPServerConfig(
            serverName: "PeerB-Server",
            interface: "p2p",
            localNode: idB.defaultVirtualNode,
            network: idB.defaultVirtualNetwork,
            enableAppleTalk: true,
            enableTCP: false,
            allowGuest: true
        )
        let volume = LocalFilesystemVolume(name: "P2PShare", volumeID: 1, rootPath: shareDir, readOnly: false)
        let peerBIO = managerB.datagramService
        let afpServer = try await AFPServerCore(
            config: serverCfg,
            volumes: [volume],
            ioFactory: { peerBIO }
        )
        let afpServerTask = Task { _ = try? await afpServer.start() }
        await afpServer.waitUntilListening()
        defer {
            afpServerTask.cancel()
            Task { await afpServer.stop() }
        }

        await managerA.start()
        await managerB.start()
        defer {
            Task {
                await managerA.stop()
                await managerB.stop()
            }
        }

        // Wait for Host A's auto-bridge to seed HomeLAN AND learn Peer B's standalone
        // control announcement ("RemoteFriend") over the reliable "ctrl" channel.
        var converged = false
        let convDeadline = ContinuousClock.now + patience
        while ContinuousClock.now < convDeadline {
            if let snap = await managerA.activeBridgeRouterSnapshot() {
                let hasLocal = snap.ports.contains { $0.id == "en0" && $0.isSeeded }
                let hasRemoteZone = snap.zones.contains { $0.zoneName == "RemoteFriend" }
                if hasLocal && hasRemoteZone {
                    converged = true
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(converged, "Host A auto-bridge must learn standalone Peer B's zone 'RemoteFriend' from ctrl route sync")

        // Boot a simulated local Classic Mac on Host A's LAN via real AARP + ZIP GetNetInfo/GetZoneList
        let localMacService = LocalAppleTalkService(device: classicMacDev, mac: classicMac)
        let (localMacAT, localDisc) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "en0",
            io: localMacService,
            replySocket: 0x26,
            fetchZoneList: true,
            probeTimeout: .seconds(2),
            queryTimeout: .seconds(2)
        )
        #expect(localDisc.myZone == "HomeLAN")
        #expect(localDisc.zones.contains("RemoteFriend"), "Local Classic Mac must see standalone Peer B's zone via ZIP GetZoneList")

        let routerAddr = try #require(localDisc.router?.address)

        // Classic Mac sends NBP BrRq for =:AFPServer@RemoteFriend to Host A's auto-started router
        // -> Host A routes as NBP FwdReq (fn=4) to Peer B
        // -> Peer B P2PAppleTalkService rewrites FwdReq -> LkUp (fn=2)
        // -> Peer B ASPServer matches localZoneName() == "RemoteFriend" and replies LkUp-Reply!
        let brRq = NBPBuilder.broadcastRequestPacket(
            object: "=",
            type: "AFPServer",
            zone: "RemoteFriend",
            id: 0x42,
            address: AppleTalkAddress(network: localMacAT.network, node: localMacAT.node, socket: 0x26)
        )
        try await localMacService.sendDDP(
            destination: AppleTalkAddress(network: routerAddr.network, node: routerAddr.node, socket: NBPConstants.nisSocket),
            sourceSocket: 0x26,
            protocolType: DDPConstants.protocolNBP,
            payload: brRq
        )

        var discoveredPeerB: AppleTalkAddress?
        let nbpDeadline = ContinuousClock.now + patience
        while ContinuousClock.now < nbpDeadline && discoveredPeerB == nil {
            let nextPkt = try await withThrowingTaskGroup(of: AppleTalkDatagram?.self) { group in
                group.addTask { try await localMacService.readDDP() }
                group.addTask {
                    try await Task.sleep(for: .milliseconds(300))
                    return nil
                }
                let first = try await group.next() ?? nil
                group.cancelAll()
                return first
            }
            if let pkt = nextPkt,
               pkt.protocolType == DDPConstants.protocolNBP,
               let match = NBPParser.parseLookupReply(pkt.payload).first(where: { $0.object == "PeerB-Server" && $0.type == "AFPServer" }) {
                discoveredPeerB = AppleTalkAddress(network: match.network, node: match.node, socket: match.socket)
            }
        }
        #expect(discoveredPeerB != nil, "Classic Mac must discover standalone Peer B's AFPServerCore across auto soft-seed bridge")
    }
}
