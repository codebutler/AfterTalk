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
import Utilities

/// Configuration for an AFP server
public struct AFPServerConfig: Sendable {
    /// Server name (visible in Chooser)
    public var serverName: String

    /// Network interface for EtherTalk / LToUDP
    public var interface: String

    /// Local node address
    public var localNode: UInt8

    /// Network number
    public var network: UInt16

    /// Whether to serve over AppleTalk (EtherTalk / LToUDP / injected IO)
    public var enableAppleTalk: Bool

    /// Whether to serve over AFP-over-TCP (DSI, default port 548)
    public var enableTCP: Bool

    /// Bind host for TCP/DSI listener (default `"0.0.0.0"`)
    public var tcpHost: String

    /// TCP/DSI listening port (default `548`; `0` picks an ephemeral port)
    public var tcpPort: UInt16

    /// Explicit IPv4 addresses to advertise in FPGetSrvrInfo (empty = auto-detect local IPv4s)
    public var advertisedTCPAddresses: [String]

    /// Publish `_afpovertcp._tcp` via Bonjour on macOS when `enableTCP` is true
    public var enableBonjour: Bool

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

    /// Registered users ("Cleartxt Passwrd", "Randnum Exchange" and
    /// "2-Way Randnum exchange" are offered when there are any).
    public var users: [AFPServerUser]

    /// ASP session maintenance (tickles, the session timeout).
    public var sessionTiming: ASPServerTiming

    /// Per-volume access, by volume ID. A volume not listed: guests
    /// allowed, read/write as the volume says, no volume password.
    public var volumeAccess: [UInt16: AFPVolumeAccess] = [:]

    public func access(for volumeID: UInt16) -> AFPVolumeAccess {
        volumeAccess[volumeID] ?? AFPVolumeAccess()
    }

    public init(
        serverName: String,
        interface: String = "",
        localNode: UInt8 = 1,
        network: UInt16 = 0xFF00,
        enableAppleTalk: Bool = true,
        enableTCP: Bool = false,
        tcpHost: String = "0.0.0.0",
        tcpPort: UInt16 = 548,
        advertisedTCPAddresses: [String] = [],
        enableBonjour: Bool = true,
        machineType: String = "AfterTalk",
        supportedVersions: [String] = ["AFPVersion 2.1", "AFPVersion 2.0"],
        supportedUAMs: [String] = ["No User Authent"],
        serverFlags: UInt16 = AFPServerFlags.supportsCopyFile | AFPServerFlags.supportsServerMessages,
        allowGuest: Bool = true,
        users: [AFPServerUser] = [],
        sessionTiming: ASPServerTiming = .standard
    ) {
        self.serverName = serverName
        self.interface = interface
        self.localNode = localNode
        self.network = network
        self.enableAppleTalk = enableAppleTalk
        self.enableTCP = enableTCP
        self.tcpHost = tcpHost
        self.tcpPort = tcpPort
        self.advertisedTCPAddresses = advertisedTCPAddresses
        self.enableBonjour = enableBonjour
        self.machineType = machineType
        self.supportedVersions = supportedVersions
        self.supportedUAMs = supportedUAMs
        self.serverFlags = serverFlags
        self.allowGuest = allowGuest
        self.users = users
        self.sessionTiming = sessionTiming
    }

    /// The UAMs the server answers to and advertises: of `supportedUAMs`,
    /// the ones it implements and can use (guest only when allowed, the
    /// password UAMs only when there are users).
    public var advertisedUAMs: [String] {
        supportedUAMs.filter { uam in
            switch AFPServerUAM(name: uam) {
            case .guest: allowGuest
            case .cleartext, .randnum, .twoWayRandnum: !users.isEmpty
            case nil: false
            }
        }
    }
}

/// Who may open a volume, and how.
public struct AFPVolumeAccess: Sendable, Equatable {
    /// Guests may open the volume.
    public var guestAllowed: Bool
    /// Guests may open it, but not change it.
    public var guestReadOnly: Bool
    /// The volume password (FPOpenVol; at most 8 bytes, compared exactly).
    public var password: [UInt8]?

    public init(guestAllowed: Bool = true, guestReadOnly: Bool = false, password: [UInt8]? = nil) {
        self.guestAllowed = guestAllowed
        self.guestReadOnly = guestReadOnly
        self.password = password.map { Array($0.prefix(8)) }
    }
}

/// GetSrvrInfo Flags word bits (AFP 2.1 / 2.2).
public enum AFPServerFlags {
    public static let supportsCopyFile: UInt16 = 1 << 0
    public static let supportsChangePassword: UInt16 = 1 << 1
    public static let dontAllowSavePassword: UInt16 = 1 << 2
    public static let supportsServerMessages: UInt16 = 1 << 3
    public static let supportsServerSignature: UInt16 = 1 << 4
    public static let supportsTCP: UInt16 = 1 << 5
}

/// The user authentication methods this server implements.
public enum AFPServerUAM: String, CaseIterable, Sendable {
    case guest = "No User Authent"
    case cleartext = "Cleartxt Passwrd"
    case randnum = "Randnum Exchange"
    case twoWayRandnum = "2-Way Randnum exchange"

    /// UAM names compare case-insensitively (Inside AppleTalk 13-28).
    public init?(name: String) {
        guard let match = Self.allCases.first(where: { $0.rawValue.lowercased() == name.lowercased() }) else { return nil }
        self = match
    }

    /// Every UAM, in the order a server lists them.
    public static let allNames = allCases.map(\.rawValue)
}

/// A registered user. The password is the bytes the client's UAM sends
/// (at most 8; AFP compares user names case-insensitively, passwords
/// exactly). Never logged.
public struct AFPServerUser: Sendable, Hashable, CustomStringConvertible {
    public let username: String
    public let passwordBytes: [UInt8]

    /// A password given as text is its MacRoman bytes.
    public init(username: String, password: String) {
        self.username = username
        self.passwordBytes = Array(MacRomanCodec.encode(password) ?? Data(password.utf8))
    }

    public init(username: String, passwordBytes: [UInt8]) {
        self.username = username
        self.passwordBytes = passwordBytes
    }

    public var password: String { MacRomanCodec.decode(Data(passwordBytes)) ?? "" }

    /// The user name only: a password never reaches a log line.
    public var description: String { "AFPServerUser(\(username))" }
}
