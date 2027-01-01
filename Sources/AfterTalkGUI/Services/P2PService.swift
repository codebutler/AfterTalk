// P2PService.swift
// AfterTalkGUI
//
// MainActor wrapper around `AppleTalkP2P.P2PManager` for the Platinum GUI:
// - Persists P2P enablement, visibility, display name, zone, note, relays, and TURN config
// - Exposes live `@State` snapshot for `ToolbarScreen`, `PeersScreen`, `SettingsScreen`,
//   `ChooserScreen`, `AppleShareActivityScreen`, and `PrintSharingService`
// - Fires native OS notifications (macOS / Linux notify-send) on incoming Trust Requests & approvals
// - Provides `seedDemo()` for automated Retina visual QA screenshots

import Foundation
import Utilities
import AFPServer
import AfterTalkChat
import AppleTalkCore
import AppleTalkP2P
import AppleTalkRouter
import SwiftImGui

/// Timestamped P2P lifecycle, peer connection, trust, and signaling relay event shown in P2P Activity.
struct P2PActivityLogEntry: Identifiable, Sendable {
    let id: UUID
    let timestamp: Date
    let category: String
    let target: String
    let message: String

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        category: String,
        target: String,
        message: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.category = category
        self.target = target
        self.message = message
    }
}

@MainActor
final class P2PService {
    static let settings = StoredSettings<P2PService>(
        key: "AfterTalkGUI.P2PPreferences.v1",
        fields: [
            .value("enabled", \.isEnabled),
            .value("zoneName", \.zoneName),
            .value("note", \.note),
            .value("visibility", get: { $0.visibility }, set: {
                $0.visibilityIndex = Int32(PeerVisibility.allCases.firstIndex(of: $1) ?? 0)
            }),
            .value("privacyPolicy", get: { $0.privacyPolicy }, set: {
                $0.privacyPolicyIndex = Int32(RequestPrivacyPolicy.allCases.firstIndex(of: $1) ?? 0)
            }),
            .value("relaysText", \.relaysText),
            // A pasted address can have a password, which belongs in the keychain.
            .value("turnHost", get: { $0.turnHostWithoutLogin }, set: { $0.turnHost = $1 }),
            .value("turnPort", \.turnPort),
            .value("turnUsername", \.turnUsername),
            .value("turnRelayOnly", \.turnRelayOnly),
            .value("autoLANBridgeEnabled", \.autoLANBridgeEnabled),
            .value("lobbyEnabled", \.lobbyEnabled),
            .value("lobbyMessagesFromAnyone", \.lobbyMessagesFromAnyone),
        ]
    )

    // Persisted preferences
    @State var isEnabled: Bool = false
    /// The name of this computer, which its peers see. Strangers too, in the Lobby and the directory.
    var computerName: () -> String = { ComputerName.system }
    @State var zoneName: String = "AfterTalk"
    @State var note: String = ""
    @State var visibilityIndex: Int32 = 1 // 0 = Unlisted, 1 = Discoverable, 2 = Public
    @State var privacyPolicyIndex: Int32 = 0
    @State var relaysText: String = TrysteroTopics.defaultRelays.joined(separator: "\n")
    @State var turnHost: String = ""
    @State var turnPort: String = "3478"
    @State var turnUsername: String = ""
    @State var turnPassword: String = ""
    @State var turnRelayOnly: Bool = false
    @State var autoLANBridgeEnabled: Bool = true
    /// Whether this computer takes part in the chat Lobby that peers share.
    @State var lobbyEnabled: Bool = true
    /// Whether people in the Lobby who are no trusted peers may write to the user alone.
    @State var lobbyMessagesFromAnyone: Bool = true

    // Live UI state
    @State var isStarting: Bool = false
    @State var snapshot: P2PSnapshot = P2PSnapshot()
    /// Live router snapshot when P2P's automatic `.softSeed` local LAN bridge is active
    /// (nil when off or when using the user's configured `AppleTalkRouterService`).
    @State var autoBridgeRouterSnapshot: RouterSnapshot? = nil
    @State var selectedPeersTab: Int32 = 0 // 0 = Identity, 1 = Trusted, 2 = Requests (N), 3 = Directory (N)
    @State var selectedActivityTab: Int32 = 0 // 0 = Peers, 1 = Relays, 2 = Log
    /// Peer and request selected in the lists, by ID: a new entry shifts the rows.
    @State var selectedPeerID: String?
    @State var selectedRequestID: PendingTrustRequest.ID?
    @State var selectedDirectoryIndex: Int32 = -1
    @State var directorySearch: String = ""
    @State var activityLog: [P2PActivityLogEntry] = []

    private static let maxLogEntries = 250
    private var previousRelayStates: [String: SignalingRelayStatus.State] = [:]
    private var previousAutoBridgeState: P2PAutoLANBridgeState?
    /// Provider returning the user's active local AppleTalk interface(s) (EtherTalk / LToUDP /
    /// TashTalk) for automatic safe `.softSeed` LAN bridging.
    var localInterfacesProvider: (@MainActor () -> [String])?

    // Modal triggers & inspected targets (consistent List -> Double-Click -> Modal Dialog pattern)
    @State var showTrustedDetailModal: Bool = false
    var detailTrustedPeerID: String = ""

    @State var showRequestDetailModal: Bool = false
    var detailRequestPeerID: String = ""
    var detailRequestDirection: TrustRequestDirection = .incoming

    @State var showDirectoryDetailModal: Bool = false
    var detailDirectoryPeerID: String = ""
    @State var directoryRequestNoteDraft: String = ""

    @State var showCreateInviteModal: Bool = false
    @State var inviteAllowAppleShare: Bool = true
    @State var inviteAllowPrinting: Bool = false
    @State var inviteAllowBridge: Bool = false
    @State var generatedInviteURI: String = ""

    @State var showAddPeerModal: Bool = false
    @State var showFolderEditModal: Bool = false
    @State var addPeerCodeDraft: String = ""
    @State var addPeerNoteDraft: String = ""
    @State var statusFeedback: String = ""
    @State var peerCodeCopied: Bool = false
    @State var errorMessage: String = ""
    /// Why this node has no identity. Peer Sharing cannot start until the file is restored or moved.
    private var identityError = ""

    /// The error to show with the service status: the last failed action, else a damaged identity
    /// file, else a trust store that could not be read or saved.
    var statusError: String {
        if !errorMessage.isEmpty { return errorMessage }
        if demoMode { return "" }
        if !identityError.isEmpty { return identityError }
        if !turnError.isEmpty { return turnError }
        return manager?.trustStore.lastStorageError ?? ""
    }

