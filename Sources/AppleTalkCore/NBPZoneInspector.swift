// NBPZoneInspector.swift
// AppleTalkCore
//
// InterPoll-style multi-zone NBP discovery, filtering, sorting, and CLI formatting.
// Strictly WASI-safe (uses FoundationEssentials + AppleTalkNameCodec; no ICU/NSString APIs).
//
// Protocol references (*Inside AppleTalk, Second Edition*, 1990):
// - Chapter 7 (Name Binding Protocol, pp. 7-4–7-17, Figs. 7-1 & 7-2; App. C p. C-9; App. D Table D-2):
//   - NBP `=` (`0x3D`) matches all objects or types; `≈` (MacRoman `0xC5`) is a single partial wildcard.
//   - NBP `*` (`0x2A`) in the zone field means "this node's zone", NOT "all zones" (Ch. 7 p. 7-5).
//   - On extended networks with a router (`A-ROUTER`), `*` must be replaced with the node's own zone
//     before sending `BrRq` (fn 1) to `A-ROUTER`'s NIS (socket 2) (Ch. 7 p. 7-11).
//   - On routerless single networks, no named zones exist; only `*` is valid via local broadcast `LkUp`
//     (fn 2) to DDP `(0, 0xFF, socket 2)` (Ch. 7 p. 7-9).
//   - `LkUp-Reply` (fn 3) tuples may echo `*` in the zone field even when responding to a named-zone
//     query (Ch. 7 pp. 7-13, 7-17); correlating the 8-bit NBP ID recovers the queried zone name.
// - Chapter 8 (Zone Information Protocol, pp. 8-7–8-20, Figs. 8-2–8-4):
//   - Paginated ATP `GetZoneList` (fn 8, 1-based `StartIndex`) can return more than 255 zones,
//     so multi-zone NBP lookups must batch queries into <= 255 distinct NBP IDs per batch.
// - Chapter 6 (AppleTalk Echo Protocol, Fig. 6-1 & App. C):
//   - Any discovered node's Echoer is statically assigned to DDP socket 4 (`AEPConstants.echoerSocket`).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

// MARK: - Service Classification & Entity Model

/// High-level functional category for a discovered NBP entity type
/// (*Inside AppleTalk*, 2nd Ed., Ch. 7 pp. 7-3–7-4).
///
/// Used by `AfterTalkGUI` to select period-authentic Classic Mac OS icons and
/// organize diverse AppleTalk services (`AFPServer`, `Workstation`, `PPCToolBox`,
/// `LaserWriter`, `ImageWriter`, `TimeLord`, `Timbuktu`, `Network Assistant`,
/// `IPGATEWAY`, and LAN game lobbies).
public enum NBPServiceCategory: String, CaseIterable, Equatable, Hashable, Sendable {
    /// AppleShare file server (`AFPServer`).
    case fileServer
    /// Classic Mac workstation or Program Linking endpoint (`Workstation`, `PPCToolBox`).
    case workstation
    /// PostScript or serial/AppleTalk printer (`LaserWriter`, `ImageWriter`, spoolers).
    case printer
    /// Remote screen sharing or classroom/network administration (`Timbuktu`, `Network Assistant`, `SNMP Agent`).
    case remoteAdmin
    /// AppleTalk network time server (`TimeLord`).
    case timeService
    /// MacIP / KIP gateway or AppleTalk router (`IPGATEWAY`, `IPADDRESS`, `AppleRouter`).
    case gateway
    /// Classic Mac AppleTalk LAN game lobby (`Marathon`, `Bolo`, `Spectre`, `NetTrek`, etc.).
    case game
    /// Any other custom or unrecognized NBP entity type.
    case other
}

/// Sort column selector for InterPoll-style NBP entity tables in `AfterTalkGUI` and CLI output.
public enum NBPEntitySortField: Int, CaseIterable, Equatable, Sendable {
    /// Sort by NBP object name (Table D-2 case-insensitive, *Inside AppleTalk* App. D p. D-3).
    case name = 0
    /// Sort by NBP entity type (Table D-2 case-insensitive).
    case type = 1
    /// Sort by AppleTalk zone name (Table D-2 case-insensitive).
    case zone = 2
    /// Sort numerically by `(network, node, socket)` internet socket address (Ch. 4 p. 4-5).
    case address = 3
}

