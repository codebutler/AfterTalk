// AFPServerVolume.swift
// AFPServer
//
// Volume abstraction protocol and hardened local filesystem implementation.

import Foundation
import Logging
import AFPProtocol
import Utilities
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Error type for volume operations
public struct AFPVolumeError: Error, Sendable {
    public let resultCode: Int32
    public let message: String

    public init(_ code: AFPResultCode, _ message: String = "") {
        self.resultCode = code.rawValue
        self.message = message
    }

    public static let objectNotFound = AFPVolumeError(.objectNotFound)
    public static let dirNotFound = AFPVolumeError(.dirNotFound)
    public static let objectExists = AFPVolumeError(.objectExists)
    public static let accessDenied = AFPVolumeError(.accessDenied)
    public static let volLocked = AFPVolumeError(.volLocked)
    public static let dirNotEmpty = AFPVolumeError(.dirNotEmpty)
    public static let objectTypeErr = AFPVolumeError(.objectTypeErr)
    public static let paramErr = AFPVolumeError(.paramErr)
}

/// Volume info returned by getVolumeInfo()
public struct VolumeInfo: Sendable {
    public var attributes: UInt16 = 0
    public var creationDate: UInt32 = 0
    public var modificationDate: UInt32 = 0
    public var freeBytes: UInt64 = 0
    public var totalBytes: UInt64 = 0
    public var blockSize: UInt32 = 4096

    public init() {}
}

/// File/directory info for enumeration and getFileDirParams
public struct ServerFileInfo: Sendable {
    public var nodeID: UInt32 = 0
    public var parentDirectoryID: UInt32 = 0
    public var isDirectory: Bool = false
    public var name: String = ""

    public var attributes: UInt16 = 0
    public var creationDate: UInt32 = 0
    public var modificationDate: UInt32 = 0
    public var finderInfo: Data = Data(count: 32)

    public var dataForkLength: Int64 = 0
    public var resourceForkLength: Int64 = 0
    public var offspringCount: UInt16 = 0

    public init() {}
}

/// Protocol for fork handles
public protocol ForkHandle: Sendable {
    func read(offset: Int64, length: Int32) async throws -> Data
    func write(offset: Int64, data: Data) async throws -> Int64
    func getLength() async -> Int64
    func setLength(_ length: Int64) async throws
    func close() async throws
}

/// Protocol for AFP volume backends
public protocol AFPServerVolume: Sendable {
    var name: String { get }
    var volumeID: UInt16 { get }
    var isReadOnly: Bool { get }

    func getVolumeInfo() async -> VolumeInfo
    func enumerate(directoryID: UInt32, path: String) async throws -> [ServerFileInfo]
    func getFileDirParams(directoryID: UInt32, path: String) async throws -> ServerFileInfo
    func createFile(directoryID: UInt32, name: String, hardCreate: Bool) async throws
    func createDirectory(directoryID: UInt32, name: String) async throws -> UInt32
    func delete(directoryID: UInt32, path: String) async throws
    func rename(directoryID: UInt32, oldPath: String, newName: String) async throws
    func openFork(directoryID: UInt32, path: String, resourceFork: Bool, accessMode: UInt16) async throws -> ForkHandle
}

public extension AFPServerVolume {
    func createFile(directoryID: UInt32, name: String) async throws {
        try await createFile(directoryID: directoryID, name: name, hardCreate: false)
    }
}

// MARK: - Local Filesystem Volume

