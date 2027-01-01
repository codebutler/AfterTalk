// AURPDatagramSourceFilter.swift
// AppleTalkCore
//
// Decides which received UDP datagrams belong to one AURP tunnel, for links that
// see senders as host strings (the WASI virtual network) rather than `sockaddr_in`.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

/// Accepts only the datagrams of one AURP link's peer, by the sender's address and port.
///
/// AURP has no authentication (RFC 1504, Section 2.5 carries it in plain UDP on port 387), so a
/// tunnel is only as private as its source check. This mirrors the native `AURPUDPEndpoint`:
/// - **IPv4 literal peer:** only datagrams from that address are accepted, from any port, since a
///   router without the right to use port 387 sends from another one.
/// - **Host name peer:** the browser cannot resolve names itself. Replies through the internet relay
///   (Wisp) carry the host name that this link sent to, so they come from the peer. A name of the
///   virtual network answers with an address instead: there the first sender of a valid `Open-Req`
///   (or, because this side opens too, `Open-Rsp`) is taken as the peer, and from then on only its
///   address and port are accepted.
/// - **Wildcard (`listen`) peer:** only a valid `Open-Req` (AIR 3.0.1 `CODE:3` `0x4ed0`) introduces
///   a peer, which stays until ``release()``.
///
/// Any other sender whose address is not an IPv4 literal is dropped.
public struct AURPDatagramSourceFilter: Sendable {
    /// How the configured peer is matched.
    public enum Mode: Equatable, Sendable {
        /// The peer is the IPv4 address in this Domain Identifier.
        case literal(AURPDomainIdentifier)
        /// The peer is a host name; the first sender to open the tunnel is taken as the peer.
        case hostName
        /// No peer is configured; the first sender of a valid `Open-Req` is taken as the peer.
        case passive
    }

    public let mode: Mode
    private let peerHost: String
    /// The sender that introduced itself, for ``Mode/hostName`` and ``Mode/passive`` links.
    public private(set) var learnedPeer: (host: String, port: UInt16)?

    /// Creates the filter for a link configured with `peerHost` (a dotted quad, a host name, or a
    /// wildcard per ``AURPConstants/isWildcardPeer(_:)``).
    public init(peerHost: String) {
        let peerHost = peerHost.trimmingWhitespace()
        self.peerHost = peerHost.lowercased()
        if AURPConstants.isWildcardPeer(peerHost) {
            mode = .passive
        } else if let literal = AURPDomainIdentifier(ipv4String: peerHost) {
            mode = .literal(literal)
        } else {
            mode = .hostName
        }
    }

    /// Whether a datagram from `sourceHost:sourcePort` belongs to this link. May learn the peer.
    public mutating func admits(sourceHost: String, sourcePort: UInt16, data: Data) -> Bool {
        // The virtual network names a sender by host only in replies to what this link sent there
        // (`WispUdpConntrack` in `vnet/wisp.mjs`); packets of others always carry an IPv4 address.
        if mode == .hostName, sourceHost.lowercased() == peerHost {
            learnedPeer = (sourceHost, sourcePort)
            return true
        }
        // Native AURP is IPv4 only (RFC 1504 IPv4 Domain Identifiers, Section 2.3); a sender
        // that is not a dotted quad can be neither the configured nor a learned peer.
        guard let source = AURPDomainIdentifier(ipv4String: sourceHost) else { return false }
        if case .literal(let expected) = mode { return source == expected }

        if let learned = learnedPeer {
            return learned.port == sourcePort && AURPDomainIdentifier(ipv4String: learned.host) == source
        }
        guard sourcePort != 0, let packet = AURPPacket.decode(data), introducesPeer(packet) else { return false }
        learnedPeer = (sourceHost, sourcePort)
        return true
    }

    /// Forgets a learned peer, so that another one can introduce itself. A literal peer stays.
    public mutating func release() {
        learnedPeer = nil
    }

    /// Whether `packet` may introduce the peer of a link that has none yet.
    ///
    /// Always a valid `Open-Req` (non-zero connection ID, sequence 0; AIR 3.0.1 `CODE:3`
    /// `0x4ee0`, `0x4ee8`). A host name link also sends its own `Open-Req` to the peer, whose
    /// successful `Open-Rsp` (non-negative update rate, RFC 1504) may arrive before the peer's
    /// own `Open-Req`.
    private func introducesPeer(_ packet: AURPPacket) -> Bool {
        if AURPPeerSession.isValidOpenRequest(packet) { return true }
        guard mode == .hostName, case .routing(let header, .openRsp(let rateOrError, _)) = packet.body else {
            return false
        }
        return header.connectionID != 0 && rateOrError >= 0
    }
}