/// A single NBP entity discovered on an AppleTalk network or routed internet, combining
/// the wire tuple (*Inside AppleTalk*, 2nd Ed., Ch. 7 Fig. 7-2 p. 7-15) with its resolved
/// zone name and local capture interface.
public struct NBPZoneEntity: Identifiable, Equatable, Hashable, Sendable {
    /// Stable unique identifier combining interface, NBP `object:type:zone`, and `net.node.socket`.
    public let id: String
    /// NBP entity object name (`<= 32` MacRoman bytes, Ch. 7 p. 7-15).
    public let object: String
    /// NBP entity type name (`<= 32` MacRoman bytes, Ch. 7 p. 7-15).
    public let type: String
    /// Resolved AppleTalk zone name (`"*"` on a routerless single network, or the concrete
    /// zone name correlated via NBP ID when a responder echoed `"*"` per Ch. 7 p. 7-17).
    public let zone: String
    /// 16-bit AppleTalk internet network number (`UInt16`).
    public let network: UInt16
    /// 8-bit AppleTalk node ID (`UInt8`).
    public let node: UInt8
    /// 8-bit DDP socket number (`UInt8`) where this entity listens.
    public let socket: UInt8
    /// 8-bit per-socket NBP alias enumerator (`0...255`, Ch. 7 p. 7-9 & Fig. 7-2 p. 7-15).
    public let enumerator: UInt8
    /// Local interface or transport specification where the entity was observed (e.g., `"en0"`, `"vmenet0"`, `"ltoudp://..."`).
    public let interface: String

    /// Create an `NBPZoneEntity` from explicit NBP fields and DDP internet socket address.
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
        // Per Inside AppleTalk Ch. 7 p. 7-17, an empty zone string is equivalent to "*".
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

