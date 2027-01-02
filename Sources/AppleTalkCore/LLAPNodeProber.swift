// LLAPNodeProber.swift
// AppleTalkCore
//
// What a station on a LocalTalk link does whether its frames travel over UDP or through a TashTalk
// adapter, and whether it is a service or a router port: choose a node ID, and note who talks to whom.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

/// Finds a node ID that no other station on a LocalTalk link uses.
///
/// *Inside AppleTalk, 2nd Ed.*, Ch. 1 pp. 1-10–1-12 and Appendix B, `AcquireAddress` (p. B-7): the
/// station picks a candidate, sends `lapENQ` frames to it, and takes it unless another station
/// objects. The owner sends the frames (``acquire(isolation:sendENQ:)``) and shows the prober what
/// it receives (``isCollision(lapType:destination:source:)``).
public final class LLAPNodeProber: Sendable {
    /// Node IDs for user stations (*Inside AppleTalk, 2nd Ed.*, Ch. 1 p. 1-4).
    public static let userNodes: ClosedRange<UInt8> = 1...127
    /// Node IDs for servers and routers (*Inside AppleTalk, 2nd Ed.*, Ch. 1 p. 1-4).
    public static let serverNodes: ClosedRange<UInt8> = 128...254
    /// Candidates tried before giving up.
    static let maxCandidates = 24

    private let nodes: ClosedRange<UInt8>
    private let preferredNode: UInt8?
    private let probeCount: Int
    private let probeInterval: Duration
    private let sleep: @Sendable (Duration) async throws -> Void

    private struct State {
        /// Changes when a search starts or is cancelled, so that an older one notices.
        var search: UInt64 = 0
        /// The node being probed.
        var candidate: UInt8?
        var collided = false
        var waiter: CheckedContinuation<Void, Never>?
        /// Tells the timer of the current wait from an older one.
        var wait: UInt64 = 0
    }

    private let state = Locked(State())

    /// - Parameters:
    ///   - nodes: The class of node IDs to choose from.
    ///   - preferredNode: Tried first, in either class. Ignored unless it is in `1...254`.
    ///   - probeCount: `lapENQ` frames per candidate.
    ///   - probeInterval: Time to wait for an objection after each.
    ///   - sleep: Times that wait. Tests pass their own to control the clock.
    public init(
        nodes: ClosedRange<UInt8>,
        preferredNode: UInt8?,
        probeCount: Int,
        probeInterval: Duration,
        sleep: (@Sendable (Duration) async throws -> Void)? = nil
    ) {
        self.nodes = nodes
        self.preferredNode = preferredNode.flatMap { (1...254).contains($0) ? $0 : nil }
        self.probeCount = max(1, probeCount)
        self.probeInterval = probeInterval
        self.sleep = sleep ?? { try await Task.sleep(for: $0) }
    }

    /// Probe until a candidate stays unanswered, and return it.
    ///
    /// It runs on the caller's actor, so a caller that stores the result right away starts to
    /// defend the node before it handles another frame.
    ///
    /// - Parameter sendENQ: Transmits a `lapENQ` whose destination and source are the given node.
    /// - Throws: `AppleTalkIOError.addressAcquisitionFailed` if every candidate was taken,
    ///   `CancellationError` after ``cancel()``, or what `sendENQ` throws.
    public func acquire(
        isolation: isolated (any Actor)? = #isolation,
        sendENQ: @Sendable (UInt8) async throws -> Void
    ) async throws -> UInt8 {
        let mine = state.withLock { state in
            state.search &+= 1
            return state.search
        }
        defer {
            state.withLock { state in if state.search == mine { state.candidate = nil } }
        }

        var tried = Set<UInt8>()
        var node = preferredNode ?? UInt8.random(in: nodes)
        for _ in 0..<Self.maxCandidates {
            tried.insert(node)
            try state.withLock { state in
                guard state.search == mine else { throw CancellationError() }
                state.candidate = node
                state.collided = false
            }

            var isTaken = false
            for _ in 0..<probeCount where !isTaken {
                try Task.checkCancellation()
                try await sendENQ(node)
                await waitForObjection()
                isTaken = try state.withLock { state in
                    guard state.search == mine else { throw CancellationError() }
                    return state.collided
                }
            }
            if !isTaken { return node }

            node = UInt8.random(in: nodes)
            for _ in 0..<64 where tried.contains(node) {
                node = UInt8.random(in: nodes)
            }
        }
        throw AppleTalkIOError.addressAcquisitionFailed
    }

