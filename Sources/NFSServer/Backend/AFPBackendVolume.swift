// AFPBackendVolume.swift
// NFSServer
//
// NFS backend implementation that proxies to an AFP server

import Foundation
import Logging
import AFPProtocol
import Utilities

/// NFS backend that proxies operations to an AFP server
public actor AFPBackendVolume: NFSBackendVolume {
    private let logger = Logger(label: "com.classicshare.nfs.afp")

    public nonisolated let volumeID: UInt16
    public nonisolated let exportPath: String

    private let client: AFPClient
    private let volumeName: String
    private var afpVolumeID: UInt16 = 0
    private var isConnected = false

    // Cache for node ID to parent mapping (for path resolution)
    private var nodeParentCache: [UInt32: UInt32] = [:]
    private var nodeNameCache: [UInt32: String] = [:]

    // Write verifier (changes on server restart)
    private let writeVerifier: UInt64

    public init(
        volumeID: UInt16,
        exportPath: String,
        client: AFPClient,
        volumeName: String
    ) {
        self.volumeID = volumeID
        self.exportPath = exportPath
        self.client = client
        self.volumeName = volumeName
        self.writeVerifier = UInt64(Date().timeIntervalSince1970)
    }

    /// Connect to the AFP server and open the volume
    public func connect(username: String?, password: String?) async throws {
        try await client.connect()

        if let username = username, let password = password {
            try await client.login(username: username, password: password)
        } else {
            try await client.loginGuest()
        }

        afpVolumeID = try await client.openVolume(name: volumeName)
        isConnected = true
        logger.info("Connected to AFP volume '\(volumeName)' (ID: \(afpVolumeID))")
    }

    // MARK: - NFSBackendVolume Protocol

    public func getAttr(nodeID: UInt32) async throws -> NFS3FileAttr {
        let info = try await getFileInfo(nodeID: nodeID)
        return mapAFPToNFSAttr(info, nodeID: nodeID)
    }

    public func setAttr(nodeID: UInt32, attributes: NFS3SetAttr) async throws -> NFS3WccData {
        // AFP 2.x doesn't support setting most Unix attributes
        // We can only set size via truncation (by closing a fork at a specific offset)
        // For now, just return empty WCC
        logger.debug("setAttr called for nodeID=\(nodeID) - not fully supported")

        let after = try? await getAttr(nodeID: nodeID)
        return NFS3WccData(before: nil, after: after)
    }

    public func lookup(dirNodeID: UInt32, name: String) async throws -> LookupResult {
        logger.debug("lookup: dirNodeID=\(dirNodeID), name='\(name)'")

        let info = try await client.getFileDirParams(
            volumeID: afpVolumeID,
            directoryID: dirNodeID,
            path: name
        )

        // Cache the parent relationship
        nodeParentCache[info.nodeID] = dirNodeID
        nodeNameCache[info.nodeID] = name

        let handle = NFS3FileHandle(volumeID: volumeID, nodeID: info.nodeID)
        let attr = mapAFPToNFSAttr(info, nodeID: info.nodeID)

        // Get parent directory attributes
        let dirInfo = try? await getFileInfo(nodeID: dirNodeID)
        let dirAttr = dirInfo.map { mapAFPToNFSAttr($0, nodeID: dirNodeID) }

        return LookupResult(handle: handle, attributes: attr, dirAttributes: dirAttr)
    }

    public func access(nodeID: UInt32, requested: NFS3AccessBits) async throws -> (NFS3AccessBits, NFS3FileAttr?) {
        let info = try await getFileInfo(nodeID: nodeID)
        let attr = mapAFPToNFSAttr(info, nodeID: nodeID)

        // AFP 2.x doesn't have fine-grained permissions
        // Grant all access for now (the server will enforce actual permissions)
        var granted = requested

        // Check if volume or file is read-only
        if info.attributes.contains(.writeInhibit) {
            granted.remove(.modify)
            granted.remove(.extend)
            granted.remove(.delete)
        }

        return (granted, attr)
    }

    public func readlink(nodeID: UInt32) async throws -> (String, NFS3FileAttr?) {
        // HFS/HFS+ doesn't support symbolic links in Classic Mac OS
        throw NFSBackendError.notSupported
    }

    public func read(nodeID: UInt32, offset: UInt64, count: UInt32) async throws -> ReadResult {
        let (dirID, name) = try await resolveNodePath(nodeID: nodeID)

        // Open the data fork
        let forkRef = try await client.openFork(
            volumeID: afpVolumeID,
            directoryID: dirID,
            path: name,
            resourceFork: false,
            accessMode: .readOnly
        )

        defer {
            Task { try? await client.closeFork(forkRef) }
        }

        // Read the data
        let safeOffset = Int32(truncatingIfNeeded: min(offset, UInt64(Int32.max)))
        let safeCount = Int32(truncatingIfNeeded: min(UInt64(count), UInt64(Int32.max)))
        let data = try await client.read(
            forkRefNum: forkRef,
            offset: safeOffset,
            length: safeCount
        )

        // Check if we hit EOF
        let info = try await getFileInfo(nodeID: nodeID)
        let eof = offset + UInt64(data.count) >= UInt64(info.dataForkLength)

        let attr = mapAFPToNFSAttr(info, nodeID: nodeID)
        return ReadResult(data: data, eof: eof, attributes: attr)
    }

    public func write(nodeID: UInt32, offset: UInt64, data: Data, stable: NFS3WriteStable) async throws -> WriteResult {
        let (dirID, name) = try await resolveNodePath(nodeID: nodeID)

        // Open the data fork for writing
        let forkRef = try await client.openFork(
            volumeID: afpVolumeID,
            directoryID: dirID,
            path: name,
            resourceFork: false,
            accessMode: .readWrite
        )

        defer {
            Task {
                if stable != .unstable {
                    try? await client.flushFork(forkRef)
                }
                try? await client.closeFork(forkRef)
            }
        }

        // Write the data
        let safeWriteOffset = Int32(truncatingIfNeeded: min(offset, UInt64(Int32.max)))
        _ = try await client.write(
            forkRefNum: forkRef,
            offset: safeWriteOffset,
            data: data
        )

        // Get updated attributes
        let info = try await getFileInfo(nodeID: nodeID)
        let attr = mapAFPToNFSAttr(info, nodeID: nodeID)
        let wcc = NFS3WccData(before: nil, after: attr)

        return WriteResult(
            count: UInt32(data.count),
            committed: stable == .unstable ? .unstable : .fileSync,
            verf: writeVerifier,
            wcc: wcc
        )
    }

    public func create(dirNodeID: UInt32, name: String, attributes: NFS3SetAttr, mode: NFS3CreateMode) async throws -> CreateResult {
        logger.debug("create: dirNodeID=\(dirNodeID), name='\(name)'")

        // Create the file
        try await client.createFile(
            volumeID: afpVolumeID,
            directoryID: dirNodeID,
            name: name
        )

        // Get the new file's info
        let info = try await client.getFileDirParams(
            volumeID: afpVolumeID,
            directoryID: dirNodeID,
            path: name
        )

        nodeParentCache[info.nodeID] = dirNodeID
        nodeNameCache[info.nodeID] = name

        let handle = NFS3FileHandle(volumeID: volumeID, nodeID: info.nodeID)
        let attr = mapAFPToNFSAttr(info, nodeID: info.nodeID)

        // Get directory attributes for WCC
        let dirInfo = try? await getFileInfo(nodeID: dirNodeID)
        let dirAttr = dirInfo.map { mapAFPToNFSAttr($0, nodeID: dirNodeID) }
        let wcc = NFS3WccData(before: nil, after: dirAttr)

        return CreateResult(handle: handle, attributes: attr, wcc: wcc)
    }

    public func mkdir(dirNodeID: UInt32, name: String, attributes: NFS3SetAttr) async throws -> CreateResult {
        logger.debug("mkdir: dirNodeID=\(dirNodeID), name='\(name)'")

        let newDirID = try await client.createDirectory(
            volumeID: afpVolumeID,
            directoryID: dirNodeID,
            name: name
        )

        nodeParentCache[newDirID] = dirNodeID
        nodeNameCache[newDirID] = name

        let handle = NFS3FileHandle(volumeID: volumeID, nodeID: newDirID)

        // Get the new directory's attributes
        let info = try await client.getFileDirParams(
            volumeID: afpVolumeID,
            directoryID: dirNodeID,
            path: name
        )
        let attr = mapAFPToNFSAttr(info, nodeID: newDirID)

        // Get parent directory WCC
        let dirInfo = try? await getFileInfo(nodeID: dirNodeID)
        let dirAttr = dirInfo.map { mapAFPToNFSAttr($0, nodeID: dirNodeID) }
        let wcc = NFS3WccData(before: nil, after: dirAttr)

        return CreateResult(handle: handle, attributes: attr, wcc: wcc)
    }

    public func remove(dirNodeID: UInt32, name: String) async throws -> NFS3WccData {
        logger.debug("remove: dirNodeID=\(dirNodeID), name='\(name)'")

        try await client.delete(
            volumeID: afpVolumeID,
            directoryID: dirNodeID,
            path: name
        )

        let dirInfo = try? await getFileInfo(nodeID: dirNodeID)
        let dirAttr = dirInfo.map { mapAFPToNFSAttr($0, nodeID: dirNodeID) }
        return NFS3WccData(before: nil, after: dirAttr)
    }

    public func rmdir(dirNodeID: UInt32, name: String) async throws -> NFS3WccData {
        // AFP uses the same delete command for files and directories
        return try await remove(dirNodeID: dirNodeID, name: name)
    }

    public func rename(fromDirNodeID: UInt32, fromName: String, toDirNodeID: UInt32, toName: String) async throws -> (NFS3WccData, NFS3WccData) {
        logger.debug("rename: from=\(fromDirNodeID)/'\(fromName)' to=\(toDirNodeID)/'\(toName)'")

        if fromDirNodeID == toDirNodeID {
            // Same directory - simple rename
            try await client.rename(
                volumeID: afpVolumeID,
                directoryID: fromDirNodeID,
                oldPath: fromName,
                newName: toName
            )
        } else {
            // Cross-directory move not supported in AFP rename
            // Would need to use MoveAndRename which is more complex
            throw NFSBackendError.notSupported
        }

        let fromDirInfo = try? await getFileInfo(nodeID: fromDirNodeID)
        let fromDirAttr = fromDirInfo.map { mapAFPToNFSAttr($0, nodeID: fromDirNodeID) }
        let fromWcc = NFS3WccData(before: nil, after: fromDirAttr)

        let toWcc: NFS3WccData
        if fromDirNodeID == toDirNodeID {
            toWcc = fromWcc
        } else {
            let toDirInfo = try? await getFileInfo(nodeID: toDirNodeID)
            let toDirAttr = toDirInfo.map { mapAFPToNFSAttr($0, nodeID: toDirNodeID) }
            toWcc = NFS3WccData(before: nil, after: toDirAttr)
        }

        return (fromWcc, toWcc)
    }

    public func readdir(nodeID: UInt32, cookie: UInt64, cookieVerf: UInt64, count: UInt32) async throws -> (ReaddirResult, NFS3FileAttr?, UInt64) {
        logger.debug("readdir: nodeID=\(nodeID), cookie=\(cookie)")

        let items = try await client.enumerate(
            volumeID: afpVolumeID,
            directoryID: nodeID,
            startIndex: UInt16(max(1, cookie))
        )

        var entries: [NFS3DirEntry] = []
        for (index, item) in items.enumerated() {
            let entryCookie = UInt64(cookie) + UInt64(index) + 1
            entries.append(NFS3DirEntry(
                fileID: UInt64(item.nodeID),
                name: item.name,
                cookie: entryCookie
            ))

            // Cache parent relationship
            nodeParentCache[item.nodeID] = nodeID
            nodeNameCache[item.nodeID] = item.name
        }

        let dirInfo = try? await getFileInfo(nodeID: nodeID)
        let dirAttr = dirInfo.map { mapAFPToNFSAttr($0, nodeID: nodeID) }

        // Use a simple verifier based on count
        let verf = UInt64(items.count)

        let eof = items.count < 100  // Our request count
        return (ReaddirResult(entries: entries, eof: eof), dirAttr, verf)
    }

    public func readdirplus(nodeID: UInt32, cookie: UInt64, cookieVerf: UInt64, dirCount: UInt32, maxCount: UInt32) async throws -> (ReaddirPlusResult, NFS3FileAttr?, UInt64) {
        logger.debug("readdirplus: nodeID=\(nodeID), cookie=\(cookie)")

        let items = try await client.enumerate(
            volumeID: afpVolumeID,
            directoryID: nodeID,
            startIndex: UInt16(max(1, cookie))
        )

        var entries: [NFS3DirEntryPlus] = []
        for (index, item) in items.enumerated() {
            let entryCookie = UInt64(cookie) + UInt64(index) + 1
            let attr = mapAFPToNFSAttr(item, nodeID: item.nodeID)
            let handle = NFS3FileHandle(volumeID: volumeID, nodeID: item.nodeID)

            entries.append(NFS3DirEntryPlus(
                fileID: UInt64(item.nodeID),
                name: item.name,
                cookie: entryCookie,
                attributes: attr,
                fileHandle: handle
            ))

            // Cache parent relationship
            nodeParentCache[item.nodeID] = nodeID
            nodeNameCache[item.nodeID] = item.name
        }

        let dirInfo = try? await getFileInfo(nodeID: nodeID)
        let dirAttr = dirInfo.map { mapAFPToNFSAttr($0, nodeID: nodeID) }

        let verf = UInt64(items.count)
        let eof = items.count < 100

        return (ReaddirPlusResult(entries: entries, eof: eof), dirAttr, verf)
    }

    public func fsstat() async throws -> (NFS3FSStats, NFS3FileAttr?) {
        let volInfo = try await client.getVolumeParams(afpVolumeID)

        let stats = NFS3FSStats(
            totalBytes: volInfo.totalBytes,
            freeBytes: volInfo.freeBytes,
            availableBytes: volInfo.freeBytes,
            totalFiles: UInt64.max,  // AFP doesn't track this
            freeFiles: UInt64.max,
            availableFiles: UInt64.max,
            invarsec: 0
        )

        // Get root directory attributes
        let rootInfo = try? await getFileInfo(nodeID: 2)
        let rootAttr = rootInfo.map { mapAFPToNFSAttr($0, nodeID: 2) }

        return (stats, rootAttr)
    }

    public func fsinfo() async throws -> (NFS3FSInfo, NFS3FileAttr?) {
        // Return reasonable defaults for Classic Mac OS
        let info = NFS3FSInfo(
            rtmax: 65536,
            rtpref: 32768,
            rtmult: 512,
            wtmax: 65536,
            wtpref: 32768,
            wtmult: 512,
            dtpref: 8192,
            maxfilesize: UInt64(Int32.max),  // AFP 2.x uses 32-bit file offsets
            timeDelta: NFS3Time(seconds: 1, nseconds: 0),
            properties: NFS3FSInfo.fsfHomogeneous | NFS3FSInfo.fsfCanSetTime
        )

        let rootInfo = try? await getFileInfo(nodeID: 2)
        let rootAttr = rootInfo.map { mapAFPToNFSAttr($0, nodeID: 2) }

        return (info, rootAttr)
    }

    public func pathconf(nodeID: UInt32) async throws -> (NFS3PathConf, NFS3FileAttr?) {
        let conf = NFS3PathConf(
            linkMax: 1,        // HFS doesn't support hard links
            nameMax: 31,       // HFS filename limit
            noTrunc: true,
            chownRestricted: true,
            caseInsensitive: true,   // HFS is case-insensitive
            casePreserving: true     // but case-preserving
        )

        let info = try? await getFileInfo(nodeID: nodeID)
        let attr = info.map { mapAFPToNFSAttr($0, nodeID: nodeID) }

        return (conf, attr)
    }

    public func commit(nodeID: UInt32, offset: UInt64, count: UInt32) async throws -> (NFS3WccData, UInt64) {
        // AFP doesn't have a commit-specific operation
        // Data is committed when fork is flushed/closed
        let info = try? await getFileInfo(nodeID: nodeID)
        let attr = info.map { mapAFPToNFSAttr($0, nodeID: nodeID) }
        let wcc = NFS3WccData(before: nil, after: attr)
        return (wcc, writeVerifier)
    }

    // MARK: - Private Helpers

    /// Get file info using the path cache
    private func getFileInfo(nodeID: UInt32) async throws -> AFPFileInfo {
        let (dirID, name) = try await resolveNodePath(nodeID: nodeID)
        return try await client.getFileDirParams(
            volumeID: afpVolumeID,
            directoryID: dirID,
            path: name
        )
    }

    /// Resolve a node ID to its parent directory ID and name
    private func resolveNodePath(nodeID: UInt32) async throws -> (dirID: UInt32, name: String) {
        // Root directory is special
        if nodeID == 2 {
            return (2, "")  // Root directory uses empty path
        }

        // Check cache
        if let parentID = nodeParentCache[nodeID], let name = nodeNameCache[nodeID] {
            return (parentID, name)
        }

        // If not cached, we need to search for it
        // This is expensive but necessary when handles reference items we haven't seen
        throw NFSBackendError.staleHandle
    }

    /// Map AFP file info to NFS3 attributes
    private func mapAFPToNFSAttr(_ info: AFPFileInfo, nodeID: UInt32) -> NFS3FileAttr {
        let type: NFS3FileType = info.isDirectory ? .directory : .regular
        let mode: UInt32 = info.isDirectory ? 0o755 : 0o644

        // Use modification date for all times (AFP may not provide all)
        let mtime = NFS3Time(date: info.modificationDate ?? Date())
        let atime = mtime
        let ctime = NFS3Time(date: info.creationDate ?? info.modificationDate ?? Date())

        return NFS3FileAttr(
            type: type,
            mode: mode,
            nlink: 1,
            uid: 0,      // AFP doesn't expose Unix IDs
            gid: 0,
            size: UInt64(max(0, info.dataForkLength)),
            used: UInt64(max(0, info.dataForkLength + info.resourceForkLength)),
            rdev: (0, 0),
            fsid: UInt64(volumeID),
            fileid: UInt64(nodeID),
            atime: atime,
            mtime: mtime,
            ctime: ctime
        )
    }
}
