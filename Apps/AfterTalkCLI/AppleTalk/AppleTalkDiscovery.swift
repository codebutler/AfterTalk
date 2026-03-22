// AppleTalkDiscovery.swift
// AfterTalkCLI
//
// Data types for AppleTalk server discovery

import Foundation

/// Represents a discovered AppleTalk AFP server
struct AppleTalkServer {
    let object: String
    let type: String
    let zone: String
    let address: String?
    let tcpAddresses: [String]
    let interface: String?

    init(object: String, type: String, zone: String, address: String?, tcpAddresses: [String] = [], interface: String? = nil) {
        self.object = object
        self.type = type
        self.zone = zone
        self.address = address
        self.tcpAddresses = tcpAddresses
        self.interface = interface
    }

    var displayName: String {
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
enum AppleTalkDiscoveryError: LocalizedError {
    case notAvailable(String)

    var errorDescription: String? {
        switch self {
        case .notAvailable(let message):
            return message
        }
    }
}
