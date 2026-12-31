// WASIDesktopOnlyFallbacks.swift
// AfterTalkGUI
//
// Browser/WASI fallbacks for desktop-only OS services (local Unix/HTTP MCP server,
// macOS FSKit / Linux FUSE 3 filesystem mounts, and privileged UDP BSDP/TFTP NetBoot).
// Isolating these here allows all native MCP, FSKit, NetBoot, and ScreenshotCapture
// files to remain 100% free of `#if os(WASI)` guards.

#if os(WASI)

import Foundation
import AfterTalkClient
import AppleTalkCore
import CImGui
import NetBootServer
import SwiftImGui

// MARK: - Browser WebMCP Bridge & Platinum UI

/// Recent WebMCP tool call entry rendered in AfterTalk's Classic Mac OS 9 Platinum
/// **MCP Activity** window (`MCPActivityScreen`).
struct WASIMCPActivityEntry: Equatable, Identifiable, Sendable {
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
    @State var recentActivity: [WASIMCPActivityEntry] = []
    @State var socketPathCopied: Bool = false

    @State var webMCPBrowserSupported: Bool = false
    @State var webMCPAPIVariant: String = ""
    @State var registeredToolCount: Int = 0

    var isDemoSeeded = false

    init() {
        registeredToolCount = WASIMCPBridge.shared.toolDescriptors.count
        updateStatusLine()
    }

    func loadPersistedConfig() {}
    func persistConfig() {}
    func currentHTTPToken() -> String { "" }

    func startIfEnabled(appState: AppState) {
        WASIMCPBridge.shared.attach(appState: appState)
        isListening = isEnabled
        updateStatusLine()
    }

    func start(appState: AppState, persistStart: Bool = true) {
        _ = persistStart
        WASIMCPBridge.shared.attach(appState: appState)
        isEnabled = true
        isListening = true
        errorMessage = ""
        updateStatusLine()
    }

