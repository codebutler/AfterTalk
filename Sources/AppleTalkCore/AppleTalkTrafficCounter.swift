// AppleTalkTrafficCounter.swift
// AppleTalkCore
//
// Lightweight, allocation-free, thread-safe per-peer `(network, node)` and
// interface-total DDP RX/TX packet accounting for live Network Map activity
// pulses and transceiver LEDs across both native and WASI builds.
//
// Wire addressing rules follow *Inside AppleTalk, Second Edition* (1990),
// Chapter 4 ("Datagram Delivery Protocol", pp. 4-6 to 4-8):
// - Node ID `0x00` denotes "unknown" (never a valid peer station).
// - Node ID `0xFF` denotes the broadcast address (counted in interface totals,
//   never attributed to an individual peer entry).
// - Network `0x0000` denotes "this network" on unseeded or non-extended links.

/// A 24-bit AppleTalk station identifier `(network, node)` used to key per-peer
/// DDP packet counters (*Inside AppleTalk, 2nd Ed.*, Ch. 4 pp. 4-6–4-8).
public struct AppleTalkPeerKey: Hashable, Sendable, Equatable {
    /// 16-bit AppleTalk network number (`0` for "this network" / non-extended links).
    public let network: UInt16
    /// 8-bit AppleTalk node ID (`1...254`; excludes `0` unknown and `255` broadcast).
    public let node: UInt8

    /// Creates a peer station key for `(network, node)`.
    public init(network: UInt16, node: UInt8) {
        self.network = network
        self.node = node
    }
}

/// Monotonic RX and TX DDP packet counters for a single AppleTalk peer or interface.
public struct AppleTalkPacketCounts: Equatable, Sendable {
    /// Total valid DDP datagrams received from this peer or on this interface.
    public var rxPackets: UInt64
    /// Total valid DDP datagrams transmitted to this peer or on this interface.
    public var txPackets: UInt64

    /// Combined RX + TX packet count (wrapping safely on 64-bit overflow).
    public var totalPackets: UInt64 { rxPackets &+ txPackets }

    /// Creates a packet count pair initialized to `rxPackets` and `txPackets`.
    public init(rxPackets: UInt64 = 0, txPackets: UInt64 = 0) {
        self.rxPackets = rxPackets
        self.txPackets = txPackets
    }
}

/// Immutable point-in-time snapshot of interface-total and per-peer DDP packet counts.
public struct AppleTalkTrafficSnapshot: Equatable, Sendable {
    /// Interface-wide RX and TX DDP totals (including broadcasts).
    public let interfaceCounts: AppleTalkPacketCounts
    /// Per-peer `(network, node)` RX and TX DDP totals (unicast station addresses only).
    public let peerCounts: [AppleTalkPeerKey: AppleTalkPacketCounts]

    /// Total received DDP datagrams on this node/interface.
    public var rxPackets: UInt64 { interfaceCounts.rxPackets }
    /// Total transmitted DDP datagrams on this node/interface.
    public var txPackets: UInt64 { interfaceCounts.txPackets }
    /// Combined RX + TX DDP datagrams on this node/interface.
    public var totalPackets: UInt64 { interfaceCounts.totalPackets }

    /// Creates an immutable traffic snapshot.
    public init(
        interfaceCounts: AppleTalkPacketCounts = AppleTalkPacketCounts(),
        peerCounts: [AppleTalkPeerKey: AppleTalkPacketCounts] = [:]
    ) {
        self.interfaceCounts = interfaceCounts
        self.peerCounts = peerCounts
    }

    /// Returns the accumulated RX/TX packet counts for `(network, node)`.
    ///
    /// When `network != 0`, also merges any datagrams recorded under wildcard network `0`
    /// for the same `node` (*Inside AppleTalk, 2nd Ed.*, Ch. 4 p. 4-8: network `0` means
    /// "this network" on non-extended or unseeded Phase 2 cables).
    public func counts(forNetwork network: UInt16, node: UInt8) -> AppleTalkPacketCounts {
        var result = peerCounts[AppleTalkPeerKey(network: network, node: node)] ?? AppleTalkPacketCounts()
        if network != 0, let wildcard = peerCounts[AppleTalkPeerKey(network: 0, node: node)] {
            result.rxPackets &+= wildcard.rxPackets
            result.txPackets &+= wildcard.txPackets
        }
        return result
    }
}

