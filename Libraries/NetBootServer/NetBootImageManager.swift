// NetBootImageManager.swift
// NetBootServer
//
// Discovers Classic Mac NetBoot `.nbi` bundles and simple boot image folders, provisions
// per-client copy-on-write / sparse read-write shadow `.img` files, and coordinates
// TFTPServer + BSDPServer + AfterTalk's AFPServerCore over TCP/DSI into one cohesive
// Classic Mac NetBoot server.
//
// Authoritative References:
// - Apple NetBoot `.nbi` Bundle Format (`NBImageInfo.plist`: Name, Index, Kind, IsInstall,
//   IsDefault, IsEnabled, Architectures, BootFile, RootPath)
// - Apple BSDP ProxyDHCP (`shadow_mount_path` / `shadow_file_path` over AFP-over-TCP port 548)

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Logging
#if !os(WASI)
import AFPServer
#endif

// MARK: - Discovered Image Set & Shadow Allocation Models

/// Discovered Classic Mac NetBoot image set (`.nbi` bundle or plain folder containing
/// a `Mac OS ROM` booter and a shared read-only system disk image).
public struct NetBootImageSet: Sendable, Equatable, Identifiable {
    /// BSDP 32-bit image identifier (from `NBImageInfo.plist` `Index`/`Kind`/`IsInstall`, or auto-assigned).
    public var id: BSDPImageID
    /// Human-readable display name shown in Startup Disk, Open Firmware, CLI, and Platinum GUI.
    public var name: String
    /// Containing folder name inside `imagesDirectory` (e.g. `"MacOS922.nbi"` or `"MacOS9"`).
    public var folderName: String
    /// Relative path from `imagesDirectory` (TFTP root) to the Open Firmware booter (e.g. `"MacOS922.nbi/Mac OS ROM"`).
    public var booterRelativePath: String
    /// Relative path from `imagesDirectory` (`NetBootImages` AFP share) to the shared read-only system `.img`.
    public var systemImageRelativePath: String
    /// Optional relative path to a blank scratch/shadow template `.img` to copy-on-write clone per client.
    public var shadowTemplateRelativePath: String?
    /// CPU architecture (`"ppc"` for New World PowerPC Macs, `"i386"` for Intel Macs).
    public var architecture: String
    /// Whether this image is advertised as the default BSDP boot image.
    public var isDefault: Bool
    /// Whether this image is enabled in `NBImageInfo.plist`.
    public var isEnabled: Bool
    /// Booter file size in bytes (for GUI display and TFTP `tsize`).
    public var booterSizeBytes: UInt64
    /// Shared system `.img` file size in bytes.
    public var systemImageSizeBytes: UInt64

    /// Create a NetBoot image set descriptor.
    public init(
        id: BSDPImageID,
        name: String,
        folderName: String,
        booterRelativePath: String,
        systemImageRelativePath: String,
        shadowTemplateRelativePath: String? = nil,
        architecture: String = "ppc",
        isDefault: Bool = false,
        isEnabled: Bool = true,
        booterSizeBytes: UInt64 = 0,
        systemImageSizeBytes: UInt64 = 0
    ) {
        self.id = id
        self.name = name
        self.folderName = folderName
        self.booterRelativePath = booterRelativePath
        self.systemImageRelativePath = systemImageRelativePath
        self.shadowTemplateRelativePath = shadowTemplateRelativePath
        self.architecture = architecture
        self.isDefault = isDefault
        self.isEnabled = isEnabled
        self.booterSizeBytes = booterSizeBytes
        self.systemImageSizeBytes = systemImageSizeBytes
    }

    /// Convert into the lightweight wire descriptor consumed by ``NetBootProtocolResponder``.
    public var advertisedImage: NetBootAdvertisedImage {
        NetBootAdvertisedImage(
            id: id,
            name: name,
            booterTFTPPath: booterRelativePath,
            systemImageRelativePath: systemImageRelativePath,
            architecture: architecture,
            isDefault: isDefault
        )
    }
}

