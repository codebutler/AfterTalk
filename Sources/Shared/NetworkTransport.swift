// NetworkTransport.swift
// Shared
//
// How to reach a file server: TCP, or an AppleTalk network.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import AppleTalkCore

/// The network that leads to an AFP server.
public enum NetworkTransport: Sendable, Hashable, CustomStringConvertible {
    /// AFP over TCP/DSI.
    case tcp(host: String, port: UInt16)
    /// AFP over ASP, on any kind of AppleTalk network.
    case appleTalk(any AppleTalkLink)

    /// The name of TCP in options and settings, beside ``AppleTalkLinks/typeNames``.
    public static let tcpTypeName = "tcp"

    /// What a person can choose as the transport.
    public static let typeNames = [tcpTypeName] + AppleTalkLinks.typeNames

    /// The AppleTalk network. `nil` for TCP.
    public var link: (any AppleTalkLink)? {
        switch self {
        case .tcp: nil
        case .appleTalk(let link): link
        }
    }

    /// The interface name that services, settings and logs use for this transport, such as `"en0"`
    /// or `"ltoudp://239.192.76.84:1954"`. `nil` for TCP.
    public var appleTalkInterface: String? { link?.interface }

    /// The name of this kind of transport in options and settings, such as `"ltoudp"`.
    public var typeName: String { link?.typeName ?? Self.tcpTypeName }

    public var description: String {
        switch self {
        case .tcp(let host, let port): "tcp://\(host):\(port)"
        case .appleTalk(let link):
            link.interface.contains("://") ? link.interface : "\(link.typeName)://\(link.interface)"
        }
    }

    public static func == (left: NetworkTransport, right: NetworkTransport) -> Bool {
        switch (left, right) {
        case (.tcp(let host, let port), .tcp(let otherHost, let otherPort)): host == otherHost && port == otherPort
        case (.appleTalk(let link), .appleTalk(let other)): AnyHashable(link) == AnyHashable(other)
        case (.tcp, .appleTalk), (.appleTalk, .tcp): false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .tcp(let host, let port):
            hasher.combine(host)
            hasher.combine(port)
        case .appleTalk(let link):
            hasher.combine(AnyHashable(link))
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
