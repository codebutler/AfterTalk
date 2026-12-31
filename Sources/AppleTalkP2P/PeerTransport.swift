// PeerTransport.swift
// AppleTalkP2P
//
// Shared P2P transport utilities & deterministic in-memory test transport:
// - RFC 5389 STUN client packet codecs (XOR-MAPPED-ADDRESS encode/decode)
// - `InMemoryPeerNetwork` / `InMemoryPeerChannelLink`: deterministic zero-network
//   bidirectional link factory for fast unit & E2E tests
//
// Live Internet P2P tunnels use standard RFC-compliant WebRTC DataChannels
// (`WebRTCDataChannelTransport`, backed by vendored `libdatachannel` + `libjuice`
// ICE/STUN/TURN + `CNIOBoringSSL` DTLS 1.2 + `usrsctp` SCTP/DCEP).

#if !os(WASI)

public import Foundation

// MARK: - RFC 5389 STUN Client

/// This computer's address as the STUN server sees it (RFC 8489, XOR-MAPPED-ADDRESS).
public struct STUNMappedAddress: Equatable, Sendable {
    public let host: String
    public let port: UInt16

    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }
}

/// RFC 5389 STUN Binding Request/Response codec (Section 6 & Section 15.2 `XOR-MAPPED-ADDRESS`).
public enum STUNClient {
    public static let magicCookie: UInt32 = 0x2112A442
    public static let defaultServers: [(host: String, port: UInt16)] = [
        ("stun.l.google.com", 19302),
        ("stun.cloudflare.com", 3478),
    ]

    /// Build a 20-byte RFC 5389 Binding Request with a random 12-byte transaction ID.
    public static func buildBindingRequest(transactionID: Data? = nil) -> (packet: Data, txID: Data) {
        let txID: Data
        if let transactionID, transactionID.count == 12 {
            txID = transactionID
        } else {
            txID = Data((0..<12).map { _ in UInt8.random(in: 0...255) })
        }
        var pkt = Data(capacity: 20)
        pkt.append(contentsOf: [0x00, 0x01]) // Binding Request
        pkt.append(contentsOf: [0x00, 0x00]) // Length = 0
        pkt.append(contentsOf: [0x21, 0x12, 0xA4, 0x42]) // Magic Cookie
        pkt.append(txID)
        return (pkt, txID)
    }

    /// Parse an RFC 5389 Binding Success Response (`0x0101`), extracting `XOR-MAPPED-ADDRESS` (`0x0020`)
    /// or falling back to `MAPPED-ADDRESS` (`0x0001`).
    public static func parseBindingResponse(_ data: Data, expectedTxID: Data) -> STUNMappedAddress? {
        guard data.count >= 20 else { return nil }
        let bytes = Array(data)
        let msgType = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
        let msgLen = Int((UInt16(bytes[2]) << 8) | UInt16(bytes[3]))
        guard msgType == 0x0101, 20 + msgLen <= bytes.count else { return nil }
        let cookie = (UInt32(bytes[4]) << 24) | (UInt32(bytes[5]) << 16) | (UInt32(bytes[6]) << 8) | UInt32(bytes[7])
        guard cookie == magicCookie else { return nil }
        guard Data(bytes[8..<20]) == expectedTxID else { return nil }

        var offset = 20
        var fallback: STUNMappedAddress?
        while offset + 4 <= 20 + msgLen {
            let attrType = (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
            let attrLen = Int((UInt16(bytes[offset + 2]) << 8) | UInt16(bytes[offset + 3]))
            offset += 4
            guard offset + attrLen <= 20 + msgLen else { break }

            if attrType == 0x0020 && attrLen >= 8 && bytes[offset + 1] == 0x01 {
                // XOR-MAPPED-ADDRESS IPv4
                let xPort = ((UInt16(bytes[offset + 2]) << 8) | UInt16(bytes[offset + 3])) ^ UInt16(magicCookie >> 16)
                let a = bytes[offset + 4] ^ 0x21
                let b = bytes[offset + 5] ^ 0x12
                let c = bytes[offset + 6] ^ 0xA4
                let d = bytes[offset + 7] ^ 0x42
                return STUNMappedAddress(host: "\(a).\(b).\(c).\(d)", port: xPort)
            } else if attrType == 0x0001 && attrLen >= 8 && bytes[offset + 1] == 0x01 {
                let port = (UInt16(bytes[offset + 2]) << 8) | UInt16(bytes[offset + 3])
                fallback = STUNMappedAddress(
                    host: "\(bytes[offset + 4]).\(bytes[offset + 5]).\(bytes[offset + 6]).\(bytes[offset + 7])",
                    port: port
                )
            }
            // Attributes are 4-byte padded
            offset += (attrLen + 3) & ~3
        }
        return fallback
    }

    /// Build a Binding Success Response (used in tests and loopback verification).
    public static func buildBindingResponse(txID: Data, mappedHost: String, mappedPort: UInt16) -> Data {
        let parts = mappedHost.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4, txID.count == 12 else { return Data() }
        var pkt = Data(capacity: 32)
        pkt.append(contentsOf: [0x01, 0x01]) // Binding Success
        pkt.append(contentsOf: [0x00, 0x0C]) // 12 bytes attribute
        pkt.append(contentsOf: [0x21, 0x12, 0xA4, 0x42])
        pkt.append(txID)
        // XOR-MAPPED-ADDRESS (0x0020), len 8
        pkt.append(contentsOf: [0x00, 0x20, 0x00, 0x08, 0x00, 0x01])
        let xPort = mappedPort ^ UInt16(magicCookie >> 16)
        pkt.append(UInt8(xPort >> 8))
        pkt.append(UInt8(xPort & 0xFF))
        pkt.append(parts[0] ^ 0x21)
        pkt.append(parts[1] ^ 0x12)
        pkt.append(parts[2] ^ 0xA4)
        pkt.append(parts[3] ^ 0x42)
        return pkt
    }
}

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