    func stop(persistStop: Bool = true) {
        _ = persistStop
        isEnabled = false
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
        let entry = WASIMCPActivityEntry(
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

extension AppState {
    func openMCPSettingsWindow() {
        openSettingsWindow(tab: 10)
    }

    func openMCPActivityWindow() {
        showMCPActivity = true
        SetWindowFocus.now(AfterTalkWindowID.mcpActivity)
    }

    func openMCPAgentInstructions(source: MCPAgentInstructionsSource = .settings, commandPath: String? = nil) {
        let resolved: String
        if let commandPath, !commandPath.isEmpty {
            resolved = commandPath
        } else if source == .setupWizard {
            resolved = setupWizard.mcpCommandPath(appState: self)
        } else {
            resolved = fskitService.resolvedMCPCommandPath(platform: mountUIPlatform)
        }
        mcpAgentInstructions.prepare(source: source, commandPath: resolved)
        showMCPAgentInstructions = true
        SetWindowFocus.now(AfterTalkWindowID.mcpAgentInstructions)
    }

    func closeMCPAgentInstructions() {
        showMCPAgentInstructions = false
        mcpAgentInstructions.clearCopied()
        if case .mcpAgentInstructions = _focusedWindow {
            _focusedWindow = nil
        }
    }
}

/// Classic Mac OS 9 Platinum live **MCP Activity** window for browser WebMCP
/// (`navigator.modelContext`), matching native `MCPActivityScreen`'s exact layout:
/// beveled `ServiceHeaderBar` + 4-column Geneva tool-call audit log + classic footer bar.
@MainActor
struct MCPActivityScreen: Screen {
    let appState: AppState

    private var mcp: MCPBridgeService { appState.mcpService }

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    @UIBuilder var body: Void {
        let defaultSize = WASIVirtualEnvironment.isVirtualLANMode
            ? ImVec2(656, 352)
            : ImVec2(760, 400)
        let defaultPos: ImVec2? = if let workArea = WASIAssetRegistry.hostWorkArea {
            ImVec2(workArea.x + 18, workArea.y + min(492, max(18, workArea.height - 370)))
        } else if WASIVirtualEnvironment.isVirtualLANMode {
            ImVec2(18, 492)
        } else {
            nil
        }

        Window("MCP Activity\(AfterTalkWindowID.mcpActivity)",
               open: appState.$showMCPActivity,
               size: defaultSize,
               sizeCondition: .firstUseEver,
               position: defaultPos,
               positionCondition: .firstUseEver,
               minSize: ImVec2(520, 260),
               maxSize: ImVec2(1400, 1000),
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .mcpActivity }

            ContentRegion { [self] avail in
                let headerTitle = mcp.statusMessage
                let headerSubtitle: String
                let headerControl: ServiceHeaderControl
                let roPrefix = mcp.readOnly ? "Read-Only, " : ""

                if !mcp.isListening {
                    headerSubtitle = "Start WebMCP here or in Settings → MCP to accept browser AI agent tool calls."
                    headerControl = .stopped(canStart: true) { [self] in
                        mcp.start(appState: appState)
                    }
                } else if mcp.webMCPBrowserSupported {
                    let apiLabel = mcp.webMCPAPIVariant.isEmpty
                        ? "navigator.modelContext"
                        : "navigator.modelContext.\(mcp.webMCPAPIVariant)"
                    headerSubtitle = "\(roPrefix)\(apiLabel), Live EtherTalk Phase 2 & AFP 2.2 bridge"
                    headerControl = .running { [self] in mcp.stop() }
                } else {
                    let toolCount = max(mcp.registeredToolCount, WASIMCPBridge.shared.toolDescriptors.count)
                    headerSubtitle = "\(roPrefix)Requires browser navigator.modelContext, \(toolCount) tools ready via window.aftertalkMCP"
                    headerControl = .running { [self] in mcp.stop() }
                }

                ServiceHeaderBar(
                    id: "mcp_act",
                    icon: SystemIconTextures.shared.mcp32,
                    title: headerTitle,
                    subtitle: headerSubtitle,
                    width: avail.x,
                    secondaryAction: ServiceHeaderAction("Settings...", tooltip: "Open MCP Settings") { [self] in
                        appState.openMCPSettingsWindow()
                    },
                    serviceControl: headerControl
                )
            }

            ContentRegion { [self] avail in
                let tableW = max(240, avail.x)
                let clearW: Float = 68
                let footerReserve: Float = 30
                let tableH = max(100, avail.y - footerReserve)

                ListFontScope {
                    Table(
                        "##mcp_activity_log",
                        columns: 4,
                        flags: PlatinumForm.tableFlags,
                        outerSize: ImVec2(tableW, tableH)
                    ) {
                        TableSetupColumn("Time", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 58)
                        TableSetupColumn("Client", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 102)
                        TableSetupColumn("Tool", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 112)
                        TableSetupColumn("Details", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 1.0)
                        TableSetupScrollFreeze(cols: 0, rows: 1)
                        TableHeadersRow()

                        let entries = mcp.recentActivity
                        if entries.isEmpty {
                            TableNextRow()
                            TableNextColumn()
                            TextDisabled("No WebMCP tool calls recorded yet.")
                            TableNextColumn()
                            TableNextColumn()
                            TableNextColumn()
                        } else {
                            ForEachIndex(0..<entries.count) { i in
                                let entry = entries[i]
                                TableNextRow()

                                TableNextColumn()
                                Text(Self.timeFormatter.string(from: entry.timestamp))

                                TableNextColumn()
                                Text(entry.clientName)

                                TableNextColumn()
                                if entry.succeeded {
                                    Text(entry.operation)
                                } else {
                                    Text(entry.operation)
                                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                                }

                                TableNextColumn()
                                Text(entry.detail).tooltip(entry.detail)
                            }
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
                }

                Spacing()
                let footerOriginX = UI.cursorPos.x
                let summaryText = mcp.recentActivity.isEmpty
                    ? "No WebMCP tool calls recorded yet."
                    : "Showing \(PlatinumForm.plural(mcp.recentActivity.count, "recent tool call"))."
                Caption(summaryText).alignTextToFramePadding()
                SameLine(spacing: 0)
                SetCursorPosX(max(footerOriginX + 200, footerOriginX + tableW - clearW))
                BeginDisabled(mcp.recentActivity.isEmpty) { [self] in
                    Button("Clear##mcp_log_clear", size: ImVec2(clearW, 0)) {
                        mcp.clearActivity()
                    }
                }
            }
        }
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
                    mcp.updateStatusLine()
                }
            )
            Checkbox("Read-Only Mode (disable AFP writes, deletes, and ANA remote input)", value: readOnlyBinding)
            Spacing()
            Caption("Exposes AfterTalk's live EtherTalk Phase 2, AFP 2.2, Apple Network Assistant, and AppleScript tools to browser AI agents with zero local server required.")
        }

        Spacing()

        let tools = WASIMCPBridge.shared.toolDescriptors
        let tableH = max(140, (UI.contentRegionAvail.y - 28).rounded(.down))
        PlatinumGroupBox("Registered Tools (\(tools.count))", width: width) {
            ListFontScope {
                Table(
                    "##wasi_mcp_tools_table",
                    columns: 2,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(boxInnerWidth, tableH)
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
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
            }
        }
    }
}

// MARK: - OS Volume Mounting Fallback (FSKit / FUSE 3)

struct MountedVolumeEntry: Identifiable, Sendable {
    let id: String
    let name: String
    let sourceURL: String
    let serverHost: String
    let mountPoint: URL
    let isReadOnly: Bool
    let totalBytes: UInt64
    let freeBytes: UInt64
}

enum ExtensionStatusKind: Equatable {
    case checking
    case enabled
    case disabled
    case notInstalled
    case unavailable
    case error(String)

    var label: String {
        switch self {
        case .checking: return "Checking..."
        case .enabled: return "Enabled"
        case .disabled: return "Disabled"
        case .notInstalled: return "Not Installed"
        case .unavailable: return "Requires macOS 15.4+"
        case .error(let msg): return "Unavailable (\(msg))"
        }
    }

    var isWorking: Bool { self == .enabled }
}

enum HelperDaemonStatusKind: Equatable {
    case checking
    case enabled
    case requiresApproval
    case notRegistered
    case notFound
    case error(String)

    var label: String {
        switch self {
        case .checking: return "Checking..."
        case .enabled: return "Enabled"
        case .requiresApproval: return "Approval Required"
        case .notRegistered: return "Disabled"
        case .notFound: return "Not Installed"
        case .error(let msg): return "Unavailable (\(msg))"
        }
    }

    var isWorking: Bool { self == .enabled }
}

/// Wire payload emitted to JS `aftertalk_yorefs_mount` when mounting from AfterTalk GUI.
private struct YoreFSMountRequestPayload: Encodable {
    let server: String
    let serverName: String
    let volume: String
    let username: String
    let password: String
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
            ? "Volumes mount into YoreFS (/Volumes/) and open in AfterTalk Finder."
            : ""
    }
    @State var statusMessage: String = FSKitMountService.idleStatusMessage
    @State var errorMessage: String = ""

    private var nextReqID: UInt32 = 1
    private var activeReqID: UInt32? = nil
    private var mountAddresses: [String: String] = [:]
    private var mountNeedsHostCredentials: Set<String> = []
    private var guiMountCredentials: [String: (username: String, password: String)] = [:]

    init() {}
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
        readOnly: Bool = false,
        keepPasswordInKeychain: Bool,
        revealInFinder: Bool = true
    ) {
        _ = (volumePassword, keepPasswordInKeychain)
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
        if !isGuest && !username.isEmpty {
            guiMountCredentials[credKey] = (username: username, password: password)
        } else {
            guiMountCredentials.removeValue(forKey: credKey)
        }

        let payload = YoreFSMountRequestPayload(
            server: targetSpec,
            serverName: selection.name,
            volume: volumeName,
            username: username,
            password: password,
            isGuest: isGuest,
            readOnly: readOnly,
            reveal: revealInFinder
        )
        guard let data = try? JSONEncoder().encode(payload) else {
            isMounting = false
            activeReqID = nil
            errorMessage = "Failed to encode YoreFS mount request."
            return
        }
        WASIAssetRegistry.requestYoreFSMount(reqID: reqID, payloadData: data)
    }

