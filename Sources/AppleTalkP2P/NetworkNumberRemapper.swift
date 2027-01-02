// NetworkNumberRemapper.swift
// AppleTalkP2P
//
// RFC 1504-style automatic AppleTalk Network Number Remapping for P2P Router Ports.
// When two bridged friends both advertise colliding local LAN ranges (e.g. 100-105),
// transparently allocates a free alias range and rewrites DDP headers + NBP tuples
// on ingress and egress so Chooser, Zones, AFP, and PAP work with zero coordination.

import Foundation
import Utilities
public import AppleTalkCore

/// Bidirectional network-number mapping for a single remote range.
public struct NetworkRangeAlias: Equatable, Sendable {
    public let remoteRange: AppleTalkNetworkRange
    public let localAliasRange: AppleTalkNetworkRange

    public var isIdentity: Bool { remoteRange == localAliasRange }

    public init(remoteRange: AppleTalkNetworkRange, localAliasRange: AppleTalkNetworkRange) {
        self.remoteRange = remoteRange
        self.localAliasRange = localAliasRange
    }

    /// Map a remote network number into our local alias range (returns nil if outside `remoteRange`).
    public func toLocal(_ net: UInt16) -> UInt16? {
        guard remoteRange.contains(net) else { return nil }
        return localAliasRange.start &+ (net &- remoteRange.start)
    }

    /// Map a local alias network number back to the remote peer's real network number.
    public func toRemote(_ net: UInt16) -> UInt16? {
        guard localAliasRange.contains(net) else { return nil }
        return remoteRange.start &+ (net &- localAliasRange.start)
    }
}

extension AppleTalkNetworkRange {
    /// The same networks as sorted ranges that neither overlap nor touch.
    static func merged(_ ranges: [AppleTalkNetworkRange]) -> [AppleTalkNetworkRange] {
        var result: [AppleTalkNetworkRange] = []
        for range in ranges.sorted(by: { $0.start < $1.start }) {
            if let last = result.last, UInt32(range.start) <= UInt32(last.end) + 1 {
                result[result.count - 1] = AppleTalkNetworkRange(start: last.start, end: max(last.end, range.end))
            } else {
                result.append(range)
            }
        }
        return result
    }
}

/// Network numbers that are taken, as sorted ranges that neither overlap nor touch.
///
/// A peer chooses what it advertises, and may change it as often as it likes, so neither a check nor a
/// search may go through all ranges for each range of the peer.
private struct ClaimedNetworks {
    private var ranges: [AppleTalkNetworkRange] = []
    /// Where the search for a free range of a given width goes on. Networks are only ever added, so what was
    /// too narrow before still is.
    private var searchStart: [UInt16: UInt16] = [:]

    init(_ occupied: [AppleTalkNetworkRange]) {
        ranges = AppleTalkNetworkRange.merged(occupied)
    }

    /// The index of the first range that ends at or after `network`.
    private func index(endingAtOrAfter network: UInt16) -> Int {
        var low = 0, high = ranges.count
        while low < high {
            let middle = (low + high) / 2
            if ranges[middle].end < network { low = middle + 1 } else { high = middle }
        }
        return low
    }

    func overlaps(_ range: AppleTalkNetworkRange) -> Bool {
        let next = index(endingAtOrAfter: range.start)
        return next < ranges.count && ranges[next].start <= range.end
    }

    /// Adds a range that does not overlap the others.
    mutating func insert(_ range: AppleTalkNetworkRange) {
        var at = index(endingAtOrAfter: range.start)
        var merged = range
        if at < ranges.count, UInt32(range.end) + 1 == UInt32(ranges[at].start) {
            merged = AppleTalkNetworkRange(start: merged.start, end: ranges[at].end)
            ranges.remove(at: at)
        }
        if at > 0, UInt32(ranges[at - 1].end) + 1 == UInt32(merged.start) {
            merged = AppleTalkNetworkRange(start: ranges[at - 1].start, end: merged.end)
            at -= 1
            ranges.remove(at: at)
        }
        ranges.insert(merged, at: at)
    }

