// RoutingTable.swift
// AppleTalkRouter
//
// RTMP Routing Table & aging state machine per Inside AppleTalk, 2nd Ed., Chapter 5.

import Foundation
public import AppleTalkCore

/// RTMP route validity state (Inside AppleTalk Ch. 5, pp. 5-13, 5-23..5-24).
public enum RouteState: String, Equatable, Sendable {
    case good = "Good"
    case suspect = "Suspect"
    case bad0 = "Bad"
    case bad1 = "Expiring"

    public var isBad: Bool {
        self == .bad0 || self == .bad1
    }
}

/// One entry in the RTMP routing table.
public struct RouteEntry: Equatable, Sendable {
    public var networkRange: AppleTalkNetworkRange
    public var distance: UInt8
    public var portID: String
    /// Next-hop internet router (`nil` when `distance == 0`, directly connected).
    public var nextIR: AppleTalkAddress?
    public var state: RouteState
    public var isExtended: Bool

    public init(
        networkRange: AppleTalkNetworkRange,
        distance: UInt8,
        portID: String,
        nextIR: AppleTalkAddress?,
        state: RouteState = .good,
        isExtended: Bool = true
    ) {
        self.networkRange = networkRange
        self.distance = distance
        self.portID = portID
        self.nextIR = nextIR
        self.state = state
        self.isExtended = isExtended
    }
}

/// Result of ingesting RTMP Data tuples or aging the routing table.
public struct RoutingTableDelta: Equatable, Sendable {
    public var added: [AppleTalkNetworkRange] = []
    public var removed: [AppleTalkNetworkRange] = []
    /// True when an already-present route was modified in place — any field, not just distance:
    /// source port (an equal-cost takeover that moves a network from an exterior port to a local
    /// one), next-hop, or state as well. Add and remove are tracked separately. Lets a caller tell
    /// "this RTMP Data changed nothing" — a replayed broadcast — from one that did, so it can skip
    /// the O(table) indirect-route reconciliation only on the true no-change case. A change that
    /// alters which routes are exportable to AURP peers (e.g. a port change) must set this, or those
    /// peers miss the update.
    public var changed: Bool = false

    /// Whether this delta records any routing change at all.
    public var isEmpty: Bool { added.isEmpty && removed.isEmpty && !changed }

    public init(added: [AppleTalkNetworkRange] = [], removed: [AppleTalkNetworkRange] = [], changed: Bool = false) {
        self.added = added
        self.removed = removed
        self.changed = changed
    }
}

/// The routing table of an AppleTalk Phase 2 router, as a value without I/O.
///
/// It does this:
/// - Exact-match vs overlapping-range conflict rejection (Ch. 5 p. 5-25)
/// - Distance updates, Notify-Neighbor poison (`distance == 31`), and hop limit (`15`)
/// - Split-horizon RTMP Data tuple generation (Ch. 5 pp. 5-11..5-13, 5-24)
/// - Validity-timer aging: `Good -> Suspect -> Bad0 -> Bad1 -> Deleted` (never aging `distance == 0`)
public struct RoutingTable: Sendable {
    /// Sorted by network. No two ranges overlap.
    public private(set) var entries: [RouteEntry] = []

    public init() {}

    /// Look up the forwarding entry containing `network` (matches any range `start...end`).
    /// Bad entries are not returned for forwarding unless `includeBad` is true.
    public func lookup(network: UInt16, includeBad: Bool = false) -> RouteEntry? {
        guard network != 0, let index = lastIndex(startingAtOrBefore: network) else { return nil }
        let entry = entries[index]
        return entry.networkRange.contains(network) && (includeBad || !entry.state.isBad) ? entry : nil
    }

    /// The last entry whose range starts at `network` or before it. Found by halving, because a peer can offer
    /// thousands of networks.
    private func lastIndex(startingAtOrBefore network: UInt16) -> Int? {
        var (low, high) = (0, entries.count)
        while low < high {
            let middle = (low + high) / 2
            if entries[middle].networkRange.start <= network { low = middle + 1 } else { high = middle }
        }
        return low > 0 ? low - 1 : nil
    }