    /// Create an `NBPZoneEntity` from a decoded wire `NBPTuple`, substituting `resolvedZone`
    /// when the responder returned `"*"` or empty for the zone field (*Inside AppleTalk*, 2nd Ed.,
    /// Ch. 7 pp. 7-13, 7-17).
    public init(tuple: NBPTuple, resolvedZone: String? = nil, interface: String = "") {
        let effectiveZone: String
        // Ch. 7 p. 7-17: LkUp-Reply tuples often contain "*" even for named-zone queries.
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

    /// Concrete DDP internet socket address (`network.node.socket`) of the registered entity.
    public var address: AppleTalkAddress {
        AppleTalkAddress(network: network, node: node, socket: socket)
    }

    /// AppleTalk Echo Protocol (AEP) Echoer address for this entity's node: same `network` and `node`
    /// with statically assigned socket `4` (*Inside AppleTalk*, 2nd Ed., Ch. 6 p. 6-3 & App. C).
    public var echoAddress: AppleTalkAddress {
        AppleTalkAddress(network: network, node: node, socket: AEPConstants.echoerSocket)
    }

    /// Dotted `net.node.socket` representation.
    public var addressString: String {
        "\(network).\(node).\(socket)"
    }

    /// Short `net.node` representation (node address without socket).
    public var nodeAddressString: String {
        "\(network).\(node)"
    }

    /// Canonical `object:type@zone` NBP entity string (*Inside AppleTalk*, 2nd Ed., Ch. 7 p. 7-4).
    public var nbpName: String {
        "\(object):\(type)@\(zone)"
    }

    /// Functional category for this entity's NBP type.
    public var category: NBPServiceCategory {
        Self.category(forType: type)
    }

    /// True when this NBP entity advertises a Classic Mac AppleTalk LAN multiplayer game lobby
    /// (e.g., Marathon, Marathon 2, Marathon Infinity, Bolo, Spectre Supreme, NetTrek, MazeWars+,
    /// Warcraft II, Myth, Strategic Conquest).
    public var isGameLobby: Bool {
        category == .game
    }

    /// Human-friendly display label for well-known Classic Mac NBP entity types.
    public var friendlyTypeName: String {
        Self.friendlyTypeName(forType: type)
    }

    /// Classify an NBP entity type string into an `NBPServiceCategory` using WASI-safe ASCII folding.
    ///
    /// Per *Inside AppleTalk, Second Edition* (1990), Chapter 7 (pp. 7-3–7-4), NBP entity types are
    /// 1–32 byte MacRoman strings registered by each network service or multiplayer game host.
    public static func category(forType rawType: String) -> NBPServiceCategory {
        let lower = asciiLowercased(trimWhitespace(rawType))
        switch lower {
        case "afpserver":
            return .fileServer
        case "workstation", "ppctoolbox", "macintosh", "a/ux":
            return .workstation
        case "laserwriter", "imagewriter", "deskjet", "stylewriter", "lq":
            return .printer
        case "timbuktu", "timbuktu host", "timbuktu host windows", "timbuktu pro", "mls 2.0", "network assistant", "apple network assistant", "snmp agent", "appleevent":
            return .remoteAdmin
        case "timelord":
            return .timeService
        case "ipgateway", "ipaddress", "applerouter", "cisco router":
            return .gateway
        case "marathon", "marathon 2", "marathon2", "marathon infinity", "aleph one",
             "bolo",
             "spectre", "spectre vr", "spectre supreme",
             "nettrek",
             "mazewars", "mazewars+", "maze wars", "maze wars+", "super maze wars",
             "warcraft", "warcraft ii", "warcraft 2", "starcraft",
             "myth", "myth: the fallen lords", "myth ii", "myth ii: soulblighter",
             "strategic conquest", "strategic conquest iv", "strategic conquest 4",
             "doom", "doom ii", "quake", "duke nukem 3d", "hexen", "heretic",
             "spaceward ho!", "spaceward ho", "f/a-18 hornet", "a-10 attack!",
             "escape velocity", "ares", "netrisk":
            return .game
        default:
            if lower.contains("writer") || lower.contains("printer") || lower.contains("spooler") {
                return .printer
            }
            if lower.contains("timbuktu") || lower.contains("network assistant") {
                return .remoteAdmin
            }
            if lower.contains("marathon")
                || lower.contains("spectre")
                || lower.contains("mazewars")
                || lower.contains("maze wars")
                || lower.contains("nettrek")
                || lower.contains("warcraft")
                || lower.contains("starcraft")
                || lower.contains("strategic conquest")
                || lower.contains("game")
                || lower.contains("lobby") {
                return .game
            }
            return .other
        }
    }

    /// Map a well-known Classic Mac NBP type name to a human-readable service or game title.
    public static func friendlyTypeName(forType rawType: String) -> String {
        let trimmed = trimWhitespace(rawType)
        switch asciiLowercased(trimmed) {
        case "afpserver": return "File Server"
        case "workstation": return "Workstation"
        case "a/ux": return "A/UX Workstation"
        case "ppctoolbox": return "Program Linking"
        case "laserwriter": return "LaserWriter"
        case "imagewriter": return "ImageWriter"
        case "timelord": return "Time Server"
        case "timbuktu", "timbuktu host", "timbuktu host windows": return "Timbuktu"
        case "mls 2.0", "network assistant": return "Network Assistant"
        case "ipgateway": return "MacIP Gateway"
        case "ipaddress": return "MacIP Host"
        case "marathon": return "Marathon"
        case "marathon 2", "marathon2": return "Marathon 2"
        case "marathon infinity": return "Marathon Infinity"
        case "aleph one": return "Aleph One"
        case "bolo": return "Bolo"
        case "spectre": return "Spectre"
        case "spectre vr": return "Spectre VR"
        case "spectre supreme": return "Spectre Supreme"
        case "nettrek": return "NetTrek"
        case "mazewars", "mazewars+", "maze wars", "maze wars+": return "MazeWars+"
        case "super maze wars": return "Super Maze Wars"
        case "warcraft": return "Warcraft"
        case "warcraft ii", "warcraft 2": return "Warcraft II"
        case "starcraft": return "StarCraft"
        case "myth", "myth: the fallen lords": return "Myth"
        case "myth ii", "myth ii: soulblighter": return "Myth II"
        case "strategic conquest": return "Strategic Conquest"
        case "strategic conquest iv", "strategic conquest 4": return "Strategic Conquest IV"
        case "doom": return "DOOM"
        case "doom ii": return "DOOM II"
        case "quake": return "Quake"
        case "spaceward ho!", "spaceward ho": return "Spaceward Ho!"
        default: return trimmed.isEmpty ? rawType : trimmed
        }
    }
}

// MARK: - Inspection Snapshot & Grouping / Filtering

/// Immutable snapshot of an InterPoll-style multi-zone AppleTalk ZIP & NBP inspection
/// (*Inside AppleTalk*, 2nd Ed., Ch. 7 & Ch. 8).
///
/// Provides WASI-safe zone grouping, NBP wildcard filtering (`=` and `≈`, App. D Table D-2),
/// free-text search, and deterministic multi-column sorting.
public struct NBPZoneInspectionResult: Equatable, Sendable {
    /// Sentinel value representing "All Zones" in inspector UI selection and filtering.
    public static let allZonesSentinel = "*"

