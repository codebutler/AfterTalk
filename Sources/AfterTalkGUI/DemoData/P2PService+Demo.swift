// P2PService+Demo.swift
// AfterTalkGUI
//
// Made-up peers, requests and relays for screenshots.

import Foundation
import AFPServer
import AppleTalkCore
import AppleTalkP2P

extension P2PService {
    /// Seeds a deterministic custom demo `P2PSnapshot` (used by Network Map mock/screenshot mode)
    /// while isolating `snapshot` from live `P2PManager` background notifications.
    func seedCustomDemoSnapshot(_ demoSnapshot: P2PSnapshot) {
        demoMode = true
        notificationTask?.cancel()
        notificationTask = nil
        isStarting = false
        snapshot = demoSnapshot
    }

    func seedDemo() {
        demoMode = true
        isEnabled = true
        statusFeedback = ""
        peerCodeCopied = false
        computerName = { "Eric's Mac" }
        zoneName = "Eric's Lab"
        visibilityIndex = 1 // Discoverable

        let aliceID = "11223344556677889900aabbccddeeff11223344556677889900aabbccddeeff"
        let bobID   = "22334455667788990011bbccddeeff0022334455667788990011bbccddeeff00"
        let retroID = "33445566778899001122ccddeeff001133445566778899001122ccddeeff0011"
        let daveID  = "44556677889900112233ddeeff00112244556677889900112233ddeeff001122"
        let eveID   = "55667788990011223344eeff0011223355667788990011223344eeff00112233"
        let dir1ID  = "66778899001122334455ff001122334466778899001122334455ff0011223344"
        let dir2ID  = "7788990011223344556600112233445577889900112233445566001122334455"

        let alice = TrustedPeerRecord(
            peerID: aliceID,
            displayName: "Alice's Mac",
            zoneName: "Alice's Lab",
            note: "Quadra 800 + LaserWriter 16/600",
            permissions: PeerPermissions(allowAppleShare: true, allowPrinting: true, allowRouterBridge: true),
            shareOverrides: ["Software Archive": .readOnly, "Drop Box": .readWrite, "Private Backups": .hidden]
        )
        let bob = TrustedPeerRecord(
            peerID: bobID,
            displayName: "Bob's PowerMac",
            zoneName: "Bob's Den",
            note: "PowerMac 7500/100",
            permissions: PeerPermissions(allowAppleShare: true, allowPrinting: false, allowRouterBridge: false),
            shareOverrides: ["Software Archive": .readOnly]
        )
        let retro = TrustedPeerRecord(
            peerID: retroID,
            displayName: "RetroClub Archive",
            zoneName: "PDX Retro",
            note: "Community Classic Mac software mirror",
            permissions: PeerPermissions(allowAppleShare: true, allowPrinting: false, allowRouterBridge: true)
        )

        let req1 = PendingTrustRequest(
            direction: .incoming,
            peerID: daveID,
            displayName: "Dave's SE/30",
            zoneName: "Dave's Study",
            note: "Hey! Met on 68kMLA — want to swap System 7 fonts?",
            draftPermissions: PeerPermissions(allowAppleShare: true, allowPrinting: false, allowRouterBridge: false)
        )
        let req2 = PendingTrustRequest(
            direction: .incoming,
            peerID: eveID,
            displayName: "Maya's Color Classic",
            zoneName: "Maya's Desk",
            note: "Testing my BlueSCSI Wi-Fi bridge with AfterTalk!",
            draftPermissions: PeerPermissions(allowAppleShare: true, allowPrinting: true, allowRouterBridge: false)
        )

        let dirCards: [DirectoryPeerCard] = [
            DirectoryPeerCard(peerID: dir1ID, displayName: "Classic Software Mirror", zoneName: "Public Archive", note: "Read-only System 7 & Mac OS 9 freeware", accessMode: "public", services: ["AppleShare"], protocolVersion: P2PProtocol.version - 1),
            DirectoryPeerCard(peerID: dir2ID, displayName: "Kira's IIci", zoneName: "Tokyo 68k", note: "Macintosh IIci + ImageWriter II", accessMode: "approval", services: ["AppleShare", "LaserWriter"]),
            DirectoryPeerCard(peerID: daveID, displayName: "Dave's SE/30", zoneName: "Dave's Study", note: "68kMLA font & HyperCard stacks", accessMode: "approval", services: ["AppleShare"]),
            DirectoryPeerCard(peerID: retroID, displayName: "RetroClub Archive", zoneName: "PDX Retro", note: "Open community AppleTalk zone", accessMode: "public", services: ["AppleShare", "LaserWriter"]),
        ]

        let states: [String: PeerConnectionState] = [
            aliceID: .connectedDirect(latencyMs: 14),
            bobID: .connectedRelayed(latencyMs: 38),
            retroID: .offline,
        ]

        let aliases: [String: [NetworkRangeAlias]] = [
            aliceID: [NetworkRangeAlias(
                remoteRange: AppleTalkNetworkRange(start: 100, end: 105),
                localAliasRange: AppleTalkNetworkRange(start: 40000, end: 40005)
            )]
        ]

        // Always use deterministic demo identity values so visual QA and hero captures
        // show the exact same Peer ID across macOS and Linux regardless of $HOME state.
        let peerCode = "aft1qpzry9x8gf2tvdw0s3jn54khce6mua7lqpzry9x8gf2tvdw0s3jn54khce6mua7l"
        let fp = "A7F2-91C4"
        let now = Date()

        let demoRelays: [SignalingRelayStatus] = [
            SignalingRelayStatus(
                url: "wss://relay.damus.io",
                state: .connected,
                lastConnectedAt: now.addingTimeInterval(-1840),
                eventsReceived: 42,
                eventsPublished: 11
            ),
            SignalingRelayStatus(
                url: "wss://nos.lol",
                state: .connected,
                lastConnectedAt: now.addingTimeInterval(-1838),
                eventsReceived: 37,
                eventsPublished: 11
            ),
            SignalingRelayStatus(
                url: "wss://relay.snort.social",
                state: .connected,
                lastConnectedAt: now.addingTimeInterval(-912),
                eventsReceived: 19,
                eventsPublished: 7
            ),
            SignalingRelayStatus(
                url: "wss://relay.primal.net",
                state: .connecting,
                lastError: "WebSocket idle reconnect",
                lastConnectedAt: now.addingTimeInterval(-640),
                eventsReceived: 8,
                eventsPublished: 4
            ),
        ]

        isStarting = false
        autoLANBridgeEnabled = true
        snapshot = P2PSnapshot(
            isRunning: true,
            peerID: aliceID,
            peerCode: peerCode,
            fingerprint: fp,
            virtualNetwork: 24810,
            visibility: .discoverable,
            connectedRelayCount: 3,
            relayStatuses: demoRelays,
            trustedPeers: [alice, bob, retro],
            incomingRequests: [req1, req2],
            outgoingRequests: [],
            blockedPeers: [],
            directoryPeers: dirCards,
            connectionStates: states,
            activeAliases: aliases,
            activeGuestPeerIDs: [],
            autoLANBridgeStatus: P2PAutoLANBridgeStatus(
                state: .active,
                autoEnabled: true,
                bridgedInterfaces: ["en0"],
                joinedExistingRouter: false,
                detail: nil
            )
        )
        activityLog = [
            P2PActivityLogEntry(timestamp: now.addingTimeInterval(-18), category: "Trust", target: "Maya's Color Classic", message: "Incoming trust request (5566-7788) — \"Testing my BlueSCSI Wi-Fi bridge with AfterTalk!\""),
            P2PActivityLogEntry(timestamp: now.addingTimeInterval(-74), category: "Peer", target: "Bob's PowerMac", message: "Connected (relayed TURN, 38 ms)."),
            P2PActivityLogEntry(timestamp: now.addingTimeInterval(-195), category: "Peer", target: "Alice's Mac", message: "Connected (direct ICE, 14 ms), remapped Net 100–105 to 40000–40005."),
            P2PActivityLogEntry(timestamp: now.addingTimeInterval(-420), category: "Trust", target: "Dave's SE/30", message: "Incoming trust request (4455-6677) — \"Hey! Met on 68kMLA — want to swap System 7 fonts?\""),
            P2PActivityLogEntry(timestamp: now.addingTimeInterval(-912), category: "Relay", target: "wss://relay.snort.social", message: "Connected to signaling relay."),
            P2PActivityLogEntry(timestamp: now.addingTimeInterval(-1838), category: "Relay", target: "wss://nos.lol", message: "Connected to signaling relay."),
            P2PActivityLogEntry(timestamp: now.addingTimeInterval(-1840), category: "Service", target: fp, message: "Peer Sharing started (Discoverable), 3 relays connected."),
        ]
        selectedPeerID = snapshot.trustedPeers.first?.peerID
        selectedDirectoryPeerID = snapshot.directoryPeers.first?.peerID
    }
}