    // Passphrase modal state for Export/Import Identity
    @State var showBackupPassphraseModal: Bool = false
    @State var backupModalIsImport: Bool = false
    @State var backupPassphraseDraft: String = ""
    @State var backupTargetURL: URL?

    // Draft per-request permissions in Requests tab (keyed by peerID)
    var requestDraftPermissions: [String: PeerPermissions] = [:]

    private(set) var identity: NodeIdentity?
    /// Only tests set it from outside.
    var manager: P2PManager?
    private var notificationTask: Task<Void, Never>?
    private var peerCodeCopiedTask: Task<Void, Never>?
    private var statusFeedbackClearTask: Task<Void, Never>?
    private var demoMode = false
    private var lastSyncedGameLobbyCount: Int = 0
    private var lastSyncedGameLobbySockets: Set<UInt8> = []

    /// Reports a peer connection the user asked for that did not come up (title, message).
    var onConnectionFailure: ((String, String) -> Void)?

    /// Public Directory peers the user asked to connect to, until the link is up or given up.
    @State private(set) var connectingGuestPeerIDs: Set<String> = []

    /// `P2PManager` and `p2p-bridge.mjs` drop a guest whose link is not up within 60 seconds
    /// (`docs/P2P_PROTOCOL.md` §2.4). Both look every 5 seconds, so after 65 the attempt is gone
    /// and the user can start a new one.
    static let guestConnectTimeout: Duration = .seconds(65)

    /// Text for the Directory list's Status column.
    static func directoryStatus(for card: DirectoryPeerCard, snapshot: P2PSnapshot, connecting: Set<String>) -> String {
        let peerID = card.peerID
        if snapshot.connectionStates[peerID]?.isConnected == true { return "Connected" }
        if versionProblem(for: card, snapshot: snapshot) != nil { return "Incompatible" }
        if connecting.contains(peerID) { return "Connecting..." }
        if snapshot.trustedPeers.contains(where: { $0.peerID == peerID }) { return "Trusted" }
        if snapshot.outgoingRequests.contains(where: { $0.peerID == peerID }) { return "Requested" }
        return "Online"
    }

    func directoryStatus(for card: DirectoryPeerCard) -> String {
        Self.directoryStatus(for: card, snapshot: snapshot, connecting: connectingGuestPeerIDs)
    }

    /// Why a Directory peer that is not connected cannot be reached, if it is on another version.
    static func versionProblem(for card: DirectoryPeerCard, snapshot: P2PSnapshot) -> P2PVersionProblem? {
        switch snapshot.connectionStates[card.peerID] {
        case .connectedDirect, .connectedRelayed: return nil
        case .incompatible(let problem): return problem
        default: return card.versionProblem
        }
    }

    var visibility: PeerVisibility {
        let all = PeerVisibility.allCases
        let idx = Int(visibilityIndex)
        return (idx >= 0 && idx < all.count) ? all[idx] : .unlisted
    }

    var privacyPolicy: RequestPrivacyPolicy {
        let all = RequestPrivacyPolicy.allCases
        let idx = Int(privacyPolicyIndex)
        return (idx >= 0 && idx < all.count) ? all[idx] : .directoryAndCodes
    }

    init(loadIdentity: () throws -> NodeIdentity = { try NodeIdentity.loadOrCreate() }) {
        loadPreferences()
        do {
            let id = try loadIdentity()
            self.identity = id
            let store = TrustStore()
            self.snapshot = P2PSnapshot(
                isRunning: false,
                peerID: id.peerID,
                peerCode: id.peerCode,
                fingerprint: id.fingerprint,
                virtualNetwork: id.defaultVirtualNetwork,
                visibility: visibility,
                connectedRelayCount: 0,
                trustedPeers: store.trustedPeers,
                incomingRequests: store.incomingRequests,
                outgoingRequests: store.outgoingRequests,
                blockedPeers: store.blockedPeers
            )
            self.manager = makeManager(identity: id, trustStore: store)
        } catch {
            identityError = error.localizedDescription
        }
    }

    private func makeManager(identity: NodeIdentity, trustStore: TrustStore) -> P2PManager {
        P2PManager(
            identity: identity,
            trustStore: trustStore,
            config: buildNodeConfig(),
            localInterfacesProvider: { [weak self] in
                await MainActor.run {
                    guard let self else { return [] }
                    if let provider = self.localInterfacesProvider {
                        return provider()
                    }
                    return P2PAutoLANBridgeBuilder.defaultLocalInterfaces()
                }
            }
        )
    }

    func buildNodeConfig() -> P2PNodeConfig {
        let relays = relaysText
            .split(whereSeparator: { $0.isNewline || $0 == "," })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        // An address that makes no sense stays as it is: without one, "Relay Only" would be ignored.
        let turnAddress = TURNServerConfig.parseAddress(turnHost)
        let turn = TURNServerConfig(
            host: turnAddress?.host ?? turnHost.trimmingCharacters(in: .whitespacesAndNewlines),
            port: turnAddress?.port ?? UInt16(turnPort) ?? 3478,
            username: turnAddress?.username ?? turnUsername.trimmingCharacters(in: .whitespacesAndNewlines),
            password: turnAddress?.password ?? turnPassword,
            relayOnly: turnRelayOnly
        )
        let resolvedZone = zoneName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "AfterTalk" : zoneName
        let configuredIfaces = localInterfacesProvider?() ?? []
        return P2PNodeConfig(
            displayName: computerName(),
            zoneName: resolvedZone,
            note: note,
            visibility: visibility,
            privacyPolicy: privacyPolicy,
            relays: relays.isEmpty ? TrysteroTopics.defaultRelays : relays,
            turnServer: turn,
            autoLANBridge: P2PAutoLANBridgeConfig(
                enabled: autoLANBridgeEnabled,
                interfaces: P2PAutoLANBridgeBuilder.normalizeLocalInterfaces(configuredIfaces),
                fallbackZoneName: resolvedZone
            ),
            lobbyEnabled: lobbyEnabled,
            lobbyMessagesFromAnyone: lobbyMessagesFromAnyone
        )
    }

    /// Moves the port and login out of an address such as `turn.example:5349` to their own fields,
    /// once the user has finished typing it.
    func splitTURNAddress() {
        guard let address = TURNServerConfig.parseAddress(turnHost) else { return }
        turnHost = address.host
        if let port = address.port { turnPort = "\(port)" }
        if let name = address.username { turnUsername = name }
        if let password = address.password { turnPassword = password }
        applySettingsChanges()
    }

