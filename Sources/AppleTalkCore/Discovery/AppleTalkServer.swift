// AppleTalkServer.swift
// AppleTalkCore
//
// Data types for AppleTalk server discovery

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Represents a discovered AppleTalk AFP server
public struct AppleTalkServer: Sendable {
    public let object: String
    public let type: String
    public let zone: String
    public let address: String?
    public let tcpAddresses: [String]
    public let interface: String?

    public init(object: String, type: String, zone: String, address: String?, tcpAddresses: [String] = [], interface: String? = nil) {
        self.object = object
        self.type = type
        self.zone = zone
        self.address = address
        self.tcpAddresses = tcpAddresses
        self.interface = interface
    }

    public var displayName: String {
        let nbpName = [object, type, zone].joined(separator: ":")

        var result = nbpName

        // AppleTalk address (DDP)
        if let address {
            result += " \(address)"
        }

        // TCP/IP addresses
        if !tcpAddresses.isEmpty {
            result += " " + tcpAddresses.joined(separator: " ")
        }

        // Network interface
        if let interface {
            result += " (\(interface))"
        }

        return result
    }
}

/// Errors from AppleTalk discovery
public enum AppleTalkDiscoveryError: LocalizedError, Sendable {
    case notAvailable(String)

    public var errorDescription: String? {
        switch self {
        case .notAvailable(let message):
            return message
        }
    }
}
