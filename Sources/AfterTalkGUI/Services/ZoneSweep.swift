// ZoneSweep.swift
// AfterTalkGUI
//
// Which zone behind the router to search next for the Network Map, and what was found there.

import AfterTalkClient
import Foundation

/// Searches the zones behind other routers and tunnels for the Network Map, one after the other.
///
/// The Chooser asks for one zone at a time, the chosen one. The map shows the devices of all zones, so they
/// are searched too, but slowly: each lookup (*Inside AppleTalk*, 2nd Ed., Chapter 7, p. 7-8) is broadcast on
/// every network of its zone, and those belong to other people.
struct ZoneSweep {
    typealias Instant = ContinuousClock.Instant

    /// The time between two lookups, whatever zones they are for.
    static let pace: Duration = .seconds(1)
    /// How soon a zone is asked again after the first and second lookup, since a lookup or its answers can get lost.
    static let firstIntervals: [Duration] = [.seconds(10), .seconds(20)]
    /// How often a zone that is open on the map is asked after that, and how often the others are.
    static let openInterval: Duration = .seconds(30)
    static let closedInterval: Duration = .seconds(300)
    /// After this time without lookups, a zone starts again as if it were new.
    static let restartTime: Duration = .seconds(600)

    private struct Zone {
        /// The last lookups, at most three. A device that answered none of them is gone.
        var lookups: [Instant] = []
        var entries: [String: (entry: DiscoveredServer, seen: Instant)] = [:]
    }

    /// By ``NetworkMapSnapshot/zoneKey(_:)``.
    private var zones: [String: Zone] = [:]
    private var lastLookup: Instant?

    /// The zone to ask now, which counts as asked. Nil if none is due.
    mutating func next(of names: [String], open: Set<String>, now: Instant = .now) -> String? {
        if let lastLookup, now - lastLookup < Self.pace { return nil }
        let keys = Set(names.map(NetworkMapSnapshot.zoneKey))
        for key in zones.keys where !keys.contains(key) { zones[key] = nil }

        // New zones come first, and of those the open ones.
        func overdue(_ name: String) -> Duration? {
            let key = NetworkMapSnapshot.zoneKey(name), isOpen = open.contains(key)
            guard let zone = zones[key], let last = zone.lookups.last else {
                return .seconds(isOpen ? 2_000_000 : 1_000_000)
            }
            let steady = isOpen ? Self.openInterval : Self.closedInterval
            let interval = zone.lookups.count <= Self.firstIntervals.count ? Self.firstIntervals[zone.lookups.count - 1] : steady
            let late = now - last - interval
            return late >= .zero ? late : nil
        }
        let due = names.compactMap { name in overdue(name).map { (name: name, late: $0) } }
        guard let name = due.max(by: { $0.late < $1.late })?.name else { return nil }

        var zone = zones[NetworkMapSnapshot.zoneKey(name)] ?? Zone()
        if let last = zone.lookups.last, now - last > Self.restartTime { zone.lookups = [] }
        if zone.lookups.count == 3 {
            zone.entries = zone.entries.filter { $0.value.seen >= zone.lookups[0] }
            zone.lookups.removeFirst()
        }
        zone.lookups.append(now)
        zones[NetworkMapSnapshot.zoneKey(name)] = zone
        lastLookup = now
        return name
    }

    /// Takes an answer to the lookup for `zone`. Anyone can send answers, with names and addresses they make up,
    /// so more names than networks have are not taken.
    mutating func add(_ entry: DiscoveredServer, in zone: String, now: Instant = .now) {
        guard var known = zones[NetworkMapSnapshot.zoneKey(zone)] else { return }
        let id = "\(entry.object.lowercased()):\(entry.type.lowercased())@\(entry.addressString)"
        if known.entries[id] == nil {
            let all = zones.values.reduce(0) { $0 + $1.entries.count }
            let ofNode = known.entries.values.count { $0.entry.network == entry.network && $0.entry.node == entry.node }
            guard all < NBPBrowseService.maxEntries, ofNode < NBPBrowseService.maxEntriesPerNode else { return }
        }
        known.entries[id] = (entry, now)
        zones[NetworkMapSnapshot.zoneKey(zone)] = known
    }

    /// Everything found, but not in the zone that the Chooser shows, which is searched on its own.
    func entries(except chosenZone: String) -> [DiscoveredServer] {
        zones.filter { $0.key != NetworkMapSnapshot.zoneKey(chosenZone) }
            .flatMap { $0.value.entries.values.map(\.entry) }
            .sorted { ($0.object, $0.type, $0.network, $0.node) < ($1.object, $1.type, $1.network, $1.node) }
    }

    /// The zones of which it is known what is there: something answered, or two lookups went
    /// unanswered.
    var searchedZones: Set<String> {
        Set(zones.filter { !$0.value.entries.isEmpty || $0.value.lookups.count > 1 }.keys)
    }
}
