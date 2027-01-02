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

import Utilities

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

/// The sender and the receiver of traffic between two other stations.
///
/// Such traffic is counted on its own, so that it isn't taken for traffic of AfterTalk's own node
/// (*Inside AppleTalk, 2nd Ed.*, Ch. 4 pp. 4-6–4-8).
public struct AppleTalkFlowKey: Hashable, Sendable, Equatable {
    /// Originating unicast AppleTalk station `(network, node)`.
    public let source: AppleTalkPeerKey
    /// Destination unicast AppleTalk station `(network, node)`.
    public let destination: AppleTalkPeerKey

    /// Creates a directed peer-to-peer flow key from `source` to `destination`.
    public init(source: AppleTalkPeerKey, destination: AppleTalkPeerKey) {
        self.source = source
        self.destination = destination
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

/// Immutable point-in-time snapshot of interface-total, per-peer, and third-party
/// peer-to-peer DDP packet counts.
public struct AppleTalkTrafficSnapshot: Equatable, Sendable {
    /// Interface-wide RX and TX DDP totals (including broadcasts).
    public let interfaceCounts: AppleTalkPacketCounts
    /// Per-peer `(network, node)` RX and TX DDP totals (unicast station addresses only).
    public let peerCounts: [AppleTalkPeerKey: AppleTalkPacketCounts]
    /// Directed unicast `(source -> destination)` packet counts for third-party bus and
    /// cross-fabric routed traffic (strictly separate from Hub `interfaceCounts` / `peerCounts`).
    public let peerFlows: [AppleTalkFlowKey: UInt64]

    /// Total received DDP datagrams on this node/interface.
    public var rxPackets: UInt64 { interfaceCounts.rxPackets }
    /// Total transmitted DDP datagrams on this node/interface.
    public var txPackets: UInt64 { interfaceCounts.txPackets }
    /// Combined RX + TX DDP datagrams on this node/interface.
    public var totalPackets: UInt64 { interfaceCounts.totalPackets }
    /// Combined third-party / routed peer-to-peer flow packets.
    public var totalPeerFlowPackets: UInt64 {
        peerFlows.values.reduce(UInt64(0), &+)
    }

    /// Creates an immutable traffic snapshot.
    public init(
        interfaceCounts: AppleTalkPacketCounts = AppleTalkPacketCounts(),
        peerCounts: [AppleTalkPeerKey: AppleTalkPacketCounts] = [:],
        peerFlows: [AppleTalkFlowKey: UInt64] = [:]
    ) {
        self.interfaceCounts = interfaceCounts
        self.peerCounts = peerCounts
        self.peerFlows = peerFlows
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

/// Counts the DDP traffic of one interface, in total, for each peer and between other stations.
///
/// The memory is limited, and counting a known peer or pair allocates nothing.
public final class AppleTalkTrafficTracker: Sendable {
    /// Upper bound on distinct tracked peer keys per node/interface so spoofed or
    /// hostile networks cannot cause unbounded memory growth.
    public static let maxTrackedPeers = 256
    /// Upper bound on distinct tracked directed peer-to-peer flows per tracker;
    /// once full, new distinct flows evict the oldest tracked entry in O(1) via a ring buffer.
    public static let maxTrackedFlows = 256

    private struct State {
        var interfaceCounts = AppleTalkPacketCounts()
        var peers: [AppleTalkPeerKey: AppleTalkPacketCounts] = [:]
        var flows: [AppleTalkFlowKey: UInt64] = [:]
        /// Fixed-capacity FIFO ring tracking insertion order for O(1) bounded flow eviction.
        var flowRing: [AppleTalkFlowKey] = []
        var flowRingCursor: Int = 0
        var packetObserver: (@Sendable () -> Void)?
    }

    private let state = Locked(State())

    /// Creates an empty traffic tracker.
    public init() {
        state.withLock { state in
            state.peers.reserveCapacity(16)
            state.flows.reserveCapacity(16)
        }
    }

    /// Installs or clears an optional lightweight callback invoked (outside the lock)
    /// whenever a DDP packet is recorded, allowing UI render loops to wake cleanly on traffic.
    public func setPacketObserver(_ observer: (@Sendable () -> Void)?) {
        state.withLock { state in
            state.packetObserver = observer
        }
    }

    /// Records `count` received DDP datagram(s) from `(sourceNetwork, sourceNode)`.
    ///
    /// Per *Inside AppleTalk, 2nd Ed.* Ch. 4 (p. 4-8), node IDs `0x00` (unknown) and
    /// `0xFF` (broadcast) are never valid peer senders and are excluded from per-peer counts
    /// while still incrementing the interface RX total.
    public func recordRx(sourceNetwork: UInt16, sourceNode: UInt8, count: UInt64 = 1) {
        guard count > 0 else { return }
        let observer: (@Sendable () -> Void)? = state.withLock { state in
            state.interfaceCounts.rxPackets &+= count
            if sourceNode != 0 && sourceNode != 0xFF {
                let key = AppleTalkPeerKey(network: sourceNetwork, node: sourceNode)
                if var existing = state.peers[key] {
                    existing.rxPackets &+= count
                    state.peers[key] = existing
                } else if state.peers.count < Self.maxTrackedPeers {
                    state.peers[key] = AppleTalkPacketCounts(rxPackets: count, txPackets: 0)
                }
            }
            return state.packetObserver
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
        let observer: (@Sendable () -> Void)? = state.withLock { state in
            state.interfaceCounts.txPackets &+= count
            if destinationNode != 0 && destinationNode != 0xFF {
                let key = AppleTalkPeerKey(network: destinationNetwork, node: destinationNode)
                if var existing = state.peers[key] {
                    existing.txPackets &+= count
                    state.peers[key] = existing
                } else if state.peers.count < Self.maxTrackedPeers {
                    state.peers[key] = AppleTalkPacketCounts(rxPackets: 0, txPackets: count)
                }
            }
            return state.packetObserver
        }
        observer?()
    }

    /// Records `count` unicast third-party or routed DDP datagram(s) flowing directly
    /// from `(sourceNetwork, sourceNode)` to `(destinationNetwork, destinationNode)`.
    ///
    /// Per *Inside AppleTalk, 2nd Ed.* Ch. 4 (pp. 4-6–4-8):
    /// - Rejects unknown (`0x00`) and broadcast (`0xFF`) node IDs on either endpoint.
    /// - Rejects self-loops where `source == destination`.
    /// - Strictly preserves separation from Hub accounting: NEVER modifies `interfaceCounts`
    ///   or `peers` (`Hub <-> Node`), so third-party traffic never spawns misleading Hub pulses.
    /// - Bounded to ``maxTrackedFlows`` distinct flows using O(1) FIFO ring eviction.
    public func recordPeerFlow(
        sourceNetwork: UInt16,
        sourceNode: UInt8,
        destinationNetwork: UInt16,
        destinationNode: UInt8,
        count: UInt64 = 1
    ) {
        guard count > 0 else { return }
        // Unicast station IDs only (Inside AppleTalk Ch. 4 p. 4-8: 0x00 unknown, 0xFF broadcast).
        guard sourceNode != 0 && sourceNode != 0xFF,
              destinationNode != 0 && destinationNode != 0xFF else {
            return
        }
        let source = AppleTalkPeerKey(network: sourceNetwork, node: sourceNode)
        let destination = AppleTalkPeerKey(network: destinationNetwork, node: destinationNode)
        guard source != destination else { return }

        let key = AppleTalkFlowKey(source: source, destination: destination)
        let observer: (@Sendable () -> Void)? = state.withLock { state in
            if let existing = state.flows[key] {
                // Steady-state hit: O(1) in-place update with zero allocations.
                state.flows[key] = existing &+ count
            } else if state.flows.count < Self.maxTrackedFlows {
                state.flows[key] = count
                state.flowRing.append(key)
            } else if !state.flowRing.isEmpty {
                // Bounded FIFO eviction in O(1) using the fixed-size ring cursor.
                let evicted = state.flowRing[state.flowRingCursor]
                state.flows.removeValue(forKey: evicted)
                state.flowRing[state.flowRingCursor] = key
                state.flowRingCursor = (state.flowRingCursor + 1) % state.flowRing.count
                state.flows[key] = count
            }
            return state.packetObserver
        }
        observer?()
    }

    /// Returns a consistent immutable snapshot of current interface, per-peer, and peer-flow counters.
    public func snapshot() -> AppleTalkTrafficSnapshot {
        state.withLock { state in
            AppleTalkTrafficSnapshot(
                interfaceCounts: state.interfaceCounts,
                peerCounts: state.peers,
                peerFlows: state.flows
            )
        }
    }

    /// Resets all counters to zero (intended for unit test isolation).
    public func reset() {
        state.withLock { state in
            state.interfaceCounts = AppleTalkPacketCounts()
            state.peers.removeAll(keepingCapacity: true)
            state.flows.removeAll(keepingCapacity: true)
            state.flowRing.removeAll(keepingCapacity: true)
            state.flowRingCursor = 0
        }
    }
}

/// The DDP traffic of every AppleTalk interface of this process, for the Network Map.
///
/// The transports count here themselves (`LocalAppleTalkService`, `LToUDPService`, `TashTalkService`,
/// `AURPTunnelService`, `XPCDDPDatagramIO`), so the map shows traffic even when the router and the MacIP
/// gateway are off.
public final class AppleTalkInterfaceTrafficRegistry: Sendable {
    /// Shared singleton registry.
    public static let shared = AppleTalkInterfaceTrafficRegistry()

    /// Most interfaces tracked at once. One more replaces the interface that has been quiet longest.
    static let maxTrackedInterfaces = 32

    private struct State {
        var trackersByInterface: [String: AppleTalkTrafficTracker] = [:]
        /// When each tracked interface last recorded a packet, as a value of ``recordCount``.
        var lastRecordByInterface: [String: UInt64] = [:]
        /// Number of records so far, used as a clock to order the interfaces by last use.
        var recordCount: UInt64 = 0
        var globalObserver: (@Sendable () -> Void)?
    }

    private let state = Locked(State())
    /// Dedicated tracker for cross-fabric unicast flows forwarded by `AppleTalkRouter`
    /// (e.g. LocalTalk <-> EtherTalk, EtherTalk <-> P2P Peer, ARAP <-> EtherTalk, AURP <-> EtherTalk).
    private let routedFlowTracker = AppleTalkTrafficTracker()

    /// The app uses ``shared``; tests make their own.
    init() {}

    /// Installs or clears an optional lightweight callback invoked whenever any tracked
    /// interface or cross-fabric router flow records a DDP packet.
    public func setPacketObserver(_ observer: (@Sendable () -> Void)?) {
        let trackers: [AppleTalkTrafficTracker] = state.withLock { state in
            state.globalObserver = observer
            return Array(state.trackersByInterface.values)
        }
        routedFlowTracker.setPacketObserver(observer)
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

    /// Returns (or creates) the tracker that records a packet on `interface`.
    ///
    /// When `maxTrackedInterfaces` are tracked already, a new interface takes the place of the one
    /// that has been quiet longest. Otherwise an app that had opened many tunnels and ports over
    /// time would never show traffic on the ones it opens later.
    private func tracker(for interface: String) -> AppleTalkTrafficTracker? {
        let key = Self.normalizedInterfaceKey(interface)
        guard !key.isEmpty else { return nil }
        return state.withLock { state in
            state.recordCount &+= 1
            state.lastRecordByInterface[key] = state.recordCount
            if let existing = state.trackersByInterface[key] {
                return existing
            }
            if state.trackersByInterface.count >= Self.maxTrackedInterfaces,
               let quietest = state.lastRecordByInterface.min(by: { $0.value < $1.value })?.key {
                state.trackersByInterface[quietest] = nil
                state.lastRecordByInterface[quietest] = nil
            }
            let created = AppleTalkTrafficTracker()
            if let obs = state.globalObserver {
                created.setPacketObserver(obs)
            }
            state.trackersByInterface[key] = created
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

    /// Records `count` third-party unicast DDP datagram(s) observed on a shared bus `interface`
    /// flowing directly from `(sourceNetwork, sourceNode)` to `(destinationNetwork, destinationNode)`
    /// without touching Hub `rxPackets` / `txPackets` counters.
    public func recordPeerFlow(
        interface: String,
        sourceNetwork: UInt16,
        sourceNode: UInt8,
        destinationNetwork: UInt16,
        destinationNode: UInt8,
        count: UInt64 = 1
    ) {
        tracker(for: interface)?.recordPeerFlow(
            sourceNetwork: sourceNetwork,
            sourceNode: sourceNode,
            destinationNetwork: destinationNetwork,
            destinationNode: destinationNode,
            count: count
        )
    }

    /// Records `count` cross-fabric unicast DDP datagram(s) forwarded between two distinct
    /// ports by `AppleTalkRouter` without touching per-interface Hub RX/TX counters.
    public func recordRoutedFlow(
        sourceNetwork: UInt16,
        sourceNode: UInt8,
        destinationNetwork: UInt16,
        destinationNode: UInt8,
        count: UInt64 = 1
    ) {
        routedFlowTracker.recordPeerFlow(
            sourceNetwork: sourceNetwork,
            sourceNode: sourceNode,
            destinationNetwork: destinationNetwork,
            destinationNode: destinationNode,
            count: count
        )
    }

    /// Returns the current traffic snapshot for `interface`, or an empty snapshot if unseen.
    public func snapshot(forInterface interface: String) -> AppleTalkTrafficSnapshot {
        let key = Self.normalizedInterfaceKey(interface)
        guard !key.isEmpty else { return AppleTalkTrafficSnapshot() }
        let existing: AppleTalkTrafficTracker? = state.withLock { state in
            state.trackersByInterface[key]
        }
        return existing?.snapshot() ?? AppleTalkTrafficSnapshot()
    }

    /// Returns the current snapshot of cross-fabric unicast flows recorded by `AppleTalkRouter`.
    public func routedFlowSnapshot() -> AppleTalkTrafficSnapshot {
        routedFlowTracker.snapshot()
    }

    /// Returns all currently tracked non-empty peer-to-peer flow tables keyed by normalized
    /// interface name (excluding cross-fabric routed flows, which live in ``routedFlowSnapshot()``).
    public func allPeerFlowsByInterface() -> [String: [AppleTalkFlowKey: UInt64]] {
        let pairs: [(String, AppleTalkTrafficTracker)] = state.withLock { state in
            Array(state.trackersByInterface)
        }
        var result: [String: [AppleTalkFlowKey: UInt64]] = [:]
        for (iface, tracker) in pairs {
            let flows = tracker.snapshot().peerFlows
            if !flows.isEmpty {
                result[iface] = flows
            }
        }
        return result
    }

    /// Clears all tracked interface and routed flow counters (intended for unit test isolation).
    public func resetForTesting() {
        state.withLock { state in
            state.trackersByInterface.removeAll()
            state.lastRecordByInterface.removeAll()
        }
        routedFlowTracker.reset()
    }
}
