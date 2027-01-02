// StandaloneMCPBackend+P2P.swift
// AfterTalkMCP
//
// Serverless P2P Trusted Peers (`p2p_status`, `p2p_configure`, `p2p_peer`)
// backed by `AppleTalkP2P.P2PManager`.

#if !os(WASI)
import Foundation
public import MCP
import AFPServer
import AfterTalkDaemon
public import AppleTalkP2P
import Utilities

extension StandaloneMCPBackend {

    // MARK: - P2P Trusted Peers (`p2p_*`)

    /// The node of the daemon's `p2p` service if that runs or that of the desktop app, otherwise this backend's own.
    func ensureP2PManager() async throws -> P2PManager {
        if let running = await daemonSupervisor.peerManager { return running }
        if let ofApp = await appPeerManager?() { return ofApp }
        if let existing = p2pManager { return existing }
        let identity = try NodeIdentity.loadOrCreate()
        let store = TrustStore()
        let mgr = P2PManager(identity: identity, trustStore: store)
        p2pManager = mgr
        return mgr
    }

    public func p2pStatus(includeDirectory: Bool, query: String?, accessFilter: String?) async throws -> Value {
        let mgr = try await ensureP2PManager()
        let cfg = await mgr.currentConfig()
        let snap = await mgr.snapshot()
        return Self.encodeP2PSnapshot(
            snap,
            config: cfg,
            includeDirectory: includeDirectory,
            query: query,
            accessFilter: accessFilter
        )
    }

    /// Shared P2P snapshot encoder reused by both `StandaloneMCPBackend` and `GUIMCPBackend`.
    public nonisolated static func encodeP2PSnapshot(
        _ snap: P2PSnapshot,
        config cfg: P2PNodeConfig,
        includeDirectory: Bool,
        query: String?,
        accessFilter: String?
    ) -> Value {
        var obj: [String: Value] = [
            "is_running": .bool(snap.isRunning),
            "peer_code": .string(snap.peerCode),
            "fingerprint": .string(snap.fingerprint),
            "display_name": .string(cfg.displayName),
            "zone_name": .string(cfg.zoneName),
            "visibility": .string(snap.visibility.rawValue),
            "privacy_policy": .string(cfg.privacyPolicy.rawValue),
            "auto_lan_bridge": encodeBridge(snap.autoLANBridgeStatus, config: cfg.autoLANBridge),
            "ddp_priority_queue": encodeQueue(snap.ddpPriorityStats),
            "connected_relays": .int(snap.connectedRelayCount),
            "lobby": DaemonServiceSnapshots.encodeLobby(snap.lobby, peers: snap.trustedPeers).toMCPValue(),
            "relays": .array(snap.relayStatuses.map(encodeRelay)),
            "trusted_peers": .array(snap.trustedPeers.map { p in
                let connState = snap.connectionStates[p.peerID].map { "\($0)" } ?? "offline"
                return .object([
                    "version_problem": versionProblemValue(snap.connectionStates[p.peerID]),
                    "peer_id": .string(p.peerID),
                    "fingerprint": .string(p.fingerprint),
                    "display_name": .string(p.displayName),
                    "zone_name": .string(p.zoneName),
                    "state": .string(connState),
                    "apple_share": .bool(p.permissions.allowAppleShare),
                    "printing": .bool(p.permissions.allowPrinting),
                    "bridge_local_macs": .bool(p.permissions.allowRouterBridge),
                ])
            }),
            "incoming_requests": .array(snap.incomingRequests.map { r in
                .object([
                    "peer_id": .string(r.peerID),
                    "fingerprint": .string(r.fingerprint),
                    "display_name": .string(r.displayName),
                    "zone_name": .string(r.zoneName),
                    "note": .string(r.note),
                ])
            }),
            "outgoing_requests": .array(snap.outgoingRequests.map { r in
                .object([
                    "peer_id": .string(r.peerID),
                    "display_name": .string(r.displayName),
                    "sent": .bool(!r.isWaitingToBeSent),
                    "version_problem": versionProblemValue(snap.connectionStates[r.peerID]),
                ])
            }),
            "blocked_peers": .array(snap.blockedPeers.map { b in
                .object([
                    "peer_id": .string(b.peerID),
                    "fingerprint": .string(b.fingerprint),
                    "display_name": .string(b.displayName),
                ])
            }),
        ]
        if includeDirectory {
            obj["directory"] = encodeDirectory(snap, query: query, accessFilter: accessFilter)
        }
        return .object(obj)
    }

