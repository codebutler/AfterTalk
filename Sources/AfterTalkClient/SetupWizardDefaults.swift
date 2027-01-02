// SetupWizardDefaults.swift
// AfterTalkClient
//
// Pure, platform-aware defaults and helper formatting for AfterTalk's
// first-time Setup Assistant (shared across GUI, CLI, and MCP tests).

import AppleTalkCore
public import Foundation

/// Resolution result for the default local folder shared by AppleShare.
public struct DefaultSharedFolderResolution: Sendable, Codable, Equatable {
    /// Absolute filesystem path to share (e.g. `~/Public`).
    public let path: String
    /// Classic AFP volume name derived from the directory (e.g. `"Public"`).
    public let volumeName: String
    /// Whether the directory already exists on disk at resolution time.
    public let existsOnDisk: Bool
    /// Human-readable origin hint (e.g. macOS default Public folder vs. XDG Public Share).
    public let originNote: String

    public init(path: String, volumeName: String, existsOnDisk: Bool, originNote: String) {
        self.path = path
        self.volumeName = volumeName
        self.existsOnDisk = existsOnDisk
        self.originNote = originNote
    }
}

/// Pure setup wizard draft configuration with sensible out-of-the-box defaults.
public struct SetupWizardDraft: Sendable, Codable, Equatable {
    // AppleTalk Router (Real Vintage Mac Hardware)
    public var enableRouter: Bool
    public var routerZoneName: String
    /// Raw index matching `RouterSeedMode`: 0 = Soft-Seed (Recommended), 1 = Seed, 2 = Non-Seed.
    public var routerSeedModeIndex: Int32
    public var routerBridgeLToUDP: Bool
    public var routerBridgeTashTalk: Bool
    public var routerTashTalkDevice: String
    public var routerRangeStart: String
    public var routerRangeEnd: String

    // File Sharing (AppleShare)
    public var enableFileSharing: Bool
    public var sharedFolderPath: String
    public var sharedVolumeName: String
    public var sharedFolderExists: Bool
    public var fileSharingAllowGuest: Bool
    public var fileSharingReadOnly: Bool
    public var fileSharingEnableTCP: Bool

    // Virtual Classic AppleTalk Printers
    public var enablePrinting: Bool
    public var enableLaserWriter: Bool
    public var enableImageWriterII: Bool
    public var enableImageWriterLQ: Bool
    public var enableDeskWriter: Bool
    public var enableStyleWriter: Bool
    public var enableLPR: Bool
    public var lprPort: String
    public var printOutputDirectory: String

    // Retro Web Proxy & TLS Bridge
    public var enableHTTPProxy: Bool
    public var proxyPort: String
    /// Raw index matching `RetroTransformMode.allCases` (0 = Pass-through TLS Downgrade, 1 = Retro, 2 = Wayback).
    public var proxyTransformModeIndex: Int32
    public var proxyUpgradeHTTPS: Bool
    public var proxyTranscodeImages: Bool
    public var enableTLSBridge: Bool

    // AfterTalk P2P
    public var enableP2P: Bool
    /// The name of this computer, for all services. Strangers can see it too.
    public var computerName: String
    public var p2pZoneName: String
    /// Raw index matching `PeerVisibility.allCases` (0 = Unlisted, 1 = Discoverable, 2 = Public).
    public var p2pVisibilityIndex: Int32

    // Chat
    public var enableChatRoom: Bool
    /// Whether this computer takes part in the Lobby, the chat room of linked peers. It needs Peer Sharing.
    public var enableLobby: Bool

    // MCP Server (AI Agents)
    public var enableMCP: Bool
    public var mcpReadOnly: Bool

    // Additional Services (Extras — unchecked by default)
    public var enableTimeServer: Bool
    public var enableMacIPGateway: Bool
    public var enableARAPServer: Bool
    public var enableNetBootServer: Bool

