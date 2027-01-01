// MacIPLeaseManager.swift
// MacIPGateway
//
// Dynamic & static IPv4 <-> AppleTalk lease table with lease reuse, expiry,
// gleaned DDP source updates, and NBP ARP cache integration.

public import Foundation
public import AppleTalkCore

/// How a Mac came by its IP address: assigned by the gateway, set by hand, or noticed in its traffic.
public enum MacIPLeaseKind: String, Sendable, Equatable, Codable {
    case dynamic
    case `static`
    case gleaned

    public var displayLabel: String {
        switch self {
        case .dynamic: return "Dynamic"
        case .static: return "Static"
        case .gleaned: return "Learned"
        }
    }
}

/// An IP address in use by one Mac.
public struct MacIPLease: Identifiable, Sendable, Equatable {
    /// Each network has addresses of its own, so two Macs on two networks can have the same one.
    public var id: String { interface + " " + ipAddress.description }
    /// The network that the Mac is on.
    public var interface = ""
    public let ipAddress: IPv4Address
    public var appleTalkAddress: AppleTalkAddress
    public var kind: MacIPLeaseKind
    public var assignedAt: Date
    public var lastSeen: Date
    public var expiresAt: Date?
    public var bytesTx: UInt64
    public var bytesRx: UInt64
    public var packetsTx: UInt64
    public var packetsRx: UInt64
    public var linkSource: [UInt8]?

    public init(
        ipAddress: IPv4Address,
        appleTalkAddress: AppleTalkAddress,
        kind: MacIPLeaseKind,
        assignedAt: Date = Date(),
        lastSeen: Date = Date(),
        expiresAt: Date? = nil,
        bytesTx: UInt64 = 0,
        bytesRx: UInt64 = 0,
        packetsTx: UInt64 = 0,
        packetsRx: UInt64 = 0,
        linkSource: [UInt8]? = nil
    ) {
        self.ipAddress = ipAddress
        self.appleTalkAddress = appleTalkAddress
        self.kind = kind
        self.assignedAt = assignedAt
        self.lastSeen = lastSeen
        self.expiresAt = expiresAt
        self.bytesTx = bytesTx
        self.bytesRx = bytesRx
        self.packetsTx = packetsTx
        self.packetsRx = packetsRx
        self.linkSource = linkSource
    }

    public func isExpired(at now: Date) -> Bool {
        guard let expiresAt else { return false }
        return now >= expiresAt
    }

    public var appleTalkAddressString: String {
        "\(appleTalkAddress.network).\(appleTalkAddress.node).\(appleTalkAddress.socket)"
    }
}

/// Reasons a Mac cannot use the IP address it asks for.
public enum MacIPStaticError: Error, Equatable, Sendable {
    case outsideSubnet
    case reservedAddress
    case alreadyInUse

    public var message: String {
        switch self {
        case .outsideSubnet: return "Address outside subnet."
        case .reservedAddress: return "Reserved address."
        case .alreadyInUse: return "Address already in use."
        }
    }
}

/// Pure, deterministic lease table and IPv4 <-> AppleTalk ARP cache.
public struct MacIPLeaseManager: Sendable {
    public let subnet: IPv4Subnet
    public let gatewayIP: IPv4Address
    public let poolStart: IPv4Address
    public let poolEnd: IPv4Address
    public let leaseDuration: TimeInterval

    private var leasesByIP: [IPv4Address: MacIPLease] = [:]
    /// Leases that ran out, by address. Their Macs may still be on and use the address: nothing but
    /// IP traffic renews a lease.
    private var formerLeases: [IPv4Address: MacIPLease] = [:]

    public init(
        subnet: IPv4Subnet = .defaultMacIP,
        gatewayIP: IPv4Address? = nil,
        poolRange: ClosedRange<IPv4Address>? = nil,
        leaseDuration: TimeInterval = 3600
    ) {
        self.subnet = subnet
        self.gatewayIP = gatewayIP ?? subnet.defaultGateway
        let range = poolRange ?? subnet.defaultDynamicPool
        self.poolStart = range.lowerBound
        self.poolEnd = range.upperBound
        self.leaseDuration = max(30, leaseDuration)
    }