    private nonisolated static func encodeBridge(
        _ status: P2PAutoLANBridgeStatus, config: P2PAutoLANBridgeConfig
    ) -> Value {
        var fields: [String: Value] = [
            "enabled": .bool(config.enabled),
            "state": .string(status.state.rawValue),
            "bridged_interfaces": .array(status.bridgedInterfaces.map { .string($0) }),
            "configured_interfaces": .array(config.interfaces.map { .string($0) }),
            "joined_existing_router": .bool(status.joinedExistingRouter),
            "summary": .string(status.summaryText),
        ]
        if let detail = status.detail {
            fields["detail"] = .string(detail)
        }
        return .object(fields)
    }

    private nonisolated static func encodeQueue(_ stats: P2PGameModeQueueStats) -> Value {
        .object([
            "always_on": .bool(true),
            "realtime_dispatched": .int(Int(stats.realtimeDispatched)),
            "interactive_dispatched": .int(Int(stats.interactiveDispatched)),
            "background_dispatched": .int(Int(stats.backgroundDispatched)),
            "background_anti_starvation_dispatched": .int(Int(stats.backgroundAntiStarvationDispatched)),
            "dropped_background": .int(Int(stats.droppedBackground)),
        ])
    }

    private nonisolated static func encodeRelay(_ r: SignalingRelayStatus) -> Value {
        var relayObj: [String: Value] = [
            "url": .string(r.url),
            "state": .string(r.state.rawValue),
            "events_received": .int(r.eventsReceived),
            "events_published": .int(r.eventsPublished),
        ]
        if let err = r.lastError {
            relayObj["error"] = .string(err)
        }
        return .object(relayObj)
    }

    /// The peers in the directory that fit what the caller is looking for.
    private nonisolated static func encodeDirectory(_ snap: P2PSnapshot, query: String?, accessFilter: String?) -> Value {
        let q = query?.lowercased() ?? ""
        let filter = accessFilter?.lowercased() ?? "all"
        let cards = snap.directoryPeers.filter { c in
            let matchesQ = q.isEmpty || c.displayName.lowercased().contains(q) || c.zoneName.lowercased().contains(q) || c.fingerprint.lowercased().contains(q)
            let matchesAccess = filter == "all" || (filter == "public" && c.isPublicOpen) || (filter == "approval" && !c.isPublicOpen)
            return matchesQ && matchesAccess
        }
        return .array(cards.map { c in
            .object([
                "peer_id": .string(c.peerID),
                "fingerprint": .string(c.fingerprint),
                "display_name": .string(c.displayName),
                "zone_name": .string(c.zoneName),
                "note": .string(c.note),
                "is_public": .bool(c.isPublicOpen),
                "version_problem": versionProblemValue(c.versionProblem.map { .incompatible($0) } ?? snap.connectionStates[c.peerID]),
            ])
        })
    }

