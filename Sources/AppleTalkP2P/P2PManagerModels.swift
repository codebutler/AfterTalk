// P2PManagerModels.swift
// AppleTalkP2P
//
// Configuration, notifications and snapshot of `P2PManager`, and the table that attributes AFP
// sessions to peers. Shared by the native and the browser build.

import AFPServer
public import AfterTalkChat
public import AppleTalkCore
import AppleTalkRouter
import Foundation
import Utilities

// MARK: - Configuration & Notifications

/// How this node presents itself to peers and connects to them.
public struct P2PNodeConfig: Equatable, Sendable {
    public var displayName: String
    public var zoneName: String
    public var note: String
    public var visibility: PeerVisibility
    public var privacyPolicy: RequestPrivacyPolicy
    public var relays: [String]
    public var turnServer: TURNServerConfig
    public var advertisedServices: [String]
    public var powDifficulty: Int
    /// Configuration for automatic safe `.softSeed` local AppleTalk LAN bridging when one or
    /// more Trusted Peers have `allowRouterBridge == true` (Issue #399).
    public var autoLANBridge: P2PAutoLANBridgeConfig
    /// Whether this node takes part in the chat Lobby (`docs/P2P_PROTOCOL.md` section 11). The browser
    /// can't yet.
    public var lobbyEnabled: Bool
    /// Whether people in the Lobby who are no trusted peers may write to this computer alone.
    public var lobbyMessagesFromAnyone: Bool

    /// The visibility that strangers get. Under `.codesAndInvitesOnly` it is `.unlisted`: a Directory
    /// card carries the peer ID, which is all that a peer code holds, so anyone who saw the card could
    /// ask as if they had the code. Without a card nobody can visit as a Public Guest either
    /// (`docs/P2P_PROTOCOL.md` §2.4).
    public var effectiveVisibility: PeerVisibility {
        privacyPolicy == .codesAndInvitesOnly ? .unlisted : visibility
    }

    public init(
        displayName: String = ComputerName.system,
        zoneName: String = "AfterTalk",
        note: String = "",
        visibility: PeerVisibility = .unlisted,
        privacyPolicy: RequestPrivacyPolicy = .directoryAndCodes,
        relays: [String] = TrysteroTopics.defaultRelays,
        turnServer: TURNServerConfig = TURNServerConfig(),
        advertisedServices: [String] = ["AppleShare"],
        powDifficulty: Int = 12,
        autoLANBridge: P2PAutoLANBridgeConfig = P2PAutoLANBridgeConfig(),
        lobbyEnabled: Bool = true,
        lobbyMessagesFromAnyone: Bool = true
    ) {
        self.displayName = displayName
        self.zoneName = zoneName
        self.note = note
        self.visibility = visibility
        self.privacyPolicy = privacyPolicy
        self.relays = TrysteroTopics.effectiveRelays(relays)
        self.turnServer = turnServer
        self.advertisedServices = advertisedServices
        self.powDifficulty = powDifficulty
        self.autoLANBridge = autoLANBridge
        self.lobbyEnabled = lobbyEnabled
        self.lobbyMessagesFromAnyone = lobbyMessagesFromAnyone
    }
}

/// Something about a peer that the person may want to know.
public enum P2PNotificationEvent: Equatable, Sendable {
    case incomingTrustRequest(PendingTrustRequest)
    case trustAutoApproved(TrustedPeerRecord)
    case trustAccepted(TrustedPeerRecord)
    case peerConnected(peerID: String, displayName: String, relayed: Bool)
    case peerDisconnected(peerID: String, displayName: String)
    case peerRevoked(peerID: String, displayName: String)
    /// A peer this side wants to reach is on another protocol version.
    case peerIncompatible(peerID: String, displayName: String, problem: P2PVersionProblem)
    case snapshotChanged
}

