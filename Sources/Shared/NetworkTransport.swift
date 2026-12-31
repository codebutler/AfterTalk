// NetworkTransport.swift
// Shared
//
// Unified transport enum for all network transports (TCP, EtherTalk, LToUDP, AURP)
// Used by CLI, helper daemon, and XPC protocol

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Network transport types for AFP connections
public enum NetworkTransport: Sendable, Equatable, Hashable, Codable, CustomStringConvertible {
    /// AFP over TCP/DSI (port 548 default)
    case tcp(host: String, port: UInt16)

    /// AFP over AppleTalk/ASP via EtherTalk (raw Ethernet frames)
    case etherTalk(interface: String)

    /// AFP over AppleTalk/ASP via LocalTalk over UDP multicast (default 239.192.76.84:1954)
    case ltoUDP(group: String = "239.192.76.84", port: UInt16 = 1954)

    /// AFP over AppleTalk/ASP via RFC 1504 AURP over UDP (default port 387)
    case aurp(peerHost: String, peerPort: UInt16 = 387, localPort: UInt16 = 387)

    /// AFP over AppleTalk/ASP via native TashTalk USB LocalTalk serial port (1 Mbps, RTS/CTS)
    case tashTalk(device: String)

    /// Human-readable description
    public var description: String {
        switch self {
        case .tcp(let host, let port):
            return "tcp://\(host):\(port)"
        case .etherTalk(let interface):
            return "ethertalk://\(interface)"
        case .ltoUDP(let group, let port):
            return "ltoudp://\(group):\(port)"
        case .aurp(let peerHost, let peerPort, _):
            return "aurp://\(peerHost):\(peerPort)"
        case .tashTalk(let device):
            return "tashtalk://\(device)"
        }
    }

    /// The name of this kind of transport in options and settings, such as `"ltoudp"`.
    public var typeName: String {
        switch self {
        case .tcp: "tcp"
        case .etherTalk: "ethertalk"
        case .ltoUDP: "ltoudp"
        case .aurp: "aurp"
        case .tashTalk: "tashtalk"
        }
    }

    /// Whether this transport supports NBP discovery
    public var supportsDiscovery: Bool {
        switch self {
        case .tcp:
            return false  // TCP has no NBP
        case .etherTalk, .ltoUDP, .aurp, .tashTalk:
            return true
        }
    }
}

/// Errors related to service factory operations
public enum ServiceFactoryError: LocalizedError, Sendable {
    /// Discovery not supported for this transport (e.g., TCP)
    case discoveryNotSupported

    /// Watch mode not supported for this mode (e.g., XPC)
    case watchNotSupported

    /// Transport creation failed
    case transportCreationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .discoveryNotSupported:
            return "Discovery is not supported for TCP transport (no NBP)"
        case .watchNotSupported:
            return "Watch mode is not supported in XPC mode"
        case .transportCreationFailed(let reason):
            return "Failed to create transport: \(reason)"
        }
    }
}