/// Local filesystem volume implementation with strict root/symlink containment
public actor LocalFilesystemVolume: AFPServerVolume {
    private let logger = Logger(label: "com.codebutler.aftertalk.volume")

    public nonisolated let name: String
    public nonisolated let volumeID: UInt16
    public nonisolated let rootPath: URL
    public nonisolated let isReadOnly: Bool

    // Canonicalized root path string (without trailing slash unless "/")
    private let canonicalRootPath: String

    // Node ID tracking
    private var pathToNodeID: [String: UInt32] = [:]
    private var nodeIDToPath: [UInt32: String] = [:]
    private var nextNodeID: UInt32 = 3  // 2 is root

    public init(name: String, volumeID: UInt16, rootPath: URL, readOnly: Bool = false) {
        self.name = name
        self.volumeID = volumeID
        let canonical = rootPath.standardizedFileURL.resolvingSymlinksInPath()
        self.rootPath = canonical
        let p = canonical.path
        self.canonicalRootPath = (p.count > 1 && p.hasSuffix("/")) ? String(p.dropLast()) : p
        self.isReadOnly = readOnly

        // Root directory is always nodeID 2
        pathToNodeID[""] = 2
        nodeIDToPath[2] = ""
    }

    public func getVolumeInfo() async -> VolumeInfo {
        var info = VolumeInfo()

        #if canImport(Darwin)
        do {
            let resourceValues = try rootPath.resourceValues(forKeys: [
                .volumeTotalCapacityKey,
                .volumeAvailableCapacityKey,
                .volumeCreationDateKey
            ])

            info.totalBytes = UInt64(max(0, resourceValues.volumeTotalCapacity ?? 0))
            info.freeBytes = UInt64(max(0, resourceValues.volumeAvailableCapacity ?? 0))

            if let created = resourceValues.volumeCreationDate {
                info.creationDate = afpTimestamp(from: created)
            }
        } catch {
            logger.error("Failed to get volume info: \(error)")
        }
        #else
        var fsStat = statvfs()
        if statvfs(canonicalRootPath, &fsStat) == 0 {
            let frsize = UInt64(fsStat.f_frsize)
            info.totalBytes = UInt64(fsStat.f_blocks) * frsize
            info.freeBytes = UInt64(fsStat.f_bavail) * frsize
            if fsStat.f_bsize > 0 {
                info.blockSize = UInt32(clamping: fsStat.f_bsize)
            }
        }
        #endif

        info.modificationDate = afpTimestamp(from: Date())
        if isReadOnly {
            info.attributes |= 0x0001  // ReadOnly bit
        }

        return info
    }

    public func enumerate(directoryID: UInt32, path: String) async throws -> [ServerFileInfo] {
        let (dirPath, fullPath) = try resolveExistingURL(directoryID: directoryID, path: path)

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: fullPath.path, isDirectory: &isDir), isDir.boolValue else {
            throw AFPVolumeError.dirNotFound
        }

        let contents: [URL]
        do {
            contents = try FileManager.default.contentsOfDirectory(
                at: fullPath,
                includingPropertiesForKeys: [
                    .isDirectoryKey, .fileSizeKey, .creationDateKey,
                    .contentModificationDateKey, .isSymbolicLinkKey
                ]
            )
        } catch {
            throw AFPVolumeError(.miscErr, "Failed to enumerate: \(error)")
        }

        let parentNodeID = getOrCreateNodeID(for: dirPath)

        return try contents.compactMap { url -> ServerFileInfo? in
            let fileName = url.lastPathComponent
            if fileName.hasPrefix(".") { return nil }
            // Exclude symlinks that escape the volume root
            let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
            guard isWithinRoot(resolved.path) else { return nil }

            return try buildFileInfo(for: resolved, displayName: fileName, parentID: parentNodeID, basePath: dirPath)
        }
    }

    public func getFileDirParams(directoryID: UInt32, path: String) async throws -> ServerFileInfo {
        // Root directory check:
        // - directoryID == 1 (parent of volume root) with empty path or volume name (Classic Mac OS 7 quirk)
        // - directoryID == 2 (volume root) with empty path
        let isRoot = (directoryID == 1 && (path.isEmpty || path == name)) ||
                     (directoryID == 2 && path.isEmpty)

        if isRoot {
            var info = ServerFileInfo()
            info.nodeID = 2
            info.parentDirectoryID = 1
            info.isDirectory = true
            info.name = name
            let attrs = try? FileManager.default.attributesOfItem(atPath: canonicalRootPath)
            let created = (attrs?[.creationDate] as? Date) ?? Date()
            let modified = (attrs?[.modificationDate] as? Date) ?? Date()
            info.creationDate = afpTimestamp(from: created)
            info.modificationDate = afpTimestamp(from: modified)
            if let contents = try? FileManager.default.contentsOfDirectory(atPath: canonicalRootPath) {
                info.offspringCount = UInt16(clamping: contents.filter { !$0.hasPrefix(".") }.count)
            }
            return info
        }

        let (relativePath, fullPath) = try resolveExistingURL(directoryID: directoryID, path: path)

        if relativePath.isEmpty {
            return try await getFileDirParams(directoryID: 2, path: "")
        }

        let parentPath = (relativePath as NSString).deletingLastPathComponent
        let parentNodeID = getOrCreateNodeID(for: parentPath)
        let displayName = (relativePath as NSString).lastPathComponent

        return try buildFileInfo(for: fullPath, displayName: displayName, parentID: parentNodeID, basePath: parentPath)
    }

    public func createFile(directoryID: UInt32, name: String, hardCreate: Bool) async throws {
        if isReadOnly { throw AFPVolumeError.volLocked }

        let (_, fullPath) = try resolveCreationURL(directoryID: directoryID, path: name)

        if FileManager.default.fileExists(atPath: fullPath.path) {
            if !hardCreate {
                throw AFPVolumeError.objectExists
            }
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: fullPath.path, isDirectory: &isDir)
            if isDir.boolValue {
                throw AFPVolumeError.objectTypeErr
            }
            // Hard create overwrites/truncates existing file and removes its AppleDouble sidecar
            guard FileManager.default.createFile(atPath: fullPath.path, contents: Data()) else {
                throw AFPVolumeError(.miscErr, "Failed to overwrite file")
            }
            let sidecar = appleDoubleURL(for: fullPath)
            try? FileManager.default.removeItem(at: sidecar)
            return
        }

        guard FileManager.default.createFile(atPath: fullPath.path, contents: nil) else {
            throw AFPVolumeError(.miscErr, "Failed to create file")
        }

        logger.debug("Created file: \(fullPath.path)")
    }

    public func createDirectory(directoryID: UInt32, name: String) async throws -> UInt32 {
        if isReadOnly { throw AFPVolumeError.volLocked }

        let (relativePath, fullPath) = try resolveCreationURL(directoryID: directoryID, path: name)

        if FileManager.default.fileExists(atPath: fullPath.path) {
            throw AFPVolumeError.objectExists
        }

        do {
            try FileManager.default.createDirectory(at: fullPath, withIntermediateDirectories: false)
        } catch {
            throw AFPVolumeError(.miscErr, "Failed to create directory: \(error)")
        }

        let nodeID = getOrCreateNodeID(for: relativePath)
        logger.debug("Created directory: \(fullPath.path) nodeID=\(nodeID)")
        return nodeID
    }

    public func delete(directoryID: UInt32, path: String) async throws {
        if isReadOnly { throw AFPVolumeError.volLocked }

        let (relativePath, fullPath) = try resolveExistingURL(directoryID: directoryID, path: path)

        // Never allow deleting the volume root!
        guard !relativePath.isEmpty && fullPath.path != canonicalRootPath else {
            throw AFPVolumeError.accessDenied
        }

        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: fullPath.path, isDirectory: &isDir)
        if isDir.boolValue {
            let contents = try? FileManager.default.contentsOfDirectory(atPath: fullPath.path)
            if let contents = contents, !contents.isEmpty {
                throw AFPVolumeError.dirNotEmpty
            }
        }

        do {
            try FileManager.default.removeItem(at: fullPath)
        } catch {
            throw AFPVolumeError(.miscErr, "Failed to delete: \(error)")
        }

        // Remove AppleDouble sidecar if present
        if !isDir.boolValue {
            let sidecar = appleDoubleURL(for: fullPath)
            if FileManager.default.fileExists(atPath: sidecar.path) {
                try? FileManager.default.removeItem(at: sidecar)
            }
        }

        // Purge both pathToNodeID and nodeIDToPath for deleted path & any cached descendants
        removeCachedNodes(under: relativePath)

        logger.debug("Deleted: \(fullPath.path)")
    }

    public func rename(directoryID: UInt32, oldPath: String, newName: String) async throws {
        if isReadOnly { throw AFPVolumeError.volLocked }

        let (relativePath, srcPath) = try resolveExistingURL(directoryID: directoryID, path: oldPath)
        guard !relativePath.isEmpty && srcPath.path != canonicalRootPath else {
            throw AFPVolumeError.accessDenied
        }

        // Validate newName is a single safe filename component
        let cleanNewName = try validateSingleComponent(newName)
        let parentDir = srcPath.deletingLastPathComponent()
        let dstPath = parentDir.appendingPathComponent(cleanNewName).standardizedFileURL
        guard isWithinRoot(dstPath.path) else {
            throw AFPVolumeError.accessDenied
        }

        if FileManager.default.fileExists(atPath: dstPath.path) &&
            srcPath.path.caseInsensitiveCompare(dstPath.path) != .orderedSame {
            throw AFPVolumeError.objectExists
        }

        do {
            try FileManager.default.moveItem(at: srcPath, to: dstPath)
        } catch {
            throw AFPVolumeError(.miscErr, "Failed to rename: \(error)")
        }

        // Move AppleDouble sidecar alongside if present
        let oldSidecar = appleDoubleURL(for: srcPath)
        let newSidecar = appleDoubleURL(for: dstPath)
        if FileManager.default.fileExists(atPath: oldSidecar.path) {
            try? FileManager.default.moveItem(at: oldSidecar, to: newSidecar)
        }

        // Update nodeID cache for item and any cached descendants
        let parentRel = (relativePath as NSString).deletingLastPathComponent
        let newRelativePath = parentRel.isEmpty ? cleanNewName : parentRel + "/" + cleanNewName
        renameCachedNodes(from: relativePath, to: newRelativePath)

        logger.debug("Renamed: \(srcPath.path) -> \(dstPath.path)")
    }

    public func openFork(directoryID: UInt32, path: String, resourceFork: Bool, accessMode: UInt16) async throws -> ForkHandle {
        let (_, fullPath) = try resolveExistingURL(directoryID: directoryID, path: path)

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: fullPath.path, isDirectory: &isDir) else {
            throw AFPVolumeError.objectNotFound
        }
        if isDir.boolValue {
            throw AFPVolumeError.objectTypeErr
        }

        let requestsWrite = (accessMode & 0x0002) != 0
        if requestsWrite && isReadOnly {
            throw AFPVolumeError.volLocked
        }
        let readOnly = isReadOnly || !requestsWrite

        if resourceFork {
            let rsrcURL = appleDoubleURL(for: fullPath)
            return AppleDoubleResourceForkHandle(appleDoubleURL: rsrcURL, readOnly: readOnly)
        }

        return try LocalDataForkHandle(url: fullPath, readOnly: readOnly)
    }

    // MARK: - Path Containment & Validation

    /// Parse AFP path (may contain null `\0` component separators per AFP 2.x spec) into validated components
    private func parsePathComponents(_ rawPath: String) throws -> [String] {
        guard !rawPath.isEmpty else { return [] }
        // AFP multi-component pathnames use '\0' as separator; also split '/' safely
        let segments = rawPath.split(whereSeparator: { $0 == "\0" || $0 == "/" }).map(String.init)
        var result: [String] = []
        result.reserveCapacity(segments.count)
        for seg in segments {
            if seg.isEmpty { continue }
            if seg == "." || seg == ".." {
                throw AFPVolumeError.accessDenied
            }
            result.append(seg)
        }
        return result
    }

    private func validateSingleComponent(_ name: String) throws -> String {
        guard !name.isEmpty,
              !name.contains("/"),
              !name.contains("\0"),
              name != ".",
              name != ".." else {
            throw AFPVolumeError.paramErr
        }
        return name
    }

    private func isWithinRoot(_ candidatePath: String) -> Bool {
        let normalized = (candidatePath.count > 1 && candidatePath.hasSuffix("/"))
            ? String(candidatePath.dropLast())
            : candidatePath
        if normalized == canonicalRootPath { return true }
        let prefix = canonicalRootPath == "/" ? "/" : canonicalRootPath + "/"
        return normalized.hasPrefix(prefix)
    }

    private func resolveBasePath(directoryID: UInt32) throws -> String {
        if directoryID == 1 || directoryID == 2 {
            return ""
        }
        guard let basePath = nodeIDToPath[directoryID] else {
            throw AFPVolumeError.dirNotFound
        }
        return basePath
    }

    /// Resolve a path that must already exist, enforcing symlink containment inside `canonicalRootPath`
    private func resolveExistingURL(directoryID: UInt32, path: String) throws -> (relativePath: String, url: URL) {
        let basePath = try resolveBasePath(directoryID: directoryID)
        let extraComponents = try parsePathComponents(path)

        var components = basePath.isEmpty ? [] : basePath.split(separator: "/").map(String.init)
        components.append(contentsOf: extraComponents)

        let relativePath = components.joined(separator: "/")
        let candidate = relativePath.isEmpty ? rootPath : rootPath.appendingPathComponent(relativePath)
        let standardized = candidate.standardizedFileURL
        guard isWithinRoot(standardized.path) else {
            throw AFPVolumeError.accessDenied
        }
        guard FileManager.default.fileExists(atPath: standardized.path) else {
            throw AFPVolumeError.objectNotFound
        }
        let resolved = standardized.resolvingSymlinksInPath()
        guard isWithinRoot(resolved.path) else {
            throw AFPVolumeError.accessDenied
        }
        return (relativePath, resolved)
    }

    /// Resolve a creation target whose parent must exist inside `canonicalRootPath`
    private func resolveCreationURL(directoryID: UInt32, path: String) throws -> (relativePath: String, url: URL) {
        let basePath = try resolveBasePath(directoryID: directoryID)
        let extraComponents = try parsePathComponents(path)
        guard !extraComponents.isEmpty else {
            throw AFPVolumeError.paramErr
        }

        var components = basePath.isEmpty ? [] : basePath.split(separator: "/").map(String.init)
        components.append(contentsOf: extraComponents)

        let relativePath = components.joined(separator: "/")
        let candidate = rootPath.appendingPathComponent(relativePath).standardizedFileURL
        guard isWithinRoot(candidate.path) else {
            throw AFPVolumeError.accessDenied
        }

        // Verify the parent directory exists and resolves inside canonicalRootPath
        let parentURL = candidate.deletingLastPathComponent()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: parentURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw AFPVolumeError.dirNotFound
        }
        let resolvedParent = parentURL.resolvingSymlinksInPath()
        guard isWithinRoot(resolvedParent.path) else {
            throw AFPVolumeError.accessDenied
        }

        let finalURL = resolvedParent.appendingPathComponent(candidate.lastPathComponent)
        guard isWithinRoot(finalURL.path) else {
            throw AFPVolumeError.accessDenied
        }
        return (relativePath, finalURL)
    }

    private func appleDoubleURL(for fileURL: URL) -> URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("._" + fileURL.lastPathComponent)
    }

    // MARK: - Node ID Cache Management

    private func getOrCreateNodeID(for path: String) -> UInt32 {
        if let existing = pathToNodeID[path] {
            return existing
        }

        let id = nextNodeID
        nextNodeID &+= 1
        if nextNodeID < 3 { nextNodeID = 3 }
        pathToNodeID[path] = id
        nodeIDToPath[id] = path
        return id
    }

    private func removeCachedNodes(under relativePath: String) {
        let prefix = relativePath + "/"
        let keysToRemove = pathToNodeID.keys.filter { $0 == relativePath || $0.hasPrefix(prefix) }
        for key in keysToRemove {
            if let id = pathToNodeID.removeValue(forKey: key) {
                nodeIDToPath.removeValue(forKey: id)
            }
        }
    }

    private func renameCachedNodes(from oldRel: String, to newRel: String) {
        let oldPrefix = oldRel + "/"
        let matching = pathToNodeID.filter { $0.key == oldRel || $0.key.hasPrefix(oldPrefix) }
        for (oldKey, nodeID) in matching {
            pathToNodeID.removeValue(forKey: oldKey)
            let updatedKey: String
            if oldKey == oldRel {
                updatedKey = newRel
            } else {
                updatedKey = newRel + String(oldKey.dropFirst(oldRel.count))
            }
            pathToNodeID[updatedKey] = nodeID
            nodeIDToPath[nodeID] = updatedKey
        }
    }

    private func buildFileInfo(for url: URL, displayName: String, parentID: UInt32, basePath: String) throws -> ServerFileInfo {
        let relativePath = basePath.isEmpty ? displayName : basePath + "/" + displayName
        let nodeID = getOrCreateNodeID(for: relativePath)

        let resourceValues = try url.resourceValues(forKeys: [
            .isDirectoryKey, .fileSizeKey, .creationDateKey,
            .contentModificationDateKey
        ])

        var info = ServerFileInfo()
        info.nodeID = nodeID
        info.parentDirectoryID = parentID
        info.name = displayName
        info.isDirectory = resourceValues.isDirectory ?? false

        if let created = resourceValues.creationDate {
            info.creationDate = afpTimestamp(from: created)
        }
        if let modified = resourceValues.contentModificationDate {
            info.modificationDate = afpTimestamp(from: modified)
        }

        if !info.isDirectory {
            info.dataForkLength = Int64(resourceValues.fileSize ?? 0)

            // Parse AppleDouble sidecar if present for real resource fork length & FinderInfo
            let sidecar = appleDoubleURL(for: url)
            if let adData = try? Data(contentsOf: sidecar),
               let parsed = AppleDouble.parse(adData) {
                info.resourceForkLength = Int64(parsed.resourceFork?.count ?? 0)
                if let fi = parsed.finderInfo, fi.count == 32 {
                    info.finderInfo = fi
                }
            }
        } else {
            if let contents = try? FileManager.default.contentsOfDirectory(atPath: url.path) {
                info.offspringCount = UInt16(clamping: contents.filter { !$0.hasPrefix(".") }.count)
            }
        }

        return info
    }

    private func afpTimestamp(from date: Date) -> UInt32 {
        let afpEpoch: TimeInterval = 946_684_800  // Jan 1, 2000 UTC
        let clamped = max(Double(Int32.min), min(Double(Int32.max), date.timeIntervalSince1970 - afpEpoch))
        return UInt32(bitPattern: Int32(clamped))
    }
}

