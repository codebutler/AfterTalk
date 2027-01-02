// AppState.swift
// AfterTalkGUI
//
// Global application state — supports multiple simultaneous AFP servers,
// volumes, Finder browser windows, Get Info windows, Chooser/Login flows,
// Control Panels, and Utilities.

import Foundation
import RetroProxy
import SwiftImGui
import AfterTalkClient
import AfterTalkDaemon
import AFPProtocol
import AppleTalkCore
import ClassicMacArchives
import CrashReporting
import PAPProtocol
import Shared

/// Active Chooser service tile on the left icon well.
/// Main application state container
@MainActor
final class AppState {
    private static let autoDecodeArchivesDefaultsKey = "AfterTalkGUI.AutoDecodeArchivesOnUpload"
    private static let openMainWindowOnLaunchDefaultsKey = "AfterTalkGUI.OpenMainWindowOnLaunch.v1"
    private static let mainWindowCompactModeDefaultsKey = "AfterTalkGUI.MainWindowCompactMode.v1"
    private static let mainWindowExpandedWidthDefaultsKey = "AfterTalkGUI.MainWindowExpandedWidth.v1"
    private static let mainWindowExpandedHeightDefaultsKey = "AfterTalkGUI.MainWindowExpandedHeight.v1"
    private static let hasCompletedSetupWizardDefaultsKey = "AfterTalkGUI.HasCompletedSetupWizard.v1"
    private static let resumeSetupStepDefaultsKey = "AfterTalkGUI.ResumeSetupWizardStep.v1"
    private static let resumePendingActionDefaultsKey = "AfterTalkGUI.ResumePendingAction.v1"

    // MARK: - Window Visibility State

    /// Unified main "AfterTalk" window visibility (houses top toolbar strip + collapsible Map/Chooser body).
    @State var showMainWindow: Bool = true
    /// Whether the main window draws the dialogs of Network Assistant (`ANAActionModals`). Otherwise
    /// the remote screen windows do.
    var mainWindowShowsANADialogs: Bool {
        showMainWindow && !isMainWindowCompact && remoteHost.sessionMode.remoteSession == nil
    }
    /// Active expanded body view mode inside the main window (`.map` default, or `.chooser`; persisted).
    @State var mainWindowViewMode: MainWindowViewMode = .map
    /// Live camera, selection, and traffic-pulse state for the interactive Network Map view.
    let networkMapState = NetworkMapViewState()
    let gameLobbies = GameLobbyWatcher()
    /// Whether the unified main "AfterTalk" window is Zoom-collapsed to toolbar-only mode (persisted).
    @State var isMainWindowCompact: Bool = false
    /// Saved expanded window dimensions restored whenever un-zooming from compact toolbar mode.
    var mainWindowExpandedSize: ImVec2 = ImVec2(660, 464)
    /// One-shot flag telling `MainWindowScreen` to apply `mainWindowExpandedSize` with `.always` on un-zoom.
    var pendingMainWindowSizeRestore: Bool = false
    @State var showCustomizeToolbar: Bool = false
    /// Persisted set of 1:1 service buttons pinned on the toolbar (and mirrored in the menu bar).
    @State var pinnedToolbarServices: Set<ToolbarServiceButton> = ToolbarServiceButton.defaultPinned
    /// Non-persisted hook used only by automated screenshot QA to open a toolbar popup menu.
    var demoOpenToolbarPopupID: String?
    @State var showSetupWizard: Bool = false
    @State var showAbout: Bool = false
    @State var showUpdateDialog: Bool = false
    var hasCompletedSetupWizard: Bool = false
    /// Whether the saved services were not started at launch because the Setup Assistant opened first.
    var servicesHeldForSetup = false
    /// Bypasses the active-services quit alert when restarting after moving into `/Applications`.
    var skipQuitConfirmationForRelaunch: Bool = false
    /// The app is ending and shows no windows any more.
    var isQuitting = false
    /// Set when the user chose Quit in the transfer alert, until the next `confirmQuit()`.
    var isQuitConfirmed: Bool = false
    let setupWizard = SetupWizardState()
    @State var showWidgetGallery: Bool = false
    @State var showSettings: Bool = false
    @State var selectedSettingsTab: Int32 = 0
    @State var selectedNetworkSettingsTab: Int32 = 0 // 0 = Networks, 1 = TashTalk, 2 = Advanced
    @State var selectedApplicationSettingsTab: Int32 = 0 // 0 = General, 1 = Appearance
    @State var loginItemState: LoginItemState = .disabled
    @State var loginItemError: String = ""
    @State var openMainWindowOnLaunch: Bool = true

    /// True when the unified main window is open and showing the expanded Chooser body.
    var isChooserBodyVisible: Bool {
        showMainWindow && !isMainWindowCompact
    }