    /// Purge expired dynamic/gleaned leases.
    @discardableResult
    public mutating func purgeExpired(now: Date = Date()) -> [MacIPLease] {
        var expired: [MacIPLease] = []
        for (ip, lease) in leasesByIP where lease.isExpired(at: now) {
            expired.append(lease)
            leasesByIP.removeValue(forKey: ip)
            formerLeases[ip] = lease
        }
        return expired
    }

    /// Active leases sorted by IPv4 address.
    public func activeLeases(now: Date = Date()) -> [MacIPLease] {
        leasesByIP.values
            .filter { !$0.isExpired(at: now) }
            .sorted { $0.ipAddress < $1.ipAddress }
    }

    public func lease(for ip: IPv4Address, now: Date = Date()) -> MacIPLease? {
        guard let existing = leasesByIP[ip], !existing.isExpired(at: now) else {
            return nil
        }
        return existing
    }

    /// Whether two AppleTalk addresses refer to the same Classic Mac node (regardless of ephemeral ATP socket).
    private static func sameNode(_ lhs: AppleTalkAddress, _ rhs: AppleTalkAddress) -> Bool {
        lhs.node == rhs.node && (lhs.network == rhs.network || lhs.network == 0 || rhs.network == 0)
    }

    public func hasActiveLease(for client: AppleTalkAddress, now: Date = Date()) -> Bool {
        leasesByIP.values.contains { !$0.isExpired(at: now) && Self.sameNode($0.appleTalkAddress, client) }
    }

    /// Allocate or renew a dynamic IPv4 address for `client`.
    /// Reuses the client's existing dynamic IP if one is already active (MacIP-1 §3.8.2).
    public mutating func assignDynamic(
        for client: AppleTalkAddress,
        linkSource: [UInt8]? = nil,
        now: Date = Date()
    ) -> MacIPLease? {
        purgeExpired(now: now)

        // Reuse existing active lease for this AppleTalk node.
        if let existing = leasesByIP.values.first(where: { Self.sameNode($0.appleTalkAddress, client) }) {
            var renewed = existing
            renewed.appleTalkAddress = client
            renewed.lastSeen = now
            if renewed.kind != .static {
                renewed.expiresAt = now.addingTimeInterval(leaseDuration)
            }
            if let linkSource {
                renewed.linkSource = linkSource
            }
            leasesByIP[renewed.ipAddress] = renewed
            return renewed
        }

        guard let candidate = nextFreeAddress(for: client) else { return nil }
        let lease = MacIPLease(
            ipAddress: candidate,
            appleTalkAddress: client,
            kind: .dynamic,
            assignedAt: now,
            lastSeen: now,
            expiresAt: now.addingTimeInterval(leaseDuration),
            linkSource: linkSource
        )
        formerLeases[candidate] = nil
        leasesByIP[candidate] = lease
        return lease
    }

    /// The pool address to give to `client` next: the one it had before, else one that nobody had,
    /// else the one whose lease ran out longest ago.
    private func nextFreeAddress(for client: AppleTalkAddress) -> IPv4Address? {
        guard poolStart.rawValue <= poolEnd.rawValue else { return nil }
        let free = (poolStart.rawValue...poolEnd.rawValue).lazy
            .map { IPv4Address(rawValue: $0) }
            .filter { $0 != gatewayIP && subnet.isUsableHost($0) && leasesByIP[$0] == nil }
        // Look through the former leases, not the pool, which can have millions of addresses.
        let former = formerLeases.values.filter {
            leasesByIP[$0.ipAddress] == nil && $0.ipAddress != gatewayIP && subnet.isUsableHost($0.ipAddress)
                && (poolStart...poolEnd).contains($0.ipAddress)
        }
        func isOlder(_ lhs: MacIPLease, _ rhs: MacIPLease) -> Bool {
            (lhs.lastSeen, lhs.ipAddress) < (rhs.lastSeen, rhs.ipAddress)
        }
        return former.filter { Self.sameNode($0.appleTalkAddress, client) }.max(by: isOlder)?.ipAddress
            ?? free.first { formerLeases[$0] == nil }
            ?? former.min(by: isOlder)?.ipAddress
    }