    public func p2pConfigure(params: [String: Value]) async throws -> Value {
        let mgr = try await ensureP2PManager()
        var enabled = params["enabled"]?.boolValue
        if await daemonSupervisor.peerManager != nil {
            guard enabled != false else {
                throw AfterTalkMCPError.invalidArgument("Peer Sharing runs as the service 'p2p'. Use service_stop to turn it off.")
            }
            enabled = nil
        }
        // First, so that a request with a wrong value changes nothing.
        let visibility = try PeerVisibility.setting(params["visibility"]?.stringValue, named: "visibility")
        let privacyPolicy = try RequestPrivacyPolicy.setting(params["privacy_policy"]?.stringValue, named: "privacy_policy")
        var newTURNServer = await mgr.currentConfig().turnServer
        try newTURNServer.update(
            server: params["turn_server"]?.stringValue,
            username: params["turn_username"]?.stringValue,
            password: params["turn_password"]?.stringValue,
            relayOnly: params["relay_only"]?.boolValue
        )
        let turnServer = newTURNServer
        if let enabled { p2pDesiredEnabled = enabled }
        if enabled == false && p2pStarted {
            p2pStarted = false
            await mgr.stop()
        }
        // Before the start, so that it uses the new settings.
        await mgr.updateConfig(announce: visibility != nil) { cfg in
            if let visibility { cfg.visibility = visibility }
            if let zone = params["zone"]?.stringValue { cfg.zoneName = zone }
            if let note = params["note"]?.stringValue { cfg.note = note }
            if let relays = params["relays"]?.arrayValue?.compactMap(\.stringValue), !relays.isEmpty { cfg.relays = relays }
            cfg.turnServer = turnServer
            if let autoBridge = params["auto_lan_bridge"]?.boolValue { cfg.autoLANBridge.enabled = autoBridge }
            if let lobby = params["lobby"]?.boolValue { cfg.lobbyEnabled = lobby }
            if let anyone = params["lobby_messages_from_anyone"]?.boolValue { cfg.lobbyMessagesFromAnyone = anyone }
            if let bridgeIfaces = params["auto_lan_bridge_interfaces"]?.arrayValue?.compactMap(\.stringValue) {
                cfg.autoLANBridge.interfaces = P2PAutoLANBridgeBuilder.normalizeLocalInterfaces(bridgeIfaces)
            }
            if let privacyPolicy { cfg.privacyPolicy = privacyPolicy }
        }
        if enabled == true && p2pDesiredEnabled && !p2pStarted {
            await mgr.start()
            await mgr.openLobbyRoom(on: try daemonSupervisor.allNetworks())
            if p2pDesiredEnabled && !isShuttingDown {
                p2pStarted = true
            } else {
                await mgr.stop()
                p2pStarted = false
            }
        }
        await eventBus.notifyResourceUpdated("aftertalk://p2p/state")
        return try await p2pStatus(includeDirectory: false, query: nil, accessFilter: nil)
    }

    public func p2pLobby(action: String, params: [String: Value]) async throws -> Value {
        var params = params
        if action == "save_file", params["folder"]?.stringValue == nil { params["folder"] = .string(PeerFiles.downloads.path) }
        for name in ["picture", "folder"] {
            if let path = params[name]?.stringValue { params[name] = .string(try resolveLocalPath(path)) }
        }
        if let path = params["file"]?.stringValue { params["file"] = .string(try resolveLocalMacFile(path)) }
        return try await Self.performInLobby(action, params, of: try ensureP2PManager())
    }

    /// Reads or writes in the Lobby. Shared by both backends.
    public nonisolated static func performInLobby(
        _ action: String, _ params: [String: Value], of manager: P2PManager
    ) async throws -> Value {
        guard let answer = try await ChatRoomActions.perform(
            action, params.mapValues(DaemonValue.fromMCPValue), inLobbyOf: manager
        ) else { throw AfterTalkMCPError.invalidArgument("Unknown Lobby action '\(action)'.") }
        return DaemonValue.object(answer).toMCPValue()
    }

    public func p2pPeerAction(
        action: String,
        peerID: String?,
        greeting: String?,
        expiresHours: Double?,
        permissions: [String: Value]?,
        shareOverrides: [String: String]?
    ) async throws -> Value {
        let mgr = try await ensureP2PManager()
        let result = try await Self.executeP2PPeerAction(
            on: mgr,
            action: action,
            peerID: peerID,
            greeting: greeting,
            expiresHours: expiresHours,
            permissions: permissions,
            shareOverrides: shareOverrides
        )
        await eventBus.notifyResourceUpdated("aftertalk://p2p/state")
        return result
    }

