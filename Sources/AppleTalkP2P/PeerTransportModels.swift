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
        case .handshakeTimeout: return "Timed out establishing direct P2P tunnel."
        case .natBlockedTurnRequired: return "Symmetric NAT detected — configure a TURN relay in Settings."
        case .stunFailed(let msg): return "STUN discovery failed: \(msg)"
        case .turnFailed(let msg): return "TURN relay failed: \(msg)"
        case .invalidPacket: return "Malformed P2P packet."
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
