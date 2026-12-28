// WASIVFSVolume.swift
// AfterTalkGUI
//
// Live WASI VFS-backed `AFPServerVolume` storing the `AfterTalk Shared` volume
// directly as real POSIX files and directories under `/home/aftertalk/Shared/`
// with Classic Mac metadata stored as native VFS extended attributes:
//   - Data fork       -> actual file bytes at `/home/aftertalk/Shared/...`
//   - Resource fork   -> `com.apple.ResourceFork` xattr
//   - FinderInfo      -> `com.apple.FinderInfo` xattr (32 bytes: FInfo/FXInfo or DInfo/DXInfo)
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
import Utilities

// MARK: - Live Volume Metadata Box

/// Thread-safe mutable volume metadata box allowing `AFPServerCore.updateVolume`
/// to rename or toggle read-only mode on `WASIVFSVolume` without recreating the actor.
private final class WASIVFSVolumeMetadata: @unchecked Sendable {
    var name: String
    var isReadOnly: Bool

    init(name: String, isReadOnly: Bool) {
        self.name = name
        self.isReadOnly = isReadOnly
    }
}

// MARK: - WASI VFS Fork Handle

/// Fork handle for `WASIVFSVolume` routing data-fork I/O directly to POSIX files in
/// the WASI VFS and resource-fork I/O to the file's `com.apple.ResourceFork` xattr
/// (*Inside AppleTalk, 2nd Ed.* Ch. 13, pp. 13-118–13-128).
private final class WASIVFSForkHandle: ForkHandle, @unchecked Sendable {
    private let volume: WASIVFSVolume
    private let nodeID: UInt32
    private let isResourceFork: Bool
    private let writable: Bool

    init(volume: WASIVFSVolume, nodeID: UInt32, isResourceFork: Bool, writable: Bool) {
        self.volume = volume
        self.nodeID = nodeID
        self.isResourceFork = isResourceFork
        self.writable = writable
    }

    func read(offset: Int64, length: Int32) async throws -> Data {
        try await volume.readFork(nodeID: nodeID, resourceFork: isResourceFork, offset: offset, length: length)
    }

    func write(offset: Int64, data: Data) async throws -> Int64 {
        guard writable else { throw AFPVolumeError.accessDenied }
        return try await volume.writeFork(nodeID: nodeID, resourceFork: isResourceFork, offset: offset, data: data)
    }

    func getLength() async throws -> Int64 {
        try await volume.forkLength(nodeID: nodeID, resourceFork: isResourceFork)
    }

    func setLength(_ length: Int64) async throws {
        guard writable else { throw AFPVolumeError.accessDenied }
        try await volume.setForkLength(nodeID: nodeID, resourceFork: isResourceFork, length: length)
    }

    func close() async throws {}
}

// MARK: - Legacy Manifest Migration Types

private struct LegacyPersistedNodeMeta: Decodable {
    let id: UInt32
    let parentID: UInt32
    let name: String
    let isDirectory: Bool
    let creationDate: UInt32
    let modificationDate: UInt32
    let attributes: UInt16
    let finderInfoBase64: String
    let hasDataFork: Bool
    let hasResourceFork: Bool
}

private struct LegacyPersistedManifest: Decodable {
    let version: Int?
    let nextNodeID: UInt32?
    let nodes: [LegacyPersistedNodeMeta]
}

