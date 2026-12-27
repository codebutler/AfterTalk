// DiscoveredServer.swift
// AppleTalkCore
//
// Types for representing discovered AppleTalk servers.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Represents a discovered AppleTalk server
public struct DiscoveredServer: Sendable, Identifiable, Hashable {
    public let id: UUID
    public let object: String
    public let type: String
    public let zone: String
    public let address: AppleTalkAddress?
    public let tcpAddresses: [String]

    public init(
        id: UUID = UUID(),
        object: String,
        type: String,
        zone: String,
        address: AppleTalkAddress? = nil,
        tcpAddresses: [String] = []
    ) {
        self.id = id
        self.object = object
        self.type = type
        self.zone = zone
        self.address = address
        self.tcpAddresses = tcpAddresses
    }

    /// Display name in NBP format: object:type@zone
    public var nbpName: String {
        "\(object):\(type)@\(zone)"
    }

    /// Full display string including addresses
    public var displayName: String {
        var result = nbpName

        if let addr = address {
            result += " (\(addr))"
        }

        if !tcpAddresses.isEmpty {
            result += " " + tcpAddresses.joined(separator: " ")
        }

        return result
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(object)
        hasher.combine(type)
        hasher.combine(zone)
    }

    public static func == (lhs: DiscoveredServer, rhs: DiscoveredServer) -> Bool {
        lhs.object == rhs.object && lhs.type == rhs.type && lhs.zone == rhs.zone
    }
}

/// Errors from AppleTalk discovery
public enum DiscoveryError: Error, LocalizedError {
    case notAvailable(String)
    case timeout
    case interfaceNotFound(String)
    case networkError(any Error)

    public var errorDescription: String? {
        switch self {
        case .notAvailable(let message):
            return message
        case .timeout:
            return "Discovery timed out"
        case .interfaceNotFound(let name):
            return "Network interface not found: \(name)"
        case .networkError(let error):
            #if os(WASI) // FoundationEssentials has no localizedDescription
            return "Network error: \(error)"
            #else
            return "Network error: \(error.localizedDescription)"
            #endif
        }
    }
}
