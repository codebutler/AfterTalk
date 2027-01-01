// WASIDesktopOnlyFallbacks.swift
// AfterTalkGUI
//
// Browser/WASI fallbacks for desktop-only OS services (local Unix/HTTP MCP server,
// macOS FSKit / Linux FUSE 3 filesystem mounts).
// Isolating these here allows all native MCP, FSKit, and ScreenshotCapture
// files to remain 100% free of `#if os(WASI)` guards.

#if os(WASI)

import AFPProtocol
import Foundation
import AfterTalkClient
import AppleTalkCore
import CImGui
import SwiftImGui

// MARK: - Browser WebMCP Bridge & Platinum UI

/// One tool call in the MCP Activity window. Same shape as `MCPActivityEntry` in `AfterTalkMCP`,
/// a module the browser build does not link.
struct MCPActivityEntry: Equatable, Identifiable, Sendable {
    let id: UUID
    let timestamp: Date
    let clientName: String
    let operation: String
    let detail: String
    let succeeded: Bool

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        clientName: String,
        operation: String,
        detail: String,
        succeeded: Bool
    ) {
        self.id = id
        self.timestamp = timestamp
        self.clientName = clientName
        self.operation = operation
        self.detail = detail
        self.succeeded = succeeded
    }
}

/// MainActor observable controller backing AfterTalk's live WebMCP (`navigator.modelContext`)
/// bridge inside WebAssembly. Mirrors native `MCPBridgeService`'s observable properties so
/// shared `SettingsScreen`, `ToolbarScreen`, and `AppState` code needs zero `#if os(WASI)` guards.
@MainActor
final class MCPBridgeService {
    static let maxActivityEntries = 200
    static let settings = StoredSettings<MCPBridgeService>(
        key: "AfterTalkGUI.MCPPreferences.v1",
        fields: [.value("enabled", \.isEnabled), .value("readOnly", \.readOnly)]
    )

    @State var isEnabled: Bool = true
    @State var enableLocalHTTP: Bool = false
    @State var httpPort: String = "8748"
    @State var readOnly: Bool = false

    @State var isListening: Bool = true
    @State var isHTTPListening: Bool = false
    @State var boundHTTPPort: Int = 0
    @State var socketPath: String = "navigator.modelContext"
    @State var statusMessage: String = "WebMCP ready (awaiting browser support)"
    @State var errorMessage: String = ""
    @State var pendingApprovals: [String] = []
    @State var approvedClients: [String] = []
    @State var recentActivity: [MCPActivityEntry] = []
    @State var socketPathCopied: Bool = false

    @State var webMCPBrowserSupported: Bool = false
    @State var webMCPAPIVariant: String = ""
    @State var registeredToolCount: Int = 0

    var isDemoSeeded = false

    init() {
        registeredToolCount = WASIMCPBridge.shared.toolDescriptors.count
        loadPersistedConfig()
        isListening = isEnabled
        updateStatusLine()
    }

    func loadPersistedConfig() { Self.settings.load(into: self) }
    func persistConfig() { Self.settings.save(self) }
    func currentHTTPToken() -> String { "" }

    func startIfEnabled(appState: AppState) {
        WASIMCPBridge.shared.attach(appState: appState)
        isListening = isEnabled
        updateStatusLine()
    }

    func start(appState: AppState, persistStart: Bool = true) {
        WASIMCPBridge.shared.attach(appState: appState)
        isEnabled = true
        if persistStart { persistConfig() }
        isListening = true
        errorMessage = ""
        updateStatusLine()
    }

    func stop(persistStop: Bool = true) {
        isEnabled = false
        if persistStop { persistConfig() }
        isListening = false
        updateStatusLine()
    }

    func restartIfRunning() {
        updateStatusLine()
    }

    func refreshApprovalSnapshot() async {}

    func updateBrowserWebMCPStatus(supported: Bool, registeredCount: Int, apiVariant: String) {
        webMCPBrowserSupported = supported
        if registeredCount > 0 {
            registeredToolCount = registeredCount
        } else {
            registeredToolCount = WASIMCPBridge.shared.toolDescriptors.count
        }
        webMCPAPIVariant = apiVariant
        updateStatusLine()
    }