    /// Discovered local AppleTalk router (`A-ROUTER`, Ch. 5 & Ch. 8), or `nil` on a routerless cable.
    public let router: AppleTalkRouterInfo?
    /// This node's default/local zone (`ThisZone`), learned from ZIP `GetNetInfo` or `GetMyZone` (Ch. 8 pp. 8-7, 8-16).
    public let myZone: String?
    /// Deduplicated, Table D-2 sorted list of named AppleTalk zones discovered via ZIP `GetZoneList` (Ch. 8 p. 8-8)
    /// and/or observed on discovered entities.
    public let zones: [String]
    /// All NBP entities discovered across the queried zones.
    public let entities: [NBPZoneEntity]

    /// Empty inspection result with no router, no zones, and no entities.
    public static let empty = NBPZoneInspectionResult(router: nil, myZone: nil, zones: [], entities: [])

    /// Construct an inspection snapshot, normalizing and deduplicating the discovered zone list.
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

    /// Return all entities belonging to `zone` (`nil`, `""`, or `"*"` returns every entity across all zones).
    /// Zone matching uses MacRoman Appendix D Table D-2 case folding.
    public func entities(inZone zone: String?) -> [NBPZoneEntity] {
        guard let zone = zone.map(trimWhitespace), !zone.isEmpty, zone != Self.allZonesSentinel else {
            return entities
        }
        return entities.filter { AppleTalkNameCodec.equalsCaseInsensitive($0.zone, zone) }
    }

    /// Count of discovered entities in `zone` (`nil` or `"*"` returns total entity count).
    public func entityCount(inZone zone: String?) -> Int {
        entities(inZone: zone).count
    }

    /// Group entities by zone name (sorted per Table D-2, placing routerless `"*"` last when mixed with named zones).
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
    /// sorted alphabetically per Appendix D Table D-2.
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

    /// Filter entities by zone, NBP entity type pattern (`nil`, `""`, or `"="` matches all types;
    /// supports exact Table D-2 matches and `≈` partial wildcards per Ch. 7 p. 7-5), and free-text
    /// search across object, type, friendly type name, zone, and `net.node.socket`, then sort.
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

    /// Pure deterministic sorting comparator for NBP entity tables with stable tie-breakers
    /// (`name -> type -> zone -> address`).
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
            // Deterministic tie-breakers: name -> type -> zone -> address.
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
///
/// Encodes the CLI option precedence rules:
/// - Default (neither `--type` nor `--all`): queries `=:AFPServer@*` on the local zone.
/// - `--all` without `--type`: widens type to `"="`.
/// - `--all` or `--type =` without `--zone`: sets `queryAllZones = true` to fetch all zones
///   via ZIP `GetZoneList` (*Inside AppleTalk* Ch. 8 p. 8-8) and query each zone via NBP `BrRq`.
/// - Explicit `--zone <name>` (including `"*"`): scopes the lookup strictly to that single zone.
public struct NBPDiscoverQuery: Equatable, Sendable {
    /// NBP object filter (`"="` for all objects, or exact/partial `≈` pattern).
    public let object: String
    /// NBP entity type filter (`"AFPServer"` by default, `"="` for all types).
    public let type: String
    /// Explicit zone requested by user (`nil` when sweeping all discovered zones).
    public let zone: String?
    /// True when discovery should fetch the ZIP zone list and query every discovered zone.
    public let queryAllZones: Bool
    /// Discovery timeout in seconds (clamped to `>= 0.2`).
    public let timeoutSeconds: Double

    /// Effective zone for single-zone lookups (`"*"` when `zone == nil`).
    public var effectiveSingleZone: String {
        zone ?? "*"
    }

    /// True if querying all types (`=`) or a partial wildcard (`≈`, MacRoman `0xC5`).
    public var isWildcardType: Bool {
        type == "=" || type.contains("≈")
    }

    /// True if default `AFPServer`-only single-zone behavior is active.
    public var isDefaultAFPServerMode: Bool {
        !queryAllZones && AppleTalkNameCodec.equalsCaseInsensitive(type, "AFPServer")
    }