    /// The lowest free range in the alias pool that holds `width + 1` networks.
    mutating func firstFreeAlias(width: UInt16) -> AppleTalkNetworkRange? {
        var start = UInt32(searchStart[width] ?? NetworkNumberRemapper.aliasPoolStart)
        var next = index(endingAtOrAfter: UInt16(start))
        while start + UInt32(width) <= UInt32(NetworkNumberRemapper.aliasPoolEnd) {
            guard next < ranges.count, UInt32(ranges[next].start) <= start + UInt32(width) else {
                searchStart[width] = UInt16(start)
                return AppleTalkNetworkRange(start: UInt16(start), end: UInt16(start) + width)
            }
            // Jump past the conflicting range's end
            start = UInt32(ranges[next].end) + 1
            next += 1
        }
        // Nothing of this width is left.
        searchStart[width] = NetworkNumberRemapper.aliasPoolEnd
        return nil
    }
}

/// Manages collision-free alias ranges for a `P2PRouterPort` and rewrites DDP + NBP packets.
public final class NetworkNumberRemapper: Sendable {
    private struct State {
        var aliases: [NetworkRangeAlias] = []
        var earlierAliases: [NetworkRangeAlias] = []
    }

    private let state = Locked(State())

    /// Alias allocation pool (avoids common low LAN ranges 1-9999 and startup range 65280-65534).
    public static let aliasPoolStart: UInt16 = 40000
    public static let aliasPoolEnd: UInt16 = 64999

    public init() {}

    public var activeAliases: [NetworkRangeAlias] {
        state.withLock { $0.aliases }
    }

    /// The mappings of the peer's last link. Its networks get the same numbers again if these are free.
    func remember(_ aliases: [NetworkRangeAlias]) {
        state.withLock { $0.earlierAliases = aliases }
    }

    /// Update mappings for a remote peer's advertised ranges given the set of currently
    /// occupied ranges on other router ports. Non-colliding ranges map 1:1 (identity).
    /// Ranges that have a mapping keep it, wherever a new one comes in the list: an open AFP session
    /// ends when the number of its network changes.
    /// A colliding range for which the pool has no free alias of the same width gets **no**
    /// mapping (`docs/P2P_PROTOCOL.md` §7.1): passing it through unchanged would hand the peer
    /// network numbers that already belong to a local cable or to another peer.
    @discardableResult
    public func updateMappings(
        remoteRanges: [AppleTalkNetworkRange],
        occupiedRanges: [AppleTalkNetworkRange]
    ) -> [NetworkRangeAlias] {
        state.withLock { state in
            var claimed = ClaimedNetworks(occupiedRanges)
            let wanted = Set(remoteRanges)
            var kept: [AppleTalkNetworkRange: AppleTalkNetworkRange] = [:]
            for alias in state.aliases + state.earlierAliases
            where wanted.contains(alias.remoteRange) && kept[alias.remoteRange] == nil && !claimed.overlaps(alias.localAliasRange) {
                kept[alias.remoteRange] = alias.localAliasRange
                claimed.insert(alias.localAliasRange)
            }
            var nextAliases: [NetworkRangeAlias] = []

            for remote in remoteRanges {
                let local: AppleTalkNetworkRange
                if let existing = kept.removeValue(forKey: remote) {
                    nextAliases.append(NetworkRangeAlias(remoteRange: remote, localAliasRange: existing))
                    continue
                } else if !claimed.overlaps(remote) {
                    // Prefer identity mapping if no collision
                    local = remote
                } else if let free = claimed.firstFreeAlias(width: remote.end - remote.start) {
                    // Collision detected -> allocate a conflict-free alias range of identical width!
                    local = free
                } else {
                    continue
                }
                nextAliases.append(NetworkRangeAlias(remoteRange: remote, localAliasRange: local))
                claimed.insert(local)
            }

            state.aliases = nextAliases
            return nextAliases
        }
    }

    /// Whether `network`, as written by the remote peer, lies in a range that has a mapping.
    /// Datagrams from any other source network must be dropped (`docs/P2P_PROTOCOL.md` §7.3).
    public func hasMapping(forRemoteNetwork network: UInt16) -> Bool {
        state.withLock { $0.aliases.contains { $0.remoteRange.contains(network) } }
    }