// MARK: - Local Data Fork Handle

/// Thread-safe data fork handle opened with the proper read/update mode up front
actor LocalDataForkHandle: ForkHandle {
    private let url: URL
    private let readOnly: Bool
    private var fileHandle: FileHandle?

    init(url: URL, readOnly: Bool) throws {
        self.url = url
        self.readOnly = readOnly
        // Open immediately in the correct mode so getLength() / read() never lock us into O_RDONLY before write()!
        if readOnly {
            self.fileHandle = try FileHandle(forReadingFrom: url)
        } else {
            self.fileHandle = try FileHandle(forUpdating: url)
        }
    }

    deinit {
        try? fileHandle?.close()
    }

    func read(offset: Int64, length: Int32) async throws -> Data {
        guard offset >= 0, length >= 0 else {
            throw AFPVolumeError.paramErr
        }
        guard length > 0 else { return Data() }
        guard let handle = fileHandle else {
            throw AFPVolumeError.paramErr
        }
        try handle.seek(toOffset: UInt64(offset))
        return try handle.read(upToCount: Int(length)) ?? Data()
    }

    func write(offset: Int64, data: Data) async throws -> Int64 {
        guard !readOnly else {
            throw AFPVolumeError.accessDenied
        }
        guard offset >= 0 else {
            throw AFPVolumeError.paramErr
        }
        guard let handle = fileHandle else {
            throw AFPVolumeError.paramErr
        }
        try handle.seek(toOffset: UInt64(offset))
        try handle.write(contentsOf: data)
        return offset + Int64(data.count)
    }

    func getLength() async -> Int64 {
        if let handle = fileHandle {
            var st = stat()
            if fstat(handle.fileDescriptor, &st) == 0 {
                return Int64(st.st_size)
            }
        }
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber {
            return size.int64Value
        }
        return 0
    }

    func setLength(_ length: Int64) async throws {
        guard !readOnly else {
            throw AFPVolumeError.accessDenied
        }
        guard length >= 0 else {
            throw AFPVolumeError.paramErr
        }
        guard let handle = fileHandle else {
            throw AFPVolumeError.paramErr
        }
        try handle.truncate(atOffset: UInt64(length))
    }

    func close() async throws {
        if let handle = fileHandle {
            fileHandle = nil
            try handle.close()
        }
    }
}