    /// True when the unified main window is open and actively displaying the Network Map canvas.
    var isNetworkMapVisible: Bool {
        showMainWindow && !isMainWindowCompact && mainWindowViewMode == .map
    }
    @State var showAppleShareActivity: Bool = false
    @State var showBackupActivity: Bool = false
    @State var showPrinters: Bool = false
    @State var showLaserWriterUtility: Bool = false
    @State var showMountedVolumes: Bool = false
    @State var showAppleTalkTools: Bool = false
    @State var showRouterActivity: Bool = false
    @State var showProgramLinking: Bool = false
    @State var showScriptEditor: Bool = false
    @State var showHelperMonitor: Bool = false
    @State var showP2PActivity: Bool = false
    @State var showRetroProxyLog: Bool = false
    @State var showTimeActivity: Bool = false
    @State var showChatActivity: Bool = false
    /// The room that is selected in the Chooser.
    @State var selectedChatRoomID: String?
    @State var showNetBootActivity: Bool = false
    @State var showARAPActivity: Bool = false
    @State var showMCPActivity: Bool = false
    @State var showMCPAgentInstructions: Bool = false
    let mcpAgentInstructions = MCPAgentInstructionsState()

    // MARK: - Remote Daemon Host & Host Switcher State

    let remoteManagementService: RemoteManagementService
    let remoteHost: RemoteHostController

    /// Fields of the Server Address window, opened from the Chooser's "Server Address..." button.
    let addressDraft = ServerAddressDraft()

    /// When set, the widget gallery captures itself to this path after a few frames.
    var widgetGalleryCapturePath: String?
    var widgetGalleryShouldExit: Bool = false
    var volumeSelectState: VolumeSelectState?

    /// When true, connecting via Chooser/File->"Mount in Finder..." defaults VolumeSelect to macOS Finder.
    var preferFinderDestinationOnNextConnect: Bool = false

    // MARK: - Services (FSKit, File Sharing, Resolver, Helper Monitor)

    /// The name of this computer in all services.
    let computerName = ComputerNameSetting()
    let fskitService = FSKitMountService()
    let fileSharingService = FileSharingService()
    let backupService = BackupService()
    let printSharingService = PrintSharingService()
    let laserWriterUtility = LaserWriterUtilityService()
    let macIPGatewayService = MacIPGatewayService()
    let timeServerService = TimeServerService()
    let chatRoomService = ChatRoomService()
    let netBootService = NetBootSharingService()
    let retroProxyService = RetroProxyService()
    let arapService = ARAPSharingService()
    let helperMonitor = HelperMonitorService()
    let networkInspector = AppleTalkInspectorService()
    let resolverService = AppleTalkResolverService()
    let pingService = AppleTalkPingService()
    let packetMonitor = AppleTalkPacketMonitorService()
    let routerService = AppleTalkRouterService()
    let ppcService = PPCService()
    let scriptEditorService = ScriptEditorService()
    let p2pService = P2PService()
    let mcpService = MCPBridgeService()
    let anaService = ANAService()
    let timbuktuService = TimbuktuService()
    let telemetryClient = TelemetryClient(surface: .gui)
    let updateService = UpdateService()
    private var hasSentLaunchTelemetry: Bool = false
    private var telemetryLaunchTask: Task<Void, Never>?

    // MARK: - Global AppleTalk & Network Settings (AppleTalk Control Panel)

    let links = NetworkLinks()
    /// The networks that all services run on: those that are on in Settings > Network.
    private(set) lazy var serviceNetworks = Self.makeServiceNetworks { [weak self] in self }
    /// Unified AURP peer specs backed by `routerService`'s AURP tunnel ports (single source of truth).
    var aurpPeers: [String] {
        routerService.aurpPeerSpecs
    }
    let appearance = AppearanceSettings()
    @State var autoDecodeArchivesOnUpload: Bool = true
    /// Opt-out anonymous launch telemetry preference (bind Settings checkbox here via ``setTelemetryEnabled(_:)``).
    @State var telemetryEnabled: Bool = true
    /// Opt-out anonymous crash reporting preference (bind Settings checkbox here via ``setCrashReportingEnabled(_:)``).
    @State var crashReportingEnabled: Bool = true

    // MARK: - Chooser State

    @State var selectedChooserService: ChooserServiceKind = .appleShare
    let discovery = ServerDiscovery()
    let chooserServers: ChooserServers
    /// Printers in the Chooser, their status, and printing to them.
    let chooserPrinters = ChooserPrinters()
    @State var selectedRemoteControlHostID: String?
    var hasAutoStartedDiscovery: Bool = false
    /// The AURP tunnel that AppleTalk Tools uses.
    var toolsTunnel: AURPTunnelID?
    /// The server that the user is logging in to, until its volumes are shown or the login ends.
    var pendingLogin: ServerSelection?

