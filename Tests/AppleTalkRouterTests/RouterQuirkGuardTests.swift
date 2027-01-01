// RouterQuirkGuardTests.swift
// AppleTalkRouterTests
//
// End-to-end and unit tests for Issue #353 AppleTalk Router real-hardware quirk guards:
// - Dropping bogus Linux 6.9+ `0.0` source datagrams with `bogusSourceDrops` counter (`tashrouter #8`)
// - Forwarding NBP `LkUp` onto non-extended LocalTalk ports with Extended/Long DDP (`tashrouter PR #2`)
// - Bootstrapping non-seed Ethernet ports via ZIP `GetNetInfo` + ignoring unsolicited replies (`tashrouter #6`)
// - `TashTalkRouterPort` `"auto"` CLI parsing, hotplug reconnect recovery, and clean stop (`tashrouter #12`)

import Foundation
import Testing
@testable import AppleTalkCore
@testable import AppleTalkRouter

private actor QuirkMockRouterPort: RouterPort {
    nonisolated let id: String
    nonisolated let config: RouterPortConfig
    nonisolated var isExtended: Bool { config.isExtended }
    nonisolated var supportsMulticast: Bool { config.isExtended }
    nonisolated var phase1TransitionEnabled: Bool { config.phase1TransitionEnabled }

    private var localAddress: AppleTalkAddress
    private var onPacket: (@Sendable (IncomingRouterPacket) -> Void)?
    private var sentPackets: [DDPDatagram] = []

    init(config: RouterPortConfig, initialAddress: AppleTalkAddress? = nil) {
        self.id = config.id
        self.config = config
        if let initialAddress {
            self.localAddress = initialAddress
        } else if let range = config.networkRange {
            self.localAddress = AppleTalkAddress(network: range.start, node: config.preferredNode ?? 128, socket: 0)
        } else {
            self.localAddress = AppleTalkAddress(network: 0xFF00, node: config.preferredNode ?? 200, socket: 0)
        }
    }

    func open(
        onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void,
        onExteriorEvent: @escaping @Sendable (ExteriorPortRoutingEvent) async -> Void,
        exportRoutesAndZones: @escaping @Sendable () async -> (routes: [AURPRouteTuple], zones: [UInt16: [String]])
    ) async throws -> AppleTalkAddress {
        self.onPacket = onPacket
        return localAddress
    }

    /// What to do before the port takes another address, such as waiting.
    private var beforeAddress: (@Sendable () async -> Void)?
    func setBeforeAddress(_ action: @escaping @Sendable () async -> Void) { beforeAddress = action }

    func updateAddress(network: UInt16, node: UInt8) async throws {
        await beforeAddress?()
        localAddress = AppleTalkAddress(network: network, node: node, socket: 0)
    }

    func currentAddress() async -> AppleTalkAddress {
        localAddress
    }

    func sendDDP(_ datagram: DDPDatagram, target: RouterPortDeliveryTarget) async throws {
        sentPackets.append(datagram)
    }

    func pushExteriorUpdate(_ events: [AURPEventTuple]) async {}

    func close() async {
        onPacket = nil
    }

    func inject(_ datagram: DDPDatagram) {
        onPacket?(IncomingRouterPacket(portID: id, datagram: datagram))
    }

    func sent() -> [DDPDatagram] {
        sentPackets
    }

    func clearSent() {
        sentPackets.removeAll()
    }
}

@Suite("AppleTalk Router Real-Hardware Quirk Guards (#353)")
struct RouterQuirkGuardTests {

    // MARK: - Linux 6.9+ 0.0 Source Drop (tashrouter #8)

