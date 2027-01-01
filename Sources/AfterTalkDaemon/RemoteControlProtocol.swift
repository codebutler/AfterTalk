// RemoteControlProtocol.swift
// AfterTalkDaemon
//
// Two-plane wire protocol carried over the ordered/reliable `"admin"` WebRTC
// DataChannel (and optional air-gapped LAN HTTPS/WSS `/ws` fallback):
//
//   Plane 1 (discriminator 0x01): RFC 8949 CBOR control & supervision plane
//     `[0x01][CBOR-encoded RemoteControlEnvelope]`
//
//   Plane 2 (discriminator 0x02): Multiplexed binary tunnel plane
//     `[0x02][u32 BE channelID][u8 opcode][payload]`
//     Used by MCP JSON-RPC tunneling, bidirectional chunked file transfers,
//     and full Classic Mac protocol tunnels (AFP, DDP, Timbuktu, EPPC, ANA,
//     Packet Monitor).

public import Foundation

// MARK: - Admin Channel Wire Discriminators

/// Top-level frame discriminator on the `"admin"` WebRTC DataChannel and `/ws`.
public enum AdminWireFrameKind: UInt8, Sendable, Equatable {
    /// RFC 8949 CBOR control-plane envelope (``RemoteControlEnvelope``).
    case cborControl = 0x01
    /// Multiplexed binary tunnel frame (`[u32 BE channelID][u8 opcode][payload]`).
    case binaryTunnel = 0x02
}

/// Top-level framing helper multiplexing CBOR control messages and binary tunnel
/// frames over a single ordered, reliable `"admin"` WebRTC DataChannel or WebSocket.
public enum AdminWireFraming {
    /// Current remote control protocol version negotiated in ``DaemonRequest/hello``.
    public static let protocolVersion: Int = 1

    /// Largest control frame that the daemon takes from a client. Requests are small; files and other
    /// bulk data go through tunnels.
    public static let maximumRequestByteCount = 1024 * 1024

    /// Wraps a ``RemoteControlEnvelope`` in a `0x01`-prefixed deterministic CBOR frame.
    public static func encodeControl(_ envelope: RemoteControlEnvelope) throws -> Data {
        let cbor = try CBORCodableEncoder().encode(envelope)
        var frame = Data(capacity: 1 + cbor.count)
        frame.append(AdminWireFrameKind.cborControl.rawValue)
        frame.append(cbor)
        return frame
    }

    /// Decodes a `0x01`-prefixed CBOR frame into a ``RemoteControlEnvelope``.
    public static func decodeControl(_ frame: Data) throws -> RemoteControlEnvelope {
        guard let first = frame.first else {
            throw CBORError.unexpectedEndOfInput
        }
        guard first == AdminWireFrameKind.cborControl.rawValue else {
            let hex = (first < 0x10 ? "0" : "") + String(first, radix: 16)
            throw DaemonError.invalidArgument("Expected CBOR control frame (0x01), got 0x\(hex).")
        }
        return try CBORCodableDecoder().decode(RemoteControlEnvelope.self, from: frame.dropFirst())
    }

    /// Returns the frame discriminator kind without parsing the payload.
    public static func peekKind(_ frame: Data) -> AdminWireFrameKind? {
        guard let first = frame.first else { return nil }
        return AdminWireFrameKind(rawValue: first)
    }
}

// MARK: - Remote Host Directory Browsing Models

/// Single entry inside a remote daemon host directory listing returned by
/// ``DaemonRequest/browseHostPath(path:)`` for the Platinum `Choose Folder on <Host>` modal.
public struct RemoteHostDirectoryEntry: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String { fullPath }
    public var name: String
    public var fullPath: String
    public var isDirectory: Bool
    public var sizeBytes: UInt64
    public var modifiedAt: Date?
    public var isReadable: Bool
    public var isWritable: Bool

    enum CodingKeys: String, CodingKey {
        case name
        case fullPath = "full_path"
        case isDirectory = "is_directory"
        case sizeBytes = "size_bytes"
        case modifiedAt = "modified_at"
        case isReadable = "is_readable"
        case isWritable = "is_writable"
    }

    public init(
        name: String,
        fullPath: String,
        isDirectory: Bool,
        sizeBytes: UInt64 = 0,
        modifiedAt: Date? = nil,
        isReadable: Bool = true,
        isWritable: Bool = true
    ) {
        self.name = name
        self.fullPath = fullPath
        self.isDirectory = isDirectory
        self.sizeBytes = sizeBytes
        self.modifiedAt = modifiedAt
        self.isReadable = isReadable
        self.isWritable = isWritable
    }
}

/// Directory listing returned by ``DaemonRequest/browseHostPath(path:)``.
public struct RemoteHostDirectoryListing: Codable, Equatable, Sendable {
    public var path: String
    public var parentPath: String?
    public var allowedRoots: [String]
    public var entries: [RemoteHostDirectoryEntry]
    /// Items of the folder that are not in `entries` because the reply would have become too large.
    public var omittedEntries: Int

