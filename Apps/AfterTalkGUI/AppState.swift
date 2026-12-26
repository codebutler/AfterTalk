// AppState.swift
// AfterTalkGUI
//
// Global application state — supports multiple simultaneous AFP servers,
// volumes, Finder browser windows, Get Info windows, Chooser/Login flows,
// Control Panels, and Utilities.

import Foundation
import SwiftImGui
import AfterTalkClient
import AFPProtocol
import AppleTalkCore
import ClassicMacArchives
import PAPProtocol
import Shared

/// Active Chooser service tile on the left icon well.
enum ChooserServiceKind: Int32, CaseIterable {
    case appleShare = 0
    case laserWriter = 1
}

/// Global network access mode for AppleTalk and AFP connections (configured in AppleTalk Control Panel).
enum NetworkAccessMode: Int32, CaseIterable {
    case automatic = 0
    case direct = 1
    case helper = 2

    var label: String {
        switch self {
        case .automatic: return "Automatic"
        case .direct: return "Direct"
        case .helper: return "AfterTalk Helper"
        }
    }
}

/// Transport mode inside the Server Address dialog.
enum ServerAddressTransport: Int32, CaseIterable {
    case tcp = 0
    case appleTalk = 1
    case ltoUDP = 2
    case aurp = 3
    case tashTalk = 4
}

/// A unified row inside the Chooser's server list.
enum ChooserServerRow {
    case sectionHeader(String)
    case discovered(DiscoveredServer)
    case bonjour(BonjourAFPServer)
    case slp(SLPAFPServer)
    case saved(SavedServer)

    var stableID: String {
        switch self {
        case .sectionHeader(let title):
            return "section:\(title)"
        case .discovered(let s):
            return "disc:\(s.id)"
        case .bonjour(let b):
            return "bonjour:\(b.id)"
        case .slp(let s):
            return "slp:\(s.id)"
        case .saved(let s):
            return "saved:\(s.key)"
        }
    }

    var isSelectable: Bool {
        switch self {
        case .sectionHeader: return false
        case .discovered(let s): return !s.isUnavailable
        case .bonjour(let b): return b.hasCompatibleUAM
        case .slp(let s): return s.hasCompatibleUAM
        case .saved: return true
        }
    }

    var liveDisplayName: String? {
        switch self {
        case .sectionHeader, .saved: return nil
        case .discovered(let s): return s.displayName
        case .bonjour(let b): return b.displayName
        case .slp(let s): return s.displayName
        }
    }
}

/// A server selected for connection
struct ServerSelection {
    enum Transport {
        case etherTalk(interface: String, address: AppleTalkAddress)
        case ltoUDP(group: String, port: UInt16, address: AppleTalkAddress)
        case tashTalk(device: String, address: AppleTalkAddress)
        case aurp(peerHost: String, peerPort: UInt16, localPort: UInt16, address: AppleTalkAddress)
        case tcp(host: String, port: UInt16)
    }

    let name: String
    let transport: Transport
    let bonjourName: String?

    init(name: String, transport: Transport, bonjourName: String? = nil) {
        self.name = name
        self.transport = transport
        self.bonjourName = bonjourName
    }

    var subtitle: String {
        switch transport {
        case .tcp(let host, let port):
            let hostStr = port == 548 ? host : "\(host):\(port)"
            return "\(hostStr) · TCP/IP"
        case .etherTalk(let iface, let addr):
            return "\(addr.network).\(addr.node).\(addr.socket) · AppleTalk (\(iface))"
        case .ltoUDP(let group, let port, let addr):
            return "\(addr.network).\(addr.node).\(addr.socket) · LToUDP (\(group):\(port))"
        case .tashTalk(let device, let addr):
            let short = TashTalkConstants.shortDeviceName(for: device)
            return "\(addr.network).\(addr.node).\(addr.socket) · TashTalk (\(short))"
        case .aurp(let peerHost, let peerPort, _, let addr):
            return "\(addr.network).\(addr.node).\(addr.socket) · AURP (\(peerHost):\(peerPort))"
        }
    }
}

/// Connection metadata tracked per AFPClient for FSKit mounting
struct ClientConnectionContext {
    let selection: ServerSelection
    let username: String
    let password: String
    let isGuest: Bool
    let savePassword: Bool
}

/// State for an open Volume Selection window bound to an authenticated AFPClient
@MainActor
final class VolumeSelectState {
    let client: AFPClient
    let serverName: String
    let machineType: String
    let selection: ServerSelection
    let username: String
    let password: String
    let isGuest: Bool
    let savePassword: Bool
    @State var volumes: [(name: String, hasPassword: Bool)]
    @State var selectedVolumeIndex: Int32
    @State var volumePassword: String
    @State var openDestination: Int32  // 0 = AfterTalk, 1 = macOS Finder
    @State var openReadOnly: Bool
    @State var isLoadingVolumes: Bool = false
    @State var error: String = ""
    @State var isOpen: Bool = true

    init(
        client: AFPClient,
        serverName: String,
        machineType: String,
        selection: ServerSelection,
        username: String = "",
        password: String = "",
        isGuest: Bool = true,
        savePassword: Bool = false,
        volumes: [(name: String, hasPassword: Bool)],
        selectedVolumeIndex: Int32,
        volumePassword: String,
        openDestination: Int32 = 0,
        openReadOnly: Bool = false
    ) {
        self.client = client
        self.serverName = serverName
        self.machineType = machineType
        self.selection = selection
        self.username = username
        self.password = password
        self.isGuest = isGuest
        self.savePassword = savePassword
        self.volumes = volumes
        self.selectedVolumeIndex = selectedVolumeIndex
        self.volumePassword = volumePassword
        self.openDestination = openDestination
        self.openReadOnly = openReadOnly
    }
}

/// Clipboard contents for server-side Copy / Paste between Finder windows
@MainActor
struct FileClipboard {
    let client: AFPClient
    let volumeID: UInt16
    let sourceDirectoryID: UInt32
    let items: [AFPFileInfo]
}

/// Active cross-window drag payload for dragging items across open Finder windows
@MainActor
struct ActiveDragPayload {
    let sourceSession: BrowserSession
    let sourceDirectoryID: UInt32
    let items: [AFPFileInfo]
}

/// Tracks which top-level window was most recently focused (for Cmd+W and menu scoping)
enum FocusedWindowKind {
    case toolbar
    case chooser
    case serverAddress
    case login
    case volumeSelect
    case browser(BrowserSession)
    case diskImage(DiskImageSession)
    case diskImageContentViewer(DiskImageSession)
    case diskImageResourceViewer(DiskImageSession)
    case textViewer(BrowserSession)
    case resourceViewer(BrowserSession)
    case getInfo(GetInfoEntry)
    case connectionInfo(ConnectionInfoEntry)
    case errorAlert
    case widgetGallery
    case settings
    case appleShareActivity
    case mountedVolumes
    case appleTalkTools
    case appleTalkRouter
    case helperMonitor
    case peers
    case retroProxyLog
}

/// Stable ImGui window IDs so renaming visible titles never breaks focus routing
enum AfterTalkWindowID {
    static let toolbar = "###toolbar"
    static let chooser = "###chooser"
    static let serverAddress = "###server_address"
    static let login = "###login_dialog"
    static let volumeSelect = "###volume_select"
    static let settings = "###settings"
    static let appleShareActivity = "###appleshare_activity"
    static let mountedVolumes = "###mounted_volumes"
    static let appleTalkTools = "###appletalk_tools"
    static let appleTalkRouter = "###appletalk_router"
    static let helperMonitor = "###helper_monitor"
    static let peers = "###peers"
    static let retroProxyLog = "###retro_proxy_log"
}

/// Main application state container
@MainActor
final class AppState {
    private static let schemeDefaultsKey = "AfterTalkGUI.PlatinumSchemeIndex"
    private static let networkAccessDefaultsKey = "AfterTalkGUI.NetworkAccessMode"
    private static let defaultInterfaceDefaultsKey = "AfterTalkGUI.DefaultInterface"
    private static let browseScopeDefaultsKey = "AfterTalkGUI.BrowseScope"
    private static let localNodeDefaultsKey = "AfterTalkGUI.LocalNode"
    private static let browsingActiveDefaultsKey = "AfterTalkGUI.AppleTalkBrowsingActive"
    private static let addressTransportDefaultsKey = "AfterTalkGUI.ServerAddressTransport"
    private static let enableLToUDPDefaultsKey = "AfterTalkGUI.EnableLToUDP"
    private static let enableTashTalkDefaultsKey = "AfterTalkGUI.EnableTashTalk"
    private static let tashTalkDeviceDefaultsKey = "AfterTalkGUI.TashTalkDevice"
    private static let aurpPeersDefaultsKey = "AfterTalkGUI.AURPPeers"
    private static let autoDecodeArchivesDefaultsKey = "AfterTalkGUI.AutoDecodeArchivesOnUpload"

    // MARK: - Window Visibility State

    @State var showToolbar: Bool = true
    /// Non-persisted hook used only by automated screenshot QA to open a toolbar popup menu.
    var demoOpenToolbarPopupID: String?
    @State var showChooser: Bool = true
    @State var showWidgetGallery: Bool = false
    @State var showSettings: Bool = false
    @State var selectedSettingsTab: Int32 = 0
    @State var showAppleTalkTashTalkSection: Bool = false
    @State var showAppleTalkAURPSection: Bool = false
    @State var showAppleTalkAdvancedSection: Bool = false
    @State var showAppleShareActivity: Bool = false
    @State var showMountedVolumes: Bool = false
    @State var showAppleTalkTools: Bool = false
    @State var showAppleTalkRouter: Bool = false
    @State var showHelperMonitor: Bool = false
    @State var showPeers: Bool = false
    @State var showRetroProxyLog: Bool = false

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
    let printSharingService = PrintSharingService()
    let macIPGatewayService = MacIPGatewayService()
    let timeServerService = TimeServerService()
    let retroProxyService = RetroProxyService()
    let helperMonitor = HelperMonitorService()
    let networkInspector = AppleTalkInspectorService()
    let resolverService = AppleTalkResolverService()
    let pingService = AppleTalkPingService()
    let packetMonitor = AppleTalkPacketMonitorService()
    let routerService = AppleTalkRouterService()
    let p2pService = P2PService()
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
    @State var availableSerialDevices: [SerialPortDevice] = []
    @State var aurpPeers: [String] = []
    @State var aurpPeerDraft: String = ""
    @State var selectedAURPPeerIndex: Int32 = -1
    @State var globalLocalNode: String = "1"
    @State var currentSchemeIndex: Int = 10  // Default: Lavender (index 10 in platinumSchemes)
    @State var autoDecodeArchivesOnUpload: Bool = true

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
    private var pendingErrorAlerts: [(title: String, message: String)] = []
    @State var connectingServerName: String = ""