    func updateStatusLine() {
        guard isListening else {
            statusMessage = "WebMCP is off."
            return
        }
        let toolCount = registeredToolCount > 0
            ? registeredToolCount
            : WASIMCPBridge.shared.toolDescriptors.count
        if webMCPBrowserSupported {
            statusMessage = "WebMCP active (\(toolCount) tools registered)"
        } else {
            statusMessage = "WebMCP ready (awaiting browser support)"
        }
    }

    func recordActivity(
        clientName: String,
        operation: String,
        detail: String,
        succeeded: Bool
    ) {
        let entry = MCPActivityEntry(
            clientName: clientName,
            operation: operation,
            detail: detail,
            succeeded: succeeded
        )
        recentActivity.insert(entry, at: 0)
        if recentActivity.count > Self.maxActivityEntries {
            recentActivity.removeLast(recentActivity.count - Self.maxActivityEntries)
        }
    }

    func clearActivity() {
        recentActivity.removeAll()
    }

    func copySocketPath() {}
}

extension MCPBridgeService {
    var activityPresentation: MCPActivityPresentation {
        let subtitle: String
        let readOnlyPrefix = readOnly ? "Read-Only, " : ""
        if !isListening {
            subtitle = "Start WebMCP here or in Settings > MCP to accept browser AI agent tool calls."
        } else if webMCPBrowserSupported {
            let apiLabel = webMCPAPIVariant.isEmpty
                ? "navigator.modelContext"
                : "navigator.modelContext.\(webMCPAPIVariant)"
            subtitle = "\(readOnlyPrefix)\(apiLabel), Live EtherTalk Phase 2 & AFP 2.2 bridge"
        } else {
            let toolCount = max(registeredToolCount, WASIMCPBridge.shared.toolDescriptors.count)
            subtitle = "\(readOnlyPrefix)Requires browser navigator.modelContext, \(toolCount) tools ready via window.aftertalkMCP"
        }

        let position: ImVec2? = if let workArea = WASIAssetRegistry.hostWorkArea {
            ImVec2(workArea.x + 18, workArea.y + min(492, max(18, workArea.height - 370)))
        } else if WASIVirtualEnvironment.isVirtualLANMode {
            ImVec2(18, 492)
        } else {
            nil
        }

        return MCPActivityPresentation(
            title: statusMessage,
            subtitle: subtitle,
            emptyMessage: "No WebMCP tool calls recorded yet.",
            size: WASIVirtualEnvironment.isVirtualLANMode ? ImVec2(656, 352) : ImVec2(760, 400),
            position: position,
            minSize: ImVec2(520, 260),
            columnWidths: (time: 58, client: 102, tool: 112)
        )
    }
}

extension SettingsScreen {
    @UIBuilder func renderMCPHeader(width: Float) -> Void {
        let mcp = appState.mcpService
        let subtitle: String
        let control: SettingsServiceControl

        if !mcp.isListening {
            subtitle = "Turn on WebMCP to expose AfterTalk's live AppleTalk & AFP tools via navigator.modelContext."
            control = .stopped(canStart: true) { [self] in mcp.start(appState: appState) }
        } else if mcp.webMCPBrowserSupported {
            subtitle = "Browser navigator.modelContext connected, Live Classic Mac LAN tools active."
            control = .running { mcp.stop() }
        } else {
            subtitle = "Awaiting browser navigator.modelContext support, Tools ready via window.aftertalkMCP."
            control = .running { mcp.stop() }
        }

        renderPaneHeader(
            id: "mcp",
            icon: SystemIconTextures.shared.mcp32,
            title: mcp.statusMessage,
            subtitle: subtitle,
            width: width,
            monitor: SettingsMonitorAction("Activity...", tooltip: "Open MCP Activity") { [self] in
                appState.openMCPActivityWindow()
            },
            serviceControl: control
        )
    }

