// WASIVFSVolume.swift
// AfterTalkGUI
//
// Live WASI VFS-backed `AFPServerVolume` storing the `AfterTalk Shared` volume
// directly as real POSIX files and directories under `/home/aftertalk/Shared/`
// with Classic Mac metadata stored as native VFS extended attributes:
//   - Data fork       -> actual file bytes at `/home/aftertalk/Shared/...`
//   - Resource fork   -> `com.apple.ResourceFork` xattr
//   - FinderInfo      -> `com.apple.FinderInfo` xattr (32 bytes: FInfo/FXInfo or DInfo/DXInfo)
//   - AFP attributes  -> `org.aftertalk.AFPAttributes` xattr (2 bytes, only when set)
//   - Creation date   -> `org.aftertalk.CreationDate` xattr (4 bytes, an AFP date)
//   - ProDOS Info     -> `org.aftertalk.ProDOSInfo` xattr (6 bytes, only when explicitly set)
//
// Because every AFP operation reads and mutates the WASI VFS directly without
// stale directory or fork caches, edits from Ghostty Terminal and over AFP are
// live-synchronized bidirectionally and persist automatically to IndexedDB.

#if os(WASI)

import Foundation
import WASILibc
import AFPProtocol
import AFPServer
import ClassicMacFormats
import Utilities

// MARK: - Live Volume Metadata Box

/// The name and write protection of a volume, apart from its actor so that
/// `AFPServerCore.updateVolume` can change them while it is shared.
private final class WASIVFSVolumeMetadata: @unchecked Sendable { // The browser module has one thread.
    var name: String
    var isReadOnly: Bool

    init(name: String, isReadOnly: Bool) {
        self.name = name
        self.isReadOnly = isReadOnly
    }
}

// MARK: - WASI VFS Fork Handle

/// An open fork of a file in `WASIVFSVolume`.
///
/// Fork handle for `WASIVFSVolume` routing data-fork I/O directly to POSIX files in
/// the WASI VFS and resource-fork I/O to the file's `com.apple.ResourceFork` xattr
/// (*Inside AppleTalk, 2nd Ed.* Ch. 13, pp. 13-118–13-128).
private final class WASIVFSForkHandle: ForkHandle, @unchecked Sendable { // The browser module has one thread.
    private let volume: WASIVFSVolume
    private let openID: UInt32
    private let isResourceFork: Bool
    private let writable: Bool

    init(volume: WASIVFSVolume, openID: UInt32, isResourceFork: Bool, writable: Bool) {
        self.volume = volume
        self.openID = openID
        self.isResourceFork = isResourceFork
        self.writable = writable
    }

    func read(offset: Int64, length: Int32) async throws -> Data {
        try await volume.readFork(openID: openID, resourceFork: isResourceFork, offset: offset, length: length)
    }

    func write(offset: Int64, data: Data) async throws -> Int64 {
        guard writable else { throw AFPVolumeError.accessDenied }
        return try await volume.writeFork(openID: openID, resourceFork: isResourceFork, offset: offset, data: data)
    }

    func getLength() async throws -> Int64 {
        try await volume.forkLength(openID: openID, resourceFork: isResourceFork)
    }

    func setLength(_ length: Int64) async throws {
        guard writable else { throw AFPVolumeError.accessDenied }
        try await volume.setForkLength(openID: openID, resourceFork: isResourceFork, length: length)
    }

    func close() async throws { await volume.didCloseFork(openID) }
}

// MARK: - WASIVFSVolume

