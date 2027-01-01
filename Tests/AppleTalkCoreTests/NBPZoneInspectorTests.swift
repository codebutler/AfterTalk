// NBPZoneInspectorTests.swift
// AppleTalkCoreTests
//
// Unit tests for InterPoll-style multi-zone NBP discovery (`=:=@*` and `=:=@<zone>`),
// zone grouping, entity filtering/sorting, service categorization, CLI `--type`/`--all`
// query resolution, and tabular output formatting.

import Testing
import Foundation
@testable import AppleTalkCore

// MARK: - Deterministic Scripted Datagram IO

private actor ScriptedInspectorIO: AppleTalkDatagramIO {
    struct SentDatagram: Sendable {
        let destination: AppleTalkAddress
        let sourceSocket: UInt8
        let protocolType: UInt8
        let payload: Data
    }

    private var sent: [SentDatagram] = []
    private var incoming: [AppleTalkDatagram] = []
    private var waiter: CheckedContinuation<AppleTalkDatagram?, Never>?
    private var closed = false
    private let responder: @Sendable (SentDatagram) -> [AppleTalkDatagram]

    init(responder: @escaping @Sendable (SentDatagram) -> [AppleTalkDatagram]) {
        self.responder = responder
    }

    func open(interface: String, promiscuous: Bool) async throws {}
    func close() async {
        closed = true
        if let w = waiter {
            waiter = nil
            w.resume(returning: nil)
        }
    }
    func setLocalAddress(network: UInt16, node: UInt8) async throws {}

    func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        let record = SentDatagram(
            destination: destination,
            sourceSocket: sourceSocket,
            protocolType: protocolType,
            payload: payload
        )
        sent.append(record)
        let responses = responder(record)
        guard !responses.isEmpty else { return }
        if let w = waiter {
            waiter = nil
            incoming.append(contentsOf: responses.dropFirst())
            w.resume(returning: responses[0])
        } else {
            incoming.append(contentsOf: responses)
        }
    }

    func sendDDPBatch(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payloads: [Data]
    ) async throws {
        for payload in payloads {
            try await sendDDP(
                destination: destination,
                sourceSocket: sourceSocket,
                protocolType: protocolType,
                payload: payload
            )
        }
    }

    func readDDP() async throws -> AppleTalkDatagram? {
        if !incoming.isEmpty {
            return incoming.removeFirst()
        }
        if closed || Task.isCancelled {
            return nil
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                if !self.incoming.isEmpty {
                    cont.resume(returning: self.incoming.removeFirst())
                    return
                }
                if self.closed || Task.isCancelled {
                    cont.resume(returning: nil)
                    return
                }
                self.waiter = cont
            }
        } onCancel: {
            Task { await self.cancelWaiter() }
        }
    }

    private func cancelWaiter() {
        if let w = waiter {
            waiter = nil
            w.resume(returning: nil)
        }
    }

    func sentDatagrams() -> [SentDatagram] { sent }
}

@Suite("NBP & Zone Inspector Tests")
struct NBPZoneInspectorTests {

    // MARK: - NBPTuple Enumerator Round-Trip

    @Test("NBPBuilder and NBPParser preserve tuple enumerators verbatim, including explicit zero")
    func testNBPTupleEnumeratorRoundTrip() {
        let tuples = [
            NBPTuple(network: 100, node: 42, socket: 250, enumerator: 3, object: "Quadra 800", type: "AFPServer", zone: "Engineering"),
            NBPTuple(network: 100, node: 42, socket: 252, enumerator: 0, object: "Quadra 800", type: "PPCToolBox", zone: "Engineering"),
            NBPTuple(network: 100, node: 42, socket: 252, enumerator: 7, object: "Quadra 800", type: "Workstation", zone: "Engineering"),
        ]
        let packet = NBPBuilder.lookupReplyPacket(id: 19, tuples: tuples)
        let parsed = NBPParser.parseLookupReply(packet)
        #expect(parsed.count == 3)
        #expect(parsed[0].enumerator == 3)
        // Explicit 0 on a non-first tuple must NOT be rewritten to index (1).
        #expect(parsed[1].enumerator == 0)
        #expect(parsed[2].enumerator == 7)
        #expect(parsed == tuples)
    }

    // MARK: - Zoneless NBP `=:=@*` Wildcard Discovery