/// Thread-safe, bounded-memory DDP traffic tracker recording interface totals and
/// per-peer `(network, node)` RX/TX counts with zero allocations on steady-state updates.
///
/// Backed by ``FrameDeviceLock`` so it works identically on macOS, Linux, and WASI
/// without ever blocking Swift's cooperative thread pool.
public final class AppleTalkTrafficTracker: @unchecked Sendable {
    /// Upper bound on distinct tracked peer keys per node/interface so spoofed or
    /// hostile networks cannot cause unbounded memory growth.
    public static let maxTrackedPeers = 256

    private let lock = FrameDeviceLock()
    private var interfaceCounts = AppleTalkPacketCounts()
    private var peers: [AppleTalkPeerKey: AppleTalkPacketCounts] = [:]
    private var packetObserver: (@Sendable () -> Void)?

    /// Creates an empty traffic tracker.
    public init() {
        peers.reserveCapacity(16)
    }

    /// Installs or clears an optional lightweight callback invoked (outside the lock)
    /// whenever a DDP packet is recorded, allowing UI render loops to wake cleanly on traffic.
    public func setPacketObserver(_ observer: (@Sendable () -> Void)?) {
        lock.withLock {
            packetObserver = observer
        }
    }

    /// Records `count` received DDP datagram(s) from `(sourceNetwork, sourceNode)`.
    ///
    /// Per *Inside AppleTalk, 2nd Ed.* Ch. 4 (p. 4-8), node IDs `0x00` (unknown) and
    /// `0xFF` (broadcast) are never valid peer senders and are excluded from per-peer counts
    /// while still incrementing the interface RX total.
    public func recordRx(sourceNetwork: UInt16, sourceNode: UInt8, count: UInt64 = 1) {
        guard count > 0 else { return }
        let observer: (@Sendable () -> Void)? = lock.withLock {
            interfaceCounts.rxPackets &+= count
            if sourceNode != 0 && sourceNode != 0xFF {
                let key = AppleTalkPeerKey(network: sourceNetwork, node: sourceNode)
                if var existing = peers[key] {
                    existing.rxPackets &+= count
                    peers[key] = existing
                } else if peers.count < Self.maxTrackedPeers {
                    peers[key] = AppleTalkPacketCounts(rxPackets: count, txPackets: 0)
                }
            }
            return packetObserver
        }
        observer?()
    }

    /// Records `count` transmitted DDP datagram(s) to `(destinationNetwork, destinationNode)`.
    ///
    /// Per *Inside AppleTalk, 2nd Ed.* Ch. 4 (p. 4-8), broadcast destinations (`node == 0xFF`)
    /// and unknown destinations (`node == 0x00`) increment the interface TX total only and
    /// are excluded from per-peer counts.
    public func recordTx(destinationNetwork: UInt16, destinationNode: UInt8, count: UInt64 = 1) {
        guard count > 0 else { return }
        let observer: (@Sendable () -> Void)? = lock.withLock {
            interfaceCounts.txPackets &+= count
            if destinationNode != 0 && destinationNode != 0xFF {
                let key = AppleTalkPeerKey(network: destinationNetwork, node: destinationNode)
                if var existing = peers[key] {
                    existing.txPackets &+= count
                    peers[key] = existing
                } else if peers.count < Self.maxTrackedPeers {
                    peers[key] = AppleTalkPacketCounts(rxPackets: 0, txPackets: count)
                }
            }
            return packetObserver
        }
        observer?()
    }

    /// Returns a consistent immutable snapshot of current interface and per-peer counters.
    public func snapshot() -> AppleTalkTrafficSnapshot {
        lock.withLock {
            AppleTalkTrafficSnapshot(
                interfaceCounts: interfaceCounts,
                peerCounts: peers
            )
        }
    }