    /// Rewrite an inbound DDP datagram from the remote peer (`remoteRange -> localAliasRange`).
    ///
    /// On ingress (Remote -> Local), `source` and inbound NBP tuples belong to the remote peer's
    /// address space and are mapped into our local alias range (`40000...64999`). `destination`
    /// already names a host on our local LAN (rewritten back by the remote peer's egress remapper)
    /// and MUST remain untouched even when both LANs share the same colliding network range.
    public func rewriteIngress(_ datagram: DDPDatagram) -> DDPDatagram {
        let current = state.withLock { $0.aliases.filter { !$0.isIdentity } }
        guard !current.isEmpty else { return datagram }

        var changed = false
        var src = datagram.source
        let dst = datagram.destination
        for alias in current {
            if let mapped = alias.toLocal(src.network) {
                src = AppleTalkAddress(network: mapped, node: src.node, socket: src.socket)
                changed = true
                // Apply at most one alias mapping per hop (docs/P2P_PROTOCOL.md §7.1);
                // continuing would chain-remap if alias 1's local output overlaps alias 2's remote input.
                break
            }
        }

        var payload = datagram.payload
        if datagram.protocolType == DDPConstants.protocolNBP {
            if let rewritten = rewriteNBPTuples(payload, mapNet: { net in
                for alias in current {
                    if let mapped = alias.toLocal(net) { return mapped }
                }
                return nil
            }) {
                payload = rewritten
                changed = true
            }
        }

        guard changed else { return datagram }
        return rebuildDatagram(datagram, source: src, destination: dst, payload: payload)
    }

    /// Rewrite an outbound DDP datagram heading to the remote peer (`localAliasRange -> remoteRange`).
    ///
    /// On egress (Local -> Remote), `destination` names the remote peer's local alias and is
    /// mapped back to the remote peer's real network range. `source` names our local LAN and MUST
    /// remain untouched so the remote peer's ingress remapper maps it into its own alias space.
    public func rewriteEgress(_ datagram: DDPDatagram) -> DDPDatagram {
        let current = state.withLock { $0.aliases.filter { !$0.isIdentity } }
        guard !current.isEmpty else { return datagram }

        var changed = false
        let src = datagram.source
        var dst = datagram.destination
        for alias in current {
            if let mapped = alias.toRemote(dst.network) {
                dst = AppleTalkAddress(network: mapped, node: dst.node, socket: dst.socket)
                changed = true
                // Apply at most one alias mapping per hop (docs/P2P_PROTOCOL.md §7.1).
                break
            }
        }

        var payload = datagram.payload
        if datagram.protocolType == DDPConstants.protocolNBP {
            if let rewritten = rewriteNBPTuples(payload, mapNet: { net in
                for alias in current {
                    if let mapped = alias.toRemote(net) { return mapped }
                }
                return nil
            }) {
                payload = rewritten
                changed = true
            }
        }

        guard changed else { return datagram }
        return rebuildDatagram(datagram, source: src, destination: dst, payload: payload)
    }

    // MARK: - Helpers

    private func rebuildDatagram(
        _ original: DDPDatagram,
        source: AppleTalkAddress,
        destination: AppleTalkAddress,
        payload: Data
    ) -> DDPDatagram {
        // Recompute DDP checksum if the original packet carried a non-zero checksum
        let checksum: UInt16
        if original.checksum != 0 {
            let wire = DDPHelper.buildLongHeader(
                destination: destination,
                source: source,
                protocolType: original.protocolType,
                payload: payload,
                hopCount: original.hopCount,
                checksum: 0
            )
            checksum = DDPHelper.computeChecksum(forLongPacket: wire)
        } else {
            checksum = 0
        }
        return DDPDatagram(
            source: source,
            destination: destination,
            protocolType: original.protocolType,
            payload: payload,
            hopCount: original.hopCount,
            checksum: checksum,
            isShortHeader: false
        )
    }

    /// Rewrite 2-byte network numbers inside every NBP tuple (`BrRq`, `LkUp`, `LkUp-Reply`, `FwdReq`).
    /// NBP header: byte 0 = `(func << 4) | tupleCount`, byte 1 = `nbpID`, followed by `tupleCount` tuples:
    /// `[netHi, netLo, node, socket, enumerator, objLen, obj..., typeLen, type..., zoneLen, zone...]`.
    private func rewriteNBPTuples(_ payload: Data, mapNet: (UInt16) -> UInt16?) -> Data? {
        guard payload.count >= 2 else { return nil }
        let tupleCount = Int(payload[payload.startIndex] & 0x0F)
        guard tupleCount > 0 else { return nil }

        var bytes = Array(payload)
        var offset = 2
        var modified = false

        for _ in 0..<tupleCount {
            guard offset + 5 <= bytes.count else { break }
            let net = (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
            if let mapped = mapNet(net) {
                bytes[offset] = UInt8(mapped >> 8)
                bytes[offset + 1] = UInt8(mapped & 0xFF)
                modified = true
            }
            offset += 5 // net(2) + node(1) + socket(1) + enumerator(1)
            for _ in 0..<3 {
                guard offset < bytes.count else { break }
                let len = Int(bytes[offset])
                offset += 1 + len
            }
        }
        return modified ? Data(bytes) : nil
    }
}

/// The networks of peers whose link has ended. No other peer may have them for a while.
///
/// An ASP session outlives its link by up to two minutes (*Inside AppleTalk, 2nd Ed.*, Ch. 11). What the
/// server sends on it in that time must not go to whoever takes the networks next
/// (`docs/P2P_PROTOCOL.md` §7.3).
struct DepartedNetworks {
    /// Also how long an open session stays attributed to the peer (``PeerOriginTable``).
    static let retention: Duration = .seconds(600)
    /// Most guests whose networks are kept. Then the one that left first loses them.
    static let maxGuests = 256