    @UIBuilder func renderMCPBody(width: Float) -> Void {
        let mcp = appState.mcpService
        let boxInnerWidth: Float = width - 20

        PlatinumGroupBox("Browser WebMCP (navigator.modelContext)", width: width) {
            let readOnlyBinding = Binding<Bool>(
                get: { mcp.readOnly },
                set: { newValue in
                    guard newValue != mcp.readOnly else { return }
                    mcp.readOnly = newValue
                    mcp.persistConfig()
                    mcp.updateStatusLine()
                }
            )
            Checkbox("Read-Only Mode (disable AFP writes, deletes, and ANA remote input)", value: readOnlyBinding)
            Spacing()
            Caption("Exposes AfterTalk's live EtherTalk Phase 2, AFP 2.2, Apple Network Assistant, and AppleScript tools to browser AI agents with zero local server required.")
        }

        Spacing()

        let tools = WASIMCPBridge.shared.toolDescriptors
        let tableH = max(140, (UI.contentRegionAvail.y - PlatinumGroupBox.chromeHeight()).rounded(.down))
        PlatinumGroupBox("Registered Tools (\(tools.count))", width: width) {
            ListTable(
                "##wasi_mcp_tools_table",
                columns: 2,
                size: ImVec2(boxInnerWidth, tableH)
            ) {
                TableSetupColumn("Tool", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 160)
                TableSetupColumn("Description", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 1.0)
                TableSetupScrollFreeze(cols: 0, rows: 1)
                TableHeadersRow()

                ForEachIndex(0..<tools.count) { i in
                    let tool = tools[i]
                    TableNextRow()
                    TableNextColumn()
                    Text(tool.name)
                    TableNextColumn()
                    Text(tool.description).tooltip(tool.description)
                }
            }
        }
    }
}

// MARK: - OS Volume Mounting Fallback (FSKit / FUSE 3)

/// Wire payload emitted to JS `aftertalk_yorefs_mount` when mounting from AfterTalk GUI.
private struct YoreFSMountRequestPayload: Encodable {
    let server: String
    let serverName: String
    let volume: String
    let username: String
    let password: String
    let volumePassword: String
    let isGuest: Bool
    let readOnly: Bool
    let reveal: Bool
}

/// Wire snapshot pushed from JS `aftertalk_yorefs_sync_mounts` whenever YoreFS mounts change.
private struct YoreFSMountSnapshot: Decodable {
    let path: String
    let volume: String
    let server: String
    let address: String?
    let sourceURL: String?
    let readOnly: Bool?
    let totalBytes: UInt64?
    let freeBytes: UInt64?
    let hasRegisteredCredentials: Bool?
}

@MainActor
final class FSKitMountService {
    static let extensionBundleID = "com.codebutler.aftertalk.fs"
    static let helperPlistName = "com.codebutler.aftertalk.helper.plist"

    @State var mountedVolumes: [MountedVolumeEntry] = []
    @State var selectedMountID: String? = nil
    /// Only the virtual LAN demo hosts YoreFS; standalone and `/admin/` pages reject every mount request.
    /// The host page selects LAN mode before `wasi_gui_init`, so this is settled when the service is created.
    @State var extensionStatus: ExtensionStatusKind = WASIVirtualEnvironment.isVirtualLANMode ? .enabled : .unavailable
    @State var helperStatus: HelperDaemonStatusKind = .notFound
    @State var cliSymlinkStatus: CLISymlinkStatus = .notInstalled
    @State var cliInstallError: String = ""
    @State var linuxFuseStatus: LinuxFuseStatusInfo = .unavailable
    @State var linuxMountBaseDirectory: String = "/Volumes"
    @State var isMounting: Bool = false
    /// Idle status line; empty where `extensionStatus` reports that this page cannot mount.
    private static var idleStatusMessage: String {
        WASIVirtualEnvironment.isVirtualLANMode
            ? "Mounted volumes appear on the desktop."
            : ""
    }
    @State var statusMessage: String = FSKitMountService.idleStatusMessage
    @State var errorMessage: String = ""
    @State var helperErrorMessage: String? = nil

    private var nextReqID: UInt32 = 1
    private var activeReqID: UInt32? = nil
    private var mountAddresses: [String: String] = [:]
    private var mountNeedsHostCredentials: Set<String> = []
    private var guiMountCredentials: [String: (username: String, password: String, volumePassword: String)] = [:]

