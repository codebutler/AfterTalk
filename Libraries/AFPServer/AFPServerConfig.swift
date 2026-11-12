// AFPServerConfig.swift
// AFPServer
//
// Configuration types for the AFP server.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AppleTalkCore

/// Configuration for an AFP server
public struct AFPServerConfig: Sendable {
    /// Server name (visible in Chooser)
    public var serverName: String

    /// Network interface for EtherTalk
    public var interface: String

    /// Local node address
    public var localNode: UInt8

    /// Network number
    public var network: UInt16

    /// Machine type string
    public var machineType: String

    /// Supported AFP versions
    public var supportedVersions: [String]

    /// Supported UAMs (User Authentication Methods)
    public var supportedUAMs: [String]

    /// Server flags
    public var serverFlags: UInt16

    /// Whether to allow guest access
    public var allowGuest: Bool

    public init(
        serverName: String,
        interface: String,
        localNode: UInt8,
        network: UInt16 = 0xFF00,
        machineType: String = "AfterTalk",
        supportedVersions: [String] = ["AFPVersion 2.1", "AFPVersion 2.0"],
        supportedUAMs: [String] = ["No User Authent"],
        serverFlags: UInt16 = 0x0001,
        allowGuest: Bool = true
    ) {
        self.serverName = serverName
        self.interface = interface
        self.localNode = localNode
        self.network = network
        self.machineType = machineType
        self.supportedVersions = supportedVersions
        self.supportedUAMs = supportedUAMs
        self.serverFlags = serverFlags
        self.allowGuest = allowGuest
    }
}

/// User configuration for AFP server
public struct AFPServerUser: Sendable, Hashable {
    public let username: String
    public let password: String

    public init(username: String, password: String) {
        self.username = username
        self.password = password
    }
}