    /// Resets all counters to zero (intended for unit test isolation).
    public func reset() {
        lock.withLock {
            interfaceCounts = AppleTalkPacketCounts()
            peers.removeAll(keepingCapacity: true)
        }
    }
}

/// Process-wide lightweight registry aggregating live DDP traffic per AppleTalk interface
/// across standalone native datagram transports (`LocalAppleTalkService`, `LToUDPService`,
/// `TashTalkService`, `AURPTunnelService`, `XPCDDPDatagramIO`) so the Network Map reflects
/// real EtherTalk/LocalTalk/AURP activity even when the Router and MacIP Gateway are off.
public final class AppleTalkInterfaceTrafficRegistry: @unchecked Sendable {
    /// Shared singleton registry.
    public static let shared = AppleTalkInterfaceTrafficRegistry()

    private static let maxTrackedInterfaces = 32
    private let lock = FrameDeviceLock()
    private var trackersByInterface: [String: AppleTalkTrafficTracker] = [:]
    private var globalObserver: (@Sendable () -> Void)?

    private init() {}

    /// Installs or clears an optional lightweight callback invoked whenever any tracked
    /// interface records a DDP packet.
    public func setPacketObserver(_ observer: (@Sendable () -> Void)?) {
        let trackers: [AppleTalkTrafficTracker] = lock.withLock {
            globalObserver = observer
            return Array(trackersByInterface.values)
        }
        for tracker in trackers {
            tracker.setPacketObserver(observer)
        }
    }

    /// Normalizes an AppleTalk interface identifier using pure-Swift whitespace trimming
    /// (compatible with WASI `FoundationEssentials` where `NSString.trimmingCharacters` is absent).
    private static func normalizedInterfaceKey(_ interface: String) -> String {
        var slice = interface[...]
        while let first = slice.first, first.isWhitespace || first.isNewline {
            slice = slice.dropFirst()
        }
        while let last = slice.last, last.isWhitespace || last.isNewline {
            slice = slice.dropLast()
        }
        return String(slice).lowercased()
    }

    /// Returns (or creates, up to `maxTrackedInterfaces`) the tracker for `interface`.
    private func tracker(for interface: String) -> AppleTalkTrafficTracker? {
        let key = Self.normalizedInterfaceKey(interface)
        guard !key.isEmpty else { return nil }
        return lock.withLock {
            if let existing = trackersByInterface[key] {
                return existing
            }
            guard trackersByInterface.count < Self.maxTrackedInterfaces else { return nil }
            let created = AppleTalkTrafficTracker()
            if let obs = globalObserver {
                created.setPacketObserver(obs)
            }
            trackersByInterface[key] = created
            return created
        }
    }

    /// Records `count` received DDP datagram(s) on `interface` from `(sourceNetwork, sourceNode)`.
    public func recordRx(interface: String, sourceNetwork: UInt16, sourceNode: UInt8, count: UInt64 = 1) {
        tracker(for: interface)?.recordRx(sourceNetwork: sourceNetwork, sourceNode: sourceNode, count: count)
    }

    /// Records `count` transmitted DDP datagram(s) on `interface` to `(destinationNetwork, destinationNode)`.
    public func recordTx(interface: String, destinationNetwork: UInt16, destinationNode: UInt8, count: UInt64 = 1) {
        tracker(for: interface)?.recordTx(destinationNetwork: destinationNetwork, destinationNode: destinationNode, count: count)
    }

    /// Returns the current traffic snapshot for `interface`, or an empty snapshot if unseen.
    public func snapshot(forInterface interface: String) -> AppleTalkTrafficSnapshot {
        let key = Self.normalizedInterfaceKey(interface)
        guard !key.isEmpty else { return AppleTalkTrafficSnapshot() }
        let existing: AppleTalkTrafficTracker? = lock.withLock {
            trackersByInterface[key]
        }
        return existing?.snapshot() ?? AppleTalkTrafficSnapshot()
    }

    /// Clears all tracked interface counters (intended for unit test isolation).
    public func resetForTesting() {
        lock.withLock {
            trackersByInterface.removeAll()
        }
    }
}
