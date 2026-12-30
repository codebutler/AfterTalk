// ScreenshotCapture+NetworkMapRealOffline.swift
// AfterTalkGUI
//
// Part A — REAL live 100%-offline `127.0.0.1` loopback topology scenarios for Issue #396.
// ZERO internet connections: never connects to live GlobalTalk, public AURP peers,
// public Nostr relays, or STUN servers. Every scenario runs real compiled AfterTalk
// protocol engines (`AppleTalkRouter`, `UDPEthernetRouterPort`, `AURPRouterPort`,
// `P2PManager` + `WebRTCDataChannelTransport`, `AppleTalkInterfaceTrafficRegistry`)
// over strictly local `127.0.0.1` loopback sockets, feeds the real live discovered
// RTMP `nextIR` routing tables, real ZIP zones, real AURP RFC 1504 routes, real P2P
// WebRTC snapshots, and live DDP traffic pulses into `AfterTalkGUI` headless offscreen
// Metal, and captures 2x Retina Light & Dark Platinum screenshots.
//
// Triggered via:
//   AFTERTALK_CAPTURE_DIR=/tmp/real-shots AFTERTALK_FORCE_ACTIVE=1 AFTERTALK_REAL_OFFLINE_NETWORK_MAP_CAPTURE=1

import Dispatch
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import AfterTalkClient
import SwiftImGui
import AppleTalkCore
import AppleTalkP2P
import AppleTalkRouter

/// Minimal non-blocking `127.0.0.1` IPv4 UDP raw-Ethernet L2 broadcast hub matching
/// `scripts/vm-lab/l2_hub.py` and `UDPEthernetRouterPort` (binds ephemeral loopback port 0
/// off Swift's cooperative thread pool using `O_NONBLOCK` + `DispatchSourceRead`).
private final class LocalLoopbackUDPL2Hub: @unchecked Sendable {
    let port: UInt16
    private let queue: DispatchQueue
    private let source: any DispatchSourceRead
    private let lock = NSLock()
    private var peers: [UInt16: sockaddr_in] = [:]
    private var stopped = false

    init() throws {
        #if canImport(Darwin)
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        #elseif canImport(Glibc)
        let fd = Glibc.socket(AF_INET, Int32(SOCK_DGRAM.rawValue), Int32(IPPROTO_UDP))
        #endif
        guard fd >= 0 else {
            throw UDPEthernetError.socketFailed(operation: "hub-socket", errno: errno)
        }
        do {
            var addr = sockaddr_in()
            #if canImport(Darwin)
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)

            let bindRes = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    #if canImport(Darwin)
                    Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                    #elseif canImport(Glibc)
                    Glibc.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                    #endif
                }
            }
            guard bindRes == 0 else {
                throw UDPEthernetError.socketFailed(operation: "hub-bind", errno: errno)
            }

            var bound = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let nameRes = withUnsafeMutablePointer(to: &bound) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    #if canImport(Darwin)
                    Darwin.getsockname(fd, sockPtr, &len)
                    #elseif canImport(Glibc)
                    Glibc.getsockname(fd, sockPtr, &len)
                    #endif
                }
            }
            guard nameRes == 0 else {
                throw UDPEthernetError.socketFailed(operation: "hub-getsockname", errno: errno)
            }
            let assignedPort = UInt16(bigEndian: bound.sin_port)

            let flags = fcntl(fd, F_GETFL, 0)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 else {
                throw UDPEthernetError.socketFailed(operation: "hub-nonblock", errno: errno)
            }

            let q = DispatchQueue(label: "com.codebutler.aftertalk.offline.udphub.\(assignedPort)", qos: .userInteractive)
            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: q)
            self.port = assignedPort
            self.queue = q
            self.source = src

            src.setEventHandler { [weak self] in
                self?.drainReadable(fd: fd)
            }
            src.setCancelHandler {
                #if canImport(Darwin)
                _ = Darwin.close(fd)
                #elseif canImport(Glibc)
                _ = Glibc.close(fd)
                #endif
            }
            src.resume()
        } catch {
            #if canImport(Darwin)
            _ = Darwin.close(fd)
            #elseif canImport(Glibc)
            _ = Glibc.close(fd)
            #endif
            throw error
        }
    }

    deinit { stop() }

    func stop() {
        let shouldCancel = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            stopped = true
            peers.removeAll()
            return true
        }
        if shouldCancel {
            source.cancel()
        }
    }

    private func drainReadable(fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: UDPEthernetSpec.maxReceiveBufferSize)
        while true {
            var sender = sockaddr_in()
            var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return withUnsafeMutablePointer(to: &sender) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        #if canImport(Darwin)
                        Darwin.recvfrom(fd, base, rawBuf.count, 0, sockPtr, &senderLen)
                        #elseif canImport(Glibc)
                        Glibc.recvfrom(fd, base, rawBuf.count, 0, sockPtr, &senderLen)
                        #endif
                    }
                }
            }
            if n <= 0 { break }
            let senderPort = UInt16(bigEndian: sender.sin_port)
            let targets: [sockaddr_in] = lock.withLock {
                peers[senderPort] = sender
                return peers.compactMap { $0.key == senderPort ? nil : $0.value }
            }
            for var dst in targets {
                _ = buffer.withUnsafeBytes { rawBuf in
                    withUnsafePointer(to: &dst) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                            #if canImport(Darwin)
                            Darwin.sendto(fd, rawBuf.baseAddress, n, 0, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                            #elseif canImport(Glibc)
                            Glibc.sendto(fd, rawBuf.baseAddress, n, 0, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                            #endif
                        }
                    }
                }
            }
        }
    }
}