    public init(
        enableRouter: Bool = false,
        routerZoneName: String = "AfterTalk",
        routerSeedModeIndex: Int32 = 0,
        routerBridgeLToUDP: Bool = true,
        routerBridgeTashTalk: Bool = false,
        routerTashTalkDevice: String = "",
        routerRangeStart: String = "100",
        routerRangeEnd: String = "105",
        enableFileSharing: Bool = true,
        sharedFolderPath: String = "",
        sharedVolumeName: String = "Public",
        sharedFolderExists: Bool = false,
        fileSharingAllowGuest: Bool = true,
        fileSharingReadOnly: Bool = false,
        fileSharingEnableTCP: Bool = true,
        enablePrinting: Bool = true,
        enableLaserWriter: Bool = true,
        enableImageWriterII: Bool = true,
        enableImageWriterLQ: Bool = true,
        enableDeskWriter: Bool = true,
        enableStyleWriter: Bool = true,
        enableLPR: Bool = false,
        lprPort: String = "1515",
        printOutputDirectory: String = "",
        enableHTTPProxy: Bool = true,
        proxyPort: String = "1984",
        proxyTransformModeIndex: Int32 = 0,
        proxyUpgradeHTTPS: Bool = true,
        proxyTranscodeImages: Bool = true,
        enableTLSBridge: Bool = false,
        enableP2P: Bool = true,
        computerName: String = "AfterTalk",
        p2pZoneName: String = "AfterTalk",
        p2pVisibilityIndex: Int32 = 1,
        enableChatRoom: Bool = true,
        enableLobby: Bool = true,
        enableMCP: Bool = true,
        mcpReadOnly: Bool = false,
        enableTimeServer: Bool = false,
        enableMacIPGateway: Bool = false,
        enableARAPServer: Bool = false,
        enableNetBootServer: Bool = false
    ) {
        self.enableRouter = enableRouter
        self.routerZoneName = routerZoneName
        self.routerSeedModeIndex = routerSeedModeIndex
        self.routerBridgeLToUDP = routerBridgeLToUDP
        self.routerBridgeTashTalk = routerBridgeTashTalk
        self.routerTashTalkDevice = routerTashTalkDevice
        self.routerRangeStart = routerRangeStart
        self.routerRangeEnd = routerRangeEnd
        self.enableFileSharing = enableFileSharing
        self.sharedFolderPath = sharedFolderPath
        self.sharedVolumeName = sharedVolumeName
        self.sharedFolderExists = sharedFolderExists
        self.fileSharingAllowGuest = fileSharingAllowGuest
        self.fileSharingReadOnly = fileSharingReadOnly
        self.fileSharingEnableTCP = fileSharingEnableTCP
        self.enablePrinting = enablePrinting
        self.enableLaserWriter = enableLaserWriter
        self.enableImageWriterII = enableImageWriterII
        self.enableImageWriterLQ = enableImageWriterLQ
        self.enableDeskWriter = enableDeskWriter
        self.enableStyleWriter = enableStyleWriter
        self.enableLPR = enableLPR
        self.lprPort = lprPort
        self.printOutputDirectory = printOutputDirectory
        self.enableHTTPProxy = enableHTTPProxy
        self.proxyPort = proxyPort
        self.proxyTransformModeIndex = proxyTransformModeIndex
        self.proxyUpgradeHTTPS = proxyUpgradeHTTPS
        self.proxyTranscodeImages = proxyTranscodeImages
        self.enableTLSBridge = enableTLSBridge
        self.enableP2P = enableP2P
        self.computerName = computerName
        self.p2pZoneName = p2pZoneName
        self.p2pVisibilityIndex = p2pVisibilityIndex
        self.enableChatRoom = enableChatRoom
        self.enableLobby = enableLobby
        self.enableMCP = enableMCP
        self.mcpReadOnly = mcpReadOnly
        self.enableTimeServer = enableTimeServer
        self.enableMacIPGateway = enableMacIPGateway
        self.enableARAPServer = enableARAPServer
        self.enableNetBootServer = enableNetBootServer
    }

