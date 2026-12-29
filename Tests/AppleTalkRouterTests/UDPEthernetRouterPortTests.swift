// UDPEthernetRouterPortTests.swift
// AppleTalkRouterTests
//
// End-to-end integration tests for `RouterPortKind.udpEthernet` (`udp-eth`) and
// `UDPEthernetRouterPort` using real non-blocking IPv4 loopback UDP sockets
// (`127.0.0.1` ephemeral ports, `O_NONBLOCK` + `DispatchSourceRead` off Swift's
// cooperative pool) plus injectable `RawFrameDevice` tests:
// 1. Port spec parsing, validation, and Phase 1 transition propagation.
// 2. Real loopback UDP Phase 2 EtherTalk-over-UDP routing: a real `UDPEthernetDevice`
//    client station (simulating a QEMU Classic Mac VM) discovers zones (`ZIP GetNetInfo`
//    + `GetZoneList`), exchanges cross-fabric AEP Echo, resolves NBP across zones, and
//    reads a real file from `AFPServerCore` bridged across `UDPEthernetRouterPort` <->
//    `LToUDPRouterPort`!
// 3. Real loopback UDP `.nonSeed` and `.softSeed` discovery and fallback behavior.
// 4. Injectable `QueuedFrameDevice` WASI-safe path.

import Dispatch
import Foundation
import Testing
@testable import AFPServer
@testable import AFPProtocol
@testable import AppleTalkCore
@testable import AppleTalkRouter

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@Suite("UDP Ethernet Router Port Tests", .timeLimit(.minutes(2)))
struct UDPEthernetRouterPortTests {

    // MARK: - 1. Spec Parsing & Config Validation (WASI-safe)

    @Test("RouterPortKind.udpEthernet metadata, CLI specs, validation, and Phase 1 transition flag")
    func specParsingAndValidation() throws {
        #expect(RouterPortKind.udpEthernet.rawValue == "udp-eth")
        #expect(RouterPortKind.udpEthernet.displayName == "UDP Ethernet (QEMU)")
        #expect(RouterPortKind.udpEthernet.isExterior == false)

        let seedCfg = try RouterPortConfig.parseCLISpec("udp-eth://127.0.0.1:15100:100-105:QEMU Lab,Engineering")
        #expect(seedCfg.kind == .udpEthernet)
        #expect(seedCfg.isExtended == true)
        #expect(seedCfg.seedMode == .seed)
        #expect(seedCfg.networkRange == AppleTalkNetworkRange(start: 100, end: 105))
        #expect(seedCfg.zones == ["QEMU Lab", "Engineering"])
        #expect(seedCfg.effectiveDefaultZone == "QEMU Lab")

        let atCfg = try RouterPortConfig.parseCLISpec("udp-eth@127.0.0.1:15101:softseed:110-115:SoftZone")
        #expect(atCfg.kind == .udpEthernet)
        #expect(atCfg.interface == "udp://127.0.0.1:15101")
        #expect(atCfg.seedMode == .softSeed)
        #expect(atCfg.networkRange == AppleTalkNetworkRange(start: 110, end: 115))

        let nonSeedCfg = try RouterPortConfig.parseCLISpec("udp://127.0.0.1:15102:nonseed")
        #expect(nonSeedCfg.kind == .udpEthernet)
        #expect(nonSeedCfg.seedMode == .nonSeed)
        #expect(nonSeedCfg.networkRange == nil)

        // Bare host:port is accepted when kind is explicitly .udpEthernet (GUI / structured MCP).
        let bareCfg = RouterPortConfig(
            kind: .udpEthernet,
            interface: "127.0.0.1:15103",
            seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 120, end: 125),
            zones: ["BareZone"]
        )
        try bareCfg.validate()