/// State of this node and its peers at one moment.
public struct P2PSnapshot: Equatable, Sendable {
    public let isRunning: Bool
    public let peerID: String
    public let peerCode: String
    public let fingerprint: String
    public let virtualNetwork: UInt16
    public let visibility: PeerVisibility
    public let connectedRelayCount: Int
    public let relayStatuses: [SignalingRelayStatus]
    public let trustedPeers: [TrustedPeerRecord]
    public let incomingRequests: [PendingTrustRequest]
    public var outgoingRequests: [PendingTrustRequest]
    public let blockedPeers: [BlockedPeerRecord]
    public let directoryPeers: [DirectoryPeerCard]
    public let connectionStates: [String: PeerConnectionState]
    public let activeAliases: [String: [NetworkRangeAlias]]
    public let activeGuestPeerIDs: [String]
    /// Per-peer monotonic RX+TX frame counters keyed by peer ID (populated from browser P2P
    /// bridge `rxFrames + txFrames` on WASI and P2P port counters when available natively).
    public let peerPacketCounts: [String: UInt64]
    /// Cumulative always-on low-latency DDP priority queue telemetry across P2P links.
    public let ddpPriorityStats: P2PGameModeQueueStats
    /// Live status of the automatic safe `.softSeed` local AppleTalk LAN bridge.
    public let autoLANBridgeStatus: P2PAutoLANBridgeStatus
    /// The chat Lobby that trusted peers share.
    public let lobby: LobbyService.Status

    public var pendingRequestCount: Int { incomingRequests.count }
    public var directoryCount: Int { directoryPeers.count }
    /// Total currently connected peers, counting both trusted peers and active public/browser guest peers.
    public var onlinePeerCount: Int {
        var connectedIDs = Set(trustedPeers.compactMap { peer in
            connectionStates[peer.peerID]?.isConnected == true ? peer.peerID : nil
        })
        for guestID in activeGuestPeerIDs {
            if connectionStates[guestID]?.isConnected ?? true {
                connectedIDs.insert(guestID)
            }
        }
        return connectedIDs.count
    }

    public init(
        isRunning: Bool = false,
        peerID: String = "",
        peerCode: String = "",
        fingerprint: String = "",
        virtualNetwork: UInt16 = 0,
        visibility: PeerVisibility = .unlisted,
        connectedRelayCount: Int = 0,
        relayStatuses: [SignalingRelayStatus] = [],
        trustedPeers: [TrustedPeerRecord] = [],
        incomingRequests: [PendingTrustRequest] = [],
        outgoingRequests: [PendingTrustRequest] = [],
        blockedPeers: [BlockedPeerRecord] = [],
        directoryPeers: [DirectoryPeerCard] = [],
        connectionStates: [String: PeerConnectionState] = [:],
        activeAliases: [String: [NetworkRangeAlias]] = [:],
        activeGuestPeerIDs: [String] = [],
        peerPacketCounts: [String: UInt64] = [:],
        ddpPriorityStats: P2PGameModeQueueStats = P2PGameModeQueueStats(),
        autoLANBridgeStatus: P2PAutoLANBridgeStatus = .standby,
        lobby: LobbyService.Status = LobbyService.Status()
    ) {
        self.lobby = lobby
        self.isRunning = isRunning
        self.peerID = peerID
        self.peerCode = peerCode
        self.fingerprint = fingerprint
        self.virtualNetwork = virtualNetwork
        self.visibility = visibility
        self.connectedRelayCount = connectedRelayCount
        self.relayStatuses = relayStatuses
        self.trustedPeers = trustedPeers
        self.incomingRequests = incomingRequests
        self.outgoingRequests = outgoingRequests
        self.blockedPeers = blockedPeers
        self.directoryPeers = directoryPeers
        self.connectionStates = connectionStates
        self.activeAliases = activeAliases
        self.activeGuestPeerIDs = activeGuestPeerIDs
        self.peerPacketCounts = peerPacketCounts
        self.ddpPriorityStats = ddpPriorityStats
        self.autoLANBridgeStatus = autoLANBridgeStatus
    }
}

// MARK: - Shared Peer Origin Resolution Table

