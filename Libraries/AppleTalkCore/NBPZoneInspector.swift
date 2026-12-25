// NBPZoneInspector.swift
// AppleTalkCore
//
// InterPoll-style multi-zone NBP discovery, filtering, sorting, and CLI formatting.
// Strictly WASI-safe (uses FoundationEssentials + AppleTalkNameCodec; no ICU/NSString APIs).
//
// Per Inside AppleTalk 2nd Ed., Ch. 7 (pp. 7-4..7-17) & Ch. 8 (pp. 8-7..8-20):
// - NBP `=` matches any object or type; `≈` (MacRoman 0xC5) is a single partial wildcard.
// - NBP `*` in the zone field means "this node's zone", NOT "all zones".
// - To inspect all zones on a routed internet, first fetch zones via ZIP `GetZoneList`
//   and then issue NBP `BrRq` (`<object>:<type>@<zone>`) per zone with distinct NBP IDs
//   so replies echoing `*` are attributed to the exact zone queried.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

// MARK: - Service Classification & Entity Model

/// High-level category for a discovered NBP service type.
public enum NBPServiceCategory: String, CaseIterable, Equatable, Hashable, Sendable {
    case fileServer
    case workstation
    case printer
    case remoteAdmin
    case timeService
    case gateway
    case game
    case other
}

/// Sort column for NBP entity tables (used by InterPoll GUI and CLI output).
public enum NBPEntitySortField: Int, CaseIterable, Equatable, Sendable {
    case name = 0
    case type = 1
    case zone = 2
    case address = 3
}

/// A single NBP entity discovered on an AppleTalk network or internet.
public struct NBPZoneEntity: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let object: String
    public let type: String
    public let zone: String
    public let network: UInt16
    public let node: UInt8
    public let socket: UInt8
    public let enumerator: UInt8
    public let interface: String

    public init(
        object: String,
        type: String,
        zone: String,
        network: UInt16,
        node: UInt8,
        socket: UInt8,
        enumerator: UInt8 = 0,
        interface: String = ""
    ) {
        let normalizedZone = zone.isEmpty ? "*" : zone
        let ifacePrefix = interface.isEmpty ? "" : "\(interface)|"
        self.id = "\(ifacePrefix)\(object):\(type):\(normalizedZone)@\(network).\(node).\(socket)"
        self.object = object
        self.type = type
        self.zone = normalizedZone
        self.network = network
        self.node = node
        self.socket = socket
        self.enumerator = enumerator
        self.interface = interface
    }

    public init(tuple: NBPTuple, resolvedZone: String? = nil, interface: String = "") {
        let effectiveZone: String
        if let resolvedZone, !resolvedZone.isEmpty, (tuple.zone.isEmpty || tuple.zone == "*") {
            effectiveZone = resolvedZone
        } else {
            effectiveZone = tuple.zone.isEmpty ? "*" : tuple.zone
        }
        self.init(
            object: tuple.object,
            type: tuple.type,
            zone: effectiveZone,
            network: tuple.network,
            node: tuple.node,
            socket: tuple.socket,
            enumerator: tuple.enumerator,
            interface: interface
        )
    }

    /// Concrete DDP internet socket address of the registered entity.
    public var address: AppleTalkAddress {
        AppleTalkAddress(network: network, node: node, socket: socket)
    }

    /// AEP Echoer address for this entity's node (DDP socket 4).
    public var echoAddress: AppleTalkAddress {
        AppleTalkAddress(network: network, node: node, socket: AEPConstants.echoerSocket)
    }

    /// Dotted `net.node.socket` representation.
    public var addressString: String {
        "\(network).\(node).\(socket)"
    }

    /// Short `net.node` representation.
    public var nodeAddressString: String {
        "\(network).\(node)"
    }

    /// Canonical `object:type@zone` string.
    public var nbpName: String {
        "\(object):\(type)@\(zone)"
    }

    /// Categorizes well-known Classic Mac NBP entity types.
    public var category: NBPServiceCategory {
        Self.category(forType: type)
    }

    /// Friendly human-readable description of the NBP entity type.
    public var friendlyTypeName: String {
        Self.friendlyTypeName(forType: type)
    }

    public static func category(forType rawType: String) -> NBPServiceCategory {
        let lower = asciiLowercased(rawType)
        switch lower {
        case "afpserver":
            return .fileServer
        case "workstation", "ppctoolbox", "macintosh":
            return .workstation
        case "laserwriter", "imagewriter", "deskjet", "stylewriter", "lq":
            return .printer
        case "timbuktu", "timbuktu pro", "network assistant", "apple network assistant", "snmp agent", "appleevent":
            return .remoteAdmin
        case "timelord":
            return .timeService
        case "ipgateway", "ipaddress", "applerouter", "cisco router":
            return .gateway
        case "marathon", "marathon 2", "marathon infinity", "bolo", "spectre", "spectre vr", "nettrek", "starcraft", "warcraft ii", "doom", "quake":
            return .game
        default:
            if lower.contains("writer") || lower.contains("printer") || lower.contains("spooler") {
                return .printer
            }
            if lower.contains("timbuktu") || lower.contains("network assistant") {
                return .remoteAdmin
            }
            if lower.contains("marathon") || lower.contains("game") || lower.contains("lobby") {
                return .game
            }
            return .other
        }
    }

    public static func friendlyTypeName(forType rawType: String) -> String {
        switch asciiLowercased(rawType) {
        case "afpserver": return "File Server"
        case "workstation": return "Workstation"
        case "ppctoolbox": return "Program Linking"
        case "laserwriter": return "LaserWriter"
        case "imagewriter": return "ImageWriter"
        case "timelord": return "Time Server"
        case "timbuktu": return "Timbuktu"
        case "network assistant": return "Network Assistant"
        case "ipgateway": return "MacIP Gateway"
        case "ipaddress": return "MacIP Host"
        default: return rawType
        }
    }
}