    // MARK: - Login State

    let login = LoginController()
    @State var connectionError: String = ""
    @State var errorAlertTitle: String = "The connection could not be made."
    @State var showErrorAlert: Bool = false
    /// Windows waiting for permission to close although a transfer would stop.
    @State var closeDuringTransferPrompt: CloseDuringTransferPrompt?
    var pendingErrorAlerts: [(title: String, message: String)] = []
    // MARK: - Browser State

    @State var browserSessions: [BrowserSession] = []
    @State var diskImageSessions: [DiskImageSession] = []

    // MARK: - Get Info & Connection Info Windows

    var getInfoWindows: [GetInfoEntry] = []
    var connectionInfoWindows: [ConnectionInfoEntry] = []

    /// Clipboard & drag state
    var fileClipboard: FileClipboard?
    var activeDrag: ActiveDragPayload?

    // MARK: - Saved Servers

    let savedServerStore = SavedServerStore()

    // MARK: - Active Connections (multi-server)

    var managedClients: [ObjectIdentifier: AFPClient] = [:]
    var clientContexts: [ObjectIdentifier: ClientConnectionContext] = [:]
    var clientNoticeStates: [ObjectIdentifier: ClientNoticeState] = [:]
    var clientEventTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    /// Windows the user closed that are still finishing, for example removing a half-copied file.
    var closingSessions: [BrowserSession] = []
    var openVolumeTask: Task<Void, Never>?
    var openVolumeGeneration: UInt64 = 0

    // MARK: - Discovery

    #if os(macOS)
    var networkMonitor: DarwinNetworkInterfaceMonitor?
    #endif

    /// True when launched with `--mock` or `AFTERTALK_MOCK=1` for hermetically offline UI iteration.
    let isInteractiveMockMode: Bool

    // MARK: - Init & Preferences

    /// TCP ports that the enabled Retro Proxy, TLS Bridge, AppleShare and LPR services are set to.
    /// MacIP and PPP callers reach only standard ports and these at their gateway address.
    static func serviceTCPPorts(
        proxy: RetroProxyService, sharing: FileSharingService, printing: PrintSharingService
    ) -> [UInt16] {
        var ports: [UInt16] = []
        if proxy.enableHTTPProxy { ports.append(proxy.effectiveHTTPPort) }
        if proxy.enableTLSBridge, RetroProxyService.supportsTLSBridge {
            ports += proxy.tlsRules.filter(\.enabled).map(\.localPort)
        }
        if sharing.enableTCP, let port = UInt16(sharing.tcpPort.trimmingCharacters(in: .whitespaces)) {
            ports.append(port)
        }
        if printing.enableLPR, let port = printing.parsedLPRPort { ports.append(port) }
        return ports.filter { $0 != 0 }
    }

    private var ownServiceTCPPorts: [UInt16] {
        Self.serviceTCPPorts(proxy: retroProxyService, sharing: fileSharingService, printing: printSharingService)
    }

