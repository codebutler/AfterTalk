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
    private static let schemeDefaultsKey = "AfterTalkGUI.PlatinumSchemeIndex"
    private static let useSystemSchemeDefaultsKey = "AfterTalkGUI.UseSystemAccentScheme"
    private static let appearanceModeDefaultsKey = "AfterTalkGUI.AppearanceMode"
    private static let networkAccessDefaultsKey = "AfterTalkGUI.NetworkAccessMode"
    private static let defaultInterfaceDefaultsKey = "AfterTalkGUI.DefaultInterface"
    private static let browseScopeDefaultsKey = "AfterTalkGUI.BrowseScope"
    private static let localNodeDefaultsKey = "AfterTalkGUI.LocalNode"
    private static let browsingActiveDefaultsKey = "AfterTalkGUI.AppleTalkBrowsingActive"
    private static let addressTransportDefaultsKey = "AfterTalkGUI.ServerAddressTransport"
    private static let enableLToUDPDefaultsKey = "AfterTalkGUI.EnableLToUDP"
    private static let enableTashTalkDefaultsKey = "AfterTalkGUI.EnableTashTalk"
    private static let tashTalkDeviceDefaultsKey = "AfterTalkGUI.TashTalkDevice"
    private static let autoDecodeArchivesDefaultsKey = "AfterTalkGUI.AutoDecodeArchivesOnUpload"
    private static let legacyOpenChooserOnLaunchDefaultsKey = "AfterTalkGUI.OpenChooserOnLaunch"
    private static let legacyOpenToolbarOnLaunchDefaultsKey = "AfterTalkGUI.OpenToolbarOnLaunch"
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
    /// Active expanded body view mode inside the main window (`.map` default, or `.chooser`; persisted).
    @State var mainWindowViewMode: MainWindowViewMode = .map
    /// Live camera, selection, and traffic-pulse state for the interactive Network Map view.
    let networkMapState = NetworkMapViewState()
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
    /// Bypasses the active-services quit alert when restarting after moving into `/Applications`.
    var skipQuitConfirmationForRelaunch: Bool = false
    let setupWizard = SetupWizardState()
    @State var showWidgetGallery: Bool = false
    @State var showSettings: Bool = false
    @State var selectedSettingsTab: Int32 = 0
    @State var selectedNetworkSettingsTab: Int32 = 0 // 0 = Interfaces, 1 = LocalTalk, 2 = Advanced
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
    @State var showNetBootActivity: Bool = false
    @State var showARAPActivity: Bool = false
    @State var showMCPActivity: Bool = false
    @State var showMCPAgentInstructions: Bool = false
    let mcpAgentInstructions = MCPAgentInstructionsState()

    // MARK: - Remote Daemon Host & Host Switcher State

    var hostSessionMode: HostSessionMode = .local
    var savedRemoteHosts: [SavedRemoteHost] = []
    @State var showHostSwitcher: Bool = false
    @State var showAddRemoteHostModal: Bool = false
    @State var hostSwitcherSelectedIndex: Int32 = 0
    @State var hostSwitcherKeyDraft: String = ""
    @State var hostSwitcherShowAdvancedLAN: Bool = false
    @State var hostSwitcherLANURLDraft: String = ""
    @State var hostSwitcherError: String = ""
    var pendingTLSTrustPrompt: PendingTLSTrustPrompt? = nil
    @State var showTrustCertificateDetails: Bool = false
    var pendingTLSTrustOnConnected: (() -> Void)? = nil
    let remoteFolderBrowser = RemoteFolderBrowserState()
    let remoteManagementService = RemoteManagementService()
    #if !os(WASI)
    var activeRemoteAdminClient: RemoteAdminClient? = nil
    #endif

    /// Server Address modal trigger (opened from Chooser's "Server Address..." button)
    @State var showServerAddressModal: Bool = false
    @State var addressDraftTransport: Int32 = ServerAddressTransport.tcp.rawValue
    @State var addressDraftHost: String = ""
    @State var addressDraftPort: String = "548"
    @State var addressDraftInterface: String = ""
    @State var addressDraftAppleTalk: String = ""
    @State var addressDraftLToUDPGroup: String = LToUDPConstants.defaultMulticastGroup
    @State var addressDraftLToUDPPort: String = "\(LToUDPConstants.defaultPort)"
    @State var addressDraftLToUDPTarget: String = ""
    @State var addressDraftAURPPeer: String = ""
    @State var addressDraftAURPTarget: String = ""
    @State var addressDraftTashTalkDevice: String = ""
    @State var addressDraftUseCustomTashTalkPath: Bool = false
    @State var addressDraftTashTalkTarget: String = ""
    @State var addressDraftError: String = ""

    /// When set, the widget gallery captures itself to this path after a few frames.
    var widgetGalleryCapturePath: String?
    var widgetGalleryShouldExit: Bool = false
    var loginServer: ServerSelection?
    var volumeSelectState: VolumeSelectState?

    /// When true, connecting via Chooser/File->"Mount in Finder..." defaults VolumeSelect to macOS Finder.
    var preferFinderDestinationOnNextConnect: Bool = false

    // MARK: - Services (FSKit, File Sharing, Resolver, Helper Monitor)

    let fskitService = FSKitMountService()
    let fileSharingService = FileSharingService()
    let backupService = BackupService()
    let printSharingService = PrintSharingService()
    let laserWriterUtility = LaserWriterUtilityService()
    let macIPGatewayService = MacIPGatewayService()
    let timeServerService = TimeServerService()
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
    let nbpBrowser = NBPBrowseService()
    let bonjourBrowser = BonjourAFPBrowser()
    let slpBrowser = SLPAFPBrowser()

    // MARK: - Global AppleTalk & Network Settings (AppleTalk Control Panel)

    @State var networkAccessMode: Int32 = NetworkAccessMode.automatic.rawValue
    var browseScope: AppleTalkBrowseScope = .automatic
    @State var selectedInterfaceName: String = ""
    @State var nbpZone: String = "*"
    @State var appleTalkBrowsingMode: Int32 = 1  // 1 = Active, 0 = Inactive
    @State var enableLToUDP: Bool = true
    @State var enableTashTalk: Bool = false
    @State var tashTalkDevicePath: String = ""
    @State var useCustomTashTalkPath: Bool = false
    @State var availableSerialDevices: [SerialPortDevice] = []
    /// Unified AURP peer specs backed by `routerService`'s AURP tunnel ports (single source of truth).
    var aurpPeers: [String] {
        routerService.aurpPeerSpecs
    }
    @State var globalLocalNode: String = "1"
    @State var currentSchemeIndex: Int = 10  // Fallback when System variation is off: Lavender (index 10)
    @State var useSystemAccentScheme: Bool = true
    /// Cached Platinum scheme derived from the host OS accent color (Omarchy on Linux, NSColor.controlAccentColor on macOS).
    var systemAccentScheme: PlatinumScheme = PlatinumScheme.fromSystemAccent(rgb: (0x00, 0x7A, 0xFF))
    @State var omarchyThemeAccent: OmarchyThemeAccent? = nil
    @State var appearanceMode: Int32 = AppearanceMode.system.rawValue
    /// Optional CLI / env override for dark mode (e.g. `AFTERTALK_APPEARANCE=dark` or `--dark`).
    var appearanceOverride: AppearanceMode?
    private var appearanceObserverToken: AnyObject?
    @State var autoDecodeArchivesOnUpload: Bool = true
    /// Opt-out anonymous launch telemetry preference (bind Settings checkbox here via ``setTelemetryEnabled(_:)``).
    @State var telemetryEnabled: Bool = true
    /// Opt-out anonymous crash reporting preference (bind Settings checkbox here via ``setCrashReportingEnabled(_:)``).
    @State var crashReportingEnabled: Bool = true

    // MARK: - Chooser State

    @State var selectedChooserService: ChooserServiceKind = .appleShare
    @State var discoveredServers: [DiscoveredServer] = []
    @State var discoveredPrinters: [DiscoveredServer] = []
    @State var bonjourServers: [BonjourAFPServer] = []
    @State var slpServers: [SLPAFPServer] = []
    @State var selectedChooserIndex: Int32 = -1
    var selectedChooserRowID: String?
    @State var selectedPrinterIndex: Int32 = -1
    var selectedPrinterID: String?
    @State var selectedRemoteControlHostID: String?
    @State var selectedPrinterStatus: String = ""
    @State var isQueryingPrinterStatus: Bool = false
    @State var isSendingPrintJob: Bool = false
    @State var printJobStatusText: String = ""
    @State var isDiscovering: Bool = false
    @State var isBonjourDiscovering: Bool = false
    @State var isSLPDiscovering: Bool = false
    @State var discoveryError: String = ""
    @State var availableInterfaces: [String] = []
    var interfaceItems: [NetworkInterfaceItem] = []
    var hasAutoStartedDiscovery: Bool = false

    // MARK: - Login State

    @State var loginMode: Int32 = 1  // 0 = Guest, 1 = Registered User
    @State var username: String = ""
    @State var password: String = ""
    @State var savePassword: Bool = false
    @State var isConnecting: Bool = false
    @State var connectionError: String = ""
    @State var errorAlertTitle: String = "The connection could not be made."
    @State var showErrorAlert: Bool = false
    /// Login waiting for permission to send its password unencrypted.
    @State var cleartextPasswordPrompt: CleartextPasswordPrompt?
    /// Windows waiting for permission to close although a transfer would stop.
    @State var closeDuringTransferPrompt: CloseDuringTransferPrompt?
    var pendingErrorAlerts: [(title: String, message: String)] = []
    @State var connectingServerName: String = ""

    // Classic AppleShare "Change Password..." capability & modal state (FPChangePassword 0x24)
    @State var loginServerSupportsChangePassword: Bool = false
    @State var showChangePasswordModal: Bool = false
    @State var changePasswordOld: String = ""
    @State var changePasswordNew: String = ""
    @State var changePasswordVerify: String = ""
    @State var changePasswordError: String = ""
    @State var changePasswordPromptNote: String = ""
    @State var isChangingPassword: Bool = false
    @State var loginStatusNote: String = ""
    var loginProbeTask: Task<Void, Never>?
    var changePasswordTask: Task<Void, Never>?
    /// Active authenticated/restricted AFPClient kept open when login returns -5041/-5042/-5045.
    var pendingPasswordChangeClient: AFPClient?

    // Pending password remembered across Login -> VolumeSelect for Keychain save
    var pendingVolumePassword: String = ""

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
    var connectTask: Task<Void, Never>?
    var connectGeneration: UInt64 = 0
    var openVolumeTask: Task<Void, Never>?
    var openVolumeGeneration: UInt64 = 0
    var printerStatusTask: Task<Void, Never>?
    var printJobTask: Task<Void, Never>?

    // MARK: - Discovery

    var discoveryTask: Task<Void, Never>?
    var discoveryGeneration: UInt64 = 0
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
        if proxy.enableTLSBridge { ports += proxy.tlsRules.filter(\.enabled).map(\.localPort) }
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
        let defaults = UserDefaults.standard
        if let stored = defaults.object(forKey: Self.schemeDefaultsKey) as? Int,
           stored >= 0, stored < platinumSchemes.count {
            currentSchemeIndex = stored
        }
        #if os(Linux)
        omarchyThemeAccent = OmarchyThemeParser.loadCurrentLinuxAccent()
        #endif
        if defaults.object(forKey: Self.useSystemSchemeDefaultsKey) != nil {
            useSystemAccentScheme = defaults.bool(forKey: Self.useSystemSchemeDefaultsKey)
        } else if defaults.bool(forKey: OmarchyThemeParser.matchAccentUserDefaultsKey) {
            // Migrate legacy Omarchy accent toggle into the unified System variation.
            useSystemAccentScheme = true
        }
        if ProcessInfo.processInfo.environment["AFTERTALK_SCHEME"]?.lowercased() == "system" {
            useSystemAccentScheme = true
        }
        systemAccentScheme = resolveSystemAccentScheme()
        if let storedAppearance = defaults.object(forKey: Self.appearanceModeDefaultsKey) as? Int,
           let mode = AppearanceMode(rawValue: Int32(storedAppearance)) {
            appearanceMode = mode.rawValue
        }
        if let envAppearance = ProcessInfo.processInfo.environment["AFTERTALK_APPEARANCE"]?.lowercased() {
            if envAppearance == "dark" {
                appearanceOverride = .dark
            } else if envAppearance == "light" {
                appearanceOverride = .light
            }
        }
        if let storedAccess = defaults.object(forKey: Self.networkAccessDefaultsKey) as? Int,
           let mode = NetworkAccessMode(rawValue: Int32(storedAccess)) {
            networkAccessMode = mode.rawValue
        }
        if let storedIface = defaults.string(forKey: Self.defaultInterfaceDefaultsKey), !storedIface.isEmpty {
            selectedInterfaceName = storedIface
        }
        browseScope = AppleTalkBrowseScope(persistedValue: defaults.string(forKey: Self.browseScopeDefaultsKey))
        macIPGatewayService.hostPortsProvider = { [weak self] in self?.ownServiceTCPPorts ?? [] }
        arapService.hostPortsProvider = { [weak self] in self?.ownServiceTCPPorts ?? [] }
        if let storedNode = defaults.string(forKey: Self.localNodeDefaultsKey), !storedNode.isEmpty {
            globalLocalNode = storedNode
        }
        // AppleTalk browsing is always active by default now that Chooser no longer exposes an Inactive toggle.
        appleTalkBrowsingMode = 1
        if defaults.object(forKey: Self.enableLToUDPDefaultsKey) != nil {
            enableLToUDP = defaults.bool(forKey: Self.enableLToUDPDefaultsKey)
        }
        if defaults.object(forKey: Self.enableTashTalkDefaultsKey) != nil {
            enableTashTalk = defaults.bool(forKey: Self.enableTashTalkDefaultsKey)
        }
        if let storedSerial = defaults.string(forKey: Self.tashTalkDeviceDefaultsKey) {
            tashTalkDevicePath = storedSerial
            addressDraftTashTalkDevice = storedSerial
        }
        if let storedTx = defaults.object(forKey: Self.addressTransportDefaultsKey) as? Int,
           let tx = ServerAddressTransport(rawValue: Int32(storedTx)) {
            addressDraftTransport = tx.rawValue
        }
        if defaults.object(forKey: Self.autoDecodeArchivesDefaultsKey) != nil {
            autoDecodeArchivesOnUpload = defaults.bool(forKey: Self.autoDecodeArchivesDefaultsKey)
        }
        if defaults.object(forKey: Self.openMainWindowOnLaunchDefaultsKey) != nil {
            openMainWindowOnLaunch = defaults.bool(forKey: Self.openMainWindowOnLaunchDefaultsKey)
        } else if defaults.object(forKey: Self.legacyOpenChooserOnLaunchDefaultsKey) != nil
                    || defaults.object(forKey: Self.legacyOpenToolbarOnLaunchDefaultsKey) != nil {
            let legacyChooser = defaults.object(forKey: Self.legacyOpenChooserOnLaunchDefaultsKey) != nil
                ? defaults.bool(forKey: Self.legacyOpenChooserOnLaunchDefaultsKey)
                : true
            let legacyToolbar = defaults.object(forKey: Self.legacyOpenToolbarOnLaunchDefaultsKey) != nil
                ? defaults.bool(forKey: Self.legacyOpenToolbarOnLaunchDefaultsKey)
                : true
            openMainWindowOnLaunch = legacyChooser || legacyToolbar
        }
        showMainWindow = openMainWindowOnLaunch

        if defaults.object(forKey: Self.mainWindowCompactModeDefaultsKey) != nil {
            isMainWindowCompact = defaults.bool(forKey: Self.mainWindowCompactModeDefaultsKey)
        } else if defaults.object(forKey: Self.legacyOpenChooserOnLaunchDefaultsKey) != nil
                    && defaults.object(forKey: Self.legacyOpenToolbarOnLaunchDefaultsKey) != nil {
            let legacyChooser = defaults.bool(forKey: Self.legacyOpenChooserOnLaunchDefaultsKey)
            let legacyToolbar = defaults.bool(forKey: Self.legacyOpenToolbarOnLaunchDefaultsKey)
            isMainWindowCompact = legacyToolbar && !legacyChooser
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

        PlatformBridge.reportFileError = { [weak self] message in
            self?.showError(title: "The operation could not be completed.", message: message)
        }

        nbpBrowser.onUpdate = { [weak self] in
            guard let self else { return }
            self.discoveredServers = self.nbpBrowser.afpServers
            self.discoveredPrinters = self.nbpBrowser.laserWriters
            self.isDiscovering = self.nbpBrowser.isBrowsing
            self.reconcileChooserSelection()
            self.reconcilePrinterSelection()
        }

        bonjourBrowser.onUpdate = { [weak self] in
            guard let self else { return }
            self.bonjourServers = self.bonjourBrowser.servers
            self.isBonjourDiscovering = self.bonjourBrowser.isBrowsing
            self.reconcileChooserSelection()
        }

        slpBrowser.onUpdate = { [weak self] in
            guard let self else { return }
            self.slpServers = self.slpBrowser.servers
            self.isSLPDiscovering = self.slpBrowser.isBrowsing
            self.reconcileChooserSelection()
        }

        #if os(macOS)
        // Observe macOS network interface/link changes automatically via SCDynamicStore
        // (disabled in interactive mock mode so real NIC/Bonjour/AppleTalk events never leak in)
        if !isInteractiveMockMode {
            let monitor = DarwinNetworkInterfaceMonitor { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let previous = self.availableInterfaces
                    NetworkInterfaceDisplay.invalidateCache()
                    self.refreshInterfaces()
                    if self.availableInterfaces != previous && self.appleTalkBrowsingMode == 1 && self.isChooserBodyVisible {
                        self.restartDiscovery()
                    }
                }
            }
            monitor.start()
            networkMonitor = monitor
        }
        #endif
    }

    func persistAppleTalkPreferences() {
        let defaults = UserDefaults.standard
        defaults.set(Int(networkAccessMode), forKey: Self.networkAccessDefaultsKey)
        defaults.set(browseScope.persistedValue, forKey: Self.browseScopeDefaultsKey)
        if !selectedInterfaceName.isEmpty {
            defaults.set(selectedInterfaceName, forKey: Self.defaultInterfaceDefaultsKey)
        }
        defaults.set(globalLocalNode, forKey: Self.localNodeDefaultsKey)
        defaults.set(appleTalkBrowsingMode == 1, forKey: Self.browsingActiveDefaultsKey)
        defaults.set(enableLToUDP, forKey: Self.enableLToUDPDefaultsKey)
        defaults.set(enableTashTalk, forKey: Self.enableTashTalkDefaultsKey)
        defaults.set(tashTalkDevicePath, forKey: Self.tashTalkDeviceDefaultsKey)
    }

    func persistAddressDraftTransport() {
        UserDefaults.standard.set(Int(addressDraftTransport), forKey: Self.addressTransportDefaultsKey)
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
            if !isMainWindowCompact {
                persistMainWindowExpandedSize()
            }
            isMainWindowCompact = true
            pendingMainWindowSizeRestore = false
            NativeWindowManager.shared.dismissAllPopups()
            stopDiscovery()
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

    func completeSetupWizard() {
        hasCompletedSetupWizard = true
        UserDefaults.standard.set(true, forKey: Self.hasCompletedSetupWizardDefaultsKey)
        showSetupWizard = false
        if case .setupWizard = _focusedWindow {
            _focusedWindow = nil
        }
        openChooserWindow()
    }

    /// Start every background service whose persisted `autoStart` / `isEnabled` state is true.
    func startPersistedBackgroundServices() {
        if ProcessInfo.processInfo.environment["AFTERTALK_MOCK"] == "1"
            || CommandLine.arguments.contains("--mock") {
            return
        }
        if availableInterfaces.isEmpty {
            refreshInterfaces()
        }

        // P2P, MCP & Scheduled Backups
        backupService.attach(appState: self)
        p2pService.startIfEnabled()
        mcpService.startIfEnabled(appState: self)

        // File Sharing (AppleShare)
        if fileSharingService.autoStart && !fileSharingService.isRunning && !fileSharingService.isStarting {
            let iface = fileSharingService.selectedInterface.isEmpty
                ? selectedInterfaceName
                : fileSharingService.selectedInterface
            fileSharingService.start(
                availableInterfaces: availableInterfaces,
                useXPC: shouldUseHelper(forInterface: iface)
            )
        }

        // Virtual Classic AppleTalk Printers & AirPrint Bridge
        let printIfaces = printSharingInterfaces
        if printSharingService.autoStart && !printSharingService.isRunning && !printSharingService.isStarting {
            let iface = (!printSharingService.selectedInterface.isEmpty && printIfaces.contains(printSharingService.selectedInterface))
                ? printSharingService.selectedInterface
                : (selectedInterfaceName.isEmpty ? (printIfaces.first ?? "") : selectedInterfaceName)
            printSharingService.start(
                availableInterfaces: printIfaces,
                useXPC: shouldUseHelper(forInterface: iface)
            )
        }
        if printSharingService.autoStartAirPrint && printSharingService.enableAirPrintBridge
            && !printSharingService.isAirPrintRunning && !printSharingService.isAirPrintStarting {
            let iface = (!printSharingService.airPrintInterface.isEmpty && printIfaces.contains(printSharingService.airPrintInterface))
                ? printSharingService.airPrintInterface
                : (selectedInterfaceName.isEmpty ? (printIfaces.first ?? "") : selectedInterfaceName)
            printSharingService.startAirPrintBridge(
                availableInterfaces: printIfaces,
                useXPC: shouldUseHelper(forInterface: iface)
            )
        }

        // Retro HTTP Proxy & TLS Bridge
        retroProxyService.startIfAutoStartEnabled()

        // Network Time Server
        if timeServerService.autoStart && !timeServerService.isRunning && !timeServerService.isStarting {
            let iface = (!timeServerService.selectedInterface.isEmpty && printIfaces.contains(timeServerService.selectedInterface))
                ? timeServerService.selectedInterface
                : (selectedInterfaceName.isEmpty ? (printIfaces.first ?? "") : selectedInterfaceName)
            timeServerService.start(
                availableInterfaces: printIfaces,
                useXPC: shouldUseHelper(forInterface: iface)
            )
        }

        // MacIP Gateway
        if macIPGatewayService.autoStart && !macIPGatewayService.isRunning && !macIPGatewayService.isStarting {
            let iface = (!macIPGatewayService.selectedInterface.isEmpty && printIfaces.contains(macIPGatewayService.selectedInterface))
                ? macIPGatewayService.selectedInterface
                : (selectedInterfaceName.isEmpty ? (printIfaces.first ?? "") : selectedInterfaceName)
            macIPGatewayService.start(
                availableInterfaces: printIfaces,
                useXPC: shouldUseHelper(forInterface: iface)
            )
        }

        // AppleTalk Router
        if routerService.autoStart && !routerService.isRunning && !routerService.isStarting {
            routerService.ensureDefaultPorts(defaultInterface: selectedInterfaceName)
            routerService.start()
        }

        // Dial-In (ARAP) Server
        if arapService.autoStart && !arapService.isRunning && !arapService.isStarting {
            arapService.start(attachedRouter: routerService.activeRouter)
        }

        // NetBoot Server
        if netBootService.autoStart && !netBootService.isRunning && !netBootService.isStarting {
            netBootService.start()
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
            // LToUDP, AURP, and TashTalk are direct userspace transports; never route through BPF Helper.
            if lower.hasPrefix(LToUDPConstants.interfacePrefix)
                || lower.hasPrefix(AURPConstants.interfacePrefix)
                || TashTalkConstants.isTashTalkInterface(iface) {
                return false
            }
        }
        switch NetworkAccessMode(rawValue: networkAccessMode) ?? .automatic {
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

    var isGlobalLocalNodeValid: Bool {
        let trimmed = globalLocalNode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed) else { return false }
        return value >= 1 && value <= 254
    }

    var parsedGlobalLocalNode: UInt8 {
        let trimmed = globalLocalNode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = UInt8(trimmed), value >= 1, value <= 254 else { return 1 }
        return value
    }

    var hasActiveBackgroundServices: Bool {
        fileSharingService.isRunning || printSharingService.isAnyRunning || macIPGatewayService.isRunning || timeServerService.isRunning || netBootService.isRunning || arapService.isRunning || routerService.isRunning || retroProxyService.isAnyRunning
    }


    // MARK: - Color Scheme & Appearance Persistence

    var currentAppearanceMode: AppearanceMode {
        AppearanceMode(rawValue: appearanceMode) ?? .system
    }

    var effectiveAppearanceMode: AppearanceMode {
        appearanceOverride ?? currentAppearanceMode
    }

    var activeScheme: PlatinumScheme {
        if useSystemAccentScheme {
            return systemAccentScheme
        }
        guard currentSchemeIndex >= 0, currentSchemeIndex < platinumSchemes.count else {
            return platinumSchemes[0]
        }
        return platinumSchemes[currentSchemeIndex]
    }

    private func resolveSystemAccentScheme() -> PlatinumScheme {
        if let accent = omarchyThemeAccent {
            return PlatinumScheme(name: "System", ramp: accent.platinumRamp)
        }
        return PlatinumScheme.fromSystemAccent(rgb: PlatformBridge.systemAccentRGB())
    }

    func selectScheme(_ index: Int) {
        guard index >= 0, index < platinumSchemes.count else { return }
        useSystemAccentScheme = false
        currentSchemeIndex = index
        platinumSchemes[index].apply()
        UserDefaults.standard.set(false, forKey: Self.useSystemSchemeDefaultsKey)
        UserDefaults.standard.set(index, forKey: Self.schemeDefaultsKey)
    }

    func selectSystemAccentScheme() {
        useSystemAccentScheme = true
        systemAccentScheme = resolveSystemAccentScheme()
        systemAccentScheme.apply()
        UserDefaults.standard.set(true, forKey: Self.useSystemSchemeDefaultsKey)
    }

    func refreshOmarchyThemeAccent(applyIfMatched: Bool = true) {
        #if os(Linux)
        omarchyThemeAccent = OmarchyThemeParser.loadCurrentLinuxAccent()
        #endif
        systemAccentScheme = resolveSystemAccentScheme()
        if applyIfMatched && useSystemAccentScheme {
            systemAccentScheme.apply()
        }
    }

    func applyCurrentScheme() {
        systemAccentScheme = resolveSystemAccentScheme()
        if useSystemAccentScheme {
            systemAccentScheme.apply()
            return
        }
        guard currentSchemeIndex >= 0, currentSchemeIndex < platinumSchemes.count else { return }
        platinumSchemes[currentSchemeIndex].apply()
    }

    func selectAppearanceMode(_ mode: AppearanceMode) {
        appearanceOverride = nil
        appearanceMode = mode.rawValue
        UserDefaults.standard.set(Int(mode.rawValue), forKey: Self.appearanceModeDefaultsKey)
        applyCurrentAppearance()
    }

    func applyCurrentAppearance() {
        let effectiveMode = appearanceOverride ?? currentAppearanceMode
        PlatformBridge.applyNativeAppearance(effectiveMode)
        let isDark: Bool
        switch effectiveMode {
        case .system:
            isDark = PlatformBridge.systemPrefersDarkMode()
        case .light:
            isDark = false
        case .dark:
            isDark = true
        }
        PlatinumSetDarkMode(isDark)
    }

    func startObservingSystemAppearance() {
        guard appearanceObserverToken == nil else { return }
        appearanceObserverToken = PlatformBridge.observeSystemAppearanceChanges { [weak self] in
            guard let self else { return }
            self.systemAccentScheme = self.resolveSystemAccentScheme()
            if self.useSystemAccentScheme {
                self.systemAccentScheme.apply()
            }
            if self.appearanceOverride == nil && self.currentAppearanceMode == .system {
                self.applyCurrentAppearance()
            }
        }
    }

}
