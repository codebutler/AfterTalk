// NetworkTransport.swift
// Shared
//
// Unified transport enum for all network transports (TCP, EtherTalk, UDP tunnel)
// Used by CLI, helper daemon, and XPC protocol

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// Network transport types for AFP connections
public enum NetworkTransport: Sendable, Equatable, Hashable, Codable, CustomStringConvertible {
    /// AFP over TCP/DSI (port 548 default)
    case tcp(host: String, port: UInt16)

    /// AFP over AppleTalk/ASP via EtherTalk (raw Ethernet frames)
    case etherTalk(interface: String)

    /// AFP over AppleTalk/ASP via UDP tunnel (for AfterTalkUDP-Hybrid driver)
    case udp(bindAddress: String, port: UInt16)

    /// Human-readable description
    public var description: String {
        switch self {
        case .tcp(let host, let port):
            return "tcp://\(host):\(port)"
        case .etherTalk(let interface):
            return "ethertalk://\(interface)"
        case .udp(let bindAddress, let port):
            return "udp://\(bindAddress):\(port)"
        }
    }

    /// Whether this transport supports NBP discovery
    public var supportsDiscovery: Bool {
        switch self {
        case .tcp:
            return false  // TCP has no NBP
        case .etherTalk, .udp:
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