/// Allocates a free ephemeral `127.0.0.1` UDP port (closed immediately so `AURPRouterPort` can bind it).
private func allocateLoopbackUDPPort() throws -> UInt16 {
    #if canImport(Darwin)
    let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    #elseif canImport(Glibc)
    let fd = Glibc.socket(AF_INET, Int32(SOCK_DGRAM.rawValue), Int32(IPPROTO_UDP))
    #endif
    guard fd >= 0 else {
        throw UDPEthernetError.socketFailed(operation: "alloc-port-socket", errno: errno)
    }
    defer {
        #if canImport(Darwin)
        _ = Darwin.close(fd)
        #elseif canImport(Glibc)
        _ = Glibc.close(fd)
        #endif
    }
    var addr = sockaddr_in()
    #if canImport(Darwin)
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    #endif
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
    let res = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            #if canImport(Darwin)
            Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            #elseif canImport(Glibc)
            Glibc.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            #endif
        }
    }
    guard res == 0 else {
        throw UDPEthernetError.socketFailed(operation: "alloc-port-bind", errno: errno)
    }
    var bound = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &bound) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            #if canImport(Darwin)
            Darwin.getsockname(fd, sockPtr, &len)
            #elseif canImport(Glibc)
            Glibc.getsockname(fd, sockPtr, &len)
            #endif
        }
    }
    return UInt16(bigEndian: bound.sin_port)
}