    /// The networks of one peer that left, and when.
    private struct Entry {
        let aliases: [NetworkRangeAlias]
        let isGuest: Bool
        let leftAt: ContinuousClock.Instant
    }

    private var entries: [String: Entry] = [:]

    /// The networks that nobody except `peerID` may have.
    func ranges(excludingPeer peerID: String, now: ContinuousClock.Instant = .now) -> [AppleTalkNetworkRange] {
        entries.filter { $0.key != peerID && now - $0.value.leftAt < Self.retention }.flatMap { $0.value.aliases.map(\.localAliasRange) }
    }

    /// The numbers that the networks of `peerID` had here, which it gets again when it is back.
    func aliases(ofPeer peerID: String, now: ContinuousClock.Instant = .now) -> [NetworkRangeAlias] {
        guard let entry = entries[peerID], now - entry.leftAt < Self.retention else { return [] }
        return entry.aliases
    }

    mutating func reserve(
        _ aliases: [NetworkRangeAlias], ofPeer peerID: String, isGuest: Bool, now: ContinuousClock.Instant = .now
    ) {
        entries = entries.filter { now - $0.value.leftAt < Self.retention }
        entries[peerID] = Entry(aliases: aliases, isGuest: isGuest, leftAt: now)
        let guests = entries.filter(\.value.isGuest)
        if guests.count > Self.maxGuests, let first = guests.min(by: { $0.value.leftAt < $1.value.leftAt }) {
            entries[first.key] = nil
        }
    }
}

/// Makes alias allocation atomic across all the P2P ports of one router.
///
/// Each `P2PRouterPort` reads the router's occupied ranges, picks an alias, and only then installs
/// the route, with `await`s in between. Two peers that advertise the same range at the same moment
/// could both read the table before either route was installed and pick the same alias, and the
/// second route then replaced the first, so one peer's zones disappeared
/// (`docs/P2P_PROTOCOL.md` §7.1). Ports that share a router must share one registry.
public final class NetworkAliasRegistry: Sendable {
    /// The networks that one port of the router uses.
    private struct Claim {
        /// The remapper that made the claim, so a closed port can't release its replacement's.
        let owner: ObjectIdentifier
        let aliases: [NetworkRangeAlias]
    }

    private struct State {
        var claims: [String: Claim] = [:]
        var departed = DepartedNetworks()
    }

    private let state = Locked(State())

    public init() {}

    /// Runs `NetworkNumberRemapper.updateMappings` with every other port's claims also treated as
    /// occupied, and records the result as `portID`'s claim in the same critical section.
    public func updateMappings(
        of remapper: NetworkNumberRemapper,
        portID: String,
        remoteRanges: [AppleTalkNetworkRange],
        occupiedRanges: [AppleTalkNetworkRange]
    ) -> [NetworkRangeAlias] {
        state.withLock { state in
            let claimedByOthers = state.claims.filter { $0.key != portID }.flatMap { $0.value.aliases.map(\.localAliasRange) }
            remapper.remember(state.departed.aliases(ofPeer: portID))
            let aliases = remapper.updateMappings(
                remoteRanges: remoteRanges,
                occupiedRanges: occupiedRanges + claimedByOthers + state.departed.ranges(excludingPeer: portID)
            )
            state.claims[portID] = Claim(owner: ObjectIdentifier(remapper), aliases: aliases)
            return aliases
        }
    }

    /// Drops `portID`'s claim if `remapper` still owns it. Called when the port closes. No other port gets its
    /// networks for a while (``DepartedNetworks``).
    public func release(portID: String, remapper: NetworkNumberRemapper) {
        state.withLock { state in
            guard let claim = state.claims[portID], claim.owner == ObjectIdentifier(remapper) else { return }
            state.claims[portID] = nil
            // Only trusted peers have router ports.
            state.departed.reserve(claim.aliases, ofPeer: portID, isGuest: false)
        }
    }
}