    /// The typed address without the login in front of an "@".
    var turnHostWithoutLogin: String {
        turnHost.lastIndex(of: "@").map { String(turnHost[turnHost.index(after: $0)...]) } ?? turnHost
    }

    /// What is wrong with the TURN relay's settings.
    var turnError: String {
        if turnHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return turnRelayOnly ? "Relay Only needs a TURN server." : ""
        }
        if TURNServerConfig.parseAddress(turnHost) == nil {
            return "\"\(turnHostWithoutLogin)\" is not the address of a TURN server."
        }
        if !turnPort.isEmpty, UInt16(turnPort) ?? 0 == 0 {
            return "The port of the TURN server must be from 1 to 65535."
        }
        return ""
    }

    /// Password as last read from or written to the credential store.
    private var storedTURNPassword = ""

    func persistPreferences() {
        if turnPassword != storedTURNPassword, GUIKeychain.saveServiceSecret(turnPassword, for: .turnServer) {
            storedTURNPassword = turnPassword
        }
        Self.settings.save(self)
    }

    private func loadPreferences() {
        guard Self.settings.load(into: self) else { return }
        storedTURNPassword = GUIKeychain.loadServiceSecret(.turnServer) ?? ""
        turnPassword = storedTURNPassword
    }

    // MARK: - Lifecycle

    func startIfEnabled() {
        guard isEnabled, !demoMode, !isStarting, !snapshot.isRunning else { return }
        start()
    }

    private func ensureNotificationListener(for mgr: P2PManager) {
        guard notificationTask == nil else { return }
        notificationTask = Task { @MainActor [weak self] in
            for await event in mgr.notifications {
                guard !Task.isCancelled, let self else { break }
                if self.isEnabled || self.isStarting {
                    self.handleNotification(event)
                }
                let updated = await mgr.snapshot()
                self.applySnapshot(updated)
            }
        }
    }

    /// Peer Sharing started or stopped, or a peer connected or left: the Chooser's peers are out of date.
    var onReachablePeersChanged: (() -> Void)?

    private var runsAppleTalkNode = false

    /// Starts this computer's own node on the links to peers. The Chooser and AFP connections open sockets
    /// on it, and the file server listens there. It needs no network interface and no LAN bridge.
    private func startAppleTalkNode(of mgr: P2PManager) async {
        #if !os(WASI)
        do {
            PeerAppleTalkNode.owner = { mgr.peerID(at: $0) }
            PeerAppleTalkNode.host = try await mgr.startAppleTalkNode()
            runsAppleTalkNode = true
        } catch {
            appendLog(category: "Service", target: computerName(), message: "Shares of peers cannot be reached: \(error)")
        }
        #endif
    }

    private func appleTalkNodeWillStop() {
        #if !os(WASI)
        // There is one for the whole program, which another service can have started.
        if runsAppleTalkNode { PeerAppleTalkNode.host = nil }
        runsAppleTalkNode = false
        #endif
        onReachablePeersChanged?()
    }

    /// The Lobby for the people at this computer and for its Macs, while Peer Sharing runs.
    private(set) var lobbyRoom: LobbyRoom?
    /// The networks on which Macs find the Lobby.
    var lobbyNetworks: () -> AppleTalkNetworks? = { nil }

    /// Where Macs find the Lobby. Keeps the last places when it closes, because lookups find them for a
    /// while longer.
    @State var lobbyPlaces: [AppleTalkServedNetwork] = []
    /// How many people are in the Lobby. `nil` while it is closed.
    @State var lobbyPeople: Int?
    /// Gets the messages to one person before the Lobby opens.
    var onLobbyMail: (LobbyMail) async -> Void = { _ in }
    private var lobbyWatch: Task<Void, Never>?

    private func closeLobbyRoom() {
        lobbyWatch?.cancel()
        lobbyWatch = nil
        lobbyRoom = nil
        lobbyPeople = nil
    }

    private func openLobbyRoom(of mgr: P2PManager) async {
        #if !os(WASI)
        guard let networks = lobbyNetworks() else { return }
        let room = await mgr.openLobbyRoom(on: networks)
        lobbyRoom = room
        lobbyWatch?.cancel()
        lobbyWatch = Task { [weak self] in
            while !Task.isCancelled {
                let snapshot = await room.snapshot
                let places = snapshot?.networks ?? []
                let people = snapshot?.users.count { $0.presence == .online }
                guard !Task.isCancelled, let self else { return }
                if !places.isEmpty, lobbyPlaces != places { lobbyPlaces = places }
                if lobbyPeople != people { lobbyPeople = people }
                try? await Task.sleep(for: .seconds(2))
            }
        }
        #endif
    }

    private var lifecycleGeneration: UInt64 = 0
    private var lifecycleTask: Task<Void, Never>?

    func start() {
        demoMode = false
        isEnabled = true
        isStarting = true
        persistPreferences()
        errorMessage = ""
        appendLog(category: "Service", target: computerName(), message: "Starting Peer Sharing (\(visibility.displayLabel))...")

        guard let mgr = manager else {
            isStarting = false
            return
        }
        let cfg = buildNodeConfig()

        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        let previousTask = lifecycleTask

        ensureNotificationListener(for: mgr)
        lifecycleTask = Task { @MainActor [weak self] in
            await previousTask?.value
            guard let self, self.lifecycleGeneration == gen else { return }
            await mgr.updateConfig { $0 = cfg }
            guard self.lifecycleGeneration == gen else { return }
            #if !os(WASI)
            await self.onLobbyMail(mgr.lobbyMail)
            guard self.lifecycleGeneration == gen else { return }
            #endif
            await mgr.start()
            guard self.lifecycleGeneration == gen else {
                await mgr.stop()
                return
            }
            await self.startAppleTalkNode(of: mgr)
            guard self.lifecycleGeneration == gen else {
                await mgr.stop()
                return
            }
            await self.openLobbyRoom(of: mgr)
            guard self.lifecycleGeneration == gen else {
                await mgr.stop()
                return
            }
            self.isStarting = false
            let initialSnap = await mgr.snapshot()
            guard self.lifecycleGeneration == gen else { return }
            self.applySnapshot(initialSnap)
            self.onReachablePeersChanged?()
            self.appendLog(
                category: "Service",
                target: initialSnap.fingerprint,
                message: "Peer Sharing started, \(PlatinumForm.plural(initialSnap.connectedRelayCount, "relay")) connected"
            )
        }
    }

    func stop(persistStop: Bool = true) {
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        if persistStop {
            isEnabled = false
            persistPreferences()
        }
        isStarting = false
        previousRelayStates.removeAll()
        previousAutoBridgeState = nil
        autoBridgeRouterSnapshot = nil
        appendLog(category: "Service", target: snapshot.fingerprint.isEmpty ? computerName() : snapshot.fingerprint, message: "Peer Sharing stopped.")
        appleTalkNodeWillStop()
        closeLobbyRoom()
        guard let mgr = manager else { return }
        let previousTask = lifecycleTask
        lifecycleTask = Task { @MainActor [weak self] in
            await previousTask?.value
            guard let self, self.lifecycleGeneration == gen else { return }
            await mgr.stop()
            guard self.lifecycleGeneration == gen else { return }
            self.snapshot = await mgr.snapshot()
        }
    }

    /// Returns when Peer Sharing, after ``stop(persistStop:)``, has closed its connections.
    func waitUntilStopped() async { await lifecycleTask?.value }

    func clearActivityLog() {
        activityLog.removeAll()
    }

    private func appendLog(category: String, target: String, message: String, timestamp: Date = Date()) {
        activityLog.insert(
            P2PActivityLogEntry(timestamp: timestamp, category: category, target: target, message: message),
            at: 0
        )
        if activityLog.count > Self.maxLogEntries {
            activityLog.removeLast(activityLog.count - Self.maxLogEntries)
        }
    }

    private func applySnapshot(_ newSnapshot: P2PSnapshot) {
        // Track per-relay transitions so the P2P Activity log shows relay connects/disconnects/errors.
        for relay in newSnapshot.relayStatuses {
            let prev = previousRelayStates[relay.url]
            if prev != relay.state {
                previousRelayStates[relay.url] = relay.state
                switch relay.state {
                case .connected:
                    appendLog(category: "Relay", target: relay.url, message: "Connected to signaling relay.")
                case .failed:
                    let reason = relay.lastError.map { ": \($0)" } ?? ""
                    appendLog(category: "Relay", target: relay.url, message: "Relay connection failed\(reason)")
                case .disconnected where prev == .connected:
                    appendLog(category: "Relay", target: relay.url, message: "Disconnected from signaling relay.")
                default:
                    break
                }
            }
        }
        let nextBridgeState = newSnapshot.autoLANBridgeStatus.state
        if previousAutoBridgeState != nextBridgeState {
            previousAutoBridgeState = nextBridgeState
            switch nextBridgeState {
            case .active, .fallbackStandalone, .usingUserRouter:
                appendLog(
                    category: "Bridge",
                    target: newSnapshot.autoLANBridgeStatus.bridgedInterfaces.joined(separator: ", ").isEmpty
                        ? "LAN"
                        : newSnapshot.autoLANBridgeStatus.bridgedInterfaces.joined(separator: ", "),
                    message: newSnapshot.autoLANBridgeStatus.summaryText
                )
            default:
                break
            }
        }
        self.snapshot = newSnapshot
        if nextBridgeState == .active, !demoMode, let mgr = manager {
            Task { @MainActor [weak self] in
                let routerSnap = await mgr.activeBridgeRouterSnapshot()
                guard let self, self.snapshot.autoLANBridgeStatus.state == .active else { return }
                self.autoBridgeRouterSnapshot = routerSnap
            }
        } else if nextBridgeState != .active {
            self.autoBridgeRouterSnapshot = nil
        }
    }

    /// Tears down any P2P auto-started `.softSeed` LAN bridge before a user-configured
    /// `AppleTalkRouter` starts, avoiding port contention on USB serial or BPF devices.
    func prepareForUserRouterStart() async {
        autoBridgeRouterSnapshot = nil
        guard let mgr = manager else { return }
        await mgr.prepareForUserRouterStart()
    }

    private var attachedRouter: AppleTalkRouter?
    /// Called when another identity was imported and ``manager`` is a new one.
    var onManagerReplaced: (() -> Void)?

    func attachRouter(_ router: AppleTalkRouter?) {
        attachedRouter = router
        guard let mgr = manager else { return }
        Task { @MainActor [weak self] in
            await mgr.attachRouter(router)
            if let self {
                let updated = await mgr.snapshot()
                self.applySnapshot(updated)
            }
        }
    }

    func setAutoLANBridgeEnabled(_ enabled: Bool) {
        guard autoLANBridgeEnabled != enabled else { return }
        autoLANBridgeEnabled = enabled
        persistPreferences()
        if demoMode {
            let nextStatus: P2PAutoLANBridgeStatus = enabled
                ? P2PAutoLANBridgeStatus(
                    state: .active,
                    autoEnabled: true,
                    bridgedInterfaces: ["en0"],
                    joinedExistingRouter: false,
                    detail: nil
                )
                : .disabled
            snapshot = P2PSnapshot(
                isRunning: snapshot.isRunning,
                peerID: snapshot.peerID,
                peerCode: snapshot.peerCode,
                fingerprint: snapshot.fingerprint,
                virtualNetwork: snapshot.virtualNetwork,
                visibility: snapshot.visibility,
                connectedRelayCount: snapshot.connectedRelayCount,
                relayStatuses: snapshot.relayStatuses,
                trustedPeers: snapshot.trustedPeers,
                incomingRequests: snapshot.incomingRequests,
                outgoingRequests: snapshot.outgoingRequests,
                blockedPeers: snapshot.blockedPeers,
                directoryPeers: snapshot.directoryPeers,
                connectionStates: snapshot.connectionStates,
                activeAliases: snapshot.activeAliases,
                activeGuestPeerIDs: snapshot.activeGuestPeerIDs,
                ddpPriorityStats: snapshot.ddpPriorityStats,
                autoLANBridgeStatus: nextStatus
            )
            return
        }
        applySettingsChanges()
    }

    func attachAFPServer(_ server: AFPServerCore?) {
        guard let mgr = manager else { return }
        #if os(WASI)
        let offersToPeers = false // The browser passes peers' datagrams on to the node that serves its own network.
        #else
        let offersToPeers = true
        #endif
        Task { await mgr.attachAFPServer(server, offersToPeers: offersToPeers) }
    }

    func setVisibility(_ vis: PeerVisibility) {
        if let idx = PeerVisibility.allCases.firstIndex(of: vis) {
            guard visibilityIndex != Int32(idx) || snapshot.visibility != vis else { return }
            visibilityIndex = Int32(idx)
        }
        persistPreferences()
        if demoMode {
            snapshot = P2PSnapshot(
                isRunning: snapshot.isRunning,
                peerID: snapshot.peerID,
                peerCode: snapshot.peerCode,
                fingerprint: snapshot.fingerprint,
                virtualNetwork: snapshot.virtualNetwork,
                visibility: vis,
                connectedRelayCount: snapshot.connectedRelayCount,
                relayStatuses: snapshot.relayStatuses,
                trustedPeers: snapshot.trustedPeers,
                incomingRequests: snapshot.incomingRequests,
                outgoingRequests: snapshot.outgoingRequests,
                blockedPeers: snapshot.blockedPeers,
                directoryPeers: snapshot.directoryPeers,
                connectionStates: snapshot.connectionStates,
                activeAliases: snapshot.activeAliases,
                activeGuestPeerIDs: snapshot.activeGuestPeerIDs
            )
            return
        }
        guard let mgr = manager else { return }
        Task { @MainActor [weak self] in
            await mgr.setVisibility(vis)
            if let self { self.snapshot = await mgr.snapshot() }
        }
    }

    func applySettingsChanges() {
        persistPreferences()
        updateManager()
    }

    /// Tells the peers that this computer has another name.
    func updateName() {
        guard let manager, !demoMode else { return }
        // Only the name: an agent can have set up more than this service knows of.
        let name = computerName()
        Task { [weak self] in
            await manager.updateConfig { $0.displayName = name }
            self?.snapshot = await manager.snapshot()
        }
    }

    private func updateManager() {
        guard let mgr = manager, !demoMode else { return }
        let cfg = buildNodeConfig()
        Task { @MainActor [weak self] in
            await mgr.updateConfig { $0 = cfg }
            if let self { self.snapshot = await mgr.snapshot() }
        }
    }

    /// Syncs discovered LAN game lobby sockets to `P2PManager` so the always-on low-latency
    /// DDP priority scheduler promotes traffic on those sockets (no-op when unchanged -> 0% idle work).
    func updateActiveGameLobbies(count: Int, sockets: Set<UInt8>) {
        let normalized = max(0, count)
        guard normalized != lastSyncedGameLobbyCount || sockets != lastSyncedGameLobbySockets else {
            return
        }
        lastSyncedGameLobbyCount = normalized
        lastSyncedGameLobbySockets = sockets
        guard !demoMode, let mgr = manager else { return }
        Task { @MainActor [weak self] in
            await mgr.setActiveGameLobbies(count: normalized, sockets: sockets)
            if let self, self.isEnabled { self.snapshot = await mgr.snapshot() }
        }
    }

    // MARK: - User Actions

    private func setTransientFeedback(_ message: String) {
        statusFeedback = message
        statusFeedbackClearTask?.cancel()
        statusFeedbackClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            if self?.statusFeedback == message {
                self?.statusFeedback = ""
            }
        }
    }

    func copyMyPeerCode() {
        let code = snapshot.peerCode
        guard !code.isEmpty else { return }
        PlatformBridge.copyToClipboard(code)
        peerCodeCopied = true
        peerCodeCopiedTask?.cancel()
        peerCodeCopiedTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.peerCodeCopied = false
        }
    }

    func openCreateInviteModal() {
        inviteAllowAppleShare = true
        inviteAllowPrinting = false
        inviteAllowBridge = false
        regenerateInviteLink()
        showCreateInviteModal = true
    }

    func regenerateInviteLink() {
        let perms = PeerPermissions(
            allowAppleShare: inviteAllowAppleShare,
            allowPrinting: inviteAllowPrinting,
            allowRouterBridge: inviteAllowBridge
        )
        if demoMode {
            let shortCode = String(snapshot.peerCode.prefix(36))
            generatedInviteURI = "aftertalk://peer/\(shortCode)...?invite=7a9c4e12f801b3d9"
            return
        }
        guard let mgr = manager else { return }
        Task { @MainActor [weak self] in
            let res = await mgr.createInviteURI(permissions: perms)
            self?.generatedInviteURI = res.uri
        }
    }

    func copyGeneratedInviteLink() {
        guard !generatedInviteURI.isEmpty else { return }
        PlatformBridge.copyToClipboard(generatedInviteURI)
        setTransientFeedback("Copied one-time Invite Link (single-use, expires in 7 days).")
    }

    func sendTrustRequestFromDraft() {
        let ref = addPeerCodeDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let noteText = addPeerNoteDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ref.isEmpty else { return }
        errorMessage = ""

        if demoMode {
            showAddPeerModal = false
            addPeerCodeDraft = ""
            addPeerNoteDraft = ""
            setTransientFeedback("Sent Trust Request.")
            return
        }

        guard let mgr = manager else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if !self.snapshot.isRunning {
                    self.start()
                }
                let req = try await mgr.sendTrustRequest(peerReference: ref, note: noteText)
                self.addPeerCodeDraft = ""
                self.addPeerNoteDraft = ""
                self.showAddPeerModal = false
                self.setTransientFeedback(Self.requestFeedback(req, peer: "\(req.displayName) (\(req.fingerprint))"))
                self.snapshot = await mgr.snapshot()
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private static func requestFeedback(_ request: PendingTrustRequest, peer: String) -> String {
        request.isWaitingToBeSent
            ? "The Trust Request to \(peer) is sent once its keys and a relay are found."
            : "Sent Trust Request to \(peer)."
    }

    func requestDirectoryPeer(_ card: DirectoryPeerCard, customNote: String? = nil) {
        if demoMode {
            setTransientFeedback(card.isPublicOpen
                ? "Connected as Guest to \(card.displayName)."
                : "Sent Trust Request to \(card.displayName).")
            return
        }
        guard let mgr = manager else { return }
        if card.isPublicOpen {
            connectPublicGuest(card, manager: mgr)
            return
        }
        let noteToSend = customNote ?? self.note
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let request = try await mgr.sendTrustRequest(
                    peerID: card.peerID,
                    displayName: card.displayName,
                    zoneName: card.zoneName,
                    note: noteToSend
                )
                self.setTransientFeedback(Self.requestFeedback(request, peer: card.displayName))
                self.snapshot = await mgr.snapshot()
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// Connects to a Public Directory peer and follows the attempt to its end. The manager returns
    /// as soon as the hello is sent, long before the WebRTC link is up, and drops a link that
    /// never comes up without an event.
    private func connectPublicGuest(_ card: DirectoryPeerCard, manager mgr: P2PManager) {
        let peerID = card.peerID
        guard !connectingGuestPeerIDs.contains(peerID),
              snapshot.connectionStates[peerID]?.isConnected != true else { return }
        connectingGuestPeerIDs.insert(peerID)
        appendLog(category: "Peer", target: card.displayName, message: "Connecting as Public Guest (\(card.fingerprint))...")
        setTransientFeedback("Connecting to \(card.displayName)...")
        let generation = lifecycleGeneration
        Task { @MainActor [weak self] in
            defer { self?.connectingGuestPeerIDs.remove(peerID) }
            do {
                try await mgr.connectPublicGuest(peerID: peerID)
            } catch {
                self?.reportConnectionFailure(to: card.displayName, reason: error.localizedDescription)
                return
            }
            let deadline = ContinuousClock.now + Self.guestConnectTimeout
            while ContinuousClock.now < deadline {
                let latest = await mgr.snapshot()
                // Stopping Peer Sharing ends the attempt; that is not a failure to report.
                guard let self, self.lifecycleGeneration == generation else { return }
                if latest.connectionStates[peerID]?.isConnected == true {
                    self.applySnapshot(latest)
                    self.setTransientFeedback("Connected to \(card.displayName).")
                    return
                }
                if case .incompatible(let problem) = latest.connectionStates[peerID] {
                    self.applySnapshot(latest)
                    self.reportConnectionFailure(to: card.displayName, reason: problem.message)
                    return
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
            guard let self, self.lifecycleGeneration == generation else { return }
            self.reportConnectionFailure(
                to: card.displayName,
                reason: "The peer did not answer. It may be offline or behind a firewall."
            )
        }
    }

    private func reportConnectionFailure(to name: String, reason: String) {
        appendLog(category: "Peer", target: name, message: "Could not connect. \(reason)")
        onConnectionFailure?("Could not connect to \u{201C}\(name)\u{201D}.", reason)
    }

    /// Format a peer ID, the 64-digit hash of a peer's public keys, as 16 readable 4-char uppercase groups across 2 lines
    /// so users can verify the full cryptographic identity out-of-band.
    static func formattedFullPublicKey(_ hex: String) -> (line1: String, line2: String) {
        let upper = hex.uppercased()
        var groups: [String] = []
        var idx = upper.startIndex
        while idx < upper.endIndex {
            let next = upper.index(idx, offsetBy: 4, limitedBy: upper.endIndex) ?? upper.endIndex
            groups.append(String(upper[idx..<next]))
            idx = next
        }
        let half = max(1, groups.count / 2)
        return (groups.prefix(half).joined(separator: " "), groups.dropFirst(half).joined(separator: " "))
    }

    func approveRequest(_ req: PendingTrustRequest) {
        let perms = requestDraftPermissions[req.peerID] ?? req.draftPermissions
        if demoMode {
            var trusted = snapshot.trustedPeers
            trusted.insert(TrustedPeerRecord(
                peerID: req.peerID,
                displayName: req.displayName,
                zoneName: req.zoneName,
                note: req.note,
                permissions: perms
            ), at: 0)
            let remaining = snapshot.incomingRequests.filter { $0.peerID != req.peerID }
            snapshot = P2PSnapshot(
                isRunning: snapshot.isRunning, peerID: snapshot.peerID, peerCode: snapshot.peerCode,
                fingerprint: snapshot.fingerprint, virtualNetwork: snapshot.virtualNetwork,
                visibility: snapshot.visibility, connectedRelayCount: snapshot.connectedRelayCount,
                trustedPeers: trusted, incomingRequests: remaining, outgoingRequests: snapshot.outgoingRequests,
                blockedPeers: snapshot.blockedPeers, directoryPeers: snapshot.directoryPeers,
                connectionStates: snapshot.connectionStates, activeAliases: snapshot.activeAliases,
                activeGuestPeerIDs: snapshot.activeGuestPeerIDs
            )
            setTransientFeedback("\(req.displayName) is a trusted peer now.")
            return
        }
        guard let mgr = manager else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await mgr.approveRequest(peerID: req.peerID, permissions: perms)
                self.requestDraftPermissions.removeValue(forKey: req.peerID)
                self.setTransientFeedback("\(req.displayName) is a trusted peer now.")
            } catch {
                self.setTransientFeedback("Could not approve \(req.displayName): \(PlatinumForm.friendlyError(error))")
            }
            self.snapshot = await mgr.snapshot()
        }
    }

    func ignoreRequest(_ req: PendingTrustRequest) {
        if demoMode {
            let remaining = snapshot.incomingRequests.filter { $0.peerID != req.peerID }
            snapshot = P2PSnapshot(
                isRunning: snapshot.isRunning, peerID: snapshot.peerID, peerCode: snapshot.peerCode,
                fingerprint: snapshot.fingerprint, virtualNetwork: snapshot.virtualNetwork,
                visibility: snapshot.visibility, connectedRelayCount: snapshot.connectedRelayCount,
                trustedPeers: snapshot.trustedPeers, incomingRequests: remaining, outgoingRequests: snapshot.outgoingRequests,
                blockedPeers: snapshot.blockedPeers, directoryPeers: snapshot.directoryPeers,
                connectionStates: snapshot.connectionStates, activeAliases: snapshot.activeAliases,
                activeGuestPeerIDs: snapshot.activeGuestPeerIDs
            )
            return
        }
        guard let mgr = manager else { return }
        Task { @MainActor [weak self] in
            await mgr.ignoreRequest(peerID: req.peerID)
            if let self { self.snapshot = await mgr.snapshot() }
        }
    }

    func cancelOutgoing(_ req: PendingTrustRequest) {
        guard let mgr = manager, !demoMode else { return }
        Task { @MainActor [weak self] in
            await mgr.cancelOutgoingRequest(peerID: req.peerID)
            if let self { self.snapshot = await mgr.snapshot() }
        }
    }

    /// Connects to a trusted peer again that the user disconnected.
    func connectPeer(peerID: String, displayName: String) {
        guard let mgr = manager, !demoMode else { return }
        setTransientFeedback("Connecting to \(displayName)...")
        Task { @MainActor [weak self] in
            await mgr.connectPeer(peerID: peerID)
            if let self { self.snapshot = await mgr.snapshot() }
        }
    }

    /// Disconnects a live P2P peer session without revoking trust. A trusted peer stays disconnected until
    /// the user connects it again, or Peer Sharing is started again.
    func disconnectPeer(peerID: String, displayName: String) {
        let label = displayName.isEmpty ? NodeIdentity.fingerprint(forPeerID: peerID) : displayName
        if demoMode {
            var states = snapshot.connectionStates
            states[peerID] = .offline
            let remainingGuests = snapshot.activeGuestPeerIDs.filter { $0 != peerID }
            snapshot = P2PSnapshot(
                isRunning: snapshot.isRunning, peerID: snapshot.peerID, peerCode: snapshot.peerCode,
                fingerprint: snapshot.fingerprint, virtualNetwork: snapshot.virtualNetwork,
                visibility: snapshot.visibility, connectedRelayCount: snapshot.connectedRelayCount,
                trustedPeers: snapshot.trustedPeers, incomingRequests: snapshot.incomingRequests,
                outgoingRequests: snapshot.outgoingRequests, blockedPeers: snapshot.blockedPeers,
                directoryPeers: snapshot.directoryPeers, connectionStates: states,
                activeAliases: snapshot.activeAliases, activeGuestPeerIDs: remainingGuests
            )
            setTransientFeedback("Disconnected \(label).")
            return
        }
        guard let mgr = manager else { return }
        Task { @MainActor [weak self] in
            await mgr.disconnectPeer(peerID: peerID)
            if let self {
                self.setTransientFeedback("Disconnected \(label).")
                self.snapshot = await mgr.snapshot()
            }
        }
    }

    func revokePeer(_ peer: TrustedPeerRecord) {
        if demoMode {
            let remaining = snapshot.trustedPeers.filter { $0.peerID != peer.peerID }
            snapshot = P2PSnapshot(
                isRunning: snapshot.isRunning, peerID: snapshot.peerID, peerCode: snapshot.peerCode,
                fingerprint: snapshot.fingerprint, virtualNetwork: snapshot.virtualNetwork,
                visibility: snapshot.visibility, connectedRelayCount: snapshot.connectedRelayCount,
                trustedPeers: remaining, incomingRequests: snapshot.incomingRequests, outgoingRequests: snapshot.outgoingRequests,
                blockedPeers: snapshot.blockedPeers, directoryPeers: snapshot.directoryPeers,
                connectionStates: snapshot.connectionStates, activeAliases: snapshot.activeAliases,
                activeGuestPeerIDs: snapshot.activeGuestPeerIDs
            )
            return
        }
        guard let mgr = manager else { return }
        Task { @MainActor [weak self] in
            await mgr.revokePeer(peerID: peer.peerID)
            if let self {
                self.setTransientFeedback("Removed \(peer.displayName).")
                self.snapshot = await mgr.snapshot()
            }
        }
    }

    func blockPeer(peerID: String, displayName: String) {
        guard let mgr = manager, !demoMode else { return }
        Task { @MainActor [weak self] in
            await mgr.blockPeer(peerID: peerID, displayName: displayName)
            if let self {
                self.setTransientFeedback("Blocked \(displayName.isEmpty ? NodeIdentity.fingerprint(forPeerID: peerID) : displayName).")
                self.snapshot = await mgr.snapshot()
            }
        }
    }

    func updatePermission(peerID: String, _ mutate: @escaping @Sendable (inout PeerPermissions) -> Void) {
        if demoMode {
            var peers = snapshot.trustedPeers
            if let idx = peers.firstIndex(where: { $0.peerID == peerID }) {
                mutate(&peers[idx].permissions)
                snapshot = P2PSnapshot(
                    isRunning: snapshot.isRunning, peerID: snapshot.peerID, peerCode: snapshot.peerCode,
                    fingerprint: snapshot.fingerprint, virtualNetwork: snapshot.virtualNetwork,
                    visibility: snapshot.visibility, connectedRelayCount: snapshot.connectedRelayCount,
                    trustedPeers: peers, incomingRequests: snapshot.incomingRequests, outgoingRequests: snapshot.outgoingRequests,
                    blockedPeers: snapshot.blockedPeers, directoryPeers: snapshot.directoryPeers,
                    connectionStates: snapshot.connectionStates, activeAliases: snapshot.activeAliases,
                    activeGuestPeerIDs: snapshot.activeGuestPeerIDs
                )
            }
            return
        }
        guard let mgr = manager else { return }
        Task { @MainActor [weak self] in
            await mgr.updatePeerPermissions(peerID: peerID, mutate)
            if let self { self.snapshot = await mgr.snapshot() }
        }
    }

    /// Shows what is now in the trust store after a change made outside this service.
    func refreshSnapshot() {
        guard let mgr = manager, !demoMode else { return }
        Task { @MainActor [weak self] in
            let updated = await mgr.snapshot()
            self?.snapshot = updated
        }
    }

    func setShareOverride(peerID: String, shareName: String, level: AFPShareAccessLevel?) {
        if demoMode {
            var peers = snapshot.trustedPeers
            if let idx = peers.firstIndex(where: { $0.peerID == peerID }) {
                if let level {
                    peers[idx].shareOverrides[shareName] = level
                } else {
                    peers[idx].shareOverrides.removeValue(forKey: shareName)
                }
                snapshot = P2PSnapshot(
                    isRunning: snapshot.isRunning, peerID: snapshot.peerID, peerCode: snapshot.peerCode,
                    fingerprint: snapshot.fingerprint, virtualNetwork: snapshot.virtualNetwork,
                    visibility: snapshot.visibility, connectedRelayCount: snapshot.connectedRelayCount,
                    trustedPeers: peers, incomingRequests: snapshot.incomingRequests, outgoingRequests: snapshot.outgoingRequests,
                    blockedPeers: snapshot.blockedPeers, directoryPeers: snapshot.directoryPeers,
                    connectionStates: snapshot.connectionStates, activeAliases: snapshot.activeAliases,
                    activeGuestPeerIDs: snapshot.activeGuestPeerIDs
                )
            }
            return
        }
        guard let mgr = manager else { return }
        Task { @MainActor [weak self] in
            await mgr.setShareOverride(peerID: peerID, shareName: shareName, level: level)
            if let self { self.snapshot = await mgr.snapshot() }
        }
    }

    // MARK: - Identity Backup / Restore

    func beginExportIdentity() {
        PlatformBridge.chooseSaveURLAsync(title: "Export Peer Identity", defaultName: "AfterTalk-Identity.aftkey") { [weak self] url in
            guard let self, let url else { return }
            self.backupTargetURL = url
            self.backupModalIsImport = false
            self.backupPassphraseDraft = ""
            self.showBackupPassphraseModal = true
        }
    }

    func beginImportIdentity() {
        PlatformBridge.chooseOpenURLsAsync(
            title: "Import Peer Identity",
            prompt: "Import",
            canChooseFiles: true,
            canChooseDirectories: false
        ) { [weak self] urls in
            guard let self, let url = urls.first else { return }
            self.backupTargetURL = url
            self.backupModalIsImport = true
            self.backupPassphraseDraft = ""
            self.showBackupPassphraseModal = true
        }
    }

    func confirmBackupPassphrase() {
        guard let url = backupTargetURL else { return }
        let pass = backupPassphraseDraft
        guard !pass.isEmpty else {
            errorMessage = "Enter a passphrase."
            return
        }
        errorMessage = ""
        do {
            if backupModalIsImport {
                let data = try Data(contentsOf: url)
                let restored = try NodeIdentity.importEncryptedBackup(data, passphrase: pass)
                try restored.save()
                self.identity = restored
                self.identityError = ""
                let wasRunning = snapshot.isRunning || isStarting
                let store = TrustStore()
                let newMgr = makeManager(identity: restored, trustStore: store)
                self.notificationTask?.cancel()
                self.notificationTask = nil
                let oldMgr = self.manager
                self.manager = newMgr
                appleTalkNodeWillStop()
                // The next start waits for this.
                let earlier = lifecycleTask
                let router = attachedRouter
                lifecycleGeneration &+= 1
                lifecycleTask = Task {
                    await earlier?.value
                    await oldMgr?.stop()
                    await newMgr.attachRouter(router)
                }
                self.snapshot = P2PSnapshot(
                    isRunning: false,
                    peerID: restored.peerID,
                    peerCode: restored.peerCode,
                    fingerprint: restored.fingerprint,
                    virtualNetwork: restored.defaultVirtualNetwork,
                    visibility: visibility,
                    trustedPeers: store.trustedPeers,
                    incomingRequests: store.incomingRequests,
                    outgoingRequests: store.outgoingRequests,
                    blockedPeers: store.blockedPeers
                )
                if wasRunning { start() }
                // AppleShare asks the manager it was started with who may see a share.
                onManagerReplaced?()
                setTransientFeedback("Restored identity \(restored.fingerprint).")
            } else if let id = identity {
                let data = try id.exportEncryptedBackup(passphrase: pass)
                try data.writeAtomicallyIfSupported(to: url)
                PlatformBridge.finalizeExportFile(at: url)
                setTransientFeedback("Exported encrypted identity backup to \(url.lastPathComponent).")
            }
            showBackupPassphraseModal = false
            backupPassphraseDraft = ""
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Notifications

    private func handleNotification(_ event: P2PNotificationEvent) {
        switch event {
        case .incomingTrustRequest(let req):
            let noteSuffix = req.note.isEmpty ? "" : " — \"\(req.note)\""
            appendLog(category: "Trust", target: req.displayName, message: "Incoming trust request (\(req.fingerprint))\(noteSuffix)")
            PlatformBridge.postNotification(
                title: "AfterTalk Peer Request",
                body: "\(req.displayName) (\(req.fingerprint)) wants to be a trusted peer\(noteSuffix)"
            )
        case .trustAutoApproved(let peer):
            appendLog(category: "Trust", target: peer.displayName, message: "Auto-approved via one-time invite link (\(peer.fingerprint)).")
            PlatformBridge.postNotification(
                title: "AfterTalk Peer Connected",
                body: "\(peer.displayName) joined via your one-time invite link."
            )
        case .trustAccepted(let peer):
            appendLog(category: "Trust", target: peer.displayName, message: "Trust request approved (\(peer.fingerprint)).")
            PlatformBridge.postNotification(
                title: "AfterTalk Trusted Peer",
                body: "\(peer.displayName) agreed and is a trusted peer now. You can browse their shares."
            )
        case .peerConnected(let peerID, let displayName, let relayed):
            let path = relayed ? "relayed (TURN)" : "direct (ICE)"
            let label = displayName.isEmpty ? NodeIdentity.fingerprint(forPeerID: peerID) : displayName
            appendLog(category: "Peer", target: label, message: "Peer tunnel established (\(path)).")
            onReachablePeersChanged?()
        case .peerDisconnected(let peerID, let displayName):
            let label = displayName.isEmpty ? NodeIdentity.fingerprint(forPeerID: peerID) : displayName
            appendLog(category: "Peer", target: label, message: "Peer disconnected.")
            onReachablePeersChanged?()
        case .peerRevoked(let peerID, let displayName):
            let label = displayName.isEmpty ? NodeIdentity.fingerprint(forPeerID: peerID) : displayName
            appendLog(category: "Trust", target: label, message: "Peer trust revoked.")
        case .peerIncompatible(let peerID, let displayName, let problem):
            // `connectPublicGuest` reports the end of a visit itself.
            guard !connectingGuestPeerIDs.contains(peerID) else { break }
            if snapshot.trustedPeers.contains(where: { $0.peerID == peerID }) {
                appendLog(category: "Peer", target: displayName, message: problem.message)
            } else {
                reportConnectionFailure(to: displayName, reason: problem.message)
            }
        case .snapshotChanged:
            break
        }
    }

    // MARK: - Deterministic Demo Seeding for Visual QA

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
            P2PActivityLogEntry(timestamp: now.addingTimeInterval(-74), category: "Peer", target: "Bob's PowerMac", message: "Peer tunnel established (relayed TURN, 38 ms)."),
            P2PActivityLogEntry(timestamp: now.addingTimeInterval(-195), category: "Peer", target: "Alice's Mac", message: "Peer tunnel established (direct ICE, 14 ms), remapped Net 100–105 to 40000–40005."),
            P2PActivityLogEntry(timestamp: now.addingTimeInterval(-420), category: "Trust", target: "Dave's SE/30", message: "Incoming trust request (4455-6677) — \"Hey! Met on 68kMLA — want to swap System 7 fonts?\""),
            P2PActivityLogEntry(timestamp: now.addingTimeInterval(-912), category: "Relay", target: "wss://relay.snort.social", message: "Connected to signaling relay."),
            P2PActivityLogEntry(timestamp: now.addingTimeInterval(-1838), category: "Relay", target: "wss://nos.lol", message: "Connected to signaling relay."),
            P2PActivityLogEntry(timestamp: now.addingTimeInterval(-1840), category: "Service", target: fp, message: "Peer Sharing started (Discoverable), 3 relays connected."),
        ]
        selectedPeerID = snapshot.trustedPeers.first?.peerID
        selectedDirectoryIndex = 0
    }
}