    /// Number of classic AppleTalk virtual printers currently checked.
    public var enabledVirtualPrinterCount: Int {
        [enableLaserWriter, enableImageWriterII, enableImageWriterLQ, enableDeskWriter, enableStyleWriter]
            .filter { $0 }
            .count
    }
}

/// Shared defaults and copy generators for the first-time Setup Assistant.
public enum SetupWizardDefaults {
    /// The folder that `XDG_PUBLICSHARE_DIR` names, or `nil` if there is none. xdg-user-dirs says that there is
    /// no such folder by giving the home folder. That, or a folder above it, must never be suggested for sharing.
    private static func publicFolder(from value: String, home: String) -> String? {
        let expanded = value.replacingOccurrences(of: "$HOME", with: home)
        guard expanded.hasPrefix("/") else { return nil }
        let folder = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL.pathComponents
        let homeFolder = URL(fileURLWithPath: home, isDirectory: true).standardizedFileURL.pathComponents
        guard !homeFolder.starts(with: folder) else { return nil }
        return expanded
    }

    /// Resolve the default local shared folder (`~/Public` on macOS, or
    /// `XDG_PUBLICSHARE_DIR` / `~/Public` on Linux).
    public static func resolveDefaultSharedFolder(
        homeDirectory: String,
        platform: MountPlatformKind = .current,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        directoryExists: (String) -> Bool = { path in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }
    ) -> DefaultSharedFolderResolution {
        let trimmedHome = homeDirectory.hasSuffix("/") && homeDirectory.count > 1
            ? String(homeDirectory.dropLast())
            : homeDirectory

        if platform == .linux,
           let xdgPublic = environment["XDG_PUBLICSHARE_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           let expanded = publicFolder(from: xdgPublic, home: trimmedHome) {
            let exists = directoryExists(expanded)
            let volName = URL(fileURLWithPath: expanded).lastPathComponent
            return DefaultSharedFolderResolution(
                path: expanded,
                volumeName: volName.isEmpty ? "Public" : volName,
                existsOnDisk: exists,
                originNote: exists
                    ? "Your Linux XDG Public directory."
                    : "Will be created automatically when AppleShare starts."
            )
        }

        let publicPath = URL(fileURLWithPath: trimmedHome, isDirectory: true)
            .appendingPathComponent("Public", isDirectory: true)
            .path
        let exists = directoryExists(publicPath)
        let originNote: String
        if platform == .macOS {
            originNote = exists
                ? "macOS creates ~/Public automatically for sharing files."
                : "~/Public was not found; AfterTalk will create it when AppleShare starts."
        } else {
            originNote = exists
                ? "Default ~/Public folder for sharing files."
                : "~/Public does not exist yet; AfterTalk will create it when AppleShare starts."
        }
        return DefaultSharedFolderResolution(
            path: publicPath,
            volumeName: "Public",
            existsOnDisk: exists,
            originNote: originNote
        )
    }

    /// Resolve the default output directory for Virtual Classic AppleTalk Printers.
    public static func defaultPrintOutputDirectory(homeDirectory: String) -> String {
        URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent("Downloads", isDirectory: true)
            .appendingPathComponent("AfterTalk Prints", isDirectory: true)
            .path
    }