// MARK: - WASIVFSVolume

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

    private let legacyMigrationDirectory: String?
    private let createdAtAFP: UInt32

    // Stable AFP CNID (nodeID) table keyed by folded MacRoman path (`FastRelString`).
    // Directory contents, file bytes, and xattrs are ALWAYS read live from the WASI VFS
    // so Ghostty Terminal edits and AFP operations stay bidirectionally synchronized.
    private var pathToNodeID: [[UInt8]: UInt32] = [:]
    private var nodeIDToPath: [UInt32: String] = [:]
    private var attributesCache: [[UInt8]: UInt16] = [:]
    private var nextNodeID: UInt32 = 16

    init(
        name: String,
        volumeID: UInt16 = 1,
        rootPath: String,
        isReadOnly: Bool = false,
        legacyMigrationDirectory: String? = nil
    ) {
        self.metadata = WASIVFSVolumeMetadata(name: name, isReadOnly: isReadOnly)
        self.volumeID = volumeID
        let trimmed = rootPath.hasSuffix("/") && rootPath.count > 1
            ? String(rootPath.dropLast())
            : rootPath
        self.rootPath = trimmed
        self.legacyMigrationDirectory = legacyMigrationDirectory
        self.createdAtAFP = Self.afpTimestamp(from: Date())

        // AFP volume root is always CNID 2 (parent 1; Inside AppleTalk Ch. 13 p. 13-11).
        pathToNodeID[Self.foldedPathKey("")] = 2
        nodeIDToPath[2] = ""
    }

    nonisolated func updateVolumeMetadata(name: String?, isReadOnly: Bool?) {
        if let name { metadata.name = name }
        if let isReadOnly { metadata.isReadOnly = isReadOnly }
    }

    // MARK: - First-Boot Seeding & Legacy Volume Migration

    /// Ensures `rootPath` exists on the WASI VFS and returns `true` only when
    /// initial welcome files should be seeded:
    /// 1. If `rootPath` already exists as a directory, leaves all user files/edits/deletions
    ///    intact and returns `false`.
    /// 2. Else if a legacy `shared-volume/manifest.json` exists, migrates its hierarchy, forks,
    ///    and 32-byte FinderInfo into `rootPath` with native VFS xattrs, deletes the legacy dir,
    ///    and returns `false`.
    /// 3. Otherwise creates `rootPath` and returns `true` so the caller seeds initial files.
    func prepareAndNeedsSeed() -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: rootPath, isDirectory: &isDir), isDir.boolValue {
            return false
        }

        if let legacyDir = legacyMigrationDirectory {
            let legacyManifest = "\(legacyDir)/manifest.json"
            if fm.fileExists(atPath: legacyManifest) {
                let migrated = migrateLegacyManifest(from: legacyDir)
                try? fm.removeItem(atPath: legacyDir)
                if migrated {
                    return false
                }
            }
        }

        try? fm.createDirectory(atPath: rootPath, withIntermediateDirectories: true)
        return true
    }

    /// Migrates a legacy `~/.config/aftertalk/shared-volume/manifest.json` + `forks/<id>.data|rsrc`
    /// volume into real files + VFS xattrs inside `rootPath`.
    private func migrateLegacyManifest(from legacyDir: String) -> Bool {
        let fm = FileManager.default
        let manifestURL = URL(fileURLWithPath: "\(legacyDir)/manifest.json")
        guard let raw = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(LegacyPersistedManifest.self, from: raw),
              !manifest.nodes.isEmpty else {
            return false
        }

        let byID = Dictionary(uniqueKeysWithValues: manifest.nodes.map { ($0.id, $0) })
        guard let rootNode = byID[2] else { return false }

        do {
            try fm.createDirectory(atPath: rootPath, withIntermediateDirectories: true)
        } catch {
            return false
        }

        // Preserve root folder FinderInfo if non-zero.
        if let rootFI = Data(base64Encoded: rootNode.finderInfoBase64),
           rootFI.count == 32,
           rootFI.contains(where: { $0 != 0 }) {
            WASIVFSXattr.set(path: rootPath, name: WASIVFSXattr.finderInfo, value: rootFI)
        }

        // Group children by parentID and walk top-down from root (CNID 2).
        var childrenByParent: [UInt32: [LegacyPersistedNodeMeta]] = [:]
        for node in manifest.nodes where node.id != 2 {
            childrenByParent[node.parentID, default: []].append(node)
        }

        let forksDir = "\(legacyDir)/forks"
        var queue: [(parentID: UInt32, relBase: String)] = [(2, "")]
        var idx = 0
        while idx < queue.count {
            let (parentID, relBase) = queue[idx]
            idx += 1
            let children = (childrenByParent[parentID] ?? []).sorted { $0.id < $1.id }
            for child in children {
                guard let hostLeaf = try? Self.hostElement(child.name) else { continue }
                let relPath = Self.join(relBase, hostLeaf)
                let full = fullPath(for: relPath)
                let fi = Data(base64Encoded: child.finderInfoBase64)

                if child.isDirectory {
                    try? fm.createDirectory(atPath: full, withIntermediateDirectories: true)
                    if let fi, fi.count == 32, fi.contains(where: { $0 != 0 }) {
                        WASIVFSXattr.set(path: full, name: WASIVFSXattr.finderInfo, value: fi)
                    }
                    if child.attributes != 0 {
                        attributesCache[Self.foldedPathKey(relPath)] = child.attributes
                    }
                    let modDate = Self.dateFromAFPTimestamp(child.modificationDate)
                    try? fm.setAttributes([.modificationDate: modDate], ofItemAtPath: full)
                    queue.append((child.id, relPath))
                } else {
                    let dataFork: Data
                    if child.hasDataFork {
                        dataFork = (try? Data(contentsOf: URL(fileURLWithPath: "\(forksDir)/\(child.id).data"))) ?? Data()
                    } else {
                        dataFork = Data()
                    }
                    _ = fm.createFile(atPath: full, contents: dataFork)
                    if let fi, fi.count == 32, fi.contains(where: { $0 != 0 }) {
                        WASIVFSXattr.set(path: full, name: WASIVFSXattr.finderInfo, value: fi)
                    }
                    if child.hasResourceFork,
                       let rsrc = try? Data(contentsOf: URL(fileURLWithPath: "\(forksDir)/\(child.id).rsrc")),
                       !rsrc.isEmpty {
                        WASIVFSXattr.set(path: full, name: WASIVFSXattr.resourceFork, value: rsrc)
                    }
                    if child.attributes != 0 {
                        attributesCache[Self.foldedPathKey(relPath)] = child.attributes
                    }
                    let modDate = Self.dateFromAFPTimestamp(child.modificationDate)
                    try? fm.setAttributes([.modificationDate: modDate], ofItemAtPath: full)
                }
            }
        }
        return true
    }

    // MARK: - Seed & Drop Helpers

    @discardableResult
    func seedFolder(parentID: UInt32, name: String) -> UInt32 {
        let baseRel = nodeIDToPath[parentID] ?? ""
        let hostLeaf = (try? Self.hostElement(name)) ?? name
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
        finderFlags: UInt16 = 0,
        dataFork: Data = Data(),
        resourceFork: Data = Data()
    ) -> UInt32 {
        let baseRel = nodeIDToPath[parentID] ?? ""
        let hostLeaf = (try? Self.hostElement(name)) ?? name
        let rel = Self.join(baseRel, hostLeaf)
        let full = fullPath(for: rel)
        let parentFull = fullPath(for: baseRel)
        try? FileManager.default.createDirectory(atPath: parentFull, withIntermediateDirectories: true)

        _ = FileManager.default.createFile(atPath: full, contents: dataFork)

        var fi = Data(count: 32)
        let typeBytes = Array(fileType.utf8.prefix(4))
        let creatorBytes = Array(creator.utf8.prefix(4))
        for i in 0..<min(4, typeBytes.count) { fi[i] = typeBytes[i] }
        for i in 0..<min(4, creatorBytes.count) { fi[4 + i] = creatorBytes[i] }
        fi[8] = UInt8((finderFlags >> 8) & 0xFF)
        fi[9] = UInt8(finderFlags & 0xFF)
        if fi.contains(where: { $0 != 0 }) {
            WASIVFSXattr.set(path: full, name: WASIVFSXattr.finderInfo, value: fi)
        }
        if !resourceFork.isEmpty {
            WASIVFSXattr.set(path: full, name: WASIVFSXattr.resourceFork, value: resourceFork)
        } else {
            WASIVFSXattr.remove(path: full, name: WASIVFSXattr.resourceFork)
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
        info.totalBytes = 512 * 1024 * 1024 // 512 MB Classic Mac volume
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
        for entry in entries where !entry.hasPrefix(".") {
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

        let isRoot = rel.isEmpty
            || MacRomanFastRelString.equal(rel, Self.hostName(name))
            || MacRomanFastRelString.equal(path, name)
        if isRoot {
            return buildRootInfo()
        }

        let full = fullPath(for: rel)
        guard FileManager.default.fileExists(atPath: full) else {
            throw AFPVolumeError.objectNotFound
        }
        let parentRel = Self.parentRelativePath(of: rel)
        let parentID = getOrCreateNodeID(for: parentRel)
        return try buildFileInfo(relativePath: rel, parentID: parentID)
    }

    func createFile(directoryID: UInt32, name: String) async throws {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        let (dirRel, macLeaf) = try resolveParentAndLeaf(directoryID: directoryID, rawPath: name)
        let hostLeaf = try Self.hostElement(macLeaf)
        let targetRel = Self.join(dirRel, hostLeaf)
        let full = fullPath(for: targetRel)

        if FileManager.default.fileExists(atPath: full)
            || findMatchingChild(in: dirRel, macName: macLeaf) != nil {
            throw AFPVolumeError.objectExists
        }

        guard FileManager.default.createFile(atPath: full, contents: Data()) else {
            throw AFPVolumeError(.miscErr, "Failed to create file")
        }
        _ = getOrCreateNodeID(for: targetRel)
    }

    func createDirectory(directoryID: UInt32, name: String) async throws -> UInt32 {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        let (dirRel, macLeaf) = try resolveParentAndLeaf(directoryID: directoryID, rawPath: name)
        let hostLeaf = try Self.hostElement(macLeaf)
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

        do {
            try FileManager.default.removeItem(atPath: full)
        } catch {
            throw AFPVolumeError(.miscErr, "Failed to delete: \(error)")
        }

        let folded = Self.foldedPathKey(rel)
        if let id = pathToNodeID.removeValue(forKey: folded) {
            nodeIDToPath.removeValue(forKey: id)
        }
        attributesCache.removeValue(forKey: folded)
    }

    func rename(directoryID: UInt32, oldPath: String, newName: String) async throws {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        let rel = try resolveExistingPath(directoryID: directoryID, path: oldPath)
        guard !rel.isEmpty else { throw AFPVolumeError(.cantRename) }

        let newHostLeaf = try Self.hostElement(newName)
        let parentRel = Self.parentRelativePath(of: rel)
        let newRel = Self.join(parentRel, newHostLeaf)
        if rel == newRel { return }

        let oldFull = fullPath(for: rel)
        let newFull = fullPath(for: newRel)
        guard FileManager.default.fileExists(atPath: oldFull) else {
            throw AFPVolumeError.objectNotFound
        }

        // Reject collisions with a different sibling, while allowing case-only renames.
        if let existingSibling = findMatchingChild(in: parentRel, macName: newName),
           Self.join(parentRel, existingSibling) != rel {
            throw AFPVolumeError.objectExists
        }
        if FileManager.default.fileExists(atPath: newFull)
            && !MacRomanFastRelString.equal(Self.macName(Self.lastComponent(of: rel)), newName) {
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
        if let newName, !newName.isEmpty {
            targetMacName = newName
            targetHostLeaf = try Self.hostElement(newName)
        } else {
            targetHostLeaf = Self.lastComponent(of: rel)
            targetMacName = Self.macName(targetHostLeaf)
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

        let foldedKey = Self.foldedPathKey(rel)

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
            var current = attributesCache[foldedKey] ?? 0
            if (params.attributes & 0x8000) != 0 {
                current |= mask
            } else {
                current &= ~mask
            }
            attributesCache[foldedKey] = current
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
        if wantsWrite, let attrs = attributesCache[Self.foldedPathKey(rel)], (attrs & 0x0020) != 0 {
            throw AFPVolumeError(.objectLocked, "WriteInhibit set")
        }

        let nodeID = getOrCreateNodeID(for: rel)
        return WASIVFSForkHandle(volume: self, nodeID: nodeID, isResourceFork: resourceFork, writable: wantsWrite)
    }

    // MARK: - Live Fork I/O (Data Fork = VFS File, Resource Fork = `com.apple.ResourceFork` xattr)

    func readFork(nodeID: UInt32, resourceFork: Bool, offset: Int64, length: Int32) throws -> Data {
        let full = try existingFilePath(for: nodeID)
        let start = Int(max(0, offset))
        let count = Int(max(0, length))

        if resourceFork {
            let fork = WASIVFSXattr.get(path: full, name: WASIVFSXattr.resourceFork) ?? Data()
            guard start < fork.count else { throw AFPVolumeError(.eofErr) }
            let end = min(fork.count, start + count)
            return fork.subdata(in: start..<end)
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

    func writeFork(nodeID: UInt32, resourceFork: Bool, offset: Int64, data: Data) throws -> Int64 {
        let full = try existingFilePath(for: nodeID)
        let start = Int(max(0, offset))
        let end = start + data.count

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
                WASIVFSXattr.set(path: full, name: WASIVFSXattr.resourceFork, value: fork)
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

    func forkLength(nodeID: UInt32, resourceFork: Bool) throws -> Int64 {
        let full = try existingFilePath(for: nodeID)
        if resourceFork {
            return Int64(WASIVFSXattr.size(path: full, name: WASIVFSXattr.resourceFork) ?? 0)
        }
        return Int64(try dataForkSize(at: full))
    }

    func setForkLength(nodeID: UInt32, resourceFork: Bool, length: Int64) throws {
        let full = try existingFilePath(for: nodeID)
        let newLen = Int(max(0, length))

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
                WASIVFSXattr.set(path: full, name: WASIVFSXattr.resourceFork, value: fork)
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

    private func existingFilePath(for nodeID: UInt32) throws -> String {
        guard let rel = nodeIDToPath[nodeID], !rel.isEmpty else {
            throw AFPVolumeError.objectNotFound
        }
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

    private func fullPath(for relativePath: String) -> String {
        relativePath.isEmpty ? rootPath : "\(rootPath)/\(relativePath)"
    }

    private func buildRootInfo() -> ServerFileInfo {
        var info = ServerFileInfo()
        info.nodeID = 2
        info.parentDirectoryID = 1
        info.isDirectory = true
        info.name = name
        let rootKey = Self.foldedPathKey("")
        info.attributes = attributesCache[rootKey] ?? 0
        info.creationDate = createdAtAFP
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
            info.offspringCount = UInt16(min(Int(UInt16.max), contents.filter { !$0.hasPrefix(".") }.count))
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
        let foldedKey = Self.foldedPathKey(relativePath)

        var info = ServerFileInfo()
        info.nodeID = nodeID
        info.parentDirectoryID = parentID
        info.isDirectory = isDir.boolValue
        info.name = Self.macName(Self.lastComponent(of: relativePath))
        info.attributes = attributesCache[foldedKey] ?? 0

        let modDate = (attrs[.modificationDate] as? Date) ?? Date()
        let createDate = (attrs[.creationDate] as? Date) ?? modDate
        info.creationDate = Self.afpTimestamp(from: createDate)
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
                info.offspringCount = UInt16(min(Int(UInt16.max), contents.filter { !$0.hasPrefix(".") }.count))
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

    private func resolveParentAndLeaf(directoryID: UInt32, rawPath: String) throws -> (dirRel: String, macLeaf: String) {
        guard let baseRel = nodeIDToPath[directoryID] else {
            throw AFPVolumeError.dirNotFound
        }
        let parts = rawPath.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        guard let leaf = parts.last, !leaf.isEmpty else {
            throw AFPVolumeError(.paramErr, "empty name")
        }
        var currentRel = baseRel
        for component in parts.dropLast() {
            let hostComp = try Self.hostElement(component)
            let direct = Self.join(currentRel, hostComp)
            if FileManager.default.fileExists(atPath: fullPath(for: direct)) {
                currentRel = direct
            } else if let matched = findMatchingChild(in: currentRel, macName: component) {
                currentRel = Self.join(currentRel, matched)
            } else {
                throw AFPVolumeError.dirNotFound
            }
        }
        var parentIsDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: fullPath(for: currentRel), isDirectory: &parentIsDir),
              parentIsDir.boolValue else {
            throw AFPVolumeError.dirNotFound
        }
        return (currentRel, leaf)
    }

    /// Resolves `(directoryID, path)` against the live WASI VFS using MacRoman `FastRelString`
    /// case-insensitive matching across single- or multi-component `/`-separated paths.
    private func resolveExistingPath(directoryID: UInt32, path: String) throws -> String {
        guard let baseRel = nodeIDToPath[directoryID] else {
            throw AFPVolumeError.dirNotFound
        }
        let parts = path.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        if parts.isEmpty {
            return baseRel
        }
        var currentRel = baseRel
        for component in parts {
            let hostComp = try Self.hostElement(component)
            let direct = Self.join(currentRel, hostComp)
            if FileManager.default.fileExists(atPath: fullPath(for: direct)) {
                currentRel = direct
            } else if let matched = findMatchingChild(in: currentRel, macName: component) {
                currentRel = Self.join(currentRel, matched)
            } else {
                currentRel = direct
            }
        }
        return currentRel
    }

    private func findMatchingChild(in dirRel: String, macName: String) -> String? {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: fullPath(for: dirRel)) else {
            return nil
        }
        for entry in entries where !entry.hasPrefix(".") {
            if MacRomanFastRelString.equal(Self.macName(entry), macName) {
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
        let snapshot = nodeIDToPath
        for (nodeID, oldPath) in snapshot where oldPath == oldRel || oldPath.hasPrefix(oldRel + "/") {
            let moved = newRel + oldPath.dropFirst(oldRel.count)
            let oldKey = Self.foldedPathKey(oldPath)
            let newKey = Self.foldedPathKey(moved)
            pathToNodeID.removeValue(forKey: oldKey)
            pathToNodeID[newKey] = nodeID
            nodeIDToPath[nodeID] = moved
            if let attrs = attributesCache.removeValue(forKey: oldKey) {
                attributesCache[newKey] = attrs
            }
        }
    }

    private static func hostElement(_ macName: String) throws -> String {
        guard !macName.isEmpty,
              macName != ".",
              macName != "..",
              !macName.contains(":"),
              !macName.contains("\0") else {
            throw AFPVolumeError(.paramErr, "bad name")
        }
        return hostName(macName)
    }

    private static func hostName(_ macName: String) -> String {
        String(String.UnicodeScalarView(macName.unicodeScalars.map { $0 == "/" ? ":" : $0 == ":" ? "/" : $0 }))
    }

    private static func macName(_ hostName: String) -> String {
        hostName.isEmpty ? "" : Self.hostName(hostName)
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
            key.append(contentsOf: MacRomanFastRelString.foldKey(macName(String(part))))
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