    @Test("Zoneless =:=@* lookup discovers diverse Classic Mac NBP entity types")
    func testZonelessWildcardAllTypes() async throws {
        let allEntities: [NBPTuple] = [
            NBPTuple(network: 65280, node: 42, socket: 250, object: "Quadra 800", type: "AFPServer", zone: "*"),
            NBPTuple(network: 65280, node: 42, socket: 4, object: "Quadra 800", type: "Workstation", zone: "*"),
            NBPTuple(network: 65280, node: 42, socket: 252, object: "Quadra 800", type: "PPCToolBox", zone: "*"),
            NBPTuple(network: 65280, node: 88, socket: 248, object: "Macintosh SE/30", type: "Timbuktu", zone: "*"),
            NBPTuple(network: 65280, node: 10, socket: 128, object: "AfterTalk", type: "TimeLord", zone: "*"),
            NBPTuple(network: 65280, node: 120, socket: 251, object: "LaserWriter 16/600", type: "LaserWriter", zone: "*"),
            NBPTuple(network: 65280, node: 130, socket: 250, object: "ImageWriter II", type: "ImageWriter", zone: "*"),
            NBPTuple(network: 65280, node: 150, socket: 245, object: "Lab Admin", type: "Network Assistant", zone: "*"),
            NBPTuple(network: 65280, node: 199, socket: 249, object: "Marathon Arena", type: "Marathon Infinity", zone: "*"),
        ]

        let io = ScriptedInspectorIO { sent in
            guard sent.protocolType == DDPConstants.protocolNBP,
                  let (id, req) = NBPParser.parseLookupRequest(sent.payload),
                  req.object == "=",
                  req.type == "=",
                  req.zone == "*" else {
                return []
            }
            let replyPayload = NBPBuilder.lookupReplyPacket(id: id, tuples: allEntities)
            return [
                AppleTalkDatagram(
                    sourceNet: 65280, sourceNode: 42, sourceSocket: NBPConstants.nisSocket,
                    destinationNet: req.network, destinationNode: req.node, destinationSocket: req.socket,
                    protocolType: DDPConstants.protocolNBP,
                    payload: replyPayload
                )
            ]
        }

        let results = try await AppleTalkZoneDiscovery.nbpLookupAcrossZones(
            io: io,
            localAddress: AppleTalkAddress(network: 65280, node: 1, socket: 0),
            replySocket: 0x26,
            router: nil,
            zones: [],
            object: "=",
            type: "=",
            targetZone: nil,
            interface: "vmenet0",
            timeout: .milliseconds(450),
            retryInterval: .milliseconds(300)
        )

        #expect(results.count == allEntities.count)
        let types = Set(results.map(\.type))
        #expect(types.contains("AFPServer"))
        #expect(types.contains("Workstation"))
        #expect(types.contains("PPCToolBox"))
        #expect(types.contains("Timbuktu"))
        #expect(types.contains("TimeLord"))
        #expect(types.contains("LaserWriter"))
        #expect(types.contains("ImageWriter"))
        #expect(types.contains("Network Assistant"))
        #expect(types.contains("Marathon Infinity"))

        // Verify LkUp function (0x21) was broadcast rather than BrRq
        let sent = await io.sentDatagrams()
        #expect(!sent.isEmpty)
        #expect(sent.allSatisfy { ($0.payload.first ?? 0) >> 4 == NBPConstants.lookup })
    }

    @Test("Zoneless lookup rejects concrete non-wildcard zone without sending packets")
    func testZonelessRejectsConcreteZone() async throws {
        let io = ScriptedInspectorIO { _ in [] }
        let results = try await AppleTalkZoneDiscovery.nbpLookupAcrossZones(
            io: io,
            localAddress: AppleTalkAddress(network: 65280, node: 1, socket: 0),
            replySocket: 0x26,
            router: nil,
            zones: [],
            object: "=",
            type: "=",
            targetZone: "Engineering",
            timeout: .milliseconds(80),
            retryInterval: .milliseconds(50)
        )
        #expect(results.isEmpty)
        let sent = await io.sentDatagrams()
        #expect(sent.isEmpty)
    }

    // MARK: - Routed Multi-Zone NBP Discovery & Zone Attribution

    @Test("Of several hosts with one name, the one in the own zone is used")
    func nearestMatch() {
        let router = AppleTalkRouterInfo(
            address: AppleTalkAddress(network: 100, node: 1, socket: 0),
            networkRange: AppleTalkNetworkRange(start: 100, end: 105),
            isExtended: true,
            defaultZone: "Engineering"
        )
        func nearest(_ zones: [String], _ router: AppleTalkRouterInfo?) -> String? {
            AppleTalkZoneDiscovery.nearest(of: zones, router: router, zone: { $0 })
        }
        #expect(nearest(["Archive", "ENGINEERING"], router) == "ENGINEERING")
        #expect(nearest(["Archive", "Studio"], router) == "Archive")
        #expect(nearest(["Archive", "Studio"], nil) == "Archive")
        #expect(nearest([], router) == nil)
    }

    @Test("A search for one name ends when it is found, and prefers the own zone", arguments: [
        ("Quadra", "Engineering", UInt16(100)), ("Archive Mac", "Accounting", 400),
    ])
    func findsOneHost(name: String, zone: String, network: UInt16) async throws {
        let router = AppleTalkRouterInfo(
            address: AppleTalkAddress(network: 100, node: 1, socket: 0),
            networkRange: AppleTalkNetworkRange(start: 100, end: 105),
            isExtended: true,
            defaultZone: "Engineering"
        )
        let io = ScriptedInspectorIO { sent in
            guard let parsed = NBPParser.parseSingleTupleRequest(sent.payload) else { return [] }
            let macs: [String: (UInt16, [String])] = [
                "Accounting": (400, ["Quadra", "Archive Mac"]), "Engineering": (100, ["Quadra", "Other"]),
            ]
            guard let (network, names) = macs[parsed.tuple.zone] else { return [] }
            // Another type with the same name isn't the host.
            let tuples = names.filter { parsed.tuple.object == "=" || $0 == parsed.tuple.object }.flatMap { name in
                ["AFPServer", "MLS 2.0"].map {
                    NBPTuple(network: network, node: 9, socket: $0 == "MLS 2.0" ? 39 : 250, object: name, type: $0, zone: "*")
                }
            }
            return [AppleTalkDatagram(
                sourceNet: 100, sourceNode: 1, sourceSocket: NBPConstants.nisSocket,
                destinationNet: parsed.tuple.network, destinationNode: parsed.tuple.node,
                destinationSocket: parsed.tuple.socket, protocolType: DDPConstants.protocolNBP,
                payload: NBPBuilder.lookupReplyPacket(id: parsed.id, tuples: tuples)
            )]
        }
        let start = ContinuousClock.now
        let match = try await AppleTalkZoneDiscovery.findHost(
            named: name, types: ["MLS 2.0", "Other type"], io: io,
            localAddress: AppleTalkAddress(network: 100, node: 5, socket: 0), replySocket: 0x26, router: router,
            zones: ["Accounting", "Engineering"], timeout: .seconds(20)
        )
        let elapsed = ContinuousClock.now - start
        #expect(match?.zone == zone && match?.address == AppleTalkAddress(network: network, node: 9, socket: 39))
        #expect(elapsed < .seconds(10))
    }