    /// Build a fully pre-populated `SetupWizardDraft` with recommended first-time defaults.
    public static func makeRecommendedDraft(
        hostName: String?,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        platform: MountPlatformKind = .current,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        directoryExists: (String) -> Bool = { path in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }
    ) -> SetupWizardDraft {
        let shared = resolveDefaultSharedFolder(
            homeDirectory: homeDirectory,
            platform: platform,
            environment: environment,
            directoryExists: directoryExists
        )
        let printDir = defaultPrintOutputDirectory(homeDirectory: homeDirectory)
        return SetupWizardDraft(
            enableRouter: false,
            routerZoneName: "AfterTalk",
            routerSeedModeIndex: 0, // Soft-Seed (safe default)
            routerBridgeLToUDP: true,
            routerBridgeTashTalk: false,
            routerTashTalkDevice: "",
            routerRangeStart: "100",
            routerRangeEnd: "105",
            enableFileSharing: true,
            sharedFolderPath: shared.path,
            sharedVolumeName: shared.volumeName,
            sharedFolderExists: shared.existsOnDisk,
            fileSharingAllowGuest: true,
            fileSharingReadOnly: false,
            fileSharingEnableTCP: true,
            enablePrinting: true,
            enableLaserWriter: true,
            enableImageWriterII: true,
            enableImageWriterLQ: true,
            enableDeskWriter: true,
            enableStyleWriter: true,
            enableLPR: false,
            lprPort: "1515",
            printOutputDirectory: printDir,
            enableHTTPProxy: true,
            proxyPort: "1984",
            proxyTransformModeIndex: 0,
            proxyUpgradeHTTPS: true,
            proxyTranscodeImages: true,
            enableTLSBridge: false,
            enableP2P: true,
            computerName: ComputerName.fitted(hostName ?? ""),
            p2pZoneName: "AfterTalk",
            p2pVisibilityIndex: 1, // Discoverable
            enableChatRoom: true,
            enableLobby: true,
            enableMCP: true,
            mcpReadOnly: false,
            enableTimeServer: false,
            enableMacIPGateway: false,
            enableARAPServer: false,
            enableNetBootServer: false
        )
    }

    /// Canonical MCP client JSON snippet for Claude Desktop, Cursor, and other stdio MCP hosts.
    /// Always uses a full path to the `aft` executable so GUI hosts without shell `PATH` work reliably.
    /// See `MCPAgentSetupInstructions` for the per-agent variants (VS Code, Codex, ...).
    public static func mcpClientConfigJSON(
        command: String = CLIPathResolver.defaultCommandPath(),
        args: [String] = ["mcp"]
    ) -> String {
        MCPAgentSetupInstructions.standardConfigJSON(command: command, args: args)
    }

    /// One-line, POSIX shell-quoted CLI setup command for Claude Code using the full path to `aft`.
    public static func claudeCodeMCPCommand(
        command: String = CLIPathResolver.defaultCommandPath()
    ) -> String {
        MCPAgentSetupInstructions.claudeCodeCommand(command: command)
    }

    /// Formatted proxy endpoint string (`host:port`) for Classic Mac browser setup.
    public static func proxyEndpoint(hostIP: String?, port: String) -> String {
        let host = (hostIP ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = host.isEmpty ? "<this-computer-ip>" : host
        let cleanPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedPort = cleanPort.isEmpty ? "1984" : cleanPort
        return "\(resolvedHost):\(resolvedPort)"
    }
}

/// Pure macOS `/Applications` bundle placement rules (unit-testable without AppKit).
public enum ApplicationsInstallPlanner {
    /// True when the given bundle path is a `.app` bundle.
    public static func isAppBundle(bundlePath: String) -> Bool {
        URL(fileURLWithPath: bundlePath).pathExtension.lowercased() == "app"
    }

    /// True when the given bundle path is already installed directly inside `/Applications/`.
    public static func isInApplicationsFolder(bundlePath: String) -> Bool {
        let standardized = URL(fileURLWithPath: bundlePath).standardizedFileURL.path
        return isAppBundle(bundlePath: standardized) && standardized.hasPrefix("/Applications/")
    }

    /// True when the running `.app` should be copied/moved into `/Applications/` before
    /// registering macOS Login Items / LaunchDaemons / FSKit extensions.
    public static func needsMoveToApplications(bundlePath: String) -> Bool {
        isAppBundle(bundlePath: bundlePath) && !isInApplicationsFolder(bundlePath: bundlePath)
    }