// MARK: - Inspection Snapshot & Grouping / Filtering

/// Complete result of an InterPoll-style multi-zone AppleTalk NBP & ZIP inspection.
public struct NBPZoneInspectionResult: Equatable, Sendable {
    /// Sentinel value representing "All Zones" in inspector UI/filtering.
    public static let allZonesSentinel = "*"

    public let router: AppleTalkRouterInfo?
    public let myZone: String?
    public let zones: [String]
    public let entities: [NBPZoneEntity]

    public static let empty = NBPZoneInspectionResult(router: nil, myZone: nil, zones: [], entities: [])

    public init(
        router: AppleTalkRouterInfo?,
        myZone: String?,
        zones: [String],
        entities: [NBPZoneEntity]
    ) {
        self.router = router
        self.myZone = myZone
        self.zones = Self.deduplicatedSortedZones(zones, extraFrom: entities)
        self.entities = entities
    }

    /// Return all entities belonging to `zone` (`nil` or `"*"` returns every entity across all zones).
    public func entities(inZone zone: String?) -> [NBPZoneEntity] {
        guard let zone = zone.map(trimWhitespace), !zone.isEmpty, zone != Self.allZonesSentinel else {
            return entities
        }
        return entities.filter { AppleTalkNameCodec.equalsCaseInsensitive($0.zone, zone) }
    }

    /// Count of discovered entities in `zone` (`nil` or `"*"` returns total count).
    public func entityCount(inZone zone: String?) -> Int {
        entities(inZone: zone).count
    }

    /// Group entities by zone name (sorted case-insensitively, placing `"*"` last when mixed with named zones).
    public func entitiesByZone() -> [(zone: String, entities: [NBPZoneEntity])] {
        var buckets: [[UInt8]: (display: String, list: [NBPZoneEntity])] = [:]
        for entity in entities {
            let key = AppleTalkNameCodec.normalizedBytes(entity.zone)
            var bucket = buckets[key] ?? (entity.zone, [])
            bucket.list.append(entity)
            buckets[key] = bucket
        }
        return buckets.values
            .sorted { lhs, rhs in
                if lhs.display == "*" && rhs.display != "*" { return false }
                if rhs.display == "*" && lhs.display != "*" { return true }
                return compareNamesAscending(lhs.display, rhs.display)
            }
            .map { bucket in
                let sorted = Self.sortEntities(bucket.list, by: .name, ascending: true)
                return (zone: bucket.display, entities: sorted)
            }
    }

