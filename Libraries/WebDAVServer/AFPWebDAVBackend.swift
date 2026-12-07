// AFPWebDAVBackend.swift
// WebDAVServer
//
// WebDAV backend that proxies to an AFP server
// Exposes all AFP volumes at the WebDAV root

import Foundation
import Logging
import AFPProtocol
import Shared
import Utilities

/// Parsed WebDAV path with volume information
private struct VolumePath {
    let volumeName: String?      // nil for root path
    let pathWithinVolume: String // path within the volume (empty for volume root)
    let isRoot: Bool             // true if this is the server root (list of volumes)
    let isVolumeRoot: Bool       // true if this is a volume root

    init(_ webdavPath: String) {
        let p = WebDAVPath(webdavPath)
        let components = p.components

        if components.isEmpty {
            self.volumeName = nil
            self.pathWithinVolume = ""
            self.isRoot = true
            self.isVolumeRoot = false
        } else {
            self.volumeName = components[0]
            self.pathWithinVolume = components.dropFirst().joined(separator: "/")
            self.isRoot = false
            self.isVolumeRoot = components.count == 1
        }
    }
}

/// WebDAV backend that proxies operations to an AFP server
/// Exposes all AFP volumes at the WebDAV root
public actor AFPWebDAVBackend: WebDAVBackend {
    private let logger = Logger(label: "com.codebutler.aftertalk.webdav.afp")

    private let client: AFPClient
    private var isConnected = false

    /// Read-only mode: when true, write operations return forbidden
    private let readOnly: Bool

    /// Helper for AppleDouble operations with caching
    private let appleDoubleHelper: AppleDoubleHelper

    // Track open volumes: volume name -> volume ID
    private var openVolumes: [String: UInt16] = [:]

    // Coalesce concurrent connect / openVolume operations across actor suspension points
    private var inFlightConnect: Task<Void, Error>?
    private var inFlightVolumeOpens: [String: Task<UInt16, Error>] = [:]

    // Bounded directory ID cache: "VolumeName/path/to/dir" -> (dirID, timestamp)
    private var dirIDCache: [String: (dirID: UInt32, timestamp: Date)] = [:]
    private let dirIDCacheTTL: TimeInterval = 60
    private let dirIDCacheMaxEntries: Int = 2048

    // Credentials used for the current session (validated in constant time on subsequent requests)
    private var authenticatedUsername: String?
    private var authenticatedPassword: String?

    public init(client: AFPClient, readOnly: Bool = false) {
        self.client = client
        self.readOnly = readOnly
        self.appleDoubleHelper = AppleDoubleHelper(
            client: client,
            cacheTTL: 60,
            logger: Logger(label: "com.codebutler.aftertalk.webdav.appledouble")
        )
    }

    /// Check if the backend is connected
    public var connected: Bool {
        isConnected
    }

    /// Connect to the AFP server and authenticate (cleans up transport on login failure)
    public func connect(username: String?, password: String?) async throws {
        try await client.connect()

        do {
            if let username = username, let password = password {
                try await client.login(username: username, password: password)
            } else {
                try await client.loginGuest()
            }

            if readOnly {
                await client.setReadOnly(true)
            }
        } catch {
            // Disconnect cleanly on login failure so the transport is not left half-open
            await client.disconnect()
            isConnected = false
            authenticatedUsername = nil
            authenticatedPassword = nil
            throw error
        }

        isConnected = true
        authenticatedUsername = username
        authenticatedPassword = password
        logger.info("Connected to AFP server\(readOnly ? " [read-only]" : "")")
    }

    /// Reset connection state after a session drop so future requests can reconnect cleanly
    private func resetConnectionState() {
        isConnected = false
        openVolumes.removeAll()
        inFlightVolumeOpens.removeAll()
        dirIDCache.removeAll()
    }

    private func handlePossibleConnectionError(_ error: Error) {
        if let afpError = error as? AFPError {
            switch afpError {
            case .notConnected, .connectionFailed:
                resetConnectionState()
            case .afpError(let code, _):
                if AFPErrorMapper.isSessionError(code) {
                    resetConnectionState()
                }
            default:
                break
            }
        }
    }

    /// Open a volume if not already open, coalescing concurrent opens for the same volume
    private func ensureVolumeOpen(_ volumeName: String) async throws -> UInt16 {
        if let volumeID = openVolumes[volumeName] {
            return volumeID
        }
        if let existingTask = inFlightVolumeOpens[volumeName] {
            return try await existingTask.value
        }

        let task = Task<UInt16, Error> {
            try await self.client.openVolume(name: volumeName)
        }
        inFlightVolumeOpens[volumeName] = task
        defer { inFlightVolumeOpens.removeValue(forKey: volumeName) }

        do {
            let volumeID = try await task.value
            openVolumes[volumeName] = volumeID
            return volumeID
        } catch {
            handlePossibleConnectionError(error)
            throw error
        }
    }

    /// Get list of available volumes
    private func getVolumeList() async throws -> [(name: String, hasPassword: Bool)] {
        do {
            return try await client.getVolumes()
        } catch {
            handlePossibleConnectionError(error)
            throw error
        }
    }

    /// Ensure connected with the given credentials (constant-time comparison + concurrent connect coalescing)
    public func ensureConnected(username: String, password: String) async throws {
        let normalizedUsername: String? = username.isEmpty ? nil : username
        let normalizedPassword: String? = password.isEmpty ? nil : password

        if let task = inFlightConnect {
            try await task.value
        }

        if isConnected {
            guard constantTimeOptionalEqual(authenticatedUsername, normalizedUsername) &&
                  constantTimeOptionalEqual(authenticatedPassword, normalizedPassword) else {
                logger.warning("Credential mismatch for WebDAV user")
                throw WebDAVError.unauthorized
            }
            return
        }

        let connectTask = Task<Void, Error> {
            try await self.connect(username: normalizedUsername, password: normalizedPassword)
        }
        inFlightConnect = connectTask
        defer { inFlightConnect = nil }

        try await connectTask.value
    }

    private nonisolated func constantTimeOptionalEqual(_ a: String?, _ b: String?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case (let lhs?, let rhs?):
            let aBytes = Array(lhs.utf8)
            let bBytes = Array(rhs.utf8)
            let maxLen = max(aBytes.count, bBytes.count)
            var diff: UInt8 = (aBytes.count == bBytes.count) ? 0 : 1
            for i in 0..<maxLen {
                let x = i < aBytes.count ? aBytes[i] : 0
                let y = i < bBytes.count ? bBytes[i] : 0
                diff |= (x ^ y)
            }
            return diff == 0
        default:
            return false
        }
    }

    /// Run a body with an open AFP fork and ALWAYS await flush/close on both success and failure
    private func withOpenFork<T>(
        volumeID: UInt16,
        directoryID: UInt32,
        filename: String,
        resourceFork: Bool,
        accessMode: ForkAccessMode,
        flushOnClose: Bool,
        body: (UInt16) async throws -> T
    ) async throws -> T {
        let forkRef: UInt16
        do {
            forkRef = try await client.openFork(
                volumeID: volumeID,
                directoryID: directoryID,
                path: filename,
                resourceFork: resourceFork,
                accessMode: accessMode
            )
        } catch {
            handlePossibleConnectionError(error)
            throw error
        }

        do {
            let result = try await body(forkRef)
            if flushOnClose {
                try? await client.flushFork(forkRef)
            }
            try? await client.closeFork(forkRef)
            return result
        } catch {
            if flushOnClose {
                try? await client.flushFork(forkRef)
            }
            try? await client.closeFork(forkRef)
            handlePossibleConnectionError(error)
            throw error
        }
    }

    private func invalidateDirectoryCache(volumeName: String, pathWithinVolume: String) {
        let prefix = pathWithinVolume.isEmpty ? "\(volumeName)/" : "\(volumeName)/\(pathWithinVolume)"
        let childPrefix = prefix.hasSuffix("/") ? prefix : "\(prefix)/"
        dirIDCache = dirIDCache.filter { key, _ in
            key != prefix && !key.hasPrefix(childPrefix)
        }
    }

    private func cacheDirID(key: String, dirID: UInt32) {
        let now = Date()
        if dirIDCache.count >= dirIDCacheMaxEntries {
            dirIDCache = dirIDCache.filter { now.timeIntervalSince($0.value.timestamp) < dirIDCacheTTL }
            if dirIDCache.count >= dirIDCacheMaxEntries {
                let overflow = dirIDCache.count - dirIDCacheMaxEntries + 1
                let oldest = dirIDCache.sorted { $0.value.timestamp < $1.value.timestamp }.prefix(overflow).map(\.key)
                for k in oldest { dirIDCache.removeValue(forKey: k) }
            }
        }
        dirIDCache[key] = (dirID: dirID, timestamp: now)
    }

    // MARK: - WebDAVBackend Protocol

    public func getInfo(path: String) async throws -> WebDAVFileInfo {
        let vp = VolumePath(path)

        if vp.isRoot {
            return WebDAVFileInfo(
                href: path,
                displayName: "",
                isDirectory: true,
                size: 0,
                modificationDate: Date(),
                creationDate: Date(),
                etag: "root"
            )
        }

        guard let volumeName = vp.volumeName else {
            throw WebDAVError.notFound
        }

        // Validate that the requested volume actually exists instead of returning a fake 200 OK
        if vp.isVolumeRoot {
            do {
                _ = try await ensureVolumeOpen(volumeName)
            } catch let error as AFPError {
                if error.isNotFound {
                    throw WebDAVError.notFound
                }
                if case .afpError(let code, _) = error, code == -5019 {
                    throw WebDAVError.notFound
                }
                throw error
            }
            return WebDAVFileInfo(
                href: path,
                displayName: volumeName,
                isDirectory: true,
                size: 0,
                modificationDate: Date(),
                creationDate: Date(),
                etag: "vol-\(volumeName)"
            )
        }

        let p = WebDAVPath(path)
        if p.isAppleDouble {
            let realVP = VolumePath(p.realFilePath)
            guard let realVolName = realVP.volumeName else {
                throw WebDAVError.notFound
            }

            let realVolID = try await ensureVolumeOpen(realVolName)
            let (dirID, resolvedFilename) = try await resolvePath(realVP.pathWithinVolume, volumeName: realVolName)
            let info = try await client.getFileDirParams(volumeID: realVolID, directoryID: dirID, path: resolvedFilename)

            if !hasMetadata(info) {
                throw WebDAVError.notFound
            }

            return synthesizeAppleDoubleInfo(from: info, href: path)
        }

        let volumeID = try await ensureVolumeOpen(volumeName)
        let (dirID, filename) = try await resolvePath(vp.pathWithinVolume, volumeName: volumeName)
        let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
        return mapAFPToWebDAV(info, href: path)
    }

    public func readFile(path: String) async throws -> Data {
        let p = WebDAVPath(path)
        let vp = VolumePath(path)

        guard let volumeName = vp.volumeName else {
            throw WebDAVError.badRequest
        }

        let volumeID = try await ensureVolumeOpen(volumeName)

        if p.isAppleDouble {
            let realVP = VolumePath(p.realFilePath)
            guard let realVolName = realVP.volumeName else {
                throw WebDAVError.notFound
            }
            return try await readAppleDouble(volumeName: realVolName, afpPath: realVP.pathWithinVolume)
        }

        let (dirID, filename) = try await resolvePath(vp.pathWithinVolume, volumeName: volumeName)
        let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)

        guard !info.isDirectory else {
            throw WebDAVError.badRequest
        }
        guard info.dataForkLength <= Int64(Int32.max) else {
            throw WebDAVError.badRequest
        }
        if info.dataForkLength == 0 {
            return Data()
        }

        return try await withOpenFork(
            volumeID: volumeID,
            directoryID: dirID,
            filename: filename,
            resourceFork: false,
            accessMode: .read,
            flushOnClose: false
        ) { forkRef in
            try await client.read(forkRefNum: forkRef, offset: 0, length: Int32(info.dataForkLength))
        }
    }

    public func readFileRange(path: String, start: Int, end: Int) async throws -> Data {
        guard start >= 0, end >= start else {
            throw WebDAVError.badRequest
        }

        let p = WebDAVPath(path)
        let vp = VolumePath(path)

        guard let volumeName = vp.volumeName else {
            throw WebDAVError.badRequest
        }

        let volumeID = try await ensureVolumeOpen(volumeName)

        if p.isAppleDouble {
            let realVP = VolumePath(p.realFilePath)
            guard let realVolName = realVP.volumeName else {
                throw WebDAVError.notFound
            }
            let data = try await readAppleDouble(volumeName: realVolName, afpPath: realVP.pathWithinVolume)
            guard start < data.count else { return Data() }
            let actualEnd = min(end, data.count - 1)
            return Data(data[start...actualEnd])
        }

        let (dirID, filename) = try await resolvePath(vp.pathWithinVolume, volumeName: volumeName)
        let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)

        guard !info.isDirectory else {
            throw WebDAVError.badRequest
        }

        let fileSize = Int(clamping: info.dataForkLength)
        guard start < fileSize else { return Data() }
        let actualEnd = min(end, fileSize - 1)
        let bytesToRead = actualEnd - start + 1

        guard start <= Int(Int32.max), bytesToRead <= Int(Int32.max), start + bytesToRead <= Int(Int32.max) else {
            throw WebDAVError.badRequest
        }

        return try await withOpenFork(
            volumeID: volumeID,
            directoryID: dirID,
            filename: filename,
            resourceFork: false,
            accessMode: .read,
            flushOnClose: false
        ) { forkRef in
            try await client.read(forkRefNum: forkRef, offset: Int32(start), length: Int32(bytesToRead))
        }
    }

    public func writeFile(path: String, data: Data) async throws -> Bool {
        guard !readOnly else { throw WebDAVError.forbidden }
        guard data.count <= Int(Int32.max) else { throw WebDAVError.payloadTooLarge }

        let p = WebDAVPath(path)
        let vp = VolumePath(path)

        guard let volumeName = vp.volumeName, !vp.isVolumeRoot else {
            throw WebDAVError.forbidden
        }

        let volumeID = try await ensureVolumeOpen(volumeName)

        if p.isAppleDouble {
            let realVP = VolumePath(p.realFilePath)
            guard let realVolName = realVP.volumeName else {
                throw WebDAVError.notFound
            }
            try await writeAppleDouble(volumeName: realVolName, afpPath: realVP.pathWithinVolume, data: data)
            return true
        }

        let (dirID, filename) = try await resolvePath(vp.pathWithinVolume, volumeName: volumeName)

        var created = false
        do {
            let existing = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
            if existing.isDirectory {
                throw WebDAVError.methodNotAllowed
            }
        } catch let error as WebDAVError {
            throw error
        } catch let error as AFPError where error.isNotFound {
            try await client.createFile(volumeID: volumeID, directoryID: dirID, name: filename)
            created = true
        }

        try await withOpenFork(
            volumeID: volumeID,
            directoryID: dirID,
            filename: filename,
            resourceFork: false,
            accessMode: .write,
            flushOnClose: true
        ) { forkRef in
            // Truncate fork to exact target length first so overwriting a larger file never leaves trailing stale bytes
            try await client.setForkParams(forkRef, length: Int64(data.count))

            var offset = 0
            let chunkSize = AFPConstants.writeChunkSize
            while offset < data.count {
                let end = min(offset + chunkSize, data.count)
                let sliceStart = data.index(data.startIndex, offsetBy: offset)
                let sliceEnd = data.index(data.startIndex, offsetBy: end)
                _ = try await client.write(forkRefNum: forkRef, offset: Int32(offset), data: Data(data[sliceStart..<sliceEnd]))
                offset = end
            }
        }

        await appleDoubleHelper.invalidateCache(path: vp.pathWithinVolume)
        return created
    }

    public func delete(path: String) async throws {
        guard !readOnly else { throw WebDAVError.forbidden }

        let vp = VolumePath(path)

        guard let volumeName = vp.volumeName, !vp.isVolumeRoot else {
            throw WebDAVError.forbidden
        }

        let volumeID = try await ensureVolumeOpen(volumeName)
        let (dirID, filename) = try await resolvePath(vp.pathWithinVolume, volumeName: volumeName)

        do {
            try await client.delete(volumeID: volumeID, directoryID: dirID, path: filename)
        } catch let error as AFPError {
            if case .afpError(let code, _) = error, code == -5007 {
                // kFPDirNotEmpty: recursively delete contents, then remove the directory itself
                let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
                if info.isDirectory {
                    try await deleteDirectoryRecursive(volumeID: volumeID, directoryID: info.nodeID, depth: 0)
                }
                try await client.delete(volumeID: volumeID, directoryID: dirID, path: filename)
            } else {
                throw error
            }
        }

        invalidateDirectoryCache(volumeName: volumeName, pathWithinVolume: vp.pathWithinVolume)
        await appleDoubleHelper.invalidateCache(path: vp.pathWithinVolume)
    }

    private func deleteDirectoryRecursive(volumeID: UInt16, directoryID: UInt32, depth: Int) async throws {
        guard depth < 64 else {
            throw WebDAVError.internalError("Maximum directory recursion depth exceeded")
        }
        let children = try await client.enumerate(volumeID: volumeID, directoryID: directoryID)
        for child in children {
            if child.isDirectory {
                try await deleteDirectoryRecursive(volumeID: volumeID, directoryID: child.nodeID, depth: depth + 1)
            }
            try await client.delete(volumeID: volumeID, directoryID: directoryID, path: child.name)
        }
    }

    public func createDirectory(path: String) async throws {
        guard !readOnly else { throw WebDAVError.forbidden }

        let vp = VolumePath(path)
        guard let volumeName = vp.volumeName, !vp.isVolumeRoot else {
            throw WebDAVError.forbidden
        }

        let volumeID = try await ensureVolumeOpen(volumeName)
        let (dirID, filename) = try await resolvePath(vp.pathWithinVolume, volumeName: volumeName)
        _ = try await client.createDirectory(volumeID: volumeID, directoryID: dirID, name: filename)
    }

    public func createDirectoryIfNotExists(path: String, overwrite: Bool) async throws -> Bool {
        guard !readOnly else { throw WebDAVError.forbidden }

        let vp = VolumePath(path)
        guard let volumeName = vp.volumeName, !vp.isVolumeRoot else {
            throw WebDAVError.forbidden
        }

        let volumeID = try await ensureVolumeOpen(volumeName)
        let (dirID, filename) = try await resolvePath(vp.pathWithinVolume, volumeName: volumeName)

        do {
            let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
            if info.isDirectory {
                return false
            } else if overwrite {
                try await client.delete(volumeID: volumeID, directoryID: dirID, path: filename)
                _ = try await client.createDirectory(volumeID: volumeID, directoryID: dirID, name: filename)
                invalidateDirectoryCache(volumeName: volumeName, pathWithinVolume: vp.pathWithinVolume)
                return false
            } else {
                throw WebDAVError.preconditionFailed
            }
        } catch let error as AFPError {
            if error.isNotFound {
                _ = try await client.createDirectory(volumeID: volumeID, directoryID: dirID, name: filename)
                return true
            }
            throw error
        }
    }

    public func copy(from: String, to: String, overwrite: Bool) async throws -> Bool {
        guard !readOnly else { throw WebDAVError.forbidden }

        let fromVP = VolumePath(from)
        let toVP = VolumePath(to)
        guard let fromVolume = fromVP.volumeName, !fromVP.isVolumeRoot,
              let toVolume = toVP.volumeName, !toVP.isVolumeRoot else {
            throw WebDAVError.forbidden
        }

        let fromVolID = try await ensureVolumeOpen(fromVolume)
        let toVolID = try await ensureVolumeOpen(toVolume)
        let (fromDirID, fromName) = try await resolvePath(fromVP.pathWithinVolume, volumeName: fromVolume)
        let (toDirID, toName) = try await resolvePath(toVP.pathWithinVolume, volumeName: toVolume)

        let sourceInfo = try await client.getFileDirParams(volumeID: fromVolID, directoryID: fromDirID, path: fromName)

        // Check destination existence and enforce Overwrite: F
        var existed = false
        do {
            let destInfo = try await client.getFileDirParams(volumeID: toVolID, directoryID: toDirID, path: toName)
            if !overwrite {
                throw WebDAVError.preconditionFailed
            }
            existed = true
            if destInfo.isDirectory {
                try await deleteDirectoryRecursive(volumeID: toVolID, directoryID: destInfo.nodeID, depth: 0)
            }
            try await client.delete(volumeID: toVolID, directoryID: toDirID, path: toName)
            invalidateDirectoryCache(volumeName: toVolume, pathWithinVolume: toVP.pathWithinVolume)
        } catch let error as WebDAVError {
            throw error
        } catch let error as AFPError where error.isNotFound {
            existed = false
        }

        try await copyItemRecursive(
            sourceVolumeID: fromVolID,
            sourceDirID: fromDirID,
            sourceInfo: sourceInfo,
            destVolumeID: toVolID,
            destDirID: toDirID,
            destName: toName,
            depth: 0
        )

        await appleDoubleHelper.invalidateCache(path: toVP.pathWithinVolume)
        return !existed
    }

    private func copyItemRecursive(
        sourceVolumeID: UInt16,
        sourceDirID: UInt32,
        sourceInfo: AFPFileInfo,
        destVolumeID: UInt16,
        destDirID: UInt32,
        destName: String,
        depth: Int
    ) async throws {
        guard depth < 64 else {
            throw WebDAVError.internalError("Maximum directory recursion depth exceeded")
        }

        if sourceInfo.isDirectory {
            let newDirID = try await client.createDirectory(volumeID: destVolumeID, directoryID: destDirID, name: destName)
            if let finderInfo = sourceInfo.finderInfo {
                try? await client.setFileDirParams(volumeID: destVolumeID, directoryID: destDirID, path: destName, finderInfo: finderInfo)
            }
            let children = try await client.enumerate(volumeID: sourceVolumeID, directoryID: sourceInfo.nodeID)
            for child in children {
                try await copyItemRecursive(
                    sourceVolumeID: sourceVolumeID,
                    sourceDirID: sourceInfo.nodeID,
                    sourceInfo: child,
                    destVolumeID: destVolumeID,
                    destDirID: newDirID,
                    destName: child.name,
                    depth: depth + 1
                )
            }
            return
        }

        // Copy file: create file, copy data fork, copy resource fork (if present), copy FinderInfo & timestamps
        try await client.createFile(volumeID: destVolumeID, directoryID: destDirID, name: destName)

        if sourceInfo.dataForkLength > 0 && sourceInfo.dataForkLength <= Int64(Int32.max) {
            let data = try await withOpenFork(
                volumeID: sourceVolumeID,
                directoryID: sourceDirID,
                filename: sourceInfo.name,
                resourceFork: false,
                accessMode: .read,
                flushOnClose: false
            ) { forkRef in
                try await client.read(forkRefNum: forkRef, offset: 0, length: Int32(sourceInfo.dataForkLength))
            }

            try await withOpenFork(
                volumeID: destVolumeID,
                directoryID: destDirID,
                filename: destName,
                resourceFork: false,
                accessMode: .write,
                flushOnClose: true
            ) { forkRef in
                var offset = 0
                let chunkSize = AFPConstants.writeChunkSize
                while offset < data.count {
                    let end = min(offset + chunkSize, data.count)
                    _ = try await client.write(forkRefNum: forkRef, offset: Int32(offset), data: Data(data[offset..<end]))
                    offset = end
                }
            }
        }

        if sourceInfo.resourceForkLength > 0 && sourceInfo.resourceForkLength <= Int64(Int32.max) {
            let rsrc = try await withOpenFork(
                volumeID: sourceVolumeID,
                directoryID: sourceDirID,
                filename: sourceInfo.name,
                resourceFork: true,
                accessMode: .read,
                flushOnClose: false
            ) { forkRef in
                try await client.read(forkRefNum: forkRef, offset: 0, length: Int32(sourceInfo.resourceForkLength))
            }

            try await withOpenFork(
                volumeID: destVolumeID,
                directoryID: destDirID,
                filename: destName,
                resourceFork: true,
                accessMode: .write,
                flushOnClose: true
            ) { forkRef in
                var offset = 0
                let chunkSize = AFPConstants.writeChunkSize
                while offset < rsrc.count {
                    let end = min(offset + chunkSize, rsrc.count)
                    _ = try await client.write(forkRefNum: forkRef, offset: Int32(offset), data: Data(rsrc[offset..<end]))
                    offset = end
                }
            }
        }

        if sourceInfo.finderInfo != nil || sourceInfo.creationDate != nil || sourceInfo.modificationDate != nil {
            try? await client.setFileDirParams(
                volumeID: destVolumeID,
                directoryID: destDirID,
                path: destName,
                finderInfo: sourceInfo.finderInfo,
                creationDate: sourceInfo.creationDate,
                modificationDate: sourceInfo.modificationDate
            )
        }
    }

    public func move(from: String, to: String, overwrite: Bool) async throws -> Bool {
        guard !readOnly else { throw WebDAVError.forbidden }

        let fromVP = VolumePath(from)
        let toVP = VolumePath(to)

        guard let fromVolume = fromVP.volumeName, !fromVP.isVolumeRoot,
              let toVolume = toVP.volumeName, !toVP.isVolumeRoot else {
            throw WebDAVError.forbidden
        }

        // Cross-volume moves require recursive copy + delete
        if fromVolume != toVolume {
            let created = try await copy(from: from, to: to, overwrite: overwrite)
            try await delete(path: from)
            return created
        }

        let volumeID = try await ensureVolumeOpen(fromVolume)
        let (fromDirID, fromFilename) = try await resolvePath(fromVP.pathWithinVolume, volumeName: fromVolume)
        let (toDirID, toFilename) = try await resolvePath(toVP.pathWithinVolume, volumeName: toVolume)

        // Prevent same-path or case-only-rename self-deletion (HFS/AFP is case-insensitive!)
        let isSameDirectory = (fromDirID == toDirID)
        let isCaseOnlyRename = isSameDirectory && (fromFilename.caseInsensitiveCompare(toFilename) == .orderedSame)

        if isSameDirectory && fromFilename == toFilename {
            return false
        }

        var created = true
        if !isCaseOnlyRename {
            do {
                let existingDest = try await client.getFileDirParams(volumeID: volumeID, directoryID: toDirID, path: toFilename)
                if !overwrite {
                    throw WebDAVError.preconditionFailed
                }
                if existingDest.isDirectory {
                    try await deleteDirectoryRecursive(volumeID: volumeID, directoryID: existingDest.nodeID, depth: 0)
                }
                try await client.delete(volumeID: volumeID, directoryID: toDirID, path: toFilename)
                created = false
            } catch let error as WebDAVError {
                throw error
            } catch let error as AFPError where error.isNotFound {
                created = true
            }
        }

        if isSameDirectory {
            try await client.rename(volumeID: volumeID, directoryID: fromDirID, oldPath: fromFilename, newName: toFilename)
        } else {
            // Native FPMoveAndRename preserves resource forks, FinderInfo, timestamps, and works on directories!
            try await client.moveAndRename(
                volumeID: volumeID,
                sourceDirectoryID: fromDirID,
                destDirectoryID: toDirID,
                sourcePath: fromFilename,
                destPath: "",
                newName: toFilename
            )
        }

        invalidateDirectoryCache(volumeName: fromVolume, pathWithinVolume: fromVP.pathWithinVolume)
        invalidateDirectoryCache(volumeName: toVolume, pathWithinVolume: toVP.pathWithinVolume)
        await appleDoubleHelper.invalidateCache(path: fromVP.pathWithinVolume)
        await appleDoubleHelper.invalidateCache(path: toVP.pathWithinVolume)
        return created
    }

    public func listProperties(path: String, depth: Int) async throws -> [WebDAVFileInfo] {
        let vp = VolumePath(path)

        if vp.isRoot {
            var results: [WebDAVFileInfo] = []
            results.append(WebDAVFileInfo(
                href: path,
                displayName: "",
                isDirectory: true,
                size: 0,
                modificationDate: Date(),
                creationDate: Date(),
                etag: "root"
            ))

            if depth > 0 {
                let volumes = try await getVolumeList()
                for volume in volumes {
                    let volumeHref = path.hasSuffix("/") ? "\(path)\(volume.name)" : "\(path)/\(volume.name)"
                    results.append(WebDAVFileInfo(
                        href: volumeHref,
                        displayName: volume.name,
                        isDirectory: true,
                        size: 0,
                        modificationDate: Date(),
                        creationDate: Date(),
                        etag: "vol-\(volume.name)"
                    ))
                }
            }
            return results
        }

        guard let volumeName = vp.volumeName else {
            throw WebDAVError.notFound
        }

        let volumeID = try await ensureVolumeOpen(volumeName)

        if vp.isVolumeRoot {
            var results: [WebDAVFileInfo] = []
            results.append(WebDAVFileInfo(
                href: path,
                displayName: volumeName,
                isDirectory: true,
                size: 0,
                modificationDate: Date(),
                creationDate: Date(),
                etag: "vol-\(volumeName)"
            ))

            if depth > 0 {
                let children = try await client.enumerate(volumeID: volumeID, directoryID: 2)
                for child in children {
                    let cleanName = ClassicMacPath.sanitizeFilename(child.name)
                    let childHref = path.hasSuffix("/") ? "\(path)\(cleanName)" : "\(path)/\(cleanName)"
                    results.append(mapAFPToWebDAV(child, href: childHref))
                }
            }
            return results
        }

        let p = WebDAVPath(path)
        if p.isAppleDouble {
            let realVP = VolumePath(p.realFilePath)
            let (dirID, resolvedFilename) = try await resolvePath(realVP.pathWithinVolume, volumeName: volumeName)
            let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: resolvedFilename)

            if !hasMetadata(info) {
                throw WebDAVError.notFound
            }
            return [synthesizeAppleDoubleInfo(from: info, href: path)]
        }

        let (dirID, filename) = try await resolvePath(vp.pathWithinVolume, volumeName: volumeName)
        let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)
        var results = [mapAFPToWebDAV(info, href: path)]

        if depth > 0 && info.isDirectory {
            let children = try await client.enumerate(volumeID: volumeID, directoryID: info.nodeID)
            for child in children {
                let cleanName = ClassicMacPath.sanitizeFilename(child.name)
                let childHref = path.hasSuffix("/") ? "\(path)\(cleanName)" : "\(path)/\(cleanName)"
                results.append(mapAFPToWebDAV(child, href: childHref))
            }
        }

        return results
    }

    // MARK: - AppleDouble Support (delegated to AppleDoubleHelper)

    private func readAppleDouble(volumeName: String, afpPath: String) async throws -> Data {
        let volumeID = try await ensureVolumeOpen(volumeName)
        let (dirID, filename) = try await resolvePath(afpPath, volumeName: volumeName)

        guard let data = try await appleDoubleHelper.readAppleDouble(
            volumeID: volumeID,
            directoryID: dirID,
            filename: filename
        ) else {
            throw WebDAVError.notFound
        }
        return data
    }

    private func writeAppleDouble(volumeName: String, afpPath: String, data: Data) async throws {
        let volumeID = try await ensureVolumeOpen(volumeName)
        let (dirID, filename) = try await resolvePath(afpPath, volumeName: volumeName)

        try await appleDoubleHelper.writeAppleDouble(
            volumeID: volumeID,
            directoryID: dirID,
            filename: filename,
            data: data,
            createIfMissing: true
        )
    }

    // MARK: - Apple Extended Attributes

    public func getAppleExtendedAttribute(path: String, name: String) async throws -> Data? {
        let vp = VolumePath(path)

        guard let volumeName = vp.volumeName, !vp.isRoot, !vp.isVolumeRoot else {
            return nil
        }

        let volumeID = try await ensureVolumeOpen(volumeName)
        let (dirID, filename) = try await resolvePath(vp.pathWithinVolume, volumeName: volumeName)
        let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: dirID, path: filename)

        switch name {
        case "com.apple.FinderInfo":
            return info.finderInfo?.data

        case "com.apple.ResourceFork":
            guard info.resourceForkLength > 0, info.resourceForkLength <= Int64(Int32.max) else { return nil }
            return try await withOpenFork(
                volumeID: volumeID,
                directoryID: dirID,
                filename: filename,
                resourceFork: true,
                accessMode: .read,
                flushOnClose: false
            ) { forkRef in
                try await client.read(forkRefNum: forkRef, offset: 0, length: Int32(info.resourceForkLength))
            }

        default:
            return nil
        }
    }

    public func setAppleExtendedAttribute(path: String, name: String, value: Data) async throws {
        guard !readOnly else { throw WebDAVError.forbidden }

        let vp = VolumePath(path)
        guard let volumeName = vp.volumeName, !vp.isRoot, !vp.isVolumeRoot else {
            throw WebDAVError.forbidden
        }

        let volumeID = try await ensureVolumeOpen(volumeName)
        let (dirID, filename) = try await resolvePath(vp.pathWithinVolume, volumeName: volumeName)

        switch name {
        case "com.apple.FinderInfo":
            guard value.count >= 32 else {
                logger.warning("FinderInfo too short: \(value.count) bytes")
                return
            }
            let finderInfo = FinderInfo(data: value)
            try await client.setFileDirParams(
                volumeID: volumeID,
                directoryID: dirID,
                path: filename,
                finderInfo: finderInfo
            )
            await appleDoubleHelper.invalidateCache(path: vp.pathWithinVolume)

        case "com.apple.ResourceFork":
            guard value.count <= Int(Int32.max) else { throw WebDAVError.payloadTooLarge }
            try await withOpenFork(
                volumeID: volumeID,
                directoryID: dirID,
                filename: filename,
                resourceFork: true,
                accessMode: .write,
                flushOnClose: true
            ) { forkRef in
                // Truncate resource fork first so shrinking never leaves trailing stale bytes
                try await client.setForkParams(forkRef, length: Int64(value.count))

                var offset = 0
                let chunkSize = AFPConstants.writeChunkSize
                while offset < value.count {
                    let end = min(offset + chunkSize, value.count)
                    let sliceStart = value.index(value.startIndex, offsetBy: offset)
                    let sliceEnd = value.index(value.startIndex, offsetBy: end)
                    _ = try await client.write(forkRefNum: forkRef, offset: Int32(offset), data: Data(value[sliceStart..<sliceEnd]))
                    offset = end
                }
            }
            await appleDoubleHelper.invalidateCache(path: vp.pathWithinVolume)

        default:
            logger.warning("Unknown Apple extended attribute: \(name)")
        }
    }

    private nonisolated func synthesizeAppleDoubleInfo(from info: AFPFileInfo, href: String) -> WebDAVFileInfo {
        let finderInfoSize = info.finderInfo?.data.count ?? 32
        let size = AppleDouble.calculatedSize(
            finderInfoLength: finderInfoSize,
            resourceForkLength: info.resourceForkLength
        )

        let modDate = info.modificationDate ?? Date()
        let createDate = info.creationDate ?? Date()

        return WebDAVFileInfo(
            href: href,
            displayName: "._\(ClassicMacPath.sanitizeFilename(info.name))",
            isDirectory: false,
            size: UInt64(size),
            modificationDate: modDate,
            creationDate: createDate,
            etag: "\(info.nodeID)-ad-\(Int(modDate.timeIntervalSince1970))"
        )
    }

    // MARK: - Helpers

    private func resolvePath(_ path: String, volumeName: String) async throws -> (directoryID: UInt32, filename: String) {
        let volumeID = try await ensureVolumeOpen(volumeName)

        if path.isEmpty {
            return (2, "")
        }

        let components = path.split(separator: "/").map(String.init)
        if components.isEmpty {
            return (2, "")
        }

        if components.count == 1 {
            return (2, components[0])
        }

        let parentComponents = Array(components.dropLast())
        let parentPath = parentComponents.joined(separator: "/")
        let cacheKey = "\(volumeName)/\(parentPath)"

        if let cached = dirIDCache[cacheKey],
           Date().timeIntervalSince(cached.timestamp) < dirIDCacheTTL {
            return (cached.dirID, components[components.count - 1])
        }

        var currentDirID: UInt32 = 2
        var pathSoFar = ""

        for component in parentComponents {
            pathSoFar = pathSoFar.isEmpty ? component : "\(pathSoFar)/\(component)"
            let intermediateCacheKey = "\(volumeName)/\(pathSoFar)"

            if let cached = dirIDCache[intermediateCacheKey],
               Date().timeIntervalSince(cached.timestamp) < dirIDCacheTTL {
                currentDirID = cached.dirID
                continue
            }

            let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: currentDirID, path: component)
            guard info.isDirectory else {
                throw WebDAVError.notFound
            }
            currentDirID = info.nodeID
            cacheDirID(key: intermediateCacheKey, dirID: currentDirID)
        }

        return (currentDirID, components[components.count - 1])
    }

    private nonisolated func mapAFPToWebDAV(_ info: AFPFileInfo, href: String) -> WebDAVFileInfo {
        let modDate = info.modificationDate ?? Date()
        let createDate = info.creationDate ?? Date()
        let cleanName = ClassicMacPath.sanitizeFilename(info.name)

        return WebDAVFileInfo(
            href: href,
            displayName: cleanName,
            isDirectory: info.isDirectory,
            size: UInt64(info.dataForkLength),
            modificationDate: modDate,
            creationDate: createDate,
            etag: "\(info.nodeID)-\(Int(modDate.timeIntervalSince1970))"
        )
    }

    private nonisolated func hasMetadata(_ info: AFPFileInfo) -> Bool {
        return ClassicMacPath.hasMetadata(
            finderInfo: info.finderInfo?.data,
            resourceForkLength: info.resourceForkLength
        )
    }
}
