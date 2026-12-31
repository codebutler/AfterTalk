// SignalingModels.swift
// AppleTalkP2P
//
// Cross-platform Trystero signaling constants and relay status models.

public import Foundation

// MARK: - Trystero Topic Defaults

/// Names under which peers find each other on the relays (`docs/P2P_PROTOCOL.md`).
public enum TrysteroTopics {
    public static let appID = "aftertalk.v1"
    public static let directoryTopicSeed = "aftertalk.directory.v2"

    /// Default redundant public Nostr relays matching Trystero's Nostr strategy.
    public static let defaultRelays: [String] = [
        "wss://relay.damus.io",
        "wss://nos.lol",
        "wss://relay.primal.net",
    ]

    /// The relays that a setting stands for: an empty list means the default ones.
    static func effectiveRelays(_ relays: [String]) -> [String] {
        relays.isEmpty ? defaultRelays : relays
    }

    /// Polite/impolite tie-breaker: lexicographically higher peerID initiates offers.
    public static func isInitiator(localPeerID: String, remotePeerID: String) -> Bool {
        localPeerID.lowercased() > remotePeerID.lowercased()
    }
}

// MARK: - Trust Inbox

/// Kinds of Trust Inbox messages, which are sealed to the recipient's keys.
public enum TrustInboxKind: String, Codable, Sendable {
    case trustRequest = "trust_request"
    case trustAccepted = "trust_accepted"
    case trustRevoked = "trust_revoked"
    case publicHello = "public_hello"
}

// MARK: - Relay Lifecycle Snapshot

/// Live connection state and counters for a single Nostr/Trystero signaling relay.
///
/// Tracks WebSocket transport lifecycle (`wss://` NIP-01 relay sessions per Trystero signaling
/// spec) so the GUI `P2P Activity` window and MCP `p2p_status` tool can inspect individual
/// relays rather than only an aggregate count.
public struct SignalingRelayStatus: Equatable, Sendable, Codable {
    /// Connection lifecycle state for a signaling relay endpoint.
    public enum State: String, Equatable, Sendable, Codable {
        case disconnected
        case connecting
        case connected
        case failed

        /// Human-readable status label for Classic Mac OS Platinum tables.
        public var displayLabel: String {
            switch self {
            case .disconnected: return "Disconnected"
            case .connecting: return "Connecting..."
            case .connected: return "Connected"
            case .failed: return "Error"
            }
        }
    }

    /// WebSocket relay URL (for example, `wss://relay.damus.io`).
    public let url: String
    /// Current connection state of this relay.
    public let state: State
    /// Last transport or handshake error, if any.
    public let lastError: String?
    /// Timestamp when this relay most recently completed WebSocket upgrade.
    public let lastConnectedAt: Date?
    /// Count of NIP-01 `EVENT` frames received from this relay during the current run.
    public let eventsReceived: Int
    /// Count of signed NIP-01 `EVENT` frames published to this relay during the current run.
    public let eventsPublished: Int

    public init(
        url: String,
        state: State,
        lastError: String? = nil,
        lastConnectedAt: Date? = nil,
        eventsReceived: Int = 0,
        eventsPublished: Int = 0
    ) {
        self.url = url
        self.state = state
        self.lastError = lastError
        self.lastConnectedAt = lastConnectedAt
        self.eventsReceived = eventsReceived
        self.eventsPublished = eventsPublished
    }
}