/// Result of provisioning a per-client writable shadow `.img` file for a booting Classic Mac.
public struct NetBootShadowAllocation: Sendable, Equatable {
    /// Client MAC address (`"xx:xx:xx:xx:xx:xx"`).
    public let clientMAC: String
    /// Absolute local filesystem URL of the client's writable shadow `.img` file.
    public let fileURL: URL
    /// Path relative to the `NetBootClients` AFP volume root (e.g. `"client-000a95112233/shadow.img"`).
    public let relativePath: String
    /// Machine name assigned to the booting client (e.g. `"NetBoot-112233"`).
    public let machineName: String
    /// True if a new shadow file was freshly cloned/created; false if an existing client shadow was reused.
    public let freshlyCreated: Bool
}

#if !os(WASI)
private let netbootLogger = Logger(label: "com.codebutler.aftertalk.netboot")

/// Errors thrown by ``NetBootImageManager`` when provisioning per-client shadow images.
public enum NetBootImageError: Error, LocalizedError, Sendable {
    case shadowCreationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .shadowCreationFailed(let path):
            return "Failed to create NetBoot client shadow image at \(path)."
        }
    }
}

/// Thread-safe box capturing an early bind/startup error thrown by `AFPServerCore.start()`.
private final class AFPStartupErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storedError: Error?

    func record(_ error: Error) {
        lock.lock()
        storedError = error
        lock.unlock()
    }

    var error: Error? {
        lock.lock()
        defer { lock.unlock() }
        return storedError
    }
}

// MARK: - NetBoot Image & Shadow Manager