    private func index(forExactRange range: AppleTalkNetworkRange) -> Int? {
        lastIndex(startingAtOrBefore: range.start).flatMap { entries[$0].networkRange == range ? $0 : nil }
    }

    private func overlapsEntry(_ range: AppleTalkNetworkRange) -> Bool {
        lastIndex(startingAtOrBefore: range.end).map { Self.rangesOverlap(entries[$0].networkRange, range) } ?? false
    }

    /// Adds an entry whose range overlaps no other.
    private mutating func insert(_ entry: RouteEntry) {
        entries.insert(entry, at: lastIndex(startingAtOrBefore: entry.networkRange.start).map { $0 + 1 } ?? 0)
    }

    /// Look up an entry by its exact range.
    public func entry(forExactRange range: AppleTalkNetworkRange) -> RouteEntry? {
        index(forExactRange: range).map { entries[$0] }
    }

    /// The directly connected route of a port other than `portID` that overlaps `range`, if any.
    public func directRoute(overlapping range: AppleTalkNetworkRange, exceptPort portID: String) -> RouteEntry? {
        entries.first { $0.distance == 0 && $0.portID != portID && Self.rangesOverlap($0.networkRange, range) }
    }

    /// Install or replace a directly connected (`distance == 0`) route for a local port.
    ///
    /// Learned routes that overlap `range` make way for it and are reported as removed. Another
    /// port's own cable does not: network ranges of two cables must not overlap (Inside AppleTalk
    /// Ch. 5 p. 5-25), so nothing changes then and the result is empty.
    @discardableResult
    public mutating func addDirectlyConnected(
        range: AppleTalkNetworkRange,
        portID: String,
        isExtended: Bool
    ) -> RoutingTableDelta {
        var delta = RoutingTableDelta()
        guard directRoute(overlapping: range, exceptPort: portID) == nil else { return delta }
        let overlapping = entries.filter { Self.rangesOverlap($0.networkRange, range) }
        for old in overlapping {
            delta.removed.append(old.networkRange)
        }
        entries.removeAll { Self.rangesOverlap($0.networkRange, range) }
        insert(RouteEntry(
            networkRange: range,
            distance: 0,
            portID: portID,
            nextIR: nil,
            state: .good,
            isExtended: isExtended
        ))
        delta.added.append(range)
        return delta
    }

    /// Remove all routes learned through or directly attached to `portID`.
    @discardableResult
    public mutating func removeRoutes(forPort portID: String) -> [AppleTalkNetworkRange] {
        let removed = entries.filter { $0.portID == portID }.map(\.networkRange)
        entries.removeAll { $0.portID == portID }
        return removed
    }

    /// Install or update an exterior route learned via AURP (RFC 1504).
    /// Distance is stored directly (clamped to `1...15`, never 0).
    @discardableResult
    public mutating func upsertExteriorRoute(
        range: AppleTalkNetworkRange,
        distance: UInt8,
        portID: String,
        isExtended: Bool
    ) -> RoutingTableDelta {
        var delta = RoutingTableDelta()
        let clampedDist = max(1, distance)
        if clampedDist > RTMPConstants.maxDistance {
            return removeExteriorRoute(range: range, portID: portID)
        }
        if let idx = index(forExactRange: range) {
            let existing = entries[idx]
            // Never override a directly connected local route with an exterior route
            if existing.distance == 0 {
                return delta
            }
            // Nor a working one learned from a router on a local cable (RTMP routes name their next
            // hop, exterior routes do not): a peer elsewhere must not be able to take it over.
            if existing.portID != portID && existing.nextIR != nil && !existing.state.isBad {
                return delta
            }
            // Nor one of another peer, unless the new way is shorter. Else the last peer to come would get the
            // answers meant for the first.
            if existing.portID == portID || existing.state.isBad || existing.distance > clampedDist {
                entries[idx] = RouteEntry(
                    networkRange: range,
                    distance: clampedDist,
                    portID: portID,
                    nextIR: nil,
                    state: .good,
                    isExtended: isExtended
                )
            }
            return delta
        }
        if overlapsEntry(range) {
            return delta
        }
        insert(RouteEntry(
            networkRange: range,
            distance: clampedDist,
            portID: portID,
            nextIR: nil,
            state: .good,
            isExtended: isExtended
        ))
        delta.added.append(range)
        return delta
    }