    // Pending password remembered across Login -> VolumeSelect for Keychain save
    private var pendingVolumePassword: String = ""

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

    private var managedClients: [ObjectIdentifier: AFPClient] = [:]
    private var clientContexts: [ObjectIdentifier: ClientConnectionContext] = [:]
    var clientNoticeStates: [ObjectIdentifier: ClientNoticeState] = [:]
    private var clientEventTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var connectTask: Task<Void, Never>?
    private var openVolumeTask: Task<Void, Never>?
    private var printerStatusTask: Task<Void, Never>?
    private var printJobTask: Task<Void, Never>?

    // MARK: - Discovery

    var discoveryTask: Task<Void, Never>?
    private var discoveryGeneration: UInt64 = 0
    #if os(macOS)
    private var networkMonitor: DarwinNetworkInterfaceMonitor?
    #endif

    // MARK: - Init & Preferences

    init() {
        let defaults = UserDefaults.standard
        if let stored = defaults.object(forKey: Self.schemeDefaultsKey) as? Int,
           stored >= 0, stored < platinumSchemes.count {
            currentSchemeIndex = stored
        }
        if let storedAccess = defaults.object(forKey: Self.networkAccessDefaultsKey) as? Int,
           let mode = NetworkAccessMode(rawValue: Int32(storedAccess)) {
            networkAccessMode = mode.rawValue
        }
        if let storedIface = defaults.string(forKey: Self.defaultInterfaceDefaultsKey), !storedIface.isEmpty {
            selectedInterfaceName = storedIface
        }
        browseScope = AppleTalkBrowseScope(persistedValue: defaults.string(forKey: Self.browseScopeDefaultsKey))
        if let storedNode = defaults.string(forKey: Self.localNodeDefaultsKey), !storedNode.isEmpty {
            globalLocalNode = storedNode
        }
        if defaults.object(forKey: Self.browsingActiveDefaultsKey) != nil {
            appleTalkBrowsingMode = defaults.bool(forKey: Self.browsingActiveDefaultsKey) ? 1 : 0
        }
        if defaults.object(forKey: Self.enableLToUDPDefaultsKey) != nil {
            enableLToUDP = defaults.bool(forKey: Self.enableLToUDPDefaultsKey)
        }
        if defaults.object(forKey: Self.enableTashTalkDefaultsKey) != nil {
            enableTashTalk = defaults.bool(forKey: Self.enableTashTalkDefaultsKey)
            if enableTashTalk { showAppleTalkTashTalkSection = true }
        }
        if let storedSerial = defaults.string(forKey: Self.tashTalkDeviceDefaultsKey) {
            tashTalkDevicePath = storedSerial
            addressDraftTashTalkDevice = storedSerial
        }
        if let storedPeers = defaults.stringArray(forKey: Self.aurpPeersDefaultsKey) {
            aurpPeers = storedPeers
            selectedAURPPeerIndex = storedPeers.isEmpty ? -1 : 0
        }
        if let storedTx = defaults.object(forKey: Self.addressTransportDefaultsKey) as? Int,
           let tx = ServerAddressTransport(rawValue: Int32(storedTx)) {
            addressDraftTransport = tx.rawValue
        }
        if defaults.object(forKey: Self.autoDecodeArchivesDefaultsKey) != nil {
            autoDecodeArchivesOnUpload = defaults.bool(forKey: Self.autoDecodeArchivesDefaultsKey)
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
        let monitor = DarwinNetworkInterfaceMonitor { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let previous = self.availableInterfaces
                NetworkInterfaceDisplay.invalidateCache()
                self.refreshInterfaces()
                if self.availableInterfaces != previous && self.appleTalkBrowsingMode == 1 && self.showChooser {
                    self.restartDiscovery()
                }
            }
        }
        monitor.start()
        networkMonitor = monitor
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
        defaults.set(aurpPeers, forKey: Self.aurpPeersDefaultsKey)
    }

    func persistAddressDraftTransport() {
        UserDefaults.standard.set(Int(addressDraftTransport), forKey: Self.addressTransportDefaultsKey)
    }

    func setAutoDecodeArchivesOnUpload(_ enabled: Bool) {
        autoDecodeArchivesOnUpload = enabled
        UserDefaults.standard.set(enabled, forKey: Self.autoDecodeArchivesDefaultsKey)
    }

    // MARK: - HFS Disk Image Browsing

    func openDiskImage(volume: HFSVolume, sourceName: String, sourceLocation: String) {
        let session = DiskImageSession(
            volume: volume,
            sourceName: sourceName,
            sourceLocation: sourceLocation
        )
        session.onError = { [weak self] msg in
            self?.showError(title: "Disk Image Error", message: msg)
        }
        diskImageSessions.append(session)
        SetWindowFocus.now("###diskimage_\(session.id)")
    }

    func openLocalDiskImage(url: URL) {
        do {
            let data = try Data(contentsOf: url)
            let volume = try HFSVolume.parse(data)
            openDiskImage(volume: volume, sourceName: url.lastPathComponent, sourceLocation: url.deletingLastPathComponent().path)
        } catch {
            showError(title: "Could Not Open Disk Image \"\(url.lastPathComponent)\"", message: error.localizedDescription)
        }
    }