/// Scans a NetBoot images directory for `.nbi` bundles / Classic Mac image folders and
/// provisions per-client copy-on-write / sparse writable shadow `.img` files backed by
/// AfterTalk's `AFPServer`.
public actor NetBootImageManager {
    /// Root directory containing `.nbi` bundles / booter + shared system `.img` files (exported read-only).
    public let imagesDirectory: URL
    /// Writable directory storing per-client `client-<mac>/shadow.img` files (exported read-write).
    public let clientsDirectory: URL
    /// Default sparse shadow file size in bytes when no template shadow `.img` exists (default 64 MiB).
    public let defaultShadowSizeBytes: UInt64

    /// Create a NetBoot image manager.
    ///
    /// - Parameters:
    ///   - imagesDirectory: Folder containing `.nbi` bundles or Classic Mac NetBoot files.
    ///   - clientsDirectory: Writable folder for per-client shadow images (defaults to `<imagesDirectory>/NetBootClients`).
    ///   - defaultShadowSizeBytes: Sparse shadow size when creating fresh shadow files without a template (default 64 MiB).
    public init(
        imagesDirectory: URL,
        clientsDirectory: URL? = nil,
        defaultShadowSizeBytes: UInt64 = 64 * 1024 * 1024
    ) {
        self.imagesDirectory = imagesDirectory
        self.clientsDirectory = clientsDirectory ?? imagesDirectory.appendingPathComponent("NetBootClients", isDirectory: true)
        self.defaultShadowSizeBytes = defaultShadowSizeBytes
    }

    /// Scan `imagesDirectory` and return all valid NetBoot image sets.
    ///
    /// Supports both:
    /// 1. Standard Apple `.nbi` bundles containing `NBImageInfo.plist` (parsed via `PropertyListSerialization`),
    ///    a booter file (`Mac OS ROM`, `booter`, `ppc/booter`, etc.), and a shared system `.img`/`.dmg`.
    /// 2. Plain directories (including `imagesDirectory` itself) containing a `Mac OS ROM` booter and
    ///    a shared `.img`/`.dmg`/`.dsk` system image.
    public func discoverImages() -> [NetBootImageSet] {
        let fm = FileManager.default
        var results: [NetBootImageSet] = []
        var usedIndices = Set<UInt16>()
        var nextAutoIndex: UInt16 = 1

        func allocateIndex(preferred: UInt16?) -> UInt16 {
            if let preferred, preferred > 0, !usedIndices.contains(preferred) {
                usedIndices.insert(preferred)
                return preferred
            }
            while usedIndices.contains(nextAutoIndex) && nextAutoIndex < UInt16.max {
                nextAutoIndex += 1
            }
            usedIndices.insert(nextAutoIndex)
            return nextAutoIndex
        }

        // First, inspect immediate subdirectories (both *.nbi bundles and plain image folders).
        if let entries = try? fm.contentsOfDirectory(
            at: imagesDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            let sorted = entries.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            for entry in sorted {
                let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDir else { continue }
                // Skip the writable per-client shadow directory if nested inside imagesDirectory.
                if entry.standardizedFileURL.path == clientsDirectory.standardizedFileURL.path {
                    continue
                }
                if let image = inspectImageDirectory(entry, relativePrefix: entry.lastPathComponent, allocateIndex: allocateIndex) {
                    results.append(image)
                }
            }
        }

        // Also support placing `Mac OS ROM` + `NetBoot HD.img` directly at the root of `imagesDirectory`.
        if results.isEmpty,
           let rootImage = inspectImageDirectory(imagesDirectory, relativePrefix: "", allocateIndex: allocateIndex) {
            results.append(rootImage)
        }

        // Guarantee exactly one enabled image is marked default when at least one image exists.
        if !results.isEmpty && !results.contains(where: \.isDefault) {
            if let firstEnabledIdx = results.firstIndex(where: \.isEnabled) {
                results[firstEnabledIdx].isDefault = true
            } else {
                results[0].isDefault = true
            }
        }

        return results
    }

    /// Provision (or reuse) a per-client writable shadow `.img` file under `clientsDirectory`.
    ///
    /// Uses `FileManager.default.copyItem` when a shadow template exists (which leverages APFS
    /// copy-on-write cloning on macOS and reflinks on supported Linux filesystems), or creates a
    /// sparse file sized to `defaultShadowSizeBytes` so disk blocks are only consumed on write.
    public func provisionShadowImage(
        forClientMAC mac: NetBootMACAddress,
        image: NetBootImageSet?
    ) throws -> NetBootShadowAllocation {
        let fm = FileManager.default
        let clientDirName = "client-\(mac.compactHex)"
        let clientDir = clientsDirectory.appendingPathComponent(clientDirName, isDirectory: true)
        try fm.createDirectory(at: clientDir, withIntermediateDirectories: true)

        let shadowFileName = "shadow.img"
        let shadowURL = clientDir.appendingPathComponent(shadowFileName, isDirectory: false)
        let relativePath = "\(clientDirName)/\(shadowFileName)"
        let machineName = "NetBoot-\(mac.shortSuffix)"

        if fm.fileExists(atPath: shadowURL.path) {
            return NetBootShadowAllocation(
                clientMAC: mac.description,
                fileURL: shadowURL,
                relativePath: relativePath,
                machineName: machineName,
                freshlyCreated: false
            )
        }

        // Prefer copy-on-write cloning a template shadow/scratch image from the .nbi bundle if provided.
        if let templateRel = image?.shadowTemplateRelativePath,
           let templateURL = TFTPPathValidator.resolveSafePath(requested: templateRel, rootDirectory: imagesDirectory),
           fm.fileExists(atPath: templateURL.path) {
            try fm.copyItem(at: templateURL, to: shadowURL)
            netbootLogger.info("Cloned NetBoot shadow image for \(mac) from \(templateRel)")
        } else {
            // Create a sparse writable shadow image file (occupies minimal host blocks until written).
            guard fm.createFile(atPath: shadowURL.path, contents: nil) else {
                throw NetBootImageError.shadowCreationFailed(shadowURL.path)
            }
            let handle = try FileHandle(forWritingTo: shadowURL)
            defer { try? handle.close() }
            try handle.truncate(atOffset: defaultShadowSizeBytes)
            netbootLogger.info("Created \(defaultShadowSizeBytes)-byte sparse NetBoot shadow image for \(mac)")
        }

        return NetBootShadowAllocation(
            clientMAC: mac.description,
            fileURL: shadowURL,
            relativePath: relativePath,
            machineName: machineName,
            freshlyCreated: true
        )
    }

    // MARK: - Directory & NBImageInfo.plist Inspection

    /// Inspect a single `.nbi` or plain NetBoot folder using `PropertyListSerialization` (no regexes).
    private func inspectImageDirectory(
        _ directory: URL,
        relativePrefix: String,
        allocateIndex: (UInt16?) -> UInt16
    ) -> NetBootImageSet? {
        let fm = FileManager.default
        let plistURL = directory.appendingPathComponent("NBImageInfo.plist")

        var plistDict: [String: Any]? = nil
        if fm.fileExists(atPath: plistURL.path),
           let data = try? Data(contentsOf: plistURL),
           let parsed = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
            plistDict = parsed
        }

        // Resolve booter file (`BootFile` from NBImageInfo.plist, or standard Classic Mac `Mac OS ROM`).
        let candidateBooters: [String] = {
            var list: [String] = []
            if let bootFile = plistDict?["BootFile"] as? String, !bootFile.isEmpty {
                list.append(bootFile)
                list.append("ppc/\(bootFile)")
                list.append("i386/\(bootFile)")
            }
            list.append(contentsOf: [
                "Mac OS ROM",
                "ppc/Mac OS ROM",
                "ppc/booter",
                "booter",
                "i386/booter",
            ])
            return list
        }()

        var foundBooterRel: String?
        var booterSize: UInt64 = 0
        for rel in candidateBooters {
            let full = directory.appendingPathComponent(rel)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: full.path, isDirectory: &isDir), !isDir.boolValue {
                foundBooterRel = rel
                booterSize = fileSize(at: full)
                break
            }
        }
        guard let booterRel = foundBooterRel else {
            return nil
        }

        // Resolve shared system disk image (`RootPath` from NBImageInfo.plist, or `.img`/`.dmg`/`.dsk`).
        var foundSystemRel: String?
        var systemSize: UInt64 = 0
        if let rootPath = plistDict?["RootPath"] as? String, !rootPath.isEmpty {
            let full = directory.appendingPathComponent(rootPath)
            if fm.fileExists(atPath: full.path) {
                foundSystemRel = rootPath
                systemSize = fileSize(at: full)
            }
        }

        let files = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        let imageExtensions = Set(["img", "dmg", "dsk", "sparseimage"])

        var shadowTemplateRel: String?
        for fileURL in files.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
            let isDir = (try? fileURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard !isDir else { continue }
            let ext = fileURL.pathExtension.lowercased()
            guard imageExtensions.contains(ext) else { continue }
            let lowerName = fileURL.lastPathComponent.lowercased()

            // Treat files explicitly named shadow/scratch/private/applications as shadow templates.
            if lowerName.contains("shadow") || lowerName.contains("scratch") || lowerName.contains("private") {
                if shadowTemplateRel == nil {
                    shadowTemplateRel = fileURL.lastPathComponent
                }
            } else if foundSystemRel == nil {
                foundSystemRel = fileURL.lastPathComponent
                systemSize = fileSize(at: fileURL)
            }
        }

        guard let systemRel = foundSystemRel else {
            return nil
        }

        // Extract Apple NBImageInfo.plist metadata fields with sensible Classic Mac OS 9 defaults.
        let defaultDisplayName = directory.deletingPathExtension().lastPathComponent
        let name = (plistDict?["Name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? defaultDisplayName
        let plistIndex = (plistDict?["Index"] as? NSNumber).map { UInt16(clamping: $0.intValue) }
        let index = allocateIndex(plistIndex)
        let kindRaw = (plistDict?["Kind"] as? NSNumber)?.uint8Value ?? BSDPImageKind.macOS9.rawValue
        let kind = BSDPImageKind(rawValue: kindRaw) ?? .macOS9
        let isInstall = (plistDict?["IsInstall"] as? Bool) ?? false
        let isDefault = (plistDict?["IsDefault"] as? Bool) ?? false
        let isEnabled = (plistDict?["IsEnabled"] as? Bool) ?? true
        let archList = plistDict?["Architectures"] as? [String]
        let arch = archList?.first ?? "ppc"

        func prefixed(_ rel: String) -> String {
            relativePrefix.isEmpty ? rel : "\(relativePrefix)/\(rel)"
        }

        return NetBootImageSet(
            id: BSDPImageID(index: index, kind: kind, isInstall: isInstall),
            name: name,
            folderName: relativePrefix.isEmpty ? directory.lastPathComponent : relativePrefix,
            booterRelativePath: prefixed(booterRel),
            systemImageRelativePath: prefixed(systemRel),
            shadowTemplateRelativePath: shadowTemplateRel.map(prefixed),
            architecture: arch,
            isDefault: isDefault,
            isEnabled: isEnabled,
            booterSizeBytes: booterSize,
            systemImageSizeBytes: systemSize
        )
    }

    private func fileSize(at url: URL) -> UInt64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.uint64Value ?? 0
    }
}