        // Invalid endpoint is rejected by validate().
        let badCfg = RouterPortConfig(
            kind: .udpEthernet,
            interface: "not-a-valid-endpoint",
            seedMode: .nonSeed
        )
        #expect(throws: RouterConfigError.self) {
            try badCfg.validate()
        }

        // Overlapping range between .udpEthernet and .etherTalk is rejected.
        let ethOverlap = try RouterPortConfig.parseCLISpec("en0:104-108:Other")
        #expect(throws: RouterConfigError.overlappingRanges(seedCfg.id, ethOverlap.id)) {
            try AppleTalkRouterConfig(ports: [seedCfg, ethOverlap]).validate()
        }

        // Top-level phase1TransitionRouting propagates to .udpEthernet ports.
        let withPhase1 = AppleTalkRouterConfig(ports: [seedCfg], phase1TransitionRouting: true)
        #expect(withPhase1.ports[0].phase1TransitionEnabled == true)
    }

    // MARK: - 2. Injectable RawFrameDevice Path (WASI-safe)

    @Test("UDPEthernetRouterPort works with injectable QueuedFrameDevice for WASI and unit tests")
    func injectableQueuedFrameDevicePath() async throws {
        let cfg = RouterPortConfig(
            id: "udp://127.0.0.1:15999",
            kind: .udpEthernet,
            interface: "udp://127.0.0.1:15999",
            seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 140, end: 145),
            zones: ["InjectedZone"],
            preferredNode: 7
        )
        let dev = QueuedFrameDevice { _ in }
        defer { dev.close() }

        let port = UDPEthernetRouterPort(
            config: cfg,
            device: dev,
            mac: [0x02, 0xAF, 0x7A, 0x00, 0x14, 0x07],
            probeCount: 2,
            probeInterval: .milliseconds(5)
        )
        let router = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [cfg]),
            ports: [port]
        )
        try await router.start()
        defer { Task { await router.stop() } }

        let snap = await router.snapshot()
        #expect(snap.isRunning)
        #expect(snap.ports.count == 1)
        let firstPort = try #require(snap.ports.first)
        #expect(firstPort.kind == .udpEthernet)
        #expect(firstPort.isExtended == true)
        #expect(firstPort.isSeeded == true)
        #expect(firstPort.address?.network == 140)
        #expect(firstPort.address?.node == 7)
        #expect(snap.zones.map(\.zoneName) == ["InjectedZone"])
    }

    // MARK: - 3. Live Loopback UDP End-to-End Tests (macOS & Linux)

    #if !os(WASI)

    /// Rootless localhost UDP L2 forwarding hub mirroring `scripts/vm-lab/l2_hub.py`.
    /// Binds an OS-assigned ephemeral port (`127.0.0.1:0`, without `SO_REUSEADDR`) and
    /// uses `O_NONBLOCK` + `DispatchSourceRead` strictly off Swift's cooperative pool.
    private final class LoopbackUDPL2Hub: @unchecked Sendable {
        let port: UInt16
        private let queue: DispatchQueue
        private let source: any DispatchSourceRead
        private let lock = NSLock()
        private var stopped = false
        private var peers: [UInt16: sockaddr_in] = [:]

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
                // Ephemeral port 0: intentionally omit SO_REUSEADDR to prevent port collisions.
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

                let q = DispatchQueue(label: "com.codebutler.aftertalk.test.router.udphub.\(assignedPort)", qos: .userInteractive)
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

        func peerCount() -> Int {
            lock.withLock { peers.count }
        }

        func waitForPeers(_ target: Int, timeout: Duration = .seconds(3)) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if peerCount() >= target { return true }
                try? await Task.sleep(for: .milliseconds(15))
            }
            return peerCount() >= target
        }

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
                            recvfrom(fd, base, rawBuf.count, 0, sockPtr, &senderLen)
                        }
                    }
                }
                if n < 0 {
                    let err = errno
                    if err == EAGAIN || err == EWOULDBLOCK { break }
                    break
                }
                let senderPort = UInt16(bigEndian: sender.sin_port)
                let packet = Data(buffer.prefix(n))

                if packet == UDPEthernetSpec.deregistrationMagic {
                    lock.withLock { _ = peers.removeValue(forKey: senderPort) }
                    continue
                }

                let targets: [sockaddr_in] = lock.withLock {
                    guard !stopped else { return [] }
                    peers[senderPort] = sender
                    if packet == UDPEthernetSpec.registrationMagic || n < UDPEthernetSpec.minimumEthernetFrameLength {
                        return []
                    }
                    return peers.filter { $0.key != senderPort }.map(\.value)
                }

                for var target in targets {
                    _ = packet.withUnsafeBytes { rawBuf in
                        guard let base = rawBuf.baseAddress else { return -1 }
                        return withUnsafePointer(to: &target) { ptr in
                            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                                sendto(fd, base, packet.count, 0, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                    }
                }
            }
        }
    }

    @Test("Real loopback UDP Ethernet port bridges QEMU-style client to LToUDP (ZIP, AEP Echo, NBP, AFP)")
    func liveLoopbackUDPEthernetToLToUDPEndToEnd() async throws {
        let udpHub = try LoopbackUDPL2Hub()
        defer { udpHub.stop() }
        let ltoBus = LToUDPPacketBus()

        let udpEndpoint = "udp://127.0.0.1:\(udpHub.port)"
        let udpCfg = RouterPortConfig(
            id: udpEndpoint,
            kind: .udpEthernet,
            interface: udpEndpoint,
            seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 100, end: 105),
            zones: ["QEMU Lab", "Engineering"],
            preferredNode: 1
        )
        let ltoCfg = RouterPortConfig(
            id: "ltoudp",
            kind: .ltoUDP,
            interface: "239.192.76.84:1954",
            seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 200, end: 200),
            zones: ["LocalTalk"],
            preferredNode: 1
        )

        // Open real UDPEthernetRouterPort (live UDPEthernetDevice + RawFrameSource) alongside LToUDPRouterPort
        let udpPort = UDPEthernetRouterPort(config: udpCfg, probeCount: 2, probeInterval: .milliseconds(5))
        let ltoPort = LToUDPRouterPort(config: ltoCfg, bus: ltoBus, probeCount: 2, probeInterval: .milliseconds(5))

        let router = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [udpCfg, ltoCfg]),
            ports: [udpPort, ltoPort]
        )
        try await router.start()
        defer { Task { await router.stop() } }

        // Verify live router port bound a real ephemeral UDP port and acquired 100.1
        let routerBoundPort = await udpPort.boundLocalPort()
        #expect(routerBoundPort != nil && (routerBoundPort ?? 0) > 0)
        let routerSnap = await router.snapshot()
        #expect(routerSnap.ports.count == 2)
        let firstRouterPort = try #require(routerSnap.ports.first)
        #expect(firstRouterPort.kind == .udpEthernet)
        #expect(firstRouterPort.isSeeded == true)
        #expect(firstRouterPort.address?.network == 100)
        #expect(routerSnap.zones.map(\.zoneName).sorted() == ["Engineering", "LocalTalk", "QEMU Lab"])

        // 1. Start a real AFPServerCore on the LToUDP segment ("LocalTalk", Net 200)
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-udpeth-router-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let expectedPayload = Data("Bridged from QEMU UDP Ethernet to LToUDP!".utf8)
        try expectedPayload.write(to: tempRoot.appendingPathComponent("BridgeTest.txt"))

        let serverIO = LToUDPService(probeCount: 2, probeInterval: .milliseconds(5), bus: ltoBus)
        try await serverIO.open(interface: "ltoudp", promiscuous: false)
        let (serverAddr, serverDisc) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "ltoudp",
            io: serverIO,
            replySocket: 0x20,
            fetchZoneList: false,
            probeTimeout: .seconds(2)
        )
        #expect(serverAddr.network == 200)
        #expect(serverDisc.myZone == "LocalTalk")

        let serverConfig = AFPServerConfig(
            serverName: "LocalTalk Box",
            interface: "ltoudp",
            localNode: serverAddr.node,
            network: serverAddr.network,
            enableAppleTalk: true,
            enableTCP: false,
            allowGuest: true
        )
        let vol = LocalFilesystemVolume(name: "RetroDisk", volumeID: 1, rootPath: tempRoot)
        let afpServer = try await AFPServerCore(config: serverConfig, volumes: [vol], ioFactory: { serverIO })
        let serverTask = Task { try? await afpServer.start() }
        await afpServer.waitUntilListening()
        defer {
            serverTask.cancel()
            Task { await afpServer.stop() }
        }

        // Also run a lightweight AEP Echo responder on the LToUDP fabric (Net 200)
        let echoServerIO = LToUDPService(probeCount: 2, probeInterval: .milliseconds(5), bus: ltoBus)
        try await echoServerIO.open(interface: "ltoudp", promiscuous: false)
        defer { Task { await echoServerIO.close() } }
        let (echoAddr, _) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "ltoudp",
            io: echoServerIO,
            replySocket: DDPConstants.aepSocket,
            fetchZoneList: false,
            probeTimeout: .seconds(2)
        )
        let echoTask = Task {
            while !Task.isCancelled {
                guard let pkt = try? await echoServerIO.readDDP() else { continue }
                if pkt.protocolType == DDPConstants.protocolAEP,
                   pkt.payload.first == 0x01 {
                    var resp = Data(pkt.payload)
                    resp[0] = 0x02 // AEP Echo Reply (Inside AppleTalk Ch. 4 p. 4-19)
                    try? await echoServerIO.sendDDP(
                        destination: AppleTalkAddress(network: pkt.sourceNet, node: pkt.sourceNode, socket: pkt.sourceSocket),
                        sourceSocket: DDPConstants.aepSocket,
                        protocolType: DDPConstants.protocolAEP,
                        payload: resp
                    )
                }
            }
        }
        defer { echoTask.cancel() }

        // 2. Connect a real UDPEthernetDevice client station (simulating a QEMU Classic Mac VM)
        let clientDevice = try await UDPEthernetDevice.openAsync(interfaceName: udpEndpoint, enableSNAPFilter: true)
        defer { clientDevice.close() }
        let bothRegistered = await udpHub.waitForPeers(2, timeout: .seconds(3))
        #expect(bothRegistered)

        let clientService = LocalAppleTalkService(device: clientDevice, mac: clientDevice.hardwareAddress)
        let (clientAddr, clientDisc) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: udpEndpoint,
            io: clientService,
            replySocket: 0x20,
            fetchZoneList: true,
            probeTimeout: .seconds(2),
            queryTimeout: .seconds(2)
        )
        defer { Task { await clientService.close() } }

        // Verify ZIP GetNetInfo + GetZoneList discovery across UDP Ethernet
        #expect((100...105).contains(clientAddr.network))
        #expect(clientDisc.router != nil)
        #expect(clientDisc.myZone == "QEMU Lab")
        #expect(clientDisc.zones.contains("QEMU Lab"))
        #expect(clientDisc.zones.contains("Engineering"))
        #expect(clientDisc.zones.contains("LocalTalk"))

        // 3. Verify cross-fabric AEP Echo (UDP Ethernet 100.x -> Router -> LToUDP 200.y)
        let echoReqPayload = Data([0x01]) + Data("QEMU-AEP-PING".utf8)
        try await clientService.sendDDP(
            destination: AppleTalkAddress(network: echoAddr.network, node: echoAddr.node, socket: DDPConstants.aepSocket),
            sourceSocket: 0x31,
            protocolType: DDPConstants.protocolAEP,
            payload: echoReqPayload
        )

        var receivedEchoReply = false
        let echoDeadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < echoDeadline {
            let maybeIncoming: AppleTalkDatagram? = try? await withThrowingTaskGroup(of: AppleTalkDatagram?.self) { group in
                group.addTask { try await clientService.readDDP() }
                group.addTask {
                    try await Task.sleep(for: .milliseconds(250))
                    return nil
                }
                let first = try await group.next() ?? nil
                group.cancelAll()
                return first
            }
            if let incoming = maybeIncoming,
               incoming.protocolType == DDPConstants.protocolAEP,
               incoming.sourceNet == echoAddr.network,
               incoming.sourceNode == echoAddr.node,
               incoming.payload.first == 0x02,
               incoming.payload.dropFirst() == Data("QEMU-AEP-PING".utf8) {
                receivedEchoReply = true
                break
            }
        }
        #expect(receivedEchoReply)

        // 4. Verify cross-fabric NBP lookup ("LocalTalk" zone) + real AFP 2.x file read
        let found = try await AppleTalkZoneDiscovery.nbpLookup(
            io: clientService,
            localAddress: clientAddr,
            replySocket: 0x20,
            router: clientDisc.router,
            object: "=",
            type: "AFPServer",
            zone: "LocalTalk",
            timeout: .seconds(2),
            retryInterval: .milliseconds(250)
        )
        let target = try #require(found.first(where: { $0.object == "LocalTalk Box" }))
        #expect(target.network == 200)

        let afpClientDevice = try await UDPEthernetDevice.openAsync(interfaceName: udpEndpoint, enableSNAPFilter: true)
        defer { afpClientDevice.close() }
        let transport = AppleTalkTransport(
            interface: udpEndpoint,
            serverSLS: AppleTalkAddress(network: target.network, node: target.node, socket: target.socket),
            localNode: 78,
            ioFactory: { LocalAppleTalkService(device: afpClientDevice, mac: afpClientDevice.hardwareAddress) }
        )
        let afpClient = AFPClient(transport: transport)
        try await afpClient.connect()
        defer { Task { await afpClient.disconnect() } }

        try await afpClient.loginGuest()
        let volID = try await afpClient.openVolume(name: "RetroDisk")
        let files = try await afpClient.enumerate(volumeID: volID, directoryID: 2)
        #expect(files.map(\.name) == ["BridgeTest.txt"])

        let fork = try await afpClient.openFork(
            volumeID: volID,
            directoryID: 2,
            path: "BridgeTest.txt",
            resourceFork: false,
            accessMode: .readOnly
        )
        let readBytes = try await afpClient.read(forkRefNum: fork, offset: 0, length: 1024)
        try await afpClient.closeFork(fork)
        #expect(readBytes == expectedPayload)

        let finalSnap = await router.snapshot()
        #expect(finalSnap.stats.totalForwarded > 0)
    }

    @Test("Real loopback UDP Ethernet port supports .nonSeed learning and .softSeed fallback")
    func liveLoopbackNonSeedAndSoftSeedModes() async throws {
        // Part A: .nonSeed learns range & default zone from a seed router on the same UDP hub
        let sharedHub = try LoopbackUDPL2Hub()
        defer { sharedHub.stop() }
        let sharedEndpoint = "udp://127.0.0.1:\(sharedHub.port)"

        let seedCfg = RouterPortConfig(
            id: "seed-udp",
            kind: .udpEthernet,
            interface: sharedEndpoint,
            seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 120, end: 125),
            zones: ["SeedZone", "AltZone"],
            preferredNode: 1
        )
        let seedRouter = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [seedCfg], rtmpBroadcastInterval: .milliseconds(250)),
            ports: [UDPEthernetRouterPort(config: seedCfg, probeCount: 2, probeInterval: .milliseconds(5))]
        )
        try await seedRouter.start()
        defer { Task { await seedRouter.stop() } }

        let nonSeedCfg = RouterPortConfig(
            id: "nonseed-udp",
            kind: .udpEthernet,
            interface: sharedEndpoint,
            seedMode: .nonSeed,
            preferredNode: 2
        )
        let nonSeedRouter = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [nonSeedCfg], nonSeedProbeInterval: .milliseconds(200)),
            ports: [UDPEthernetRouterPort(config: nonSeedCfg, probeCount: 2, probeInterval: .milliseconds(5))]
        )
        try await nonSeedRouter.start()
        defer { Task { await nonSeedRouter.stop() } }

        let learnDeadline = ContinuousClock.now + .seconds(4)
        var learned = false
        while ContinuousClock.now < learnDeadline {
            let snap = await nonSeedRouter.snapshot()
            if let p = snap.ports.first,
               p.isSeeded,
               p.networkRange == AppleTalkNetworkRange(start: 120, end: 125),
               p.defaultZone == "SeedZone" {
                learned = true
                break
            }
            try? await Task.sleep(for: .milliseconds(40))
        }
        #expect(learned)

        // Part B: .softSeed on an isolated UDP hub falls back to its configured seed range & zone
        let soloHub = try LoopbackUDPL2Hub()
        defer { soloHub.stop() }
        let soloEndpoint = "udp://127.0.0.1:\(soloHub.port)"

        let softSeedCfg = RouterPortConfig(
            id: "softseed-udp",
            kind: .udpEthernet,
            interface: soloEndpoint,
            seedMode: .softSeed,
            networkRange: AppleTalkNetworkRange(start: 130, end: 135),
            zones: ["FallbackZone"],
            preferredNode: 3
        )
        let softSeedRouter = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [softSeedCfg], softSeedProbeTimeout: .milliseconds(150)),
            ports: [UDPEthernetRouterPort(config: softSeedCfg, probeCount: 2, probeInterval: .milliseconds(5))]
        )
        try await softSeedRouter.start()
        defer { Task { await softSeedRouter.stop() } }

        let fallbackDeadline = ContinuousClock.now + .seconds(3)
        var fellBack = false
        while ContinuousClock.now < fallbackDeadline {
            let snap = await softSeedRouter.snapshot()
            if let p = snap.ports.first,
               p.isSeeded,
               p.networkRange == AppleTalkNetworkRange(start: 130, end: 135),
               p.zones == ["FallbackZone"] {
                fellBack = true
                break
            }
            try? await Task.sleep(for: .milliseconds(30))
        }
        #expect(fellBack)
    }

    #endif // !os(WASI)
}