    func unmountVolume(_ entry: MountedVolumeEntry) {
        errorMessage = ""
        statusMessage = "Unmounting \"\(entry.name)\"..."
        guiMountCredentials.removeValue(forKey: "\(entry.serverHost.lowercased())|\(entry.name.lowercased())")
        WASIAssetRegistry.requestYoreFSUnmount(mountPath: entry.mountPoint.path)
    }

    func revealInFinder(_ entry: MountedVolumeEntry) {
        let mountPath = entry.mountPoint.path
        let credKey = "\(entry.serverHost.lowercased())|\(entry.name.lowercased())"
        let cachedCreds = guiMountCredentials[credKey]

        if let appState = WASIVirtualEnvironment.shared.boundAppState {
            // Focus immediately if a Platinum Finder window for this mounted share is already open.
            if let existing = WASIVirtualEnvironment.shared.findOpenBrowserSession(
                host: entry.serverHost,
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

            let targetHost = (mountAddresses[mountPath]?.isEmpty == false)
                ? mountAddresses[mountPath]!
                : entry.serverHost
            WASIVirtualEnvironment.shared.openMountedVolume(
                host: targetHost,
                volume: entry.name,
                username: cachedCreds?.username ?? "",
                password: cachedCreds?.password ?? "",
                isReadOnly: entry.isReadOnly,
                appState: appState
            )
            return
        }

        WASIAssetRegistry.requestYoreFSReveal(mountPath: mountPath)
    }

    func stopAllManagedMounts() {
        for entry in mountedVolumes {
            WASIAssetRegistry.requestYoreFSUnmount(mountPath: entry.mountPoint.path)
        }
        mountedVolumes = []
        selectedMountID = nil
        mountAddresses.removeAll()
        mountNeedsHostCredentials.removeAll()
        guiMountCredentials.removeAll()
    }

    func applySyncedMounts(jsonData: Data) {
        guard let decoded = try? JSONDecoder().decode([YoreFSMountSnapshot].self, from: jsonData) else {
            return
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
                : "\(mountedVolumes.count) volume\(mountedVolumes.count == 1 ? "" : "s") mounted in YoreFS."
        }
    }

    func handleMountComplete(reqID: UInt32, succeeded: Bool, message: String) {
        if activeReqID == nil || activeReqID == reqID {
            isMounting = false
            activeReqID = nil
        }
        if succeeded {
            errorMessage = ""
            statusMessage = message.isEmpty ? "Volume mounted in YoreFS." : message
        } else {
            errorMessage = message.isEmpty ? "Failed to mount volume in YoreFS." : message
            statusMessage = ""
        }
    }
}

// MARK: - NetBoot Server Fallback

struct NetBootActivityRow: Sendable, Equatable, Identifiable {
    let id: String
    let protocolLabel: String
    let clientLabel: String
    let hardwareOrIPLabel: String
    let detailLabel: String
    let timestamp: Date
}

@MainActor
final class NetBootSharingService {
    @State var selectedModeTab: Int32 = 0
    @State var enablePowerPCNetBoot: Bool = true
    @State var imagesDirectory: String = ""
    @State var serverIPText: String = "127.0.0.1"
    @State var serverName: String = "AfterTalk NetBoot"
    @State var tftpPortText: String = "69"
    @State var bsdpPortText: String = "67"
    @State var afpPortText: String = "548"
    @State var startAFPServer: Bool = true
    @State var autoStart: Bool = false

