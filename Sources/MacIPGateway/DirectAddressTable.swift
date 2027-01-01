// DirectAddressTable.swift
// MacIPGateway

#if !os(WASI)
import AppleTalkCore
import Utilities

/// A Mac as the direct mode knows it: the network (gateway) that it is on, and its AppleTalk node.
struct DirectClient: Hashable, Sendable {
    let uplink: Int
    let network: UInt16
    let node: UInt8

    init(_ address: AppleTalkAddress, uplink: Int) {
        self.uplink = uplink
        network = address.network
        node = address.node
    }
}

/// How a DHCP server tells one Mac from another.
struct DHCPIdentity: Equatable, Sendable {
    /// Made up (`chaddr`, RFC 2131 section 2). See ``DirectNetwork/identity(of:)``.
    var hardwareAddress: [UInt8]
    /// What the server shows in its list (option 12, RFC 2132 section 3.14).
    var name: String
}

/// An address of the local network that AfterTalk holds for a Mac.
struct DirectHolding: Equatable, Sendable {
    /// What the network's DHCP server said about it.
    struct Lease: Equatable, Sendable {
        /// Who the server gave it to. Stays the same when the Mac gets another AppleTalk node.
        var identity: DHCPIdentity
        var server: IPv4Address
        /// Ask the server itself to renew from now on, and any server later (T1 and T2, RFC 2131 section 4.4.5).
        var renewAt: ContinuousClock.Instant
        var rebindAt: ContinuousClock.Instant
        var expiresAt: ContinuousClock.Instant
    }

    let address: IPv4Address
    var client: DirectClient
    /// `nil` for an address from the range that the user set aside, or that a Mac was set to by hand.
    var lease: Lease?
    /// When to find out whether the Mac still uses it, and to renew the lease.
    var checkAt: ContinuousClock.Instant
    /// How often the DHCP server was asked in vain to confirm an address without a lease.
    var unconfirmed = 0
    /// The DHCP server is asked for the address anew, so this computer does not answer for it: many servers look
    /// first whether somebody has it (RFC 2131 section 2.2).
    var isPaused = false
    /// When the Mac last answered a lookup that the Macs of another network caused.
    var answeredAt: ContinuousClock.Instant?
}

/// The addresses held for Macs, and the other computers of the local network. Behind a lock, because name
/// lookups have to be answered at once.
final class DirectAddressTable: @unchecked Sendable {
    private struct Neighbor {
        var hardwareAddress: [UInt8]
        var seenAt: ContinuousClock.Instant
    }

    private struct State {
        var holdings: [IPv4Address: DirectHolding] = [:]
        var neighbors: [IPv4Address: Neighbor] = [:]
    }

    /// An entry older than this is asked for again while it is still used (RFC 1122 section 2.3.2.1).
    static let freshness: Duration = .seconds(60)
    /// An entry older than this is no longer used.
    private static let lifetime: Duration = .seconds(300)
    private static let maxNeighbors = 1024

    private let lock = PlatformLock()
    private var state = State()

    private func withState<T>(_ body: (inout State) -> T) -> T { lock.withLock { body(&state) } }

    // MARK: Held addresses

    var holdings: [DirectHolding] { withState { Array($0.holdings.values) } }

    func holding(of address: IPv4Address) -> DirectHolding? { withState { $0.holdings[address] } }

    func address(of client: DirectClient) -> IPv4Address? {
        withState { $0.holdings.values.first { $0.client == client }?.address }
    }

    func hold(_ holding: DirectHolding) {
        withState {
            $0.holdings[holding.address] = holding
            $0.neighbors[holding.address] = nil
        }
    }

    /// Changes a holding that is still there. Returns whether it is.
    @discardableResult
    func update(_ address: IPv4Address, _ change: (inout DirectHolding) -> Void) -> Bool {
        withState {
            guard var holding = $0.holdings[address] else { return false }
            change(&holding)
            $0.holdings[address] = holding
            return true
        }
    }

    @discardableResult
    func drop(_ address: IPv4Address) -> DirectHolding? { withState { $0.holdings.removeValue(forKey: address) } }

    func drop(uplink: Int) {
        withState { state in state.holdings = state.holdings.filter { $0.value.client.uplink != uplink } }
    }

    func clear() { withState { $0 = State() } }

    // MARK: Other computers (RFC 826)

    /// The hardware address of `address`, and whether it was heard from lately.
    func neighbor(
        _ address: IPv4Address, now: ContinuousClock.Instant = .now
    ) -> (hardwareAddress: [UInt8], isFresh: Bool)? {
        withState {
            guard let known = $0.neighbors[address], now - known.seenAt < Self.lifetime else { return nil }
            return (known.hardwareAddress, now - known.seenAt < Self.freshness)
        }
    }

    /// - Parameter addsNew: `false` for a packet that nobody asked for. It only updates what is known already
    ///   (RFC 826, "merge flag").
    func learn(
        _ address: IPv4Address, at hardwareAddress: [UInt8], addsNew: Bool, now: ContinuousClock.Instant = .now
    ) {
        withState {
            guard $0.holdings[address] == nil, addsNew || $0.neighbors[address] != nil else { return }
            if $0.neighbors[address] == nil, $0.neighbors.count >= Self.maxNeighbors,
               let oldest = $0.neighbors.min(by: { $0.value.seenAt < $1.value.seenAt })?.key {
                $0.neighbors[oldest] = nil
            }
            $0.neighbors[address] = Neighbor(hardwareAddress: hardwareAddress, seenAt: now)
        }
    }
}
#endif