/// A shared volume in the browser's own file system.
///
/// Real WASI VFS-backed `AFPServerVolume` serving files directly out of a POSIX
/// directory (default `/home/aftertalk/Shared`) with Classic Mac resource forks
/// (`com.apple.ResourceFork`), 32-byte HFS `FinderInfo` (`com.apple.FinderInfo`),
/// and optional AFP 2.0+ ProDOS info (`org.aftertalk.ProDOSInfo`) stored as native
/// VFS extended attributes (*Inside AppleTalk, 2nd Ed.* Ch. 13).
actor WASIVFSVolume: AFPServerVolume {
    private nonisolated let metadata: WASIVFSVolumeMetadata
    nonisolated var name: String { metadata.name }
    nonisolated let volumeID: UInt16
    nonisolated var isReadOnly: Bool { metadata.isReadOnly }
    nonisolated let rootPath: String

    private let createdAtAFP: UInt32

    // Stable AFP CNID (nodeID) table keyed by folded MacRoman path (`FastRelString`).
    // Directory contents, file bytes, and xattrs are ALWAYS read live from the WASI VFS
    // so Ghostty Terminal edits and AFP operations stay bidirectionally synchronized.
    private var pathToNodeID: [[UInt8]: UInt32] = [:]
    private var nodeIDToPath: [UInt32: String] = [:]
    private var nextNodeID: UInt32 = 16

    /// The path of each open fork. Not looked up by CNID: the Terminal can make names that differ only in
    /// case, and those have one CNID here.
    private var openForkPaths: [UInt32: String] = [:]
    private var nextOpenID: UInt32 = 1

    /// The bytes in use, as last counted. Counting reads the whole folder, so writes in quick succession
    /// add to the last count.
    private var usedBytes: (count: Int64, at: ContinuousClock.Instant)?

    init(
        name: String,
        volumeID: UInt16 = 1,
        rootPath: String,
        isReadOnly: Bool = false
    ) {
        self.metadata = WASIVFSVolumeMetadata(name: name, isReadOnly: isReadOnly)
        self.volumeID = volumeID
        let trimmed = rootPath.hasSuffix("/") && rootPath.count > 1
            ? String(rootPath.dropLast())
            : rootPath
        self.rootPath = trimmed
        self.createdAtAFP = Self.afpTimestamp(from: Date())

        // AFP volume root is always CNID 2 (parent 1; Inside AppleTalk Ch. 13 p. 13-11).
        pathToNodeID[Self.foldedPathKey("")] = 2
        nodeIDToPath[2] = ""
    }

    nonisolated func updateVolumeMetadata(name: String?, isReadOnly: Bool?) {
        if let name { metadata.name = name }
        if let isReadOnly { metadata.isReadOnly = isReadOnly }
    }

    // MARK: - First-Boot Seeding

    /// Ensures `rootPath` exists on the WASI VFS and returns `true` only when
    /// initial welcome files should be seeded:
    /// 1. If `rootPath` already exists as a directory, leaves all user files/edits/deletions
    ///    intact and returns `false`.
    /// 2. Otherwise creates `rootPath` and returns `true` so the caller seeds initial files.
    func prepareAndNeedsSeed() -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: rootPath, isDirectory: &isDir), isDir.boolValue {
            return false
        }

        try? fm.createDirectory(atPath: rootPath, withIntermediateDirectories: true)
        return true
    }

    // MARK: - Seed & Drop Helpers

    @discardableResult
    func seedFolder(parentID: UInt32, name: String) -> UInt32 {
        let baseRel = nodeIDToPath[parentID] ?? ""
        let hostLeaf = (try? AFPHostName.element(name)) ?? name
        let rel = Self.join(baseRel, hostLeaf)
        let full = fullPath(for: rel)
        try? FileManager.default.createDirectory(atPath: full, withIntermediateDirectories: true)
        return getOrCreateNodeID(for: rel)
    }

    @discardableResult
    func seedFile(
        parentID: UInt32,
        name: String,
        fileType: String = "TEXT",
        creator: String = "ttxt",
        dataFork: Data = Data(),
        resourceFork: Data = Data()
    ) -> UInt32 {
        var info = FinderInfo(isDirectory: false)
        info.fileType = ClassicMacFormats.FourCharCode(fileType)
        info.creator = ClassicMacFormats.FourCharCode(creator)
        do {
            return try storeFile(
                parentID: parentID, name: name, finderInfo: info.data, dataFork: dataFork, resourceFork: resourceFork
            )
        } catch {
            WASIAssetRegistry.log(3, "Could not store '\(name)': \(error)")
            return 0
        }
    }

    /// Stores a whole file with its 32 bytes of Finder information (*Inside AppleTalk, 2nd Ed.*, Ch. 13,
    /// pp. 13-16 to 13-18): type, creator, flags, position and script. Leaves nothing behind when it fails.
    @discardableResult
    func storeFile(
        parentID: UInt32, name: String, finderInfo: Data, dataFork: Data, resourceFork: Data
    ) throws -> UInt32 {
        try requireFreeSpace(Int64(dataFork.count) + Int64(resourceFork.count))
        let baseRel = nodeIDToPath[parentID] ?? ""
        let rel = Self.join(baseRel, try AFPHostName.element(name))
        let full = fullPath(for: rel)
        let parentFull = fullPath(for: baseRel)
        try? FileManager.default.createDirectory(atPath: parentFull, withIntermediateDirectories: true)

        guard FileManager.default.createFile(atPath: full, contents: dataFork) else {
            throw AFPVolumeError(.miscErr, "the file could not be written")
        }
        WASIVFSXattr.remove(path: full, name: WASIVFSXattr.resourceFork)
        writeFinderInfoXattr(finderInfo, at: full)
        if !resourceFork.isEmpty,
           !WASIVFSXattr.set(path: full, name: WASIVFSXattr.resourceFork, value: resourceFork) {
            try? FileManager.default.removeItem(atPath: full)
            throw AFPVolumeError(.miscErr, "the resource fork could not be written")
        }
        return getOrCreateNodeID(for: rel)
    }

    // MARK: - AFPServerVolume Conformance

    func getVolumeInfo() async throws -> VolumeInfo {
        var info = VolumeInfo()
        info.attributes = isReadOnly ? 0x0001 : 0x0000
        info.creationDate = createdAtAFP
        info.modificationDate = Self.afpTimestamp(from: Date())
        let used = computeUsedBytes(at: rootPath)
        info.totalBytes = UInt64(Self.capacity)
        info.freeBytes = info.totalBytes > used ? (info.totalBytes - used) : 0
        info.blockSize = 4096
        return info
    }

    func enumerate(directoryID: UInt32, path: String) async throws -> [ServerFileInfo] {
        let dirRel = try resolveExistingPath(directoryID: directoryID, path: path)
        let fullDir = fullPath(for: dirRel)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: fullDir, isDirectory: &isDir) else {
            throw AFPVolumeError.dirNotFound
        }
        guard isDir.boolValue else {
            throw AFPVolumeError(.objectTypeErr)
        }

        let parentID = getOrCreateNodeID(for: dirRel)
        let entries: [String]
        do {
            entries = try FileManager.default.contentsOfDirectory(atPath: fullDir)
        } catch {
            throw AFPVolumeError(.miscErr, "Failed to enumerate: \(error)")
        }

        var results: [ServerFileInfo] = []
        results.reserveCapacity(entries.count)
        for entry in AFPHostName.listed(entries) {
            let childRel = Self.join(dirRel, entry)
            if let info = try? buildFileInfo(relativePath: childRel, parentID: parentID) {
                results.append(info)
            }
        }
        results.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return results
    }

    func getFileDirParams(directoryID: UInt32, path: String) async throws -> ServerFileInfo {
        let rel = try resolveExistingPath(directoryID: directoryID, path: path)

        if rel.isEmpty { return buildRootInfo() }

        let full = fullPath(for: rel)
        guard FileManager.default.fileExists(atPath: full) else {
            // Some clients ask for the volume by its name. An item with that name goes first.
            if directoryID == 2, MacRomanFastRelString.equal(path, name) { return buildRootInfo() }
            throw AFPVolumeError.objectNotFound
        }
        let parentRel = Self.parentRelativePath(of: rel)
        let parentID = getOrCreateNodeID(for: parentRel)
        return try buildFileInfo(relativePath: rel, parentID: parentID)
    }

    func createFile(directoryID: UInt32, name: String) async throws {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        let (dirRel, macLeaf) = try resolveParentAndLeaf(directoryID: directoryID, rawPath: name)
        let hostLeaf = try AFPHostName.element(macLeaf)
        let targetRel = Self.join(dirRel, hostLeaf)
        let full = fullPath(for: targetRel)

        if FileManager.default.fileExists(atPath: full)
            || findMatchingChild(in: dirRel, macName: macLeaf) != nil {
            throw AFPVolumeError.objectExists
        }

        guard FileManager.default.createFile(atPath: full, contents: Data()) else {
            throw AFPVolumeError(.miscErr, "Failed to create file")
        }
        Self.storeCreationDate(Self.afpTimestamp(from: Date()), at: full)
        _ = getOrCreateNodeID(for: targetRel)
    }

    func createDirectory(directoryID: UInt32, name: String) async throws -> UInt32 {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        let (dirRel, macLeaf) = try resolveParentAndLeaf(directoryID: directoryID, rawPath: name)
        let hostLeaf = try AFPHostName.element(macLeaf)
        let targetRel = Self.join(dirRel, hostLeaf)
        let full = fullPath(for: targetRel)

        if FileManager.default.fileExists(atPath: full)
            || findMatchingChild(in: dirRel, macName: macLeaf) != nil {
            throw AFPVolumeError.objectExists
        }

        do {
            try FileManager.default.createDirectory(atPath: full, withIntermediateDirectories: false)
        } catch {
            throw AFPVolumeError(.miscErr, "Failed to create directory: \(error)")
        }
        Self.storeCreationDate(Self.afpTimestamp(from: Date()), at: full)
        return getOrCreateNodeID(for: targetRel)
    }

    func delete(directoryID: UInt32, path: String) async throws {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        let rel = try resolveExistingPath(directoryID: directoryID, path: path)
        guard !rel.isEmpty else { throw AFPVolumeError.accessDenied }

        let full = fullPath(for: rel)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: full, isDirectory: &isDir) else {
            throw AFPVolumeError.objectNotFound
        }

        if isDir.boolValue {
            let children = (try? FileManager.default.contentsOfDirectory(atPath: full)) ?? []
            if !children.isEmpty {
                throw AFPVolumeError.dirNotEmpty
            }
        }

        // DeleteInhibit (*Inside AppleTalk, 2nd Ed.*, Ch. 13, FPDelete), as in the native volume.
        if Self.attributes(at: full) & 0x0100 != 0 {
            throw AFPVolumeError(.objectLocked, "DeleteInhibit set")
        }

        do {
            try FileManager.default.removeItem(atPath: full)
        } catch {
            throw AFPVolumeError(.miscErr, "Failed to delete: \(error)")
        }

        let folded = Self.foldedPathKey(rel)
        if let id = pathToNodeID.removeValue(forKey: folded) {
            nodeIDToPath.removeValue(forKey: id)
        }
        openForkPaths = openForkPaths.filter { $0.value != rel }
    }

    func rename(directoryID: UInt32, oldPath: String, newName: String) async throws {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        let rel = try resolveExistingPath(directoryID: directoryID, path: oldPath)
        guard !rel.isEmpty else { throw AFPVolumeError(.cantRename) }

        let newHostLeaf = try AFPHostName.element(newName)
        let parentRel = Self.parentRelativePath(of: rel)
        let newRel = Self.join(parentRel, newHostLeaf)
        if rel == newRel { return }

        let oldFull = fullPath(for: rel)
        let newFull = fullPath(for: newRel)
        guard FileManager.default.fileExists(atPath: oldFull) else {
            throw AFPVolumeError.objectNotFound
        }

        // RenameInhibit (*Inside AppleTalk, 2nd Ed.*, Ch. 13, FPRename), as in the native volume.
        if Self.attributes(at: oldFull) & 0x0080 != 0 {
            throw AFPVolumeError(.objectLocked, "RenameInhibit set")
        }

        // Reject collisions with a different sibling, while allowing case-only renames.
        if let existingSibling = findMatchingChild(in: parentRel, macName: newName),
           Self.join(parentRel, existingSibling) != rel {
            throw AFPVolumeError.objectExists
        }
        if FileManager.default.fileExists(atPath: newFull)
            && !MacRomanFastRelString.equal(AFPHostName.macName(Self.lastComponent(of: rel)), newName) {
            throw AFPVolumeError.objectExists
        }

        do {
            try FileManager.default.moveItem(atPath: oldFull, toPath: newFull)
        } catch {
            throw AFPVolumeError(.miscErr, "Failed to rename: \(error)")
        }
        remapMovedNodeIDs(from: rel, to: newRel)
    }

    func move(directoryID: UInt32, path: String, to destinationID: UInt32, newName: String?) async throws {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        let rel = try resolveExistingPath(directoryID: directoryID, path: path)
        guard !rel.isEmpty else { throw AFPVolumeError(.cantMove) }

        guard let destDirRel = nodeIDToPath[destinationID] else {
            throw AFPVolumeError.dirNotFound
        }
        var destIsDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: fullPath(for: destDirRel), isDirectory: &destIsDir),
              destIsDir.boolValue else {
            throw AFPVolumeError.dirNotFound
        }

        // Prevent moving a directory into itself or any of its descendants.
        if destDirRel == rel || destDirRel.hasPrefix(rel + "/") {
            throw AFPVolumeError(.cantMove)
        }

        let targetMacName: String
        let targetHostLeaf: String
        let sourceMacName = AFPHostName.macName(Self.lastComponent(of: rel))
        // A Finder that drags an item with a mangled name sends that name along. It is not a new name.
        let keepsName = AFPLongNameMangler.isMangledMoveWithoutRename(
            sourceHostMacName: sourceMacName,
            sourceNodeID: getOrCreateNodeID(for: rel),
            clientSourceName: path,
            clientNewName: newName
        )
        if let newName, !keepsName {
            targetMacName = newName
            targetHostLeaf = try AFPHostName.element(newName)
        } else {
            targetHostLeaf = Self.lastComponent(of: rel)
            targetMacName = sourceMacName
        }

        let newRel = Self.join(destDirRel, targetHostLeaf)
        if rel == newRel { return }

        let oldFull = fullPath(for: rel)
        let newFull = fullPath(for: newRel)
        guard FileManager.default.fileExists(atPath: oldFull) else {
            throw AFPVolumeError.objectNotFound
        }

        if let existingSibling = findMatchingChild(in: destDirRel, macName: targetMacName),
           Self.join(destDirRel, existingSibling) != rel {
            throw AFPVolumeError.objectExists
        }

        // RenameInhibit protects a file's name and also a directory's place (*Inside AppleTalk, 2nd Ed.*,
        // Ch. 13, FPMoveAndRename).
        var isDirectory: ObjCBool = false
        _ = FileManager.default.fileExists(atPath: oldFull, isDirectory: &isDirectory)
        if Self.attributes(at: oldFull) & 0x0080 != 0,
           isDirectory.boolValue || targetHostLeaf != Self.lastComponent(of: rel) {
            throw AFPVolumeError(.objectLocked, "RenameInhibit set")
        }

        do {
            try FileManager.default.moveItem(atPath: oldFull, toPath: newFull)
        } catch {
            throw AFPVolumeError(.miscErr, "Failed to move: \(error)")
        }
        remapMovedNodeIDs(from: rel, to: newRel)
    }

    /// Persists AFP file/directory metadata (`FPSetFileParms`, `FPSetDirParms`, `FPSetFileDirParms`;
    /// *Inside AppleTalk, 2nd Ed.* Ch. 13, pp. 13-112–13-117, 13-18–13-20).
    func setFileDirParams(directoryID: UInt32, path: String, params: SettableFileDirParams) async throws {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        let rel = try resolveExistingPath(directoryID: directoryID, path: path)
        let full = fullPath(for: rel)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: full, isDirectory: &isDir) else {
            throw AFPVolumeError.objectNotFound
        }

        // Validate ProDOS directory File Type ($0F required per Inside AppleTalk p. 13-18)
        // before mutating any state.
        let settingFinderInfo = (params.bitmap & SettableFileDirParams.finderInfoBit != 0)
            && params.finderInfo.count == 32
        let settingProDOSInfo = (params.bitmap & SettableFileDirParams.proDOSInfoBit != 0)
            && params.proDOSInfo.count == AFPProDOSInfo.wireLength
        var parsedProDOS: AFPProDOSInfo?
        if settingProDOSInfo {
            guard let decoded = AFPProDOSInfo(wireData: params.proDOSInfo) else {
                throw AFPVolumeError(.paramErr, "invalid ProDOS info")
            }
            if isDir.boolValue && (decoded.fileType != AFPProDOSInfo.directoryFileType || decoded.fileTypeHigh != 0) {
                throw AFPVolumeError.accessDenied
            }
            parsedProDOS = decoded
        }

        // Bit 0 (0x0001): AFP File/Directory Attributes (bit 15 = Set/Clear flag).
        if params.bitmap & SettableFileDirParams.attributesBit != 0 {
            let mask = params.attributes & 0x7FFF
            var current = Self.attributes(at: full)
            if (params.attributes & 0x8000) != 0 {
                current |= mask
            } else {
                current &= ~mask
            }
            if current == 0 {
                WASIVFSXattr.remove(path: full, name: WASIVFSXattr.afpAttributes)
            } else {
                WASIVFSXattr.set(
                    path: full, name: WASIVFSXattr.afpAttributes, value: Data([UInt8(current >> 8), UInt8(current & 0xFF)])
                )
            }
        }

        let previousFinderInfo: Data = {
            if let existing = WASIVFSXattr.get(path: full, name: WASIVFSXattr.finderInfo),
               existing.count == 32 {
                return existing
            }
            return Data(count: 32)
        }()

        // Bit 5 (0x0020): 32-byte FinderInfo -> `com.apple.FinderInfo` xattr.
        if settingFinderInfo {
            writeFinderInfoXattr(params.finderInfo, at: full)
            // Inside AppleTalk pp. 13-19–13-20: if an explicit ProDOS xattr exists and
            // fdType/fdCreator changed without ProDOSInfo in this call, update it to match.
            if !settingProDOSInfo && !isDir.boolValue,
               previousFinderInfo.prefix(8) != params.finderInfo.prefix(8),
               let existingRaw = WASIVFSXattr.get(path: full, name: WASIVFSXattr.proDOSInfo),
               let existingPD = AFPProDOSInfo(wireData: existingRaw) {
                let derived = AFPProDOSInfo.derivedFromFinderInfo(
                    params.finderInfo,
                    existingAuxType: existingPD.auxType
                )
                WASIVFSXattr.set(path: full, name: WASIVFSXattr.proDOSInfo, value: derived.wireData)
            }
        }

        // Bit 13 (0x2000): 6-byte ProDOS Info -> `org.aftertalk.ProDOSInfo` xattr
        // (stored only when explicitly set / non-default).
        if let pd = parsedProDOS {
            if isDir.boolValue && pd == AFPProDOSInfo.defaultDirectory {
                WASIVFSXattr.remove(path: full, name: WASIVFSXattr.proDOSInfo)
            } else {
                WASIVFSXattr.set(path: full, name: WASIVFSXattr.proDOSInfo, value: pd.wireData)
            }
            if !settingFinderInfo && !isDir.boolValue {
                let derivedFI = pd.applyingToFinderInfo(previousFinderInfo)
                writeFinderInfoXattr(derivedFI, at: full)
            }
        }

        // Bit 2 (0x0004): Creation date. The browser's file system keeps none.
        if params.bitmap & SettableFileDirParams.creationDateBit != 0 {
            Self.storeCreationDate(params.creationDate, at: full)
        }

        // Bit 3 (0x0008): Modification date.
        if params.bitmap & SettableFileDirParams.modificationDateBit != 0 {
            let modDate = Self.dateFromAFPTimestamp(params.modificationDate)
            try? FileManager.default.setAttributes([.modificationDate: modDate], ofItemAtPath: full)
        }
    }

    func openFork(directoryID: UInt32, path: String, resourceFork: Bool, accessMode: UInt16) async throws -> any ForkHandle {
        let rel = try resolveExistingPath(directoryID: directoryID, path: path)
        let full = fullPath(for: rel)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: full, isDirectory: &isDir) else {
            throw AFPVolumeError.objectNotFound
        }
        guard !isDir.boolValue else {
            throw AFPVolumeError(.objectTypeErr)
        }

        let wantsWrite = (accessMode & 0x0002) != 0
        if wantsWrite && isReadOnly {
            throw AFPVolumeError.volLocked
        }
        // Inside AppleTalk p. 13-118: enforce WriteInhibit (0x0020) when opening for write.
        if wantsWrite, Self.attributes(at: full) & 0x0020 != 0 {
            throw AFPVolumeError(.objectLocked, "WriteInhibit set")
        }

        let openID = nextOpenID
        nextOpenID &+= 1
        openForkPaths[openID] = rel
        return WASIVFSForkHandle(volume: self, openID: openID, isResourceFork: resourceFork, writable: wantsWrite)
    }

    /// Size of the volume that Macs see.
    private static let capacity = 512 * 1024 * 1024

    /// Checks where a write or a new fork length ends. `FPWriteExt` and `FPSetForkParms` (*AFP 3.x*)
    /// carry 64-bit values, which do not fit into WebAssembly's 32-bit `Int`, and a file as large as
    /// its largest valid offset would use up the page's memory. All files together may not become larger than
    /// the volume, as on a real disk (`kFPDiskFull`, *Inside AppleTalk, 2nd Ed.*, Ch. 13, FPWrite).
    private func forkEnd(offset: Int64, adding count: Int = 0, currentLength: Int) throws -> Int {
        let (end, overflow) = max(0, offset).addingReportingOverflow(Int64(count))
        guard !overflow, end <= Int64(Self.capacity) else { throw AFPVolumeError.diskFull }
        try requireFreeSpace(end - Int64(currentLength))
        return Int(end)
    }

    /// Checks that the volume has room for `growth` more bytes, and counts them as used.
    private func requireFreeSpace(_ growth: Int64) throws {
        guard growth > 0 else { return }
        let now = ContinuousClock.now
        var used = usedBytes ?? (0, now)
        // Counted again also when it seems full, because something may have been deleted since.
        if usedBytes == nil || now - used.at > .seconds(2) || growth > Int64(Self.capacity) - used.count {
            used = (Int64(clamping: computeUsedBytes(at: rootPath)), now)
        }
        guard growth <= Int64(Self.capacity) - used.count else { throw AFPVolumeError.diskFull }
        used.count += growth
        usedBytes = used
    }

    // MARK: - Live Fork I/O (Data Fork = VFS File, Resource Fork = `com.apple.ResourceFork` xattr)

    func readFork(openID: UInt32, resourceFork: Bool, offset: Int64, length: Int32) throws -> Data {
        let full = try path(ofOpenFork: openID)
        // No fork is longer than `Int.max`, 2 GB in WebAssembly.
        guard let start = Int(exactly: max(0, offset)) else { throw AFPVolumeError(.eofErr) }
        let count = Int(max(0, length))

        if resourceFork {
            let fork = WASIVFSXattr.get(path: full, name: WASIVFSXattr.resourceFork) ?? Data()
            guard start < fork.count else { throw AFPVolumeError(.eofErr) }
            return fork.subdata(in: start..<(start + min(count, fork.count - start)))
        }

        let fileSize = try dataForkSize(at: full)
        guard start < fileSize else { throw AFPVolumeError(.eofErr) }
        let toRead = min(count, fileSize - start)
        if toRead == 0 { return Data() }

        guard let fp = WASILibc.fopen(full, "rb") else {
            throw AFPVolumeError.objectNotFound
        }
        defer { WASILibc.fclose(fp) }
        guard WASILibc.fseek(fp, start, SEEK_SET) == 0 else {
            throw AFPVolumeError(.miscErr, "fseek failed")
        }
        var buffer = Data(count: toRead)
        let actual: Int = buffer.withUnsafeMutableBytes { outBuf in
            guard let base = outBuf.baseAddress else { return 0 }
            return WASILibc.fread(base, 1, toRead, fp)
        }
        if actual < buffer.count {
            buffer.removeSubrange(actual..<buffer.count)
        }
        return buffer
    }

    func writeFork(openID: UInt32, resourceFork: Bool, offset: Int64, data: Data) throws -> Int64 {
        let full = try path(ofOpenFork: openID)
        let currentLength = try length(ofFork: resourceFork, at: full)
        let end = try forkEnd(offset: offset, adding: data.count, currentLength: currentLength)
        let start = end - data.count

        if resourceFork {
            var fork = WASIVFSXattr.get(path: full, name: WASIVFSXattr.resourceFork) ?? Data()
            if end > fork.count {
                fork.append(Data(count: end - fork.count))
            }
            if !data.isEmpty {
                fork.replaceSubrange(start..<end, with: data)
            }
            if fork.isEmpty {
                WASIVFSXattr.remove(path: full, name: WASIVFSXattr.resourceFork)
            } else {
                guard WASIVFSXattr.set(path: full, name: WASIVFSXattr.resourceFork, value: fork) else {
                    throw AFPVolumeError(.miscErr, "the resource fork could not be written")
                }
            }
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: full)
            return Int64(end)
        }

        // Open r+b so the existing VFS node (and all its xattrs) is updated in-place.
        guard let fp = WASILibc.fopen(full, "r+b") else {
            throw AFPVolumeError.objectNotFound
        }
        defer { WASILibc.fclose(fp) }
        guard WASILibc.fseek(fp, start, SEEK_SET) == 0 else {
            throw AFPVolumeError(.miscErr, "fseek failed")
        }
        if !data.isEmpty {
            let written: Int = data.withUnsafeBytes { inBuf in
                guard let base = inBuf.baseAddress else { return 0 }
                return WASILibc.fwrite(base, 1, data.count, fp)
            }
            guard written == data.count else {
                throw AFPVolumeError(.miscErr, "short write")
            }
        }
        WASILibc.fflush(fp)
        return Int64(end)
    }

    func forkLength(openID: UInt32, resourceFork: Bool) throws -> Int64 {
        let full = try path(ofOpenFork: openID)
        return Int64(try length(ofFork: resourceFork, at: full))
    }

    private func length(ofFork resourceFork: Bool, at fullPath: String) throws -> Int {
        resourceFork
            ? WASIVFSXattr.size(path: fullPath, name: WASIVFSXattr.resourceFork) ?? 0
            : try dataForkSize(at: fullPath)
    }

    func setForkLength(openID: UInt32, resourceFork: Bool, length: Int64) throws {
        let full = try path(ofOpenFork: openID)
        let newLen = try forkEnd(offset: length, currentLength: self.length(ofFork: resourceFork, at: full))

        if resourceFork {
            if newLen == 0 {
                WASIVFSXattr.remove(path: full, name: WASIVFSXattr.resourceFork)
            } else {
                var fork = WASIVFSXattr.get(path: full, name: WASIVFSXattr.resourceFork) ?? Data()
                if newLen < fork.count {
                    fork = fork.prefix(newLen)
                } else if newLen > fork.count {
                    fork.append(Data(count: newLen - fork.count))
                }
                guard WASIVFSXattr.set(path: full, name: WASIVFSXattr.resourceFork, value: fork) else {
                    throw AFPVolumeError(.miscErr, "the resource fork could not be written")
                }
            }
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: full)
            return
        }

        guard let fp = WASILibc.fopen(full, "r+b") else {
            throw AFPVolumeError.objectNotFound
        }
        defer { WASILibc.fclose(fp) }
        WASILibc.fflush(fp)
        guard WASILibc.ftruncate(WASILibc.fileno(fp), off_t(newLen)) == 0 else {
            throw AFPVolumeError(.miscErr, "ftruncate failed")
        }
    }

    // MARK: - Internal Helpers

    fileprivate func didCloseFork(_ openID: UInt32) {
        openForkPaths[openID] = nil
    }

    /// Where an open file is now.
    private func path(ofOpenFork openID: UInt32) throws -> String {
        guard let rel = openForkPaths[openID] else { throw AFPVolumeError.objectNotFound }
        let full = fullPath(for: rel)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue else {
            throw AFPVolumeError.objectNotFound
        }
        return full
    }

    private func dataForkSize(at fullPath: String) throws -> Int {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fullPath) else {
            throw AFPVolumeError.objectNotFound
        }
        if let n = attrs[.size] as? NSNumber {
            return max(0, n.intValue)
        }
        if let n = attrs[.size] as? Int {
            return max(0, n)
        }
        if let n = attrs[.size] as? UInt64 {
            return Int(min(n, UInt64(Int.max)))
        }
        return 0
    }

    private func writeFinderInfoXattr(_ fi: Data, at fullPath: String) {
        if fi.contains(where: { $0 != 0 }) {
            WASIVFSXattr.set(path: fullPath, name: WASIVFSXattr.finderInfo, value: fi)
        } else {
            WASIVFSXattr.remove(path: fullPath, name: WASIVFSXattr.finderInfo)
        }
    }

    /// File or directory attributes (*Inside AppleTalk, 2nd Ed.*, Ch. 13, pp. 13-18 to 13-21).
    private static func attributes(at fullPath: String) -> UInt16 {
        guard let stored = WASIVFSXattr.get(path: fullPath, name: WASIVFSXattr.afpAttributes),
              stored.count == 2 else { return 0 }
        return stored.readUInt16(at: 0)
    }

    private static func storedCreationDate(at fullPath: String) -> UInt32? {
        guard let stored = WASIVFSXattr.get(path: fullPath, name: WASIVFSXattr.creationDate),
              stored.count == 4 else { return nil }
        return stored.readUInt32(at: 0)
    }

    private static func storeCreationDate(_ date: UInt32, at fullPath: String) {
        WASIVFSXattr.set(path: fullPath, name: WASIVFSXattr.creationDate, value: Data(date.bigEndianBytes))
    }

    private func fullPath(for relativePath: String) -> String {
        relativePath.isEmpty ? rootPath : "\(rootPath)/\(relativePath)"
    }

    private func buildRootInfo() -> ServerFileInfo {
        var info = ServerFileInfo()
        info.nodeID = 2
        info.parentDirectoryID = 1
        info.isDirectory = true
        info.name = name
        info.attributes = Self.attributes(at: rootPath)
        info.creationDate = Self.storedCreationDate(at: rootPath) ?? createdAtAFP
        if let attrs = try? FileManager.default.attributesOfItem(atPath: rootPath),
           let mod = attrs[.modificationDate] as? Date {
            info.modificationDate = Self.afpTimestamp(from: mod)
        } else {
            info.modificationDate = createdAtAFP
        }
        if let storedFI = WASIVFSXattr.get(path: rootPath, name: WASIVFSXattr.finderInfo),
           storedFI.count == 32 {
            info.finderInfo = storedFI
        }
        if let storedPD = WASIVFSXattr.get(path: rootPath, name: WASIVFSXattr.proDOSInfo),
           storedPD.count == AFPProDOSInfo.wireLength {
            info.proDOSInfo = storedPD
        } else {
            info.proDOSInfo = AFPProDOSInfo.defaultDirectory.wireData
        }
        if let contents = try? FileManager.default.contentsOfDirectory(atPath: rootPath) {
            info.offspringCount = UInt16(min(Int(UInt16.max), AFPHostName.listed(contents).count))
        }
        return info
    }

    private func buildFileInfo(relativePath: String, parentID: UInt32) throws -> ServerFileInfo {
        let full = fullPath(for: relativePath)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: full, isDirectory: &isDir) else {
            throw AFPVolumeError.objectNotFound
        }

        let attrs = (try? FileManager.default.attributesOfItem(atPath: full)) ?? [:]
        let nodeID = getOrCreateNodeID(for: relativePath)

        var info = ServerFileInfo()
        info.nodeID = nodeID
        info.parentDirectoryID = parentID
        info.isDirectory = isDir.boolValue
        info.name = AFPHostName.macName(Self.lastComponent(of: relativePath))
        info.attributes = Self.attributes(at: full)

        let modDate = (attrs[.modificationDate] as? Date) ?? Date()
        let createDate = (attrs[.creationDate] as? Date) ?? modDate
        info.creationDate = Self.storedCreationDate(at: full) ?? Self.afpTimestamp(from: createDate)
        info.modificationDate = Self.afpTimestamp(from: modDate)

        if let storedFI = WASIVFSXattr.get(path: full, name: WASIVFSXattr.finderInfo),
           storedFI.count == 32 {
            info.finderInfo = storedFI
        }

        if info.isDirectory {
            if let storedPD = WASIVFSXattr.get(path: full, name: WASIVFSXattr.proDOSInfo),
               storedPD.count == AFPProDOSInfo.wireLength {
                info.proDOSInfo = storedPD
            } else {
                info.proDOSInfo = AFPProDOSInfo.defaultDirectory.wireData
            }
            if let contents = try? FileManager.default.contentsOfDirectory(atPath: full) {
                info.offspringCount = UInt16(min(Int(UInt16.max), AFPHostName.listed(contents).count))
            }
        } else {
            info.dataForkLength = Int64((try? dataForkSize(at: full)) ?? 0)
            info.resourceForkLength = Int64(WASIVFSXattr.size(path: full, name: WASIVFSXattr.resourceFork) ?? 0)
            if let storedPD = WASIVFSXattr.get(path: full, name: WASIVFSXattr.proDOSInfo),
               storedPD.count == AFPProDOSInfo.wireLength {
                info.proDOSInfo = storedPD
            } else {
                info.proDOSInfo = AFPProDOSInfo.derivedFromFinderInfo(info.finderInfo).wireData
            }
        }

        return info
    }

    private func computeUsedBytes(at dirPath: String) -> UInt64 {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dirPath) else {
            return 0
        }
        var total: UInt64 = 0
        for entry in entries {
            let child = "\(dirPath)/\(entry)"
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: child, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                total &+= computeUsedBytes(at: child)
            } else {
                if let sz = try? dataForkSize(at: child) {
                    total &+= UInt64(max(0, sz))
                }
                if let rsz = WASIVFSXattr.size(path: child, name: WASIVFSXattr.resourceFork) {
                    total &+= UInt64(max(0, rsz))
                }
            }
        }
        return total
    }

    /// The folder of a new item, and its name. The server passes one Mac name at a time, in which "/" is
    /// an ordinary character (*Inside AppleTalk, 2nd Ed.*, Ch. 13, "Pathnames").
    private func resolveParentAndLeaf(directoryID: UInt32, rawPath: String) throws -> (dirRel: String, macLeaf: String) {
        guard let baseRel = nodeIDToPath[directoryID] else {
            throw AFPVolumeError.dirNotFound
        }
        guard !rawPath.isEmpty else { throw AFPVolumeError(.paramErr, "empty name") }
        var parentIsDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: fullPath(for: baseRel), isDirectory: &parentIsDir),
              parentIsDir.boolValue else {
            throw AFPVolumeError.dirNotFound
        }
        return (baseRel, rawPath)
    }

    /// The host path of the item named `path` in a folder, or of the folder itself when `path` is empty.
    /// Names match without regard to case, as MacRoman `FastRelString` does.
    private func resolveExistingPath(directoryID: UInt32, path: String) throws -> String {
        guard let baseRel = nodeIDToPath[directoryID] else {
            throw AFPVolumeError.dirNotFound
        }
        guard !path.isEmpty else { return baseRel }
        let direct = Self.join(baseRel, try AFPHostName.element(path))
        if FileManager.default.fileExists(atPath: fullPath(for: direct)) { return direct }
        if let matched = findMatchingChild(in: baseRel, macName: path) { return Self.join(baseRel, matched) }
        // AFP 2.x clients get `name#ID.ext` for a name they can't show (`AFPLongNameMangler`).
        let mangled = AFPLongNameMangler.nodeID(forMangledName: path) { nodeID in
            guard let candidate = nodeIDToPath[nodeID], !candidate.isEmpty,
                  Self.parentRelativePath(of: candidate) == baseRel,
                  FileManager.default.fileExists(atPath: fullPath(for: candidate)) else { return nil }
            return AFPHostName.macName(Self.lastComponent(of: candidate))
        }
        return mangled.flatMap { nodeIDToPath[$0] } ?? direct
    }

    private func findMatchingChild(in dirRel: String, macName: String) -> String? {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: fullPath(for: dirRel)) else {
            return nil
        }
        for entry in AFPHostName.listed(entries) {
            if MacRomanFastRelString.equal(AFPHostName.macName(entry), macName) {
                return entry
            }
        }
        return nil
    }

    private func getOrCreateNodeID(for relativePath: String) -> UInt32 {
        let key = Self.foldedPathKey(relativePath)
        if let existing = pathToNodeID[key] {
            nodeIDToPath[existing] = relativePath
            return existing
        }
        let id = nextNodeID
        nextNodeID += 1
        pathToNodeID[key] = id
        nodeIDToPath[id] = relativePath
        return id
    }

    private func remapMovedNodeIDs(from oldRel: String, to newRel: String) {
        for (openID, path) in openForkPaths where path == oldRel || path.hasPrefix(oldRel + "/") {
            openForkPaths[openID] = newRel + path.dropFirst(oldRel.count)
        }
        let snapshot = nodeIDToPath
        for (nodeID, oldPath) in snapshot where oldPath == oldRel || oldPath.hasPrefix(oldRel + "/") {
            let moved = newRel + oldPath.dropFirst(oldRel.count)
            let oldKey = Self.foldedPathKey(oldPath)
            let newKey = Self.foldedPathKey(moved)
            pathToNodeID.removeValue(forKey: oldKey)
            pathToNodeID[newKey] = nodeID
            nodeIDToPath[nodeID] = moved
        }
    }

    private static func join(_ directory: String, _ name: String) -> String {
        directory.isEmpty ? name : "\(directory)/\(name)"
    }

    private static func parentRelativePath(of relativePath: String) -> String {
        guard let idx = relativePath.lastIndex(of: "/") else { return "" }
        return String(relativePath[..<idx])
    }

    private static func lastComponent(of relativePath: String) -> String {
        guard let idx = relativePath.lastIndex(of: "/") else { return relativePath }
        return String(relativePath[relativePath.index(after: idx)...])
    }

    private static func foldedPathKey(_ relativePath: String) -> [UInt8] {
        guard !relativePath.isEmpty else { return [] }
        var key: [UInt8] = []
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        for (idx, part) in parts.enumerated() {
            if idx > 0 { key.append(0x00) }
            key.append(contentsOf: MacRomanFastRelString.foldKey(AFPHostName.macName(String(part))))
        }
        return key
    }

    private static func afpTimestamp(from date: Date) -> UInt32 {
        let afpEpoch: TimeInterval = 946_684_800 // Jan 1, 2000 UTC
        return UInt32(bitPattern: Int32(clamping: Int64(date.timeIntervalSince1970 - afpEpoch)))
    }

    private static func dateFromAFPTimestamp(_ timestamp: UInt32) -> Date {
        let afpEpoch: TimeInterval = 946_684_800 // Jan 1, 2000 UTC
        return Date(timeIntervalSince1970: afpEpoch + TimeInterval(Int32(bitPattern: timestamp)))
    }
}

#endif