    init(isInteractiveMockMode: Bool = false) {
        self.isInteractiveMockMode = isInteractiveMockMode
        let management = RemoteManagementService()
        remoteManagementService = management
        remoteHost = RemoteHostController(management: management)
        chooserServers = ChooserServers(discovery: discovery, saved: savedServerStore)
        let defaults = UserDefaults.standard
        let computerName = self.computerName
        fileSharingService.computerName = { computerName.name }
        printSharingService.computerName = { computerName.name }
        macIPGatewayService.computerName = { computerName.name }
        timeServerService.computerName = { computerName.name }
        netBootService.computerName = { computerName.name }
        arapService.computerName = { computerName.name }
        anaService.computerName = { computerName.name }
        chatRoomService.computerName = { computerName.name }
        p2pService.computerName = { computerName.name }
        routerService.computerName = { computerName.name }
        computerName.onChange = { [weak self] in self?.p2pService.updateName() }
        macIPGatewayService.hostPortsProvider = { [weak self] in self?.ownServiceTCPPorts ?? [] }
        macIPGatewayService.usesHelper = { [weak self] in self?.shouldUseHelper(forInterface: $0) ?? false }
        arapService.routerProvider = { [weak self] in self?.routerService.activeRouter }
        routerService.onRouterWillStop = { [weak self] in await self?.arapService.followRouter().value }
        arapService.hostPortsProvider = { [weak self] in self?.ownServiceTCPPorts ?? [] }
        timbuktuService.usesHelper = { [weak self] in self?.shouldUseHelper(forInterface: $0) ?? false }
        timbuktuService.confirmReadablePassword = { [weak self] hostName in
            await self?.login.confirmCleartextPassword(serverName: hostName) ?? false
        }
        p2pService.lobbyNetworks = { [weak self] in self?.serviceNetworks }
        chatRoomService.requestLink = { [weak self] id in
            try await self?.requestLobbyLink(id)
        }
        chatRoomService.lobbyAccess = { [weak self] in self?.lobbyAccess ?? .closed("") }
        chatRoomService.peerID = { [weak self] in self?.lobbyPeerID($0) }
        chatRoomService.ownIDs = { [weak self] in self?.ownChatIDs ?? .init() }
        chatRoomService.sendTyping = { [weak self] in await self?.sendLobbyTyping($0, to: $1) }
        chatRoomService.sendFile = { [weak self] in try await self?.sendLobbyFile($0, to: $1, as: $2) }
        chatRoomService.acceptFile = { [weak self] in try await self?.acceptLobbyFile($0) }
        chatRoomService.stopFile = { [weak self] in await self?.stopLobbyFile($0) }
        chatRoomService.isInFront = { [weak self] window in
            guard PlatformBridge.isAppActive, case .chatRoom(let front) = self?._focusedWindow else { return false }
            return front === window
        }
        p2pService.onLobbyMail = { [weak self] in await self?.chatRoomService.follow($0) }
        let showFailure: (String, String) -> Void = { [weak self] title, message in
            self?.showError(title: title, message: message)
        }
        p2pService.onConnectionFailure = showFailure
        anaService.onFailure = showFailure
        timbuktuService.onFailure = showFailure
        addressDraft.tashTalkDevice = links.tashTalkDevice
        links.onChange = { [weak self] scopeChanged in
            if scopeChanged {
                self?.chooserServers.clearSelection()
            }
            self?.restartDiscoveryIfVisible()
            self?.refreshServiceNetworks()
        }
        if defaults.object(forKey: Self.autoDecodeArchivesDefaultsKey) != nil {
            autoDecodeArchivesOnUpload = defaults.bool(forKey: Self.autoDecodeArchivesDefaultsKey)
        }
        if defaults.object(forKey: Self.openMainWindowOnLaunchDefaultsKey) != nil {
            openMainWindowOnLaunch = defaults.bool(forKey: Self.openMainWindowOnLaunchDefaultsKey)
        }
        showMainWindow = openMainWindowOnLaunch

        if defaults.object(forKey: Self.mainWindowCompactModeDefaultsKey) != nil {
            isMainWindowCompact = defaults.bool(forKey: Self.mainWindowCompactModeDefaultsKey)
        }

        let storedW = Float(defaults.double(forKey: Self.mainWindowExpandedWidthDefaultsKey))
        let storedH = Float(defaults.double(forKey: Self.mainWindowExpandedHeightDefaultsKey))
        if storedW >= 580 && storedH >= 380 {
            mainWindowExpandedSize = ImVec2(storedW.rounded(), storedH.rounded())
        }
        mainWindowViewMode = MainWindowViewMode.load(from: defaults)
        pinnedToolbarServices = ToolbarServiceButton.loadPinned(from: defaults)
        loginItemState = PlatformBridge.loginItemState()
        telemetryEnabled = UserDefaultsTelemetryPreferencesStore(defaults: defaults).isTelemetryEnabled
        crashReportingEnabled = UserDefaultsCrashReportingPreferencesStore(defaults: defaults).isCrashReportingEnabled
        hasCompletedSetupWizard = defaults.bool(forKey: Self.hasCompletedSetupWizardDefaultsKey)

        remoteHost.onAdminPageDisconnected = { [weak self] in self?.showMainWindow = false }
        login.host = self
        chooserPrinters.defaultInterface = { [weak self] in self?.links.defaultInterface ?? "" }
        chooserPrinters.usesHelper = { [weak self] in self?.shouldUseHelper(forInterface: $0) ?? false }
        chooserPrinters.onError = { [weak self] in self?.showError(title: $0, message: $1) }

        PlatformBridge.reportFileError = { [weak self] message in
            self?.showError(title: "The operation could not be completed.", message: message)
        }

        discovery.onUpdate = { [weak self] in self?.discoveryDidUpdate() }
        discovery.nbp.countsRoomPeople = { [weak self] in self?.showsChooserChatRooms ?? false }
        discovery.nbp.zonesForMap = { [weak self] in self?.zonesToSearchForNetworkMap }
        links.onInterfacesChanged = { [weak self] in self?.interfacesDidChange() }
        fskitService.onMountedTransportsChanged = { [weak self] in self?.updatePausedTunnels() }

        #if os(macOS)
        // Observe macOS network interface/link changes automatically via SCDynamicStore
        // (disabled in interactive mock mode so real NIC/Bonjour/AppleTalk events never leak in)
        if !isInteractiveMockMode {
            let monitor = DarwinNetworkInterfaceMonitor { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    NetworkInterfaceDisplay.invalidateCache()
                    self.refreshInterfaces()
                }
            }
            monitor.start()
            networkMonitor = monitor
        }
        #endif
    }

    func setAutoDecodeArchivesOnUpload(_ enabled: Bool) {
        guard autoDecodeArchivesOnUpload != enabled else { return }
        autoDecodeArchivesOnUpload = enabled
        UserDefaults.standard.set(enabled, forKey: Self.autoDecodeArchivesDefaultsKey)
    }

    /// Updates the persisted anonymous telemetry opt-out preference.
    ///
    /// Disabling clears the stored random install UUID so re-enabling later starts with a fresh
    /// anonymous ID, and immediately stops the 24-hour heartbeat; re-enabling restarts the
    /// heartbeat if launch telemetry has already initialized.
    func setTelemetryEnabled(_ enabled: Bool) {
        telemetryEnabled = enabled
        var store = UserDefaultsTelemetryPreferencesStore()
        store.isTelemetryEnabled = enabled
        if !enabled {
            store.resetInstallIdentifier()
            telemetryLaunchTask?.cancel()
            telemetryLaunchTask = nil
        }
        let client = telemetryClient
        let shouldStartHeartbeat = enabled && hasSentLaunchTelemetry
        Task.detached(priority: .utility) {
            await client.setEnabled(enabled)
            if enabled {
                if shouldStartHeartbeat {
                    await client.startHeartbeat()
                }
            } else {
                await client.stopHeartbeat()
            }
        }
    }

    /// Updates the persisted anonymous crash reporting opt-out preference.
    ///
    /// Disabling immediately stops the active crash reporter (`SentrySDK.close()` on macOS
    /// or uninstalling POSIX fatal signal handlers on Linux).
    func setCrashReportingEnabled(_ enabled: Bool) {
        crashReportingEnabled = enabled
        let store = UserDefaultsCrashReportingPreferencesStore()
        CrashReportingService.shared.setEnabled(enabled, store: store)
    }

    /// Fires a single non-blocking anonymous launch ping to TelemetryDeck and starts the
    /// 24-hour background heartbeat when permitted by user preference and runtime policy.
    func sendLaunchTelemetryIfNeeded() {
        guard !hasSentLaunchTelemetry else { return }
        hasSentLaunchTelemetry = true
        let client = telemetryClient
        let enabled = telemetryEnabled
        telemetryLaunchTask = Task.detached(priority: .utility) {
            _ = await client.sendAppOpenedIfAllowed()
            guard !Task.isCancelled, enabled else { return }
            await client.startHeartbeat()
        }
    }

    /// Cancels any in-flight launch ping and stops the 24-hour telemetry heartbeat on shutdown.
    func stopTelemetryHeartbeat() {
        telemetryLaunchTask?.cancel()
        telemetryLaunchTask = nil
        let client = telemetryClient
        Task.detached(priority: .utility) {
            await client.stopHeartbeat()
        }
    }

    /// Triggers an interactive update check (Sparkle 2 on signed macOS DMG builds,
    /// or the Platinum Software Update dialog backed by `latest.json` elsewhere).
    func checkForUpdates() {
        #if !AFTERTALK_MAC_APP_STORE
        guard PlatformBridge.supportsSoftwareUpdates else { return }
        updateService.checkForUpdatesInteractive { [weak self] in
            self?.openUpdateDialog()
        }
        #endif
    }

    /// Runs a quiet, 24h-rate-limited background update check on launch for non-Sparkle channels.
    func checkForUpdatesOnLaunchIfNeeded() {
        #if !AFTERTALK_MAC_APP_STORE
        guard PlatformBridge.supportsSoftwareUpdates else { return }
        updateService.checkOnLaunchIfNeeded { [weak self] in
            self?.openUpdateDialog()
        }
        #endif
    }

    // MARK: - First-Time Setup Assistant & Persistent Background Services

    func setOpenMainWindowOnLaunch(_ enabled: Bool) {
        guard openMainWindowOnLaunch != enabled else { return }
        openMainWindowOnLaunch = enabled
        UserDefaults.standard.set(enabled, forKey: Self.openMainWindowOnLaunchDefaultsKey)
    }

    func persistMainWindowExpandedSize() {
        guard mainWindowExpandedSize.x >= 580, mainWindowExpandedSize.y >= 380 else { return }
        let defaults = UserDefaults.standard
        defaults.set(Double(mainWindowExpandedSize.x.rounded()), forKey: Self.mainWindowExpandedWidthDefaultsKey)
        defaults.set(Double(mainWindowExpandedSize.y.rounded()), forKey: Self.mainWindowExpandedHeightDefaultsKey)
    }

    /// Records the live expanded window size during interactive resizing (without writing UserDefaults every frame).
    func recordMainWindowExpandedSize(_ size: ImVec2) {
        guard !isMainWindowCompact, size.x >= 560, size.y >= 340 else { return }
        mainWindowExpandedSize = ImVec2(size.x.rounded(), size.y.rounded())
    }

    /// Switches the unified main "AfterTalk" window between Expanded (toolbar + Chooser) and
    /// Zoom-Collapsed (compact toolbar-only) modes, preserving and restoring the expanded size.
    func setMainWindowCompact(_ compact: Bool, persist: Bool = true) {
        let changed = (isMainWindowCompact != compact)
        if compact {
            if persist && !isMainWindowCompact {
                persistMainWindowExpandedSize()
            }
            isMainWindowCompact = true
            pendingMainWindowSizeRestore = false
            NativeWindowManager.shared.dismissAllPopups()
            discovery.stop()
        } else {
            isMainWindowCompact = false
            pendingMainWindowSizeRestore = true
            NativeWindowManager.shared.dismissAllPopups()
            if showMainWindow {
                ensureChooserDiscoveryActive()
            }
        }
        SetWindowCollapsed.now(AfterTalkWindowID.main, collapsed: false)
        if persist && changed {
            UserDefaults.standard.set(compact, forKey: Self.mainWindowCompactModeDefaultsKey)
        }
    }

    /// Switches the expanded main "AfterTalk" window between the live Network Map and classic Chooser.
    func setMainWindowViewMode(_ mode: MainWindowViewMode, persist: Bool = true) {
        let changed = (mainWindowViewMode != mode)
        mainWindowViewMode = mode
        if persist && changed {
            MainWindowViewMode.save(mode)
        }
        if showMainWindow && !isMainWindowCompact {
            ensureChooserDiscoveryActive()
        }
    }

    /// Switches the Network Map tree orientation between `.topDown` and `.leftToRight`
    /// and persists the choice in `UserDefaults` (`networkMapOrientation`).
    func setNetworkMapOrientation(_ orientation: NetworkMapOrientation, persist: Bool = true) {
        let changed = (networkMapState.orientation != orientation)
        networkMapState.orientation = orientation
        if persist && changed {
            NetworkMapOrientation.save(orientation)
        }
        if changed {
            networkMapState.requestFit()
        }
    }

    /// Opens or closes a zone, a router or the tunnels' item on the Network Map, for this and the next start.
    func setNetworkMapNode(_ nodeID: String, open: Bool, persist: Bool = true) {
        let map = networkMapState
        let before = buildNetworkMapSnapshot()
        guard let node = before.node(withID: nodeID), node.isOpen == !open else { return }
        let oldRect = map.builds.layout(map.orientation).nodes.first { $0.id == nodeID }?.rect
        map.openNodes[nodeID] = open
        if persist && !isInteractiveMockMode { UserDefaults.standard.set(map.openNodes, forKey: NetworkMapViewState.openNodesKey) }

        let snapshot = buildNetworkMapSnapshot()
        let layout = map.builds.layout(map.orientation)
        if let oldRect, let newRect = layout.nodes.first(where: { $0.id == nodeID })?.rect {
            map.settle(afterTogglingNodeAt: oldRect, to: newRect, bounds: layout.bounds)
        }
        if let selected = map.selectedNodeID, snapshot.isHidden(selected) {
            map.selectedNodeID = nodeID
            map.focusedServiceCapability = nil
        }
    }

    /// Opens every closed item that hides a node of the Network Map.
    func revealNetworkMapNode(_ nodeID: String) {
        for ancestor in buildNetworkMapSnapshot().ancestors(of: nodeID).reversed() {
            setNetworkMapNode(ancestor, open: true)
        }
    }

    /// Names the item that holds all AURP tunnels. An empty name brings back "AURP Tunnels".
    func renameNetworkMapTunnelGroup(_ name: String, persist: Bool = true) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        networkMapState.tunnelGroupName = name.isEmpty ? nil : name
        if persist && !isInteractiveMockMode {
            UserDefaults.standard.set(networkMapState.tunnelGroupName, forKey: NetworkMapViewState.tunnelGroupNameKey)
        }
    }

    /// Toggles between Expanded and Zoom-Collapsed (toolbar-only) mode for the main "AfterTalk" window.
    func toggleMainWindowCompactMode() {
        if !showMainWindow {
            showMainWindow = true
            setMainWindowCompact(!isMainWindowCompact)
            SetWindowFocus.now(AfterTalkWindowID.main)
            return
        }
        setMainWindowCompact(!isMainWindowCompact)
        SetWindowFocus.now(AfterTalkWindowID.main)
    }

    func openSetupWizard(hideMainWindows: Bool = false, initialStep: SetupWizardStep = .welcome) {
        setupWizard.prepare(from: self)
        setupWizard.currentStep = initialStep
        if hideMainWindows {
            showMainWindow = false
        }
        showSetupWizard = true
        SetWindowFocus.now(AfterTalkWindowID.setupWizard)
    }

    /// Trigger Helper installation directly when running from `/Applications`, or move AfterTalk
    /// into `/Applications` and restart right back to the same screen to finish installing.
    func installHelperOrMoveToApplications(fromWizard: Bool) {
        guard PlatformBridge.supportsPrivilegedHelper else { return }
        if fskitService.isRunningFromApplications {
            fskitService.registerHelperDaemon()
            return
        }
        moveToApplicationsAndRestart(fromWizard: fromWizard, pendingAction: "installHelper")
    }

    /// Open Finder Driver (FSKit) settings directly when running from `/Applications`, or move
    /// AfterTalk into `/Applications` and restart right back to the same screen.
    func enableFinderDriverOrMoveToApplications(fromWizard: Bool) {
        guard PlatformBridge.supportsPrivilegedHelper else { return }
        if fskitService.isRunningFromApplications {
            fskitService.openSystemExtensionSettings()
            return
        }
        moveToApplicationsAndRestart(fromWizard: fromWizard, pendingAction: "enableDriver")
    }

    /// Move AfterTalk.app into `/Applications` and restart right back to the current screen.
    func moveToApplicationsAndRestart(fromWizard: Bool, pendingAction: String? = nil) {
        guard PlatformBridge.supportsPrivilegedHelper else { return }
        let defaults = UserDefaults.standard
        if fromWizard {
            defaults.set(setupWizard.currentStep.rawValue, forKey: Self.resumeSetupStepDefaultsKey)
            // The page where the name was typed comes before this one and isn't shown again.
            computerName.choose(setupWizard.draft.computerName)
        } else {
            defaults.removeObject(forKey: Self.resumeSetupStepDefaultsKey)
        }
        if let pendingAction {
            defaults.set(pendingAction, forKey: Self.resumePendingActionDefaultsKey)
        } else {
            defaults.removeObject(forKey: Self.resumePendingActionDefaultsKey)
        }
        defaults.synchronize()

        if fskitService.moveToApplicationsAndScheduleRelaunch() {
            skipQuitConfirmationForRelaunch = true
            Application.quit()
        } else {
            defaults.removeObject(forKey: Self.resumeSetupStepDefaultsKey)
            defaults.removeObject(forKey: Self.resumePendingActionDefaultsKey)
        }
    }

    /// Consume any pending move-to-Applications resume state on launch.
    /// Returns the `SetupWizardStep` to reopen if the restart originated from the Setup Assistant.
    func consumePendingApplicationsResume() -> SetupWizardStep? {
        let defaults = UserDefaults.standard
        let pendingAction = defaults.string(forKey: Self.resumePendingActionDefaultsKey)
        let savedStepRaw = defaults.object(forKey: Self.resumeSetupStepDefaultsKey) as? Int
        defaults.removeObject(forKey: Self.resumePendingActionDefaultsKey)
        defaults.removeObject(forKey: Self.resumeSetupStepDefaultsKey)

        if fskitService.isRunningFromApplications, let action = pendingAction {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                guard let self else { return }
                self.fskitService.refreshAll()
                switch action {
                case "installHelper":
                    if self.fskitService.helperStatus != .enabled {
                        self.fskitService.registerHelperDaemon()
                    }
                case "enableDriver":
                    if self.fskitService.extensionStatus != .enabled {
                        self.fskitService.openSystemExtensionSettings()
                    }
                default:
                    break
                }
            }
        }

        if let raw = savedStepRaw, let step = SetupWizardStep(rawValue: raw) {
            return step
        }
        return nil
    }

    /// - Parameter startsLocalServices: False when only a remote host was set up.
    func completeSetupWizard(startsLocalServices: Bool = true) {
        hasCompletedSetupWizard = true
        UserDefaults.standard.set(true, forKey: Self.hasCompletedSetupWizardDefaultsKey)
        showSetupWizard = false
        if case .setupWizard = _focusedWindow {
            _focusedWindow = nil
        }
        if startsLocalServices { startServicesHeldForSetup() }
        openChooserWindow()
    }

    /// Starts the saved services that waited because the Setup Assistant opened at launch.
    func startServicesHeldForSetup() {
        guard servicesHeldForSetup else { return }
        servicesHeldForSetup = false
        startPersistedBackgroundServices()
    }

    /// Starts and stops services on networks that were just turned on or off, or came or went.
    func refreshServiceNetworks() {
        let networks = serviceNetworks
        Task { await networks.refresh() }
    }

    /// Start every background service whose persisted `autoStart` / `isEnabled` state is true.
    func startPersistedBackgroundServices() {
        if ProcessInfo.processInfo.environment["AFTERTALK_MOCK"] == "1"
            || CommandLine.arguments.contains("--mock") {
            return
        }
        if links.interfaces.isEmpty {
            refreshInterfaces()
        }

        // P2P, MCP & Scheduled Backups
        p2pService.startIfEnabled()
        mcpService.startIfEnabled(appState: self)

        // File Sharing (AppleShare)
        if fileSharingService.autoStart && !fileSharingService.isRunning && !fileSharingService.isStarting {
            fileSharingService.start(on: serviceNetworks)
        }

        // Virtual Classic AppleTalk Printers & AirPrint Bridge
        if printSharingService.autoStart && !printSharingService.isRunning && !printSharingService.isStarting {
            printSharingService.start(on: serviceNetworks)
        }
        if printSharingService.autoStartAirPrint && printSharingService.enableAirPrintBridge
            && !printSharingService.isAirPrintRunning && !printSharingService.isAirPrintStarting {
            printSharingService.startAirPrintBridge(on: serviceNetworks)
        }

        // Retro HTTP Proxy & TLS Bridge
        retroProxyService.startIfAutoStartEnabled()

        // Network Time Server
        if timeServerService.autoStart && !timeServerService.isRunning && !timeServerService.isStarting {
            timeServerService.start(on: serviceNetworks)
        }

        // Chat room
        if chatRoomService.autoStart, !chatRoomService.isRunning, !chatRoomService.isStarting {
            startChatRoom()
        }

        // MacIP Gateway
        if macIPGatewayService.autoStart && !macIPGatewayService.isRunning && !macIPGatewayService.isStarting {
            macIPGatewayService.start(on: serviceNetworks)
        }

        // AppleTalk Router
        if routerService.autoStart && !routerService.isRunning && !routerService.isStarting {
            routerService.ensureDefaultPorts(defaultInterface: links.defaultInterface)
            routerService.start()
        }

        // Dial-In (ARAP) Server
        if arapService.autoStart && !arapService.isRunning && !arapService.isStarting {
            arapService.start()
        }

        // NetBoot Server
        if netBootService.autoStart && !netBootService.isRunning && !netBootService.isStarting {
            netBootService.start(on: serviceNetworks)
        }
    }


    // MARK: - Window Focus Storage

    var _focusedSession: BrowserSession?
    var _focusedGetInfo: GetInfoEntry?
    var _focusedWindow: FocusedWindowKind?


    /// Optional override used by automated screenshot capture to preview Linux FUSE UI on macOS.
    var mountUIPlatformOverride: MountPlatformKind? = nil

    var mountUIPlatform: MountPlatformKind {
        mountUIPlatformOverride ?? .current
    }

    var mountLabels: MountPlatformLabels {
        MountPlatformLabels(platform: mountUIPlatform)
    }
    /// Resolve whether to route a connection or discovery socket through AfterTalkHelper (XPC).
    func shouldUseHelper(forInterface interface: String? = nil) -> Bool {
        #if !os(macOS)
        return false
        #else
        guard mountLabels.supportsHelperDaemon && PlatformBridge.supportsPrivilegedHelper else { return false }
        if let iface = interface {
            let lower = iface.lowercased()
            // Peers, LToUDP, AURP, and TashTalk are direct userspace transports; never route through BPF Helper.
            if PeerAppleTalkNode.isPeerInterface(iface)
                || lower.hasPrefix(LToUDPConstants.interfacePrefix)
                || lower.hasPrefix(AURPConstants.interfacePrefix)
                || TashTalkConstants.isTashTalkInterface(iface) {
                return false
            }
        }
        switch links.accessMode {
        case .direct:
            return false
        case .helper:
            return true
        case .automatic:
            guard fskitService.helperStatus.isWorking else { return false }
            if let iface = interface, iface.hasPrefix("vmenet") {
                return false
            }
            return interface != nil
        }
        #endif
    }

    /// The running services that stop when the app quits, as the user knows them.
    var activeBackgroundServiceNames: [String] {
        let services: [(name: String, isRunning: Bool)] = [
            ("AppleShare", fileSharingService.isRunning),
            ("Virtual Printers", printSharingService.isRunning),
            ("AirPrint Bridge", printSharingService.isAirPrintRunning),
            ("MacIP Gateway", macIPGatewayService.isRunning),
            ("Time Server", timeServerService.isRunning),
            ("Chat Room", chatRoomService.isRunning),
            ("NetBoot Server", netBootService.isRunning),
            ("Dial-In Server", arapService.isRunning),
            ("Retro Proxy", retroProxyService.isAnyRunning),
            ("AppleTalk Router", routerService.isRunning),
        ]
        return services.filter(\.isRunning).map(\.name)
    }
}