// MARK: - AppleDouble Resource Fork Handle

/// Resource fork handle backed by a proper AppleDouble (`._filename`) container
actor AppleDoubleResourceForkHandle: ForkHandle {
    private let appleDoubleURL: URL
    private let readOnly: Bool
    private var finderInfo: Data
    private var resourceData: Data
    private var isDirty = false
    private var isClosed = false

    init(appleDoubleURL: URL, readOnly: Bool) {
        self.appleDoubleURL = appleDoubleURL
        self.readOnly = readOnly

        if let raw = try? Data(contentsOf: appleDoubleURL),
           let parsed = AppleDouble.parse(raw) {
            self.finderInfo = parsed.finderInfo ?? Data(count: 32)
            self.resourceData = parsed.resourceFork ?? Data()
        } else {
            self.finderInfo = Data(count: 32)
            self.resourceData = Data()
        }
    }

    func read(offset: Int64, length: Int32) async throws -> Data {
        guard !isClosed else { throw AFPVolumeError.paramErr }
        guard offset >= 0, length >= 0 else { throw AFPVolumeError.paramErr }
        guard length > 0 else { return Data() }

        let start = Int(clamping: offset)
        guard start < resourceData.count else { return Data() }
        let end = min(resourceData.count, start + Int(length))
        return Data(resourceData[start..<end])
    }

    func write(offset: Int64, data: Data) async throws -> Int64 {
        guard !isClosed else { throw AFPVolumeError.paramErr }
        guard !readOnly else { throw AFPVolumeError.accessDenied }
        guard offset >= 0 else { throw AFPVolumeError.paramErr }

        let start = Int(clamping: offset)
        let end = start + data.count
        if end > resourceData.count {
            resourceData.append(Data(count: end - resourceData.count))
        }
        resourceData.replaceSubrange(start..<end, with: data)
        isDirty = true
        try persist()
        return offset + Int64(data.count)
    }

    func getLength() async -> Int64 {
        Int64(resourceData.count)
    }

    func setLength(_ length: Int64) async throws {
        guard !isClosed else { throw AFPVolumeError.paramErr }
        guard !readOnly else { throw AFPVolumeError.accessDenied }
        guard length >= 0 else { throw AFPVolumeError.paramErr }

        let newLen = Int(clamping: length)
        if newLen < resourceData.count {
            resourceData = Data(resourceData.prefix(newLen))
        } else if newLen > resourceData.count {
            resourceData.append(Data(count: newLen - resourceData.count))
        }
        isDirty = true
        try persist()
    }

    func close() async throws {
        guard !isClosed else { return }
        if isDirty && !readOnly {
            try persist()
        }
        isClosed = true
    }

    private func persist() throws {
        let encoded = AppleDouble.build(
            finderInfo: finderInfo.count == 32 ? finderInfo : nil,
            resourceFork: resourceData.isEmpty ? nil : resourceData
        )
        try encoded.write(to: appleDoubleURL, options: .atomic)
        isDirty = false
    }
}