    init() {}
    /// The page has the mounts, not the app.
    var mountedTransports: [ServerSelection.Transport] { [] }
    var onMountedTransportsChanged: (() -> Void)?
    /// The page mounts what it can reach itself.
    func canMount(_ transport: ServerSelection.Transport) -> Bool { extensionStatus.isWorking }
    var resolvedLinuxMountBaseDirectory: String { "/Volumes" }
    func setLinuxMountBaseDirectory(_ path: String) { linuxMountBaseDirectory = path }
    var selectedMountEntry: MountedVolumeEntry? {
        guard let id = selectedMountID else { return nil }
        return mountedVolumes.first(where: { $0.id == id })
    }
    var isRunningFromApplications: Bool { false }
    var needsMoveToApplications: Bool { false }
    func refreshAll() {}
    func refreshCLISymlinkStatus() {}
    func resolvedMCPCommandPath(platform: MountPlatformKind = .current) -> String {
        _ = platform
        return "aft"
    }
    func installCLISymlink() {}
    func refreshLinuxFuseStatus() {}
    func refreshHelperStatus() {}
    func registerHelperDaemon() {}
    func refreshExtensionStatus() async {}
    func openSystemExtensionSettings() {}
    func moveToApplicationsAndScheduleRelaunch() -> Bool { false }
    func refreshMountedVolumes() {}

    func mountVolume(
        selection: ServerSelection,
        volumeName: String,
        volumePassword: String? = nil,
        username: String,
        password: String,
        isGuest: Bool,
        loggedInWith _: AFPClient? = nil,
        readOnly: Bool = false,
        keepPasswordInKeychain: Bool,
        revealInFinder: Bool = true
    ) {
        _ = keepPasswordInKeychain
        let volumePassword = volumePassword ?? ""
        let targetSpec: String = {
            switch selection.transport {
            case .etherTalk(_, let addr),
                 .ltoUDP(_, _, let addr),
                 .tashTalk(_, let addr),
                 .aurp(_, _, _, let addr):
                return "\(addr.network).\(addr.node).\(addr.socket)"
            case .tcp(let host, let port):
                return port == 548 ? host : "\(host):\(port)"
            }
        }()

        let reqID = nextReqID
        nextReqID &+= 1
        if nextReqID == 0 { nextReqID = 1 }
        activeReqID = reqID
        isMounting = true
        errorMessage = ""
        statusMessage = "Mounting \"\(volumeName)\" into /Volumes/..."

        let credKey = "\(selection.name.lowercased())|\(volumeName.lowercased())"
        let hasLogin = !isGuest && !username.isEmpty
        if hasLogin || !volumePassword.isEmpty {
            guiMountCredentials[credKey] = (
                username: hasLogin ? username : "", password: hasLogin ? password : "", volumePassword: volumePassword
            )
        } else {
            guiMountCredentials.removeValue(forKey: credKey)
        }

        let payload = YoreFSMountRequestPayload(
            server: targetSpec,
            serverName: selection.name,
            volume: volumeName,
            username: username,
            password: password,
            volumePassword: volumePassword,
            isGuest: isGuest,
            readOnly: readOnly,
            reveal: revealInFinder
        )
        guard let data = try? JSONEncoder().encode(payload) else {
            isMounting = false
            activeReqID = nil
            errorMessage = "The volume could not be mounted."
            return
        }
        WASIAssetRegistry.requestYoreFSMount(reqID: reqID, payloadData: data)
    }

    func unmountVolume(_ entry: MountedVolumeEntry) {
        errorMessage = ""
        statusMessage = "Unmounting \"\(entry.name)\"..."
        WASIAssetRegistry.requestYoreFSUnmount(mountPath: entry.mountPoint.path)
    }

    /// Where to open a mounted volume: its address where that is known, because two servers can have
    /// the same name.
    private func openingHost(of entry: MountedVolumeEntry) -> String {
        mountAddresses[entry.mountPoint.path] ?? entry.serverHost
    }

    /// The mounted volume `name` of the server `host`, a name or an address, or of any if it is empty.
    func mountedVolume(named name: String, host: String) -> MountedVolumeEntry? {
        mountedVolumes.first { entry in
            AppleTalkNameCodec.equalsCaseInsensitive(entry.name, name)
                && (host.isEmpty || openingHost(of: entry) == host
                    || AppleTalkNameCodec.equalsCaseInsensitive(entry.serverHost, host))
        }
    }