// MARK: - Unified NetBoot Server Coordinator (TFTP + BSDP + AFPServer)

/// Unified configuration for running a complete Classic Mac NetBoot server
/// (TFTP bootloader server + BSDP ProxyDHCP / optional NetBoot 1.0 BOOTP + AFP-over-TCP file server).
public struct NetBootServerConfiguration: Sendable, Equatable {
    /// Directory containing `.nbi` bundles / `Mac OS ROM` + shared system `.img` files.
    public var imagesDirectory: URL
    /// Directory for per-client writable shadow `.img` files (default `<imagesDirectory>/NetBootClients`).
    public var clientsDirectory: URL?
    /// Local IPv4 address advertised to booting Macs in BSDP `siaddr`, Option 54, and `afp://` URLs.
    public var serverIP: NetBootIPv4
    /// UDP bind host for TFTP & BSDP (default `"0.0.0.0"`).
    public var bindHost: String
    /// TFTP UDP port (default `69`).
    public var tftpPort: UInt16
    /// BSDP/BOOTP UDP port (default `67`).
    public var bsdpPort: UInt16
    /// Whether to start an integrated TCP/DSI `AFPServerCore` exporting `NetBootImages` & `NetBootClients`.
    public var startAFPServer: Bool
    /// TCP/DSI port for the integrated `AFPServerCore` (default `548`).
    public var afpPort: UInt16
    /// Server name advertised via AFP and BOOTP `sname`.
    public var serverName: String
    /// Shared read-only AFP volume name (default `"NetBootImages"`).
    public var sharedVolumeName: String
    /// Writable per-client shadow AFP volume name (default `"NetBootClients"`).
    public var shadowVolumeName: String
    /// Optional AFP username (empty = Guest / `No User Authent`, standard for Classic Mac OS 9 NetBoot).
    public var afpUsername: String
    /// Optional AFP password (paired with `afpUsername`).
    public var afpPassword: String
    /// Optional Classic NetBoot 1.0 BOOTP configuration (disabled by default for LAN safety).
    public var netBoot1: NetBoot1Config
    /// Default sparse shadow image size in bytes (default 64 MiB).
    public var defaultShadowSizeBytes: UInt64

