// NetworkNumberRemapper.swift
// AppleTalkP2P
//
// RFC 1504-style automatic AppleTalk Network Number Remapping for P2P Router Ports.
// When two bridged friends both advertise colliding local LAN ranges (e.g. 100-105),
// transparently allocates a free alias range and rewrites DDP headers + NBP tuples
// on ingress and egress so Chooser, Zones, AFP, and PAP work with zero coordination.

import Foundation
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

/// Manages collision-free alias ranges for a `P2PRouterPort` and rewrites DDP + NBP packets.
public final class NetworkNumberRemapper: @unchecked Sendable {
    private let lock = NSLock()
    private var aliases: [NetworkRangeAlias] = []

    /// Alias allocation pool (avoids common low LAN ranges 1-9999 and startup range 65280-65534).
    public static let aliasPoolStart: UInt16 = 40000
    public static let aliasPoolEnd: UInt16 = 64999

    public init() {}

    public var activeAliases: [NetworkRangeAlias] {
        lock.withLock { aliases }
    }

    /// Update mappings for a remote peer's advertised ranges given the set of currently
    /// occupied ranges on other router ports. Non-colliding ranges map 1:1 (identity).
    /// A colliding range for which the pool has no free alias of the same width gets **no**
    /// mapping (`docs/P2P_PROTOCOL.md` §7.1): passing it through unchanged would hand the peer
    /// network numbers that already belong to a local cable or to another peer.
    @discardableResult
    public func updateMappings(
        remoteRanges: [AppleTalkNetworkRange],
        occupiedRanges: [AppleTalkNetworkRange]
    ) -> [NetworkRangeAlias] {
        lock.withLock {
            var claimed = occupiedRanges
            var nextAliases: [NetworkRangeAlias] = []

            for remote in remoteRanges {
                // Keep existing mapping if still valid and non-overlapping
                if let existing = aliases.first(where: { $0.remoteRange == remote }),
                   !overlapsAny(existing.localAliasRange, in: claimed) {
                    nextAliases.append(existing)
                    claimed.append(existing.localAliasRange)
                    continue
                }

                // Prefer identity mapping if no collision
                if !overlapsAny(remote, in: claimed) {
                    let alias = NetworkRangeAlias(remoteRange: remote, localAliasRange: remote)
                    nextAliases.append(alias)
                    claimed.append(remote)
                    continue
                }

                // Collision detected -> allocate a conflict-free alias range of identical width!
                let width = remote.end - remote.start
                if let allocated = allocateFreeRange(width: width, avoiding: claimed) {
                    let alias = NetworkRangeAlias(remoteRange: remote, localAliasRange: allocated)
                    nextAliases.append(alias)
                    claimed.append(allocated)
                }
            }

            aliases = nextAliases
            return nextAliases
        }
    }

    /// Whether `network`, as written by the remote peer, lies in a range that has a mapping.
    /// Datagrams from any other source network must be dropped (`docs/P2P_PROTOCOL.md` §7.3).
    public func hasMapping(forRemoteNetwork network: UInt16) -> Bool {
        lock.withLock { aliases.contains { $0.remoteRange.contains(network) } }
    }

    public func localRange(forRemote remote: AppleTalkNetworkRange) -> AppleTalkNetworkRange {
        lock.withLock {
            aliases.first(where: { $0.remoteRange == remote })?.localAliasRange ?? remote
        }
    }

    /// Rewrite an inbound DDP datagram from the remote peer (`remoteRange -> localAliasRange`).
    ///
    /// On ingress (Remote -> Local), `source` and inbound NBP tuples belong to the remote peer's
    /// address space and are mapped into our local alias range (`40000...64999`). `destination`
    /// already names a host on our local LAN (rewritten back by the remote peer's egress remapper)
    /// and MUST remain untouched even when both LANs share the same colliding network range.
    public func rewriteIngress(_ datagram: DDPDatagram) -> DDPDatagram {
        let current = lock.withLock { aliases.filter { !$0.isIdentity } }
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
        let current = lock.withLock { aliases.filter { !$0.isIdentity } }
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

    private func overlapsAny(_ candidate: AppleTalkNetworkRange, in occupied: [AppleTalkNetworkRange]) -> Bool {
        occupied.contains { existing in
            candidate.start <= existing.end && existing.start <= candidate.end
        }
    }

    private func allocateFreeRange(width: UInt16, avoiding occupied: [AppleTalkNetworkRange]) -> AppleTalkNetworkRange? {
        guard UInt32(Self.aliasPoolStart) + UInt32(width) <= UInt32(Self.aliasPoolEnd) else { return nil }
        var start = Self.aliasPoolStart
        while UInt32(start) + UInt32(width) <= UInt32(Self.aliasPoolEnd) {
            let candidate = AppleTalkNetworkRange(start: start, end: start + width)
            if !overlapsAny(candidate, in: occupied) {
                return candidate
            }
            // Jump past the conflicting range's end
            if let blocker = occupied.first(where: { candidate.start <= $0.end && $0.start <= candidate.end }) {
                if blocker.end >= Self.aliasPoolEnd { break }
                start = max(start &+ 1, blocker.end &+ 1)
            } else {
                start &+= 1
            }
        }
        return nil
    }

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

/// Makes alias allocation atomic across all the P2P ports of one router.
///
/// Each `P2PRouterPort` reads the router's occupied ranges, picks an alias, and only then installs
/// the route, with `await`s in between. Two peers that advertise the same range at the same moment
/// could both read the table before either route was installed and pick the same alias, and the
/// second route then replaced the first, so one peer's zones disappeared
/// (`docs/P2P_PROTOCOL.md` §7.1). Ports that share a router must share one registry.
public final class NetworkAliasRegistry: @unchecked Sendable {
    private struct Claim {
        /// The remapper that made the claim, so a closed port can't release its replacement's.
        let owner: ObjectIdentifier
        let ranges: [AppleTalkNetworkRange]
    }

    private let lock = NSLock()
    private var claims: [String: Claim] = [:]

    public init() {}

    /// Runs `NetworkNumberRemapper.updateMappings` with every other port's claims also treated as
    /// occupied, and records the result as `portID`'s claim in the same critical section.
    public func updateMappings(
        of remapper: NetworkNumberRemapper,
        portID: String,
        remoteRanges: [AppleTalkNetworkRange],
        occupiedRanges: [AppleTalkNetworkRange]
    ) -> [NetworkRangeAlias] {
        lock.withLock {
            let claimedByOthers = claims.filter { $0.key != portID }.flatMap(\.value.ranges)
            let aliases = remapper.updateMappings(
                remoteRanges: remoteRanges,
                occupiedRanges: occupiedRanges + claimedByOthers
            )
            claims[portID] = Claim(owner: ObjectIdentifier(remapper), ranges: aliases.map(\.localAliasRange))
            return aliases
        }
    }

    /// Drops `portID`'s claim if `remapper` still owns it. Called when the port closes.
    public func release(portID: String, remapper: NetworkNumberRemapper) {
        lock.withLock {
            if claims[portID]?.owner == ObjectIdentifier(remapper) {
                claims[portID] = nil
            }
        }
    }
}