    /// Resolve CLI `--name`, `--type`, `--zone`, `--all`, and `--timeout` arguments into a normalized query.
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

/// Clean tabular and zone-grouped CLI output formatters for `aft talk discover` (WASI-safe).
public enum NBPDiscoverFormatter {
    /// Format discovered NBP entities as an aligned fixed-column table (`NAME`, `TYPE`, `ZONE`, `ADDRESS`).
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

// MARK: - Single-Reader Datagram Inbox (Deadline-Aware & Cancellation-Safe)

/// Single-reader actor wrapping any `AppleTalkDatagramIO` for deadline-bounded,
/// cancellation-safe reception without ever leaving overlapping `readDDP()` calls pending.
///
/// Essential for `XPCDDPDatagramIO` (whose `recvPacket` callback blocks indefinitely when no
/// packets arrive and does not handle Swift Task cancellation) as well as `AppleTalkSocket`.
internal actor AppleTalkDatagramInbox {
    private let io: any AppleTalkDatagramIO
    private var buffer: [AppleTalkDatagram] = []
    private var waiter: CheckedContinuation<AppleTalkDatagram?, Never>?
    private var waiterTimerTask: Task<Void, Never>?
    private var waiterGen: UInt64 = 0
    private var readTask: Task<Void, Never>?
    private var idleSleepTask: Task<Void, Never>?
    private var isStopped = false

    /// Create an inbox backed by `io`. Call `start()` before awaiting `next(until:)`.
    init(io: any AppleTalkDatagramIO) {
        self.io = io
    }

    /// Spawn the single background `io.readDDP()` pump and wait until the reader task
    /// has begun executing so immediate sends never race a cold-start task queue.
    func start() async {
        guard readTask == nil, !isStopped else { return }
        let io = self.io
        await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
            readTask = Task(priority: .userInitiated) { [weak self] in
                started.resume()
                while !Task.isCancelled {
                    do {
                        if let datagram = try await io.readDDP() {
                            await self?.push(datagram)
                        } else {
                            // Avoid busy-spinning on non-blocking IOs that return nil immediately;
                            // wakeReader() cancels this sleep as soon as new probes are transmitted.
                            await self?.sleepBrieflyWhenIdle()
                        }
                    } catch {
                        await self?.stop()
                        return
                    }
                }
            }
        }
    }

    /// Cancel any idle polling sleep inside the reader pump (called right after sending probes).
    func wakeReader() {
        idleSleepTask?.cancel()
        idleSleepTask = nil
    }

    private func sleepBrieflyWhenIdle() async {
        guard !isStopped, !Task.isCancelled else { return }
        let sleeper = Task<Void, Never> {
            _ = try? await Task.sleep(for: .milliseconds(1))
        }
        idleSleepTask = sleeper
        await sleeper.value
        if idleSleepTask == sleeper {
            idleSleepTask = nil
        }
    }

    /// Stop the background reader, cancel pending timers, and wake any blocked waiter with `nil`.
    func stop() {
        isStopped = true
        idleSleepTask?.cancel()
        idleSleepTask = nil
        waiterTimerTask?.cancel()
        waiterTimerTask = nil
        readTask?.cancel()
        readTask = nil
        if let w = waiter {
            waiter = nil
            w.resume(returning: nil)
        }
    }

    /// Drain all datagrams currently buffered without waiting on the underlying transport.
    func drainBuffered() -> [AppleTalkDatagram] {
        guard !buffer.isEmpty else { return [] }
        let drained = buffer
        buffer.removeAll(keepingCapacity: true)
        return drained
    }

    private func push(_ datagram: AppleTalkDatagram) {
        guard !isStopped else { return }
        if let w = waiter {
            waiter = nil
            waiterTimerTask?.cancel()
            waiterTimerTask = nil
            w.resume(returning: datagram)
        } else if buffer.count < 4096 {
            buffer.append(datagram)
        }
    }

    /// Pop the next received datagram before `deadline`, returning `nil` on timeout, stop, or cancellation.
    /// Always drains already-buffered datagrams immediately even if `ContinuousClock.now >= deadline`.
    func next(until deadline: ContinuousClock.Instant) async -> AppleTalkDatagram? {
        if !buffer.isEmpty {
            return buffer.removeFirst()
        }
        if isStopped || Task.isCancelled || ContinuousClock.now >= deadline {
            return nil
        }

        waiterGen &+= 1
        let gen = waiterGen
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<AppleTalkDatagram?, Never>) in
                if !self.buffer.isEmpty {
                    cont.resume(returning: self.buffer.removeFirst())
                    return
                }
                if self.isStopped || Task.isCancelled || ContinuousClock.now >= deadline {
                    cont.resume(returning: nil)
                    return
                }
                self.waiter = cont
                self.waiterTimerTask?.cancel()
                self.waiterTimerTask = Task { [weak self] in
                    try? await Task.sleep(until: deadline, clock: .continuous)
                    guard !Task.isCancelled else { return }
                    await self?.expireWaiter(generation: gen)
                }
            }
        } onCancel: {
            Task { await self.expireWaiter(generation: gen) }
        }
    }

