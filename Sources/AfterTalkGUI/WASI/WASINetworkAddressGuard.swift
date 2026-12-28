// WASINetworkAddressGuard.swift
// AfterTalkGUI
//
// Browser/WASI network address guard rejecting private, loopback, link-local,
// CGNAT, ULA, and mDNS `.local` TCP/UDP targets outside the in-browser virtual
// LAN (`10.0.2.0/24` / `*.internal`) with a clear, user-friendly explanation.

#if os(WASI)

import Foundation
import Utilities

/// Error thrown in the WASI web demo when a user attempts to connect over TCP/UDP
/// to a private, local-network, loopback, or `.local` address outside `10.0.2.0/24`.
enum WASINetworkAddressError: Error, LocalizedError, Sendable {
    case privateOrLocalAddress(host: String, message: String)

    var errorDescription: String? {
        switch self {
        case .privateOrLocalAddress(_, let message):
            return message
        }
    }
}

/// Shared WASI connection guard delegating classification to
/// ``BrowserNetworkAddressClassifier`` (`Sources/Utilities/`).
///
/// Enforced at every browser TCP/UDP connection entry point (AFP/DSI TCP, ANA UDP,
/// Program Linking `eppc://`, Timbuktu TCP, SLP probe, AURP peer, and raw virtual
/// TCP/UDP sockets) while allowing `10.0.2.0/24`, `*.internal`, AppleTalk
/// `net.node[.socket]`, and public internet addresses/hostnames.
enum WASINetworkAddressGuard {
    /// Returns the friendly browser-sandbox explanation if `host` is blocked in the
    /// web demo, or `nil` if `host` is allowed.
    nonisolated static func rejectionMessage(for host: String) -> String? {
        BrowserNetworkAddressClassifier.rejectionMessage(for: host)
    }

    /// Validates `host` for outbound TCP/UDP connections in the web demo, throwing
    /// ``WASINetworkAddressError/privateOrLocalAddress(host:message:)`` if blocked.
    nonisolated static func validate(_ host: String) throws {
        if let message = rejectionMessage(for: host) {
            throw WASINetworkAddressError.privateOrLocalAddress(
                host: host.trimmingCharacters(in: .whitespacesAndNewlines),
                message: message
            )
        }
    }

    /// Validates the TCP/UDP peer inside a ``ServerSelection`` (`.tcp` host or
    /// `.aurp` peer host). Pure AppleTalk, LToUDP multicast, and serial transports
    /// are always allowed.
    nonisolated static func rejectionMessage(for selection: ServerSelection) -> String? {
        switch selection.transport {
        case .tcp(let host, _):
            return rejectionMessage(for: host)
        case .aurp(let peerHost, _, _, _):
            return rejectionMessage(for: peerHost)
        case .etherTalk, .ltoUDP, .tashTalk:
            return nil
        }
    }
}

#endif