    /// The Mac that had `ip` until its lease ran out.
    public func formerHolder(of ip: IPv4Address) -> AppleTalkAddress? {
        formerLeases[ip]?.appleTalkAddress
    }

    /// The address that ``assignDynamic(for:linkSource:now:)`` would give to `client`, if another
    /// Mac had it before. Ask the network whether that Mac still uses it, and then either record its
    /// answer or call ``confirmUnused(_:)``.
    public mutating func addressToVerify(for client: AppleTalkAddress, now: Date = Date()) -> IPv4Address? {
        purgeExpired(now: now)
        guard !hasActiveLease(for: client, now: now), let next = nextFreeAddress(for: client),
              let former = formerLeases[next], !Self.sameNode(former.appleTalkAddress, client) else { return nil }
        return next
    }

    /// Nobody answered for `ip`, so it can be given away.
    public mutating func confirmUnused(_ ip: IPv4Address) {
        formerLeases[ip] = nil
    }

    /// Confirm and register a statically configured client IP within the gateway subnet.
    public mutating func registerStatic(
        ip: IPv4Address,
        for client: AppleTalkAddress,
        linkSource: [UInt8]? = nil,
        now: Date = Date()
    ) -> Result<MacIPLease, MacIPStaticError> {
        purgeExpired(now: now)

        guard subnet.contains(ip) else { return .failure(.outsideSubnet) }
        guard subnet.isUsableHost(ip), ip != gatewayIP else { return .failure(.reservedAddress) }

        if let existing = leasesByIP[ip], !Self.sameNode(existing.appleTalkAddress, client) {
            return .failure(.alreadyInUse)
        }

        // Remove any prior dynamic lease held by this same node on a different IP.
        for (otherIP, otherLease) in leasesByIP where otherIP != ip && Self.sameNode(otherLease.appleTalkAddress, client) {
            leasesByIP.removeValue(forKey: otherIP)
        }

        var lease = leasesByIP[ip] ?? MacIPLease(
            ipAddress: ip,
            appleTalkAddress: client,
            kind: .static,
            assignedAt: now,
            lastSeen: now,
            expiresAt: nil,
            linkSource: linkSource
        )
        lease.appleTalkAddress = client
        lease.kind = .static
        lease.lastSeen = now
        lease.expiresAt = nil
        if let linkSource {
            lease.linkSource = linkSource
        }
        leasesByIP[ip] = lease
        return .success(lease)
    }

    /// Records the address that `client` has from somewhere else than this table (``MacIPAddressSource``), in the
    /// place of any other.
    public mutating func record(
        _ ip: IPv4Address, for client: AppleTalkAddress, kind: MacIPLeaseKind, linkSource: [UInt8]? = nil,
        now: Date = Date()
    ) -> MacIPLease {
        for (other, lease) in leasesByIP where other != ip && Self.sameNode(lease.appleTalkAddress, client) {
            leasesByIP[other] = nil
        }
        var lease = leasesByIP[ip] ?? MacIPLease(ipAddress: ip, appleTalkAddress: client, kind: kind, assignedAt: now)
        lease.appleTalkAddress = client
        lease.kind = kind
        lease.lastSeen = now
        lease.expiresAt = now.addingTimeInterval(leaseDuration)
        if let linkSource { lease.linkSource = linkSource }
        leasesByIP[ip] = lease
        return lease
    }

    /// Forgets the addresses that `isGone` names.
    public mutating func remove(where isGone: (IPv4Address) -> Bool) {
        for ip in leasesByIP.keys where isGone(ip) { leasesByIP[ip] = nil }
        for ip in formerLeases.keys where isGone(ip) { formerLeases[ip] = nil }
    }