    @Test("A search finds a name in other letters, also with accents, and never one that is only as long as fits", arguments: [
        ("quadra", "Quadra", true), ("\u{E8}cole", "\u{C8}cole", true), ("Ecole", "\u{C8}cole", false),
        (String(repeating: "a", count: 32), String(repeating: "A", count: 32), true),
        (String(repeating: "a", count: 33), String(repeating: "a", count: 32), false),
    ])
    func comparesHostNames(name: String, host: String, isFound: Bool) async throws {
        let io = ScriptedInspectorIO { sent in
            // A host compares names by Table D-2.
            guard let parsed = NBPParser.parseSingleTupleRequest(sent.payload),
                  AppleTalkNameCodec.matchesNBPField(pattern: parsed.tuple.object, value: host) else { return [] }
            return [AppleTalkDatagram(
                sourceNet: 0, sourceNode: 9, sourceSocket: NBPConstants.nisSocket,
                destinationNet: parsed.tuple.network, destinationNode: parsed.tuple.node,
                destinationSocket: parsed.tuple.socket, protocolType: DDPConstants.protocolNBP,
                payload: NBPBuilder.lookupReplyPacket(
                    id: parsed.id, tuples: [NBPTuple(network: 0, node: 9, socket: 39, object: host, type: "MLS 2.0", zone: "*")]
                )
            )]
        }
        let match = try await AppleTalkZoneDiscovery.findHost(
            named: name, types: ["MLS 2.0"], io: io, localAddress: AppleTalkAddress(network: 0, node: 5, socket: 0),
            replySocket: 0x26, router: nil, timeout: isFound ? .seconds(20) : .milliseconds(300)
        )
        #expect((match != nil) == isFound)
    }

    @Test("Of two hosts that match, the one with the exact name or in the own zone is used, whoever answers first", arguments: [
        ("\u{C8}cole", ["Zoo": ["\u{E8}cole", "\u{C8}cole"]], "\u{C8}cole", "Zoo"),
        ("Quadra", ["Accounting": ["Quadra"], "Zoo": ["Quadra"]], "Quadra", "Zoo"),
    ])
    func prefersTheBestHost(name: String, hosts: [String: [String]], expected: String, zone: String) async throws {
        // A nonextended network, where GetNetInfo names no zone.
        let router = AppleTalkRouterInfo(
            address: AppleTalkAddress(network: 1, node: 1, socket: 0),
            networkRange: AppleTalkNetworkRange(start: 1, end: 1), isExtended: false, defaultZone: nil
        )
        let io = ScriptedInspectorIO { sent in
            guard let parsed = NBPParser.parseSingleTupleRequest(sent.payload) else { return [] }
            return (hosts[parsed.tuple.zone] ?? []).enumerated().map { index, host in
                AppleTalkDatagram(
                    sourceNet: 1, sourceNode: 1, sourceSocket: NBPConstants.nisSocket,
                    destinationNet: parsed.tuple.network, destinationNode: parsed.tuple.node,
                    destinationSocket: parsed.tuple.socket, protocolType: DDPConstants.protocolNBP,
                    payload: NBPBuilder.lookupReplyPacket(id: parsed.id, tuples: [
                        NBPTuple(network: 1, node: UInt8(9 + index), socket: 39, object: host, type: "MLS 2.0", zone: "*"),
                    ])
                )
            }
        }
        let match = try await AppleTalkZoneDiscovery.findHost(
            named: name, types: ["MLS 2.0"], io: io, localAddress: AppleTalkAddress(network: 1, node: 5, socket: 0),
            replySocket: 0x26, router: router, zones: ["Accounting", "Zoo"], ownZone: "Zoo", timeout: .seconds(20)
        )
        #expect(match?.object == expected && match?.zone == zone)
    }