    private func expireWaiter(generation: UInt64) {
        guard generation == waiterGen else { return }
        waiterTimerTask?.cancel()
        waiterTimerTask = nil
        if let w = waiter {
            waiter = nil
            if !buffer.isEmpty {
                w.resume(returning: buffer.removeFirst())
            } else {
                w.resume(returning: nil)
            }
        }
    }
}

// MARK: - Multi-Zone NBP Discovery Extension on AppleTalkZoneDiscovery

extension AppleTalkZoneDiscovery {
    /// Maximum number of zones queried concurrently in a single NBP batch.
    ///
    /// Per *Inside AppleTalk*, 2nd Ed., Ch. 7 Fig. 7-1 (p. 7-14), the NBP ID field is 1 byte;
    /// reserving `0` leaves 255 distinct non-zero NBP IDs (`1...255`). Because ZIP `GetZoneList`
    /// pagination (Ch. 8 pp. 8-7–8-8) can return more than 255 zones, zones are processed in
    /// bounded batches of at most 255 so IDs are never reused while an earlier batch is in flight.
    public static let maxZonesPerNBPBatch = 255

    /// Query NBP entities across one specific zone or across every discovered zone
    /// (*Inside AppleTalk*, 2nd Ed., Ch. 7 pp. 7-9–7-17 & Ch. 8 pp. 8-18–8-20).
    ///
    /// - When `router` is present:
    ///   - Sends NBP `BrRq` (fn 1) unicast to `A-ROUTER`'s NIS (socket 2) in batches of at most
    ///     `maxZonesPerNBPBatch` (255) zones, assigning a unique non-zero 8-bit NBP ID per zone
    ///     within each batch and draining the batch before reusing IDs.
    ///   - Correlates each `LkUp-Reply` (fn 3) by verifying its destination socket and local node/network
    ///     before matching its 8-bit NBP ID, so promiscuous captures cannot inject unrelated traffic.
    /// - When `router` is `nil`:
    ///   - Rejects concrete non-`"*"` zone requests (returns `[]`, Ch. 7 p. 7-9).
    ///   - Broadcasts NBP `LkUp` (fn 2, `@*`) on the local link.
    public static func nbpLookupAcrossZones(
        io: any AppleTalkDatagramIO,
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
        // Use a single deadline-aware, cancellation-safe inbox for non-LocalAppleTalkService transports
        // (such as XPCDDPDatagramIO and AppleTalkSocket) so readDDP never hangs past deadline or overlaps.
        let inbox: AppleTalkDatagramInbox?
        if io is LocalAppleTalkService {
            inbox = nil
        } else {
            let created = AppleTalkDatagramInbox(io: io)
            await created.start()
            inbox = created
        }
        defer {
            if let inbox {
                Task { await inbox.stop() }
            }
        }

        return try await nbpLookupAcrossZones(
            io: io,
            inbox: inbox,
            localAddress: localAddress,
            replySocket: replySocket,
            router: router,
            zones: zones,
            object: object,
            type: type,
            targetZone: targetZone,
            interface: interface,
            timeout: timeout,
            retryInterval: retryInterval
        )
    }