/// Thread-safe synchronous map from the AppleTalk networks each peer owns on this host to its
/// verified ``AFPSessionOrigin``, so `AFPServerConfig.sessionOriginResolver` can resolve origins
/// synchronously inside `ASPGetStatus` and `FPLogin` on both native and WASI builds
/// (`docs/P2P_PROTOCOL.md` §7.3 Invariant 4).
///
/// The ranges are the collision-free local ones reported by `P2PAppleTalkService` and
/// `P2PRouterPort`. Both drop datagrams from any other source network, so an address outside
/// the table did not come from a peer.
final class PeerOriginTable: Sendable {
    /// The networks that one peer owns here.
    private struct Entry {
        var origin: AFPSessionOrigin?
        var serviceRanges: [AppleTalkNetworkRange] = []
        var portRanges: [AppleTalkNetworkRange] = []
        /// False once the peer's link has been torn down.
        var isLinked = true
        /// What the peer owned on its earlier links. Kept while a new link is made, because the peer may still be offline.
        var former: Former?

        func owns(_ network: UInt16) -> Bool {
            isLinked && (serviceRanges + portRanges).contains { $0.contains(network) }
        }
    }

    /// The networks that a peer owned on a link that has ended.
    private struct Former {
        var ranges: [AppleTalkNetworkRange]
        var origin: AFPSessionOrigin?
        var leftAt: ContinuousClock.Instant

        func owns(_ network: UInt16, now: ContinuousClock.Instant) -> Bool {
            now - leftAt < PeerOriginTable.departedRetention && ranges.contains { $0.contains(network) }
        }
    }

    /// How long a departed peer's networks stay attributed to it. An ASP session outlives the
    /// link by up to its two-minute tickle timeout (*Inside AppleTalk, 2nd Ed.*, Ch. 11), and
    /// must not turn into a local-LAN session in that time.
    private static let departedRetention = DepartedNetworks.retention

    private struct State {
        var entries: [String: Entry] = [:]
        /// The latest ASP `OpenSess` requests that each peer's link delivered, oldest first, by the address and
        /// transaction they name here.
        var openings: [String: [(opening: AFPSessionOpening, at: ContinuousClock.Instant)]] = [:]
        var acceptsGuests = false
    }

    private let state = Locked(State())
    /// Enough for a peer that opens as many sessions as the server gives it at once.
    private static let maxOpenings = 128
    /// A server answers an `OpenSess`, or gives up checking who sent it, long before this.
    private static let openingLifetime: Duration = .seconds(10)

    /// A datagram came in over the peer's link, already with the network numbers used here. An `OpenSess` is
    /// remembered, so that the file server can tell it from one that only carries the peer's network number.
    func noteArrival(of datagram: DDPDatagram, from peerID: String) {
        guard datagram.protocolType == DDPConstants.protocolATP, let header = ATPHeader(data: datagram.payload),
              header.control & ATPPacketBuilder.controlMask == ATPPacketBuilder.requestControl,
              header.userBytes >> 24 == 4 /* OpenSess, Inside AppleTalk, 2nd Ed., Ch. 11 Fig. 11-10 */ else { return }
        let opening = AFPSessionOpening(
            source: datagram.source, transactionID: header.transactionID, userBytes: header.userBytes
        )
        let now = ContinuousClock.now, key = peerID.lowercased()
        state.withLock { state in
            var recent = state.openings[key, default: []]
            // A request that the link repeats counts again: the server may have dropped the first session because its
            // reply could not be sent.
            recent.removeAll { $0.opening == opening || now - $0.at > Self.openingLifetime }
            recent.append((opening, now))
            if recent.count > Self.maxOpenings { recent.removeFirst() }
            state.openings[key] = recent
        }
    }

    /// Whether the link of the peer that owns the address delivered this `OpenSess`. Each one counts for one session,
    /// so a copy of it from elsewhere opens none.
    func takeDelivery(of opening: AFPSessionOpening) -> Bool {
        guard let peerID = resolve(opening.source).peerID?.lowercased() else { return false }
        let now = ContinuousClock.now
        return state.withLock { state in
            guard let index = state.openings[peerID]?.firstIndex(where: {
                $0.opening == opening && now - $0.at <= Self.openingLifetime
            }) else { return false }
            state.openings[peerID]?.remove(at: index)
            return true
        }
    }