    /// Shared P2P peer action executor reused by both `StandaloneMCPBackend` and `GUIMCPBackend`.
    public nonisolated static func executeP2PPeerAction(
        on mgr: P2PManager,
        action: String,
        peerID: String?,
        greeting: String?,
        expiresHours: Double?,
        permissions: [String: Value]?,
        shareOverrides: [String: String]?
    ) async throws -> Value {
        let snap = await mgr.snapshot()
        let named = PeerQuery(text: peerID, action: action, snapshot: snap)
        /// The answer of an action that did something with one peer.
        func done(_ action: String, _ peerID: String) -> Value {
            .object(["action": .string(action), "peer_id": .string(peerID), "ok": .bool(true)])
        }

        switch action.lowercased() {
        case "invite":
            var perms = PeerPermissions()
            perms.apply(permissions ?? [:])
            let parsedOverrides = try (shareOverrides ?? [:]).mapValues { text in
                guard let level = shareAccessLevel(text) else {
                    throw AfterTalkMCPError.invalidArgument("Invalid share ACL '\(text)'. Use hidden, read_only, or read_write.")
                }
                return level
            }
            let expiresIn = max(60.0, (expiresHours ?? 168.0) * 3600.0)
            let created = await mgr.createInviteURI(
                permissions: perms,
                shareOverrides: parsedOverrides,
                expiresIn: expiresIn
            )
            return .object([
                "action": .string("invite"),
                "invite_uri": .string(created.uri),
                "expires_at": .string(ISO8601DateFormatter().string(from: created.token.expiresAt)),
            ])

        case "request":
            guard let ref = peerID, !ref.isEmpty else {
                throw AfterTalkMCPError.invalidArgument("'peer_id' (aft1... code or invite URI) is required for 'request'.")
            }
            // A link goes through unchanged, because it can carry an invitation.
            let isReference = (try? NodeIdentity.parsePeerReference(ref)) != nil
            let request = try await mgr.sendTrustRequest(
                peerReference: isReference ? ref : try named.peerID(), note: greeting ?? ""
            )
            return .object([
                "action": .string("request"), "reference": .string(ref), "peer_id": .string(request.peerID),
                // False while the peer's keys are looked up on the relays; `p2p_status` shows when it left.
                "sent": .bool(!request.isWaitingToBeSent),
            ])

        case "connect_public":
            let resolved = try named.peerID()
            try await mgr.connectPublicGuest(peerID: resolved)
            return done("connect_public", resolved)

        case "connect":
            let resolved = try named.peerID(among: snap.trustedPeers.map(\.peerID))
            guard snap.isRunning else {
                throw AfterTalkMCPError.invalidArgument("Peer Sharing is not running. Start it with p2p_configure.")
            }
            await mgr.connectPeer(peerID: resolved)
            return done("connect", resolved)

        case "disconnect":
            let resolved = try named.peerID(among: snap.trustedPeers.map(\.peerID) + snap.activeGuestPeerIDs)
            await mgr.disconnectPeer(peerID: resolved)
            return done("disconnect", resolved)

        case "approve":
            let resolved = try named.peerID(among: snap.incomingRequests.map(\.peerID))
            var perms = PeerPermissions()
            perms.apply(permissions ?? [:])
            try await mgr.approveRequest(peerID: resolved, permissions: perms)
            return done("approve", resolved)

        case "ignore":
            let resolved = try named.peerID(among: snap.incomingRequests.map(\.peerID))
            await mgr.ignoreRequest(peerID: resolved)
            return done("ignore", resolved)

        case "cancel":
            let resolved = try named.peerID(among: snap.outgoingRequests.map(\.peerID))
            await mgr.cancelOutgoingRequest(peerID: resolved)
            return done("cancel", resolved)

        case "revoke":
            let resolved = try named.peerID(among: snap.trustedPeers.map(\.peerID))
            await mgr.revokePeer(peerID: resolved)
            return done("revoke", resolved)

        case "block":
            let resolved = try named.peerID()
            await mgr.blockPeer(peerID: resolved)
            return done("block", resolved)

        case "unblock":
            let resolved = try named.peerID(among: snap.blockedPeers.map(\.peerID))
            await mgr.unblockPeer(peerID: resolved)
            return done("unblock", resolved)

        case "set_permissions":
            let resolved = try named.peerID(among: snap.trustedPeers.map(\.peerID))
            await mgr.updatePeerPermissions(peerID: resolved) { $0.apply(permissions ?? [:]) }
            return done("set_permissions", resolved)

        case "set_share_acl":
            let resolved = try named.peerID(among: snap.trustedPeers.map(\.peerID))
            guard let overrides = shareOverrides, !overrides.isEmpty else {
                throw AfterTalkMCPError.invalidArgument("'share_overrides' is required for set_share_acl.")
            }
            for (share, levelStr) in overrides {
                let level = shareAccessLevel(levelStr)
                guard level != nil || levelStr.lowercased() == "default" else {
                    throw AfterTalkMCPError.invalidArgument("Invalid share ACL '\(levelStr)'. Use default, hidden, read_only, or read_write.")
                }
                await mgr.setShareOverride(peerID: resolved, shareName: share, level: level)
            }
            return done("set_share_acl", resolved)

        default:
            throw AfterTalkMCPError.invalidArgument("Unknown p2p_peer action '\(action)'.")
        }
    }