    @Test("Routed multi-zone lookup sends BrRq per zone and maps '*' reply zones back via NBP ID")
    func testRoutedMultiZoneAttribution() async throws {
        let router = AppleTalkRouterInfo(
            address: AppleTalkAddress(network: 100, node: 1, socket: 0),
            networkRange: AppleTalkNetworkRange(start: 100, end: 105),
            isExtended: true,
            defaultZone: "Engineering"
        )

        let io = ScriptedInspectorIO { sent in
            guard sent.protocolType == DDPConstants.protocolNBP,
                  let parsed = NBPParser.parseSingleTupleRequest(sent.payload),
                  parsed.function == NBPConstants.brRq else {
                return []
            }

            // Simulate classic responders that echo "*" in LkUp-Reply even for named zones
            let tuples: [NBPTuple]
            switch parsed.tuple.zone {
            case "Accounting":
                tuples = [
                    NBPTuple(network: 400, node: 10, socket: 250, object: "Payroll", type: "AFPServer", zone: "*"),
                ]
            case "Engineering":
                tuples = [
                    NBPTuple(network: 100, node: 42, socket: 250, object: "Quadra 800", type: "AFPServer", zone: "*"),
                    NBPTuple(network: 100, node: 42, socket: 4, object: "Quadra 800", type: "Workstation", zone: "Engineering"),
                ]
            case "Media Lab":
                tuples = [
                    NBPTuple(network: 310, node: 142, socket: 254, object: "PowerMac G4", type: "AFPServer", zone: "*"),
                    NBPTuple(network: 310, node: 199, socket: 249, object: "Marathon Arena", type: "Marathon Infinity", zone: "*"),
                ]
            default:
                tuples = []
            }

            guard !tuples.isEmpty else { return [] }
            let replyPayload = NBPBuilder.lookupReplyPacket(id: parsed.id, tuples: tuples)
            return [
                AppleTalkDatagram(
                    sourceNet: 100, sourceNode: 1, sourceSocket: NBPConstants.nisSocket,
                    destinationNet: parsed.tuple.network, destinationNode: parsed.tuple.node, destinationSocket: parsed.tuple.socket,
                    protocolType: DDPConstants.protocolNBP,
                    payload: replyPayload
                )
            ]
        }

        let results = try await AppleTalkZoneDiscovery.nbpLookupAcrossZones(
            io: io,
            localAddress: AppleTalkAddress(network: 100, node: 5, socket: 0),
            replySocket: 0x26,
            router: router,
            zones: ["Accounting", "Engineering", "Media Lab"],
            object: "=",
            type: "=",
            targetZone: nil,
            interface: "en0",
            timeout: .milliseconds(450),
            retryInterval: .milliseconds(300)
        )

        #expect(results.count == 5)
        let payroll = results.first { $0.object == "Payroll" }
        #expect(payroll?.zone == "Accounting")
        let q800AFP = results.first { $0.object == "Quadra 800" && $0.type == "AFPServer" }
        #expect(q800AFP?.zone == "Engineering")
        let marathon = results.first { $0.object == "Marathon Arena" }
        #expect(marathon?.zone == "Media Lab")

        // Verify BrRq packets were sent to router NIS for all 3 zones with distinct NBP IDs
        let sent = await io.sentDatagrams()
        let queriedZones = Set(sent.compactMap { NBPParser.parseSingleTupleRequest($0.payload)?.tuple.zone })
        #expect(queriedZones == Set(["Accounting", "Engineering", "Media Lab"]))
    }

    @Test("End-to-end inspectNetwork fetches ZIP GetZoneList and queries every zone")
    func testInspectNetworkEndToEnd() async throws {
        let io = ScriptedInspectorIO { sent in
            // 1. ZIP GetNetInfo Request -> reply with router & defaultZone
            if sent.protocolType == ZIPConstants.ddpProtocolType,
               ZIPParser.parseGetNetInfoRequest(sent.payload) != nil {
                let gniReply = ZIPBuilder.getNetInfoReply(
                    flags: ZIPConstants.flagZoneInvalid,
                    networkRange: AppleTalkNetworkRange(start: 100, end: 105),
                    requestedZoneName: "",
                    multicastAddress: [0x09, 0x00, 0x07, 0x00, 0x00, 0x11],
                    defaultZoneName: "Engineering"
                )
                return [
                    AppleTalkDatagram(
                        sourceNet: 100, sourceNode: 1, sourceSocket: ZIPConstants.socket,
                        destinationNet: 100, destinationNode: 5, destinationSocket: sent.sourceSocket,
                        protocolType: ZIPConstants.ddpProtocolType,
                        payload: gniReply
                    )
                ]
            }

            // 2. ZIP ATP GetZoneList -> return two zones
            if sent.protocolType == DDPConstants.protocolATP,
               let req = ZIPParser.parseATPQueryRequest(sent.payload),
               req.function == ZIPConstants.atpGetZoneList {
                let resp = ZIPBuilder.atpQueryReplyPacket(
                    transactionID: req.transactionID,
                    isLastPacket: true,
                    zones: ["Engineering", "LocalTalk"]
                )
                return [
                    AppleTalkDatagram(
                        sourceNet: 100, sourceNode: 1, sourceSocket: ZIPConstants.socket,
                        destinationNet: 100, destinationNode: 5, destinationSocket: sent.sourceSocket,
                        protocolType: DDPConstants.protocolATP,
                        payload: resp
                    )
                ]
            }

            // 3. NBP BrRq per zone
            if sent.protocolType == DDPConstants.protocolNBP,
               let parsed = NBPParser.parseSingleTupleRequest(sent.payload),
               parsed.function == NBPConstants.brRq {
                let tuples: [NBPTuple] = parsed.tuple.zone == "LocalTalk"
                    ? [NBPTuple(network: 200, node: 12, socket: 250, object: "ImageWriter II", type: "ImageWriter", zone: "*")]
                    : [NBPTuple(network: 100, node: 42, socket: 250, object: "Quadra 800", type: "AFPServer", zone: "Engineering")]
                let replyPayload = NBPBuilder.lookupReplyPacket(id: parsed.id, tuples: tuples)
                return [
                    AppleTalkDatagram(
                        sourceNet: 100, sourceNode: 1, sourceSocket: NBPConstants.nisSocket,
                        destinationNet: parsed.tuple.network, destinationNode: parsed.tuple.node, destinationSocket: parsed.tuple.socket,
                        protocolType: DDPConstants.protocolNBP,
                        payload: replyPayload
                    )
                ]
            }

            return []
        }

        let (_, inspection) = try await AppleTalkZoneDiscovery.inspectNetwork(
            interface: "en0",
            io: io,
            replySocket: 0x26,
            object: "=",
            type: "=",
            targetZone: nil,
            queryAllZones: true,
            probeTimeout: .seconds(2),
            queryTimeout: .seconds(2),
            lookupTimeout: .milliseconds(800),
            retryInterval: .milliseconds(300)
        )

        #expect(inspection.router?.address == AppleTalkAddress(network: 100, node: 1, socket: 0))
        #expect(inspection.myZone == "Engineering")
        #expect(inspection.zones == ["Engineering", "LocalTalk"])
        #expect(inspection.entities.count == 2)
        #expect(inspection.entities(inZone: "LocalTalk").map(\.object) == ["ImageWriter II"])
        #expect(inspection.entities(inZone: "Engineering").map(\.object) == ["Quadra 800"])
    }

