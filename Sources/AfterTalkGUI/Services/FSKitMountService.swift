// FSKitMountService.swift
// AfterTalkGUI
//
// Manages native macOS Finder mounts via the AfterTalkFS FSKit extension,
// scans currently mounted aft:// / aft+at:// volumes, and checks
// FSKit extension + SMAppService LaunchDaemon status automatically via system notifications.

#if os(macOS)
import AppKit
import Darwin
import ServiceManagement
#elseif os(Linux)
import Glibc
import AFPFuse
import AFPProtocol
#endif
import Foundation
#if !os(WASI)
import Dispatch
#endif
import AfterTalkClient
import AppleTalkCore
import Shared
import SwiftImGui
#if canImport(FSKit)
@preconcurrency import FSKit
#endif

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

#if !os(WASI)
@MainActor
final class FSKitMountService {
    static let extensionBundleID = "com.codebutler.aftertalk.fs"
    static let helperPlistName = "com.codebutler.aftertalk.helper.plist"

    @State var mountedVolumes: [MountedVolumeEntry] = []
    @State var selectedMountID: String? = nil
    @State var extensionStatus: ExtensionStatusKind = .checking
    @State var helperStatus: HelperDaemonStatusKind = .checking
    @State var cliSymlinkStatus: CLISymlinkStatus = .notInstalled
    @State var cliInstallError: String = ""
    @State var linuxFuseStatus: LinuxFuseStatusInfo = .unavailable
    @State var linuxMountBaseDirectory: String = ""
    @State var isMounting: Bool = false
    @State var statusMessage: String = ""
    @State var errorMessage: String = ""

    #if os(macOS)
    private nonisolated(unsafe) var mountObserver: (any NSObjectProtocol)?
    private nonisolated(unsafe) var unmountObserver: (any NSObjectProtocol)?
    private nonisolated(unsafe) var activeObserver: (any NSObjectProtocol)?
    #elseif os(Linux)
    private var activeFuseSessions: [String: (session: FuseMountSession, task: Task<Void, Never>)] = [:]
    #endif

    /// Resolved absolute path for new Linux FUSE mount subfolders.
    var resolvedLinuxMountBaseDirectory: String {
        LinuxFuseMountBaseDirectory.resolve(
            linuxMountBaseDirectory,
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path
        )
    }

    func setLinuxMountBaseDirectory(_ path: String) {
        linuxMountBaseDirectory = path
        UserDefaults.standard.set(path, forKey: LinuxFuseMountBaseDirectory.userDefaultsKey)
    }

    /// Convenience accessor for the currently selected mounted volume by stable ID.
    var selectedMountEntry: MountedVolumeEntry? {
        guard let id = selectedMountID else { return nil }
        return mountedVolumes.first(where: { $0.id == id })
    }

    /// True when the running executable is inside `/Applications/AfterTalk.app`.
    var isRunningFromApplications: Bool {
        #if os(macOS)
        ApplicationsInstallPlanner.isInApplicationsFolder(bundlePath: Bundle.main.bundlePath)
        #else
        false
        #endif
    }

    /// True when running from an `.app` bundle outside `/Applications/`.
    var needsMoveToApplications: Bool {
        #if os(macOS)
        ApplicationsInstallPlanner.needsMoveToApplications(bundlePath: Bundle.main.bundlePath)
        #else
        false
        #endif
    }