    public init(
        imagesDirectory: URL,
        clientsDirectory: URL? = nil,
        serverIP: NetBootIPv4,
        bindHost: String = "0.0.0.0",
        tftpPort: UInt16 = TFTPConstants.defaultPort,
        bsdpPort: UInt16 = BOOTPConstants.serverPort,
        startAFPServer: Bool = true,
        afpPort: UInt16 = 548,
        serverName: String = "AfterTalk NetBoot",
        sharedVolumeName: String = "NetBootImages",
        shadowVolumeName: String = "NetBootClients",
        afpUsername: String = "",
        afpPassword: String = "",
        netBoot1: NetBoot1Config = NetBoot1Config(),
        defaultShadowSizeBytes: UInt64 = 64 * 1024 * 1024
    ) {
        self.imagesDirectory = imagesDirectory
        self.clientsDirectory = clientsDirectory
        self.serverIP = serverIP
        self.bindHost = bindHost
        self.tftpPort = tftpPort
        self.bsdpPort = bsdpPort
        self.startAFPServer = startAFPServer
        self.afpPort = afpPort
        self.serverName = serverName
        self.sharedVolumeName = sharedVolumeName
        self.shadowVolumeName = shadowVolumeName
        self.afpUsername = afpUsername
        self.afpPassword = afpPassword
        self.netBoot1 = netBoot1
        self.defaultShadowSizeBytes = defaultShadowSizeBytes
    }
}

