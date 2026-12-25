// FSKitMountService.swift
// AfterTalkGUI
//
// Manages native macOS Finder mounts via the AfterTalkFS FSKit extension,
// scans currently mounted aft:// / aft+at:// / aft+udp:// volumes, and checks
// FSKit extension + SMAppService LaunchDaemon status automatically via system notifications.

#if os(macOS)
import AppKit
import Darwin
import ServiceManagement
#endif
import Foundation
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

@MainActor
final class FSKitMountService {
    static let extensionBundleID = "com.codebutler.aftertalk.fs"
    static let helperPlistName = "com.codebutler.aftertalk.helper.plist"

    @State var mountedVolumes: [MountedVolumeEntry] = []
    @State var selectedMountID: String? = nil
    @State var extensionStatus: ExtensionStatusKind = .checking
    @State var helperStatus: HelperDaemonStatusKind = .checking
    @State var isMounting: Bool = false
    @State var statusMessage: String = ""
    @State var errorMessage: String = ""

    #if os(macOS)
    private nonisolated(unsafe) var mountObserver: NSObjectProtocol?
    private nonisolated(unsafe) var unmountObserver: NSObjectProtocol?
    private nonisolated(unsafe) var activeObserver: NSObjectProtocol?
    #endif

    /// Convenience accessor for the currently selected mounted volume by stable ID.
    var selectedMountEntry: MountedVolumeEntry? {
        guard let id = selectedMountID else { return nil }
        return mountedVolumes.first(where: { $0.id == id })
    }

    /// True when the running executable is inside `/Applications/AfterTalk.app`.
    var isRunningFromApplications: Bool {
        #if os(macOS)
        Bundle.main.bundlePath.hasPrefix("/Applications/") && Bundle.main.bundlePath.hasSuffix(".app")
        #else
        false
        #endif
    }

    init() {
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
        Task { await refreshExtensionStatus() }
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

    func refreshMountedVolumes() {
        #if os(macOS)
        Task.detached { [weak self] in
            let scanned = Self.scanMountedVolumes()
            await MainActor.run {
                guard let self else { return }
                self.mountedVolumes = scanned
                if let currentID = self.selectedMountID,
                   !scanned.contains(where: { $0.id == currentID }) {
                    self.selectedMountID = nil
                }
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
        case .udp(let bindAddress, let bindPort, let serverAddress):
            let addrStr = "\(serverAddress.network).\(serverAddress.node).\(serverAddress.socket)"
            comps.scheme = "aft+udp"
            comps.host = bindAddress
            if bindPort != 1029 { comps.port = Int(bindPort) }
            comps.path = "/\(addrStr)/\(volumeName)"
            keychainKey = addrStr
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
        #else
        errorMessage = "Finder Integration requires macOS 15.4 or later."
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
        #endif
    }

    func revealInFinder(_ entry: MountedVolumeEntry) {
        PlatformBridge.openURL(entry.mountPoint)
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
                  mntFrom.hasPrefix("aft+at://") ||
                  mntFrom.hasPrefix("aft+udp://") else {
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
                if parsed.scheme == "aft+at" || parsed.scheme == "aft+udp" {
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
    #else
    private nonisolated static func removeEmptyManagedMountPoint(_ rawPath: String) {}
    private nonisolated static func performMount(url: URL, volumeName: String, readOnly: Bool = false) async throws -> URL {
        throw NSError(domain: "AfterTalkFSKit", code: -1, userInfo: [NSLocalizedDescriptionKey: "Finder Integration requires macOS 15.4 or later."])
    }
    private nonisolated static func runProcess(_ executable: String, arguments: [String]) async throws -> (Int32, String) {
        (-1, "Unsupported on Linux.")
    }
    #endif
}