    /// Whether strangers may use the Public shares of this node (`docs/P2P_PROTOCOL.md` §2.4). A link to a
    /// Public peer that this user visits makes that peer a guest here too, whatever this node's visibility is.
    var acceptsGuests: Bool {
        get { state.withLock { $0.acceptsGuests } }
        set { state.withLock { $0.acceptsGuests = newValue } }
    }

    func setOrigin(_ origin: AFPSessionOrigin, for peerID: String) {
        updateLive(peerID) { $0.origin = origin }
    }

    /// Ranges the standalone datagram service assigned to the peer.
    func setServiceRanges(_ ranges: [AppleTalkNetworkRange], for peerID: String) {
        updateLive(peerID, isRelease: ranges.isEmpty) { $0.serviceRanges = ranges }
    }

    /// Ranges the peer's router port assigned to it.
    func setPortRanges(_ ranges: [AppleTalkNetworkRange], for peerID: String) {
        updateLive(peerID, isRelease: ranges.isEmpty) { $0.portRanges = ranges }
    }

    /// `isRelease` marks the empty-range notice of a closing link, which must not erase what a
    /// departed peer owned.
    private func updateLive(_ peerID: String, isRelease: Bool = false, _ change: (inout Entry) -> Void) {
        let key = peerID.lowercased()
        state.withLock { state in
            var entry = state.entries[key] ?? Entry(isLinked: false)
            if !entry.isLinked {
                if isRelease { return }
                entry = Entry(former: entry.former)
            }
            change(&entry)
            state.entries[key] = entry
        }
    }

    func remove(peerID: String) {
        let now = ContinuousClock.now
        state.withLock { state in
            let key = peerID.lowercased()
            if var entry = state.entries[key], entry.isLinked {
                var ranges = entry.serviceRanges + entry.portRanges
                if let former = entry.former, now - former.leftAt < Self.departedRetention { ranges += former.ranges }
                entry.former = Former(
                    ranges: AppleTalkNetworkRange.merged(ranges), origin: entry.origin ?? entry.former?.origin, leftAt: now
                )
                entry.isLinked = false
                state.entries[key] = entry
            }
            state.entries = state.entries.filter { _, entry in
                entry.isLinked || entry.former.map { now - $0.leftAt < Self.departedRetention } == true
            }
            state.openings[peerID.lowercased()] = nil
        }
    }

    /// The peer to which a datagram for `address` goes now. Unlike in ``resolve(_:)``, a peer that left has
    /// no address, so a connection to it fails at once.
    func connectedPeer(at address: AppleTalkAddress) -> String? {
        let owners = state.withLock { $0.entries }.filter { $0.value.owns(address.network) }
        return owners.count == 1 ? owners.first?.key : nil
    }

    func resolve(_ address: AppleTalkAddress?) -> AFPSessionOrigin {
        guard let net = address?.network, net != 0 else { return .localLAN }
        let entries = state.withLock { $0.entries }
        var owners = entries.filter { $0.value.owns(net) }.map { ($0.key, $0.value.origin) }
        if owners.isEmpty {
            let now = ContinuousClock.now
            owners = entries.filter { $0.value.former?.owns(net, now: now) == true }
                .map { ($0.key, $0.value.origin ?? $0.value.former?.origin) }
        }
        guard let (peerID, origin) = owners.first else { return .localLAN }
        // A network that a peer owns while its session is still being set up, or that two peers
        // own (which remapping prevents), gets the least access rather than a guess.
        guard owners.count == 1, let origin else {
            return .p2pPublicGuest(peerID: peerID, displayName: "Guest")
        }
        return origin
    }
}

/// ASCII whitespace trimmer compatible with both full `Foundation` and `FoundationEssentials` on WASI.
func p2pTrimASCII(_ raw: String) -> String {
    var start = raw.startIndex
    var end = raw.endIndex
    while start < end && (raw[start] == " " || raw[start] == "\t" || raw[start] == "\n" || raw[start] == "\r") {
        start = raw.index(after: start)
    }
    while end > start {
        let prev = raw.index(before: end)
        if raw[prev] == " " || raw[prev] == "\t" || raw[prev] == "\n" || raw[prev] == "\r" {
            end = prev
        } else {
            break
        }
    }
    return String(raw[start..<end])
}
