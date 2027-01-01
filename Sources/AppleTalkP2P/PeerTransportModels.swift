// PeerTransportModels.swift
// AppleTalkP2P
//
// Cross-platform value types and transport protocol for P2P tunnels.

public import Foundation

// MARK: - Peer Transport Errors & Configuration

/// Reasons a connection to a peer cannot be made or used.
public enum PeerTransportError: Error, LocalizedError, Sendable {
    case closed
    case handshakeTimeout
    case natBlockedTurnRequired
    case stunFailed(String)
    case turnFailed(String)
    case invalidPacket

    public var errorDescription: String? {
        switch self {
        case .closed: return "Peer transport is closed."
        case .handshakeTimeout: return "Timed out establishing direct connection to the peer."
        case .natBlockedTurnRequired: return "Symmetric NAT detected — configure a TURN relay in Settings."
        case .stunFailed(let msg): return "STUN discovery failed: \(msg)"
        case .turnFailed(let msg): return "TURN relay failed: \(msg)"
        case .invalidPacket: return "Malformed packet from the peer."
        }
    }
}

/// Address and login of a TURN relay (RFC 8656).
public struct TURNServerConfig: Codable, Equatable, Sendable {
    public var host: String
    public var port: UInt16
    public var username: String
    public var password: String
    /// When true, never expose host or STUN reflexive candidates — relay all traffic through TURN.
    public var relayOnly: Bool

    public init(host: String = "", port: UInt16 = 3478, username: String = "", password: String = "", relayOnly: Bool = false) {
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.relayOnly = relayOnly
    }

    public var isConfigured: Bool {
        !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// What a connection to a peer uses. Relay Only without a server stays in force: then there is no
    /// connection, because a direct one would show the peer this computer's internet address.
    public var forConnections: TURNServerConfig? {
        isConfigured || relayOnly ? self : nil
    }

    /// The parts of a server address as people type or paste it.
    public struct Address: Equatable, Sendable {
        public var host: String
        public var port: UInt16?
        public var username: String?
        public var password: String?
    }

    /// Takes apart `host`, `host:port`, `[IPv6]:port` or a whole `turn:user:password@host:port` URL,
    /// whose user name and password are percent-encoded (RFC 7065, Section 3.1, which leaves the
    /// login out, and the form that libdatachannel reads).
    /// - Returns: `nil` if the text is none of these.
    public static func parseAddress(_ text: String) -> Address? {
        var rest = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if rest.lowercased().hasPrefix("turn:") { rest = rest.dropFirst(5) }
        // The transport of the URL (`?transport=udp`). Only UDP is used.
        if let query = rest.firstIndex(of: "?") { rest = rest[..<query] }

        var address = Address(host: "")
        if let at = rest.lastIndex(of: "@") {
            let login = rest[..<at].split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            address.username = login.first.flatMap { String($0).removingPercentEncoding }
            address.password = login.count > 1 ? String(login[1]).removingPercentEncoding : nil
            rest = rest[rest.index(after: at)...]
        }

        let portText: Substring?
        if rest.hasPrefix("["), let end = rest.firstIndex(of: "]") {
            address.host = String(rest[...end])
            let after = rest[rest.index(after: end)...]
            guard after.isEmpty || after.hasPrefix(":") else { return nil }
            portText = after.dropFirst()
        } else {
            let parts = rest.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count <= 2 else { return nil }
            address.host = parts.first.map(String.init) ?? ""
            portText = parts.count == 2 ? parts[1] : nil
            guard address.host.allSatisfy({ !$0.isWhitespace && !"/[]".contains($0) }) else { return nil }
        }
        if let portText, !portText.isEmpty {
            guard let port = UInt16(portText), port > 0 else { return nil }
            address.port = port
        }
        return address.host.isEmpty ? nil : address
    }

    /// Changes only what is given. An empty `server` removes the relay.
    public mutating func update(
        server: String? = nil, username: String? = nil, password: String? = nil, relayOnly: Bool? = nil
    ) throws {
        if let server {
            if server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                host = ""
            } else {
                guard let address = Self.parseAddress(server) else {
                    throw PeerTransportError.turnFailed("\"\(server)\" is not a server address, such as turn.example.com:3478.")
                }
                host = address.host
                port = address.port ?? 3478
                if let name = address.username { self.username = name }
                if let secret = address.password { self.password = secret }
            }
        }
        if let username { self.username = username }
        if let password { self.password = password }
        if let relayOnly { self.relayOnly = relayOnly }
    }
}

// MARK: - PeerChannelLink Protocol

/// An open connection to one peer with its `ddp`, `ctrl` and `admin` channels (`docs/P2P_PROTOCOL.md`).
public protocol PeerChannelLink: Sendable {
    var peerID: String { get }
    var isRelayed: Bool { get }
    func connectionState() async -> PeerConnectionState
    func sendDDP(_ payload: Data) async throws
    func sendControl(_ payload: Data) async throws
    func sendAdmin(_ payload: Data) async throws
    var incomingDDP: AsyncStream<Data> { get }
    var incomingControl: AsyncStream<Data> { get }
    var incomingAdmin: AsyncStream<Data> { get }
    func restartICE() async
    func close() async
}

public extension PeerChannelLink {
    func sendAdmin(_ payload: Data) async throws {
        _ = payload
        throw PeerTransportError.closed
    }

    var incomingAdmin: AsyncStream<Data> {
        AsyncStream { $0.finish() }
    }
}