    func handleClosedDiskImages(_ closed: [DiskImageSession]) {
        for session in closed {
            switch _focusedWindow {
            case .diskImage(let focused) where focused === session,
                 .diskImageContentViewer(let focused) where focused === session,
                 .diskImageResourceViewer(let focused) where focused === session:
                _focusedWindow = nil
            default:
                break
            }
            session.close()
        }
    }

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
        guard mountLabels.supportsHelperDaemon else { return false }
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
        fileSharingService.isRunning || printSharingService.isRunning || macIPGatewayService.isRunning || timeServerService.isRunning || routerService.isRunning || retroProxyService.isAnyRunning
    }

    // MARK: - Unified Chooser Server List

    var chooserRows: [ChooserServerRow] {
        let bonjour = bonjourServers
        let slp = slpServers
        let discovered = discoveredServers

        // Deduplicate SLP servers against live Bonjour servers, preferring Bonjour when both
        // advertise the same endpoint, ServerSignature, or server name.
        let survivingSLP = slp.filter { s in
            !bonjour.contains { b in
                if let bSig = b.serverSignature, !bSig.isEmpty,
                   let sSig = s.serverSignature, !sSig.isEmpty {
                    return bSig == sSig
                }
                if let bHost = b.resolvedHost, !bHost.isEmpty,
                   bHost.caseInsensitiveCompare(s.host) == .orderedSame,
                   b.port == s.port {
                    return true
                }
                if b.displayName.caseInsensitiveCompare(s.displayName) == .orderedSame {
                    return true
                }
                return false
            }
        }

        // Deduplicate NBP AFPServer rows against live Bonjour and SLP servers, preferring TCP/IP.
        // When both report a ServerSignature, compare signatures directly so two distinct servers
        // sharing a name stay separate (and receive transport suffixes); otherwise match by name.
        let survivingNBP = discovered.filter { disc in
            let matchedBonjour = bonjour.contains { b in
                if let bSig = b.serverSignature, !bSig.isEmpty,
                   let dSig = disc.serverSignature, !dSig.isEmpty {
                    return bSig == dSig
                }
                if b.displayName.caseInsensitiveCompare(disc.displayName) == .orderedSame {
                    return true
                }
                if b.serviceName.caseInsensitiveCompare(disc.displayName) == .orderedSame {
                    return true
                }
                return false
            }
            if matchedBonjour { return false }

            let matchedSLP = survivingSLP.contains { s in
                if let sSig = s.serverSignature, !sSig.isEmpty,
                   let dSig = disc.serverSignature, !dSig.isEmpty {
                    return sSig == dSig
                }
                if s.displayName.caseInsensitiveCompare(disc.displayName) == .orderedSame {
                    return true
                }
                if s.serviceName.caseInsensitiveCompare(disc.displayName) == .orderedSame {
                    return true
                }
                return false
            }
            return !matchedSLP
        }

        var liveRows: [ChooserServerRow] = []
        liveRows.reserveCapacity(bonjour.count + survivingSLP.count + survivingNBP.count)
        for srv in bonjour {
            liveRows.append(.bonjour(srv))
        }
        for srv in survivingSLP {
            liveRows.append(.slp(srv))
        }
        for srv in survivingNBP {
            liveRows.append(.discovered(srv))
        }
        liveRows.sort { a, b in
            let nameA = a.liveDisplayName ?? ""
            let nameB = b.liveDisplayName ?? ""
            let cmp = nameA.localizedCaseInsensitiveCompare(nameB)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            // Prefer Bonjour -> SLP -> AppleTalk when names match
            func rank(_ row: ChooserServerRow) -> Int {
                switch row {
                case .bonjour: return 0
                case .slp: return 1
                case .discovered: return 2
                default: return 3
                }
            }
            let rA = rank(a)
            let rB = rank(b)
            if rA != rB { return rA < rB }
            return a.stableID < b.stableID
        }

        let savedOnly = savedServerStore.servers.filter { saved in
            switch saved.transportType {
            case "ethertalk":
                return !discovered.contains { disc in
                    let discAddr = "\(disc.network).\(disc.node).\(disc.socket)"
                    let nameMatches = disc.displayName.caseInsensitiveCompare(saved.name) == .orderedSame
                    let addrMatches = discAddr == saved.host
                    let ifaceMatches = saved.interface == nil || disc.interface.isEmpty || saved.interface == disc.interface
                    return (nameMatches || addrMatches) && ifaceMatches
                }
            case "tcp":
                return !bonjour.contains { bonjourServer($0, matchesSaved: saved) }
                    && !survivingSLP.contains { slpServer($0, matchesSaved: saved) }
            default:
                return true
            }
        }

        var rows: [ChooserServerRow] = []
        rows.reserveCapacity(liveRows.count + savedOnly.count + 2)
        if !liveRows.isEmpty {
            rows.append(.sectionHeader("On Network"))
            rows.append(contentsOf: liveRows)
        }
        if !savedOnly.isEmpty {
            rows.append(.sectionHeader("Saved Servers"))
            for saved in savedOnly {
                rows.append(.saved(saved))
            }
        }
        return rows
    }

    private func slpServer(_ slp: SLPAFPServer, matchesSaved saved: SavedServer) -> Bool {
        guard saved.transportType == "tcp" else { return false }
        if saved.host.caseInsensitiveCompare(slp.host) == .orderedSame && saved.port == slp.port {
            return true
        }
        if saved.name.caseInsensitiveCompare(slp.displayName) == .orderedSame {
            return true
        }
        if saved.name.caseInsensitiveCompare(slp.serviceName) == .orderedSame {
            return true
        }
        return false
    }

    private func bonjourServer(_ bonjour: BonjourAFPServer, matchesSaved saved: SavedServer) -> Bool {
        guard saved.transportType == "tcp" else { return false }
        if let bn = saved.bonjourName, !bn.isEmpty,
           bn.caseInsensitiveCompare(bonjour.serviceName) == .orderedSame {
            return true
        }
        if let host = bonjour.resolvedHost, !host.isEmpty,
           saved.host.caseInsensitiveCompare(host) == .orderedSame,
           saved.port == bonjour.port {
            return true
        }
        if saved.name.caseInsensitiveCompare(bonjour.displayName) == .orderedSame {
            return true
        }
        if saved.name.caseInsensitiveCompare(bonjour.serviceName) == .orderedSame {
            return true
        }
        return false
    }

    var selectedChooserRow: ChooserServerRow? {
        let rows = chooserRows
        let idx = Int(selectedChooserIndex)
        guard idx >= 0, idx < rows.count else { return nil }
        let row = rows[idx]
        return row.isSelectable ? row : nil
    }

    func syncChooserSelectionIDFromIndex() {
        let rows = chooserRows
        let idx = Int(selectedChooserIndex)
        if idx >= 0, idx < rows.count, rows[idx].isSelectable {
            selectedChooserRowID = rows[idx].stableID
        } else {
            selectedChooserRowID = nil
            selectedChooserIndex = -1
        }
    }

    func reconcileChooserSelection() {
        let rows = chooserRows
        if let targetID = selectedChooserRowID,
           let newIdx = rows.firstIndex(where: { $0.stableID == targetID && $0.isSelectable }) {
            selectedChooserIndex = Int32(newIdx)
        } else {
            selectedChooserRowID = nil
            selectedChooserIndex = -1
        }
    }

    // MARK: - Chooser LaserWriter / PAP Printing

    var selectedPrinter: DiscoveredServer? {
        let idx = Int(selectedPrinterIndex)
        guard idx >= 0, idx < discoveredPrinters.count else { return nil }
        return discoveredPrinters[idx]
    }

    func selectChooserService(_ service: ChooserServiceKind) {
        guard selectedChooserService != service else { return }
        selectedChooserService = service
        if service == .laserWriter {
            reconcilePrinterSelection()
            if selectedPrinter != nil && selectedPrinterStatus.isEmpty && !isQueryingPrinterStatus {
                refreshSelectedPrinterStatus()
            }
        }
    }

    func selectPrinter(at index: Int32) {
        let i = Int(index)
        guard i >= 0, i < discoveredPrinters.count else {
            selectedPrinterIndex = -1
            selectedPrinterID = nil
            selectedPrinterStatus = ""
            printerStatusTask?.cancel()
            printerStatusTask = nil
            isQueryingPrinterStatus = false
            return
        }
        let printer = discoveredPrinters[i]
        let changed = (selectedPrinterID != printer.id)
        selectedPrinterIndex = index
        selectedPrinterID = printer.id
        if changed {
            selectedPrinterStatus = ""
            refreshSelectedPrinterStatus()
        }
    }

    func reconcilePrinterSelection() {
        if let targetID = selectedPrinterID,
           let newIdx = discoveredPrinters.firstIndex(where: { $0.id == targetID }) {
            selectedPrinterIndex = Int32(newIdx)
        } else {
            selectedPrinterID = nil
            selectedPrinterIndex = -1
            selectedPrinterStatus = ""
        }
    }

    private func makeDatagramIO(forInterface iface: String, replySocket: UInt8, useXPC: Bool) -> AppleTalkDatagramIO {
        if TashTalkConstants.isTashTalkInterface(iface),
           let devPath = TashTalkConstants.parseSpec(iface) {
            return TashTalkService(devicePath: devPath)
        }
        if iface.lowercased().hasPrefix(LToUDPConstants.interfacePrefix) {
            let parsed = LToUDPConstants.parseSpec(iface)
            return LToUDPService(
                group: parsed?.group ?? LToUDPConstants.defaultMulticastGroup,
                port: parsed?.port ?? LToUDPConstants.defaultPort
            )
        }
        if iface.lowercased().hasPrefix(AURPConstants.interfacePrefix),
           let parsed = AURPConstants.parseSpec(iface) {
            return AURPTunnelService(
                peerHost: parsed.peerHost,
                peerPort: parsed.peerPort,
                localPort: parsed.localPort
            )
        }
        #if os(macOS)
        return useXPC ? XPCDDPDatagramIO(socket: replySocket) : LocalAppleTalkService()
        #else
        return LocalAppleTalkService()
        #endif
    }

    func refreshSelectedPrinterStatus() {
        guard let printer = selectedPrinter else { return }
        let iface = printer.interface.isEmpty ? selectedInterfaceName : printer.interface
        guard !iface.isEmpty else {
            selectedPrinterStatus = "No network interface available."
            return
        }
        let useXPC = shouldUseHelper(forInterface: iface)
        let sls = AppleTalkAddress(network: printer.network, node: printer.node, socket: printer.socket)
        let targetID = printer.id

        printerStatusTask?.cancel()
        isQueryingPrinterStatus = true
        selectedPrinterStatus = "Checking status..."

        printerStatusTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let replySocket: UInt8 = 0x24
            let io = self.makeDatagramIO(forInterface: iface, replySocket: replySocket, useXPC: useXPC)

            do {
                try await io.open(interface: iface, promiscuous: true)
                _ = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                    interface: iface,
                    io: io,
                    replySocket: replySocket,
                    fetchZoneList: false,
                    probeTimeout: .milliseconds(300)
                )
                let client = PAPClient(io: io, localSocket: replySocket)
                let status = try await client.getStatus(at: sls)
                await io.close()
                guard !Task.isCancelled, self.selectedPrinterID == targetID else { return }
                self.selectedPrinterStatus = status.isEmpty ? "Ready" : status
            } catch is CancellationError {
                await io.close()
                return
            } catch {
                await io.close()
                guard !Task.isCancelled, self.selectedPrinterID == targetID else { return }
                self.selectedPrinterStatus = PlatinumForm.friendlyError(error)
            }
            if self.selectedPrinterID == targetID {
                self.isQueryingPrinterStatus = false
            }
        }
    }

    func printFileToSelectedPrinter() {
        guard !isSendingPrintJob, let printer = selectedPrinter else { return }
        let urls = PlatformBridge.chooseOpenURLs(
            title: "Print to \(printer.displayName)",
            prompt: "Print",
            canChooseFiles: true,
            canChooseDirectories: false,
            allowsMultipleSelection: false
        )
        guard let fileURL = urls.first else { return }
        printFile(fileURL, to: printer)
    }

    func printFile(_ fileURL: URL, to printer: DiscoveredServer) {
        guard !isSendingPrintJob else { return }

        let iface = printer.interface.isEmpty ? selectedInterfaceName : printer.interface
        guard !iface.isEmpty else {
            showError(title: "No Network Interface", message: "No active network interface is available.")
            return
        }
        let useXPC = shouldUseHelper(forInterface: iface)
        let sls = AppleTalkAddress(network: printer.network, node: printer.node, socket: printer.socket)
        let printerName = printer.displayName
        let fileName = fileURL.lastPathComponent

        printJobTask?.cancel()
        isSendingPrintJob = true
        printJobStatusText = "Preparing \(fileName)..."

        printJobTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let psData: Data
            do {
                psData = try await Task.detached(priority: .userInitiated) {
                    try PrintOutputBackend.preparePostScript(from: fileURL)
                }.value
            } catch {
                self.isSendingPrintJob = false
                self.printJobStatusText = ""
                self.showError(title: "Could Not Prepare File for Printing", message: "\(error)")
                return
            }

            let replySocket: UInt8 = 0x25
            let io = self.makeDatagramIO(forInterface: iface, replySocket: replySocket, useXPC: useXPC)

            do {
                self.printJobStatusText = "Connecting to \(printerName)..."
                try await io.open(interface: iface, promiscuous: true)
                _ = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                    interface: iface,
                    io: io,
                    replySocket: replySocket,
                    fetchZoneList: false,
                    probeTimeout: .milliseconds(300)
                )
                let client = PAPClient(io: io, localSocket: replySocket)
                try await client.sendJob(
                    psData,
                    to: sls,
                    statusHandler: { [weak self] status in
                        guard !status.isEmpty else { return }
                        Task { @MainActor [weak self] in
                            self?.selectedPrinterStatus = status
                        }
                    },
                    progress: { [weak self] sent, total in
                        let pct = total > 0 ? Int((Double(sent) / Double(total) * 100.0).rounded()) : 100
                        Task { @MainActor [weak self] in
                            self?.printJobStatusText = "Printing \(fileName)... \(pct)%"
                        }
                    }
                )
                await io.close()
                self.isSendingPrintJob = false
                self.printJobStatusText = ""
                self.selectedPrinterStatus = "Printed \(fileName) to \(printerName)."
            } catch is CancellationError {
                await io.close()
                self.isSendingPrintJob = false
                self.printJobStatusText = ""
            } catch {
                await io.close()
                self.isSendingPrintJob = false
                self.printJobStatusText = ""
                self.showError(title: "Print Failed", message: "\(error)")
            }
        }
    }

    // MARK: - Get Info

    func openGetInfo(item: AFPFileInfo, session: BrowserSession) {
        if let existing = getInfoWindows.first(where: {
            $0.id == item.nodeID && $0.session.volumeID == session.volumeID
                && ObjectIdentifier($0.session.client) == ObjectIdentifier(session.client)
                && $0.isOpen
        }) {
            existing.refreshFrom(item: item)
            SetWindowFocus.now("###getinfo_\(existing.windowID)")
            return
        }
        getInfoWindows.append(GetInfoEntry(item: item, session: session))
    }

    /// Return (or lazily create) the shared `ClientNoticeState` for an `AFPClient`.
    func noticeState(for client: AFPClient, serverName: String = "") -> ClientNoticeState {
        let key = ObjectIdentifier(client)
        if let existing = clientNoticeStates[key] {
            if existing.serverName.isEmpty && !serverName.isEmpty {
                existing.serverName = serverName
            }
            return existing
        }
        let created = ClientNoticeState(serverName: serverName)
        clientNoticeStates[key] = created
        return created
    }

    /// Open (or focus) the Volume & Connection Info window for `session`, showing
    /// connection metadata and the recorded server message history.
    func openConnectionInfo(for session: BrowserSession) {
        if let existing = connectionInfoWindows.first(where: {
            $0.isOpen
                && ObjectIdentifier($0.session.client) == ObjectIdentifier(session.client)
                && $0.session.volumeID == session.volumeID
        }) {
            SetWindowFocus.now("###conninfo_\(existing.windowID)")
            return
        }
        let notices = noticeState(for: session.client, serverName: session.serverName)
        let entry = ConnectionInfoEntry(session: session, noticeState: notices)
        connectionInfoWindows.append(entry)
    }

    /// Begin streaming live server messages & attention notices from `client` into
    /// `ClientNoticeState`, firing a background OS notification when `AfterTalkGUI`
    /// is inactive and a live broadcast or shutdown warning arrives.
    func startListeningForServerEvents(
        client: AFPClient,
        serverName: String,
        machineType: String = "",
        afpVersionString: String = ""
    ) {
        let clientID = ObjectIdentifier(client)
        let notices = noticeState(for: client, serverName: serverName)
        notices.serverName = serverName
        if !machineType.isEmpty { notices.machineType = machineType }
        if !afpVersionString.isEmpty { notices.afpVersionString = afpVersionString }

        clientEventTasks[clientID]?.cancel()
        clientEventTasks[clientID] = Task { @MainActor [weak self] in
            // Subscribe before reading the history snapshot so no notice arriving between
            // snapshot and stream registration can be missed (ClientNoticeState deduplicates by id).
            let stream = await client.serverEvents()

            // Ingest any messages already fetched during login (e.g. login greeting).
            let existing = await client.serverMessages
            for notice in existing {
                notices.record(notice)
            }

            for await notice in stream {
                guard !Task.isCancelled else { break }
                let isNew = notices.record(notice)
                if isNew && notice.isLiveAttention {
                    let title = "\(notice.categoryLabel) — \(notices.serverName)"
                    PlatformBridge.postBackgroundNotification(title: title, body: notice.summaryText)
                }
            }
            self?.clientEventTasks.removeValue(forKey: clientID)
        }
    }

    // MARK: - Focus Tracking (for global menu bar & Cmd+W)

    /// Returns the focused browser session ONLY when a Finder browser window is actually focused.
    /// Prevents Edit/File menu actions (Delete, Paste, Rename) from firing on a background browser
    /// while a Control Panel or Utility window is active.
    var focusedSession: BrowserSession? {
        if case .browser(let s) = _focusedWindow, s.isOpen {
            return s
        }
        return nil
    }

    var focusedDiskImageSession: DiskImageSession? {
        if case .diskImage(let s) = _focusedWindow, s.isOpen {
            return s
        }
        return nil
    }

    /// Returns the focused browser session or the first open browser (for explicit "Use Current Server" actions).
    var activeBrowserSession: BrowserSession? {
        if let s = focusedSession { return s }
        if let s = _focusedSession, s.isOpen { return s }
        return browserSessions.first(where: { $0.isOpen })
    }

    var _focusedSession: BrowserSession?
    var _focusedGetInfo: GetInfoEntry?
    var _focusedWindow: FocusedWindowKind?

    var hasOpenBrowser: Bool {
        browserSessions.contains(where: { $0.isOpen }) || diskImageSessions.contains(where: { $0.isOpen })
    }

    var hasAnyVisibleWindow: Bool {
        showToolbar || showChooser || hasOpenBrowser || loginServer != nil || volumeSelectState != nil
            || hasAnyUtilityWindowOpen || getInfoWindows.contains(where: \.isOpen)
            || connectionInfoWindows.contains(where: \.isOpen)
    }

    /// Close whichever window is currently focused
    func closeCurrentWindow() {
        switch _focusedWindow {
        case .toolbar:
            showToolbar = false
            _focusedWindow = nil
        case .errorAlert:
            dismissErrorAlert()
            _focusedWindow = nil
        case .textViewer(let session):
            session.closeContentViewer()
            _focusedWindow = session.isOpen ? .browser(session) : nil
        case .resourceViewer(let session):
            session.closeResourceViewer()
            _focusedWindow = session.isOpen ? .browser(session) : nil
        case .getInfo(let entry):
            entry.isOpen = false
            _focusedGetInfo = nil
            _focusedWindow = nil
        case .connectionInfo(let entry):
            entry.isOpen = false
            _focusedWindow = nil
        case .browser(let session):
            session.isOpen = false
            if _focusedSession === session { _focusedSession = nil }
            _focusedWindow = nil
        case .diskImage(let session):
            session.isOpen = false
            _focusedWindow = nil
        case .diskImageContentViewer(let session):
            session.closeContentViewer()
            _focusedWindow = session.isOpen ? .diskImage(session) : nil
        case .diskImageResourceViewer(let session):
            session.closeResourceViewer()
            _focusedWindow = session.isOpen ? .diskImage(session) : nil
        case .volumeSelect:
            dismissVolumeSelect()
            _focusedWindow = nil
        case .login:
            cancelLogin()
            _focusedWindow = nil
        case .chooser:
            stopDiscovery()
            showChooser = false
            _focusedWindow = nil
        case .serverAddress:
            showServerAddressModal = false
            addressDraftError = ""
            _focusedWindow = nil
        case .widgetGallery:
            showWidgetGallery = false
            _focusedWindow = nil
        case .settings:
            showSettings = false
            _focusedWindow = nil
        case .appleShareActivity:
            showAppleShareActivity = false
            _focusedWindow = nil
        case .mountedVolumes:
            showMountedVolumes = false
            _focusedWindow = nil
        case .appleTalkTools:
            showAppleTalkTools = false
            pingService.stop()
            networkInspector.stopAll()
            packetMonitor.stop()
            _focusedWindow = nil
        case .appleTalkRouter:
            showAppleTalkRouter = false
            _focusedWindow = nil
        case .helperMonitor:
            showHelperMonitor = false
            helperMonitor.disconnect()
            _focusedWindow = nil
        case .peers:
            showPeers = false
            _focusedWindow = nil
        case .retroProxyLog:
            showRetroProxyLog = false
            _focusedWindow = nil
        case nil:
            if let entry = _focusedGetInfo {
                entry.isOpen = false
                _focusedGetInfo = nil
            } else if volumeSelectState != nil {
                dismissVolumeSelect()
            } else if loginServer != nil {
                cancelLogin()
            } else if showChooser {
                stopDiscovery()
                showChooser = false
            }
        }
    }

    var hasAnyUtilityWindowOpen: Bool {
        showWidgetGallery || showSettings || showAppleShareActivity
            || showMountedVolumes || showAppleTalkTools || showAppleTalkRouter || showHelperMonitor || showRetroProxyLog
    }

    /// Show (or bring to front) the floating AfterTalk Toolbar palette.
    func openToolbarWindow() {
        showToolbar = true
        SetWindowFocus.now(AfterTalkWindowID.toolbar)
    }

    /// Show (or bring to front) the Chooser window without disturbing open Finder windows.
    func openChooserWindow(preferFinderDestination: Bool = false) {
        preferFinderDestinationOnNextConnect = preferFinderDestination
        showChooser = true
        startBonjourDiscovery()
        if availableInterfaces.isEmpty {
            refreshInterfaces()
        }
        if appleTalkBrowsingMode == 1 && !isDiscovering {
            startDiscovery()
        }
        SetWindowFocus.now(AfterTalkWindowID.chooser)
    }

    func openSettingsWindow(tab: Int32? = nil) {
        if let tab {
            selectedSettingsTab = tab
        }
        if (selectedSettingsTab == 0 || selectedSettingsTab == 2 || selectedSettingsTab == 3 || selectedSettingsTab == 4 || selectedSettingsTab == 5) && availableInterfaces.isEmpty {
            refreshInterfaces()
        } else if selectedSettingsTab == 1 {
            fskitService.refreshAll()
        }
        if selectedSettingsTab == 3 {
            printSharingService.refreshCUPSPrinters()
        }
        showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
    }

    func openAppleTalkSettingsWindow() {
        openSettingsWindow(tab: 0)
    }

    func openFinderIntegrationWindow() {
        openSettingsWindow(tab: 1)
    }

    func openAppleShareSettingsWindow() {
        openSettingsWindow(tab: 2)
    }

    func openPrintingSettingsWindow() {
        openSettingsWindow(tab: 3)
    }

    func openMacIPSettingsWindow() {
        openSettingsWindow(tab: 4)
    }

    func openTimeSettingsWindow() {
        openSettingsWindow(tab: 5)
    }

    func openRetroProxySettingsWindow() {
        openSettingsWindow(tab: 6)
    }

    func openRetroProxyLogWindow() {
        showRetroProxyLog = true
        SetWindowFocus.now(AfterTalkWindowID.retroProxyLog)
    }
    func openAppleShareActivityWindow() {
        showAppleShareActivity = true
        SetWindowFocus.now(AfterTalkWindowID.appleShareActivity)
    }

    func openMountedVolumesWindow() {
        showMountedVolumes = true
        fskitService.refreshMountedVolumes()
        SetWindowFocus.now(AfterTalkWindowID.mountedVolumes)
    }

    func openAppleTalkToolsWindow(tab: Int32? = nil) {
        if availableInterfaces.isEmpty { refreshInterfaces() }
        if let tab {
            resolverService.selectedTabIndex = tab
        }
        showAppleTalkTools = true
        SetWindowFocus.now(AfterTalkWindowID.appleTalkTools)
    }

    func openNetworkInspectorWindow() {
        openAppleTalkToolsWindow(tab: 0)
    }

    func openPacketMonitorWindow() {
        openAppleTalkToolsWindow(tab: 5)
    }

    func openAppleTalkRouterWindow() {
        if availableInterfaces.isEmpty { refreshInterfaces() }
        routerService.ensureDefaultPorts(defaultInterface: selectedInterfaceName)
        refreshSerialDevices()
        showAppleTalkRouter = true
        SetWindowFocus.now(AfterTalkWindowID.appleTalkRouter)
    }

    func openHelperMonitorWindow() {
        guard mountLabels.supportsHelperDaemon else { return }
        showHelperMonitor = true
        helperMonitor.connectAndRefresh()
        SetWindowFocus.now(AfterTalkWindowID.helperMonitor)
    }

    func openPeersWindow(tab: Int32 = 0) {
        p2pService.selectedPeersTab = tab
        showPeers = true
        SetWindowFocus.now(AfterTalkWindowID.peers)
    }

    func openChooserForP2PPeer(peerID: String, displayName: String) {
        openChooserWindow()
        p2pService.statusFeedback = "Browsing \(displayName) in Chooser."
    }

    /// Open the standalone Server Address window
    func openServerAddressModal() {
        addressDraftError = ""
        refreshSerialDevices()
        if addressDraftInterface.isEmpty || !availableInterfaces.contains(addressDraftInterface) {
            addressDraftInterface = selectedInterfaceName
        }
        if addressDraftTashTalkDevice.isEmpty {
            addressDraftTashTalkDevice = !tashTalkDevicePath.isEmpty
                ? tashTalkDevicePath
                : (availableSerialDevices.first?.path ?? "")
        }
        showServerAddressModal = true
        SetWindowFocus.now(AfterTalkWindowID.serverAddress)
    }

    /// Show a persistent Mac OS 9 Stop-sign error alert (queued if another alert is already visible).
    func showError(title: String = "An error occurred.", message: String) {
        let friendly = PlatinumForm.friendlyError(message)
        if showErrorAlert {
            pendingErrorAlerts.append((title: title, message: friendly))
            return
        }
        errorAlertTitle = title
        connectionError = friendly
        showErrorAlert = true
        SetWindowFocus.now("###error_alert")
    }

    func dismissErrorAlert() {
        if !pendingErrorAlerts.isEmpty {
            let next = pendingErrorAlerts.removeFirst()
            errorAlertTitle = next.title
            connectionError = next.message
            showErrorAlert = true
            SetWindowFocus.now("###error_alert")
        } else {
            showErrorAlert = false
        }
    }

    // MARK: - Color Scheme Persistence

    func selectScheme(_ index: Int) {
        guard index >= 0, index < platinumSchemes.count else { return }
        currentSchemeIndex = index
        platinumSchemes[index].apply()
        UserDefaults.standard.set(index, forKey: Self.schemeDefaultsKey)
    }

    func applyCurrentScheme() {
        guard currentSchemeIndex >= 0, currentSchemeIndex < platinumSchemes.count else { return }
        platinumSchemes[currentSchemeIndex].apply()
    }

    // MARK: - Interfaces & Discovery

    func refreshSerialDevices() {
        let found = SerialPortDiscovery.availableDevices()
        availableSerialDevices = found
        if tashTalkDevicePath.isEmpty, let first = found.first {
            tashTalkDevicePath = first.path
        }
        if addressDraftTashTalkDevice.isEmpty, let first = found.first {
            addressDraftTashTalkDevice = first.path
        }
    }

    func refreshInterfaces() {
        refreshSerialDevices()
        let found = PlatformFactory.activeEthernetInterfaces()
        availableInterfaces = found
        interfaceItems = NetworkInterfaceDisplay.items(for: found)

        if selectedInterfaceName.isEmpty || !found.contains(selectedInterfaceName) {
            if let def = PlatformFactory.defaultEthernetInterface(), found.contains(def) {
                selectedInterfaceName = def
            } else {
                selectedInterfaceName = found.first ?? ""
            }
        }
        if addressDraftInterface.isEmpty || !found.contains(addressDraftInterface) {
            addressDraftInterface = selectedInterfaceName
        }

        // Sync default BSD interface name onto services only when unset or no longer available
        if fileSharingService.selectedInterface.isEmpty || !found.contains(fileSharingService.selectedInterface) {
            fileSharingService.selectedInterface = selectedInterfaceName
        }
        let validPrintIfaces = printSharingInterfaces
        if printSharingService.selectedInterface.isEmpty || !validPrintIfaces.contains(printSharingService.selectedInterface) {
            printSharingService.selectedInterface = !selectedInterfaceName.isEmpty
                ? selectedInterfaceName
                : (validPrintIfaces.first ?? "")
        }
        if macIPGatewayService.selectedInterface.isEmpty || !validPrintIfaces.contains(macIPGatewayService.selectedInterface) {
            macIPGatewayService.selectedInterface = !selectedInterfaceName.isEmpty
                ? selectedInterfaceName
                : (validPrintIfaces.first ?? "")
        }
        if timeServerService.selectedInterface.isEmpty || !validPrintIfaces.contains(timeServerService.selectedInterface) {
            timeServerService.selectedInterface = !selectedInterfaceName.isEmpty
                ? selectedInterfaceName
                : (validPrintIfaces.first ?? "")
        }
        if resolverService.selectedInterface.isEmpty || !found.contains(resolverService.selectedInterface) {
            resolverService.selectedInterface = selectedInterfaceName
        }
    }

    /// Interfaces available for Virtual LaserWriter (PAP) sharing:
    /// active Ethernet interfaces, LocalTalk over UDP (LToUDP), TashTalk, and configured AURP peers.
    var printSharingInterfaces: [String] {
        var list = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        list.append(LToUDPConstants.interfaceString())
        let trimmedSerial = tashTalkDevicePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if enableTashTalk && !trimmedSerial.isEmpty {
            list.append(TashTalkConstants.interfaceString(device: trimmedSerial))
        }
        for peer in aurpPeers {
            if let parsed = AURPConstants.parseSpec(peer) {
                list.append(AURPConstants.interfaceString(
                    peerHost: parsed.peerHost,
                    peerPort: parsed.peerPort,
                    localPort: parsed.localPort
                ))
            }
        }
        return list
    }

    var printSharingInterfaceItems: [NetworkInterfaceItem] {
        NetworkInterfaceDisplay.items(for: printSharingInterfaces)
    }

    /// Interfaces scanned by Chooser discovery for the current `browseScope`.
    var browseInterfaces: [String] {
        let valid = availableInterfaces.filter { !$0.isEmpty }
        var targets: [String]
        switch browseScope {
        case .automatic:
            targets = valid
        case .interface(let bsd):
            if valid.contains(bsd) {
                targets = [bsd]
            } else {
                targets = valid.isEmpty ? [] : [selectedInterfaceName].filter { !$0.isEmpty }
            }
        }
        if enableLToUDP {
            targets.append(LToUDPConstants.interfaceString())
        }
        let trimmedSerial = tashTalkDevicePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if enableTashTalk && !trimmedSerial.isEmpty {
            targets.append(TashTalkConstants.interfaceString(device: trimmedSerial))
        }
        for peer in aurpPeers {
            if let parsed = AURPConstants.parseSpec(peer) {
                targets.append(AURPConstants.interfaceString(
                    peerHost: parsed.peerHost,
                    peerPort: parsed.peerPort,
                    localPort: parsed.localPort
                ))
            }
        }
        return targets
    }

    func addAURPPeer(_ raw: String) {
        guard let parsed = AURPConstants.parseSpec(raw) else { return }
        let normalized = parsed.peerPort == AURPConstants.defaultPort
            ? parsed.peerHost
            : "\(parsed.peerHost):\(parsed.peerPort)"
        guard !aurpPeers.contains(where: { $0.caseInsensitiveCompare(normalized) == .orderedSame }) else { return }
        aurpPeers.append(normalized)
        selectedAURPPeerIndex = Int32(aurpPeers.count - 1)
        aurpPeerDraft = ""
        persistAppleTalkPreferences()
        if appleTalkBrowsingMode == 1 && showChooser {
            restartDiscovery()
        }
    }

    func removeSelectedAURPPeer() {
        let idx = Int(selectedAURPPeerIndex)
        guard idx >= 0, idx < aurpPeers.count else { return }
        aurpPeers.remove(at: idx)
        if selectedAURPPeerIndex >= Int32(aurpPeers.count) {
            selectedAURPPeerIndex = Int32(aurpPeers.count) - 1
        }
        persistAppleTalkPreferences()
        if appleTalkBrowsingMode == 1 && showChooser {
            restartDiscovery()
        }
    }

    func setEnableLToUDP(_ enabled: Bool) {
        guard enableLToUDP != enabled else { return }
        enableLToUDP = enabled
        persistAppleTalkPreferences()
        if appleTalkBrowsingMode == 1 && showChooser {
            restartDiscovery()
        }
    }

    func setEnableTashTalk(_ enabled: Bool) {
        guard enableTashTalk != enabled else { return }
        enableTashTalk = enabled
        if enabled && tashTalkDevicePath.isEmpty {
            refreshSerialDevices()
        }
        persistAppleTalkPreferences()
        if appleTalkBrowsingMode == 1 && showChooser {
            restartDiscovery()
        }
    }

    func setTashTalkDevicePath(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard tashTalkDevicePath != trimmed else { return }
        tashTalkDevicePath = trimmed
        persistAppleTalkPreferences()
        if enableTashTalk && appleTalkBrowsingMode == 1 && showChooser {
            restartDiscovery()
        }
    }

    /// Build a `ServerSelection` for a Chooser NBP entity (EtherTalk, LToUDP, TashTalk, or AURP).
    func serverSelection(for server: DiscoveredServer) -> ServerSelection? {
        let addr = AppleTalkAddress(network: server.network, node: server.node, socket: server.socket)
        if TashTalkConstants.isTashTalkInterface(server.interface),
           let devPath = TashTalkConstants.parseSpec(server.interface) {
            return ServerSelection(
                name: server.displayName,
                transport: .tashTalk(device: devPath, address: addr)
            )
        }
        if server.interface.lowercased().hasPrefix(LToUDPConstants.interfacePrefix) {
            let parsed = LToUDPConstants.parseSpec(server.interface)
            return ServerSelection(
                name: server.displayName,
                transport: .ltoUDP(
                    group: parsed?.group ?? LToUDPConstants.defaultMulticastGroup,
                    port: parsed?.port ?? LToUDPConstants.defaultPort,
                    address: addr
                )
            )
        }
        if server.interface.lowercased().hasPrefix(AURPConstants.interfacePrefix),
           let parsed = AURPConstants.parseSpec(server.interface) {
            return ServerSelection(
                name: server.displayName,
                transport: .aurp(
                    peerHost: parsed.peerHost,
                    peerPort: parsed.peerPort,
                    localPort: parsed.localPort,
                    address: addr
                )
            )
        }
        let iface = server.interface.isEmpty ? selectedInterfaceName : server.interface
        guard !iface.isEmpty else { return nil }
        return ServerSelection(
            name: server.displayName,
            transport: .etherTalk(interface: iface, address: addr)
        )
    }

    func setBrowseScope(_ scope: AppleTalkBrowseScope) {
        guard browseScope != scope else { return }
        browseScope = scope
        if case .interface(let bsd) = scope, !bsd.isEmpty {
            selectedInterfaceName = bsd
        }
        persistAppleTalkPreferences()
        selectedChooserRowID = nil
        selectedChooserIndex = -1
        if appleTalkBrowsingMode == 1 && showChooser {
            restartDiscovery()
        }
    }

    func setSelectedInterface(_ bsdName: String) {
        setBrowseScope(.interface(bsdName))
    }

    func setAppleTalkBrowsingActive(_ active: Bool) {
        let newMode: Int32 = active ? 1 : 0
        guard appleTalkBrowsingMode != newMode else { return }
        appleTalkBrowsingMode = newMode
        persistAppleTalkPreferences()
        if active {
            startDiscovery()
        } else {
            stopAppleTalkDiscovery()
            nbpBrowser.clearResults()
            discoveredServers = []
            discoveredPrinters = []
            discoveryError = ""
            reconcileChooserSelection()
            reconcilePrinterSelection()
        }
    }

    func selectAppleTalkZone(_ zone: String) {
        selectedChooserRowID = nil
        selectedChooserIndex = -1
        selectedPrinterID = nil
        selectedPrinterIndex = -1
        selectedPrinterStatus = ""
        nbpBrowser.setSelectedZone(zone)
        discoveredServers = nbpBrowser.afpServers
        discoveredPrinters = nbpBrowser.laserWriters
        reconcileChooserSelection()
        reconcilePrinterSelection()
    }

    func setNetworkAccessMode(_ mode: Int32) {
        guard networkAccessMode != mode else { return }
        networkAccessMode = mode
        persistAppleTalkPreferences()
        if appleTalkBrowsingMode == 1 && showChooser {
            restartDiscovery()
        }
    }

    func restartDiscovery() {
        stopAppleTalkDiscovery()
        startDiscovery()
    }

    func autoStartDiscoveryIfNeeded() {
        guard !hasAutoStartedDiscovery else { return }
        hasAutoStartedDiscovery = true
        startBonjourDiscovery()
        guard appleTalkBrowsingMode == 1, !isDiscovering else { return }
        guard !browseInterfaces.isEmpty else { return }
        startDiscovery()
    }

    func startBonjourDiscovery() {
        bonjourBrowser.start()
        isBonjourDiscovering = bonjourBrowser.isBrowsing
        slpBrowser.start()
        isSLPDiscovering = slpBrowser.isBrowsing
    }

    func stopBonjourDiscovery() {
        bonjourBrowser.stop()
        isBonjourDiscovering = false
        slpBrowser.stop()
        isSLPDiscovering = false
    }

    func startDiscovery() {
        guard appleTalkBrowsingMode == 1 else { return }
        let targets = browseInterfaces
        guard !targets.isEmpty else {
            discoveryError = "No Ethernet connection is available."
            nbpBrowser.clearResults()
            return
        }

        discoveryError = ""
        let mode = NetworkAccessMode(rawValue: networkAccessMode) ?? .automatic
        let helperWorking = fskitService.helperStatus.isWorking
        nbpBrowser.start(
            interfaces: targets,
            accessMode: mode,
            helperWorking: helperWorking
        )
        isDiscovering = nbpBrowser.isBrowsing
    }

    func stopAppleTalkDiscovery() {
        discoveryGeneration &+= 1
        discoveryTask?.cancel()
        discoveryTask = nil
        nbpBrowser.stop()
        isDiscovering = false
    }

    func stopDiscovery() {
        stopAppleTalkDiscovery()
        stopBonjourDiscovery()
    }

    // MARK: - Connection Flow

    func connectSLPServer(_ server: SLPAFPServer) {
        guard server.hasCompatibleUAM else { return }
        let selection = ServerSelection(
            name: server.displayName,
            transport: .tcp(host: server.host, port: server.port)
        )
        beginLogin(for: selection)
    }

    func connectBonjourServer(_ server: BonjourAFPServer) {
        guard server.hasCompatibleUAM else { return }
        if let host = server.resolvedHost, !host.isEmpty {
            let selection = ServerSelection(
                name: server.displayName,
                transport: .tcp(host: host, port: server.port),
                bonjourName: server.serviceName
            )
            beginLogin(for: selection)
            return
        }

        // User clicked before initial resolution finished; resolve on demand.
        connectTask?.cancel()
        isConnecting = true
        connectingServerName = server.displayName
        connectionError = ""
        showErrorAlert = false

        connectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let resolved = await self.bonjourBrowser.resolveEndpoint(for: server.id)
            self.isConnecting = false
            guard !Task.isCancelled else { return }
            if let (host, port) = resolved {
                let selection = ServerSelection(
                    name: server.displayName,
                    transport: .tcp(host: host, port: port),
                    bonjourName: server.serviceName
                )
                self.beginLogin(for: selection)
            } else {
                self.showError(
                    title: "The server could not be found.",
                    message: "Could not resolve the network address for \"\(server.displayName)\"."
                )
            }
        }
    }

    func beginLogin(for selection: ServerSelection) {
        stopAppleTalkDiscovery()
        connectionError = ""
        loginServer = selection

        // Always reset auth state cleanly before optionally restoring matching saved credentials
        loginMode = 1
        username = ""
        password = ""
        pendingVolumePassword = ""
        savePassword = false

        if let saved = savedServerStore.servers.first(where: { matchesSavedServer($0, selection: selection) }) {
            loginMode = saved.isGuest ? 0 : 1
            username = saved.username
            if saved.hasSavedPassword && !saved.isGuest {
                password = loadLoginPassword(for: saved) ?? ""
                pendingVolumePassword = loadVolumePassword(for: saved) ?? ""
                savePassword = true
            }
        }
        SetWindowFocus.now(AfterTalkWindowID.login)
    }

    func cancelLogin() {
        connectTask?.cancel()
        connectTask = nil
        isConnecting = false
        loginServer = nil
        password = ""
        pendingVolumePassword = ""
        connectionError = ""
        preferFinderDestinationOnNextConnect = false
        if showChooser {
            startBonjourDiscovery()
            if appleTalkBrowsingMode == 1 && !isDiscovering {
                startDiscovery()
            }
        }
    }

    func connectToServer(_ selection: ServerSelection) {
        connectTask?.cancel()
        isConnecting = true
        connectionError = ""
        showErrorAlert = false
        connectingServerName = selection.name

        let currentLoginMode = loginMode
        let currentUsername = username
        let currentPassword = password
        let currentSavePassword = savePassword
        let localNode = parsedGlobalLocalNode
        let useXPC: Bool = {
            switch selection.transport {
            case .etherTalk(let iface, _): return shouldUseHelper(forInterface: iface)
            case .ltoUDP, .tashTalk, .aurp: return false
            case .tcp: return shouldUseHelper(forInterface: nil)
            }
        }()

        connectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var createdClient: AFPClient?
            do {
                let transport: AFPTransport
                switch selection.transport {
                case .etherTalk(let interface, let address):
                    transport = AppleTalkTransport(
                        interface: interface,
                        serverSLS: address,
                        localNode: localNode,
                        ioFactory: { @Sendable () -> AppleTalkDatagramIO in
                            #if os(macOS)
                            if useXPC { return XPCDDPDatagramIO() }
                            #endif
                            return LocalAppleTalkService()
                        }
                    )
                case .ltoUDP(let group, let port, let address):
                    transport = AppleTalkTransport(
                        interface: LToUDPConstants.interfaceString(group: group, port: port),
                        serverSLS: address,
                        localNode: localNode,
                        ioFactory: { @Sendable () -> AppleTalkDatagramIO in
                            LToUDPService(group: group, port: port)
                        }
                    )
                case .tashTalk(let device, let address):
                    transport = AppleTalkTransport(
                        interface: TashTalkConstants.interfaceString(device: device),
                        serverSLS: address,
                        localNode: localNode,
                        ioFactory: { @Sendable () -> AppleTalkDatagramIO in
                            TashTalkService(devicePath: device)
                        }
                    )
                case .aurp(let peerHost, let peerPort, let localPort, let address):
                    transport = AppleTalkTransport(
                        interface: AURPConstants.interfaceString(
                            peerHost: peerHost,
                            peerPort: peerPort,
                            localPort: localPort
                        ),
                        serverSLS: address,
                        localNode: localNode,
                        ioFactory: { @Sendable () -> AppleTalkDatagramIO in
                            AURPTunnelService(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
                        }
                    )
                case .tcp(let host, let port):
                    #if os(macOS)
                    transport = useXPC
                        ? DSITransport(frameTransport: XPCDSIFrameTransport(host: host, port: port))
                        : DSITransport(host: host, port: port)
                    #else
                    transport = DSITransport(host: host, port: port)
                    #endif
                }

                let client = AFPClient(transport: transport)
                createdClient = client
                try await client.connect()
                try Task.checkCancellation()

                if currentLoginMode == 0 {
                    try await client.loginGuest()
                } else {
                    try await client.login(username: currentUsername, password: currentPassword)
                }
                try Task.checkCancellation()

                // Get volumes & server metadata
                let vols = try await client.getVolumes()
                try Task.checkCancellation()

                let reportedName = await client.serverName
                let resolvedServerName = (!reportedName.isEmpty && reportedName != "Unknown")
                    ? reportedName
                    : selection.name
                let machineType = await client.machineType
                let afpVersionStr = await client.afpVersion.rawValue

                let matchingSaved = savedServerStore.servers.first(where: { s in
                    self.matchesSavedServer(s, selection: selection)
                })

                var preselectedIdx: Int32 = 0
                if let saved = matchingSaved, !saved.lastVolume.isEmpty,
                   let idx = vols.firstIndex(where: { $0.name == saved.lastVolume }) {
                    preselectedIdx = Int32(idx)
                }

                let defaultDest: Int32
                if preferFinderDestinationOnNextConnect && fskitService.extensionStatus.isWorking {
                    defaultDest = 1
                } else if let saved = matchingSaved, saved.preferredOpenInFinder && fskitService.extensionStatus.isWorking {
                    defaultDest = 1
                } else {
                    defaultDest = 0
                }
                let defaultReadOnly = matchingSaved?.preferredReadOnly ?? false
                preferFinderDestinationOnNextConnect = false

                // If another VolumeSelect window was open and unused, clean it up first
                if let oldVolSelect = volumeSelectState {
                    releaseClientIfUnused(oldVolSelect.client)
                }

                managedClients[ObjectIdentifier(client)] = client
                clientContexts[ObjectIdentifier(client)] = ClientConnectionContext(
                    selection: selection,
                    username: currentUsername,
                    password: currentPassword,
                    isGuest: currentLoginMode == 0,
                    savePassword: currentSavePassword
                )
                startListeningForServerEvents(
                    client: client,
                    serverName: resolvedServerName,
                    machineType: machineType,
                    afpVersionString: afpVersionStr
                )
                loginServer = nil
                volumeSelectState = VolumeSelectState(
                    client: client,
                    serverName: resolvedServerName,
                    machineType: machineType,
                    selection: selection,
                    username: currentUsername,
                    password: currentPassword,
                    isGuest: currentLoginMode == 0,
                    savePassword: currentSavePassword,
                    volumes: vols,
                    selectedVolumeIndex: preselectedIdx,
                    volumePassword: pendingVolumePassword,
                    openDestination: defaultDest,
                    openReadOnly: defaultReadOnly
                )
                SetWindowFocus.now(AfterTalkWindowID.volumeSelect)
            } catch is CancellationError {
                if let client = createdClient {
                    await client.disconnect()
                }
            } catch {
                if let client = createdClient {
                    await client.disconnect()
                }
                showError(title: "The connection could not be made.", message: error.localizedDescription)
            }
            isConnecting = false
        }
    }

    func openVolume(keepDialogOpen: Bool = false) {
        guard let vs = volumeSelectState else { return }
        if vs.openDestination == 1 {
            mountSelectedVolumeInFinder()
            return
        }

        let volIndex = Int(vs.selectedVolumeIndex)
        guard volIndex >= 0, volIndex < vs.volumes.count else { return }
        let vol = vs.volumes[volIndex]
        let volName = vol.name
        let volPass: String? = (vol.hasPassword && !vs.volumePassword.isEmpty) ? vs.volumePassword : nil

        // If this volume is already open on this client, just focus it
        if let existing = browserSessions.first(where: {
            $0.isOpen && ObjectIdentifier($0.client) == ObjectIdentifier(vs.client)
                && $0.volumeName == volName && $0.currentDirectoryID == 2
        }) {
            SetWindowFocus.now("###browser_\(existing.id)")
            if !keepDialogOpen {
                volumeSelectState = nil
                showChooser = false
                stopDiscovery()
            }
            return
        }

        openVolumeTask?.cancel()
        vs.isLoadingVolumes = true
        vs.error = ""
        let client = vs.client
        let serverName = vs.serverName
        let selection = vs.selection
        let requestedReadOnly = vs.openReadOnly

        openVolumeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                await client.setReadOnly(requestedReadOnly)
                let volumeID = try await client.openVolume(name: volName, password: volPass)
                let session = BrowserSession(
                    client: client,
                    volumeID: volumeID,
                    volumeName: volName,
                    serverName: serverName,
                    ownsVolume: true,
                    volumePassword: volPass,
                    isReadOnly: requestedReadOnly
                )
                session.onError = { [weak self] message in
                    self?.showError(title: "The operation could not be completed.", message: message)
                }
                try await session.loadDirectory()
                self.browserSessions.append(session)

                // Save server to history using the authenticated session's own credentials
                self.saveServer(
                    selection: selection,
                    serverName: serverName,
                    volumeName: volName,
                    volumePassword: vs.volumePassword,
                    isGuest: vs.isGuest,
                    username: vs.username,
                    password: vs.password,
                    savePassword: vs.savePassword,
                    preferredReadOnly: requestedReadOnly,
                    preferredOpenInFinder: false
                )

                // Clear passwords from memory once authenticated
                if !keepDialogOpen {
                    self.password = ""
                    self.pendingVolumePassword = ""
                    vs.volumePassword = ""
                    self.volumeSelectState = nil
                    self.showChooser = false
                    self.stopDiscovery()
                } else {
                    vs.volumePassword = ""
                }
            } catch is CancellationError {
                // Ignore
            } catch {
                vs.error = error.localizedDescription
                self.showError(title: "The volume \"\(volName)\" could not be opened.", message: error.localizedDescription)
            }
            vs.isLoadingVolumes = false
        }
    }

    func dismissVolumeSelect() {
        openVolumeTask?.cancel()
        openVolumeTask = nil
        if let vs = volumeSelectState {
            let client = vs.client
            vs.volumePassword = ""
            volumeSelectState = nil
            releaseClientIfUnused(client)
        }
        password = ""
        pendingVolumePassword = ""
    }

    func handleClosedSessions(_ closed: [BrowserSession]) {
        guard !closed.isEmpty else { return }
        for session in closed {
            let clientID = ObjectIdentifier(session.client)
            let stillOpenSameVolume = browserSessions.contains {
                $0.isOpen && ObjectIdentifier($0.client) == clientID && $0.volumeID == session.volumeID
            }
            for entry in getInfoWindows where entry.session === session {
                entry.isOpen = false
            }
            for entry in connectionInfoWindows where entry.session === session {
                entry.isOpen = false
            }
            if _focusedSession === session {
                _focusedSession = nil
            }
            if case .browser(let focused) = _focusedWindow, focused === session {
                _focusedWindow = nil
            }
            if activeDrag?.sourceSession === session {
                activeDrag = nil
            }
            Task { @MainActor in
                await session.close(closeVolume: !stillOpenSameVolume)
                self.releaseClientIfUnused(session.client)
            }
        }
    }

    private func releaseClientIfUnused(_ client: AFPClient) {
        let clientID = ObjectIdentifier(client)
        let usedByBrowser = browserSessions.contains {
            $0.isOpen && ObjectIdentifier($0.client) == clientID
        }
        let usedByVolumeSelect = volumeSelectState.map {
            ObjectIdentifier($0.client) == clientID
        } ?? false
        if !usedByBrowser && !usedByVolumeSelect {
            clientEventTasks.removeValue(forKey: clientID)?.cancel()
            clientNoticeStates.removeValue(forKey: clientID)
            managedClients.removeValue(forKey: clientID)
            clientContexts.removeValue(forKey: clientID)
            if let clip = fileClipboard, ObjectIdentifier(clip.client) == clientID {
                fileClipboard = nil
            }
            Task {
                await client.disconnect()
            }
        }
    }

    /// Mount the selected volume from VolumeSelect directly in macOS Finder via FSKit.
    func mountSelectedVolumeInFinder() {
        guard let vs = volumeSelectState else { return }
        let volIndex = Int(vs.selectedVolumeIndex)
        guard volIndex >= 0, volIndex < vs.volumes.count else { return }
        let vol = vs.volumes[volIndex]
        let volPass: String? = (vol.hasPassword && !vs.volumePassword.isEmpty) ? vs.volumePassword : nil

        saveServer(
            selection: vs.selection,
            serverName: vs.serverName,
            volumeName: vol.name,
            volumePassword: vs.volumePassword,
            isGuest: vs.isGuest,
            username: vs.username,
            password: vs.password,
            savePassword: vs.savePassword,
            preferredReadOnly: vs.openReadOnly,
            preferredOpenInFinder: true
        )
        fskitService.mountVolume(
            selection: vs.selection,
            volumeName: vol.name,
            volumePassword: volPass,
            username: vs.username,
            password: vs.password,
            isGuest: vs.isGuest,
            readOnly: vs.openReadOnly,
            keepPasswordInKeychain: vs.savePassword,
            revealInFinder: true
        )
        dismissVolumeSelect()
        showChooser = false
        stopDiscovery()
        openMountedVolumesWindow()
    }

    /// Disconnect/put away the focused AFP browser volume (closes all browser windows for that volume).
    func disconnectFocusedSession() {
        guard let session = focusedSession else { return }
        let clientID = ObjectIdentifier(session.client)
        let volID = session.volumeID
        for s in browserSessions where ObjectIdentifier(s.client) == clientID && s.volumeID == volID {
            s.isOpen = false
        }
    }

    /// Mount the active Platinum Finder browser session's volume in the host OS (FSKit on macOS, FUSE on Linux).
    func mountFocusedSessionInFinder() {
        guard fskitService.extensionStatus.isWorking else {
            openFinderIntegrationWindow()
            showError(
                title: mountLabels.mountUnavailableAlertTitle,
                message: mountLabels.mountUnavailableAlertMessage
            )
            return
        }
        guard let session = activeBrowserSession,
              let ctx = clientContexts[ObjectIdentifier(session.client)] else {
            openChooserWindow(preferFinderDestination: true)
            return
        }
        fskitService.mountVolume(
            selection: ctx.selection,
            volumeName: session.volumeName,
            volumePassword: session.volumePassword,
            username: ctx.username,
            password: ctx.password,
            isGuest: ctx.isGuest,
            readOnly: session.isReadOnly,
            keepPasswordInKeychain: ctx.savePassword,
            revealInFinder: true
        )
        openMountedVolumesWindow()
    }

    /// Cleanly close all open AFP volumes, servers, and disconnect all clients on app quit
    /// without hopping back to `@MainActor` while waiting.
    func disconnectAll() {
        #if os(macOS)
        networkMonitor?.stop()
        networkMonitor = nil
        #endif
        stopDiscovery()
        fileSharingService.stop()
        printSharingService.stop()
        macIPGatewayService.stop()
        timeServerService.stop()
        retroProxyService.stopAll()
        routerService.stop()
        p2pService.stop()
        fskitService.stopAllManagedMounts()
        helperMonitor.disconnect()
        networkInspector.stopAll()
        resolverService.cancel()
        pingService.stop()
        packetMonitor.stop()
        connectTask?.cancel()
        connectTask = nil
        openVolumeTask?.cancel()
        openVolumeTask = nil
        printerStatusTask?.cancel()
        printerStatusTask = nil
        printJobTask?.cancel()
        printJobTask = nil

        // Capture Sendable actor handles before clearing UI state so detached shutdown never deadlocks @MainActor
        var uniqueVolumes: [(AFPClient, UInt16)] = []
        var seenKeys: Set<String> = []
        for session in browserSessions {
            let key = "\(ObjectIdentifier(session.client)):\(session.volumeID)"
            if seenKeys.insert(key).inserted {
                uniqueVolumes.append((session.client, session.volumeID))
            }
        }
        let clientsToClose = Array(managedClients.values)

        for task in clientEventTasks.values {
            task.cancel()
        }
        clientEventTasks = [:]
        clientNoticeStates = [:]
        for d in diskImageSessions {
            d.close()
        }
        diskImageSessions = []
        browserSessions = []
        getInfoWindows = []
        connectionInfoWindows = []
        volumeSelectState = nil
        loginServer = nil
        managedClients = [:]
        clientContexts = [:]
        _focusedSession = nil
        _focusedGetInfo = nil
        _focusedWindow = nil
        fileClipboard = nil
        activeDrag = nil

        guard !uniqueVolumes.isEmpty || !clientsToClose.isEmpty else { return }

        let group = DispatchGroup()
        group.enter()
        Task.detached(priority: .userInitiated) {
            for (client, volumeID) in uniqueVolumes {
                try? await client.closeVolume(volumeID)
            }
            for client in clientsToClose {
                await client.disconnect()
            }
            group.leave()
        }
        _ = group.wait(timeout: .now() + 1.5)
    }

    // MARK: - Saved Server Helpers

    private func loadLoginPassword(for saved: SavedServer) -> String? {
        GUIKeychain.loadLoginPassword(account: saved.key)
            ?? GUIKeychain.loadLoginPassword(account: saved.legacyKey)
    }

    private func loadVolumePassword(for saved: SavedServer) -> String? {
        GUIKeychain.loadVolumePassword(account: saved.key)
            ?? GUIKeychain.loadVolumePassword(account: saved.legacyKey)
    }

    private func saveServer(
        selection: ServerSelection,
        serverName: String,
        volumeName: String,
        volumePassword: String,
        isGuest: Bool,
        username: String,
        password: String,
        savePassword: Bool,
        preferredReadOnly: Bool,
        preferredOpenInFinder: Bool
    ) {
        let transportType: String
        let host: String
        let port: UInt16
        let iface: String?

        switch selection.transport {
        case .tcp(let h, let p):
            transportType = "tcp"
            host = h
            port = p
            iface = nil
        case .etherTalk(let i, let addr):
            transportType = "ethertalk"
            host = "\(addr.network).\(addr.node).\(addr.socket)"
            port = 0
            iface = i
        case .ltoUDP(let group, let p, let addr):
            transportType = "ltoudp"
            host = "\(addr.network).\(addr.node).\(addr.socket)"
            port = p
            iface = group
        case .tashTalk(let device, let addr):
            transportType = "tashtalk"
            host = "\(addr.network).\(addr.node).\(addr.socket)"
            port = 0
            iface = device
        case .aurp(let peerHost, let peerPort, _, let addr):
            transportType = "aurp"
            host = "\(addr.network).\(addr.node).\(addr.socket)"
            port = peerPort
            iface = peerHost
        }

        let existingSaved = savedServerStore.servers.first(where: { matchesSavedServer($0, selection: selection) })
        let shouldSaveSecrets = savePassword && !isGuest
        let saved = SavedServer(
            name: serverName,
            transportType: transportType,
            host: host,
            port: port,
            interface: iface,
            bonjourName: selection.bonjourName ?? existingSaved?.bonjourName,
            isGuest: isGuest,
            username: username,
            lastVolume: volumeName,
            hasSavedPassword: shouldSaveSecrets,
            preferredReadOnly: preferredReadOnly,
            preferredOpenInFinder: preferredOpenInFinder,
            lastConnected: Date()
        )
        savedServerStore.save(
            server: saved,
            password: shouldSaveSecrets ? password : nil,
            volumePassword: shouldSaveSecrets ? volumePassword : nil
        )
        reconcileChooserSelection()
    }

    func matchesSavedServer(_ saved: SavedServer, selection: ServerSelection) -> Bool {
        switch selection.transport {
        case .tcp(let h, let p):
            guard saved.transportType == "tcp" else { return false }
            if saved.host == h && saved.port == p { return true }
            if let bn = selection.bonjourName, !bn.isEmpty,
               let sbn = saved.bonjourName, !sbn.isEmpty,
               sbn.caseInsensitiveCompare(bn) == .orderedSame {
                return true
            }
            return false
        case .etherTalk(let iface, let addr):
            let addrMatches = saved.transportType == "ethertalk"
                && saved.host == "\(addr.network).\(addr.node).\(addr.socket)"
            if !addrMatches { return false }
            return saved.interface == nil || saved.interface == iface
        case .ltoUDP(let group, let p, let addr):
            let baseMatches = saved.transportType == "ltoudp"
                && saved.host == "\(addr.network).\(addr.node).\(addr.socket)"
                && saved.port == p
            if !baseMatches { return false }
            return saved.interface == nil || saved.interface == group
        case .tashTalk(let device, let addr):
            let baseMatches = saved.transportType == "tashtalk"
                && saved.host == "\(addr.network).\(addr.node).\(addr.socket)"
            if !baseMatches { return false }
            return saved.interface == nil || saved.interface == device
        case .aurp(let peerHost, let peerPort, _, let addr):
            let baseMatches = saved.transportType == "aurp"
                && saved.host == "\(addr.network).\(addr.node).\(addr.socket)"
                && saved.port == peerPort
            if !baseMatches { return false }
            return saved.interface == nil || saved.interface == peerHost
        }
    }

    /// Restore fields from a saved server and initiate connection
    func connectSavedServer(_ saved: SavedServer) {
        stopDiscovery()
        loginMode = saved.isGuest ? 0 : 1
        username = saved.username
        if saved.hasSavedPassword && !saved.isGuest {
            password = loadLoginPassword(for: saved) ?? ""
            pendingVolumePassword = loadVolumePassword(for: saved) ?? ""
            savePassword = true
        } else {
            password = ""
            pendingVolumePassword = ""
            savePassword = false
        }

        let selection: ServerSelection
        switch saved.transportType {
        case "tcp":
            selection = ServerSelection(
                name: saved.name,
                transport: .tcp(host: saved.host, port: saved.port),
                bonjourName: saved.bonjourName
            )
        case "ethertalk":
            guard let addr = try? PlatinumForm.parseAppleTalkAddress(saved.host) else {
                showError(title: "Invalid Server Address", message: "Invalid saved AppleTalk address: \(saved.host)")
                return
            }
            let iface: String
            if let savedIface = saved.interface, !savedIface.isEmpty, availableInterfaces.contains(savedIface) {
                iface = savedIface
            } else if !selectedInterfaceName.isEmpty && selectedInterfaceName != "(none)" {
                iface = selectedInterfaceName
            } else {
                showError(title: "No Network Interface", message: "No Ethernet interface is available for this AppleTalk server.")
                return
            }
            selection = ServerSelection(
                name: saved.name,
                transport: .etherTalk(interface: iface, address: addr)
            )
        case "ltoudp":
            guard let addr = try? PlatinumForm.parseAppleTalkAddress(saved.host) else {
                showError(title: "Invalid Server Address", message: "Invalid saved LToUDP AppleTalk address: \(saved.host)")
                return
            }
            let group = (saved.interface?.isEmpty == false) ? saved.interface! : LToUDPConstants.defaultMulticastGroup
            let port = saved.port > 0 ? saved.port : LToUDPConstants.defaultPort
            selection = ServerSelection(
                name: saved.name,
                transport: .ltoUDP(group: group, port: port, address: addr)
            )
        case "tashtalk":
            guard let addr = try? PlatinumForm.parseAppleTalkAddress(saved.host) else {
                showError(title: "Invalid Server Address", message: "Invalid saved TashTalk AppleTalk address: \(saved.host)")
                return
            }
            let device = (saved.interface?.isEmpty == false) ? saved.interface! : tashTalkDevicePath
            guard !device.isEmpty else {
                showError(title: "No Serial Device", message: "Configure a TashTalk USB serial device in Settings → AppleTalk.")
                return
            }
            selection = ServerSelection(
                name: saved.name,
                transport: .tashTalk(device: device, address: addr)
            )
        case "aurp":
            guard let addr = try? PlatinumForm.parseAppleTalkAddress(saved.host) else {
                showError(title: "Invalid Server Address", message: "Invalid saved AURP AppleTalk address: \(saved.host)")
                return
            }
            guard let peerHost = saved.interface, !peerHost.isEmpty else {
                showError(title: "Invalid AURP Peer", message: "Missing AURP peer host for \(saved.name).")
                return
            }
            let peerPort = saved.port > 0 ? saved.port : AURPConstants.defaultPort
            selection = ServerSelection(
                name: saved.name,
                transport: .aurp(
                    peerHost: peerHost,
                    peerPort: peerPort,
                    localPort: AURPConstants.defaultPort,
                    address: addr
                )
            )
        default:
            return
        }

        if !saved.isGuest && password.isEmpty {
            loginServer = selection
            SetWindowFocus.now(AfterTalkWindowID.login)
            return
        }

        connectToServer(selection)
    }
}
