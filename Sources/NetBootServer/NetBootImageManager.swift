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
public import AppleTalkCore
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

/// Thread-safe box capturing an early bind/startup error thrown by `AFPServerCore.start()`.
private final class AFPStartupErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storedError: (any Error)?

    func record(_ error: any Error) {
        lock.lock()
        storedError = error
        lock.unlock()
    }

    var error: (any Error)? {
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
        let fm = FileManager.default
        let plistURL = directory.appendingPathComponent("NBImageInfo.plist")

        var plistDict: [String: Any]? = nil
        if fm.fileExists(atPath: plistURL.path),
           let data = try? Data(contentsOf: plistURL),
           let parsed = try? unsafe PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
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
            if unsafe fm.fileExists(atPath: full.path, isDirectory: &isDir), !isDir.boolValue {
                foundBooterRel = rel
                booterSize = fileSize(at: full)
                break
            }
        }
        guard let booterRel = foundBooterRel else {
            return nil
        }

        // Resolve shared system disk image & optional private image from `NBImageInfo.plist`.
        // Verified against official Apple `MacOS92Default.nbi/NBImageInfo.plist` (`NetBoot9.dmg`,
        // SHA-256 `61dc1823...`): Classic Mac OS 9 bundles specify `SharedImage` ("NetBoot HD.img"),
        // `PrivateImage` ("Applications HD.img"), and `Type = "Classic"` with NO `RootPath` key!
        // `RootPath` is Mac OS X only. Check `SharedImage` first, then `RootPath`, before any fallback.
        var foundSystemRel: String?
        var systemSize: UInt64 = 0
        var foundPrivateRel: String?

        if let sharedImage = plistDict?["SharedImage"] as? String, !sharedImage.isEmpty {
            let full = directory.appendingPathComponent(sharedImage)
            if fm.fileExists(atPath: full.path) {
                foundSystemRel = sharedImage
                systemSize = fileSize(at: full)
            }
        }
        if foundSystemRel == nil,
           let rootPath = plistDict?["RootPath"] as? String, !rootPath.isEmpty {
            let full = directory.appendingPathComponent(rootPath)
            if fm.fileExists(atPath: full.path) {
                foundSystemRel = rootPath
                systemSize = fileSize(at: full)
            }
        }
        if let privateImage = plistDict?["PrivateImage"] as? String, !privateImage.isEmpty {
            let full = directory.appendingPathComponent(privateImage)
            if fm.fileExists(atPath: full.path) {
                foundPrivateRel = privateImage
            }
        }

        let files = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        let imageExtensions = Set(["img", "dmg", "dsk", "sparseimage"])

        var shadowTemplateRel: String?
        var preferredBootCandidate: (rel: String, size: UInt64)?
        var genericBootCandidate: (rel: String, size: UInt64)?

        for fileURL in files.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
            let isDir = (try? fileURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard !isDir else { continue }
            let ext = fileURL.pathExtension.lowercased()
            guard imageExtensions.contains(ext) else { continue }
            let fileName = fileURL.lastPathComponent
            let lowerName = fileName.lowercased()

            // Skip files already explicitly assigned by NBImageInfo.plist.
            if fileName == foundSystemRel || fileName == foundPrivateRel {
                continue
            }

            // Treat files explicitly named shadow/scratch as per-client shadow templates.
            if lowerName.contains("shadow") || lowerName.contains("scratch") {
                if shadowTemplateRel == nil {
                    shadowTemplateRel = fileName
                }
            } else if lowerName.contains("applications") || lowerName.contains("private") {
                // Never let alphabetical fallback pick "Applications HD.img" over "NetBoot HD.img"!
                if foundPrivateRel == nil {
                    foundPrivateRel = fileName
                }
            } else if foundSystemRel == nil {
                let sz = fileSize(at: fileURL)
                if preferredBootCandidate == nil && (lowerName.contains("netboot") || lowerName.contains("system")) {
                    preferredBootCandidate = (fileName, sz)
                } else if genericBootCandidate == nil {
                    genericBootCandidate = (fileName, sz)
                }
            }
        }

        if foundSystemRel == nil {
            if let preferred = preferredBootCandidate {
                foundSystemRel = preferred.rel
                systemSize = preferred.size
            } else if let generic = genericBootCandidate {
                foundSystemRel = generic.rel
                systemSize = generic.size
            }
        }

        guard let systemRel = foundSystemRel else {
            return nil
        }

        // Extract Apple NBImageInfo.plist metadata fields with sensible Classic Mac OS 9 defaults.
        // Official Classic Mac OS 9 `.nbi` bundles set `Type = "Classic"` (and omit `Kind` or set `Kind = 0`).
        let defaultDisplayName = directory.deletingPathExtension().lastPathComponent
        let name = (plistDict?["Name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? defaultDisplayName
        let plistIndex = (plistDict?["Index"] as? NSNumber).map { UInt16(clamping: $0.intValue) }
        let index = allocateIndex(plistIndex)
        let imageType = (plistDict?["Type"] as? String)?.lowercased()
        let kind: BSDPImageKind
        if let kindNum = plistDict?["Kind"] as? NSNumber,
           let parsedKind = BSDPImageKind(rawValue: kindNum.uint8Value) {
            kind = parsedKind
        } else if imageType == "classic" {
            kind = .macOS9
        } else {
            kind = .macOS9
        }
        let isInstall = (plistDict?["IsInstall"] as? Bool) ?? false
        let isDefault = (plistDict?["IsDefault"] as? Bool) ?? false
        let isEnabled = (plistDict?["IsEnabled"] as? Bool) ?? true
        // Mac OS X images for both kinds of Mac list both, with a booter for each in `ppc` and `i386`.
        let listed = (plistDict?["Architectures"] as? [String] ?? []).filter { !$0.isEmpty }
        let architectures = listed.isEmpty ? ["ppc"] : listed
        var booters: [String: String] = [:]
        for architecture in architectures {
            let names = [plistDict?["BootFile"] as? String, "booter"].compactMap { $0 }.filter { !$0.isEmpty }
            booters[architecture.lowercased()] = names.map { "\(architecture)/\($0)" }.first { rel in
                var isFolder: ObjCBool = false
                return unsafe fm.fileExists(atPath: directory.appendingPathComponent(rel).path, isDirectory: &isFolder)
                    && !isFolder.boolValue
            }
        }

        func prefixed(_ rel: String) -> String {
            relativePrefix.isEmpty ? rel : "\(relativePrefix)/\(rel)"
        }

        return NetBootImageSet(
            id: BSDPImageID(index: index, kind: kind, isInstall: isInstall),
            name: name,
            folderName: relativePrefix.isEmpty ? directory.lastPathComponent : relativePrefix,
            booterRelativePath: prefixed(booterRel),
            systemImageRelativePath: prefixed(systemRel),
            privateImageRelativePath: foundPrivateRel.map(prefixed),
            shadowTemplateRelativePath: shadowTemplateRel.map(prefixed),
            architectures: architectures,
            bootersByArchitecture: booters.mapValues(prefixed),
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

/// Validation errors thrown when constructing ``NetBootServerConfiguration`` or ``NetBoot1Config``,
/// or when starting ``NetBootServerCoordinator`` with missing required credentials.
public enum NetBootConfigError: Error, LocalizedError, Equatable, Sendable {
    case missingImagesDirectory
    case invalidIPv4(field: String, value: String)
    case invalidNetBoot1Range(String)
    case invalidNetBoot1Reservation(String)
    /// Apple II NetBoot AFP has `afpAllowGuest == false` with no explicit non-default credentials.
    case apple2AFPCredentialsRequired
    /// Apple II NetBoot AFP username contains characters that cannot be encoded in MacRoman for AFP 1.1/2.0.
    case invalidApple2AFPUsername(String)
    /// The user name or password for Mac OS 9 contains characters that Mac Roman does not have.
    case afpLoginNotMacRoman
    /// An entry of the list of computers that may start up is not a MAC address.
    case invalidClientMAC(String)

    public var errorDescription: String? {
        switch self {
        case .missingImagesDirectory:
            return "NetBoot images directory path cannot be empty."
        case .invalidIPv4(let field, let value):
            return "Invalid IPv4 address '\(value)' for NetBoot \(field)."
        case .invalidNetBoot1Range(let raw):
            return "Invalid NetBoot 1.0 IP range '\(raw)'. Expected '<startIP>-<endIP>'."
        case .invalidNetBoot1Reservation(let raw):
            return "Invalid NetBoot 1.0 reservation '\(raw)'. Expected 'AA:BB:CC:DD:EE:FF=IP'."
        case .apple2AFPCredentialsRequired:
            return "Apple II NetBoot AFP requires a custom non-default username and password when guest access is disabled (or enable Allow Guest)."
        case .invalidApple2AFPUsername(let name):
            return "Apple II NetBoot AFP username '\(name)' contains characters not representable in MacRoman (required by AFP 1.1/2.0)."
        case .afpLoginNotMacRoman:
            return "The NetBoot user name and password can only contain characters that Classic Mac OS has (Mac Roman)."
        case .invalidClientMAC(let raw):
            return "Invalid NetBoot client MAC address '\(raw)'. Expected 'AA:BB:CC:DD:EE:FF'."
        }
    }
}

/// Summary of a per-client NetBoot writable shadow image file in `NetBootClients`.
public struct NetBootClientShadowInfo: Sendable, Equatable, Codable {
    public let clientDirectory: String
    public let fileName: String
    public let relativePath: String
    public let sizeBytes: UInt64
    public let modifiedAt: Date?

    public init(
        clientDirectory: String,
        fileName: String,
        relativePath: String,
        sizeBytes: UInt64,
        modifiedAt: Date?
    ) {
        self.clientDirectory = clientDirectory
        self.fileName = fileName
        self.relativePath = relativePath
        self.sizeBytes = sizeBytes
        self.modifiedAt = modifiedAt
    }

    /// Scan `clientsDirectory` for per-client writable shadow `.img`/`.dmg` files.
    public static func scan(clientsDirectory: URL) -> [NetBootClientShadowInfo] {
        let fm = FileManager.default
        guard let clientDirs = try? fm.contentsOfDirectory(
            at: clientsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var results: [NetBootClientShadowInfo] = []
        for entry in clientDirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir {
                guard let files = try? fm.contentsOfDirectory(
                    at: entry,
                    includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                    options: [.skipsHiddenFiles]
                ) else { continue }
                for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    let vals = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                    results.append(NetBootClientShadowInfo(
                        clientDirectory: entry.lastPathComponent,
                        fileName: file.lastPathComponent,
                        relativePath: "\(entry.lastPathComponent)/\(file.lastPathComponent)",
                        sizeBytes: UInt64(vals?.fileSize ?? 0),
                        modifiedAt: vals?.contentModificationDate
                    ))
                }
            } else {
                let vals = try? entry.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                results.append(NetBootClientShadowInfo(
                    clientDirectory: "",
                    fileName: entry.lastPathComponent,
                    relativePath: entry.lastPathComponent,
                    sizeBytes: UInt64(vals?.fileSize ?? 0),
                    modifiedAt: vals?.contentModificationDate
                ))
            }
        }
        return results
    }
}

/// Unified configuration for running a complete Classic Mac & Apple II NetBoot server:
/// - New World PowerPC Macs: TFTP bootloader + BSDP ProxyDHCP / optional NetBoot 1.0 BOOTP + AFP-over-TCP
/// - Apple IIgs & Apple IIe: `a2boot` AppleTalk NBP/ATP boot-block responder + paired AFP 1.1/2.0 ProDOS server.
public struct NetBootServerConfiguration: Sendable, Equatable {
    /// Whether to run New World PowerPC NetBoot (TFTP + BSDP ProxyDHCP + optional NetBoot 1.0 BOOTP + AFP-over-TCP).
    /// Defaults to `true`; set to `false` for standalone Apple IIgs/IIe `a2boot` mode without binding UDP 67/69.
    public var enablePowerPCNetBoot: Bool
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
    /// Whether to start an integrated TCP/DSI `AFPServerCore` exporting `NetBootImages` and one
    /// volume per client (`<shadowVolumeName>-<mac>`), each opened only with that client's own login.
    public var startAFPServer: Bool
    /// TCP/DSI port for the integrated `AFPServerCore` (default `548`).
    /// Note: Classic Mac OS 9 `.LANDisk` (`LANDisk_922.pef` `.afp_login @ 0x10002840`) hardcodes
    /// TCP port `548` (`0x0224`) and ignores non-548 ports on real Classic Mac hardware.
    public var afpPort: UInt16
    /// Server name advertised via AFP and BOOTP `sname`.
    public var serverName: String
    /// Shared read-only AFP volume name (default `"NetBootImages"`).
    public var sharedVolumeName: String
    /// Writable shadow AFP volume name (default `"NetBootClients"`). With the integrated AFP
    /// server, each client gets its own volume named `<first 14 characters>-<mac>` (27 bytes at most).
    public var shadowVolumeName: String
    /// AFP username for `"Cleartxt Passwrd"` login (emitted in DHCP tag `232`, default `"netboot"`)
    /// when the shadow images are on another AFP server (`startAFPServer == false`). The integrated
    /// AFP server never registers it: every client gets its own random login instead.
    ///
    /// Verified against `Mac OS ROM 9.6.1` (`0x1064DB`) and `.LANDisk` (`.afp_login @ 0x10002840`):
    /// Classic Mac OS 9 NetBoot unconditionally uses `"Cleartxt Passwrd"` with NO guest fallback.
    /// Empty values fall back to ``BOOTPConstants/defaultNetBootAFPUsername``.
    public var afpUsername: String
    /// AFP password (`<= 8` Mac Roman characters) paired with `afpUsername` (emitted in DHCP tag `233`, default `"netboot"`).
    public var afpPassword: String
    /// Optional Classic NetBoot 1.0 BOOTP configuration (disabled by default for LAN safety).
    public var netBoot1: NetBoot1Config
    /// The computers that may start up, by MAC address; empty lets any computer start up.
    /// BSDP cannot prove a MAC address, so a device that copies an allowed Mac's address still
    /// gets that one Mac's shadow image and login, but never another client's.
    public var allowedClientMACs: Set<NetBootMACAddress>
    /// Default sparse shadow image size in bytes (default 64 MiB).
    public var defaultShadowSizeBytes: UInt64
    /// Optional Apple IIgs / Apple IIe `a2boot` AppleTalk diskless boot configuration.
    public var apple2: A2BootConfiguration
    /// Whether top-level `afpPassword` was explicitly supplied (vs omitted and filled with PowerPC's
    /// built-in fallback default). Keeps omitted PowerPC passwords distinct from explicitly empty
    /// PowerPC passwords (`""`) while preventing omitted passwords from authenticating Apple II.
    private var hasExplicitTopLevelAFPPassword: Bool

    /// Resolved AFP username guaranteed non-empty for Classic Mac OS 9 `"Cleartxt Passwrd"` login.
    public var effectiveAFPUsername: String {
        afpUsername.isEmpty ? BOOTPConstants.defaultNetBootAFPUsername : afpUsername
    }

    /// Resolved AFP password (clamped to 8 ASCII bytes for `Mac OS ROM` `auStack_60` & AFP 2.2 Cleartext).
    ///
    /// Used exclusively by PowerPC BSDP NetBoot, where `Mac OS ROM` / `.LANDisk` hardcodes
    /// `"Cleartxt Passwrd"` with no guest fallback. Preserves an explicitly configured empty
    /// password (`""`) when a custom `afpUsername` is set.
    public var effectiveAFPPassword: String {
        let raw = afpUsername.isEmpty ? BOOTPConstants.defaultNetBootAFPPassword : afpPassword
        return String(raw.prefix(8))
    }

    /// Non-MacRoman Apple II AFP username if one was supplied, so startup and CLI validation
    /// can report a specific MacRoman encoding error instead of registering an unusable account.
    public var invalidApple2AFPUsername: String? {
        let a2User = (apple2.afpUsername ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let a2Pass = apple2.afpPassword ?? ""
        if !a2User.isEmpty || !a2Pass.isEmpty {
            if !a2User.isEmpty && !Defaults.isValidApple2AFPUsername(a2User) {
                return a2User
            }
            return nil
        }
        guard hasExplicitTopLevelAFPPassword else { return nil }
        let topUser = afpUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        if !topUser.isEmpty && !Defaults.isValidApple2AFPUsername(topUser) {
            return topUser
        }
        return nil
    }

    /// Resolved explicit, non-default AFP credentials for the paired Apple II startup volume,
    /// or `nil` when no complete custom credentials were supplied.
    ///
    /// Resolution rules:
    /// 1. If either `apple2.afpUsername` or `apple2.afpPassword` is non-empty, validate that
    ///    pair exclusively — partial Apple II credentials never fall through to top-level fields.
    /// 2. Otherwise, accept top-level `afpUsername` / `afpPassword` only when `afpPassword` was
    ///    explicitly supplied, both username and password are non-empty, username is valid MacRoman,
    ///    and the pair differs from the built-in PowerPC BSDP fallback (`netboot` / `netboot`) after
    ///    AFP case-folding and 8-byte truncation.
    /// 3. Passwords are clamped to 8 ASCII/MacRoman characters per AFP 1.1/2.0 `"Randnum Exchange"`
    ///    and `"Cleartxt Passwrd"` wire limits (*Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-112–13-113).
    public var resolvedApple2AFPCredentials: (username: String, password: String)? {
        let a2User = (apple2.afpUsername ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let a2Pass = apple2.afpPassword ?? ""
        if !a2User.isEmpty || !a2Pass.isEmpty {
            guard Defaults.isValidApple2AFPUsername(a2User),
                  Defaults.hasNonEmptyAFPPassword(a2Pass),
                  !Defaults.isBuiltInDefaultAFPCredentials(username: a2User, password: a2Pass) else {
                return nil
            }
            return (a2User, String(a2Pass.prefix(8)))
        }

        guard hasExplicitTopLevelAFPPassword else { return nil }
        let topUser = afpUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        let topPass = afpPassword
        guard Defaults.isValidApple2AFPUsername(topUser),
              Defaults.hasNonEmptyAFPPassword(topPass),
              !Defaults.isBuiltInDefaultAFPCredentials(username: topUser, password: topPass) else {
            return nil
        }
        return (topUser, String(topPass.prefix(8)))
    }

    /// Validate Apple II AFP credential requirements for startup (shared by CLI and coordinator).
    public func validateApple2AFPCredentials() throws {
        guard apple2.isEnabled, apple2.enableAppleTalkAFP else { return }
        if let badUser = invalidApple2AFPUsername {
            throw NetBootConfigError.invalidApple2AFPUsername(badUser)
        }
        if !apple2.afpAllowGuest && !hasExplicitAFPCredentials {
            throw NetBootConfigError.apple2AFPCredentialsRequired
        }
    }

    /// Resolved PowerPC and Apple II AFP credential inputs derived from CLI flags, stdin, and environment.
    public struct ResolvedCLICredentials: Sendable, Equatable {
        public let ppcUsername: String?
        public let ppcPassword: String?
        public let apple2Username: String?
        public let apple2Password: String?

        public init(
            ppcUsername: String?,
            ppcPassword: String?,
            apple2Username: String?,
            apple2Password: String?
        ) {
            self.ppcUsername = ppcUsername
            self.ppcPassword = ppcPassword
            self.apple2Username = apple2Username
            self.apple2Password = apple2Password
        }
    }

    /// Resolve PowerPC and Apple II AFP credentials from CLI options, stdin, and environment variables
    /// without leaking Apple II passwords into PowerPC BSDP replies or collapsing explicit empty
    /// PowerPC passwords (`AFTERTALK_PASSWORD=""`) into the built-in default.
    public static func resolveCLICredentials(
        wantsPowerPC: Bool,
        enableApple2: Bool,
        afpUser: String?,
        afpPasswordStdin: Bool,
        a2AfpUser: String?,
        a2AfpPasswordStdin: Bool,
        stdinPassword: String?,
        environment: [String: String]
    ) -> ResolvedCLICredentials {
        let trimmedSharedUser = afpUser?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitSharedUser = (trimmedSharedUser?.isEmpty == false) ? trimmedSharedUser : nil
        let trimmedA2User = a2AfpUser?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitA2User = (trimmedA2User?.isEmpty == false) ? trimmedA2User : nil

        // Preserve distinction between unset env var (nil -> PowerPC default) and explicitly empty
        // AFTERTALK_PASSWORD="" ("" -> PowerPC empty password when custom --afp-user is set).
        let envTopPassword = environment["AFTERTALK_PASSWORD"]
        let nonEmptyEnvTopPassword = (envTopPassword?.isEmpty == false) ? envTopPassword : nil
        let envA2Password = environment["AFTERTALK_APPLE2_PASSWORD"]
        let nonEmptyEnvA2Password = (envA2Password?.isEmpty == false) ? envA2Password : nil

        // 1. PowerPC credentials — NEVER receive --a2-afp-password-stdin or AFTERTALK_APPLE2_PASSWORD.
        let ppcUser = explicitSharedUser
        let ppcPassword: String?
        if a2AfpPasswordStdin {
            ppcPassword = envTopPassword
        } else if afpPasswordStdin {
            ppcPassword = wantsPowerPC ? stdinPassword : nil
        } else {
            ppcPassword = envTopPassword
        }

        // 2. Apple II credentials
        guard enableApple2 else {
            return ResolvedCLICredentials(
                ppcUsername: ppcUser,
                ppcPassword: ppcPassword,
                apple2Username: nil,
                apple2Password: nil
            )
        }

        let resolvedA2User: String?
        let resolvedA2Password: String?

        if a2AfpPasswordStdin {
            resolvedA2User = explicitA2User ?? explicitSharedUser
            resolvedA2Password = stdinPassword
        } else if let a2User = explicitA2User {
            resolvedA2User = a2User
            if afpPasswordStdin {
                resolvedA2Password = wantsPowerPC ? nonEmptyEnvA2Password : stdinPassword
            } else {
                resolvedA2Password = nonEmptyEnvA2Password ?? (wantsPowerPC ? nil : nonEmptyEnvTopPassword)
            }
        } else if let a2EnvPass = nonEmptyEnvA2Password {
            // Pair AFTERTALK_APPLE2_PASSWORD with explicitly configured --afp-user while keeping
            // AFTERTALK_APPLE2_PASSWORD out of PowerPC's configuration.
            resolvedA2User = explicitSharedUser
            resolvedA2Password = a2EnvPass
        } else if !wantsPowerPC, afpPasswordStdin {
            resolvedA2User = explicitSharedUser
            resolvedA2Password = stdinPassword
        } else {
            resolvedA2User = nil
            resolvedA2Password = nil
        }

        return ResolvedCLICredentials(
            ppcUsername: ppcUser,
            ppcPassword: ppcPassword,
            apple2Username: resolvedA2User,
            apple2Password: resolvedA2Password
        )
    }

    /// Whether explicit, non-default AFP credentials were provided for Apple II NetBoot.
    ///
    /// Returns `false` when only the built-in PowerPC BSDP defaults (`netboot` / `netboot`)
    /// or incomplete/blank credentials are present.
    public var hasExplicitAFPCredentials: Bool {
        resolvedApple2AFPCredentials != nil
    }

    /// Canonical single-source-of-truth defaults shared across `AfterTalkCLI`, `AfterTalkGUI`, and `AfterTalkMCP`.
    public typealias Defaults = NetBootServerDefaults

    /// Build a validated ``NetBootServerConfiguration`` from normalized frontend options
    /// (including optional Classic NetBoot 1.0 BOOTP and Apple IIgs / IIe `a2boot` options).
    public static func build(
        enablePowerPCNetBoot: Bool = true,
        imagesDirectoryPath: String,
        clientsDirectoryPath: String? = nil,
        serverIP: String? = nil,
        bindHost: String? = nil,
        tftpPort: UInt16 = Defaults.tftpPort,
        bsdpPort: UInt16 = Defaults.bsdpPort,
        startAFPServer: Bool = Defaults.startAFPServer,
        afpPort: UInt16 = Defaults.afpPort,
        serverName: String? = nil,
        sharedVolumeName: String? = nil,
        shadowVolumeName: String? = nil,
        afpUsername: String? = nil,
        afpPassword: String? = nil,
        allowedClientMACs: [String] = [],
        defaultShadowSizeBytes: UInt64 = Defaults.defaultShadowSizeBytes,
        enableNetBoot1: Bool = false,
        netBoot1IPRange: String? = nil,
        netBoot1Reservations: [String] = [],
        netBoot1SubnetMask: String? = nil,
        netBoot1Router: String? = nil,
        netBoot1DNS: String? = nil,
        netBoot1LeaseSeconds: UInt32 = Defaults.netBoot1LeaseSeconds,
        enableApple2: Bool = false,
        apple2BootDirectoryPath: String? = nil,
        apple2ServerName: String? = nil,
        apple2Zone: String? = nil,
        apple2Socket: UInt8? = nil,
        apple2ProDOS16BootBlocksPath: String? = nil,
        apple2IIeBootBlocksPath: String? = nil,
        apple2ProDOS16ImagePath: String? = nil,
        apple2EnableAFP: Bool = true,
        apple2AFPVolumeDirectoryPath: String? = nil,
        apple2AFPVolumeName: String? = nil,
        apple2AFPAllowGuest: Bool = true,
        apple2AFPUsername: String? = nil,
        apple2AFPPassword: String? = nil
    ) throws -> NetBootServerConfiguration {
        let expandedImages = Self.expandTilde(imagesDirectoryPath.trimmingCharacters(in: .whitespacesAndNewlines))
        let expandedA2Boot = apple2BootDirectoryPath.map {
            Self.expandTilde($0.trimmingCharacters(in: .whitespacesAndNewlines))
        } ?? ""
        if enablePowerPCNetBoot && expandedImages.isEmpty {
            throw NetBootConfigError.missingImagesDirectory
        }
        let fallbackDir = expandedImages.isEmpty ? expandedA2Boot : expandedImages
        guard !fallbackDir.isEmpty else {
            throw NetBootConfigError.missingImagesDirectory
        }
        let imagesURL = URL(fileURLWithPath: fallbackDir, isDirectory: true)

        let clientsURL: URL?
        if let rawClients = clientsDirectoryPath?.trimmingCharacters(in: .whitespacesAndNewlines), !rawClients.isEmpty {
            clientsURL = URL(fileURLWithPath: Self.expandTilde(rawClients), isDirectory: true)
        } else {
            clientsURL = nil
        }

        var allowedMACs = Set<NetBootMACAddress>()
        for raw in allowedClientMACs {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            guard let mac = NetBootMACAddress(string: trimmed) else {
                throw NetBootConfigError.invalidClientMAC(trimmed)
            }
            allowedMACs.insert(mac)
        }

        let resolvedServerIP: NetBootIPv4
        if let rawIP = serverIP?.trimmingCharacters(in: .whitespacesAndNewlines), !rawIP.isEmpty {
            guard let parsed = NetBootIPv4(string: rawIP) else {
                throw NetBootConfigError.invalidIPv4(field: "server_ip", value: rawIP)
            }
            resolvedServerIP = parsed
        } else {
            resolvedServerIP = NetBootServerCoordinator.detectDefaultServerIP()
        }

        let nb1 = try Self.buildNetBoot1Config(
            isEnabled: enableNetBoot1,
            ipRangeSpec: netBoot1IPRange,
            reservationSpecs: netBoot1Reservations,
            subnetMask: netBoot1SubnetMask,
            router: netBoot1Router,
            dnsServer: netBoot1DNS,
            leaseTimeSeconds: netBoot1LeaseSeconds
        )

        let trimmedBind = (bindHost ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = (serverName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveServerName = trimmedName.isEmpty ? Defaults.serverName : trimmedName
        let trimmedShared = (sharedVolumeName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedShadow = (shadowVolumeName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = (afpUsername ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        if enablePowerPCNetBoot, !trimmedUser.isEmpty,
           MacRomanCodec.encode(trimmedUser) == nil || MacRomanCodec.encode(afpPassword ?? "") == nil {
            throw NetBootConfigError.afpLoginNotMacRoman
        }

        let a2BootURL: URL? = expandedA2Boot.isEmpty
            ? imagesURL
            : URL(fileURLWithPath: expandedA2Boot, isDirectory: true)
        let a2VolURL: URL? = {
            guard let raw = apple2AFPVolumeDirectoryPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { return nil }
            return URL(fileURLWithPath: Self.expandTilde(raw), isDirectory: true)
        }()
        let a2NameTrimmed = (apple2ServerName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let a2ZoneTrimmed = (apple2Zone ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let a2VolNameTrimmed = (apple2AFPVolumeName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        func optionalFileURL(_ raw: String?) -> URL? {
            guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
            return URL(fileURLWithPath: Self.expandTilde(s), isDirectory: false)
        }

        let a2UserTrimmed = (apple2AFPUsername ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let a2PasswordRaw = apple2AFPPassword ?? ""

        let apple2Config = A2BootConfiguration(
            isEnabled: enableApple2,
            bootDirectory: a2BootURL,
            serverName: a2NameTrimmed.isEmpty ? effectiveServerName : a2NameTrimmed,
            zone: a2ZoneTrimmed.isEmpty ? "*" : a2ZoneTrimmed,
            socket: apple2Socket,
            proDOS16BootBlocksPath: optionalFileURL(apple2ProDOS16BootBlocksPath),
            appleIIeBootBlocksPath: optionalFileURL(apple2IIeBootBlocksPath),
            proDOS16ImagePath: optionalFileURL(apple2ProDOS16ImagePath),
            enableAppleTalkAFP: apple2EnableAFP,
            afpVolumeDirectory: a2VolURL,
            afpVolumeName: a2VolNameTrimmed.isEmpty ? A2BootConstants.defaultAFPVolumeName : a2VolNameTrimmed,
            afpAllowGuest: apple2AFPAllowGuest,
            afpUsername: a2UserTrimmed.isEmpty ? nil : a2UserTrimmed,
            afpPassword: a2PasswordRaw.isEmpty ? nil : a2PasswordRaw
        )

        return NetBootServerConfiguration(
            enablePowerPCNetBoot: enablePowerPCNetBoot,
            imagesDirectory: imagesURL,
            clientsDirectory: clientsURL,
            serverIP: resolvedServerIP,
            bindHost: trimmedBind.isEmpty ? Defaults.bindHost : trimmedBind,
            tftpPort: tftpPort,
            bsdpPort: bsdpPort,
            startAFPServer: startAFPServer,
            afpPort: afpPort,
            serverName: effectiveServerName,
            sharedVolumeName: trimmedShared.isEmpty ? Defaults.sharedVolumeName : trimmedShared,
            shadowVolumeName: trimmedShadow.isEmpty ? Defaults.shadowVolumeName : trimmedShadow,
            afpUsername: trimmedUser.isEmpty ? Defaults.afpUsername : trimmedUser,
            afpPassword: trimmedUser.isEmpty ? Defaults.afpPassword : (afpPassword ?? Defaults.afpPassword),
            netBoot1: nb1,
            allowedClientMACs: allowedMACs,
            defaultShadowSizeBytes: max(4 * 1024 * 1024, defaultShadowSizeBytes),
            apple2: apple2Config,
            hasExplicitTopLevelAFPPassword: !trimmedUser.isEmpty && afpPassword != nil
        )
    }

    /// Build a validated ``NetBoot1Config`` from string range/reservation inputs.
    public static func buildNetBoot1Config(
        isEnabled: Bool,
        ipRangeSpec: String? = nil,
        reservationSpecs: [String] = [],
        subnetMask: String? = nil,
        router: String? = nil,
        dnsServer: String? = nil,
        leaseTimeSeconds: UInt32 = Defaults.netBoot1LeaseSeconds
    ) throws -> NetBoot1Config {
        guard isEnabled else {
            return NetBoot1Config(isEnabled: false)
        }

        let parsedRange: NetBoot1IPRange?
        if let rawRange = ipRangeSpec?.trimmingCharacters(in: .whitespacesAndNewlines), !rawRange.isEmpty {
            guard let range = NetBoot1IPRange(rangeString: rawRange) else {
                throw NetBootConfigError.invalidNetBoot1Range(rawRange)
            }
            parsedRange = range
        } else {
            parsedRange = nil
        }

        var reservations: [NetBootMACAddress: NetBootIPv4] = [:]
        for spec in reservationSpecs {
            let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(separator: "=", maxSplits: 1).map {
                String($0).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard parts.count == 2,
                  let mac = NetBootMACAddress(string: parts[0]),
                  let ip = NetBootIPv4(string: parts[1]) else {
                throw NetBootConfigError.invalidNetBoot1Reservation(trimmed)
            }
            reservations[mac] = ip
        }

        let parsedMask: NetBootIPv4
        if let rawMask = subnetMask?.trimmingCharacters(in: .whitespacesAndNewlines), !rawMask.isEmpty {
            guard let m = NetBootIPv4(string: rawMask) else {
                throw NetBootConfigError.invalidIPv4(field: "netboot1_subnet_mask", value: rawMask)
            }
            parsedMask = m
        } else {
            parsedMask = Defaults.netBoot1SubnetMask
        }

        let parsedRouter: NetBootIPv4?
        if let rawRouter = router?.trimmingCharacters(in: .whitespacesAndNewlines), !rawRouter.isEmpty {
            guard let r = NetBootIPv4(string: rawRouter) else {
                throw NetBootConfigError.invalidIPv4(field: "netboot1_router", value: rawRouter)
            }
            parsedRouter = r
        } else {
            parsedRouter = nil
        }

        let parsedDNS: NetBootIPv4?
        if let rawDNS = dnsServer?.trimmingCharacters(in: .whitespacesAndNewlines), !rawDNS.isEmpty {
            guard let d = NetBootIPv4(string: rawDNS) else {
                throw NetBootConfigError.invalidIPv4(field: "netboot1_dns", value: rawDNS)
            }
            parsedDNS = d
        } else {
            parsedDNS = nil
        }

        return NetBoot1Config(
            isEnabled: true,
            ipRange: parsedRange,
            reservations: reservations,
            subnetMask: parsedMask,
            router: parsedRouter,
            dnsServer: parsedDNS,
            leaseTimeSeconds: max(60, leaseTimeSeconds)
        )
    }

    private static func expandTilde(_ path: String) -> String {
        guard path.hasPrefix("~") else { return path }
        #if os(WASI)
        return path
        #else
        return (path as NSString).expandingTildeInPath
        #endif
    }

    public init(
        enablePowerPCNetBoot: Bool = true,
        imagesDirectory: URL,
        clientsDirectory: URL? = nil,
        serverIP: NetBootIPv4,
        bindHost: String = Defaults.bindHost,
        tftpPort: UInt16 = Defaults.tftpPort,
        bsdpPort: UInt16 = Defaults.bsdpPort,
        startAFPServer: Bool = Defaults.startAFPServer,
        afpPort: UInt16 = Defaults.afpPort,
        serverName: String = Defaults.serverName,
        sharedVolumeName: String = Defaults.sharedVolumeName,
        shadowVolumeName: String = Defaults.shadowVolumeName,
        afpUsername: String = Defaults.afpUsername,
        afpPassword: String = Defaults.afpPassword,
        netBoot1: NetBoot1Config = NetBoot1Config(),
        allowedClientMACs: Set<NetBootMACAddress> = [],
        defaultShadowSizeBytes: UInt64 = Defaults.defaultShadowSizeBytes,
        apple2: A2BootConfiguration = A2BootConfiguration(),
        hasExplicitTopLevelAFPPassword: Bool = true
    ) {
        self.enablePowerPCNetBoot = enablePowerPCNetBoot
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
        self.allowedClientMACs = allowedClientMACs
        self.defaultShadowSizeBytes = defaultShadowSizeBytes
        self.apple2 = apple2
        self.hasExplicitTopLevelAFPPassword = hasExplicitTopLevelAFPPassword
    }
}

/// Combined live status snapshot of all NetBoot subsystems (PowerPC TFTP/BSDP/AFP-TCP
/// and Apple IIgs/IIe `a2boot` ATP + paired AppleTalk AFP 1.1/2.0).
public struct NetBootServerSnapshot: Sendable, Equatable {
    public let isRunning: Bool
    public let serverIP: NetBootIPv4
    public let images: [NetBootImageSet]
    public let tftp: TFTPServerSnapshot?
    public let bsdp: BSDPServerSnapshot?
    public let afpRunning: Bool
    public let afpPort: UInt16?
    public let afpConnectedClients: Int
    public let apple2: A2BootServerSnapshot?

    public init(
        isRunning: Bool,
        serverIP: NetBootIPv4,
        images: [NetBootImageSet],
        tftp: TFTPServerSnapshot?,
        bsdp: BSDPServerSnapshot?,
        afpRunning: Bool,
        afpPort: UInt16?,
        afpConnectedClients: Int,
        apple2: A2BootServerSnapshot? = nil
    ) {
        self.isRunning = isRunning
        self.serverIP = serverIP
        self.images = images
        self.tftp = tftp
        self.bsdp = bsdp
        self.afpRunning = afpRunning
        self.afpPort = afpPort
        self.afpConnectedClients = afpConnectedClients
        self.apple2 = apple2
    }
}

/// The AFP accounts of PowerPC NetBoot clients: one per computer, each opening only that
/// computer's own volume (and the read-only boot images).
///
/// A Mac OS 9 client logs in with the user name and password from DHCP tags `232`/`233` of its
/// own BSDP reply (`.LANDisk` `.afp_login @ 0x10002840`), so no login is shared between clients.
/// Passwords are set by the server: `FPChangePassword` is refused.
final class NetBootClientAccounts: AFPServerUserStore, @unchecked Sendable {
    private struct Account {
        var user: AFPServerUser
        let volumeID: UInt16
        let directory: URL
    }

    private let lock = NSLock()
    private var accounts: [NetBootMACAddress: Account] = [:]
    private var owners: [UInt16: NetBootMACAddress] = [:]
    /// Volume 1 is the shared boot images.
    private var nextVolumeID: UInt16 = 2

    func findUser(macRomanName: [UInt8]) async -> AFPServerUser? {
        let wanted = MacRomanCodec.decode(macRomanName) ?? String(decoding: macRomanName, as: UTF8.self)
        return lock.withLock {
            accounts.values.first { MacRomanFastRelString.equal($0.user.username, wanted) }?.user
        }
    }

    func allUsers() async -> [AFPServerUser] {
        lock.withLock { accounts.values.map(\.user) }
    }

    func updatePassword(username: String, newPasswordBytes: [UInt8]) async throws {
        // kFPAccessDenied (-5000), *Inside AppleTalk* p. 13-112.
        throw AFPVolumeError(resultCode: -5000, message: "NetBoot client passwords are set by the server")
    }

    /// Access to a client volume: its owner may write, everyone else does not see it.
    /// `nil` for the other volumes, which keep their own rules.
    func access(volumeID: UInt16, username: String?, isGuest: Bool) -> AFPShareAccessLevel? {
        lock.withLock {
            guard let owner = owners[volumeID] else { return nil }
            guard !isGuest, let username, let account = accounts[owner],
                  MacRomanFastRelString.equal(account.user.username, username) else {
                return .hidden
            }
            return .readWrite
        }
    }

    /// Add or update the account of `mac`. Returns its volume ID and whether the volume is new.
    func register(mac: NetBootMACAddress, user: AFPServerUser, directory: URL) -> (volumeID: UInt16, isNew: Bool) {
        lock.withLock {
            if var existing = accounts[mac] {
                existing.user = user
                accounts[mac] = existing
                return (existing.volumeID, false)
            }
            var volumeID = nextVolumeID
            while volumeID < 2 || owners[volumeID] != nil {
                volumeID = volumeID == UInt16.max ? 2 : volumeID + 1
            }
            nextVolumeID = volumeID == UInt16.max ? 2 : volumeID + 1
            accounts[mac] = Account(user: user, volumeID: volumeID, directory: directory)
            owners[volumeID] = mac
            return (volumeID, true)
        }
    }

    /// Forget the clients whose folders are gone, returning their volume IDs.
    func removeDeletedClients() -> [UInt16] {
        lock.withLock {
            let gone = accounts.filter { !FileManager.default.fileExists(atPath: $0.value.directory.path) }
            for (mac, account) in gone {
                accounts.removeValue(forKey: mac)
                owners.removeValue(forKey: account.volumeID)
            }
            return gone.map(\.value.volumeID)
        }
    }
}

/// High-level coordinator orchestrating PowerPC NetBoot (``NetBootImageManager``, ``TFTPServer``,
/// ``BSDPServer``, AFP-over-TCP) and Apple IIgs / Apple IIe ``A2BootServer`` + paired AppleTalk
/// AFP 1.1/2.0 server with ProDOS metadata & `HasConfigInfo`.
public actor NetBootServerCoordinator {
    public let configuration: NetBootServerConfiguration
    public let imageManager: NetBootImageManager

    private var tftpServer: TFTPServer?
    private var bsdpServer: BSDPServer?
    private var afpServer: AFPServerCore?
    private var afpTask: Task<Void, Never>?
    private var apple2Server: A2BootServers?
    private var apple2AFPServer: AFPServerCore?
    private var apple2AFPTask: Task<Void, Never>?
    private var discoveredImages: [NetBootImageSet] = []
    private var isRunning = false
    private var boundAFPPort: UInt16?

    private let networks: AppleTalkNetworks?
    private let onTFTPEvent: (@Sendable (TFTPServerEvent) async -> Void)?
    private let onBSDPEvent: (@Sendable (BSDPServerEvent) async -> Void)?
    private let onA2BootEvent: (@Sendable (A2BootServerEvent) async -> Void)?

    /// - Parameter networks: The AppleTalk networks for Apple II computers, all of this computer if `nil`.
    public init(
        configuration: NetBootServerConfiguration,
        networks: AppleTalkNetworks? = nil,
        onTFTPEvent: (@Sendable (TFTPServerEvent) async -> Void)? = nil,
        onBSDPEvent: (@Sendable (BSDPServerEvent) async -> Void)? = nil,
        onA2BootEvent: (@Sendable (A2BootServerEvent) async -> Void)? = nil
    ) {
        self.configuration = configuration
        self.imageManager = NetBootImageManager(
            imagesDirectory: configuration.imagesDirectory,
            clientsDirectory: configuration.clientsDirectory,
            defaultShadowSizeBytes: configuration.defaultShadowSizeBytes
        )
        self.networks = networks
        self.onTFTPEvent = onTFTPEvent
        self.onBSDPEvent = onBSDPEvent
        self.onA2BootEvent = onA2BootEvent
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

    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0

    /// Start enabled NetBoot subsystems (PowerPC TFTP/BSDP/AFP-TCP and/or Apple II `a2boot`
    /// + AppleTalk AFP 1.1/2.0), rolling back cleanly on any startup error.
    public func start() async throws -> NetBootServerSnapshot {
        if isRunning {
            return await snapshot()
        }
        guard !isStarting else {
            throw CancellationError()
        }
        isStarting = true
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        defer {
            if lifecycleGeneration == gen {
                isStarting = false
            }
        }

        // Validate Apple II AFP credential requirements before binding any sockets so misconfigured
        // non-guest or non-MacRoman setups fail fast rather than partially starting subsystems.
        try configuration.validateApple2AFPCredentials()

        let images = configuration.enablePowerPCNetBoot ? await imageManager.discoverImages() : []
        guard lifecycleGeneration == gen else { throw CancellationError() }
        self.discoveredImages = images

        var startedAFP: AFPServerCore?
        var startedAFPTask: Task<Void, Never>?
        var startedTFTP: TFTPServer?
        var startedBSDP: BSDPServer?
        var startedA2: A2BootServers?
        var startedA2AFP: AFPServerCore?
        var startedA2AFPTask: Task<Void, Never>?

        do {
            let effectiveUser = configuration.effectiveAFPUsername
            let effectivePass = configuration.effectiveAFPPassword

            if configuration.enablePowerPCNetBoot {
                let clientsDir = imageManager.clientsDirectory
                try FileManager.default.createDirectory(at: clientsDir, withIntermediateDirectories: true)

                var effectiveAFPPort = configuration.afpPort
                // Each client logs in with its own account and opens only its own folder, as a
                // volume of its own that is added when the client is first seen.
                let clientAccounts = NetBootClientAccounts()
                if configuration.startAFPServer {
                    let roVol = LocalFilesystemVolume(
                        name: configuration.sharedVolumeName,
                        volumeID: 1,
                        rootPath: configuration.imagesDirectory,
                        readOnly: true,
                        synthesizeDiskImageFinderInfo: true,
                        // The clients folder sits in the images folder by default: its shadow
                        // images hold what each client saved.
                        privatePaths: [clientsDir.path]
                    )

                    let uams = ["Cleartxt Passwrd", "Randnum Exchange", "2-Way Randnum exchange"]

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
                        allowGuest: false,
                        users: [],
                        userStore: clientAccounts
                    )
                    afpConfig.dynamicAccessResolver = { volumeID, _, username, isGuest in
                        clientAccounts.access(volumeID: volumeID, username: username, isGuest: isGuest)
                    }
                    // TCP normally leaves out unencrypted passwords, but the Mac OS 9 boot client has no
                    // alternative: `Mac OS ROM` (0x1064DB) hardcodes "Cleartxt Passwrd" and `.LANDisk`
                    // (`afp_login` @ 0x10002840) sends it to TCP port 548
                    // (docs/reverse-engineering/07-netboot-slp.md). This server holds only the boot images.
                    afpConfig.transportUAMPolicy = AFPTransportUAMPolicy(tcpUAMs: uams)
                    afpConfig.volumeAccess[1] = AFPVolumeAccess(guestAllowed: false, guestReadOnly: true)

                    let core = try await AFPServerCore(config: afpConfig, volumes: [roVol])
                    let startupBox = AFPStartupErrorBox()
                    let runTask = Task {
                        do {
                            try await core.start()
                        } catch {
                            startupBox.record(error)
                            await core.stop()
                        }
                    }
                    guard await core.waitUntilListening() else {
                        await runTask.value
                        throw startupBox.error ?? CancellationError()
                    }
                    let actualAFPPort = await core.boundTCPPort ?? configuration.afpPort
                    effectiveAFPPort = actualAFPPort
                    self.boundAFPPort = actualAFPPort
                    startedAFP = core
                    startedAFPTask = runTask
                }

                let tftpConfig = TFTPServerConfiguration(
                    host: configuration.bindHost,
                    port: configuration.tftpPort,
                    rootDirectory: configuration.imagesDirectory,
                    // Shadow images hold the clients' private data and are only shared over AFP.
                    excludedDirectories: [clientsDir]
                )
                let tftp = TFTPServer(configuration: tftpConfig, onEvent: onTFTPEvent)
                _ = try await tftp.start()
                startedTFTP = tftp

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
                let sharedVolName = configuration.sharedVolumeName
                let shadowVolName = configuration.shadowVolumeName
                let afpUser = effectiveUser
                let afpPass = effectivePass
                let afpCore = startedAFP
                let allowedMACs = configuration.allowedClientMACs

                let bsdp = BSDPServer(
                    configuration: bsdpConfig,
                    shadowProvisioner: { [weak self] mac, advImage in
                        guard allowedMACs.isEmpty || allowedMACs.contains(mac) else {
                            netbootLogger.notice("NetBoot client \(mac) is not in the list of computers that may start up")
                            return nil
                        }
                        // Look the image up now: `reloadImages()` may have added or changed it.
                        let imageSet = await self?.discoveredImages.first { $0.id == advImage.id }
                        do {
                            let alloc = try await mgr.provisionShadowImage(forClientMAC: mac, image: imageSet)
                            if let afpCore {
                                let volumeName = await Self.publishClientVolume(
                                    core: afpCore,
                                    accounts: clientAccounts,
                                    mac: mac,
                                    allocation: alloc,
                                    volumePrefix: shadowVolName
                                )
                                return NetBootShadowReplyInfo(
                                    sharedVolumeName: sharedVolName,
                                    shadowVolumeName: volumeName,
                                    shadowFileRelativePath: alloc.fileURL.lastPathComponent,
                                    machineName: alloc.machineName,
                                    afpUsername: alloc.afpUsername,
                                    afpPassword: alloc.afpPassword
                                )
                            }
                            // The shadow images are on another AFP server, with the configured login.
                            return NetBootShadowReplyInfo(
                                sharedVolumeName: sharedVolName,
                                shadowVolumeName: shadowVolName,
                                shadowFileRelativePath: alloc.relativePath,
                                machineName: alloc.machineName,
                                afpUsername: afpUser,
                                afpPassword: afpPass
                            )
                        } catch {
                            netbootLogger.error("No NetBoot shadow image for \(mac): \(error.localizedDescription)")
                            return nil
                        }
                    },
                    onEvent: onBSDPEvent
                )
                _ = try await bsdp.start()
                startedBSDP = bsdp
            }

            if configuration.apple2.isEnabled {
                var a2Cfg = configuration.apple2
                if a2Cfg.bootDirectory == nil {
                    a2Cfg.bootDirectory = configuration.imagesDirectory
                }
                let networks = networks ?? .all()
                let a2Server = A2BootServers(on: networks, configuration: a2Cfg, onEvent: onA2BootEvent)
                startedA2 = a2Server
                try await a2Server.start()

                if a2Cfg.enableAppleTalkAFP {
                    let (volumeRoot, isReadOnly) = Self.resolveApple2AFPVolumeDirectory(a2Cfg, fallback: configuration.imagesDirectory)
                    let a2VolName = String((a2Cfg.afpVolumeName.isEmpty ? A2BootConstants.defaultAFPVolumeName : a2Cfg.afpVolumeName).prefix(27))
                    let a2Vol = LocalFilesystemVolume(
                        name: a2VolName,
                        volumeID: 1,
                        rootPath: volumeRoot,
                        readOnly: isReadOnly,
                        // The disks of NetBoot Macs hold what their users saved.
                        privatePaths: [imageManager.clientsDirectory.path]
                    )
                    let a2Credentials = configuration.resolvedApple2AFPCredentials
                    if !a2Cfg.afpAllowGuest && a2Credentials == nil {
                        throw NetBootConfigError.apple2AFPCredentialsRequired
                    }

                    // Unlike PowerPC BSDP NetBoot, Apple II NetBoot never registers the built-in
                    // `netboot`/`netboot` fallback account. When `afpAllowGuest` is enabled with no
                    // custom credentials, advertise strictly `"No User Authent"` (Inside AppleTalk
                    // 2nd Ed. Ch. 13 p. 13-112).
                    var users: [AFPServerUser] = []
                    var uams: [String] = []
                    if a2Cfg.afpAllowGuest {
                        uams.append("No User Authent")
                    }
                    if let creds = a2Credentials {
                        users.append(AFPServerUser(username: creds.username, password: creds.password))
                        // Apple's File Server Log On V1.5 (in `ProDOS16 Image`) sends a "Cleartxt Passwrd"
                        // password with its bytes in reverse order, so it can only log in with Randnum
                        // Exchange, which it chooses when offered.
                        uams += ["Randnum Exchange", "Cleartxt Passwrd"]
                    }

                    var a2AFPConfig = AFPServerConfig(
                        serverName: a2Cfg.serverName,
                        enableAppleTalk: true,
                        enableTCP: false,
                        enableBonjour: false,
                        enableSLP: false,
                        supportedVersions: ["AFPVersion 2.1", "AFPVersion 2.0", "AFPVersion 1.1"],
                        supportedUAMs: uams,
                        allowGuest: a2Cfg.afpAllowGuest,
                        users: users
                    )
                    // Inside AppleTalk Ch. 13 pp. 13-98–13-99: mark volume with `HasConfigInfo` (0x01)
                    // so Apple IIgs GS/OS & Workstation Card clients recognize it as the startup config volume.
                    a2AFPConfig.volumeAccess[1] = Self.apple2VolumeAccess(a2Cfg)

                    let a2Core = try await AFPServerCore(
                        config: a2AFPConfig,
                        volumes: [a2Vol],
                        networks: networks
                    )
                    let startupBox = AFPStartupErrorBox()
                    let a2RunTask = Task {
                        do {
                            try await a2Core.start()
                        } catch {
                            startupBox.record(error)
                            await a2Core.stop()
                        }
                    }
                    guard await a2Core.waitUntilListening() else {
                        await a2RunTask.value
                        throw startupBox.error ?? CancellationError()
                    }
                    startedA2AFP = a2Core
                    startedA2AFPTask = a2RunTask
                }
            }

            guard lifecycleGeneration == gen else {
                throw CancellationError()
            }

            self.afpServer = startedAFP
            self.afpTask = startedAFPTask
            self.tftpServer = startedTFTP
            self.bsdpServer = startedBSDP
            self.apple2Server = startedA2
            self.apple2AFPServer = startedA2AFP
            self.apple2AFPTask = startedA2AFPTask
            self.isRunning = true

            return await snapshot()
        } catch {
            if let a2Core = startedA2AFP {
                await a2Core.stop()
            }
            startedA2AFPTask?.cancel()
            await startedA2?.stop()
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

    /// AFP volume of one client: `<prefix>-<mac>`, 27 bytes at most (*Inside AppleTalk* Ch. 13;
    /// `Mac OS ROM` `FUN_0020c788` clamps volume names in DHCP tags `238`/`239` to 27 bytes).
    static func clientVolumeName(prefix: String, mac: NetBootMACAddress) -> String {
        let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? NetBootServerDefaults.shadowVolumeName : trimmed
        // 14 characters, a hyphen and 12 hex digits: 27 Mac Roman bytes.
        return "\(base.prefix(14))-\(mac.compactHex)"
    }

    /// Share the folder of one client as a volume only its own account opens, and register the
    /// account. Volumes of clients whose folders were deleted to make room are removed first.
    /// Returns the volume name.
    static func publishClientVolume(
        core: AFPServerCore,
        accounts: NetBootClientAccounts,
        mac: NetBootMACAddress,
        allocation: NetBootShadowAllocation,
        volumePrefix: String
    ) async -> String {
        for staleVolumeID in accounts.removeDeletedClients() {
            await core.removeVolume(volumeID: staleVolumeID)
        }
        let volumeName = clientVolumeName(prefix: volumePrefix, mac: mac)
        let user = AFPServerUser(
            username: allocation.afpUsername,
            password: allocation.afpPassword,
            canChangePassword: false
        )
        let (volumeID, isNew) = accounts.register(mac: mac, user: user, directory: allocation.clientDirectoryURL)
        if isNew {
            let volume = LocalFilesystemVolume(
                name: volumeName,
                volumeID: volumeID,
                rootPath: allocation.clientDirectoryURL,
                readOnly: false,
                synthesizeDiskImageFinderInfo: true,
                privatePaths: [
                    allocation.clientDirectoryURL
                        .appendingPathComponent(NetBootImageManager.clientLoginFileName).path,
                ]
            )
            await core.addVolume(volume, access: AFPVolumeAccess(guestAllowed: false, guestReadOnly: true))
        }
        return volumeName
    }

    /// Who may do what on the Apple II startup volume. Guests only read: every Apple II runs the programs on it,
    /// so whoever can change them controls those computers. The user with a password can write.
    static func apple2VolumeAccess(_ cfg: A2BootConfiguration) -> AFPVolumeAccess {
        AFPVolumeAccess(guestAllowed: cfg.afpAllowGuest, guestReadOnly: true, hasConfigInfo: true)
    }

    /// Folder of the Apple II startup volume. The boot folder itself is shared read-only,
    /// because it holds the boot images that other computers start up from.
    static func resolveApple2AFPVolumeDirectory(
        _ cfg: A2BootConfiguration,
        fallback: URL
    ) -> (url: URL, isReadOnly: Bool) {
        if let explicit = cfg.afpVolumeDirectory {
            return (explicit, false)
        }
        let base = cfg.bootDirectory ?? fallback
        let a2Files = base.appendingPathComponent("A2FILES", isDirectory: true)
        if (try? a2Files.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            return (a2Files, false)
        }
        return (base, true)
    }

    /// Stop all running PowerPC and Apple II NetBoot subsystems gracefully.
    public func stop() async {
        lifecycleGeneration &+= 1
        isStarting = false
        isRunning = false
        if let a2Core = apple2AFPServer {
            apple2AFPServer = nil
            await a2Core.stop()
        }
        apple2AFPTask?.cancel()
        apple2AFPTask = nil
        if let a2 = apple2Server {
            apple2Server = nil
            await a2.stop()
        }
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

    /// Re-scan PowerPC `.nbi` images and Apple II `a2boot` files and push updates to live responders.
    public func reloadImages() async -> [NetBootImageSet] {
        let images = await imageManager.discoverImages()
        self.discoveredImages = images
        await bsdpServer?.updateImages(images.filter(\.isEnabled).map(\.advertisedImage))
        _ = await apple2Server?.reloadBootFiles()
        return images
    }

    /// Collect a unified live snapshot across PowerPC (TFTP/BSDP/AFP-TCP) and Apple II (`a2boot`/AFP-AT) subsystems.
    public func snapshot() async -> NetBootServerSnapshot {
        let tftpSnap = await tftpServer?.snapshot()
        let bsdpSnap = await bsdpServer?.snapshot()
        let afpSessions = await afpServer?.sessions() ?? []
        let a2AFPSessions = await apple2AFPServer?.sessions() ?? []
        let a2Snap = await apple2Server?.snapshot(
            afpRunning: apple2AFPServer != nil && isRunning,
            afpConnectedClients: a2AFPSessions.count
        )
        return NetBootServerSnapshot(
            isRunning: isRunning,
            serverIP: configuration.serverIP,
            images: discoveredImages,
            tftp: tftpSnap,
            bsdp: bsdpSnap,
            afpRunning: afpServer != nil && isRunning,
            afpPort: boundAFPPort,
            afpConnectedClients: afpSessions.count,
            apple2: a2Snap
        )
    }
}
#endif