    @State var enableNetBoot1: Bool = false
    @State var netBoot1RangeText: String = ""
    @State var netBoot1MaskText: String = "255.255.255.0"
    @State var netBoot1ReservationsText: String = ""
    @State var showReservationsModal: Bool = false
    @State var selectedReservationIndex: Int32 = -1
    @State var draftReservationMAC: String = ""
    @State var draftReservationIP: String = ""
    @State var reservationModalError: String = ""

    var staticReservationsList: [NetBoot1StaticReservationEntry] {
        NetBoot1StaticReservationEntry.parseList(netBoot1ReservationsText)
    }

    var canAddDraftReservation: Bool {
        NetBootMACAddress(string: draftReservationMAC) != nil
            && NetBootIPv4(string: draftReservationIP) != nil
    }

    func openReservationsModal() {
        draftReservationMAC = ""
        draftReservationIP = ""
        reservationModalError = ""
        selectedReservationIndex = staticReservationsList.isEmpty ? -1 : 0
        showReservationsModal = true
    }

    func addDraftReservation() {
        guard let mac = NetBootMACAddress(string: draftReservationMAC) else {
            reservationModalError = "Enter a valid MAC address (e.g. 00:05:02:8a:14:c2)."
            return
        }
        guard let ip = NetBootIPv4(string: draftReservationIP) else {
            reservationModalError = "Enter a valid IPv4 address (e.g. 172.29.84.201)."
            return
        }
        var entries = staticReservationsList
        let entry = NetBoot1StaticReservationEntry(mac: mac.description, ip: ip.description)
        if let idx = entries.firstIndex(where: { $0.mac == entry.mac }) {
            entries[idx] = entry
            selectedReservationIndex = Int32(idx)
        } else {
            entries.append(entry)
            selectedReservationIndex = Int32(entries.count - 1)
        }
        netBoot1ReservationsText = NetBoot1StaticReservationEntry.formatList(entries)
        draftReservationMAC = ""
        draftReservationIP = ""
        reservationModalError = ""
    }

    func removeSelectedReservation() {
        var entries = staticReservationsList
        let idx = Int(selectedReservationIndex)
        guard idx >= 0, idx < entries.count else { return }
        entries.remove(at: idx)
        netBoot1ReservationsText = NetBoot1StaticReservationEntry.formatList(entries)
        selectedReservationIndex = entries.isEmpty ? -1 : Int32(min(idx, entries.count - 1))
        reservationModalError = ""
    }