    internal static func nbpLookupAcrossZones(
        io: any AppleTalkDatagramIO,
        inbox: AppleTalkDatagramInbox?,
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

        // Inside AppleTalk Ch. 7 p. 7-9: on a routerless single network, named zones cannot exist.
        if router == nil, let z = cleanTargetZone, !z.isEmpty, z != "*" {
            return []
        }

        let replyAddr = AppleTalkAddress(
            network: localAddress.network,
            node: localAddress.node,
            socket: replySocket
        )

        struct ZoneProbe {
            let nbpID: UInt8
            let zone: String
            let packet: Data
            let destinations: [AppleTalkAddress]
        }

        // Partition target zones into batches of <= 255 so every active probe has a unique non-zero 8-bit NBP ID.
        let probeBatches: [[ZoneProbe]]
        if let router {
            let targetZones: [String]
            if let explicit = cleanTargetZone, !explicit.isEmpty {
                // Ch. 7 p. 7-11: substitute ThisZone for "*" on extended networks before sending BrRq.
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
                targetZones = deduped.isEmpty ? [router.effectiveNBPZone(for: "*")] : deduped
            }

            let routerNIS = AppleTalkAddress(
                network: router.address.network,
                node: router.address.node,
                socket: NBPConstants.nisSocket
            )

            var batches: [[ZoneProbe]] = []
            var offset = 0
            while offset < targetZones.count {
                let end = min(offset + maxZonesPerNBPBatch, targetZones.count)
                let slice = targetZones[offset..<end]
                var batch: [ZoneProbe] = []
                batch.reserveCapacity(slice.count)
                // Random starting offset within 1...255 avoids colliding with stale replies from prior runs.
                var nextID = UInt8.random(in: 1...255)
                for z in slice {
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
                    batch.append(ZoneProbe(nbpID: id, zone: effectiveZone, packet: pkt, destinations: [routerNIS]))
                }
                batches.append(batch)
                offset = end
            }
            probeBatches = batches
        } else {
            let id = UInt8.random(in: 1...255)
            // Ch. 7 p. 7-9: routerless single network broadcasts LkUp (fn 2) with zone "*".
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
            probeBatches = [[ZoneProbe(nbpID: id, zone: "*", packet: pkt, destinations: dests)]]
        }

        var seenKeys = Set<String>()
        var results: [NBPZoneEntity] = []
        let batchCount = max(1, probeBatches.count)
        // Distribute total timeout evenly across batches (minimum 100ms per batch if multiple batches).
        let perBatchTimeout: Duration = batchCount == 1
            ? timeout
            : max(.milliseconds(100), timeout / batchCount)

        for (batchIndex, batch) in probeBatches.enumerated() {
            guard !Task.isCancelled else { break }

            var zoneByID: [UInt8: String] = [:]
            zoneByID.reserveCapacity(batch.count)
            for probe in batch {
                zoneByID[probe.nbpID] = probe.zone
            }

            /// Process one received DDP datagram against the active batch's `zoneByID` map.
            /// Returns `true` when the datagram is an NBP `LkUp-Reply` matching this batch's
            /// reply socket, local address, and one of this batch's in-flight 8-bit NBP IDs.
            @discardableResult
            func processDatagram(_ datagram: AppleTalkDatagram) -> Bool {
                // Verify DDP protocol type, local destination socket, and local node/network
                // so promiscuous captures (LocalAppleTalkService) never admit other nodes' replies.
                guard datagram.protocolType == DDPConstants.protocolNBP,
                      datagram.destinationSocket == replySocket,
                      isAddressedToLocalNode(datagram, localAddress: localAddress),
                      datagram.payload.count >= 2 else {
                    return false
                }

                // Byte 0 high nibble must be 3 (LkUp-Reply); byte 1 is echoed NBP ID (Ch. 7 Fig. 7-1).
                let base = datagram.payload.startIndex
                guard (datagram.payload[base] >> 4) == NBPConstants.lookupReply else { return false }
                let replyID = datagram.payload[base + 1]
                guard let queriedZone = zoneByID[replyID] else { return false }

                let tuples = NBPParser.parseLookupReply(datagram.payload)
                for tuple in tuples {
                    // Guard against non-conforming responders ignoring object/type wildcards.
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
                return true
            }

            // Send initial probe burst for this batch before starting the reply collection timer,
            // so sending large batches (up to 255 zones) never consumes the reply window.
            for probe in batch {
                for dest in probe.destinations {
                    try await io.sendDDP(
                        destination: dest,
                        sourceSocket: replySocket,
                        protocolType: DDPConstants.protocolNBP,
                        payload: probe.packet
                    )
                }
            }
            await inbox?.wakeReader()

            var lastSend = ContinuousClock.now
            let batchDeadline = lastSend + perBatchTimeout

            while !Task.isCancelled && ContinuousClock.now < batchDeadline {
                if ContinuousClock.now - lastSend >= retryInterval {
                    for probe in batch {
                        for dest in probe.destinations {
                            try await io.sendDDP(
                                destination: dest,
                                sourceSocket: replySocket,
                                protocolType: DDPConstants.protocolNBP,
                                payload: probe.packet
                            )
                        }
                    }
                    await inbox?.wakeReader()
                    lastSend = ContinuousClock.now
                }

                let stepDeadline = min(batchDeadline, lastSend + retryInterval)
                if let datagram = try await readDatagram(from: io, inbox: inbox, until: stepDeadline) {
                    processDatagram(datagram)
                } else if ContinuousClock.now < stepDeadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
            }

            // Inside AppleTalk Ch. 7 Fig. 7-1 (p. 7-14) & Ch. 8 (pp. 8-7–8-8):
            // NBP IDs are 8-bit (1...255), so querying >255 zones across multiple batches on the
            // same reply socket reuses NBP IDs in subsequent batches. Before starting the next
            // batch, drain any replies still queued in the transport or inbox reader pump (e.g.,
            // from a late retransmission burst under heavy scheduler or ASan load) until matching
            // replies go quiet. Otherwise stale LkUp-Reply tuples echoing zone "*" from batch N
            // can collide with batch N+1's reused NBP IDs and be misattributed to batch N+1's zones.
            if batchIndex + 1 < probeBatches.count {
                let quietWindow: Duration = .milliseconds(100)
                let drainCap = ContinuousClock.now + max(.seconds(2), perBatchTimeout)
                var quietDeadline = min(drainCap, ContinuousClock.now + quietWindow)
                while !Task.isCancelled && ContinuousClock.now < quietDeadline {
                    if let datagram = try await readDatagram(from: io, inbox: inbox, until: quietDeadline) {
                        if processDatagram(datagram) {
                            quietDeadline = min(drainCap, ContinuousClock.now + quietWindow)
                        }
                    } else {
                        break
                    }
                }
            }

            // Drain any replies already queued in the inbox even if the batch deadline elapsed
            // during heavy scheduler load.
            if let inbox {
                for datagram in await inbox.drainBuffered() {
                    processDatagram(datagram)
                }
            }
        }

        return NBPZoneInspectionResult.sortEntities(results, by: .name, ascending: true)
    }

    /// One-shot InterPoll-style inspection: acquires an AppleTalk address, probes `A-ROUTER`
    /// via ZIP `GetNetInfo` / RTMP Request (*Inside AppleTalk* Ch. 5 & Ch. 8), fetches the full
    /// zone list via paginated ATP `GetZoneList`, and queries NBP entities across all discovered
    /// zones (or a specific zone when `queryAllZones == false`).
    ///
    /// Uses a single shared `AppleTalkDatagramInbox` across the router probe, ZIP zone queries,
    /// and NBP lookup phases on non-`LocalAppleTalkService` transports (including `XPCDDPDatagramIO`)
    /// so `recvPacket` calls never overlap and timeouts/cancellation always fire promptly.
    public static func inspectNetwork(
        interface: String,
        io: any AppleTalkDatagramIO,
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
        let inbox: AppleTalkDatagramInbox?
        if io is LocalAppleTalkService {
            inbox = nil
        } else {
            let created = AppleTalkDatagramInbox(io: io)
            await created.start()
            inbox = created
        }
        defer {
            if let inbox {
                Task { await inbox.stop() }
            }
        }

        let (localAddress, discovery) = try await acquireRoutedAddress(
            interface: interface,
            io: io,
            inbox: inbox,
            replySocket: replySocket,
            fetchZoneList: true,
            probeTimeout: probeTimeout,
            queryTimeout: queryTimeout
        )

        let effectiveTargetZone: String? = queryAllZones ? nil : (targetZone ?? "*")
        let entities = try await nbpLookupAcrossZones(
            io: io,
            inbox: inbox,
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

    /// Check whether a received DDP datagram is addressed to `localAddress` (ignoring other
    /// stations' replies captured in promiscuous mode; `0` acts as an unspecified wildcard per Ch. 4 p. 4-21).
    private static func isAddressedToLocalNode(
        _ datagram: AppleTalkDatagram,
        localAddress: AppleTalkAddress
    ) -> Bool {
        let nodeMatches = datagram.destinationNode == localAddress.node
            || datagram.destinationNode == 0
            || localAddress.node == 0
        guard nodeMatches else { return false }

        let netMatches = datagram.destinationNet == localAddress.network
            || datagram.destinationNet == 0
            || localAddress.network == 0
        return netMatches
    }

    private static func readDatagram(
        from io: any AppleTalkDatagramIO,
        inbox: AppleTalkDatagramInbox?,
        until deadline: ContinuousClock.Instant
    ) async throws -> AppleTalkDatagram? {
        if let local = io as? LocalAppleTalkService {
            return try await local.readDDP(until: deadline)
        }
        if let inbox {
            return await inbox.next(until: deadline)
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