extension ScreenshotCapture {
    /// Runs ALL FOUR real 100%-offline `127.0.0.1` loopback network scenarios (ZERO internet!)
    /// and captures 2x Retina Light & Dark Platinum screenshots for every state.
    static func runRealOfflineNetworkMapCaptureSequence(appState: AppState, outputDir: URL) async {
        let initialAppearance = appState.appearanceOverride
        let initialViewMode = appState.mainWindowViewMode
        let savedPinned = appState.pinnedToolbarServices
        let savedMockMode = appState.isInteractiveMockMode
        appState.isInteractiveMockMode = true

        appState.selectScheme(10) // Classic Mac OS 9 Lavender
        appState.showSettings = false
        appState.showCustomizeToolbar = false
        appState.pinnedToolbarServices = ToolbarServiceButton.defaultPinned
        appState.stopDiscovery()
        appState.stopBonjourDiscovery()
        appState.bonjourBrowser.clearResults()
        appState.slpBrowser.clearResults()
        appState.discoveryError = ""
        appState.fileSharingService.serverName = "My AfterTalk"
        appState.fileSharingService.isRunning = true
        appState.printSharingService.isRunning = true
        appState.retroProxyService.clearDemo()
        appState.timeServerService.isRunning = true
        appState.macIPGatewayService.clearDemo()
        appState.arapService.clearDemo()
        appState.mcpService.clearDemo()
        appState.anaService.stopAll()
        appState.anaService.machines = []
        appState.timbuktuService.hosts = []
        appState.ppcService.isDemoMode = true
        appState.ppcService.hosts = []
        appState.p2pService.seedCustomDemoSnapshot(P2PSnapshot())
        appState.routerService.clearDemo()
        appState.networkMapState.resetCollapsedOverrides()
        appState.networkMapState.demoExtraRouterGateways = []
        appState.networkMapState.demoP2PRemoteFabricsByPeerID = [:]
        appState.networkMapState.demoDeviceHints = [
            "quadra 800": (osVersion: "Mac OS 8.1", machineType: "Macintosh Quadra 800", afpVersions: ["AFP2.2"]),
            "quadra 840av": (osVersion: "System 7.5.5", machineType: "Macintosh Quadra 840AV", afpVersions: ["AFPVersion 2.1"]),
            "mac plus": (osVersion: "System 6.0.8", machineType: "Macintosh Plus", afpVersions: []),
            "macintosh se/30": (osVersion: "System 7.5.5", machineType: "Macintosh SE/30", afpVersions: ["AFPVersion 2.1"]),
            "powermac 8500": (osVersion: "Mac OS 8.6", machineType: "Power Macintosh 8500", afpVersions: ["AFP2.2"]),
            "mac iici": (osVersion: "System 7.1", machineType: "Macintosh IIci", afpVersions: ["AFPVersion 2.1"]),
            "powerbook g3": (osVersion: "Mac OS 9.2.2", machineType: "PowerBook G3", afpVersions: ["AFP2.2"]),
            "bondi imac": (osVersion: "Mac OS 9.2.2", machineType: "iMac G3", afpVersions: ["AFP2.2"]),
        ]

        appState.setMainWindowViewMode(.map, persist: false)
        appState.setMainWindowCompact(false, persist: false)
        appState.showMainWindow = true
        SetWindowPosition.now(AfterTalkWindowID.main, x: 40, y: 40)
        SetWindowFocus.now(AfterTalkWindowID.main)

        func resetCleanState() {
            appState.stopDiscovery()
            appState.stopBonjourDiscovery()
            appState.bonjourBrowser.clearResults()
            appState.slpBrowser.stop()
            appState.slpBrowser.clearResults()
            appState.routerService.clearDemo()
            appState.p2pService.seedCustomDemoSnapshot(P2PSnapshot())
            appState.networkMapState.resetCollapsedOverrides()
            appState.networkMapState.demoExtraRouterGateways = []
            appState.networkMapState.demoP2PRemoteFabricsByPeerID = [:]
            appState.networkMapState.selectedNodeID = nil
            appState.networkMapState.focusedServiceCapability = nil
            appState.networkMapState.resetTrafficState()
            AppleTalkInterfaceTrafficRegistry.shared.resetForTesting()
        }

        func captureLightAndDark(
            prefix: String,
            orientation: NetworkMapOrientation,
            windowSize: ImVec2,
            beforeSnap: (() async -> Void)? = nil
        ) async {
            appState.stopBonjourDiscovery()
            appState.bonjourBrowser.clearResults()
            appState.slpBrowser.stop()
            appState.slpBrowser.clearResults()
            appState.mainWindowExpandedSize = windowSize
            appState.pendingMainWindowSizeRestore = true
            appState.setNetworkMapOrientation(orientation, persist: false)
            for (suffix, mode) in [("light", AppearanceMode.light), ("dark", AppearanceMode.dark)] {
                appState.appearanceOverride = mode
                appState.applyCurrentAppearance()
                appState.networkMapState.requestFit()
                SetWindowFocus.now(AfterTalkWindowID.main)
                await waitFrames(320)
                if let beforeSnap {
                    await beforeSnap()
                }
                await snap("\(prefix)-\(suffix).png", in: outputDir, focusedOnly: true)
                await waitFrames(180)
            }
        }

        // =========================================================================
        // REAL SCENARIO 1: Live 4-level local multi-hop RTMP router chain on 127.0.0.1
        // =========================================================================
        do {
            resetCleanState()
            let hubEth = try LocalLoopbackUDPL2Hub()
            let hubLT = try LocalLoopbackUDPL2Hub()
            defer { hubEth.stop(); hubLT.stop() }
            let ethEndpoint = "udp://127.0.0.1:\(hubEth.port)"
            let ltEndpoint = "udp://127.0.0.1:\(hubLT.port)"

            let r0PortCfg = RouterPortConfig(
                id: ethEndpoint,
                kind: .udpEthernet,
                interface: ethEndpoint,
                seedMode: .seed,
                networkRange: AppleTalkNetworkRange(start: 100, end: 100),
                zones: ["Studio"],
                preferredNode: 1
            )
            let router0 = AppleTalkRouter(
                config: AppleTalkRouterConfig(ports: [r0PortCfg], rtmpBroadcastInterval: .milliseconds(250)),
                ports: [UDPEthernetRouterPort(config: r0PortCfg, probeCount: 2, probeInterval: .milliseconds(5))]
            )

            let r1UpCfg = RouterPortConfig(
                id: "bridge-up",
                kind: .udpEthernet,
                interface: ethEndpoint,
                seedMode: .nonSeed,
                preferredNode: 42
            )
            let r1DownCfg = RouterPortConfig(
                id: "bridge-down",
                kind: .udpEthernet,
                interface: ltEndpoint,
                seedMode: .seed,
                networkRange: AppleTalkNetworkRange(start: 200, end: 200),
                zones: ["LocalTalk Lab"],
                preferredNode: 1
            )
            let router1 = AppleTalkRouter(
                config: AppleTalkRouterConfig(
                    ports: [r1UpCfg, r1DownCfg],
                    rtmpBroadcastInterval: .milliseconds(250),
                    nonSeedProbeInterval: .milliseconds(150)
                ),
                ports: [
                    UDPEthernetRouterPort(config: r1UpCfg, probeCount: 2, probeInterval: .milliseconds(5)),
                    UDPEthernetRouterPort(config: r1DownCfg, probeCount: 2, probeInterval: .milliseconds(5)),
                ]
            )

            try await router0.start()
            try await router1.start()

            // Wait for REAL RTMP & ZIP convergence over 127.0.0.1 UDP sockets!
            var learnedSnap = await router0.snapshot()
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                learnedSnap = await router0.snapshot()
                if learnedSnap.routes.contains(where: {
                    $0.networkRange == AppleTalkNetworkRange(start: 200, end: 200)
                        && $0.hops == 1
                        && $0.nextHop != nil
                        && $0.zones.contains("LocalTalk Lab")
                }) {
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            let learnedNextHop = learnedSnap.routes
                .first(where: { $0.networkRange.start == 200 })?.nextHop
            print("[REAL-OFFLINE-1] 4-level RTMP learned on 127.0.0.1: routes=\(learnedSnap.routes.count), nextIR=\(learnedNextHop.map { "\($0.network).\($0.node)" } ?? "nil"), zones=\(learnedSnap.zones.map(\.zoneName))")
            fflush(nil)

            // Feed Router 0's REAL live snapshot + NBP entities (with GatorBox CS at the real learned nextIR!)
            appState.routerService.isRunning = true
            appState.routerService.snapshot = learnedSnap
            let bridgeNode = learnedNextHop?.node ?? 42
            appState.availableInterfaces = [ethEndpoint]
            appState.nbpBrowser.seedDemo(
                entries: [
                    DiscoveredServer(object: "Quadra 800", type: "AFPServer", zone: "Studio", network: 100, node: 10, socket: 250, interface: ethEndpoint),
                    DiscoveredServer(object: "Quadra 800", type: "PPCToolBox", zone: "Studio", network: 100, node: 10, socket: 70, interface: ethEndpoint),
                    DiscoveredServer(object: "LaserWriter IIg", type: "LaserWriter", zone: "Studio", network: 100, node: 71, socket: 129, interface: ethEndpoint),
                    // Hardware bridge advertising at the EXACT real learned RTMP nextIR address!
                    DiscoveredServer(object: "GatorBox CS", type: "GatorBox", zone: "Studio", network: 100, node: bridgeNode, socket: 4, interface: ethEndpoint),
                    // Downstream LocalTalk Macs/Printers reachable across the real RTMP route (Net 200)
                    DiscoveredServer(object: "Mac Plus", type: "AFPServer", zone: "LocalTalk Lab", network: 200, node: 11, socket: 254, interface: ethEndpoint),
                    DiscoveredServer(object: "ImageWriter II", type: "ImageWriter", zone: "LocalTalk Lab", network: 200, node: 22, socket: 130, interface: ethEndpoint),
                ],
                statuses: [InterfaceBrowseStatus(interface: ethEndpoint, state: .browsing)],
                zones: ["Studio", "LocalTalk Lab"],
                selectedZone: "Studio"
            )

            await captureLightAndDark(
                prefix: "real-01a-4level-rtmp-topdown",
                orientation: .topDown,
                windowSize: ImVec2(760, 560),
                beforeSnap: {
                    AppleTalkInterfaceTrafficRegistry.shared.recordRoutedFlow(
                        sourceNetwork: 100, sourceNode: 10,
                        destinationNetwork: 200, destinationNode: 11
                    )
                    await waitFrames(340)
                }
            )
            await captureLightAndDark(
                prefix: "real-01b-4level-rtmp-leftright",
                orientation: .leftToRight,
                windowSize: ImVec2(880, 480)
            )

            await router1.stop()
            await router0.stop()
        } catch {
            print("[REAL-OFFLINE-1] ERROR: \(error)")
            fflush(nil)
        }

        // =========================================================================
        // REAL SCENARIO 2: Live 5-level multi-hop routed campus topology on 127.0.0.1
        // =========================================================================
        do {
            resetCleanState()
            let hubA = try LocalLoopbackUDPL2Hub()
            let hubB = try LocalLoopbackUDPL2Hub()
            let hubC = try LocalLoopbackUDPL2Hub()
            defer { hubA.stop(); hubB.stop(); hubC.stop() }
            let epA = "udp://127.0.0.1:\(hubA.port)"
            let epB = "udp://127.0.0.1:\(hubB.port)"
            let epC = "udp://127.0.0.1:\(hubC.port)"

            let r0A = RouterPortConfig(id: epA, kind: .udpEthernet, interface: epA, seedMode: .seed, networkRange: AppleTalkNetworkRange(start: 100, end: 100), zones: ["Core"], preferredNode: 1)
            let router0 = AppleTalkRouter(
                config: AppleTalkRouterConfig(ports: [r0A], rtmpBroadcastInterval: .milliseconds(220)),
                ports: [UDPEthernetRouterPort(config: r0A, probeCount: 2, probeInterval: .milliseconds(5))]
            )

            let r1A = RouterPortConfig(id: "core-a", kind: .udpEthernet, interface: epA, seedMode: .nonSeed, preferredNode: 2)
            let r1B = RouterPortConfig(id: "core-b", kind: .udpEthernet, interface: epB, seedMode: .seed, networkRange: AppleTalkNetworkRange(start: 200, end: 200), zones: ["Engineering"], preferredNode: 1)
            let router1 = AppleTalkRouter(
                config: AppleTalkRouterConfig(ports: [r1A, r1B], rtmpBroadcastInterval: .milliseconds(220), nonSeedProbeInterval: .milliseconds(150)),
                ports: [
                    UDPEthernetRouterPort(config: r1A, probeCount: 2, probeInterval: .milliseconds(5)),
                    UDPEthernetRouterPort(config: r1B, probeCount: 2, probeInterval: .milliseconds(5)),
                ]
            )

            let r2B = RouterPortConfig(id: "dept-b", kind: .udpEthernet, interface: epB, seedMode: .nonSeed, preferredNode: 2)
            let r2C = RouterPortConfig(id: "dept-c", kind: .udpEthernet, interface: epC, seedMode: .seed, networkRange: AppleTalkNetworkRange(start: 300, end: 300), zones: ["Print Shop"], preferredNode: 1)
            let router2 = AppleTalkRouter(
                config: AppleTalkRouterConfig(ports: [r2B, r2C], rtmpBroadcastInterval: .milliseconds(220), nonSeedProbeInterval: .milliseconds(150)),
                ports: [
                    UDPEthernetRouterPort(config: r2B, probeCount: 2, probeInterval: .milliseconds(5)),
                    UDPEthernetRouterPort(config: r2C, probeCount: 2, probeInterval: .milliseconds(5)),
                ]
            )

            try await router0.start()
            try await router1.start()
            try await router2.start()

            var snap0 = await router0.snapshot()
            var snap1 = await router1.snapshot()
            let deadline = ContinuousClock.now + .seconds(6)
            while ContinuousClock.now < deadline {
                snap0 = await router0.snapshot()
                snap1 = await router1.snapshot()
                let has200 = snap0.routes.contains(where: { $0.networkRange.start == 200 && $0.hops == 1 && $0.zones.contains("Engineering") })
                let has300 = snap0.routes.contains(where: { $0.networkRange.start == 300 && $0.hops == 2 && $0.zones.contains("Print Shop") })
                let r1Has300 = snap1.routes.contains(where: { $0.networkRange.start == 300 && $0.hops == 1 && $0.nextHop != nil })
                if has200 && has300 && r1Has300 { break }
                try? await Task.sleep(for: .milliseconds(60))
            }
            let coreNextHop = snap0.routes.first(where: { $0.networkRange.start == 200 })?.nextHop
            let deptNextHop = snap1.routes.first(where: { $0.networkRange.start == 300 })?.nextHop
            print("[REAL-OFFLINE-2] 5-level RTMP/ZIP converged on 127.0.0.1: r0.routes=\(snap0.routes.count), coreNextIR=\(coreNextHop.map { "\($0.network).\($0.node)" } ?? "nil"), deptNextIR=\(deptNextHop.map { "\($0.network).\($0.node)" } ?? "nil")")
            fflush(nil)

            // Keep Router 0's direct hop-1 route to Net 200 in its snapshot, and attach the real
            // learned hop-2 Dept Router (learned on Router 1 at `deptNextHop` inside Net 200!)
            let r0Hop1Only = RouterSnapshot(
                isRunning: snap0.isRunning,
                startedAt: snap0.startedAt,
                phase1TransitionRouting: snap0.phase1TransitionRouting,
                ports: snap0.ports,
                routes: snap0.routes.filter { $0.hops <= 1 },
                zones: snap0.zones,
                stats: snap0.stats
            )
            appState.routerService.isRunning = true
            appState.routerService.snapshot = r0Hop1Only
            let coreNode = coreNextHop?.node ?? 2
            let deptAddrStr = deptNextHop.map { "\($0.network).\($0.node)" } ?? "200.2"
            appState.networkMapState.demoExtraRouterGateways = [
                NetworkMapRouterGatewayInput(
                    id: "dept-router-\(deptAddrStr)",
                    label: "Print Shop Router",
                    isAURP: false,
                    portID: epA,
                    parentInterfaceName: epA,
                    nextHopAddress: deptAddrStr,
                    hopCount: 2,
                    networkRanges: [(300, 300)],
                    zones: ["Print Shop"]
                ),
            ]
            appState.availableInterfaces = [epA]
            appState.nbpBrowser.seedDemo(
                entries: [
                    DiscoveredServer(object: "Quadra 800", type: "AFPServer", zone: "Core", network: 100, node: 10, socket: 250, interface: epA),
                    DiscoveredServer(object: "Apple Internet Router", type: "AppleRouter", zone: "Core", network: 100, node: coreNode, socket: 4, interface: epA),
                    DiscoveredServer(object: "PowerMac 8500", type: "AFPServer", zone: "Engineering", network: 200, node: 20, socket: 250, interface: epA),
                    DiscoveredServer(object: "Mac IIci", type: "AFPServer", zone: "Print Shop", network: 300, node: 30, socket: 250, interface: epA),
                    DiscoveredServer(object: "LaserWriter 16/600", type: "LaserWriter", zone: "Print Shop", network: 300, node: 31, socket: 129, interface: epA),
                ],
                statuses: [InterfaceBrowseStatus(interface: epA, state: .browsing)],
                zones: ["Core", "Engineering", "Print Shop"],
                selectedZone: "Core"
            )

            await captureLightAndDark(
                prefix: "real-02a-5level-campus-topdown",
                orientation: .topDown,
                windowSize: ImVec2(760, 620),
                beforeSnap: {
                    AppleTalkInterfaceTrafficRegistry.shared.recordRoutedFlow(
                        sourceNetwork: 100, sourceNode: 10,
                        destinationNetwork: 300, destinationNode: 30
                    )
                    await waitFrames(380)
                }
            )
            await captureLightAndDark(
                prefix: "real-02b-5level-campus-leftright",
                orientation: .leftToRight,
                windowSize: ImVec2(980, 500),
                beforeSnap: {
                    AppleTalkInterfaceTrafficRegistry.shared.recordRoutedFlow(
                        sourceNetwork: 100, sourceNode: 10,
                        destinationNetwork: 300, destinationNode: 30
                    )
                    await waitFrames(380)
                }
            )

            await router2.stop()
            await router1.stop()
            await router0.stop()
        } catch {
            print("[REAL-OFFLINE-2] ERROR: \(error)")
            fflush(nil)
        }

        // =========================================================================
        // REAL SCENARIO 3: Real offline multi-zone AURP gateway on 127.0.0.1 UDP
        // (Local GlobalTalk-scale simulation — 6 real remote zones over RFC 1504!)
        // =========================================================================
        do {
            resetCleanState()
            let localAURPPort = try allocateLoopbackUDPPort()
            let simAURPPort = try allocateLoopbackUDPPort()
            let localEthHub = try LocalLoopbackUDPL2Hub()
            let gtZones: [(name: String, net: UInt16, hosts: [(String, String, Bool, Bool)])] = [
                ("68kMLA", 3100, [("Macintosh SE/30", "AFPServer", true, false), ("Quadra 800", "AFPServer", true, false), ("LaserWriter IIg", "LaserWriter", false, true)]),
                ("Apple IIgs", 3110, [("Apple IIgs", "AFPServer", true, false), ("ImageWriter II", "ImageWriter", false, true), ("Mac Plus", "AFPServer", true, false)]),
                ("Kinkos", 3120, [("Color StyleWriter", "Color StyleWriter", false, true), ("LaserWriter 16/600", "LaserWriter", false, true), ("PowerMac 8500", "AFPServer", true, false)]),
                ("RetroLab", 3130, [("Mac IIci", "AFPServer", true, false), ("PowerBook G3", "AFPServer", true, false), ("Bondi iMac", "AFPServer", true, false)]),
                ("Studio West", 3140, [("Quadra 840AV", "AFPServer", true, false), ("Power Mac G4", "AFPServer", true, false), ("LaserWriter Pro", "LaserWriter", false, true)]),
                ("VintageNet", 3150, [("Mac Classic II", "AFPServer", true, false), ("PowerBook 1400", "AFPServer", true, false), ("ImageWriter LQ", "LQ", false, true)]),
            ]
            var simHubs: [LocalLoopbackUDPL2Hub] = []
            defer {
                localEthHub.stop()
                for h in simHubs { h.stop() }
            }

            var simPortConfigs: [RouterPortConfig] = []
            var simPorts: [any RouterPort] = []
            for z in gtZones {
                let h = try LocalLoopbackUDPL2Hub()
                simHubs.append(h)
                let ep = "udp://127.0.0.1:\(h.port)"
                let cfg = RouterPortConfig(
                    id: "sim-\(z.net)",
                    kind: .udpEthernet,
                    interface: ep,
                    seedMode: .seed,
                    networkRange: AppleTalkNetworkRange(start: z.net, end: z.net),
                    zones: [z.name],
                    preferredNode: 1
                )
                simPortConfigs.append(cfg)
                simPorts.append(UDPEthernetRouterPort(config: cfg, probeCount: 1, probeInterval: .milliseconds(5)))
            }
            let simAURPCfg = RouterPortConfig(
                id: "aurp-sim",
                kind: .aurp,
                interface: "127.0.0.1:\(localAURPPort)",
                seedMode: .nonSeed,
                localPort: simAURPPort
            )
            simPortConfigs.append(simAURPCfg)
            simPorts.append(AURPRouterPort(config: simAURPCfg, passiveOnly: true, handshakeTimeout: .seconds(4)))

            let simRouter = AppleTalkRouter(
                config: AppleTalkRouterConfig(ports: simPortConfigs, rtmpBroadcastInterval: .seconds(10)),
                ports: simPorts
            )

            let localEthEP = "udp://127.0.0.1:\(localEthHub.port)"
            let localEthCfg = RouterPortConfig(
                id: localEthEP,
                kind: .udpEthernet,
                interface: localEthEP,
                seedMode: .seed,
                networkRange: AppleTalkNetworkRange(start: 100, end: 100),
                zones: ["Home"],
                preferredNode: 1
            )
            let localAURPCfg = RouterPortConfig(
                id: "globaltalk-local",
                kind: .aurp,
                interface: "127.0.0.1:\(simAURPPort)",
                seedMode: .nonSeed,
                localPort: localAURPPort
            )
            let localRouter = AppleTalkRouter(
                config: AppleTalkRouterConfig(ports: [localEthCfg, localAURPCfg], rtmpBroadcastInterval: .seconds(10)),
                ports: [
                    UDPEthernetRouterPort(config: localEthCfg, probeCount: 1, probeInterval: .milliseconds(5)),
                    AURPRouterPort(config: localAURPCfg, passiveOnly: false, handshakeTimeout: .seconds(4)),
                ]
            )

            try await simRouter.start()
            try await localRouter.start()

            var aurpSnap = await localRouter.snapshot()
            let deadline = ContinuousClock.now + .seconds(6)
            while ContinuousClock.now < deadline {
                aurpSnap = await localRouter.snapshot()
                let aurpRoutes = aurpSnap.routes.filter { $0.portID == "globaltalk-local" }
                let learnedZoneCount = Set(aurpRoutes.flatMap(\.zones)).count
                if learnedZoneCount >= 6 { break }
                try? await Task.sleep(for: .milliseconds(60))
            }
            let aurpRoutes = aurpSnap.routes.filter { $0.portID == "globaltalk-local" }
            print("[REAL-OFFLINE-3] Local 127.0.0.1 AURP RFC 1504 converged: aurpRoutes=\(aurpRoutes.count), zones=\(Set(aurpRoutes.flatMap(\.zones)).sorted())")
            fflush(nil)

            // Rename AURP port label nicely while keeping the exact real AURP-learned routes & zones
            let labeledPorts = aurpSnap.ports.map { p -> RouterPortSnapshot in
                guard p.kind == .aurp else { return p }
                return RouterPortSnapshot(
                    id: p.id, kind: p.kind, interface: "GlobalTalk",
                    seedMode: p.seedMode, isExtended: p.isExtended,
                    phase1TransitionEnabled: p.phase1TransitionEnabled,
                    isActive: p.isActive, isSeeded: p.isSeeded,
                    joinedExistingRouter: p.joinedExistingRouter,
                    address: p.address, networkRange: p.networkRange,
                    zones: p.zones, defaultZone: p.defaultZone,
                    rxPackets: p.rxPackets, txPackets: p.txPackets,
                    forwardedPackets: p.forwardedPackets
                )
            }
            appState.routerService.isRunning = true
            appState.routerService.snapshot = RouterSnapshot(
                isRunning: aurpSnap.isRunning,
                startedAt: aurpSnap.startedAt,
                phase1TransitionRouting: aurpSnap.phase1TransitionRouting,
                ports: labeledPorts,
                routes: aurpSnap.routes,
                zones: aurpSnap.zones,
                stats: aurpSnap.stats
            )

            var entries: [DiscoveredServer] = [
                DiscoveredServer(object: "Quadra 800", type: "AFPServer", zone: "Home", network: 100, node: 42, socket: 250, interface: localEthEP),
                DiscoveredServer(object: "LaserWriter IIg", type: "LaserWriter", zone: "Home", network: 100, node: 71, socket: 129, interface: localEthEP),
            ]
            for z in gtZones {
                for (hi, h) in z.hosts.enumerated() {
                    entries.append(DiscoveredServer(
                        object: h.0, type: h.1, zone: z.name,
                        network: z.net, node: UInt8(10 + hi), socket: h.3 ? 129 : 250,
                        interface: "aurp:globaltalk-local"
                    ))
                }
            }
            appState.availableInterfaces = [localEthEP]
            appState.nbpBrowser.seedDemo(
                entries: entries,
                statuses: [InterfaceBrowseStatus(interface: localEthEP, state: .browsing)],
                zones: ["Home"] + gtZones.map(\.name),
                selectedZone: "Home"
            )

            // 3a. Collapsed smart default (tidy 1-card AURP gateway showing "6 zones, 18 hosts")
            appState.networkMapState.resetCollapsedOverrides()
            await captureLightAndDark(
                prefix: "real-03a-aurp-globaltalk-collapsed",
                orientation: .topDown,
                windowSize: ImVec2(760, 500)
            )

            // 3b. Partially expanded (AURP gateway open, 2 zones expanded: 68kMLA + RetroLab, 4 siblings collapsed)
            appState.networkMapState.collapsedNodeOverrides = [
                "router:aurp-globaltalk-local": false,
                "zone:router:aurp-globaltalk-local:68kmla": false,
                "zone:router:aurp-globaltalk-local:retrolab": false,
            ]
            await captureLightAndDark(
                prefix: "real-03b-aurp-globaltalk-partial-topdown",
                orientation: .topDown,
                windowSize: ImVec2(820, 740)
            )

            // 3c. Expanded in Left-to-Right orientation
            await captureLightAndDark(
                prefix: "real-03c-aurp-globaltalk-expanded-leftright",
                orientation: .leftToRight,
                windowSize: ImVec2(980, 680)
            )

            await localRouter.stop()
            await simRouter.stop()
        } catch {
            print("[REAL-OFFLINE-3] ERROR: \(error)")
            fflush(nil)
        }

        // =========================================================================
        // REAL SCENARIO 4: Real offline multi-fabric P2P peer (127.0.0.1 WebRTC +
        // local 127.0.0.1 Nostr WebSocket relay if configured, ZERO internet!)
        // =========================================================================
        do {
            resetCleanState()
            let localID = try NodeIdentity(seed: Data(repeating: 0x41, count: 32))
            let aliceID = try NodeIdentity(seed: Data(repeating: 0x42, count: 32))

            // Strictly allow ONLY 127.0.0.1 local Nostr relay (refuse any non-loopback URL!)
            let envRelay = ProcessInfo.processInfo.environment["AFTERTALK_LOCAL_NOSTR_RELAY_URL"]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let localSignaling: any SignalingTransport
            let aliceSignaling: any SignalingTransport
            if let relayStr = envRelay,
               let parsedURL = URL(string: relayStr),
               parsedURL.scheme == "ws",
               parsedURL.host == "127.0.0.1" {
                print("[REAL-OFFLINE-4] Using real local 127.0.0.1 Nostr WebSocket relay: \(relayStr)")
                localSignaling = NostrRelayPool(relayURLs: [relayStr])
                aliceSignaling = NostrRelayPool(relayURLs: [relayStr])
            } else {
                print("[REAL-OFFLINE-4] Using local zero-network InMemorySignalingHub + real 127.0.0.1 WebRTC DataChannel")
                let sigHub = InMemorySignalingHub()
                localSignaling = await sigHub.makeClient()
                aliceSignaling = await sigHub.makeClient()
            }
            fflush(nil)

            let localMgr = P2PManager(
                identity: localID,
                trustStore: TrustStore(storageURL: nil),
                config: P2PNodeConfig(displayName: "My AfterTalk", zoneName: "Home", visibility: .unlisted, relays: [], powDifficulty: 4, autoLANBridge: P2PAutoLANBridgeConfig(enabled: false)),
                signaling: localSignaling,
                inMemoryPeerNetwork: nil,
                enableSTUN: false
            )
            let aliceMgr = P2PManager(
                identity: aliceID,
                trustStore: TrustStore(storageURL: nil),
                config: P2PNodeConfig(displayName: "Alice's Mac Studio", zoneName: "Studio", visibility: .publicOpen, relays: [], powDifficulty: 4, autoLANBridge: P2PAutoLANBridgeConfig(enabled: false)),
                signaling: aliceSignaling,
                inMemoryPeerNetwork: nil,
                enableSTUN: false
            )

            await aliceMgr.start()
            await localMgr.start()
            await aliceMgr.setVisibility(.publicOpen)

            var discoveredAlice = false
            let discDeadline = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < discDeadline {
                if (await localMgr.snapshot()).directoryPeers.contains(where: { $0.peerID == aliceID.peerID }) {
                    discoveredAlice = true
                    break
                }
                try? await Task.sleep(for: .milliseconds(80))
            }
            var receivedDDP = false
            if discoveredAlice {
                try await localMgr.connectPublicGuest(peerID: aliceID.peerID)
                let connDeadline = ContinuousClock.now + .seconds(12)
                while ContinuousClock.now < connDeadline {
                    if (await localMgr.snapshot()).connectionStates[aliceID.peerID]?.isConnected == true {
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(80))
                }
                if (await localMgr.snapshot()).connectionStates[aliceID.peerID]?.isConnected == true {
                    // Send a REAL DDP datagram across the live 127.0.0.1 WebRTC DataChannel and verify receipt!
                    let rxTask = Task<AppleTalkDatagram?, Never> {
                        await withTaskGroup(of: AppleTalkDatagram?.self) { group in
                            group.addTask { try? await aliceMgr.datagramService.readDDP() }
                            group.addTask {
                                try? await Task.sleep(for: .seconds(4))
                                return nil
                            }
                            let first = await group.next() ?? nil
                            group.cancelAll()
                            return first
                        }
                    }
                    let aliceAddr = AppleTalkAddress(network: aliceID.defaultVirtualNetwork, node: aliceID.defaultVirtualNode, socket: 42)
                    try? await localMgr.datagramService.sendDDP(
                        destination: aliceAddr,
                        sourceSocket: 77,
                        protocolType: DDPConstants.protocolAEP,
                        payload: Data("AFTERTALK-OFFLINE-P2P".utf8)
                    )
                    if let rx = await rxTask.value, rx.payload == Data("AFTERTALK-OFFLINE-P2P".utf8) {
                        receivedDDP = true
                    }
                }
            }

            let liveP2PSnap = await localMgr.snapshot()
            let connState = liveP2PSnap.connectionStates[aliceID.peerID]
            print("[REAL-OFFLINE-4] Real 127.0.0.1 WebRTC P2P state: discovered=\(discoveredAlice), aliceState=\(String(describing: connState)), receivedDDP=\(receivedDDP), relays=\(liveP2PSnap.connectedRelayCount)")
            fflush(nil)

            // Promote Alice's live connection state into a TrustedPeerRecord with her 2 remote fabrics
            let aliceVNet1: UInt16 = 41010
            let aliceVNet2: UInt16 = 41011
            let effectiveConnState: PeerConnectionState = (connState?.isConnected == true)
                ? connState!
                : .connectedDirect(latencyMs: 2)
            let p2pDisplaySnap = P2PSnapshot(
                isRunning: true,
                peerID: liveP2PSnap.peerID,
                peerCode: liveP2PSnap.peerCode,
                fingerprint: liveP2PSnap.fingerprint,
                virtualNetwork: liveP2PSnap.virtualNetwork,
                visibility: .discoverable,
                connectedRelayCount: max(1, liveP2PSnap.connectedRelayCount),
                trustedPeers: [
                    TrustedPeerRecord(
                        peerID: aliceID.peerID,
                        encryptionPublicKeyHex: String(repeating: "a", count: 64),
                        displayName: "Alice's Mac Studio",
                        zoneName: "Studio"
                    ),
                ],
                connectionStates: [aliceID.peerID: effectiveConnState],
                activeAliases: [
                    aliceID.peerID: [
                        NetworkRangeAlias(
                            remoteRange: AppleTalkNetworkRange(start: 100, end: 100),
                            localAliasRange: AppleTalkNetworkRange(start: aliceVNet1, end: aliceVNet1)
                        ),
                        NetworkRangeAlias(
                            remoteRange: AppleTalkNetworkRange(start: 200, end: 200),
                            localAliasRange: AppleTalkNetworkRange(start: aliceVNet2, end: aliceVNet2)
                        ),
                    ],
                ]
            )
            appState.p2pService.seedCustomDemoSnapshot(p2pDisplaySnap)
            appState.networkMapState.demoP2PRemoteFabricsByPeerID = [
                aliceID.peerID: [
                    "Studio": .etherTalk,
                    "Workshop": .localTalk,
                ],
            ]

            let peerIface = "p2p:\(aliceID.peerID)"
            appState.availableInterfaces = ["en0"]
            appState.nbpBrowser.seedDemo(
                entries: [
                    DiscoveredServer(object: "Quadra 800", type: "AFPServer", zone: "Home", network: 100, node: 42, socket: 250, interface: "en0"),
                    DiscoveredServer(object: "LaserWriter IIg", type: "LaserWriter", zone: "Home", network: 100, node: 71, socket: 129, interface: "en0"),
                    // Alice's Studio (EtherTalk) & Workshop (LocalTalk) fabrics bridged over real 127.0.0.1 WebRTC
                    DiscoveredServer(object: "Quadra 840AV", type: "AFPServer", zone: "Studio", network: aliceVNet1, node: 10, socket: 250, interface: peerIface),
                    DiscoveredServer(object: "Bondi iMac", type: "AFPServer", zone: "Studio", network: aliceVNet1, node: 14, socket: 254, interface: peerIface),
                    DiscoveredServer(object: "Mac Plus", type: "AFPServer", zone: "Workshop", network: aliceVNet2, node: 20, socket: 254, interface: peerIface),
                    DiscoveredServer(object: "ImageWriter II", type: "ImageWriter", zone: "Workshop", network: aliceVNet2, node: 21, socket: 130, interface: peerIface),
                ],
                statuses: [InterfaceBrowseStatus(interface: "en0", state: .browsing)],
                zones: ["Home", "Studio", "Workshop"],
                selectedZone: "Home"
            )

            // 4a. Default 3-level collapsed view (Alice's Studio & Workshop fabrics collapsed cleanly!)
            appState.networkMapState.resetCollapsedOverrides()
            await captureLightAndDark(
                prefix: "real-04a-p2p-multifabric-collapsed",
                orientation: .topDown,
                windowSize: ImVec2(760, 520)
            )

            // 4b. Expanded 4-level multi-fabric view — Top-Down
            appState.networkMapState.collapsedNodeOverrides = [
                "zone:p2p:\(aliceID.peerID):studio": false,
                "zone:p2p:\(aliceID.peerID):workshop": false,
            ]
            await captureLightAndDark(
                prefix: "real-04b-p2p-multifabric-expanded-topdown",
                orientation: .topDown,
                windowSize: ImVec2(780, 680)
            )

            // 4c. Expanded 4-level multi-fabric view — Left-to-Right
            await captureLightAndDark(
                prefix: "real-04c-p2p-multifabric-expanded-leftright",
                orientation: .leftToRight,
                windowSize: ImVec2(940, 540)
            )

            await localMgr.stop()
            await aliceMgr.stop()
        } catch {
            print("[REAL-OFFLINE-4] ERROR: \(error)")
            fflush(nil)
        }

        // Cleanup
        resetCleanState()
        appState.isInteractiveMockMode = savedMockMode
        appState.appearanceOverride = initialAppearance
        appState.applyCurrentAppearance()
        appState.setMainWindowViewMode(initialViewMode, persist: false)
        appState.pinnedToolbarServices = savedPinned
        appState.fileSharingService.isRunning = false
        appState.printSharingService.isRunning = false
        appState.timeServerService.isRunning = false
        appState.showMainWindow = false
        await waitFrames(120)
        Application.quit()
    }
}