    /// True when the source bundle is inside App Translocation or a mounted `/Volumes/` image
    /// (so we should copy it rather than trashing the source).
    public static func isTranslocatedOrMountedVolume(bundlePath: String) -> Bool {
        let standardized = URL(fileURLWithPath: bundlePath).standardizedFileURL.path
        return standardized.contains("/AppTranslocation/") || standardized.hasPrefix("/Volumes/")
    }

    /// Destination path inside `/Applications/` preserving the bundle filename (e.g. `/Applications/AfterTalk.app`).
    public static func destinationPath(for bundlePath: String, applicationsDirectory: String = "/Applications") -> String {
        let name = URL(fileURLWithPath: bundlePath).lastPathComponent
        let cleanName = name.lowercased().hasSuffix(".app") ? name : "AfterTalk.app"
        return URL(fileURLWithPath: applicationsDirectory, isDirectory: true)
            .appendingPathComponent(cleanName)
            .path
    }
}

/// Status of the `aft` command-line symlink on `PATH` (`/usr/local/bin/aft` or `/usr/bin/aft`).
public enum CLISymlinkStatus: Equatable, Sendable {
    case installed(path: String)
    case notInstalled
    case unavailable

    public var label: String {
        switch self {
        case .installed(let path): return "Installed (\(path))"
        case .notInstalled: return "Not Installed"
        case .unavailable: return "Unavailable"
        }
    }

    public var isInstalled: Bool {
        if case .installed = self { return true }
        return false
    }
}

/// How an AI assistant starts `aft mcp`: a program and its arguments.
public struct MCPLaunchCommand: Sendable, Equatable {
    public var path: String
    public var arguments: [String]

    public init(path: String, arguments: [String] = MCPAgentSetupInstructions.stdioArgs) {
        self.path = path
        self.arguments = arguments
    }
}

/// The AppImage that a program runs from.
public struct RunningAppImage: Sendable, Equatable {
    /// The AppImage file itself.
    public var path: String
    /// Set when the runtime unpacked the AppImage instead of mounting it, which is how it runs on a
    /// computer without FUSE: a folder of the user's own for the copy that `aft mcp` runs from.
    public var unpackFolder: String?

    public init(path: String, unpackFolder: String? = nil) {
        self.path = path
        self.unpackFolder = unpackFolder
    }

    /// Starts `aft mcp` from the AppImage: its `AppRun` passes what follows `--cli` on to `aft`.
    ///
    /// Without FUSE the runtime has to be told again to unpack. It uses files that are already in the
    /// folder, so this must not be one in `/tmp`, where other users can write. `NO_CLEANUP` keeps the
    /// folder at the end, because other assistants may run from the same one.
    var mcpCommand: MCPLaunchCommand {
        let arguments = ["--cli"] + MCPAgentSetupInstructions.stdioArgs
        guard let unpackFolder else { return MCPLaunchCommand(path: path, arguments: arguments) }
        return MCPLaunchCommand(
            path: "/usr/bin/env",
            arguments: ["TMPDIR=\(unpackFolder)", "APPIMAGE_EXTRACT_AND_RUN=1", "NO_CLEANUP=1", path] + arguments
        )
    }
}

/// Pure resolver for locating the `aft` CLI binary and `/usr/local/bin/aft` PATH symlink.
public enum CLIPathResolver {
    /// Standard user-writable PATH symlink target on macOS and Linux.
    public static let defaultSymlinkPath = "/usr/local/bin/aft"

    /// Expected bundled `aft` location inside `/Applications/AfterTalk.app`.
    public static let installedAppCLIPath = "/Applications/AfterTalk.app/Contents/MacOS/aft"

    /// Default full command path for the current platform when probing isn't provided.
    public static func defaultCommandPath(platform: MountPlatformKind = .current) -> String {
        platform == .linux ? "/usr/bin/aft" : installedAppCLIPath
    }