    enum CodingKeys: String, CodingKey {
        case path
        case parentPath = "parent_path"
        case allowedRoots = "allowed_roots"
        case entries
        case omittedEntries = "omitted_entries"
    }

    public init(
        path: String,
        parentPath: String? = nil,
        allowedRoots: [String] = [],
        entries: [RemoteHostDirectoryEntry] = [],
        omittedEntries: Int = 0
    ) {
        self.path = path
        self.parentPath = parentPath
        self.allowedRoots = allowedRoots
        self.entries = entries
        self.omittedEntries = omittedEntries
    }
}

/// Response returned when generating a new single-use `aftadmin1...` pairing key.
public struct AdminInviteCreated: Codable, Equatable, Sendable {
    public var inviteID: String
    public var adminKey: String
    public var adminURI: String
    public var role: AdminRole
    public var label: String
    public var expiresAt: Date

    enum CodingKeys: String, CodingKey {
        case inviteID = "invite_id"
        case adminKey = "admin_key"
        case adminURI = "admin_uri"
        case role
        case label
        case expiresAt = "expires_at"
    }

    public init(
        inviteID: String,
        adminKey: String,
        adminURI: String,
        role: AdminRole,
        label: String,
        expiresAt: Date
    ) {
        self.inviteID = inviteID
        self.adminKey = adminKey
        self.adminURI = adminURI
        self.role = role
        self.label = label
        self.expiresAt = expiresAt
    }
}

// MARK: - Typed Control-Plane RPC Envelopes

/// Top-level CBOR control-plane message exchanged on the `"admin"` DataChannel.
public enum RemoteControlEnvelope: Codable, Equatable, Sendable {
    case request(id: UInt64, request: DaemonRequest)
    case response(id: UInt64, response: DaemonResponse)
    case event(DaemonEvent)
}

/// Client-to-daemon typed CBOR RPC request.
public enum DaemonRequest: Codable, Equatable, Sendable {
    case hello(clientName: String, clientPeerID: String, protocolVersion: Int)
    case getStatus
    case getCapabilities
    case getConfig
    case listServices(kind: String?)
    case startService(kind: String, config: [String: DaemonValue], serviceID: String?)
    /// Starts a service of `daemon.json` with the settings stored there.
    case startConfiguredService(serviceID: String)
    case stopService(serviceID: String, graceSeconds: Int?, message: String?)
    case restartService(serviceID: String)
    case serviceStatus(serviceID: String)
    case serviceAction(serviceID: String, action: String, params: [String: DaemonValue])
    case browseHostPath(path: String?)
    case listAuthorizedAdmins
    case createAdminInvite(role: AdminRole, label: String, ttlSeconds: Int)
    case revokeAuthorizedAdmin(peerID: String)
    case updateRemoteManagementConfig(
        allowP2P: Bool?,
        allowMCPTunneling: Bool?,
        lanFallbackEnabled: Bool?,
        lanPort: UInt16?,
        allowedBrowseRoots: [String]?
    )
    case ping(nonce: UInt64)

    /// Returns `true` if this request mutates daemon state and therefore requires `.admin` role.
    public var requiresAdminRole: Bool {
        switch self {
        case .hello, .getStatus, .getCapabilities, .getConfig, .listServices,
             .serviceStatus, .browseHostPath, .listAuthorizedAdmins, .ping:
            return false
        case .startService, .startConfiguredService, .stopService, .restartService, .serviceAction,
             .createAdminInvite, .revokeAuthorizedAdmin, .updateRemoteManagementConfig:
            return true
        }
    }
}

/// Daemon-to-client typed CBOR RPC response.
public enum DaemonResponse: Codable, Equatable, Sendable {
    case helloAck(
        hostName: String,
        hostID: String,
        role: AdminRole,
        protocolVersion: Int,
        capabilities: DaemonHostCapabilities
    )
    case status(DaemonRuntimeStatus)
    case capabilities(DaemonHostCapabilities)
    case config(DaemonConfig)
    case services([DaemonServiceSummary])
    case value(DaemonValue)
    case hostDirectory(RemoteHostDirectoryListing)
    case authorizedAdmins([AuthorizedAdminKey])
    case adminInvite(AdminInviteCreated)
    case pong(nonce: UInt64, serverTime: Date)
    case ok
    case error(code: String, message: String)
}

/// Unsolicited daemon-to-client push notification over the `"admin"` DataChannel.
/// Zero packets are emitted when the daemon is idle.
public enum DaemonEvent: Codable, Equatable, Sendable {
    case statusChanged(DaemonRuntimeStatus)
    case serviceChanged(serviceID: String, summary: DaemonServiceSummary?)
    case adminKeysChanged([AuthorizedAdminKey])
    case notice(String)
}