    func revealInFinder(_ entry: MountedVolumeEntry) {
        let mountPath = entry.mountPoint.path
        let credKey = "\(entry.serverHost.lowercased())|\(entry.name.lowercased())"
        let cachedCreds = guiMountCredentials[credKey]

        if let appState = WASIVirtualEnvironment.shared.boundAppState {
            // Focus immediately if a Platinum Finder window for this mounted share is already open.
            if let existing = WASIVirtualEnvironment.shared.findOpenBrowserSession(
                host: openingHost(of: entry),
                volume: entry.name,
                appState: appState
            ) {
                WASIVirtualEnvironment.shared.focusBrowserSession(existing, appState: appState)
                return
            }

            // If this share was mounted from Ghostty Terminal with registered credentials that
            // only the JS YoreFS host holds, round-trip via `aftertalk_yorefs_reveal` so the
            // host forwards the credentials into `wasi_gui_open_mounted_volume`.
            if mountNeedsHostCredentials.contains(mountPath),
               cachedCreds == nil,
               WASIVirtualEnvironment.isVirtualLANMode {
                WASIAssetRegistry.requestYoreFSReveal(mountPath: mountPath)
                return
            }

            WASIVirtualEnvironment.shared.openMountedVolume(
                host: openingHost(of: entry),
                volume: entry.name,
                username: cachedCreds?.username ?? "",
                password: cachedCreds?.password ?? "",
                volumePassword: cachedCreds?.volumePassword ?? "",
                isReadOnly: entry.isReadOnly,
                appState: appState
            )
            return
        }

        WASIAssetRegistry.requestYoreFSReveal(mountPath: mountPath)
    }

    @discardableResult
    func stopAllManagedMounts() -> Task<Void, Never> {
        for entry in mountedVolumes {
            WASIAssetRegistry.requestYoreFSUnmount(mountPath: entry.mountPoint.path)
        }
        mountedVolumes = []
        selectedMountID = nil
        mountAddresses.removeAll()
        mountNeedsHostCredentials.removeAll()
        guiMountCredentials.removeAll()
        return Task {}
    }

    func applySyncedMounts(jsonData: Data) {
        guard let decoded = try? JSONDecoder().decode([YoreFSMountSnapshot].self, from: jsonData) else {
            return
        }
        // The passwords of volumes that are gone. An eject that failed keeps its volume, and so its password.
        let paths = Set(decoded.map(\.path))
        for entry in mountedVolumes where !paths.contains(entry.id) {
            guiMountCredentials["\(entry.serverHost.lowercased())|\(entry.name.lowercased())"] = nil
        }
        var nextAddresses: [String: String] = [:]
        var nextNeedsCreds: Set<String> = []
        mountedVolumes = decoded.map { item in
            if let addr = item.address, !addr.isEmpty {
                nextAddresses[item.path] = addr
            }
            if item.hasRegisteredCredentials == true {
                nextNeedsCreds.insert(item.path)
            }
            return MountedVolumeEntry(
                id: item.path,
                name: item.volume.isEmpty ? URL(fileURLWithPath: item.path).lastPathComponent : item.volume,
                sourceURL: item.sourceURL ?? item.path,
                serverHost: item.server.isEmpty ? "AfterTalk LAN" : item.server,
                mountPoint: URL(fileURLWithPath: item.path, isDirectory: true),
                isReadOnly: item.readOnly ?? false,
                totalBytes: item.totalBytes ?? 0,
                freeBytes: item.freeBytes ?? 0
            )
        }
        mountAddresses = nextAddresses
        mountNeedsHostCredentials = nextNeedsCreds
        if let selected = selectedMountID, !mountedVolumes.contains(where: { $0.id == selected }) {
            selectedMountID = mountedVolumes.first?.id
        } else if selectedMountID == nil {
            selectedMountID = mountedVolumes.first?.id
        }
        if !isMounting {
            statusMessage = mountedVolumes.isEmpty
                ? Self.idleStatusMessage
                : "\(mountedVolumes.count) volume\(mountedVolumes.count == 1 ? "" : "s") mounted on the desktop."
        }
    }

    /// Takes the result of a mount, or with `reqID` 0, which no mount has, of an eject that failed.
    func handleMountComplete(reqID: UInt32, succeeded: Bool, message: String) {
        if activeReqID == nil || activeReqID == reqID {
            isMounting = false
            activeReqID = nil
        }
        if succeeded {
            errorMessage = ""
            statusMessage = message.isEmpty ? "Volume mounted on the desktop." : message
        } else {
            errorMessage = message.isEmpty ? "The volume could not be mounted on the desktop." : message
            statusMessage = ""
        }
    }
}

#endif
