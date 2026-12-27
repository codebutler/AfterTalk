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
import CImGui
import NetBootServer
import SwiftImGui

// MARK: - MCP Bridge Fallback

@MainActor
final class MCPBridgeService {
    @State var isEnabled: Bool = false
    @State var enableLocalHTTP: Bool = false
    @State var httpPort: String = "8748"
    @State var readOnly: Bool = false

    @State var isListening: Bool = false
    @State var isHTTPListening: Bool = false
    @State var boundHTTPPort: Int = 0
    @State var socketPath: String = ""
    @State var statusMessage: String = "MCP Server is only available in the desktop app."
    @State var errorMessage: String = ""
    @State var pendingApprovals: [String] = []
    @State var approvedClients: [String] = []
    @State var socketPathCopied: Bool = false
    var isDemoSeeded = false

    init() {}
    func loadPersistedConfig() {}
    func persistConfig() {}
    func startIfEnabled(appState: AppState) { _ = appState }
    func start(appState: AppState, persistStart: Bool = true) {
        _ = (appState, persistStart)
        statusMessage = "MCP Server requires the native desktop app (macOS/Linux)."
    }
    func stop(persistStop: Bool = true) { _ = persistStop }
    func restartIfRunning() {}
    func refreshApprovalSnapshot() async {}
    func clearActivity() {}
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

@MainActor
struct MCPActivityScreen: Screen {
    let appState: AppState

    @UIBuilder var body: Void {
        Window("MCP Activity\(AfterTalkWindowID.mcpActivity)",
               open: appState.$showMCPActivity,
               size: ImVec2(520, 220),
               sizeCondition: .firstUseEver) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .mcpActivity }
            Text("Model Context Protocol (MCP) Server")
            Spacing()
            TextWrapped("The local Unix socket and HTTP MCP server requires the native macOS or Linux AfterTalk desktop app.")
        }
    }
}

extension SettingsScreen {
    @UIBuilder func renderMCPHeader(width: Float) -> Void {
        renderPaneHeader(
            id: "mcp",
            icon: SystemIconTextures.shared.mcp32,
            title: "MCP Server (Desktop Only)",
            subtitle: "Requires the native macOS or Linux AfterTalk app for local AI agent bridges.",
            width: width,
            monitor: nil,
            serviceControl: nil
        )
    }

    @UIBuilder func renderMCPBody(width: Float) -> Void {
        PlatinumGroupBox("Model Context Protocol (MCP)", width: width) {
            TextWrapped("Local Unix domain socket and localhost HTTP MCP server endpoints are available when running AfterTalk natively on macOS or Linux.")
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

@MainActor
final class FSKitMountService {
    static let extensionBundleID = "com.codebutler.aftertalk.fs"
    static let helperPlistName = "com.codebutler.aftertalk.helper.plist"

    @State var mountedVolumes: [MountedVolumeEntry] = []
    @State var selectedMountID: String? = nil
    @State var extensionStatus: ExtensionStatusKind = .unavailable
    @State var helperStatus: HelperDaemonStatusKind = .notFound
    @State var cliSymlinkStatus: CLISymlinkStatus = .notInstalled
    @State var cliInstallError: String = ""
    @State var linuxFuseStatus: LinuxFuseStatusInfo = .unavailable
    @State var linuxMountBaseDirectory: String = ""
    @State var isMounting: Bool = false
    @State var statusMessage: String = "OS volume mounting requires the native desktop app."
    @State var errorMessage: String = ""

    init() {}
    var resolvedLinuxMountBaseDirectory: String { "" }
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
        _ = (selection, volumeName, volumePassword, username, password, isGuest, readOnly, keepPasswordInKeychain, revealInFinder)
        errorMessage = "OS Finder mounting requires the native AfterTalk desktop app."
    }
    func unmountVolume(_ entry: MountedVolumeEntry) { _ = entry }
    func revealInFinder(_ entry: MountedVolumeEntry) { _ = entry }
    func stopAllManagedMounts() {}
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

    @State var discoveredImages: [NetBootImageSet] = []
    @State var recentActivity: [NetBootActivityRow] = []
    @State var activityFilterIndex: Int32 = 0

    init() {}

    var resolvedImagesDirectoryURL: URL { URL(fileURLWithPath: imagesDirectory, isDirectory: true) }
    var resolvedClientsDirectoryURL: URL { URL(fileURLWithPath: clientsDirectory, isDirectory: true) }
    var parsedServerIP: NetBootIPv4? { NetBootIPv4(string: serverIPText) }
    var parsedTFTPPort: UInt16? { UInt16(tftpPortText) }
    var parsedBSDPPort: UInt16? { UInt16(bsdpPortText) }
    var parsedAFPPort: UInt16? { UInt16(afpPortText) }
    var parsedNetBoot1Range: NetBoot1IPRange? { nil }
    var parsedNetBoot1Reservations: (map: [NetBootMACAddress: NetBootIPv4], invalidToken: String?) { ([:], nil) }
    var hasPrivilegedPort: Bool { false }
    var canStart: Bool { false }

    func persistConfig() {}
    func rescanImages() {}
    func reloadImages() async -> [NetBootImageSet] { [] }
    func start(allowEphemeralPort: Bool = false) {
        _ = allowEphemeralPort
        errorMessage = "NetBoot Server requires the native desktop app."
    }
    func stop(persistStop: Bool = true) {
        _ = persistStop
        isRunning = false
        isStarting = false
        statusMessage = "NetBoot Server is off."
    }
    func clearActivityLog() { recentActivity = [] }
    func seedDemo(withNetBoot1: Bool = false) { _ = withNetBoot1 }
    func clearDemo() { recentActivity = [] }
}

#endif