    /// Distinct NBP entity types present in `zone` (or across all zones when `zone` is `nil`/`"*"`),
    /// sorted alphabetically (Table D-2 case-insensitive).
    public func distinctTypes(inZone zone: String? = nil) -> [String] {
        var seen = Set<[UInt8]>()
        var result: [String] = []
        for entity in entities(inZone: zone) {
            let key = AppleTalkNameCodec.normalizedBytes(entity.type)
            if seen.insert(key).inserted {
                result.append(entity.type)
            }
        }
        return result.sorted(by: compareNamesAscending)
    }

    /// Filter entities by zone, NBP entity type pattern (`nil`, `""`, or `"="` means all types;
    /// supports exact match and `≈` partial wildcards), and free-text search across name/type/zone/address,
    /// then sort by the selected column.
    public func filterAndSort(
        zone: String? = nil,
        typeFilter: String? = nil,
        searchText: String = "",
        sortBy: NBPEntitySortField = .name,
        ascending: Bool = true
    ) -> [NBPZoneEntity] {
        let inZone = entities(inZone: zone)

        let cleanType = typeFilter.map(trimWhitespace) ?? ""
        let byType: [NBPZoneEntity]
        if cleanType.isEmpty || cleanType == "=" {
            byType = inZone
        } else {
            byType = inZone.filter {
                AppleTalkNameCodec.matchesNBPField(pattern: cleanType, value: $0.type)
            }
        }

        let needle = asciiLowercased(trimWhitespace(searchText))
        let matched: [NBPZoneEntity]
        if needle.isEmpty {
            matched = byType
        } else {
            matched = byType.filter { entity in
                asciiLowercased(entity.object).contains(needle)
                    || asciiLowercased(entity.type).contains(needle)
                    || asciiLowercased(entity.zone).contains(needle)
                    || entity.addressString.contains(needle)
                    || asciiLowercased(entity.friendlyTypeName).contains(needle)
            }
        }

        return Self.sortEntities(matched, by: sortBy, ascending: ascending)
    }

    /// Pure deterministic sorting comparator for NBP entity tables.
    public static func sortEntities(
        _ list: [NBPZoneEntity],
        by field: NBPEntitySortField,
        ascending: Bool
    ) -> [NBPZoneEntity] {
        list.sorted { a, b in
            let primary: ComparisonOrder
            switch field {
            case .name:
                primary = compareNames(a.object, b.object)
            case .type:
                primary = compareNames(a.type, b.type)
            case .zone:
                primary = compareNames(a.zone, b.zone)
            case .address:
                primary = compareAddresses(a, b)
            }
            if primary != .same {
                return ascending ? (primary == .ascending) : (primary == .descending)
            }
            // Deterministic tie-breakers: name -> type -> zone -> address
            let byName = compareNames(a.object, b.object)
            if byName != .same { return byName == .ascending }
            let byType = compareNames(a.type, b.type)
            if byType != .same { return byType == .ascending }
            let byZone = compareNames(a.zone, b.zone)
            if byZone != .same { return byZone == .ascending }
            return compareAddresses(a, b) == .ascending
        }
    }