    /// Show the prober a received frame. Returns `true` if it proves that another station uses, or
    /// is probing for, the current candidate. The frame needs no further handling then.
    ///
    /// Ch. 1 pp. 1-10–1-12: the owner of the node answers with `lapACK`, and a station probing for
    /// the same node sends `lapENQ`. A directed frame that comes from the node is proof as well.
    public func isCollision(lapType: UInt8, destination: UInt8, source: UInt8) -> Bool {
        let (isCollision, waiting) = state.withLock { state -> (Bool, CheckedContinuation<Void, Never>?) in
            guard let candidate = state.candidate else { return (false, nil) }
            let isACK = lapType == TashTalkConstants.lapACK && (destination == candidate || source == candidate)
            let isENQ = lapType == TashTalkConstants.lapENQ && destination == candidate
            let isDirectedFromNode = source == candidate && destination != 0xFF
            guard isACK || isENQ || isDirectedFromNode else { return (false, nil) }
            state.collided = true
            defer { state.waiter = nil }
            return (true, state.waiter)
        }
        waiting?.resume()
        return isCollision
    }

    /// Stop a running search, because the link is closing. It throws `CancellationError`.
    public func cancel() {
        let waiting = state.withLock { state in
            state.search &+= 1
            state.candidate = nil
            defer { state.waiter = nil }
            return state.waiter
        }
        waiting?.resume()
    }

    /// Wait out the probe interval, or less if a collision or ``cancel()`` comes first.
    private func waitForObjection(isolation: isolated (any Actor)? = #isolation) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let id: UInt64? = state.withLock { state in
                // `candidate` is nil after `cancel()`.
                guard state.candidate != nil, !state.collided else { return nil }
                state.waiter = continuation
                state.wait &+= 1
                return state.wait
            }
            guard let id else {
                continuation.resume()
                return
            }
            Task { [weak self, sleep, probeInterval] in
                try? await sleep(probeInterval)
                self?.endWait(id)
            }
        }
    }

    private func endWait(_ id: UInt64) {
        let waiting = state.withLock { state -> CheckedContinuation<Void, Never>? in
            guard state.wait == id else { return nil }
            defer { state.waiter = nil }
            return state.waiter
        }
        waiting?.resume()
    }
}

/// Notes the traffic between other stations on a shared LocalTalk link, for the Network Map.
public enum LLAPTrafficObserver {
    /// Record who sent `payload` to whom, if it is a DDP datagram between two other stations
    /// (*Inside AppleTalk, 2nd Ed.*, Ch. 1 p. 1-5, Ch. 4 pp. 4-6–4-8). It does not count towards our
    /// own received and sent packets.
    ///
    /// - Parameters:
    ///   - lapType: `lapDDPShort` or `lapDDPLong`.
    ///   - destination: Destination node in the LLAP header.
    ///   - source: Source node in the LLAP header.
    ///   - payload: What follows the LLAP header.
    ///   - network: The link's network number, or 0 while it is unknown.
    ///   - node: Our own node.
    ///   - interface: Name of the link in ``AppleTalkInterfaceTrafficRegistry``.
    public static func recordThirdPartyFlow(
        lapType: UInt8,
        destination: UInt8,
        source: UInt8,
        payload: Data,
        network: UInt16,
        node: UInt8,
        interface: String
    ) {
        guard destination != 0 && destination != 0xFF,
              source != 0 && source != 0xFF && source != node,
              let parsed = DDPHelper.parse(payload, lapType: lapType) else {
            return
        }

        // Short DDP carries sockets only; the nodes come from the LLAP header.
        let isShort = lapType == TashTalkConstants.lapDDPShort
        let from = isShort ? AppleTalkAddress(network: network, node: source, socket: 0) : parsed.source
        let to = isShort ? AppleTalkAddress(network: network, node: destination, socket: 0) : parsed.destination
        guard DDPWireDoctor.isValidSource(network: from.network, node: from.node),
              to.node != 0 && to.node != 0xFF else {
            return
        }

        // Leave out frames where our own station is either DDP endpoint.
        func isLocal(_ address: AppleTalkAddress) -> Bool {
            address.node == node && (network == 0 || address.network == 0 || address.network == network)
        }
        guard !isLocal(from) && !isLocal(to) else { return }

        AppleTalkInterfaceTrafficRegistry.shared.recordPeerFlow(
            interface: interface,
            sourceNetwork: from.network,
            sourceNode: from.node,
            destinationNetwork: to.network,
            destinationNode: to.node
        )
    }
}