    // MARK: - Zone Grouping, Filtering, Sorting & Categories

    @Test("NBPZoneInspectionResult groups by zone, filters by type/search, and sorts by all columns")
    func testGroupingFilteringAndSorting() {
        let entities = [
            NBPZoneEntity(object: "Quadra 800", type: "AFPServer", zone: "Engineering", network: 100, node: 42, socket: 250),
            NBPZoneEntity(object: "Quadra 800", type: "Workstation", zone: "Engineering", network: 100, node: 42, socket: 4),
            NBPZoneEntity(object: "AfterTalk", type: "TimeLord", zone: "Engineering", network: 100, node: 1, socket: 128),
            NBPZoneEntity(object: "ImageWriter II", type: "ImageWriter", zone: "LocalTalk", network: 200, node: 12, socket: 250),
            NBPZoneEntity(object: "Marathon Arena", type: "Marathon Infinity", zone: "Media Lab", network: 310, node: 199, socket: 249),
            NBPZoneEntity(object: "Local Mac", type: "Timbuktu", zone: "*", network: 65280, node: 5, socket: 248),
        ]

        let result = NBPZoneInspectionResult(
            router: nil,
            myZone: "Engineering",
            zones: ["Media Lab", "Engineering"],
            entities: entities
        )

        // Zones list includes inferred named zones sorted alphabetically (excluding "*")
        #expect(result.zones == ["Engineering", "LocalTalk", "Media Lab"])
        #expect(result.entityCount(inZone: "*") == 6)
        #expect(result.entityCount(inZone: "engineering") == 3)
        #expect(result.entityCount(inZone: "LocalTalk") == 1)

        // Grouped by zone places "*" last
        let grouped = result.entitiesByZone()
        #expect(grouped.map(\.zone) == ["Engineering", "LocalTalk", "Media Lab", "*"])

        // Distinct types per zone
        #expect(result.distinctTypes(inZone: "Engineering") == ["AFPServer", "TimeLord", "Workstation"])

        // Filter by type wildcard ("=" vs exact vs partial "≈")
        let writers = result.filterAndSort(zone: "*", typeFilter: "≈Writer")
        #expect(writers.map(\.object) == ["ImageWriter II"])

        // Filter by search text matching address or friendly type name
        let byAddr = result.filterAndSort(zone: "*", searchText: "310.199")
        #expect(byAddr.map(\.object) == ["Marathon Arena"])

        let byFriendly = result.filterAndSort(zone: "*", searchText: "Time Server")
        #expect(byFriendly.map(\.object) == ["AfterTalk"])

        // Sort by address ascending & descending
        let byAddrAsc = result.filterAndSort(sortBy: .address, ascending: true)
        #expect(byAddrAsc.first?.addressString == "100.1.128")
        #expect(byAddrAsc.last?.addressString == "65280.5.248")

        let byAddrDesc = result.filterAndSort(sortBy: .address, ascending: false)
        #expect(byAddrDesc.first?.addressString == "65280.5.248")

        // Sort by type ascending
        let byType = result.filterAndSort(zone: "Engineering", sortBy: .type, ascending: true)
        #expect(byType.map(\.type) == ["AFPServer", "TimeLord", "Workstation"])
    }

    @Test("NBPZoneEntity classifies service categories and normalizes AEP echo socket 4")
    func testEntityCategoriesAndEchoAddress() {
        let samples: [(String, NBPServiceCategory, String)] = [
            ("AFPServer", .fileServer, "File Server"),
            ("Workstation", .workstation, "Workstation"),
            ("PPCToolBox", .workstation, "Program Linking"),
            ("LaserWriter", .printer, "LaserWriter"),
            ("ImageWriter", .printer, "ImageWriter"),
            ("TimeLord", .timeService, "Time Server"),
            ("Timbuktu", .remoteAdmin, "Timbuktu"),
            ("Network Assistant", .remoteAdmin, "Network Assistant"),
            ("IPGATEWAY", .gateway, "MacIP Gateway"),
            ("Marathon Infinity", .game, "Marathon Infinity"),
            ("CustomService", .other, "CustomService"),
        ]

        for (typeName, expectedCategory, expectedFriendly) in samples {
            let entity = NBPZoneEntity(
                object: "Node",
                type: typeName,
                zone: "Engineering",
                network: 100,
                node: 42,
                socket: 250
            )
            #expect(entity.category == expectedCategory)
            #expect(entity.friendlyTypeName == expectedFriendly)
            #expect(entity.echoAddress == AppleTalkAddress(network: 100, node: 42, socket: 4))
            #expect(entity.addressString == "100.42.250")
            #expect(entity.nbpName == "Node:\(typeName)@Engineering")
        }
    }

    // MARK: - CLI `--type` / `--all` / `--zone` Handling & Formatting

