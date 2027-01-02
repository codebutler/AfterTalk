// P2PRunOutput.swift
// AfterTalkCLI
//
// What `aft p2p run` tells about its peers while it runs.

import AppleTalkP2P
import Foundation

/// Where `aft p2p run` writes what happens: lines for a person, or with `--status-json` events for a program.
struct P2PRunOutput: Sendable {
    let isJSON: Bool

    /// Writes one JSON object in a line of its own, only with `--status-json`.
    func event(_ name: String, _ fields: [String: Any]) {
        var fields = fields
        fields["event"] = name
        guard isJSON,
              let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8) else { return }
        // Not with `fflush(nil)`, which waits for a thread that reads what someone types.
        printAtOnce(line)
    }

    /// Writes a line for a person, only without `--status-json`.
    func line(_ text: String) {
        if !isJSON { printAtOnce(text) }
    }

    static func fields(of status: P2PAutoLANBridgeStatus) -> [String: Any] {
        [
            "enabled": status.autoEnabled,
            "state": status.state.rawValue,
            "bridgedInterfaces": status.bridgedInterfaces,
            "joinedExistingRouter": status.joinedExistingRouter,
            "summary": status.summaryText,
        ]
    }
}

/// Tells what happens to the peers, and approves the trust requests that the options of `aft p2p run` allow.
struct PeerEventReporter {
    let manager: P2PManager
    let output: P2PRunOutput
    let autoApproval: AutoApproval
    /// Whether approved peers may use the local AppleTalk network (`--bridge-lan`).
    let bridgesApprovedPeers: Bool
    /// The last one that was told, like those below.
    var bridgeStatus: P2PAutoLANBridgeStatus
    private var directoryIDs: Set<String> = []
    private var connectedIDs: Set<String> = []

    init(
        manager: P2PManager, output: P2PRunOutput, autoApproval: AutoApproval,
        bridgesApprovedPeers: Bool, bridgeStatus: P2PAutoLANBridgeStatus
    ) {
        self.manager = manager
        self.output = output
        self.autoApproval = autoApproval
        self.bridgesApprovedPeers = bridgesApprovedPeers
        self.bridgeStatus = bridgeStatus
    }

    mutating func report(_ event: P2PNotificationEvent) async {
        let snapshot = await manager.snapshot()
        if snapshot.autoLANBridgeStatus != bridgeStatus {
            bridgeStatus = snapshot.autoLANBridgeStatus
            output.event("auto_lan_bridge_changed", P2PRunOutput.fields(of: bridgeStatus))
            output.line("[LAN BRIDGE] \(bridgeStatus.summaryText)")
        }
        if output.isJSON { reportChanges(in: snapshot) }

        switch event {
        case .incomingTrustRequest(let request):
            await answer(request)
        case .trustAutoApproved(let peer):
            output.event("trust_approved", ["peerID": peer.peerID, "displayName": peer.displayName])
            output.line("[APPROVED] \(peer.displayName) [\(peer.fingerprint)] is now a trusted peer, by invite link.")
        case .trustAccepted(let peer):
            output.event("trust_accepted", ["peerID": peer.peerID, "displayName": peer.displayName])
            output.line("[ACCEPTED] \(peer.displayName) [\(peer.fingerprint)] trusts this computer now.")
        case .peerConnected(let peerID, let name, let relayed):
            output.event("peer_connected", ["peerID": peerID, "displayName": name, "relayed": relayed])
            output.line("[CONNECTED] \(name) (\(relayed ? "Relayed" : "Direct"))")
        case .peerDisconnected(let peerID, let name):
            connectedIDs.remove(peerID)
            output.event("peer_disconnected", ["peerID": peerID, "displayName": name])
            output.line("[DISCONNECTED] \(name)")
        case .peerRevoked(let peerID, let name):
            connectedIDs.remove(peerID)
            output.event("peer_revoked", ["peerID": peerID, "displayName": name])
            output.line("[REVOKED] \(name)")
        case .peerIncompatible(let peerID, let name, let problem):
            output.event("peer_incompatible", ["peerID": peerID, "displayName": name, "message": problem.message])
            output.line("[INCOMPATIBLE] \(name): \(problem.message)")
        case .snapshotChanged:
            break
        }
    }

    /// Tells a program about peers that are new in the directory or connected now.
    private mutating func reportChanges(in snapshot: P2PSnapshot) {
        for card in snapshot.directoryPeers where !directoryIDs.contains(card.peerID) {
            output.event("directory_peer", [
                "peerID": card.peerID,
                "displayName": card.displayName,
                "zoneName": card.zoneName,
                "accessMode": card.accessMode,
                "fingerprint": card.fingerprint,
                "protocolVersion": card.protocolVersion,
            ])
        }
        directoryIDs = Set(snapshot.directoryPeers.map(\.peerID))
        for (peerID, state) in snapshot.connectionStates where state.isConnected && !connectedIDs.contains(peerID) {
            connectedIDs.insert(peerID)
            output.event("peer_state_connected", ["peerID": peerID, "state": state.displayLabel])
        }
    }

    private func answer(_ request: PendingTrustRequest) async {
        output.event("trust_request", [
            "peerID": request.peerID, "displayName": request.displayName, "note": request.note,
        ])
        output.line("[REQUEST] \(request.displayName) [\(request.fingerprint)] wants to be a trusted peer: \"\(request.note)\"")
        output.line("          Run: aft p2p approve \(request.fingerprint)")
        if autoApproval.approves(peerID: request.peerID) {
            let permissions = PeerPermissions(
                allowAppleShare: true,
                allowPrinting: false,
                allowRouterBridge: bridgesApprovedPeers
            )
            _ = try? await manager.approveRequest(peerID: request.peerID, permissions: permissions)
        } else if autoApproval.isEnabled {
            output.line("          Not on the --auto-approve-peer list, so it waits for you.")
        }
    }
}