    /// Release a dynamic (or explicitly requested) lease.
    @discardableResult
    public mutating func release(
        ip: IPv4Address?,
        for client: AppleTalkAddress,
        now: Date = Date()
    ) -> MacIPLease? {
        purgeExpired(now: now)

        if let ip, !ip.isZero {
            if let existing = leasesByIP[ip], Self.sameNode(existing.appleTalkAddress, client) {
                return leasesByIP.removeValue(forKey: ip)
            }
            return nil
        }

        if let match = leasesByIP.values.first(where: { Self.sameNode($0.appleTalkAddress, client) }) {
            return leasesByIP.removeValue(forKey: match.ipAddress)
        }
        return nil
    }

    /// Glean client IP -> AppleTalk address & RX stats from an incoming DDP type 22 packet.
    public mutating func gleanPacket(
        sourceIP: IPv4Address,
        from sourceAddress: AppleTalkAddress,
        linkSource: [UInt8]? = nil,
        byteCount: Int,
        now: Date = Date()
    ) {
        guard subnet.isUsableHost(sourceIP), sourceIP != gatewayIP else { return }

        if var existing = leasesByIP[sourceIP] {
            existing.appleTalkAddress = sourceAddress
            existing.lastSeen = now
            if existing.kind != .static {
                existing.expiresAt = now.addingTimeInterval(leaseDuration)
            }
            existing.bytesRx &+= UInt64(max(0, byteCount))
            existing.packetsRx &+= 1
            if let linkSource {
                existing.linkSource = linkSource
            }
            leasesByIP[sourceIP] = existing
        } else {
            let lease = MacIPLease(
                ipAddress: sourceIP,
                appleTalkAddress: sourceAddress,
                kind: .gleaned,
                assignedAt: now,
                lastSeen: now,
                expiresAt: now.addingTimeInterval(leaseDuration),
                bytesTx: 0,
                bytesRx: UInt64(max(0, byteCount)),
                packetsTx: 0,
                packetsRx: 1,
                linkSource: linkSource
            )
            leasesByIP[sourceIP] = lease
        }
    }

    /// Record an NBP ARP (`<ip>:IPADDRESS`) lookup reply mapping.
    public mutating func recordNBPAddress(
        ip: IPv4Address,
        appleTalkAddress: AppleTalkAddress,
        linkSource: [UInt8]? = nil,
        now: Date = Date()
    ) {
        guard subnet.isUsableHost(ip), ip != gatewayIP else { return }
        if var existing = leasesByIP[ip] {
            existing.appleTalkAddress = appleTalkAddress
            existing.lastSeen = now
            if existing.kind != .static {
                existing.expiresAt = now.addingTimeInterval(leaseDuration)
            }
            if let linkSource {
                existing.linkSource = linkSource
            }
            leasesByIP[ip] = existing
        } else {
            leasesByIP[ip] = MacIPLease(
                ipAddress: ip,
                appleTalkAddress: appleTalkAddress,
                kind: .gleaned,
                assignedAt: now,
                lastSeen: now,
                expiresAt: now.addingTimeInterval(leaseDuration),
                linkSource: linkSource
            )
        }
    }

    /// Record outbound packet/byte stats for a destination client IP.
    public mutating func recordOutbound(to destinationIP: IPv4Address, byteCount: Int, now: Date = Date()) {
        guard var existing = leasesByIP[destinationIP] else { return }
        existing.bytesTx &+= UInt64(max(0, byteCount))
        existing.packetsTx &+= 1
        existing.lastSeen = now
        leasesByIP[destinationIP] = existing
    }

    /// Resolve a Classic Mac's AppleTalk destination address for an IPv4 address.
    public func resolve(ip: IPv4Address, now: Date = Date()) -> (address: AppleTalkAddress, linkSource: [UInt8]?)? {
        guard let lease = leasesByIP[ip], !lease.isExpired(at: now) else {
            return nil
        }
        return (lease.appleTalkAddress, lease.linkSource)
    }

    /// True if `ip` belongs to an active MacIP client (so NBP Proxy ARP does NOT hijack it).
    public func isActiveClientIP(_ ip: IPv4Address, now: Date = Date()) -> Bool {
        guard let lease = leasesByIP[ip] else { return false }
        return !lease.isExpired(at: now)
    }
}