    @Test("NBPDiscoverQuery preserves default AFPServer behavior and handles --type / --all / --zone")
    func testDiscoverQueryOptions() {
        // Default: AFPServer on local zone "*"
        let def = NBPDiscoverQuery()
        #expect(def.object == "=")
        #expect(def.type == "AFPServer")
        #expect(def.zone == "*")
        #expect(def.queryAllZones == false)
        #expect(def.isDefaultAFPServerMode == true)

        // --all without --zone or --type: all types across all discovered zones
        let allFlag = NBPDiscoverQuery(all: true)
        #expect(allFlag.type == "=")
        #expect(allFlag.zone == nil)
        #expect(allFlag.queryAllZones == true)
        #expect(allFlag.isWildcardType == true)
        #expect(allFlag.isDefaultAFPServerMode == false)

        // --type = without --zone: all types across all discovered zones
        let wildcardType = NBPDiscoverQuery(type: "=")
        #expect(wildcardType.type == "=")
        #expect(wildcardType.zone == nil)
        #expect(wildcardType.queryAllZones == true)

        // --type = --zone Engineering: all types in Engineering only
        let wildcardSingleZone = NBPDiscoverQuery(type: "=", zone: "Engineering")
        #expect(wildcardSingleZone.type == "=")
        #expect(wildcardSingleZone.zone == "Engineering")
        #expect(wildcardSingleZone.queryAllZones == false)

        // --type LaserWriter --all: LaserWriter across all discovered zones
        let printersAllZones = NBPDiscoverQuery(type: "LaserWriter", all: true)
        #expect(printersAllZones.type == "LaserWriter")
        #expect(printersAllZones.zone == nil)
        #expect(printersAllZones.queryAllZones == true)

        // --type TimeLord: TimeLord in local zone "*"
        let singleType = NBPDiscoverQuery(type: "TimeLord")
        #expect(singleType.type == "TimeLord")
        #expect(singleType.zone == "*")
        #expect(singleType.queryAllZones == false)

        // Explicit --zone "*" with --all stays scoped to local zone "*"
        let localOnlyAll = NBPDiscoverQuery(zone: "*", all: true)
        #expect(localOnlyAll.type == "=")
        #expect(localOnlyAll.zone == "*")
        #expect(localOnlyAll.queryAllZones == false)
    }

    @Test("NBPDiscoverFormatter produces aligned tabular and grouped CLI output")
    func testDiscoverFormatter() {
        let entities = [
            NBPZoneEntity(object: "Quadra 800", type: "AFPServer", zone: "Engineering", network: 100, node: 42, socket: 250),
            NBPZoneEntity(object: "ImageWriter II", type: "ImageWriter", zone: "LocalTalk", network: 200, node: 12, socket: 250),
        ]

        let table = NBPDiscoverFormatter.formatTable(entities: entities)
        let lines = table.split(separator: "\n").map(String.init)
        #expect(lines.count == 4)
        #expect(lines[0].contains("NAME"))
        #expect(lines[0].contains("TYPE"))
        #expect(lines[0].contains("ZONE"))
        #expect(lines[0].contains("ADDRESS"))
        #expect(lines[2].contains("Quadra 800"))
        #expect(lines[2].contains("100.42.250"))
        #expect(lines[3].contains("ImageWriter II"))
        #expect(lines[3].contains("200.12.250"))

        let grouped = NBPDiscoverFormatter.formatGroupedByZone(entities: entities)
        #expect(grouped.contains("Zone: Engineering (1)"))
        #expect(grouped.contains("Zone: LocalTalk (1)"))
    }

    // MARK: - Copilot Review Regression Tests (>255 Zones, Promiscuous Filtering, Blocking XPC IO)

    @Test("More than 255 zones are queried in bounded batches with zero NBP ID collision")
    func testMoreThan255ZonesBatchedWithoutIDCollision() async throws {
        let router = AppleTalkRouterInfo(
            address: AppleTalkAddress(network: 100, node: 1, socket: 0),
            networkRange: AppleTalkNetworkRange(start: 100, end: 105),
            isExtended: true,
            defaultZone: "Zone-001"
        )
        let zones = (1...260).map { String(format: "Zone-%03d", $0) }

        let io = ScriptedInspectorIO { sent in
            guard sent.protocolType == DDPConstants.protocolNBP,
                  let parsed = NBPParser.parseSingleTupleRequest(sent.payload),
                  parsed.function == NBPConstants.brRq else {
                return []
            }
            // Extract numeric index from "Zone-NNN" to construct unique node/net address
            let suffix = parsed.tuple.zone.split(separator: "-").last.flatMap { Int($0) } ?? 1
            let net = UInt16(1000 + suffix)
            let obj = "Host-\(parsed.tuple.zone)"
            // Echo "*" in LkUp-Reply so correct attribution proves no NBP ID collision occurred.
            let tuple = NBPTuple(network: net, node: 10, socket: 250, object: obj, type: "AFPServer", zone: "*")
            let replyPayload = NBPBuilder.lookupReplyPacket(id: parsed.id, tuples: [tuple])
            return [
                AppleTalkDatagram(
                    sourceNet: 100, sourceNode: 1, sourceSocket: NBPConstants.nisSocket,
                    destinationNet: parsed.tuple.network, destinationNode: parsed.tuple.node, destinationSocket: parsed.tuple.socket,
                    protocolType: DDPConstants.protocolNBP,
                    payload: replyPayload
                )
            ]
        }

        let results = try await AppleTalkZoneDiscovery.nbpLookupAcrossZones(
            io: io,
            localAddress: AppleTalkAddress(network: 100, node: 5, socket: 0),
            replySocket: 0x26,
            router: router,
            zones: zones,
            object: "=",
            type: "=",
            targetZone: nil,
            interface: "en0",
            timeout: .milliseconds(2500),
            retryInterval: .seconds(1)
        )

        #expect(results.count == 260)
        // Verify Zone-001 and Zone-256 (which would collide if IDs wrapped in one batch) both kept their exact zones!
        let host1 = results.first { $0.object == "Host-Zone-001" }
        let host256 = results.first { $0.object == "Host-Zone-256" }
        let host260 = results.first { $0.object == "Host-Zone-260" }
        #expect(host1?.zone == "Zone-001")
        #expect(host256?.zone == "Zone-256")
        #expect(host260?.zone == "Zone-260")
    }