    /// Remove an exterior route learned via AURP when the peer sends `ND` or disconnects.
    @discardableResult
    public mutating func removeExteriorRoute(range: AppleTalkNetworkRange, portID: String) -> RoutingTableDelta {
        var delta = RoutingTableDelta()
        if let idx = index(forExactRange: range), entries[idx].portID == portID {
            entries.remove(at: idx)
            delta.removed.append(range)
        }
        return delta
    }

    /// Process tuples received in an RTMP Data packet on `portID` from `sender`
    /// per Inside AppleTalk Ch. 5, pp. 5-22..5-25.
    @discardableResult
    public mutating func processRTMPData(
        tuples: [RTMPRouteTuple],
        fromPort portID: String,
        sender: AppleTalkAddress
    ) -> RoutingTableDelta {
        let senderAddr = AppleTalkAddress(network: sender.network, node: sender.node, socket: 0)
        var delta = RoutingTableDelta()

        for tuple in tuples {
            let range = tuple.networkRange
            let d = tuple.distance & 0x7F

            if let idx = index(forExactRange: range) {
                var existing = entries[idx]
                // The route as it stood before this tuple. `delta.changed` is set when the rewritten
                // entry differs from it in ANY field — not distance alone — because an equal-cost
                // takeover that only moves the route's source port (exterior -> local) still changes
                // which routes are exportable to AURP peers. A replayed tuple rewrites the same values,
                // so the compare reports no change and the reconciliation is skipped.
                let oldEntry = existing
                // Never overwrite a directly connected route with a remote advertisement
                if existing.distance == 0 {
                    continue
                }
                if existing.state.isBad && d < RTMPConstants.maxDistance {
                    entries[idx] = RouteEntry(
                        networkRange: range,
                        distance: d + 1,
                        portID: portID,
                        nextIR: senderAddr,
                        state: .good,
                        isExtended: tuple.isExtended
                    )
                    if entries[idx] != oldEntry { delta.changed = true }
                } else if d < RTMPConstants.maxDistance && UInt16(existing.distance) >= UInt16(d) + 1 {
                    entries[idx] = RouteEntry(
                        networkRange: range,
                        distance: d + 1,
                        portID: portID,
                        nextIR: senderAddr,
                        state: .good,
                        isExtended: tuple.isExtended
                    )
                    if entries[idx] != oldEntry { delta.changed = true }
                } else if existing.nextIR == senderAddr && existing.portID == portID {
                    if d == RTMPConstants.badDistance {
                        existing.state = .bad0
                        entries[idx] = existing
                        if entries[idx] != oldEntry { delta.changed = true }
                    } else {
                        let newDist = UInt16(d) + 1
                        if newDist <= UInt16(RTMPConstants.maxDistance) {
                            existing.distance = UInt8(newDist)
                            existing.state = .good
                            entries[idx] = existing
                            if entries[idx] != oldEntry { delta.changed = true }
                        } else {
                            entries.remove(at: idx)
                            delta.removed.append(range)
                        }
                    }
                }
            } else if overlapsEntry(range) {
                // Inside AppleTalk Ch. 5 p. 5-25: ignore overlapping tuples
                continue
            } else if d < RTMPConstants.maxDistance {
                insert(RouteEntry(
                    networkRange: range,
                    distance: d + 1,
                    portID: portID,
                    nextIR: senderAddr,
                    state: .good,
                    isExtended: tuple.isExtended
                ))
                delta.added.append(range)
            }
        }

        return delta
    }