    private static func deduplicatedSortedZones(_ zones: [String], extraFrom entities: [NBPZoneEntity]) -> [String] {
        var seen = Set<[UInt8]>()
        var result: [String] = []
        for z in zones {
            let trimmed = trimWhitespace(z)
            guard !trimmed.isEmpty, trimmed != "*" else { continue }
            let key = AppleTalkNameCodec.normalizedBytes(trimmed)
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        for e in entities {
            let trimmed = trimWhitespace(e.zone)
            guard !trimmed.isEmpty, trimmed != "*" else { continue }
            let key = AppleTalkNameCodec.normalizedBytes(trimmed)
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        return result.sorted(by: compareNamesAscending)
    }
}

// MARK: - CLI Discover Query Options & Table Formatter

/// Resolved NBP discovery query parameters for `aft talk discover`.
public struct NBPDiscoverQuery: Equatable, Sendable {
    public let object: String
    public let type: String
    /// Explicit zone requested by user (`nil` when sweeping all discovered zones).
    public let zone: String?
    /// True when discovery should fetch the ZIP zone list and query every discovered zone.
    public let queryAllZones: Bool
    /// Discovery timeout in seconds.
    public let timeoutSeconds: Double

    /// Effective zone for single-zone lookups (`"*"` when `zone == nil`).
    public var effectiveSingleZone: String {
        zone ?? "*"
    }

    /// True if querying all types (`=`) or a partial wildcard (`≈`).
    public var isWildcardType: Bool {
        type == "=" || type.contains("≈")
    }

    /// True if default `AFPServer`-only single-zone behavior is active.
    public var isDefaultAFPServerMode: Bool {
        !queryAllZones && AppleTalkNameCodec.equalsCaseInsensitive(type, "AFPServer")
    }

    public init(
        name: String = "=",
        type: String? = nil,
        zone: String? = nil,
        all: Bool = false,
        timeout: Double = 3.0
    ) {
        let trimmedObj = trimWhitespace(name)
        self.object = trimmedObj.isEmpty ? "=" : trimmedObj

        let trimmedType = type.map(trimWhitespace) ?? ""
        if !trimmedType.isEmpty {
            self.type = trimmedType
        } else if all {
            self.type = "="
        } else {
            self.type = "AFPServer"
        }

        let trimmedZone = zone.map(trimWhitespace) ?? ""
        if !trimmedZone.isEmpty {
            self.zone = trimmedZone
            self.queryAllZones = false
        } else if all || self.type == "=" {
            self.zone = nil
            self.queryAllZones = true
        } else {
            self.zone = "*"
            self.queryAllZones = false
        }

        self.timeoutSeconds = max(0.2, timeout)
    }
}

/// Clean tabular and zone-grouped CLI output formatters for `aft talk discover`.
public enum NBPDiscoverFormatter {
    /// Format discovered NBP entities as an aligned table (`NAME`, `TYPE`, `ZONE`, `ADDRESS`).
    public static func formatTable(
        entities: [NBPZoneEntity],
        sanitize: (String) -> String = { $0 }
    ) -> String {
        guard !entities.isEmpty else { return "" }

        let sorted = NBPZoneInspectionResult.sortEntities(entities, by: .zone, ascending: true)
        let rows: [(name: String, type: String, zone: String, address: String)] = sorted.map { e in
            (
                name: sanitize(e.object),
                type: sanitize(e.type),
                zone: sanitize(e.zone),
                address: e.addressString
            )
        }

        let nameW = max(4, rows.map(\.name.count).max() ?? 4)
        let typeW = max(4, rows.map(\.type.count).max() ?? 4)
        let zoneW = max(4, rows.map(\.zone.count).max() ?? 4)
        let addrW = max(7, rows.map(\.address.count).max() ?? 7)

        var lines: [String] = []
        lines.reserveCapacity(rows.count + 2)
        lines.append(
            "\(padRight("NAME", to: nameW))  \(padRight("TYPE", to: typeW))  \(padRight("ZONE", to: zoneW))  ADDRESS"
        )
        lines.append(
            "\(String(repeating: "-", count: nameW))  \(String(repeating: "-", count: typeW))  \(String(repeating: "-", count: zoneW))  \(String(repeating: "-", count: addrW))"
        )
        for row in rows {
            lines.append(
                "\(padRight(row.name, to: nameW))  \(padRight(row.type, to: typeW))  \(padRight(row.zone, to: zoneW))  \(row.address)"
            )
        }
        return lines.joined(separator: "\n")
    }

    /// Format discovered NBP entities grouped by zone with indented tabular rows.
    public static func formatGroupedByZone(
        entities: [NBPZoneEntity],
        sanitize: (String) -> String = { $0 }
    ) -> String {
        guard !entities.isEmpty else { return "" }
        let result = NBPZoneInspectionResult(router: nil, myZone: nil, zones: [], entities: entities)
        let groups = result.entitiesByZone()

        let allRows = entities.map { (sanitize($0.object), sanitize($0.type)) }
        let nameW = max(4, allRows.map(\.0.count).max() ?? 4)
        let typeW = max(4, allRows.map(\.1.count).max() ?? 4)

        var sections: [String] = []
        for group in groups {
            let zoneLabel = group.zone == "*" ? "* (Local Network)" : sanitize(group.zone)
            var lines: [String] = ["Zone: \(zoneLabel) (\(group.entities.count))"]
            for e in group.entities {
                let n = sanitize(e.object)
                let t = sanitize(e.type)
                lines.append("  \(padRight(n, to: nameW))  \(padRight(t, to: typeW))  \(e.addressString)")
            }
            sections.append(lines.joined(separator: "\n"))
        }
        return sections.joined(separator: "\n\n")
    }

    private static func padRight(_ text: String, to width: Int) -> String {
        if text.count >= width { return text }
        return text + String(repeating: " ", count: width - text.count)
    }
}

// MARK: - Multi-Zone NBP Discovery Extension on AppleTalkZoneDiscovery

extension AppleTalkZoneDiscovery {
    /// Query NBP entities across one specific zone or across every discovered zone.
    ///
    /// - When `router` is present:
    ///   - Sends NBP `BrRq` unicast to `A-ROUTER`'s NIS (socket 2) for each target zone,
    ///     assigning a distinct `nbpID` per zone so `LkUp-Reply` tuples echoing `"*"` are
    ///     accurately attributed to the exact zone queried (Inside AppleTalk Ch. 7 p. 7-11).
    /// - When `router` is `nil`:
    ///   - Rejects concrete non-`"*"` zone requests (returns `[]`, Ch. 7 p. 7-9).
    ///   - Broadcasts NBP `LkUp` (`@*`) on the local link.
    public static func nbpLookupAcrossZones(
        io: AppleTalkDatagramIO,
        localAddress: AppleTalkAddress,
        replySocket: UInt8,
        router: AppleTalkRouterInfo?,
        zones: [String] = [],
        object: String = "=",
        type: String = "=",
        targetZone: String? = nil,
        interface: String = "",
        timeout: Duration = .seconds(3),
        retryInterval: Duration = .seconds(1)
    ) async throws -> [NBPZoneEntity] {
        let cleanObj = trimWhitespace(object).isEmpty ? "=" : trimWhitespace(object)
        let cleanType = trimWhitespace(type).isEmpty ? "=" : trimWhitespace(type)
        let cleanTargetZone = targetZone.map(trimWhitespace)

        // On a routerless single network, concrete named zones cannot exist (Ch. 7 p. 7-9).
        if router == nil, let z = cleanTargetZone, !z.isEmpty, z != "*" {
            return []
        }

        let replyAddr = AppleTalkAddress(
            network: localAddress.network,
            node: localAddress.node,
            socket: replySocket
        )

        // Build per-zone probe list with unique NBP IDs so concurrent replies map cleanly back to zones.
        struct ZoneProbe {
            let nbpID: UInt8
            let zone: String
            let packet: Data
            let destinations: [AppleTalkAddress]
        }

        var probes: [ZoneProbe] = []
        var zoneByID: [UInt8: String] = [:]

        if let router {
            let targetZones: [String]
            if let explicit = cleanTargetZone, !explicit.isEmpty {
                targetZones = [router.effectiveNBPZone(for: explicit)]
            } else {
                var deduped: [String] = []
                var seenZoneKeys = Set<[UInt8]>()
                for z in zones {
                    let tz = trimWhitespace(z)
                    guard !tz.isEmpty else { continue }
                    let key = AppleTalkNameCodec.normalizedBytes(tz)
                    if seenZoneKeys.insert(key).inserted {
                        deduped.append(tz)
                    }
                }
                if deduped.isEmpty {
                    targetZones = [router.effectiveNBPZone(for: "*")]
                } else {
                    targetZones = deduped
                }
            }

            let routerNIS = AppleTalkAddress(
                network: router.address.network,
                node: router.address.node,
                socket: NBPConstants.nisSocket
            )
            var nextID = UInt8.random(in: 1...255)
            for z in targetZones {
                let effectiveZone = router.effectiveNBPZone(for: z)
                let id = nextID
                nextID = nextID == 255 ? 1 : (nextID + 1)
                let pkt = NBPBuilder.broadcastRequestPacket(
                    object: cleanObj,
                    type: cleanType,
                    zone: effectiveZone,
                    id: id,
                    address: replyAddr
                )
                probes.append(ZoneProbe(nbpID: id, zone: effectiveZone, packet: pkt, destinations: [routerNIS]))
                zoneByID[id] = effectiveZone
            }
        } else {
            let id = UInt8.random(in: 1...255)
            let pkt = NBPBuilder.lookupPacket(
                object: cleanObj,
                type: cleanType,
                zone: "*",
                id: id,
                address: replyAddr
            )
            var dests: [AppleTalkAddress] = [
                AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket)
            ]
            if localAddress.network != 0 {
                dests.append(AppleTalkAddress(network: localAddress.network, node: 0xFF, socket: NBPConstants.nisSocket))
            }
            probes.append(ZoneProbe(nbpID: id, zone: "*", packet: pkt, destinations: dests))
            zoneByID[id] = "*"
        }

        let deadline = ContinuousClock.now + timeout
        var lastSend = ContinuousClock.now - retryInterval
        var seenKeys = Set<String>()
        var results: [NBPZoneEntity] = []

        while !Task.isCancelled && ContinuousClock.now < deadline {
            if ContinuousClock.now - lastSend >= retryInterval {
                for probe in probes {
                    for dest in probe.destinations {
                        try await io.sendDDP(
                            destination: dest,
                            sourceSocket: replySocket,
                            protocolType: DDPConstants.protocolNBP,
                            payload: probe.packet
                        )
                    }
                }
                lastSend = ContinuousClock.now
            }

            let stepDeadline = min(deadline, lastSend + retryInterval)
            if let datagram = try await readDatagram(from: io, until: stepDeadline) {
                guard datagram.protocolType == DDPConstants.protocolNBP,
                      datagram.payload.count >= 2 else { continue }
                let replyID = datagram.payload[datagram.payload.startIndex + 1]
                guard let queriedZone = zoneByID[replyID] else { continue }

                let tuples = NBPParser.parseLookupReply(datagram.payload)
                for tuple in tuples {
                    // Guard against non-conforming responders ignoring object/type filters
                    guard AppleTalkNameCodec.matchesNBPField(pattern: cleanObj, value: tuple.object),
                          AppleTalkNameCodec.matchesNBPField(pattern: cleanType, value: tuple.type) else {
                        continue
                    }
                    let entity = NBPZoneEntity(
                        tuple: tuple,
                        resolvedZone: queriedZone,
                        interface: interface
                    )
                    let normObj = AppleTalkNameCodec.normalizedBytes(entity.object)
                    let normType = AppleTalkNameCodec.normalizedBytes(entity.type)
                    let normZone = AppleTalkNameCodec.normalizedBytes(entity.zone)
                    let dedupeKey = "\(entity.network).\(entity.node).\(entity.socket)|\(normObj)|\(normType)|\(normZone)"
                    if seenKeys.insert(dedupeKey).inserted {
                        results.append(entity)
                    }
                }
            } else if ContinuousClock.now < stepDeadline {
                try await Task.sleep(for: .milliseconds(15))
            }
        }

        return NBPZoneInspectionResult.sortEntities(results, by: .name, ascending: true)
    }

    /// One-shot InterPoll-style inspection: acquires address, probes `A-ROUTER` via ZIP/RTMP,
    /// fetches all zones via ZIP `GetZoneList`, and queries NBP entities across all discovered zones
    /// (or a specific zone when `queryAllZones == false`).
    public static func inspectNetwork(
        interface: String,
        io: AppleTalkDatagramIO,
        replySocket: UInt8,
        object: String = "=",
        type: String = "=",
        targetZone: String? = nil,
        queryAllZones: Bool = true,
        probeTimeout: Duration = .milliseconds(400),
        queryTimeout: Duration = .milliseconds(1200),
        lookupTimeout: Duration = .seconds(3),
        retryInterval: Duration = .seconds(1)
    ) async throws -> (localAddress: AppleTalkAddress, result: NBPZoneInspectionResult) {
        let (localAddress, discovery) = try await acquireRoutedAddress(
            interface: interface,
            io: io,
            replySocket: replySocket,
            fetchZoneList: true,
            probeTimeout: probeTimeout,
            queryTimeout: queryTimeout
        )

        let effectiveTargetZone: String? = queryAllZones ? nil : (targetZone ?? "*")
        let entities = try await nbpLookupAcrossZones(
            io: io,
            localAddress: localAddress,
            replySocket: replySocket,
            router: discovery.router,
            zones: discovery.zones,
            object: object,
            type: type,
            targetZone: effectiveTargetZone,
            interface: interface,
            timeout: lookupTimeout,
            retryInterval: retryInterval
        )

        let inspection = NBPZoneInspectionResult(
            router: discovery.router,
            myZone: discovery.myZone,
            zones: discovery.zones,
            entities: entities
        )
        return (localAddress, inspection)
    }

    private static func readDatagram(
        from io: AppleTalkDatagramIO,
        until deadline: ContinuousClock.Instant
    ) async throws -> AppleTalkDatagram? {
        if let local = io as? LocalAppleTalkService {
            return try await local.readDDP(until: deadline)
        }
        if io is AppleTalkSocket {
            return await withTaskGroup(of: AppleTalkDatagram?.self) { group in
                group.addTask { try? await io.readDDP() }
                group.addTask {
                    try? await Task.sleep(until: deadline, clock: .continuous)
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
        }
        return try await io.readDDP()
    }
}

// MARK: - WASI-Safe String & Comparison Helpers

private enum ComparisonOrder {
    case ascending
    case same
    case descending
}

private func trimWhitespace(_ s: String) -> String {
    guard let first = s.firstIndex(where: { !$0.isWhitespace }),
          let last = s.lastIndex(where: { !$0.isWhitespace }) else {
        return ""
    }
    return String(s[first...last])
}

private func asciiLowercased(_ s: String) -> String {
    var out = ""
    out.reserveCapacity(s.utf8.count)
    for scalar in s.unicodeScalars {
        if scalar.value >= 65 && scalar.value <= 90 {
            out.unicodeScalars.append(UnicodeScalar(scalar.value + 32)!)
        } else {
            out.unicodeScalars.append(scalar)
        }
    }
    return out
}

private func compareNames(_ lhs: String, _ rhs: String) -> ComparisonOrder {
    let a = AppleTalkNameCodec.normalizedBytes(lhs)
    let b = AppleTalkNameCodec.normalizedBytes(rhs)
    let count = min(a.count, b.count)
    for i in 0..<count {
        if a[i] < b[i] { return .ascending }
        if a[i] > b[i] { return .descending }
    }
    if a.count < b.count { return .ascending }
    if a.count > b.count { return .descending }
    return .same
}

private func compareNamesAscending(_ lhs: String, _ rhs: String) -> Bool {
    compareNames(lhs, rhs) == .ascending
}

private func compareAddresses(_ lhs: NBPZoneEntity, _ rhs: NBPZoneEntity) -> ComparisonOrder {
    if lhs.network != rhs.network {
        return lhs.network < rhs.network ? .ascending : .descending
    }
    if lhs.node != rhs.node {
        return lhs.node < rhs.node ? .ascending : .descending
    }
    if lhs.socket != rhs.socket {
        return lhs.socket < rhs.socket ? .ascending : .descending
    }
    return .same
}