/// Combined live status snapshot of all NetBoot subsystems (TFTP, BSDP, AFP, discovered images).
public struct NetBootServerSnapshot: Sendable, Equatable {
    public let isRunning: Bool
    public let serverIP: NetBootIPv4
    public let images: [NetBootImageSet]
    public let tftp: TFTPServerSnapshot?
    public let bsdp: BSDPServerSnapshot?
    public let afpRunning: Bool
    public let afpPort: UInt16?
    public let afpConnectedClients: Int

    public init(
        isRunning: Bool,
        serverIP: NetBootIPv4,
        images: [NetBootImageSet],
        tftp: TFTPServerSnapshot?,
        bsdp: BSDPServerSnapshot?,
        afpRunning: Bool,
        afpPort: UInt16?,
        afpConnectedClients: Int
    ) {
        self.isRunning = isRunning
        self.serverIP = serverIP
        self.images = images
        self.tftp = tftp
        self.bsdp = bsdp
        self.afpRunning = afpRunning
        self.afpPort = afpPort
        self.afpConnectedClients = afpConnectedClients
    }
}

/// High-level coordinator orchestrating ``NetBootImageManager``, ``TFTPServer``,
/// ``BSDPServer``, and AfterTalk's ``AFPServerCore`` (TCP/DSI).
public actor NetBootServerCoordinator {
    public let configuration: NetBootServerConfiguration
    public let imageManager: NetBootImageManager

    private var tftpServer: TFTPServer?
    private var bsdpServer: BSDPServer?
    private var afpServer: AFPServerCore?
    private var afpTask: Task<Void, Never>?
    private var discoveredImages: [NetBootImageSet] = []
    private var isRunning = false
    private var boundAFPPort: UInt16?

    private let onTFTPEvent: (@Sendable (TFTPServerEvent) async -> Void)?
    private let onBSDPEvent: (@Sendable (BSDPServerEvent) async -> Void)?

    public init(
        configuration: NetBootServerConfiguration,
        onTFTPEvent: (@Sendable (TFTPServerEvent) async -> Void)? = nil,
        onBSDPEvent: (@Sendable (BSDPServerEvent) async -> Void)? = nil
    ) {
        self.configuration = configuration
        self.imageManager = NetBootImageManager(
            imagesDirectory: configuration.imagesDirectory,
            clientsDirectory: configuration.clientsDirectory,
            defaultShadowSizeBytes: configuration.defaultShadowSizeBytes
        )
        self.onTFTPEvent = onTFTPEvent
        self.onBSDPEvent = onBSDPEvent
    }

    /// Detect the best non-loopback local IPv4 address for advertising NetBoot services.
    public static func detectDefaultServerIP() -> NetBootIPv4 {
        for ipStr in DSINetworkAddressHelper.localIPv4Addresses() {
            if let ip = NetBootIPv4(string: ipStr) {
                return ip
            }
        }
        return NetBootIPv4(127, 0, 0, 1)
    }

    /// Start AFP-over-TCP (if enabled), TFTP, and BSDP servers together, rolling back cleanly on any bind error.
    public func start() async throws -> NetBootServerSnapshot {
        if isRunning {
            return await snapshot()
        }

        // Ensure clientsDirectory exists so AFPServer can mount NetBootClients immediately.
        let clientsDir = await imageManager.clientsDirectory
        try FileManager.default.createDirectory(at: clientsDir, withIntermediateDirectories: true)

        let images = await imageManager.discoverImages()
        self.discoveredImages = images

        var startedAFP: AFPServerCore?
        var startedAFPTask: Task<Void, Never>?
        var startedTFTP: TFTPServer?
        var startedBSDP: BSDPServer?

        do {
            // 1. Start integrated AFPServer over TCP/DSI exporting NetBootImages (RO) & NetBootClients (RW).
            var effectiveAFPPort = configuration.afpPort
            if configuration.startAFPServer {
                let roVol = LocalFilesystemVolume(
                    name: configuration.sharedVolumeName,
                    volumeID: 1,
                    rootPath: configuration.imagesDirectory,
                    readOnly: true
                )
                let rwVol = LocalFilesystemVolume(
                    name: configuration.shadowVolumeName,
                    volumeID: 2,
                    rootPath: clientsDir,
                    readOnly: false
                )

                var users: [AFPServerUser] = []
                var uams = ["No User Authent"]
                let allowGuest = configuration.afpUsername.isEmpty
                if !configuration.afpUsername.isEmpty {
                    users.append(AFPServerUser(username: configuration.afpUsername, password: configuration.afpPassword))
                    uams = ["Cleartxt Passwrd", "Randnum Exchange", "2-Way Randnum exchange"]
                }

                var afpConfig = AFPServerConfig(
                    serverName: configuration.serverName,
                    enableAppleTalk: false,
                    enableTCP: true,
                    tcpHost: configuration.bindHost,
                    tcpPort: configuration.afpPort,
                    advertisedTCPAddresses: [configuration.serverIP.description],
                    enableBonjour: false,
                    enableSLP: false,
                    supportedVersions: ["AFP2.2", "AFPVersion 2.1", "AFPVersion 2.0"],
                    supportedUAMs: uams,
                    allowGuest: allowGuest,
                    users: users
                )
                afpConfig.volumeAccess[1] = AFPVolumeAccess(guestAllowed: allowGuest, guestReadOnly: true)
                afpConfig.volumeAccess[2] = AFPVolumeAccess(guestAllowed: allowGuest, guestReadOnly: false)

                let core = try await AFPServerCore(config: afpConfig, volumes: [roVol, rwVol])
                let startupBox = AFPStartupErrorBox()
                let runTask = Task {
                    do {
                        try await core.start()
                    } catch {
                        startupBox.record(error)
                        await core.stop()
                    }
                }
                await core.waitUntilListening()
                if let startupError = startupBox.error {
                    runTask.cancel()
                    throw startupError
                }
                let actualAFPPort = await core.boundTCPPort ?? configuration.afpPort
                effectiveAFPPort = actualAFPPort
                self.boundAFPPort = actualAFPPort
                startedAFP = core
                startedAFPTask = runTask
            }

            // 2. Start read-only TFTP server rooted at imagesDirectory.
            let tftpConfig = TFTPServerConfiguration(
                host: configuration.bindHost,
                port: configuration.tftpPort,
                rootDirectory: configuration.imagesDirectory
            )
            let tftp = TFTPServer(configuration: tftpConfig, onEvent: onTFTPEvent)
            _ = try await tftp.start()
            startedTFTP = tftp

            // 3. Start BSDP ProxyDHCP (+ optional filtered NetBoot 1.0 BOOTP) server.
            let enabledAdvertised = images.filter(\.isEnabled).map(\.advertisedImage)
            let bsdpConfig = BSDPServerConfiguration(
                host: configuration.bindHost,
                port: configuration.bsdpPort,
                serverIP: configuration.serverIP,
                afpPort: effectiveAFPPort,
                serverName: configuration.serverName,
                sharedVolumeName: configuration.sharedVolumeName,
                shadowVolumeName: configuration.shadowVolumeName,
                images: enabledAdvertised,
                netBoot1: configuration.netBoot1
            )

            let mgr = self.imageManager
            let imageByID = Dictionary(uniqueKeysWithValues: images.map { ($0.id, $0) })
            let sharedVolName = configuration.sharedVolumeName
            let shadowVolName = configuration.shadowVolumeName
            let afpUser = configuration.afpUsername
            let afpPass = configuration.afpPassword

            let bsdp = BSDPServer(
                configuration: bsdpConfig,
                shadowProvisioner: { mac, advImage in
                    let imageSet = imageByID[advImage.id]
                    if let alloc = try? await mgr.provisionShadowImage(forClientMAC: mac, image: imageSet) {
                        return NetBootShadowReplyInfo(
                            sharedVolumeName: sharedVolName,
                            shadowVolumeName: shadowVolName,
                            shadowFileRelativePath: alloc.relativePath,
                            machineName: alloc.machineName,
                            afpUsername: afpUser,
                            afpPassword: afpPass
                        )
                    }
                    return NetBootShadowReplyInfo(
                        sharedVolumeName: sharedVolName,
                        shadowVolumeName: shadowVolName,
                        shadowFileRelativePath: "client-\(mac.compactHex)/shadow.img",
                        machineName: "NetBoot-\(mac.shortSuffix)",
                        afpUsername: afpUser,
                        afpPassword: afpPass
                    )
                },
                onEvent: onBSDPEvent
            )
            _ = try await bsdp.start()
            startedBSDP = bsdp

            self.afpServer = startedAFP
            self.afpTask = startedAFPTask
            self.tftpServer = startedTFTP
            self.bsdpServer = startedBSDP
            self.isRunning = true

            return await snapshot()
        } catch {
            // Roll back any partially started subsystems cleanly.
            await startedBSDP?.stop()
            await startedTFTP?.stop()
            if let core = startedAFP {
                await core.stop()
            }
            startedAFPTask?.cancel()
            self.boundAFPPort = nil
            throw error
        }
    }

    /// Stop BSDP, TFTP, and integrated AFP servers gracefully.
    public func stop() async {
        isRunning = false
        if let bsdp = bsdpServer {
            bsdpServer = nil
            await bsdp.stop()
        }
        if let tftp = tftpServer {
            tftpServer = nil
            await tftp.stop()
        }
        if let core = afpServer {
            afpServer = nil
            await core.stop()
        }
        afpTask?.cancel()
        afpTask = nil
        boundAFPPort = nil
    }

    /// Re-scan `imagesDirectory` and push updated image list to the live BSDP responder.
    public func reloadImages() async -> [NetBootImageSet] {
        let images = await imageManager.discoverImages()
        self.discoveredImages = images
        await bsdpServer?.updateImages(images.filter(\.isEnabled).map(\.advertisedImage))
        return images
    }

    /// Collect a unified live snapshot across TFTP, BSDP, and AFP subsystems.
    public func snapshot() async -> NetBootServerSnapshot {
        let tftpSnap = await tftpServer?.snapshot()
        let bsdpSnap = await bsdpServer?.snapshot()
        let afpSessions = await afpServer?.sessions() ?? []
        return NetBootServerSnapshot(
            isRunning: isRunning,
            serverIP: configuration.serverIP,
            images: discoveredImages,
            tftp: tftpSnap,
            bsdp: bsdpSnap,
            afpRunning: afpServer != nil && isRunning,
            afpPort: boundAFPPort,
            afpConnectedClients: afpSessions.count
        )
    }
}
#endif