    /// Build RTMP routing tuples to advertise out `outPort`.
    ///
    /// Implements Split Horizon (omitting entries whose `portID == outPort`), Notify Neighbor
    /// (advertising `.bad0`/`.bad1` entries with distance `31`), and AppleTalk Phase 1 ↔ Phase 2
    /// Transition Router projection when `phase1NonExtended == true`, which is only for EtherTalk
    /// Phase 1 frames, not for LocalTalk:
    /// - Suppresses multi-network extended ranges (`start != end`) that cannot be represented in
    ///   Phase 1 RTMP without violating Phase 1 single-network invariants.
    /// - Suppresses multi-zone networks (`zoneCountForRange?(range) > 1`) that violate Phase 1's
    ///   single-zone-per-network rule (*Inside AppleTalk, 2nd Ed.*, Ch. 8 p. 8-4).
    /// - Projects eligible single-network routes (`start == end`, whether originally Phase 1 or
    ///   single-net Phase 2 / AURP / P2P) strictly as 3-byte non-extended tuples (`isExtended: false`,
    ///   bit 7 = `0`, no `0x80` range flag; *Inside AppleTalk, 2nd Ed.*, Ch. 5 Fig. 5-5 p. 5-16).
    public func tuplesForBroadcast(
        outPort: String,
        splitHorizon: Bool = true,
        phase1NonExtended: Bool = false,
        zoneCountForRange: ((AppleTalkNetworkRange) -> Int)? = nil
    ) -> [RTMPRouteTuple] {
        var result: [RTMPRouteTuple] = []
        result.reserveCapacity(entries.count)
        for entry in entries {
            if splitHorizon && entry.portID == outPort {
                continue
            }
            if phase1NonExtended {
                // Phase 1 transition rule: suppress extended multi-network ranges (start != end)
                // because Phase 1 3-byte tuples can represent only a single network number.
                guard entry.networkRange.start == entry.networkRange.end else {
                    continue
                }
                // Phase 1 transition rule: suppress networks with > 1 zone (Ch. 8 p. 8-4).
                if let zCount = zoneCountForRange?(entry.networkRange), zCount > 1 {
                    continue
                }
            }
            let emitExtended = phase1NonExtended ? false : entry.isExtended
            if entry.state.isBad {
                result.append(RTMPRouteTuple(
                    networkRange: entry.networkRange,
                    distance: RTMPConstants.badDistance,
                    isExtended: emitExtended
                ))
            } else if entry.distance < RTMPConstants.maxDistance {
                result.append(RTMPRouteTuple(
                    networkRange: entry.networkRange,
                    distance: entry.distance,
                    isExtended: emitExtended
                ))
            }
        }
        return result
    }

    /// Advance the 20-second validity timer across all non-local routes:
    /// `Good -> Suspect -> Bad0 -> Bad1 -> Deleted`.
    /// Directly connected (`distance == 0`) routes never age.
    @discardableResult
    public mutating func ageRoutes(excludingPorts: Set<String> = []) -> [AppleTalkNetworkRange] {
        var deleted: [AppleTalkNetworkRange] = []
        var kept: [RouteEntry] = []
        kept.reserveCapacity(entries.count)

        for var entry in entries {
            // Directly connected routes and update-based AURP routes do not RTMP-age
            if entry.distance == 0 || excludingPorts.contains(entry.portID) {
                kept.append(entry)
                continue
            }
            switch entry.state {
            case .good:
                entry.state = .suspect
                kept.append(entry)
            case .suspect:
                entry.state = .bad0
                kept.append(entry)
            case .bad0:
                entry.state = .bad1
                kept.append(entry)
            case .bad1:
                deleted.append(entry.networkRange)
            }
        }
        entries = kept
        return deleted
    }

    static func rangesOverlap(_ a: AppleTalkNetworkRange, _ b: AppleTalkNetworkRange) -> Bool {
        a.start <= b.end && b.start <= a.end
    }
}