    @Test("Late retransmission replies from batch 1 are drained before batch 2 reuses NBP IDs")
    func testMultiBatchDrainsLateRetransmissionBeforeReusingIDs() async throws {
        let router = AppleTalkRouterInfo(
            address: AppleTalkAddress(network: 100, node: 1, socket: 0),
            networkRange: AppleTalkNetworkRange(start: 100, end: 105),
            isExtended: true,
            defaultZone: "Zone-001"
        )
        let zones = (1...260).map { String(format: "Zone-%03d", $0) }

        let io = ScriptedInspectorIO { sent in
            guard sent.protocolType == DDPConstants.protocolNBP,
                  let parsed = NBPParser.parseSingleTupleRequest(sent.payload),
                  parsed.function == NBPConstants.brRq else {
                return []
            }
            let suffix = parsed.tuple.zone.split(separator: "-").last.flatMap { Int($0) } ?? 1
            let net = UInt16(1000 + suffix)
            let obj = "Host-\(parsed.tuple.zone)"
            let tuple = NBPTuple(network: net, node: 10, socket: 250, object: obj, type: "AFPServer", zone: "*")
            let replyPayload = NBPBuilder.lookupReplyPacket(id: parsed.id, tuples: [tuple])
            return [
                AppleTalkDatagram(
                    sourceNet: 100, sourceNode: 1, sourceSocket: NBPConstants.nisSocket,
                    destinationNet: parsed.tuple.network, destinationNode: parsed.tuple.node, destinationSocket: parsed.tuple.socket,
                    protocolType: DDPConstants.protocolNBP,
                    payload: replyPayload
                )
            ]
        }

        // Tight retryInterval (90ms) vs perBatchTimeout (100ms) forces a full 255-zone retransmission
        // burst right at batch 1's deadline so batch 1 replies are still queued when the deadline expires.
        let results = try await AppleTalkZoneDiscovery.nbpLookupAcrossZones(
            io: io,
            localAddress: AppleTalkAddress(network: 100, node: 5, socket: 0),
            replySocket: 0x26,
            router: router,
            zones: zones,
            object: "=",
            type: "=",
            targetZone: nil,
            interface: "en0",
            timeout: .milliseconds(200),
            retryInterval: .milliseconds(90)
        )

        #expect(results.count == 260)
        // Every Host-Zone-NNN must be attributed solely to Zone-NNN (zero stale batch-1 misattribution).
        for entity in results {
            #expect(entity.object == "Host-\(entity.zone)")
        }
    }

    @Test("Promiscuous reply filtering ignores unrelated nodes, networks, and destination sockets")
    func testPromiscuousReplyFiltering() async throws {
        let localAddr = AppleTalkAddress(network: 100, node: 5, socket: 0)
        let replySocket: UInt8 = 0x26

        let io = ScriptedInspectorIO { sent in
            guard sent.protocolType == DDPConstants.protocolNBP,
                  let (id, _) = NBPParser.parseLookupRequest(sent.payload) else {
                return []
            }
            let bogusOtherNode = AppleTalkDatagram(
                sourceNet: 100, sourceNode: 80, sourceSocket: NBPConstants.nisSocket,
                destinationNet: 100, destinationNode: 99, destinationSocket: replySocket,
                protocolType: DDPConstants.protocolNBP,
                payload: NBPBuilder.lookupReplyPacket(id: id, tuples: [
                    NBPTuple(network: 100, node: 80, socket: 250, object: "OtherNodeServer", type: "AFPServer", zone: "*")
                ])
            )
            let bogusOtherNet = AppleTalkDatagram(
                sourceNet: 200, sourceNode: 81, sourceSocket: NBPConstants.nisSocket,
                destinationNet: 200, destinationNode: 5, destinationSocket: replySocket,
                protocolType: DDPConstants.protocolNBP,
                payload: NBPBuilder.lookupReplyPacket(id: id, tuples: [
                    NBPTuple(network: 200, node: 81, socket: 250, object: "OtherNetServer", type: "AFPServer", zone: "*")
                ])
            )
            let bogusOtherSocket = AppleTalkDatagram(
                sourceNet: 100, sourceNode: 82, sourceSocket: NBPConstants.nisSocket,
                destinationNet: 100, destinationNode: 5, destinationSocket: 0x21,
                protocolType: DDPConstants.protocolNBP,
                payload: NBPBuilder.lookupReplyPacket(id: id, tuples: [
                    NBPTuple(network: 100, node: 82, socket: 250, object: "OtherSocketServer", type: "AFPServer", zone: "*")
                ])
            )
            let validOurs = AppleTalkDatagram(
                sourceNet: 100, sourceNode: 42, sourceSocket: NBPConstants.nisSocket,
                destinationNet: 100, destinationNode: 5, destinationSocket: replySocket,
                protocolType: DDPConstants.protocolNBP,
                payload: NBPBuilder.lookupReplyPacket(id: id, tuples: [
                    NBPTuple(network: 100, node: 42, socket: 250, object: "ValidServer", type: "AFPServer", zone: "*")
                ])
            )
            return [bogusOtherNode, bogusOtherNet, bogusOtherSocket, validOurs]
        }

        let results = try await AppleTalkZoneDiscovery.nbpLookupAcrossZones(
            io: io,
            localAddress: localAddr,
            replySocket: replySocket,
            router: nil,
            zones: [],
            object: "=",
            type: "=",
            targetZone: nil,
            timeout: .milliseconds(450),
            retryInterval: .milliseconds(300)
        )

        #expect(results.map(\.object) == ["ValidServer"])
    }