    /// The AppImage that the program at `executablePath` runs from, or `nil` when it runs from none.
    ///
    /// An AppImage is mounted under a new temporary path at each start, so a path inside it must never be
    /// saved. Its runtime passes its own file in `APPIMAGE`. That variable is inherited by other programs
    /// that an AppImage starts, so it only counts when this program lies in the same mount (`APPDIR`).
    public static func runningAppImage(executablePath: String, environment: [String: String]) -> RunningAppImage? {
        guard let image = InstallChannelProbe.appImagePath(executable: executablePath, environment: environment),
              let mount = environment["APPDIR"]
        else { return nil }
        // The runtime names the two kinds of folder `.mount_...` and `appimage_extracted_...`.
        guard URL(fileURLWithPath: mount).lastPathComponent.hasPrefix("appimage_extracted_") else {
            return RunningAppImage(path: image)
        }
        // Programs are started from here, so this stays in the home folder: `XDG_CACHE_HOME` may name a place
        // that is shared with others or that allows no programs.
        let home = environment["HOME"] ?? NSHomeDirectory()
        return RunningAppImage(path: image, unpackFolder: home + "/.cache/aftertalk/appimage")
    }

    /// Locate the bundled `aft` executable next to the running GUI binary or inside its `.app` bundle.
    public static func bundledCLIPath(
        bundlePath: String,
        executablePath: String,
        fileExists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        if ApplicationsInstallPlanner.isAppBundle(bundlePath: bundlePath) {
            let candidate = URL(fileURLWithPath: bundlePath, isDirectory: true)
                .appendingPathComponent("Contents/MacOS/aft")
                .path
            if fileExists(candidate) {
                return candidate
            }
        }
        if !executablePath.isEmpty {
            let sibling = URL(fileURLWithPath: executablePath)
                .deletingLastPathComponent()
                .appendingPathComponent("aft")
                .path
            if fileExists(sibling) {
                return sibling
            }
        }
        if fileExists(installedAppCLIPath) {
            return installedAppCLIPath
        }
        return nil
    }

    /// Resolve the best full command for `aft mcp` for MCP client configs (`claude_desktop_config.json`, Cursor, Claude Code).
    /// Prefers `/usr/local/bin/aft` (or `/usr/bin/aft` on Linux) when present, then the bundled binary inside
    /// `AfterTalk.app` or next to the running executable, falling back to the standard install path.
    /// A running AppImage is started by its own file (see `RunningAppImage.mcpCommand`).
    public static func resolvedMCPCommand(
        bundlePath: String,
        executablePath: String,
        appImage: RunningAppImage? = nil,
        platform: MountPlatformKind = .current,
        fileExists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> MCPLaunchCommand {
        if fileExists(defaultSymlinkPath) {
            return MCPLaunchCommand(path: defaultSymlinkPath)
        }
        if platform == .linux && fileExists("/usr/bin/aft") {
            return MCPLaunchCommand(path: "/usr/bin/aft")
        }
        if platform == .macOS && fileExists(installedAppCLIPath) {
            return MCPLaunchCommand(path: installedAppCLIPath)
        }
        if let appImage {
            return appImage.mcpCommand
        }
        if let bundled = bundledCLIPath(
            bundlePath: bundlePath,
            executablePath: executablePath,
            fileExists: fileExists
        ) {
            return MCPLaunchCommand(path: bundled)
        }
        return MCPLaunchCommand(path: defaultCommandPath(platform: platform))
    }

    /// Check whether `aft` is already installed on a standard system `PATH` directory.
    public static func inspectSymlinkStatus(
        bundlePath: String,
        executablePath: String,
        platform: MountPlatformKind = .current,
        fileExists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> CLISymlinkStatus {
        if fileExists(defaultSymlinkPath) {
            return .installed(path: defaultSymlinkPath)
        }
        if platform == .linux && fileExists("/usr/bin/aft") {
            return .installed(path: "/usr/bin/aft")
        }
        if bundledCLIPath(bundlePath: bundlePath, executablePath: executablePath, fileExists: fileExists) != nil {
            return .notInstalled
        }
        return .unavailable
    }
}