    private static func shareAccessLevel(_ text: String) -> AFPShareAccessLevel? {
        switch text.lowercased() {
        case "hidden": .hidden
        case "read_only", "readonly": .readOnly
        case "read_write", "readwrite": .readWrite
        default: nil
        }
    }

    /// Why a peer cannot be reached if it is on another P2P protocol version, else null.
    private static func versionProblemValue(_ state: PeerConnectionState?) -> Value {
        guard case .incompatible(let problem) = state else { return .null }
        return .string(problem.message)
    }
}

/// The peer that a caller of the `p2p_peer` tool names: by its ID, peer code, link or the start of its fingerprint.
private struct PeerQuery {
    let text: String?
    let action: String
    let snapshot: P2PSnapshot

    /// - Parameter candidates: The peers that the action applies to, or `nil` if it accepts any peer.
    func peerID(among candidates: [String]? = nil) throws -> String {
        let peers = candidates ?? [
            snapshot.trustedPeers.map(\.peerID),
            snapshot.incomingRequests.map(\.peerID),
            snapshot.outgoingRequests.map(\.peerID),
            snapshot.blockedPeers.map(\.peerID),
            snapshot.directoryPeers.map(\.peerID),
        ].flatMap { $0 }
        let known = Set(peers.map { $0.lowercased() })
        guard let query = text?.trimmingWhitespace(), !query.isEmpty else {
            throw AfterTalkMCPError.invalidArgument("'peer_id' is required for P2P action '\(action)'.")
        }
        if let reference = try? NodeIdentity.parsePeerReference(query) {
            guard candidates == nil || known.contains(reference.peerID) else {
                throw AfterTalkMCPError.invalidArgument("P2P action '\(action)' does not apply to peer '\(query)'. See p2p_status.")
            }
            return reference.peerID
        }
        let prefix = query.lowercased()
        let matches = known.filter { NodeIdentity.fingerprint(forPeerID: $0).lowercased().hasPrefix(prefix) }
        guard let match = matches.first else {
            throw AfterTalkMCPError.invalidArgument("No peer matches '\(query)' for P2P action '\(action)'. See p2p_status.")
        }
        guard matches.count == 1 else {
            throw AfterTalkMCPError.invalidArgument("Several peers match '\(query)'. Use the peer ID or the whole fingerprint.")
        }
        return match
    }
}

extension PeerPermissions {
    /// Changes what the `permissions` argument of the `p2p_peer` tool names, and leaves the rest.
    fileprivate mutating func apply(_ permissions: [String: Value]) {
        if let isAllowed = permissions["apple_share"]?.boolValue { allowAppleShare = isAllowed }
        if let isAllowed = permissions["printing"]?.boolValue { allowPrinting = isAllowed }
        if let isAllowed = permissions["bridge_local_macs"]?.boolValue { allowRouterBridge = isAllowed }
    }
}
#endif