    init() {
        let homePath = FileManager.default.homeDirectoryForCurrentUser.path
        let savedBase = UserDefaults.standard.string(forKey: LinuxFuseMountBaseDirectory.userDefaultsKey) ?? ""
        self.linuxMountBaseDirectory = savedBase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? LinuxFuseMountBaseDirectory.defaultPath(homeDirectory: homePath)
            : savedBase

        #if os(macOS)
        let ws = NSWorkspace.shared.notificationCenter
        mountObserver = ws.addObserver(
            forName: NSWorkspace.didMountNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshMountedVolumes() }
        }
        unmountObserver = ws.addObserver(
            forName: NSWorkspace.didUnmountNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshMountedVolumes() }
        }
        // Automatically re-check extension & helper state when returning from macOS System Settings
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshAll() }
        }
        refreshAll()
        #elseif os(Linux)
        helperStatus = .notFound
        refreshAll()
        #else
        extensionStatus = .unavailable
        helperStatus = .notFound
        #endif
    }

    deinit {
        #if os(macOS)
        let ws = NSWorkspace.shared.notificationCenter
        if let mountObserver { ws.removeObserver(mountObserver) }
        if let unmountObserver { ws.removeObserver(unmountObserver) }
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
        #endif
    }

    func refreshAll() {
        #if os(macOS)
        refreshMountedVolumes()
        refreshHelperStatus()
        refreshCLISymlinkStatus()
        Task { await refreshExtensionStatus() }
        #elseif os(Linux)
        refreshLinuxFuseStatus()
        refreshMountedVolumes()
        refreshCLISymlinkStatus()
        #endif
    }

    func refreshCLISymlinkStatus() {
        cliSymlinkStatus = CLIPathResolver.inspectSymlinkStatus(
            bundlePath: Bundle.main.bundlePath,
            executablePath: Bundle.main.executablePath ?? "",
            platform: .current
        )
    }

    func resolvedMCPCommandPath(platform: MountPlatformKind = .current) -> String {
        CLIPathResolver.resolvedMCPCommandPath(
            bundlePath: Bundle.main.bundlePath,
            executablePath: Bundle.main.executablePath ?? "",
            platform: platform
        )
    }

    /// Create `/usr/local/bin/aft` symlink pointing to the bundled `aft` executable
    /// so Terminal and AI assistants can run `aft` from `PATH`.
    func installCLISymlink() {
        cliInstallError = ""
        guard let sourcePath = CLIPathResolver.bundledCLIPath(
            bundlePath: Bundle.main.bundlePath,
            executablePath: Bundle.main.executablePath ?? ""
        ) else {
            cliInstallError = "Could not find the bundled 'aft' executable to link."
            return
        }

        let symlinkPath = CLIPathResolver.defaultSymlinkPath
        let symlinkURL = URL(fileURLWithPath: symlinkPath)
        let parentDir = symlinkURL.deletingLastPathComponent()
        let fm = FileManager.default

        do {
            if !fm.fileExists(atPath: parentDir.path) {
                try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
            }
            if fm.fileExists(atPath: symlinkPath) || (try? fm.attributesOfItem(atPath: symlinkPath)) != nil {
                try fm.removeItem(atPath: symlinkPath)
            }
            try fm.createSymbolicLink(atPath: symlinkPath, withDestinationPath: sourcePath)
            refreshCLISymlinkStatus()
            return
        } catch {
            #if os(macOS)
            if Self.installSymlinkWithAdminPrivileges(from: sourcePath, to: symlinkPath) {
                refreshCLISymlinkStatus()
                return
            }
            #endif
            cliInstallError = "Could not create \(symlinkPath): \(PlatinumForm.friendlyError(error))"
        }
    }

    func refreshLinuxFuseStatus() {
        #if os(Linux)
        let probed = FuseMountSession.probeEnvironment()
        linuxFuseStatus = LinuxFuseStatusInfo(
            fuseDevicePath: probed.fuseDevicePath,
            fuseDeviceExists: probed.fuseDeviceExists,
            fuseDeviceAccessible: probed.fuseDeviceAccessible,
            fusermountPath: probed.fusermountPath
        )
        extensionStatus = linuxFuseStatus.isReady ? .enabled : .notInstalled
        #endif
    }

    func refreshHelperStatus() {
        #if os(macOS)
        let service = SMAppService.daemon(plistName: Self.helperPlistName)
        switch service.status {
        case .enabled: helperStatus = .enabled
        case .requiresApproval: helperStatus = .requiresApproval
        case .notRegistered: helperStatus = .notRegistered
        case .notFound: helperStatus = .notFound
        @unknown default: helperStatus = .notRegistered
        }
        #else
        helperStatus = .notFound
        #endif
    }

    func registerHelperDaemon() {
        #if os(macOS)
        errorMessage = ""
        let service = SMAppService.daemon(plistName: Self.helperPlistName)
        do {
            try service.register()
            refreshHelperStatus()
            statusMessage = helperStatus == .requiresApproval
                ? "Helper registered — approve it in System Settings → Login Items & Extensions."
                : "AfterTalk Helper enabled."
        } catch {
            helperStatus = .error(error.localizedDescription)
            errorMessage = PlatinumForm.friendlyError(error)
        }
        #endif
    }

    func refreshExtensionStatus() async {
        #if canImport(FSKit)
        if #available(macOS 15.4, *) {
            do {
                let extensions = try await FSClient.shared.installedExtensions
                if let ext = extensions.first(where: { $0.bundleIdentifier == Self.extensionBundleID }) {
                    extensionStatus = ext.isEnabled ? .enabled : .disabled
                } else {
                    extensionStatus = .notInstalled
                }
            } catch {
                extensionStatus = .error(error.localizedDescription)
            }
        } else {
            extensionStatus = .unavailable
        }
        #else
        extensionStatus = .unavailable
        #endif
    }

    func openSystemExtensionSettings() {
        #if os(macOS)
        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
        #endif
    }

    /// Moves (or copies from a DMG / App Translocation) the running `AfterTalk.app` bundle
    /// into `/Applications/AfterTalk.app`, clears quarantine, and spawns a detached relauncher.
    /// Returns `true` when the app should immediately quit to complete the restart.
    func moveToApplicationsAndScheduleRelaunch() -> Bool {
        #if os(macOS)
        errorMessage = ""
        let sourceURL = Bundle.main.bundleURL
        let sourcePath = sourceURL.path

        if ApplicationsInstallPlanner.isInApplicationsFolder(bundlePath: sourcePath) {
            return false
        }

        // Bare SwiftPM dev binary (not an .app bundle): if /Applications/AfterTalk.app already exists, switch to it.
        if !ApplicationsInstallPlanner.isAppBundle(bundlePath: sourcePath) {
            let installedURL = URL(fileURLWithPath: "/Applications/AfterTalk.app")
            if FileManager.default.fileExists(atPath: installedURL.path) {
                Self.scheduleRelaunch(of: installedURL)
                statusMessage = "Switching to /Applications/AfterTalk.app..."
                return true
            }
            errorMessage = "Run AfterTalk.app (not a bare debug binary) to move it into /Applications and install the Helper or Finder Driver."
            return false
        }

        let destPath = ApplicationsInstallPlanner.destinationPath(for: sourcePath)
        let destURL = URL(fileURLWithPath: destPath)
        let fm = FileManager.default

        var installedDirectly = false
        do {
            if fm.fileExists(atPath: destURL.path) {
                try fm.trashItem(at: destURL, resultingItemURL: nil)
            }
            try fm.copyItem(at: sourceURL, to: destURL)
            installedDirectly = true
        } catch {
            // Fall back to authenticated macOS copy when /Applications requires administrator permission.
            installedDirectly = Self.copyAppWithAdminPrivileges(from: sourcePath, to: destPath)
            if !installedDirectly {
                errorMessage = "Could not move AfterTalk to /Applications: \(PlatinumForm.friendlyError(error))"
                return false
            }
        }

        // Clear quarantine flag so macOS does not translocate the newly installed /Applications copy
        // and immediately registers its Login Item daemon & FSKit extension.
        let xattrProc = Process()
        xattrProc.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        xattrProc.arguments = ["-dr", "com.apple.quarantine", destPath]
        xattrProc.standardOutput = FileHandle.nullDevice
        xattrProc.standardError = FileHandle.nullDevice
        try? xattrProc.run()
        xattrProc.waitUntilExit()

        // Remove the original copy when launched from a writable folder (e.g. ~/Downloads or ~/Desktop),
        // leaving DMG volumes and App Translocation mounts untouched.
        if !ApplicationsInstallPlanner.isTranslocatedOrMountedVolume(bundlePath: sourcePath) {
            try? fm.trashItem(at: sourceURL, resultingItemURL: nil)
        }

        statusMessage = "Moving AfterTalk to /Applications and restarting..."
        Self.scheduleRelaunch(of: destURL)
        return true
        #else
        return false
        #endif
    }

    #if os(macOS)
    private static func shellSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func copyAppWithAdminPrivileges(from sourcePath: String, to destPath: String) -> Bool {
        let src = shellSingleQuoted(sourcePath)
        let dst = shellSingleQuoted(destPath)
        let shellCmd = "rm -rf \(dst) && ditto \(src) \(dst) && xattr -dr com.apple.quarantine \(dst) 2>/dev/null || true"
        let escapedForAppleScript = shellCmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escapedForAppleScript)\" with administrator privileges"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0 && FileManager.default.fileExists(atPath: destPath)
        } catch {
            return false
        }
    }

    private static func installSymlinkWithAdminPrivileges(from sourcePath: String, to symlinkPath: String) -> Bool {
        let src = shellSingleQuoted(sourcePath)
        let dst = shellSingleQuoted(symlinkPath)
        let parent = shellSingleQuoted(URL(fileURLWithPath: symlinkPath).deletingLastPathComponent().path)
        let shellCmd = "mkdir -p \(parent) && ln -sf \(src) \(dst)"
        let escapedForAppleScript = shellCmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escapedForAppleScript)\" with administrator privileges"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0 && FileManager.default.fileExists(atPath: symlinkPath)
        } catch {
            return false
        }
    }

    private static func scheduleRelaunch(of appURL: URL) {
        let pid = ProcessInfo.processInfo.processIdentifier
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [
            "-c",
            "while kill -0 \"$1\" 2>/dev/null; do sleep 0.1; done; open -n \"$2\"",
            "_",
            "\(pid)",
            appURL.path
        ]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
    }
    #endif

    func refreshMountedVolumes() {
        #if os(macOS)
        Task { @MainActor [weak self] in
            // Run blocking `getfsstat`/VFS resource probes on a non-cooperative GCD queue
            // so stalled remote AFP mounts never starve Swift's cooperative thread pool.
            let scanned: [MountedVolumeEntry] = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: Self.scanMountedVolumes())
                }
            }
            guard let self else { return }
            self.mountedVolumes = scanned
            if let currentID = self.selectedMountID,
               !scanned.contains(where: { $0.id == currentID }) {
                self.selectedMountID = nil
            }
        }
        #elseif os(Linux)
        Task { @MainActor [weak self] in
            // Run blocking `statvfs(2)` on a non-cooperative GCD queue so probing our own
            // in-process FUSE mountpoint cannot self-deadlock Swift's cooperative pool.
            let scanned: [MountedVolumeEntry] = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: Self.scanLinuxFuseMounts())
                }
            }
            guard let self else { return }
            self.mountedVolumes = scanned
            if let currentID = self.selectedMountID,
               !scanned.contains(where: { $0.id == currentID }) {
                self.selectedMountID = nil
            }
        }
        #endif
    }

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
        #if os(macOS)
        guard !isMounting else { return }
        isMounting = true
        errorMessage = ""
        statusMessage = "Mounting \"\(volumeName)\"..."

        var comps = URLComponents()
        let keychainKey: String
        switch selection.transport {
        case .tcp(let host, let port):
            comps.scheme = "aft"
            comps.host = host
            if port != 548 { comps.port = Int(port) }
            comps.path = "/\(volumeName)"
            keychainKey = "\(host):\(port)"
        case .etherTalk(let interface, let address):
            let addrStr = "\(address.network).\(address.node).\(address.socket)"
            comps.scheme = "aft+at"
            comps.host = interface
            comps.path = "/\(addrStr)/\(volumeName)"
            keychainKey = addrStr
        case .ltoUDP:
            isMounting = false
            errorMessage = "Finder mounting is not supported for LToUDP servers; open this volume in AfterTalk instead."
            statusMessage = ""
            return
        case .aurp:
            isMounting = false
            errorMessage = "Finder mounting is not supported for AURP tunnel servers; open this volume in AfterTalk instead."
            statusMessage = ""
            return
        case .tashTalk:
            isMounting = false
            errorMessage = "Finder mounting is not supported for TashTalk serial servers; open this volume in AfterTalk instead."
            statusMessage = ""
            return
        }

        if readOnly {
            comps.queryItems = [URLQueryItem(name: "readonly", value: "1")]
        }

        if !isGuest && !username.isEmpty {
            comps.user = username
            if !password.isEmpty {
                AFPKeychainStore.savePassword(password, serverKey: keychainKey, username: username)
            }
        }

        let storedVolPassword = (volumePassword?.isEmpty == false)
        if let volPass = volumePassword, !volPass.isEmpty {
            AFPKeychainStore.saveVolumePassword(volPass, serverKey: keychainKey, volumeName: volumeName)
        }

        guard let mountURL = comps.url else {
            if storedVolPassword && !keepPasswordInKeychain {
                AFPKeychainStore.deleteVolumePassword(serverKey: keychainKey, volumeName: volumeName)
            }
            isMounting = false
            errorMessage = "Could not construct a valid AFP mount address."
            statusMessage = ""
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let mountPoint = try await Self.performMount(url: mountURL, volumeName: volumeName, readOnly: readOnly)
                if !isGuest && !keepPasswordInKeychain && !username.isEmpty {
                    AFPKeychainStore.deletePassword(serverKey: keychainKey, username: username)
                }
                if storedVolPassword && !keepPasswordInKeychain {
                    AFPKeychainStore.deleteVolumePassword(serverKey: keychainKey, volumeName: volumeName)
                }
                self.statusMessage = readOnly
                    ? "Mounted \"\(volumeName)\" read-only in Finder."
                    : "Mounted \"\(volumeName)\" in Finder."
                self.refreshMountedVolumes()
                if revealInFinder {
                    PlatformBridge.openURL(mountPoint)
                }
            } catch {
                if !isGuest && !keepPasswordInKeychain && !username.isEmpty {
                    AFPKeychainStore.deletePassword(serverKey: keychainKey, username: username)
                }
                if storedVolPassword && !keepPasswordInKeychain {
                    AFPKeychainStore.deleteVolumePassword(serverKey: keychainKey, volumeName: volumeName)
                }
                self.errorMessage = PlatinumForm.friendlyError(error)
                self.statusMessage = ""
            }
            self.isMounting = false
        }
        #elseif os(Linux)
        guard !isMounting else { return }
        refreshLinuxFuseStatus()
        guard linuxFuseStatus.isReady else {
            errorMessage = linuxFuseStatus.guidanceText ?? "FUSE mounting requires fuse3 (fusermount3) and /dev/fuse."
            return
        }
        let mountBaseDir = resolvedLinuxMountBaseDirectory
        isMounting = true
        errorMessage = ""
        statusMessage = "Mounting \"\(volumeName)\" via FUSE..."

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let transport: any AFPTransport
                let hostLabel: String
                switch selection.transport {
                case .tcp(let host, let port):
                    transport = DSITransport(host: host, port: port)
                    hostLabel = port == 548 ? host : "\(host):\(port)"
                case .etherTalk(let interface, let address):
                    transport = AppleTalkTransport(
                        interface: interface,
                        serverSLS: address,
                        localNode: 1,
                        ioFactory: { @Sendable () in LocalAppleTalkService() }
                    )
                    hostLabel = "\(address.network).\(address.node).\(address.socket)"
                case .ltoUDP(let group, let port, let address):
                    transport = AppleTalkTransport(
                        interface: LToUDPConstants.interfaceString(group: group, port: port),
                        serverSLS: address,
                        localNode: 1,
                        ioFactory: { @Sendable () in LToUDPService(group: group, port: port) }
                    )
                    hostLabel = "\(address.network).\(address.node).\(address.socket)"
                case .aurp(let peerHost, let peerPort, let localPort, let address):
                    transport = AppleTalkTransport(
                        interface: AURPConstants.interfaceString(
                            peerHost: peerHost,
                            peerPort: peerPort,
                            localPort: localPort
                        ),
                        serverSLS: address,
                        localNode: 1,
                        ioFactory: { @Sendable () in
                            AURPTunnelService(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
                        }
                    )
                    hostLabel = "\(address.network).\(address.node).\(address.socket)"
                case .tashTalk(let device, let address):
                    transport = AppleTalkTransport(
                        interface: TashTalkConstants.interfaceString(device: device),
                        serverSLS: address,
                        localNode: 1,
                        ioFactory: { @Sendable () in
                            TashTalkService(devicePath: device)
                        }
                    )
                    hostLabel = "\(address.network).\(address.node).\(address.socket)"
                }

                let client = AFPClient(transport: transport)
                if readOnly { await client.setReadOnly(true) }
                try await client.connect()
                let effectiveGuest = isGuest || username.isEmpty
                if effectiveGuest {
                    try await client.loginGuest()
                } else {
                    try await client.login(username: username, password: password)
                }
                let volID = try await client.openVolume(name: volumeName, password: volumePassword)

                let mountPointURL = try Self.createLinuxMountPoint(volumeName: volumeName, baseDirectory: mountBaseDir)
                let mountPath = mountPointURL.path
                let reconnectCreds = AFPFuseReconnectCredentials(
                    username: username,
                    password: password,
                    isGuest: effectiveGuest,
                    volumePassword: volumePassword
                )
                let fs = AFPFuseFileSystem(
                    client: client,
                    config: AFPFuseConfiguration(
                        volumeID: volID,
                        volumeName: volumeName,
                        readOnly: readOnly,
                        uid: UInt32(Glibc.getuid()),
                        gid: UInt32(Glibc.getgid()),
                        credentials: reconnectCreds
                    )
                )
                let session = FuseMountSession(
                    mountPoint: mountPath,
                    filesystem: fs,
                    fsName: "aft://\(hostLabel)/\(volumeName)"
                )

                let runTask = Task { @MainActor [weak self] in
                    let mountError: (any Error)? = await Task.detached {
                        var caughtError: (any Error)?
                        do {
                            try await session.mountAndRun()
                        } catch {
                            caughtError = error
                        }
                        let activeVolID = await fs.activeVolumeID
                        try? await client.closeVolume(activeVolID)
                        await client.disconnect()
                        Self.removeEmptyManagedMountPoint(mountPath, baseDirectory: mountBaseDir)
                        return caughtError
                    }.value
                    if let mountError {
                        self?.errorMessage = PlatinumForm.friendlyError(mountError)
                    }
                    self?.activeFuseSessions.removeValue(forKey: mountPath)
                    self?.refreshMountedVolumes()
                }
                self.activeFuseSessions[mountPath] = (session, runTask)

                // Wait until fusermount3 registers the new mount in /proc/mounts
                // (up to 1.5 s) before launching xdg-open so the host file manager
                // always opens the mounted AFP volume instead of an empty directory.
                var mountReady = false
                for _ in 0..<30 {
                    if self.activeFuseSessions[mountPath] == nil {
                        break
                    }
                    let active = await Task.detached { FuseMountSession.listActiveMounts() }.value
                    if active.contains(where: { $0.mountPoint == mountPath }) {
                        mountReady = true
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                if self.activeFuseSessions[mountPath] != nil {
                    self.statusMessage = readOnly
                        ? "Mounted \"\(volumeName)\" read-only at \(mountPath)."
                        : "Mounted \"\(volumeName)\" at \(mountPath)."
                    self.refreshMountedVolumes()
                    if revealInFinder && mountReady {
                        PlatformBridge.openURL(mountPointURL)
                    }
                }
            } catch {
                self.errorMessage = PlatinumForm.friendlyError(error)
                self.statusMessage = ""
            }
            self.isMounting = false
        }
        #else
        errorMessage = "OS mounting is not supported on this platform."
        #endif
    }

    func unmountVolume(_ entry: MountedVolumeEntry) {
        #if os(macOS)
        errorMessage = ""
        statusMessage = "Ejecting \"\(entry.name)\"..."
        let path = entry.mountPoint.path
        Task.detached { [weak self] in
            let (status, errMsg) = (try? await Self.runProcess("/sbin/umount", arguments: [path])) ?? (-1, "Failed to eject volume.")
            if status == 0 {
                // Only remove empty directories inside AfterTalk's own managed Mounts folder (never recursive removeItem!)
                Self.removeEmptyManagedMountPoint(path)
            }
            await MainActor.run {
                guard let self else { return }
                if status == 0 {
                    self.statusMessage = "Ejected \"\(entry.name)\"."
                } else {
                    self.errorMessage = PlatinumForm.friendlyError(errMsg.isEmpty ? "Could not eject \"\(entry.name)\"." : errMsg)
                    self.statusMessage = ""
                }
                self.refreshMountedVolumes()
            }
        }
        #elseif os(Linux)
        errorMessage = ""
        statusMessage = "Unmounting \"\(entry.name)\"..."
        let path = entry.mountPoint.path
        let mountBaseDir = resolvedLinuxMountBaseDirectory
        let activeSession = activeFuseSessions[path]?.session
        Task { @MainActor [weak self] in
            if let activeSession {
                await activeSession.stopAsync()
            }
            let errText: String = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    var err = ""
                    do {
                        try FuseMountSession.unmount(mountPoint: path)
                    } catch {
                        err = error.localizedDescription
                    }
                    Self.removeEmptyManagedMountPoint(path, baseDirectory: mountBaseDir)
                    continuation.resume(returning: err)
                }
            }
            guard let self else { return }
            if errText.isEmpty {
                self.statusMessage = "Unmounted \"\(entry.name)\"."
            } else {
                self.errorMessage = PlatinumForm.friendlyError(errText)
                self.statusMessage = ""
            }
            self.refreshMountedVolumes()
        }
        #endif
    }

    func revealInFinder(_ entry: MountedVolumeEntry) {
        PlatformBridge.openURL(entry.mountPoint)
    }

    func stopAllManagedMounts() {
        #if os(Linux)
        let sessions = Array(activeFuseSessions.values.map(\.session))
        activeFuseSessions.removeAll()
        if !sessions.isEmpty {
            DispatchQueue.global(qos: .userInitiated).async {
                for session in sessions {
                    session.stop()
                }
            }
        }
        #endif
    }

    // MARK: - Helpers

    #if os(macOS)
    private nonisolated static var managedMountsRootPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AfterTalk/Mounts", isDirectory: true)
            .standardizedFileURL.path
    }

    private nonisolated static func removeEmptyManagedMountPoint(_ rawPath: String) {
        let standardized = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        let root = managedMountsRootPath
        guard standardized.hasPrefix(root + "/") else { return }
        _ = Darwin.rmdir(standardized)
    }

    private nonisolated static func sanitizedMountDirectoryName(_ raw: String) -> String {
        let filtered = raw
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if filtered.isEmpty || filtered == "." || filtered == ".." {
            return "AFPVolume"
        }
        return filtered
    }

    private nonisolated static func performMount(url: URL, volumeName: String, readOnly: Bool = false) async throws -> URL {
        let safeName = sanitizedMountDirectoryName(volumeName.isEmpty ? "AFPVolume" : volumeName)
        let mountsRoot = URL(fileURLWithPath: managedMountsRootPath, isDirectory: true)
        try FileManager.default.createDirectory(
            at: mountsRoot,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let mountPoint = mountsRoot.appendingPathComponent("\(safeName)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(
            at: mountPoint,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )

        var args = ["-F", "-t", "aft"]
        if readOnly {
            args.append(contentsOf: ["-o", "rdonly"])
        }
        args.append(contentsOf: [url.absoluteString, mountPoint.path])

        let (status, errMsg) = try await runProcess("/sbin/mount", arguments: args)
        if status == 0 {
            return mountPoint
        }
        _ = Darwin.rmdir(mountPoint.path)
        throw NSError(
            domain: "AfterTalkFSKit",
            code: Int(status),
            userInfo: [NSLocalizedDescriptionKey: errMsg.isEmpty ? "Could not mount \"\(volumeName)\"." : errMsg]
        )
    }

    private nonisolated static func runProcess(_ executable: String, arguments: [String]) async throws -> (Int32, String) {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(filePath: executable)
            process.arguments = arguments

            let errPipe = Pipe()
            process.standardError = errPipe

            process.terminationHandler = { proc in
                let data = errPipe.fileHandleForReading.readDataToEndOfFile()
                let msg = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                continuation.resume(returning: (proc.terminationStatus, msg))
            }

            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    private nonisolated static func scanMountedVolumes() -> [MountedVolumeEntry] {
        var results: [MountedVolumeEntry] = []

        var mountCount = getfsstat(nil, 0, MNT_NOWAIT)
        guard mountCount > 0 else { return [] }

        var mounts = Array<Darwin.statfs>(repeating: Darwin.statfs(), count: Int(mountCount))
        mountCount = getfsstat(&mounts, Int32(MemoryLayout<Darwin.statfs>.stride * Int(mountCount)), MNT_NOWAIT)
        guard mountCount > 0 else { return [] }

        for var mount in mounts.prefix(Int(mountCount)) {
            let mntFrom = withUnsafePointer(to: &mount.f_mntfromname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            let mntOn = withUnsafePointer(to: &mount.f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }

            guard mntFrom.hasPrefix("aft://") ||
                  mntFrom.hasPrefix("aft+at://") else {
                continue
            }

            let url = URL(filePath: mntOn)
            let keys: Set<URLResourceKey> = [
                .volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeIsReadOnlyKey
            ]
            let values = try? url.resourceValues(forKeys: keys)
            let volumeName = values?.volumeName ?? url.lastPathComponent

            let hostLabel: String
            if let parsed = URL(string: mntFrom) {
                if parsed.scheme == "aft+at" {
                    let parts = parsed.pathComponents.filter { $0 != "/" }
                    hostLabel = parts.first ?? (parsed.host ?? mntFrom)
                } else {
                    let portSuffix = parsed.port.map { ":\($0)" } ?? ""
                    hostLabel = "\(parsed.host ?? mntFrom)\(portSuffix)"
                }
            } else {
                hostLabel = mntFrom
            }

            results.append(MountedVolumeEntry(
                id: mntOn,
                name: volumeName,
                sourceURL: mntFrom,
                serverHost: hostLabel,
                mountPoint: url,
                isReadOnly: values?.volumeIsReadOnly ?? false,
                totalBytes: UInt64(max(0, values?.volumeTotalCapacity ?? 0)),
                freeBytes: UInt64(max(0, values?.volumeAvailableCapacity ?? 0))
            ))
        }
        return results
    }
    #elseif os(Linux)
    private nonisolated static func createLinuxMountPoint(volumeName: String, baseDirectory: String) throws -> URL {
        let safeName = LinuxFuseMountBaseDirectory.sanitizedVolumeDirectoryName(volumeName.isEmpty ? "AFPVolume" : volumeName)
        let root = URL(fileURLWithPath: baseDirectory, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let mountPoint = root.appendingPathComponent("\(safeName)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return mountPoint
    }

    private nonisolated static func removeEmptyManagedMountPoint(_ rawPath: String, baseDirectory: String) {
        let standardized = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        let root = URL(fileURLWithPath: baseDirectory, isDirectory: true).standardizedFileURL.path
        guard standardized.hasPrefix(root + "/") else { return }
        _ = Glibc.rmdir(standardized)
    }

    private nonisolated static func scanLinuxFuseMounts() -> [MountedVolumeEntry] {
        FuseMountSession.listActiveMounts().map { m in
            var sv = statvfs()
            var totalBytes: UInt64 = 0
            var freeBytes: UInt64 = 0
            if statvfs(m.mountPoint, &sv) == 0 {
                let frsize = UInt64(sv.f_frsize > 0 ? sv.f_frsize : sv.f_bsize)
                totalBytes = UInt64(sv.f_blocks) * frsize
                freeBytes = UInt64(sv.f_bavail) * frsize
            }
            let url = URL(fileURLWithPath: m.mountPoint, isDirectory: true)
            let parsed = URL(string: m.source)
            let name = parsed?.lastPathComponent.isEmpty == false ? parsed!.lastPathComponent : url.lastPathComponent
            let host = parsed?.host ?? m.source
            return MountedVolumeEntry(
                id: m.mountPoint,
                name: name,
                sourceURL: m.source,
                serverHost: host,
                mountPoint: url,
                isReadOnly: m.isReadOnly,
                totalBytes: totalBytes,
                freeBytes: freeBytes
            )
        }
    }
    #else
    private nonisolated static func removeEmptyManagedMountPoint(_ rawPath: String) {}
    #endif
}
#else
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
    func resolvedMCPCommandPath(platform: MountPlatformKind = .current) -> String { "aft" }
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
        errorMessage = "OS Finder mounting requires the native AfterTalk desktop app."
    }
    func unmountVolume(_ entry: MountedVolumeEntry) {}
    func revealInFinder(_ entry: MountedVolumeEntry) {}
    func stopAllManagedMounts() {}
}
#endif