    @Test("A port that is only attached if free never takes the networks of another port")
    func attachOnlyIfFree() async throws {
        func port(_ id: String, _ mode: RouterSeedMode, _ range: ClosedRange<UInt16>) -> QuirkMockRouterPort {
            QuirkMockRouterPort(config: RouterPortConfig(
                id: id, kind: .etherTalk, interface: id, seedMode: mode,
                networkRange: AppleTalkNetworkRange(start: range.lowerBound, end: range.upperBound), zones: ["Lab"]
            ))
        }
        let ports = [port("seed", .seed, 10...19), port("probing", .softSeed, 20...29)]
        let router = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: ports.map(\.config), softSeedProbeTimeout: .milliseconds(300)), ports: ports
        )
        try await router.start()
        for (range, other) in [(15...15, "seed"), (29...30, "probing")] as [(ClosedRange<UInt16>, String)] {
            await #expect(throws: RouterConfigError.overlappingRanges("new", other)) {
                try await router.attachPort(port("new", .seed, range), onlyIfFree: true)
            }
        }
        try await router.attachPort(port("new", .seed, 30...30), onlyIfFree: true)
        await #expect(throws: RouterConfigError.duplicatePortID("new")) {
            try await router.attachPort(port("new", .seed, 31...31), onlyIfFree: true)
        }
        #expect(await Set(router.snapshot().ports.map(\.id)) == ["seed", "probing", "new"])
        await router.stop()

        // A router on the cable gives the probing port other networks, so the ones it had planned are free.
        let cable = port("cable", .softSeed, 20...29)
        let joining = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [cable.config], softSeedProbeTimeout: .seconds(30)), ports: [cable]
        )
        try await joining.start()
        let attaching = Task { try await joining.attachPort(port("new", .seed, 20...20), onlyIfFree: true) }
        try await Task.sleep(for: .milliseconds(50))
        // ZIP GetNetInfoReply: flags, range 200-205, empty zone, multicast address, default zone.
        let reply: [UInt8] = [ZIPConstants.getNetInfoReply, 0x80, 0, 200, 0, 205, 0, 6, 9, 0, 7, 0, 0, 1, 3] + Array("Lab".utf8)
        await cable.inject(DDPDatagram(
            source: AppleTalkAddress(network: 200, node: 1, socket: ZIPConstants.socket),
            destination: AppleTalkAddress(network: 20, node: 128, socket: ZIPConstants.socket),
            protocolType: DDPConstants.protocolZIP, payload: Data(reply)
        ))
        let started = ContinuousClock.now
        try await attaching.value
        #expect(ContinuousClock.now - started < .seconds(20), "waited for the whole probe")
        #expect(await joining.snapshot().ports.contains { $0.id == "new" && $0.isSeeded })
        await joining.stop()
    }

    @Test("Router drops bogus 0.0 source datagrams cleanly and increments bogusSourceDrops")
    func routerDropsBogusZeroSource() async throws {
        let ethCfg = RouterPortConfig(
            id: "eth0",
            kind: .etherTalk,
            interface: "eth0",
            seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 100, end: 105),
            zones: ["Main"]
        )
        let ltCfg = RouterPortConfig(
            id: "lt0",
            kind: .ltoUDP,
            interface: "239.192.76.84:1954",
            seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 200, end: 200),
            zones: ["LocalTalk"]
        )
        let ethPort = QuirkMockRouterPort(config: ethCfg, initialAddress: AppleTalkAddress(network: 100, node: 1, socket: 0))
        let ltPort = QuirkMockRouterPort(config: ltCfg, initialAddress: AppleTalkAddress(network: 200, node: 1, socket: 0))

        let router = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [ethCfg, ltCfg], rtmpBroadcastInterval: .seconds(60)),
            ports: [ethPort, ltPort]
        )
        try await router.start()
        defer { Task { await router.stop() } }
        await ltPort.clearSent()

        // Inject bogus Linux 6.9+ 0.0 source datagram destined for LocalTalk net 200
        let bogus = DDPDatagram(
            source: AppleTalkAddress(network: 0, node: 0, socket: 4),
            destination: AppleTalkAddress(network: 200, node: 42, socket: 4),
            protocolType: DDPConstants.protocolAEP,
            payload: Data([0x01, 0xDE, 0xAD])
        )
        await ethPort.inject(bogus)
        try await Task.sleep(for: .milliseconds(60))

        let snap = await router.snapshot()
        #expect(snap.stats.bogusSourceDrops == 1)
        #expect(snap.stats.totalForwarded == 0)
        let forwardedToLT = await ltPort.sent().filter { $0.protocolType == DDPConstants.protocolAEP }
        #expect(forwardedToLT.isEmpty)

        await router.stop()
    }

    // MARK: - LocalTalk NBP Extended DDP Forwarding (tashrouter PR #2)

    @Test("Router forwards NBP BrRq onto LocalTalk egress port using Extended/Long DDP")
    func routerLocalTalkNBPUsesExtendedDDP() async throws {
        let ethCfg = RouterPortConfig(
            id: "eth0",
            kind: .etherTalk,
            interface: "eth0",
            seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 100, end: 105),
            zones: ["EthZone"]
        )
        let ltCfg = RouterPortConfig(
            id: "lt0",
            kind: .ltoUDP,
            interface: "239.192.76.84:1954",
            seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 200, end: 200),
            zones: ["ImageWriters"]
        )
        let ethPort = QuirkMockRouterPort(config: ethCfg, initialAddress: AppleTalkAddress(network: 100, node: 1, socket: 0))
        let ltPort = QuirkMockRouterPort(config: ltCfg, initialAddress: AppleTalkAddress(network: 200, node: 1, socket: 0))

        let router = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [ethCfg, ltCfg], rtmpBroadcastInterval: .seconds(60)),
            ports: [ethPort, ltPort]
        )
        try await router.start()
        defer { Task { await router.stop() } }
        await ltPort.clearSent()

        // Send NBP BrRq from EtherTalk host targeting LocalTalk zone "ImageWriters"
        let brRqPayload = NBPBuilder.broadcastRequestPacket(
            object: "=",
            type: "ImageWriter",
            zone: "ImageWriters",
            id: 42,
            address: AppleTalkAddress(network: 100, node: 55, socket: 0x20)
        )
        let brRq = DDPDatagram(
            source: AppleTalkAddress(network: 100, node: 55, socket: 0x20),
            destination: AppleTalkAddress(network: 100, node: 1, socket: NBPConstants.nisSocket),
            protocolType: DDPConstants.protocolNBP,
            payload: brRqPayload
        )
        await ethPort.inject(brRq)

        var lkUp: DDPDatagram?
        for _ in 0..<25 {
            if let found = await ltPort.sent().first(where: { $0.protocolType == DDPConstants.protocolNBP }) {
                lkUp = found
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }

        let forwarded = try #require(lkUp)
        #expect(forwarded.isShortHeader == false)
        #expect(forwarded.destination.network == 200)
        #expect(forwarded.destination.node == 0xFF)
        #expect(forwarded.destination.socket == NBPConstants.nisSocket)
        #expect((forwarded.payload[0] >> 4) == 0x02) // NBP LkUp (Inside AppleTalk Ch. 7 p. 7-17)

        await router.stop()
    }

    @Test("The networks behind a cable are known as soon as the cable is, before the port has its address")
    func routesBeforeAddress() async throws {
        func config(_ id: String, _ mode: RouterSeedMode, _ range: ClosedRange<UInt16>) -> RouterPortConfig {
            RouterPortConfig(
                id: id, kind: .etherTalk, interface: id, seedMode: mode,
                networkRange: AppleTalkNetworkRange(start: range.lowerBound, end: range.upperBound), zones: ["Lab"]
            )
        }
        let cable = QuirkMockRouterPort(config: config("cable", .softSeed, 20...29))
        let router = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [cable.config], softSeedProbeTimeout: .seconds(30)), ports: [cable]
        )
        try await router.start()
        let (asked, ask) = AsyncStream.makeStream(of: Void.self)
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        await cable.setBeforeAddress {
            ask.finish()
            for await _ in released {}
        }
        // Router 200.1 on cable 200-205 knows network 20 one hop away.
        let payload = try #require(RTMPBuilder.dataPackets(
            routerNet: 200, routerNode: 1, portRange: AppleTalkNetworkRange(start: 200, end: 205), isExtended: true,
            tuples: [RTMPRouteTuple(networkRange: AppleTalkNetworkRange(start: 20, end: 20), distance: 0, isExtended: true)]
        ).first)
        await cable.inject(DDPDatagram(
            source: AppleTalkAddress(network: 200, node: 1, socket: RTMPConstants.socket),
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: RTMPConstants.socket),
            protocolType: RTMPConstants.dataProtocolType, payload: payload
        ))
        for await _ in asked {}
        await #expect(throws: RouterConfigError.overlappingRanges("dial-in", "cable")) {
            try await router.attachPort(
                QuirkMockRouterPort(config: config("dial-in", .seed, 20...20)), onlyIfFree: true
            )
        }
        release.finish()
        await router.stop()
    }

    // MARK: - Non-Seed Ethernet ZIP GetNetInfo Bootstrap (tashrouter #6)

    @Test("Non-seed Ethernet port bootstraps via ZIP GetNetInfo and ignores unsolicited replies on seed ports")
    func nonSeedEthernetZIPGetNetInfoBootstrap() async throws {
        let nonSeedCfg = RouterPortConfig(
            id: "eth-nonseed",
            kind: .etherTalk,
            interface: "en0",
            seedMode: .nonSeed
        )
        let seedCfg = RouterPortConfig(
            id: "eth-seed",
            kind: .etherTalk,
            interface: "en1",
            seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 500, end: 505),
            zones: ["SeedZone"]
        )
        let nonSeedPort = QuirkMockRouterPort(config: nonSeedCfg)
        let seedPort = QuirkMockRouterPort(config: seedCfg, initialAddress: AppleTalkAddress(network: 500, node: 1, socket: 0))

        let router = AppleTalkRouter(
            config: AppleTalkRouterConfig(
                ports: [nonSeedCfg, seedCfg],
                rtmpBroadcastInterval: .seconds(60),
                nonSeedProbeInterval: .milliseconds(80)
            ),
            ports: [nonSeedPort, seedPort]
        )
        try await router.start()
        defer { Task { await router.stop() } }

        // Wait for non-seed port to emit ZIP GetNetInfo (0x05) to 0.255.6
        var gniRequest: DDPDatagram?
        for _ in 0..<25 {
            if let found = await nonSeedPort.sent().first(where: {
                $0.protocolType == DDPConstants.protocolZIP
                    && $0.payload.first == ZIPConstants.getNetInfoRequest
            }) {
                gniRequest = found
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        let req = try #require(gniRequest)
        #expect(req.destination.network == 0)
        #expect(req.destination.node == 0xFF)
        #expect(req.destination.socket == ZIPConstants.socket)

        // Build authentic ZIP GetNetInfoReply payloads (Inside AppleTalk Ch. 8 p. 8-22)
        func buildGetNetInfoReplyPayload(
            rangeStart: UInt16,
            rangeEnd: UInt16,
            defaultZone: String,
            onlyOneZone: Bool = false
        ) -> Data {
            var out = Data()
            out.append(ZIPConstants.getNetInfoReply) // 0x06
            var flags: UInt8 = 0x80 // zoneInvalid = true when requested zone was empty
            if onlyOneZone { flags |= 0x20 }
            out.append(flags)
            out.append(UInt8(rangeStart >> 8)); out.append(UInt8(rangeStart & 0xFF))
            out.append(UInt8(rangeEnd >> 8)); out.append(UInt8(rangeEnd & 0xFF))
            out.append(0x00) // empty requested zone echoed
            out.append(0x06) // 6-byte Ethernet zone multicast
            out.append(contentsOf: [0x09, 0x00, 0x07, 0x00, 0x00, 0x01])
            let dzBytes = Array(defaultZone.utf8)
            out.append(UInt8(dzBytes.count))
            out.append(contentsOf: dzBytes)
            return out
        }

        // Reply with ZIP GetNetInfoReply (range 400-405, default zone "DefaultLab")
        let replyPayload = buildGetNetInfoReplyPayload(
            rangeStart: 400,
            rangeEnd: 405,
            defaultZone: "DefaultLab"
        )
        let replyDG = DDPDatagram(
            source: AppleTalkAddress(network: 400, node: 1, socket: ZIPConstants.socket),
            destination: req.source,
            protocolType: DDPConstants.protocolZIP,
            payload: replyPayload
        )
        await nonSeedPort.inject(replyDG)

        // Also inject a rogue unsolicited GetNetInfoReply onto the .seed port (MUST be ignored!)
        let rogueReply = DDPDatagram(
            source: AppleTalkAddress(network: 999, node: 1, socket: ZIPConstants.socket),
            destination: AppleTalkAddress(network: 500, node: 1, socket: ZIPConstants.socket),
            protocolType: DDPConstants.protocolZIP,
            payload: buildGetNetInfoReplyPayload(
                rangeStart: 999,
                rangeEnd: 999,
                defaultZone: "HijackZone",
                onlyOneZone: true
            )
        )
        await seedPort.inject(rogueReply)

        var bootstrapped = false
        for _ in 0..<25 {
            let snap = await router.snapshot()
            if let p = snap.ports.first(where: { $0.id == "eth-nonseed" }), p.isSeeded {
                bootstrapped = true
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(bootstrapped)

        let snapBeforeZIPReply = await router.snapshot()
        let learnedPort = try #require(snapBeforeZIPReply.ports.first(where: { $0.id == "eth-nonseed" }))
        #expect(learnedPort.networkRange == AppleTalkNetworkRange(start: 400, end: 405))
        #expect(learnedPort.defaultZone == "DefaultLab")

        // Verify the non-seed port followed up GNI Reply with a ZIP Query (0x01) for network 400.
        // Because `handleZIPSocket` commits `isSeeded = true` before awaiting `port.updateAddress`
        // and `queryIncompleteZones()`, wait briefly for the follow-up ZIP Query to be transmitted.
        var sentZIPQuery = false
        let zipQueryDeadline = ContinuousClock.now + .seconds(5)
        while !sentZIPQuery && ContinuousClock.now < zipQueryDeadline {
            sentZIPQuery = await nonSeedPort.sent().contains(where: {
                $0.protocolType == DDPConstants.protocolZIP && $0.payload.first == ZIPConstants.query
            })
            if !sentZIPQuery {
                try await Task.sleep(for: .milliseconds(15))
            }
        }
        #expect(sentZIPQuery)

        // Feed a multi-zone ZIP Reply (0x02) listing ["OtherLab", "DefaultLab"] and verify
        // both zones are learned while authoritative defaultZone from GNI remains "DefaultLab"
        var zipReplyPayload = Data([ZIPConstants.reply, 2]) // func=Reply, netCount=2 tuples
        for z in ["OtherLab", "DefaultLab"] {
            zipReplyPayload.append(contentsOf: [UInt8(400 >> 8), UInt8(400 & 0xFF)])
            let zb = Array(z.utf8)
            zipReplyPayload.append(UInt8(zb.count))
            zipReplyPayload.append(contentsOf: zb)
        }
        await nonSeedPort.inject(DDPDatagram(
            source: AppleTalkAddress(network: 400, node: 1, socket: ZIPConstants.socket),
            destination: AppleTalkAddress(network: 400, node: 200, socket: ZIPConstants.socket),
            protocolType: DDPConstants.protocolZIP,
            payload: zipReplyPayload
        ))
        try await Task.sleep(for: .milliseconds(40))

        let snap = await router.snapshot()
        let fullLearnedPort = try #require(snap.ports.first(where: { $0.id == "eth-nonseed" }))
        #expect(fullLearnedPort.defaultZone == "DefaultLab")
        #expect(fullLearnedPort.zones.contains("DefaultLab"))
        #expect(fullLearnedPort.zones.contains("OtherLab"))

        // Verify .seed port was NOT corrupted by unsolicited GetNetInfoReply
        let unchangedSeed = try #require(snap.ports.first(where: { $0.id == "eth-seed" }))
        #expect(unchangedSeed.networkRange == AppleTalkNetworkRange(start: 500, end: 505))
        #expect(unchangedSeed.defaultZone == "SeedZone")
        #expect(!unchangedSeed.zones.contains("HijackZone"))

        await router.stop()
    }

    // MARK: - TashTalkRouterPort Auto Spec, Hotplug & Clean Stop (tashrouter #12)

    @Test("TashTalkRouterPort parses 'tashtalk:300:Zone' auto spec, recovers hotplug, and stops cleanly")
    func tashTalkRouterPortAutoAndHotplug() async throws {
        let autoShort = try RouterPortConfig.parseCLISpec("tashtalk:300:LocalTalk")
        #expect(autoShort.kind == .tashTalk)
        #expect(autoShort.interface == "auto")
        #expect(autoShort.tashTalkHotplugEnabled == true)

        let autoExplicit = try RouterPortConfig.parseCLISpec("tashtalk@auto:301:LocalTalk")
        #expect(autoExplicit.kind == .tashTalk)
        #expect(autoExplicit.interface == "auto")

        let bus = VirtualTashTalkBus()
        final class StreamBox: @unchecked Sendable {
            private let lock = NSLock()
            var latest: VirtualTashTalkPort?
            var count = 0
            func make(bus: VirtualTashTalkBus) -> VirtualTashTalkPort {
                let n = lock.withLock { () -> Int in count += 1; return count }
                let s = bus.attachPort(name: "router-tt-\(n)")
                lock.withLock { latest = s }
                return s
            }
        }
        let box = StreamBox()
        let cfg = RouterPortConfig(
            id: "tashtalk:test",
            kind: .tashTalk,
            interface: "/virtual/tt",
            seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 300, end: 300),
            zones: ["LocalTalk"],
            preferredNode: 150,
            tashTalkHotplugEnabled: true
        )
        let port = TashTalkRouterPort(
            config: cfg,
            streamFactory: { box.make(bus: bus) },
            hotplugPolicy: TashTalkHotplugPolicy(enabled: true, initialRetryDelay: .milliseconds(20), maxRetryDelay: .milliseconds(40)),
            probeCount: 3,
            probeInterval: .milliseconds(5)
        )
        let addr = try await port.open(
            onPacket: { _ in },
            onExteriorEvent: { _ in },
            exportRoutesAndZones: { ([], [:]) }
        )
        #expect(addr.network == 300)
        #expect(addr.node == 150)

        // Simulate abrupt USB disconnect
        if let active = box.latest {
            await active.simulateDisconnect()
        }

        var reconnected = false
        for _ in 0..<40 {
            let count = await port.hotplugReconnectCount()
            let state = await port.currentLinkState()
            if count >= 1 && state == .connected {
                reconnected = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(reconnected)
        #expect(await port.currentAddress().node == 150)

        await port.close()
        #expect(await port.currentLinkState() == .disconnected)
    }
}