    @Test("Blocking readDDP transport (XPCDDPDatagramIO-style) honors deadline without overlapping reads", .timeLimit(.minutes(1)))
    func testBlockingTransportHonorsDeadlineWithoutOverlappingReads() async throws {
        /// Simulates `XPCDDPDatagramIO`: delivers one initial reply then parks indefinitely on
        /// `readDDP()` (ignoring Swift Task cancellation, just like `XPCConnection.call` waiting
        /// on `recvPacket`) until `close()` is called, while tracking maximum concurrent reads.
        actor BlockingXPCStyleIO: AppleTalkDatagramIO {
            var maxConcurrentReads = 0
            var totalReadsStarted = 0
            private var currentReads = 0
            private var repliedOnce = false
            private var isClosed = false
            private var incoming: [AppleTalkDatagram] = []
            private var waiter: CheckedContinuation<AppleTalkDatagram?, Never>?

            func open(interface: String, promiscuous: Bool) async throws {}
            func close() async {
                isClosed = true
                if let w = waiter {
                    waiter = nil
                    w.resume(returning: nil)
                }
            }
            func setLocalAddress(network: UInt16, node: UInt8) async throws {}

            func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {
                guard !repliedOnce,
                      protocolType == DDPConstants.protocolNBP,
                      let (id, req) = NBPParser.parseLookupRequest(payload) else {
                    return
                }
                repliedOnce = true
                let reply = AppleTalkDatagram(
                    sourceNet: 65280, sourceNode: 42, sourceSocket: NBPConstants.nisSocket,
                    destinationNet: req.network, destinationNode: req.node, destinationSocket: req.socket,
                    protocolType: DDPConstants.protocolNBP,
                    payload: NBPBuilder.lookupReplyPacket(id: id, tuples: [
                        NBPTuple(network: 65280, node: 42, socket: 250, object: "XPCMac", type: "AFPServer", zone: "*")
                    ])
                )
                if let w = waiter {
                    waiter = nil
                    w.resume(returning: reply)
                } else {
                    incoming.append(reply)
                }
            }

            func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {
                for p in payloads {
                    try await sendDDP(destination: destination, sourceSocket: sourceSocket, protocolType: protocolType, payload: p)
                }
            }

            func readDDP() async throws -> AppleTalkDatagram? {
                totalReadsStarted += 1
                currentReads += 1
                if currentReads > maxConcurrentReads {
                    maxConcurrentReads = currentReads
                }
                defer { currentReads -= 1 }

                if !incoming.isEmpty {
                    return incoming.removeFirst()
                }
                if isClosed {
                    return nil
                }
                // Park indefinitely until close() (mirrors XPCDDPDatagramIO's non-cancellable recvPacket).
                return await withCheckedContinuation { cont in
                    if !self.incoming.isEmpty {
                        cont.resume(returning: self.incoming.removeFirst())
                        return
                    }
                    if self.isClosed {
                        cont.resume(returning: nil)
                        return
                    }
                    self.waiter = cont
                }
            }
        }

        let io = BlockingXPCStyleIO()
        // Because the second readDDP() parks indefinitely until close() is called below,
        // returning from nbpLookupAcrossZones deterministically proves deadline enforcement
        // without relying on a brittle wall-clock upper bound under heavy parallel CI load.
        let results = try await AppleTalkZoneDiscovery.nbpLookupAcrossZones(
            io: io,
            localAddress: AppleTalkAddress(network: 65280, node: 1, socket: 0),
            replySocket: 0x26,
            router: nil,
            zones: [],
            object: "=",
            type: "=",
            targetZone: nil,
            timeout: .milliseconds(250),
            retryInterval: .seconds(1)
        )
        let maxConcurrent = await io.maxConcurrentReads
        let readsStarted = await io.totalReadsStarted
        await io.close()

        #expect(results.map(\.object) == ["XPCMac"])
        #expect(readsStarted >= 1)
        #expect(maxConcurrent == 1)
    }

    @Test("Classic AppleTalk LAN game NBP types classify as .game with friendly titles")
    func classicGameEntityClassification() {
        let cases: [(raw: String, expectedTitle: String)] = [
            ("Marathon", "Marathon"),
            ("Marathon 2", "Marathon 2"),
            ("Marathon Infinity", "Marathon Infinity"),
            ("Bolo", "Bolo"),
            ("Spectre Supreme", "Spectre Supreme"),
            ("NetTrek", "NetTrek"),
            ("MazeWars+", "MazeWars+"),
            ("Warcraft II", "Warcraft II"),
            ("Myth", "Myth"),
            ("Myth II", "Myth II"),
            ("Strategic Conquest", "Strategic Conquest"),
            ("StarCraft", "StarCraft"),
        ]

        for entry in cases {
            #expect(NBPZoneEntity.category(forType: entry.raw) == .game, "Expected .game for \(entry.raw)")
            #expect(NBPZoneEntity.friendlyTypeName(forType: entry.raw) == entry.expectedTitle)
            let entity = NBPZoneEntity(
                object: "Quadra 800",
                type: entry.raw,
                zone: "Studio",
                network: 100,
                node: 42,
                socket: 140
            )
            #expect(entity.isGameLobby)
        }

        // Non-game services must never misclassify as .game
        #expect(NBPZoneEntity.category(forType: "AFPServer") == .fileServer)
        #expect(NBPZoneEntity.category(forType: "LaserWriter") == .printer)
        #expect(NBPZoneEntity.category(forType: "Workstation") == .workstation)
    }
}