    @State var enableApple2: Bool = false
    @State var apple2BootDirectory: String = ""
    @State var apple2Interface: String = ""
    @State var apple2Zone: String = "*"
    @State var apple2SocketText: String = "3"
    @State var apple2EnableAFP: Bool = true
    @State var apple2AFPVolumeDirectory: String = ""
    @State var apple2AFPVolumeName: String = A2BootConstants.defaultAFPVolumeName
    @State var apple2AFPAllowGuest: Bool = true

    var clientsDirectory: String = ""
    var bindHost: String = "0.0.0.0"
    var sharedVolumeName: String = "NetBootSP0"
    var shadowVolumeName: String = "NetBootClients"
    var afpUsername: String = "netboot"
    var afpPassword: String = "netboot"
    var defaultShadowSizeBytes: UInt64 = 128 * 1024 * 1024
    var netBoot1RouterText: String = ""
    var netBoot1DNSText: String = ""
    var netBoot1LeaseSeconds: UInt32 = 86400
    var apple2ProDOS16BootBlocksPath: String = ""
    var apple2IIeBootBlocksPath: String = ""
    var apple2ProDOS16ImagePath: String = ""

    @State var isRunning: Bool = false
    @State var isStarting: Bool = false
    @State var statusMessage: String = "NetBoot Server is off."
    @State var errorMessage: String = ""

    @State var boundTFTPPort: UInt16? = nil
    @State var boundBSDPPort: UInt16? = nil
    @State var boundAFPPort: UInt16? = nil
    @State var afpRunning: Bool = false
    @State var afpConnectedClients: Int = 0

    @State var bsdpListCount: UInt64 = 0
    @State var bsdpSelectCount: UInt64 = 0
    @State var netBoot1Count: UInt64 = 0
    @State var tftpTransfersCompleted: UInt64 = 0
    @State var tftpBytesSent: UInt64 = 0

    @State var apple2Running: Bool = false
    @State var apple2BoundAddress: String = ""
    @State var apple2RegisteredNBPTypes: [String] = []
    @State var apple2BootFiles: [A2BootFileInfo] = []
    @State var apple2BlocksServed: UInt64 = 0
    @State var apple2BytesServed: UInt64 = 0
    @State var apple2CompletedBoots: UInt64 = 0
    @State var apple2AFPRunning: Bool = false
    @State var apple2AFPConnectedClients: Int = 0

    @State var discoveredImages: [NetBootImageSet] = []
    @State var recentActivity: [NetBootActivityRow] = []
    @State var activityFilterIndex: Int32 = 0

    init() {}

    var resolvedImagesDirectoryURL: URL { URL(fileURLWithPath: imagesDirectory, isDirectory: true) }
    var resolvedApple2BootDirectoryURL: URL { URL(fileURLWithPath: apple2BootDirectory, isDirectory: true) }
    var resolvedClientsDirectoryURL: URL { URL(fileURLWithPath: clientsDirectory, isDirectory: true) }
    var parsedServerIP: NetBootIPv4? { NetBootIPv4(string: serverIPText) }
    var parsedTFTPPort: UInt16? { UInt16(tftpPortText) }
    var parsedBSDPPort: UInt16? { UInt16(bsdpPortText) }
    var parsedAFPPort: UInt16? { UInt16(afpPortText) }
    var parsedApple2Socket: UInt8? { UInt8(apple2SocketText) }
    var parsedNetBoot1Range: NetBoot1IPRange? { nil }
    var parsedNetBoot1Reservations: (map: [NetBootMACAddress: NetBootIPv4], invalidToken: String?) { ([:], nil) }
    var hasPrivilegedPort: Bool { false }
    var canStart: Bool { false }

    func persistConfig() {}
    func rescanImages() {}
    func reloadImages() async -> [NetBootImageSet] { [] }
    func start(availableInterfaces: [String] = [], useXPC: Bool = false, allowEphemeralPort: Bool = false) {
        _ = (availableInterfaces, useXPC, allowEphemeralPort)
        errorMessage = "NetBoot Server requires the native desktop app."
    }
    func stop(persistStop: Bool = true) {
        _ = persistStop
        isRunning = false
        isStarting = false
        statusMessage = "NetBoot Server is off."
    }
    func clearActivityLog() { recentActivity = [] }
    func seedDemo(withNetBoot1: Bool = false, withApple2: Bool = false) { _ = (withNetBoot1, withApple2) }
    func clearDemo() { recentActivity = [] }
}

#endif
