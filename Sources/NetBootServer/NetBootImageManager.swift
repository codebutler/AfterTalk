// NetBootImageManager.swift
// NetBootServer
//
// Discovers Classic Mac NetBoot `.nbi` bundles and simple boot image folders, provisions
// per-client copy-on-write / sparse read-write shadow `.img` files, and coordinates
// TFTPServer + BSDPServer + AfterTalk's AFPServerCore over TCP/DSI into one cohesive
// Classic Mac NetBoot server.
//
// Authoritative References:
// - Apple Classic Mac OS 9 `.nbi` Bundle Format (`MacOS92Default.nbi/NBImageInfo.plist`
//   from `NetBoot9.dmg`, SHA-256 `61dc1823...`): `Type = "Classic"`, `SharedImage`
//   (`"NetBoot HD.img"`), `PrivateImage` (`"Applications HD.img"`), `BootFile` (`"Mac OS ROM"`),
//   `Name`, `Index`, `Kind`, `IsInstall`, `IsDefault`, `IsEnabled`, `Architectures`, `RootPath` (OS X).
// - `.LANDisk` (`LANDisk_922.pef` from `Mac OS ROM 9.6.1`):
//   `.afp_login @ 0x10002840` (hardcoded TCP port 548, AFP2.2, UAM `"Cleartxt Passwrd"`, no guest fallback),
//   `.GetSession @ 0x10001c54` (single shared AFP session for boot + shadow images),
//   `.OpenImageFile @ 0x10001f08` & `.afp_get_filetype @ 0x1000318c` (mandatory HFS type `'dimg'` `0x64696D67`),
//   `.InitCOWShadowMap @ 0x10001ab4` (128 KiB COW bands).

