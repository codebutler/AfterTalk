// PeerTransport.swift
// AppleTalkP2P
//
// Deterministic in-memory test transport:
// - `InMemoryPeerNetwork` / `InMemoryPeerChannelLink`: deterministic zero-network
//   bidirectional link factory for fast unit & E2E tests
//
// Live Internet P2P tunnels use standard RFC-compliant WebRTC DataChannels
// (`WebRTCDataChannelTransport`, backed by vendored `libdatachannel` + `libjuice`
// ICE/STUN/TURN + `CNIOBoringSSL` DTLS 1.2 + `usrsctp` SCTP/DCEP).

#if !os(WASI)

public import Foundation

// MARK: - InMemoryPeerNetwork (Deterministic Zero-Network Link Factory for Unit & E2E Tests)

/// A link between two peers in one process, for tests.
public final class InMemoryPeerChannelLink: PeerChannelLink, @unchecked Sendable {
    public let peerID: String
    public let isRelayed: Bool
    private let lock = NSLock()
    private weak var counterpart: InMemoryPeerChannelLink?
    private var closed = false
    private var state: PeerConnectionState

    public let incomingDDP: AsyncStream<Data>
    private let ddpCont: AsyncStream<Data>.Continuation
    public let incomingControl: AsyncStream<Data>
    private let ctrlCont: AsyncStream<Data>.Continuation
    public let incomingAdmin: AsyncStream<Data>
    private let adminCont: AsyncStream<Data>.Continuation

    private init(peerID: String, isRelayed: Bool, latencyMs: Int) {
        self.peerID = peerID.lowercased()
        self.isRelayed = isRelayed
        self.state = isRelayed ? .connectedRelayed(latencyMs: latencyMs) : .connectedDirect(latencyMs: latencyMs)
        let (ddpS, ddpC) = AsyncStream.makeStream(of: Data.self)
        self.incomingDDP = ddpS
        self.ddpCont = ddpC
        let (ctrlS, ctrlC) = AsyncStream.makeStream(of: Data.self)
        self.incomingControl = ctrlS
        self.ctrlCont = ctrlC
        let (adminS, adminC) = AsyncStream.makeStream(of: Data.self)
        self.incomingAdmin = adminS
        self.adminCont = adminC
    }

    public static func makePair(
        peerA: String,
        peerB: String,
        isRelayed: Bool = false,
        latencyMs: Int = 12
    ) -> (InMemoryPeerChannelLink, InMemoryPeerChannelLink) {
        let linkA = InMemoryPeerChannelLink(peerID: peerB, isRelayed: isRelayed, latencyMs: latencyMs)
        let linkB = InMemoryPeerChannelLink(peerID: peerA, isRelayed: isRelayed, latencyMs: latencyMs)
        linkA.counterpart = linkB
        linkB.counterpart = linkA
        return (linkA, linkB)
    }

    public func connectionState() async -> PeerConnectionState {
        lock.withLock { closed ? .offline : state }
    }

    public func sendDDP(_ payload: Data) async throws {
        let target: InMemoryPeerChannelLink? = lock.withLock { closed ? nil : counterpart }
        guard let target else { throw PeerTransportError.closed }
        target.deliverDDP(payload)
    }

    public func sendControl(_ payload: Data) async throws {
        let target: InMemoryPeerChannelLink? = lock.withLock { closed ? nil : counterpart }
        guard let target else { throw PeerTransportError.closed }
        target.deliverControl(payload)
    }

    public func sendAdmin(_ payload: Data) async throws {
        let target: InMemoryPeerChannelLink? = lock.withLock { closed ? nil : counterpart }
        guard let target else { throw PeerTransportError.closed }
        target.deliverAdmin(payload)
    }

    public func restartICE() async {
        // Always connected in-memory
    }

    public func close() async {
        let other: InMemoryPeerChannelLink? = lock.withLock {
            guard !closed else { return nil }
            closed = true
            state = .offline
            let c = counterpart
            counterpart = nil
            return c
        }
        ddpCont.finish()
        ctrlCont.finish()
        adminCont.finish()
        if let other {
            other.peerClosed()
        }
    }

    private func peerClosed() {
        lock.withLock {
            closed = true
            state = .offline
            counterpart = nil
        }
        ddpCont.finish()
        ctrlCont.finish()
        adminCont.finish()
    }

    private func deliverDDP(_ data: Data) {
        let ok = lock.withLock { !closed }
        if ok { ddpCont.yield(data) }
    }

    private func deliverControl(_ data: Data) {
        let ok = lock.withLock { !closed }
        if ok { ctrlCont.yield(data) }
    }

    private func deliverAdmin(_ data: Data) {
        let ok = lock.withLock { !closed }
        if ok { adminCont.yield(data) }
    }
}

/// Shared in-memory peer link rendezvous so two `P2PManager` actors in tests can
/// establish live bidirectional `InMemoryPeerChannelLink` pairs with zero real sockets.
public actor InMemoryPeerNetwork {
    private struct PendingPair {
        let aPeerID: String
        let bPeerID: String
        let linkForA: InMemoryPeerChannelLink
        let linkForB: InMemoryPeerChannelLink
    }

    private var pairs: [String: PendingPair] = [:]
    public var simulateRelayed: Bool = false

    public init(simulateRelayed: Bool = false) {
        self.simulateRelayed = simulateRelayed
    }

    public func connect(localPeerID: String, remotePeerID: String) -> InMemoryPeerChannelLink {
        let a = localPeerID.lowercased()
        let b = remotePeerID.lowercased()
        let key = a <= b ? "\(a):\(b)" : "\(b):\(a)"
        if let existing = pairs[key] {
            return existing.aPeerID == a ? existing.linkForA : existing.linkForB
        }
        let (lo, hi) = a <= b ? (a, b) : (b, a)
        let (linkLo, linkHi) = InMemoryPeerChannelLink.makePair(peerA: lo, peerB: hi, isRelayed: simulateRelayed)
        pairs[key] = PendingPair(aPeerID: lo, bPeerID: hi, linkForA: linkLo, linkForB: linkHi)
        return a == lo ? linkLo : linkHi
    }

    public func disconnect(localPeerID: String, remotePeerID: String) async {
        let a = localPeerID.lowercased()
        let b = remotePeerID.lowercased()
        let key = a <= b ? "\(a):\(b)" : "\(b):\(a)"
        if let pair = pairs.removeValue(forKey: key) {
            await pair.linkForA.close()
            await pair.linkForB.close()
        }
    }
}

#endif