public import Foundation
import Logging
#if !os(WASI)
import AFPServer
import AFPSession
import AppleTalkCore
public import ClassicMacFormats
public import Utilities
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
    /// Relative path from `imagesDirectory` (`NetBootImages` AFP share) to the shared read-only system `.img`
    /// (`NBImageInfo.plist` `SharedImage` for Classic Mac OS 9, or `RootPath` for Mac OS X).
    public var systemImageRelativePath: String
    /// Optional relative path from `imagesDirectory` to the secondary private/applications disk image
    /// (`NBImageInfo.plist` `PrivateImage`, e.g. `"MacOS92Default.nbi/Applications HD.img"`).
    /// Advertised to Classic Mac OS 9 `Mac OS ROM` in top-level DHCP option `235` (`DHCP_TAG_SSW_PRIVATE`).
    public var privateImageRelativePath: String?
    /// Optional relative path to a blank scratch/shadow template `.img` to copy-on-write clone per client.
    public var shadowTemplateRelativePath: String?
    /// The kinds of Mac that can start from it: `"ppc"` for New World PowerPC Macs, `"i386"` for Intel Macs.
    public var architectures: [String]
    /// Relative paths of booters that are for one architecture only. Other Macs get ``booterRelativePath``.
    public var bootersByArchitecture: [String: String]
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
        privateImageRelativePath: String? = nil,
        shadowTemplateRelativePath: String? = nil,
        architectures: [String] = ["ppc"],
        bootersByArchitecture: [String: String] = [:],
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
        self.privateImageRelativePath = privateImageRelativePath
        self.shadowTemplateRelativePath = shadowTemplateRelativePath
        self.architectures = architectures
        self.bootersByArchitecture = bootersByArchitecture
        self.isDefault = isDefault
        self.isEnabled = isEnabled
        self.booterSizeBytes = booterSizeBytes
        self.systemImageSizeBytes = systemImageSizeBytes
    }

    /// ``architectures`` as one text, such as `"ppc, i386"`.
    public var architecture: String { architectures.joined(separator: ", ") }

    /// Convert into the lightweight wire descriptor consumed by ``NetBootProtocolResponder``.
    public var advertisedImage: NetBootAdvertisedImage {
        NetBootAdvertisedImage(
            id: id,
            name: name,
            booterTFTPPath: booterRelativePath,
            systemImageRelativePath: systemImageRelativePath,
            privateImageRelativePath: privateImageRelativePath,
            architectures: architectures,
            bootersByArchitecture: bootersByArchitecture,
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
    /// The client's own folder (`client-<mac>`), shared over AFP to this client only.
    public let clientDirectoryURL: URL
    /// AFP user name of this client alone (`netboot-<mac>`), sent only to this MAC in DHCP tag `232`.
    public let afpUsername: String
    /// Random AFP password of this client (8 characters), sent only to this MAC in DHCP tag `233`.
    public let afpPassword: String
}

extension NetBootShadowAllocation: CustomStringConvertible {
    /// Leaves out the password, so an allocation can be logged.
    public var description: String {
        "NetBootShadowAllocation(\(clientMAC), \(relativePath), user: \(afpUsername))"
    }
}

#if !os(WASI)
private let netbootLogger = Logger(label: "com.codebutler.aftertalk.netboot")

/// Errors thrown by ``NetBootImageManager`` when provisioning per-client shadow images.
public enum NetBootImageError: Error, LocalizedError, Sendable {
    case shadowCreationFailed(String)
    /// The clients folder already holds the maximum number of shadow images.
    case tooManyClients(Int)

    public var errorDescription: String? {
        switch self {
        case .shadowCreationFailed(let path):
            return "Failed to create NetBoot client shadow image at \(path)."
        case .tooManyClients(let limit):
            return "The NetBoot clients folder already holds shadow images for \(limit) computers. Delete the folders of computers that no longer start up from this server."
        }
    }
}

// MARK: - NetBoot Image & Shadow Manager

/// Finds the NetBoot images in a folder, and gives every client its own writable copy of them.
///
/// Images are `.nbi` bundles or folders for classic Macs. A client's copies are sparse `.img` files that
/// AfterTalk's `AFPServer` shares.
public actor NetBootImageManager {
    /// Root directory containing `.nbi` bundles / booter + shared system `.img` files (exported read-only).
    public let imagesDirectory: URL
    /// Writable directory storing per-client `client-<mac>/shadow.img` files (exported read-write).
    public let clientsDirectory: URL
    /// Default sparse shadow file size in bytes when no template shadow `.img` exists (default 64 MiB).
    public let defaultShadowSizeBytes: UInt64
    /// Most client folders kept in `clientsDirectory`.
    public let maxClients: Int

    /// Shadow images being created, so repeated requests of one client share the work.
    private var provisioning: [NetBootMACAddress: Task<NetBootShadowAllocation, any Error>] = [:]
    /// Copies files one at a time, off the cooperative pool: a template can take seconds.
    private let fileQueue = DispatchQueue(label: "com.codebutler.aftertalk.netboot.shadows", qos: .userInitiated)
    /// Modification date of a shadow image that no client has written to.
    private static let unusedShadowDate = Date(timeIntervalSince1970: 946_684_800)
    /// Seconds before an unused shadow image may be deleted for another client. A Mac that is
    /// starting up writes to its shadow image long before that.
    private static let unusedShadowLifetime: TimeInterval = 600

    /// Create a NetBoot image manager.
    ///
    /// - Parameters:
    ///   - imagesDirectory: Folder containing `.nbi` bundles or Classic Mac NetBoot files.
    ///   - clientsDirectory: Writable folder for per-client shadow images (defaults to `<imagesDirectory>/NetBootClients`).
    ///   - defaultShadowSizeBytes: Sparse shadow size when creating fresh shadow files without a template (default 64 MiB).
    public init(
        imagesDirectory: URL,
        clientsDirectory: URL? = nil,
        defaultShadowSizeBytes: UInt64 = 64 * 1024 * 1024,
        maxClients: Int = 256
    ) {
        self.maxClients = max(1, maxClients)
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

        /// The index from `NBImageInfo.plist`, or 0 for an image that gets an automatic one below.
        func allocateIndex(preferred: UInt16?) -> UInt16 {
            guard let preferred, preferred > 0, usedIndices.insert(preferred).inserted else { return 0 }
            return preferred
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

        // Macs store the ID of their boot image, so an automatic index must not change when other
        // images come and go. It is derived from the folder name.
        for position in results.indices where results[position].id.index == 0 {
            var index = Self.automaticIndex(forFolder: results[position].folderName)
            while !usedIndices.insert(index).inserted {
                index = index % Self.maxAutomaticIndex + 1
            }
            results[position].id = BSDPImageID(rawValue: results[position].id.rawValue | UInt32(index))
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

    /// Indexes 1 to 4095 are for images of a single server; higher ones stand for the same image on
    /// several servers (Apple BSDP, boot image ID `index`).
    private static let maxAutomaticIndex: UInt16 = 4095

    /// Index for an image folder without one in `NBImageInfo.plist`: its name's FNV-1a hash.
    static func automaticIndex(forFolder name: String) -> UInt16 {
        let hash = name.utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }
        return UInt16(hash % UInt32(maxAutomaticIndex)) + 1
    }

    /// Canonical Classic Mac Disk Copy 6 / NetBoot `.LANDisk` FinderInfo (`'dimg'` / `'ddsk'`).
    ///
    /// Verified against `.LANDisk` (`LANDisk_922.pef` `.OpenImageFile @ 0x10001f08`,
    /// `.afp_get_filetype @ 0x1000318c`): `.LANDisk` checks `fileType == 0x64696D67` (`'dimg'`)
    /// via `FPGetForkParms(FinderInfo)` on both the shared boot `.img` and per-client shadow `.img`,
    /// closing the fork and aborting boot if the type differs.
    public static var diskImageFinderInfo: FinderInfo {
        var info = FinderInfo(isDirectory: false)
        info.fileType = FourCharCode("dimg")
        info.creator = FourCharCode("ddsk")
        return info
    }

    /// Provision (or reuse) a per-client writable shadow `.img` file under `clientsDirectory`,
    /// ensuring HFS FinderInfo type `'dimg'` (`0x64696D67`) / creator `'ddsk'` (`0x6464736B`) is set.
    ///
    /// Uses `FileManager.default.copyItem` when a shadow template exists (which leverages APFS
    /// copy-on-write cloning on macOS and reflinks on supported Linux filesystems), or creates a
    /// sparse file sized to `defaultShadowSizeBytes` so disk blocks are only consumed on write.
    ///
    /// MAC addresses in BSDP requests are not verified, so the number of client folders is
    /// limited to `maxClients`. At the limit, a folder that holds only a shadow image no client
    /// ever wrote to makes room; images with data and folders with other files are never deleted.
    public func provisionShadowImage(
        forClientMAC mac: NetBootMACAddress,
        image: NetBootImageSet?
    ) async throws -> NetBootShadowAllocation {
        if let running = provisioning[mac] {
            return try await running.value
        }
        let task = Task {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<NetBootShadowAllocation, any Error>) in
                fileQueue.async { [self] in
                    continuation.resume(with: Result { try createShadowImage(forClientMAC: mac, image: image) })
                }
            }
        }
        provisioning[mac] = task
        defer { provisioning.removeValue(forKey: mac) }
        return try await task.value
    }

    /// Make sure another client folder fits, deleting the oldest unused one if necessary.
    ///
    /// Only folders that hold nothing but the image, its AppleDouble file (`._shadow.img`,
    /// written by `ensureDiskImageFinderInfo`) and the client's login qualify, so files put there
    /// by hand are kept.
    private nonisolated func makeRoomForClient() throws {
        let fm = FileManager.default
        let folders = try fm.contentsOfDirectory(
            at: clientsDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ).filter { $0.lastPathComponent.hasPrefix("client-") }
        guard folders.count >= maxClients else { return }

        func modificationDate(_ url: URL) -> Date? {
            (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        }
        let cutoff = Date().addingTimeInterval(-Self.unusedShadowLifetime)
        let unused = folders.compactMap { folder -> (url: URL, created: Date)? in
            guard let names = try? fm.contentsOfDirectory(atPath: folder.path),
                  Set(names).isSubset(of: ["shadow.img", "._shadow.img", Self.clientLoginFileName]),
                  modificationDate(folder.appendingPathComponent("shadow.img")) == Self.unusedShadowDate,
                  let created = modificationDate(folder), created < cutoff else { return nil }
            return (folder, created)
        }
        guard let oldest = unused.min(by: { $0.created < $1.created }) else {
            throw NetBootImageError.tooManyClients(maxClients)
        }
        try fm.removeItem(at: oldest.url)
        netbootLogger.info("Deleted unused NetBoot shadow image \(oldest.url.lastPathComponent)")
    }

    /// Find or create the shadow image. Runs on `fileQueue`.
    private nonisolated func createShadowImage(
        forClientMAC mac: NetBootMACAddress,
        image: NetBootImageSet?
    ) throws -> NetBootShadowAllocation {
        let fm = FileManager.default
        let clientDirName = "client-\(mac.compactHex)"
        let clientDir = clientsDirectory.appendingPathComponent(clientDirName, isDirectory: true)
        try fm.createDirectory(at: clientsDirectory, withIntermediateDirectories: true)
        let isNewFolder = !fm.fileExists(atPath: clientDir.path)
        if isNewFolder {
            try makeRoomForClient()
        }
        try fm.createDirectory(at: clientDir, withIntermediateDirectories: true)

        let shadowFileName = "shadow.img"
        let shadowURL = clientDir.appendingPathComponent(shadowFileName, isDirectory: false)
        let relativePath = "\(clientDirName)/\(shadowFileName)"
        let machineName = "NetBoot-\(mac.shortSuffix)"

        if fm.fileExists(atPath: shadowURL.path) {
            // Ensure existing shadow images also have HFS type `'dimg'` so `.LANDisk` never aborts mount.
            Self.ensureDiskImageFinderInfo(at: shadowURL)
            let login = try Self.clientLogin(for: mac, in: clientDir)
            return NetBootShadowAllocation(
                clientMAC: mac.description,
                fileURL: shadowURL,
                relativePath: relativePath,
                machineName: machineName,
                freshlyCreated: false,
                clientDirectoryURL: clientDir,
                afpUsername: login.username,
                afpPassword: login.password
            )
        }

        // Create under another name, so that an interrupted copy is never taken for an image.
        let partialURL = clientDir.appendingPathComponent("shadow.partial", isDirectory: false)
        try? fm.removeItem(at: partialURL)
        var isComplete = false
        defer {
            // A folder that was there before may hold other files, such as a moved image.
            if !isComplete {
                try? fm.removeItem(at: isNewFolder ? clientDir : partialURL)
            }
        }

        // Prefer copy-on-write cloning a template shadow/scratch image from the .nbi bundle if provided.
        if let templateRel = image?.shadowTemplateRelativePath,
           let templateURL = TFTPPathValidator.resolveSafePath(requested: templateRel, rootDirectory: imagesDirectory),
           fm.fileExists(atPath: templateURL.path) {
            try fm.copyItem(at: templateURL, to: partialURL)
            netbootLogger.info("Cloned NetBoot shadow image for \(mac) from \(templateRel)")
        } else {
            // Create a sparse writable shadow image file (occupies minimal host blocks until written).
            guard fm.createFile(atPath: partialURL.path, contents: nil) else {
                throw NetBootImageError.shadowCreationFailed(shadowURL.path)
            }
            let handle = try FileHandle(forWritingTo: partialURL)
            defer { try? handle.close() }
            try handle.truncate(atOffset: defaultShadowSizeBytes)
            netbootLogger.info("Created \(defaultShadowSizeBytes)-byte sparse NetBoot shadow image for \(mac)")
        }

        try fm.setAttributes([.modificationDate: Self.unusedShadowDate], ofItemAtPath: partialURL.path)
        try fm.moveItem(at: partialURL, to: shadowURL)
        isComplete = true

        // Stamp HFS File Type `'dimg'` / Creator `'ddsk'` via `com.apple.FinderInfo` (macOS) or
        // AppleDouble `._shadow.img` (Linux) per `.LANDisk` `.OpenImageFile @ 0x10001f08`.
        Self.ensureDiskImageFinderInfo(at: shadowURL)
        let login = try Self.clientLogin(for: mac, in: clientDir)

        return NetBootShadowAllocation(
            clientMAC: mac.description,
            fileURL: shadowURL,
            relativePath: relativePath,
            machineName: machineName,
            freshlyCreated: true,
            clientDirectoryURL: clientDir,
            afpUsername: login.username,
            afpPassword: login.password
        )
    }

    // MARK: - Per-Client AFP Login

    /// File in a client folder holding that client's AFP password. It is owner-only (0600) and
    /// hidden from the client's AFP volume.
    public static let clientLoginFileName = ".afp-login"
    /// Characters of a generated password: letters and digits that are not easily confused.
    private static let passwordAlphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789")

    /// The AFP user name of one client. It fits the 31 bytes of DHCP tag `232`.
    public static func clientUsername(for mac: NetBootMACAddress) -> String {
        "netboot-\(mac.compactHex)"
    }

    /// The client's login, made the first time its folder is used. BSDP sends it only to this
    /// MAC (DHCP tags `232`/`233`). `Mac OS ROM` sends the password with `"Cleartxt Passwrd"`
    /// from an 8-byte buffer (docs/reverse-engineering/07-netboot-slp.md), so it has 8 random
    /// characters from the system random generator (about 46 bits).
    private static func clientLogin(
        for mac: NetBootMACAddress,
        in clientDir: URL
    ) throws -> (username: String, password: String) {
        let fm = FileManager.default
        let loginURL = clientDir.appendingPathComponent(clientLoginFileName, isDirectory: false)
        if let stored = try? String(contentsOf: loginURL, encoding: .utf8) {
            let password = stored.trimmingCharacters(in: .whitespacesAndNewlines)
            if password.count == 8, password.allSatisfy({ passwordAlphabet.contains($0) }) {
                return (clientUsername(for: mac), password)
            }
        }
        var generator = SystemRandomNumberGenerator()
        let password = String((0..<8).map { _ in passwordAlphabet.randomElement(using: &generator)! })
        // Written under another name with owner-only permissions, then moved into place.
        let partialURL = clientDir.appendingPathComponent("\(clientLoginFileName).partial", isDirectory: false)
        try? fm.removeItem(at: partialURL)
        guard fm.createFile(
            atPath: partialURL.path,
            contents: Data(password.utf8),
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw NetBootImageError.shadowCreationFailed(loginURL.path)
        }
        try? fm.removeItem(at: loginURL)
        try fm.moveItem(at: partialURL, to: loginURL)
        return (clientUsername(for: mac), password)
    }

    /// Ensure the file at `url` carries HFS File Type `'dimg'` (`0x64696D67`) in its persisted FinderInfo.
    private static func ensureDiskImageFinderInfo(at url: URL) {
        let existing = MetadataPreserver.getFinderInfo(at: url.path)
        if existing?.fileType == FourCharCode("dimg") {
            return
        }
        var updated = existing ?? diskImageFinderInfo
        updated.isDirectory = false
        updated.fileType = FourCharCode("dimg")
        if updated.creator.value == 0 {
            updated.creator = FourCharCode("ddsk")
        }
        MetadataPreserver.setFinderInfo(updated, at: url.path)
    }

    // MARK: - Directory & NBImageInfo.plist Inspection

    /// Inspect a single `.nbi` or plain NetBoot folder using `PropertyListSerialization` (no regexes).
    private func inspectImageDirectory(
        _ directory: URL,
        relativePrefix: String,
        allocateIndex: (UInt16?) -> UInt16
    ) -> NetBootImageSet? {
        let plistURL = directory.appendingPathComponent("NBImageInfo.plist")

        var plistDict: [String: Any]? = nil
        if FileManager.default.fileExists(atPath: plistURL.path),
           let data = try? Data(contentsOf: plistURL),
           let parsed = try? unsafe PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
            plistDict = parsed
        }

        guard let booterRel = findBooter(in: directory, plist: plistDict),
              let disks = findDiskImages(in: directory, plist: plistDict) else {
            return nil
        }

        // Extract Apple NBImageInfo.plist metadata fields with sensible Classic Mac OS 9 defaults.
        let defaultDisplayName = directory.deletingPathExtension().lastPathComponent
        let name = (plistDict?["Name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? defaultDisplayName
        let plistIndex = (plistDict?["Index"] as? NSNumber).map { UInt16(clamping: $0.intValue) }
        let index = allocateIndex(plistIndex)
        // Official Classic Mac OS 9 `.nbi` bundles set `Type = "Classic"` and omit `Kind` or set it to 0.
        let kind = (plistDict?["Kind"] as? NSNumber).flatMap { BSDPImageKind(rawValue: $0.uint8Value) } ?? .macOS9
        let isInstall = (plistDict?["IsInstall"] as? Bool) ?? false
        let isDefault = (plistDict?["IsDefault"] as? Bool) ?? false
        let isEnabled = (plistDict?["IsEnabled"] as? Bool) ?? true
        let (architectures, booters) = findBootersByArchitecture(in: directory, plist: plistDict)

        func prefixed(_ rel: String) -> String {
            relativePrefix.isEmpty ? rel : "\(relativePrefix)/\(rel)"
        }

        return NetBootImageSet(
            id: BSDPImageID(index: index, kind: kind, isInstall: isInstall),
            name: name,
            folderName: relativePrefix.isEmpty ? directory.lastPathComponent : relativePrefix,
            booterRelativePath: prefixed(booterRel),
            systemImageRelativePath: prefixed(disks.system),
            privateImageRelativePath: disks.privateImage.map(prefixed),
            shadowTemplateRelativePath: disks.shadowTemplate.map(prefixed),
            architectures: architectures,
            bootersByArchitecture: booters.mapValues(prefixed),
            isDefault: isDefault,
            isEnabled: isEnabled,
            booterSizeBytes: fileSize(at: directory.appendingPathComponent(booterRel)),
            systemImageSizeBytes: fileSize(at: directory.appendingPathComponent(disks.system))
        )
    }

    /// The booter file: `BootFile` from NBImageInfo.plist, or the `Mac OS ROM` of Classic Mac OS.
    private func findBooter(in directory: URL, plist: [String: Any]?) -> String? {
        var candidates: [String] = []
        if let bootFile = plist?["BootFile"] as? String, !bootFile.isEmpty {
            candidates += [bootFile, "ppc/\(bootFile)", "i386/\(bootFile)"]
        }
        candidates += ["Mac OS ROM", "ppc/Mac OS ROM", "ppc/booter", "booter", "i386/booter"]
        return candidates.first { isFile(directory.appendingPathComponent($0)) }
    }

    /// The booter for each kind of Mac. Mac OS X images for both kinds list both, with a booter for
    /// each in `ppc` and `i386`.
    private func findBootersByArchitecture(
        in directory: URL,
        plist: [String: Any]?
    ) -> (architectures: [String], booters: [String: String]) {
        let listed = (plist?["Architectures"] as? [String] ?? []).filter { !$0.isEmpty }
        let architectures = listed.isEmpty ? ["ppc"] : listed
        let names = [plist?["BootFile"] as? String, "booter"].compactMap { $0 }.filter { !$0.isEmpty }
        var booters: [String: String] = [:]
        for architecture in architectures {
            booters[architecture.lowercased()] = names.map { "\(architecture)/\($0)" }
                .first { isFile(directory.appendingPathComponent($0)) }
        }
        return (architectures, booters)
    }

    /// The disk images of one NetBoot folder, by file name.
    private struct DiskImages {
        var system: String
        var privateImage: String?
        var shadowTemplate: String?
    }

    /// Finds the shared system disk, and the private disk and shadow template if there are any.
    ///
    /// Verified against Apple's `MacOS92Default.nbi/NBImageInfo.plist` (`NetBoot9.dmg`,
    /// SHA-256 `61dc1823...`): Mac OS 9 bundles name a `SharedImage` ("NetBoot HD.img"), a
    /// `PrivateImage` ("Applications HD.img") and `Type = "Classic"`, but no `RootPath`, which only
    /// Mac OS X has. So `SharedImage` comes first, then `RootPath`, then a guess from the file names.
    private func findDiskImages(in directory: URL, plist: [String: Any]?) -> DiskImages? {
        func named(_ key: String) -> String? {
            guard let name = plist?[key] as? String, !name.isEmpty,
                  FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) else {
                return nil
            }
            return name
        }
        let system = named("SharedImage") ?? named("RootPath")
        var privateImage = named("PrivateImage")
        var shadowTemplate: String?
        var likelySystem: String?
        var otherDisk: String?

        for fileName in diskImageNames(in: directory) where fileName != system && fileName != privateImage {
            let lowerName = fileName.lowercased()
            if lowerName.contains("shadow") || lowerName.contains("scratch") {
                shadowTemplate = shadowTemplate ?? fileName
            } else if lowerName.contains("applications") || lowerName.contains("private") {
                // Never take "Applications HD.img" for the system disk because it sorts first.
                privateImage = privateImage ?? fileName
            } else if likelySystem == nil && (lowerName.contains("netboot") || lowerName.contains("system")) {
                likelySystem = fileName
            } else {
                otherDisk = otherDisk ?? fileName
            }
        }
        guard let system = system ?? likelySystem ?? otherDisk else { return nil }
        return DiskImages(system: system, privateImage: privateImage, shadowTemplate: shadowTemplate)
    }

    /// Names of the disk image files directly in `directory`, sorted as the Finder does.
    private func diskImageNames(in directory: URL) -> [String] {
        let imageExtensions: Set = ["img", "dmg", "dsk", "sparseimage"]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return files
            .filter { file in
                let isFolder = (try? file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                return !isFolder && imageExtensions.contains(file.pathExtension.lowercased())
            }
            .map(\.lastPathComponent)
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Whether there is a file, not a folder, at `url`.
    private func isFile(_ url: URL) -> Bool {
        var isFolder: ObjCBool = false
        return unsafe FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) && !isFolder.boolValue
    }

    private func fileSize(at url: URL) -> UInt64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.uint64Value ?? 0
    }
}

#endif
