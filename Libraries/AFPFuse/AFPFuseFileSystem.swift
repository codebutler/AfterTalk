// AFPFuseFileSystem.swift
// AFPFuse
//
// Actor-isolated FUSE 3 request dispatcher backed by an open AFPClient volume.
// Handles the complete Linux FUSE 7.31 filesystem ABI including file/dir CRUD,
// rename/move, truncate, statfs, and Classic Mac resource-fork & FinderInfo xattrs.

import Foundation
import Logging
import AFPProtocol
import Utilities

/// Classic Mac extended attribute names exposed under the Linux `user.` xattr namespace.
public enum AFPFuseXattrName {
    public static let resourceFork = "user.com.apple.ResourceFork"
    public static let finderInfo   = "user.com.apple.FinderInfo"
}

/// Configuration for a mounted AFP FUSE volume.
public struct AFPFuseConfiguration: Sendable {
    public let volumeID: UInt16
    public let volumeName: String
    public let readOnly: Bool
    public let uid: UInt32
    public let gid: UInt32
    public let entryTimeoutSeconds: UInt64
    public let attrTimeoutSeconds: UInt64

    public init(
        volumeID: UInt16,
        volumeName: String,
        readOnly: Bool = false,
        uid: UInt32 = 0,
        gid: UInt32 = 0,
        entryTimeoutSeconds: UInt64 = 1,
        attrTimeoutSeconds: UInt64 = 1
    ) {
        self.volumeID = volumeID
        self.volumeName = volumeName
        self.readOnly = readOnly
        self.uid = uid
        self.gid = gid
        self.entryTimeoutSeconds = entryTimeoutSeconds
        self.attrTimeoutSeconds = attrTimeoutSeconds
    }
}

/// Complete FUSE 3 filesystem dispatcher backed by an `AFPClient` and open AFP volume.
public actor AFPFuseFileSystem {
    private let client: AFPClient
    public let config: AFPFuseConfiguration
    private let logger = Logger(label: "com.codebutler.aftertalk.fuse")

    private var cache = AFPFuseItemCache()

    private struct OpenFileHandle {
        let fh: UInt64
        let fuseNodeID: UInt64
        let forkRefNum: UInt16
        let writable: Bool
    }

    private struct OpenDirHandle {
        let fh: UInt64
        let fuseNodeID: UInt64
        let entries: [DirSnapshotEntry]
    }

    private struct DirSnapshotEntry {
        let ino: UInt64
        let type: UInt32
        let name: String
        let item: AFPFuseItem?
    }

    private var nextHandleID: UInt64 = 1
    private var openFiles: [UInt64: OpenFileHandle] = [:]
    private var openDirs: [UInt64: OpenDirHandle] = [:]

    public init(client: AFPClient, config: AFPFuseConfiguration) {
        self.client = client
        self.config = config
        self.cache.upsert(AFPFuseItem.root(name: config.volumeName))
    }

    // MARK: - Top-Level Wire Request Dispatch

    /// Processes a single raw FUSE request frame (starting with `fuse_in_header`)
    /// and returns the raw FUSE response frame (starting with `fuse_out_header`),
    /// or `nil` for fire-and-forget opcodes (`FORGET`, `BATCH_FORGET`).
    public func handleRequest(_ frame: Data) async -> Data? {
        guard let header = FuseInHeader.decode(from: frame) else {
            return nil
        }

        let payloadStart = frame.startIndex + FuseInHeader.size
        let payloadEnd = frame.startIndex + Int(header.len)
        let payload = payloadStart < payloadEnd ? Data(frame[payloadStart..<payloadEnd]) : Data()

        guard let opcode = FuseOpcode(rawValue: header.opcode) else {
            logger.debug("Unsupported FUSE opcode: \(header.opcode)")
            return FuseOutHeader.encodeError(unique: header.unique, errno: .enosys)
        }

        switch opcode {
        case .forget, .batchForget:
            // Kernel does not expect a reply to FORGET / BATCH_FORGET
            return nil

        case .`init`:
            return handleInit(header: header, payload: payload)

        case .destroy:
            await closeAllOpenForks()
            return FuseOutHeader.encodeSuccess(unique: header.unique)

        case .lookup:
            return await handleLookup(header: header, payload: payload)

        case .getattr:
            return await handleGetattr(header: header)

        case .setattr:
            return await handleSetattr(header: header, payload: payload)

        case .opendir:
            return await handleOpendir(header: header)

        case .readdir:
            return handleReaddir(header: header, payload: payload, plus: false)

        case .readdirplus:
            return handleReaddir(header: header, payload: payload, plus: true)

        case .releasedir:
            return handleReleasedir(header: header, payload: payload)

        case .open:
            return await handleOpen(header: header, payload: payload)

        case .create:
            return await handleCreate(header: header, payload: payload)

        case .read:
            return await handleRead(header: header, payload: payload)

        case .write:
            return await handleWrite(header: header, payload: payload)

        case .flush, .fsync:
            return await handleFlush(header: header, payload: payload)

        case .fsyncdir:
            return FuseOutHeader.encodeSuccess(unique: header.unique)

        case .release:
            return await handleRelease(header: header, payload: payload)

        case .mkdir:
            return await handleMkdir(header: header, payload: payload)

        case .unlink:
            return await handleDelete(header: header, payload: payload, expectDirectory: false)

        case .rmdir:
            return await handleDelete(header: header, payload: payload, expectDirectory: true)

        case .rename:
            return await handleRename(header: header, payload: payload, isRename2: false)

        case .rename2:
            return await handleRename(header: header, payload: payload, isRename2: true)

        case .statfs:
            return await handleStatfs(header: header)

        case .access:
            return handleAccess(header: header, payload: payload)

        case .getxattr:
            return await handleGetxattr(header: header, payload: payload)

        case .listxattr:
            return await handleListxattr(header: header, payload: payload)

        case .setxattr:
            return await handleSetxattr(header: header, payload: payload)

        case .removexattr:
            return await handleRemovexattr(header: header, payload: payload)

        case .readlink, .symlink, .link, .mknod:
            return FuseOutHeader.encodeError(unique: header.unique, errno: .enosys)
        }
    }

    /// Closes all currently open AFP forks cleanly (e.g. on unmount or shutdown).
    public func closeAllOpenForks() async {
        let handles = Array(openFiles.values)
        openFiles.removeAll()
        openDirs.removeAll()
        for h in handles {
            try? await client.closeFork(h.forkRefNum)
        }
    }

    // MARK: - INIT

    private func handleInit(header: FuseInHeader, payload: Data) -> Data {
        guard let initIn = FuseInitIn.decode(from: payload) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        guard initIn.major == FuseProtocolConstants.kernelVersion else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .eio)
        }

        var out = FuseInitOut()
        out.major = FuseProtocolConstants.kernelVersion
        out.minor = min(initIn.minor, FuseProtocolConstants.kernelMinorVersion)
        out.maxReadahead = min(initIn.maxReadahead, FuseProtocolConstants.defaultMaxReadahead)
        out.maxWrite = FuseProtocolConstants.defaultMaxWrite

        let wantedFlags = FuseProtocolConstants.initAsyncRead
            | FuseProtocolConstants.initAtomicOTrunc
            | FuseProtocolConstants.initBigWrites
            | FuseProtocolConstants.initDoReaddirplus
            | FuseProtocolConstants.initReaddirplusAuto
        out.flags = initIn.flags & wantedFlags

        logger.info("FUSE INIT negotiated ABI \(out.major).\(out.minor) maxWrite=\(out.maxWrite)")
        return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out.encode())
    }

    // MARK: - LOOKUP & GETATTR

    private func handleLookup(header: FuseInHeader, payload: Data) async -> Data {
        guard let rawName = payload.readCString(at: 0), !rawName.isEmpty else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        let parentAFPDirID = AFPFuseItemCache.afpDirectoryID(forFuseNodeID: header.nodeid)
        let afpName = posixNameToAFP(rawName)

        do {
            var info = try await client.getFileDirParams(
                volumeID: config.volumeID,
                directoryID: parentAFPDirID,
                path: afpName
            )
            if info.parentDirectoryID == 0 {
                info.parentDirectoryID = parentAFPDirID
            }
            if info.name.isEmpty {
                info.name = afpName
            }
            let item = AFPFuseItem(from: info, parentDirectoryID: parentAFPDirID)
            cache.upsert(item)
            let entry = makeEntryOut(for: item)
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: entry.encode())
        } catch {
            cache.remove(parentAFPDirID: parentAFPDirID, name: afpName)
            return encodeAFPError(error, unique: header.unique)
        }
    }

    private func handleGetattr(header: FuseInHeader) async -> Data {
        if header.nodeid == FuseProtocolConstants.rootNodeID {
            if let root = try? await refreshRootItem() {
                let out = FuseAttrOut(attrValid: config.attrTimeoutSeconds, attr: makeAttr(for: root))
                return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out.encode())
            }
            let fallback = cache.get(fuseNodeID: FuseProtocolConstants.rootNodeID)
                ?? AFPFuseItem.root(name: config.volumeName)
            let out = FuseAttrOut(attrValid: config.attrTimeoutSeconds, attr: makeAttr(for: fallback))
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out.encode())
        }

        guard let cached = cache.get(fuseNodeID: header.nodeid) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .enoent)
        }

        do {
            var info = try await client.getFileDirParams(
                volumeID: config.volumeID,
                directoryID: cached.parentDirectoryID,
                path: cached.name
            )
            if info.parentDirectoryID == 0 { info.parentDirectoryID = cached.parentDirectoryID }
            if info.name.isEmpty { info.name = cached.name }
            let refreshed = AFPFuseItem(from: info, parentDirectoryID: cached.parentDirectoryID)
            cache.upsert(refreshed)
            let out = FuseAttrOut(attrValid: config.attrTimeoutSeconds, attr: makeAttr(for: refreshed))
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out.encode())
        } catch {
            return encodeAFPError(error, unique: header.unique)
        }
    }

    private func refreshRootItem() async throws -> AFPFuseItem {
        let info = try await client.getFileDirParams(
            volumeID: config.volumeID,
            directoryID: 2,
            path: ""
        )
        let root = AFPFuseItem(from: info, parentDirectoryID: 1)
        cache.upsert(root)
        return root
    }

    // MARK: - SETATTR

    private func handleSetattr(header: FuseInHeader, payload: Data) async -> Data {
        guard !config.readOnly else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .erofs)
        }
        guard let req = FuseSetattrIn.decode(from: payload) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        guard var item = cache.get(fuseNodeID: header.nodeid) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .enoent)
        }

        do {
            // Truncate / resize data fork
            if (req.valid & FuseProtocolConstants.fattrSize) != 0 {
                guard !item.isDirectory else {
                    return FuseOutHeader.encodeError(unique: header.unique, errno: .eisdir)
                }
                let newSize = Int64(req.size)
                if (req.valid & FuseProtocolConstants.fattrFH) != 0,
                   let openHandle = openFiles[req.fh],
                   openHandle.writable {
                    try await client.setForkParams(openHandle.forkRefNum, length: newSize, resourceFork: false)
                } else {
                    let ref = try await client.openFork(
                        volumeID: config.volumeID,
                        directoryID: item.parentDirectoryID,
                        path: item.name,
                        resourceFork: false,
                        accessMode: .readWrite
                    )
                    do {
                        try await client.setForkParams(ref, length: newSize, resourceFork: false)
                        try await client.closeFork(ref)
                    } catch {
                        try? await client.closeFork(ref)
                        throw error
                    }
                }
                item.dataForkLength = newSize
                cache.upsert(item)
            }

            // Modification timestamp
            if (req.valid & (FuseProtocolConstants.fattrMtime | FuseProtocolConstants.fattrMtimeNow)) != 0 {
                let newMtime = (req.valid & FuseProtocolConstants.fattrMtimeNow) != 0
                    ? Date()
                    : Date(timeIntervalSince1970: TimeInterval(req.mtime))
                let afpDirID = item.afpNodeID == 2 ? UInt32(2) : item.parentDirectoryID
                let afpPath = item.afpNodeID == 2 ? "" : item.name
                try await client.setFileDirParams(
                    volumeID: config.volumeID,
                    directoryID: afpDirID,
                    path: afpPath,
                    modificationDate: newMtime
                )
                item.modificationDate = newMtime
                cache.upsert(item)
            }

            // Mode write-bit maps to AFP writeInhibit (Classic Mac Locked bit) on files
            if (req.valid & FuseProtocolConstants.fattrMode) != 0, !item.isDirectory {
                let wantWritable = (req.mode & 0o200) != 0
                let currentlyLocked = item.attributes.contains(.writeInhibit)
                if wantWritable == currentlyLocked {
                    try await client.setAttributes(
                        volumeID: config.volumeID,
                        directoryID: item.parentDirectoryID,
                        path: item.name,
                        isDirectory: false,
                        attributes: .writeInhibit,
                        set: !wantWritable
                    )
                    if wantWritable {
                        item.attributes.remove(.writeInhibit)
                    } else {
                        item.attributes.insert(.writeInhibit)
                    }
                    cache.upsert(item)
                }
            }

            // Re-fetch or return updated attributes
            let out = FuseAttrOut(attrValid: config.attrTimeoutSeconds, attr: makeAttr(for: item))
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out.encode())
        } catch {
            return encodeAFPError(error, unique: header.unique)
        }
    }

    // MARK: - Directory Enumeration

    private func handleOpendir(header: FuseInHeader) async -> Data {
        let afpDirID = AFPFuseItemCache.afpDirectoryID(forFuseNodeID: header.nodeid)
        let parentFuseID: UInt64 = {
            if header.nodeid == FuseProtocolConstants.rootNodeID {
                return FuseProtocolConstants.rootNodeID
            }
            if let dirItem = cache.get(fuseNodeID: header.nodeid) {
                return dirItem.parentDirectoryID == 2
                    ? FuseProtocolConstants.rootNodeID
                    : UInt64(dirItem.parentDirectoryID)
            }
            return FuseProtocolConstants.rootNodeID
        }()

        do {
            let children = try await client.enumerate(volumeID: config.volumeID, directoryID: afpDirID)
            var entries: [DirSnapshotEntry] = [
                DirSnapshotEntry(ino: header.nodeid, type: FuseProtocolConstants.dtDir, name: ".", item: nil),
                DirSnapshotEntry(ino: parentFuseID, type: FuseProtocolConstants.dtDir, name: "..", item: nil),
            ]

            for child in children {
                let item = AFPFuseItem(from: child, parentDirectoryID: afpDirID)
                cache.upsert(item)
                let posixName = afpNameToPosix(item.name)
                let dtype = item.isDirectory ? FuseProtocolConstants.dtDir : FuseProtocolConstants.dtReg
                entries.append(DirSnapshotEntry(ino: item.fuseNodeID, type: dtype, name: posixName, item: item))
            }

            let fh = allocateHandleID()
            openDirs[fh] = OpenDirHandle(fh: fh, fuseNodeID: header.nodeid, entries: entries)
            let out = FuseOpenOut(fh: fh)
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out.encode())
        } catch {
            return encodeAFPError(error, unique: header.unique)
        }
    }

    private func handleReaddir(header: FuseInHeader, payload: Data, plus: Bool) -> Data {
        guard let req = FuseReadIn.decode(from: payload) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        guard let dirHandle = openDirs[req.fh] else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .ebadf)
        }

        let maxBytes = Int(req.size)
        var out = Data()
        let startIndex = Int(req.offset)
        guard startIndex >= 0 else {
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out)
        }

        for idx in startIndex..<dirHandle.entries.count {
            let entry = dirHandle.entries[idx]
            let nextOffset = UInt64(idx + 1)
            let nameByteCount = entry.name.utf8.count
            if plus {
                let needed = FuseDirentEncoder.encodedPlusSize(nameByteCount: nameByteCount)
                if out.count + needed > maxBytes { break }
                let entryOut: FuseEntryOut
                if let item = entry.item {
                    entryOut = makeEntryOut(for: item)
                } else {
                    // "." and ".." in READDIRPLUS carry nodeid = 0 so kernel skips refcount bump
                    let dirAttr = FuseAttr(
                        ino: entry.ino,
                        size: 0,
                        blocks: 0,
                        atime: 0,
                        mtime: 0,
                        ctime: 0,
                        mode: FuseProtocolConstants.sIfDir | (config.readOnly ? 0o555 : 0o755),
                        nlink: 2,
                        uid: config.uid,
                        gid: config.gid
                    )
                    entryOut = FuseEntryOut(nodeid: 0, generation: 0, entryValid: 0, attrValid: 0, attr: dirAttr)
                }
                FuseDirentEncoder.appendDirentPlus(
                    to: &out,
                    entry: entryOut,
                    ino: entry.ino,
                    off: nextOffset,
                    type: entry.type,
                    name: entry.name
                )
            } else {
                let needed = FuseDirentEncoder.encodedSize(nameByteCount: nameByteCount)
                if out.count + needed > maxBytes { break }
                FuseDirentEncoder.appendDirent(
                    to: &out,
                    ino: entry.ino,
                    off: nextOffset,
                    type: entry.type,
                    name: entry.name
                )
            }
        }

        return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out)
    }

    private func handleReleasedir(header: FuseInHeader, payload: Data) -> Data {
        if let req = FuseReleaseIn.decode(from: payload) {
            openDirs.removeValue(forKey: req.fh)
        }
        return FuseOutHeader.encodeSuccess(unique: header.unique)
    }

    // MARK: - File Open / Create / Read / Write / Flush / Release

    private func handleOpen(header: FuseInHeader, payload: Data) async -> Data {
        guard let req = FuseOpenIn.decode(from: payload) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        guard var item = cache.get(fuseNodeID: header.nodeid) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .enoent)
        }
        guard !item.isDirectory else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .eisdir)
        }

        let accMode = req.flags & FuseProtocolConstants.oAccMode
        let wantsWrite = (accMode == FuseProtocolConstants.oWrOnly || accMode == FuseProtocolConstants.oRdWr)
            || (req.flags & FuseProtocolConstants.oTrunc) != 0
        if wantsWrite && config.readOnly {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .erofs)
        }

        let afpMode: ForkAccessMode = wantsWrite ? .readWrite : .readOnly
        do {
            let forkRef = try await client.openFork(
                volumeID: config.volumeID,
                directoryID: item.parentDirectoryID,
                path: item.name,
                resourceFork: false,
                accessMode: afpMode
            )

            if wantsWrite && (req.flags & FuseProtocolConstants.oTrunc) != 0 {
                do {
                    try await client.setForkParams(forkRef, length: 0, resourceFork: false)
                    item.dataForkLength = 0
                    cache.upsert(item)
                } catch {
                    try? await client.closeFork(forkRef)
                    throw error
                }
            }

            let fh = allocateHandleID()
            openFiles[fh] = OpenFileHandle(fh: fh, fuseNodeID: header.nodeid, forkRefNum: forkRef, writable: wantsWrite)
            let out = FuseOpenOut(fh: fh)
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out.encode())
        } catch {
            return encodeAFPError(error, unique: header.unique)
        }
    }

    private func handleCreate(header: FuseInHeader, payload: Data) async -> Data {
        guard !config.readOnly else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .erofs)
        }
        guard let req = FuseCreateIn.decode(from: payload), !req.name.isEmpty else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }

        let parentAFPDirID = AFPFuseItemCache.afpDirectoryID(forFuseNodeID: header.nodeid)
        let afpName = posixNameToAFP(req.name)

        do {
            try await client.createFile(volumeID: config.volumeID, directoryID: parentAFPDirID, name: afpName)
            var info = try await client.getFileDirParams(volumeID: config.volumeID, directoryID: parentAFPDirID, path: afpName)
            if info.parentDirectoryID == 0 { info.parentDirectoryID = parentAFPDirID }
            if info.name.isEmpty { info.name = afpName }
            let item = AFPFuseItem(from: info, parentDirectoryID: parentAFPDirID)
            cache.upsert(item)

            let forkRef = try await client.openFork(
                volumeID: config.volumeID,
                directoryID: parentAFPDirID,
                path: afpName,
                resourceFork: false,
                accessMode: .readWrite
            )

            let fh = allocateHandleID()
            openFiles[fh] = OpenFileHandle(fh: fh, fuseNodeID: item.fuseNodeID, forkRefNum: forkRef, writable: true)

            var body = makeEntryOut(for: item).encode()
            body.append(FuseOpenOut(fh: fh).encode())
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: body)
        } catch {
            return encodeAFPError(error, unique: header.unique)
        }
    }

    private func handleRead(header: FuseInHeader, payload: Data) async -> Data {
        guard let req = FuseReadIn.decode(from: payload) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        guard let handle = openFiles[req.fh] else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .ebadf)
        }
        guard req.offset <= UInt64(Int32.max) else {
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: Data())
        }
        let readLen = Int32(min(UInt64(req.size), UInt64(Int32.max) - req.offset))
        guard readLen > 0 else {
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: Data())
        }

        do {
            let data = try await client.read(
                forkRefNum: handle.forkRefNum,
                offset: Int32(req.offset),
                length: readLen
            )
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: data)
        } catch {
            return encodeAFPError(error, unique: header.unique)
        }
    }

    private func handleWrite(header: FuseInHeader, payload: Data) async -> Data {
        guard !config.readOnly else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .erofs)
        }
        guard let req = FuseWriteIn.decode(from: payload) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        guard let handle = openFiles[req.fh] else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .ebadf)
        }
        guard handle.writable else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .ebadf)
        }
        guard req.offset <= UInt64(Int32.max),
              req.offset + UInt64(req.data.count) <= UInt64(Int32.max) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .efbig)
        }

        do {
            let maxChunk = max(512, await client.maximumWriteSize)
            var written = 0
            while written < req.data.count {
                let end = min(written + maxChunk, req.data.count)
                let slice = Data(req.data[written..<end])
                _ = try await client.write(
                    forkRefNum: handle.forkRefNum,
                    offset: Int32(req.offset) + Int32(written),
                    data: slice
                )
                written = end
            }

            // Keep cached data fork length fresh for immediate getattr
            if var item = cache.get(fuseNodeID: handle.fuseNodeID) {
                let newEnd = Int64(req.offset) + Int64(written)
                if newEnd > item.dataForkLength {
                    item.dataForkLength = newEnd
                    item.modificationDate = Date()
                    cache.upsert(item)
                }
            }

            let out = FuseWriteOut(size: UInt32(written))
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out.encode())
        } catch {
            return encodeAFPError(error, unique: header.unique)
        }
    }

    private func handleFlush(header: FuseInHeader, payload: Data) async -> Data {
        guard let req = FuseFlushIn.decode(from: payload) else {
            return FuseOutHeader.encodeSuccess(unique: header.unique)
        }
        guard let handle = openFiles[req.fh] else {
            return FuseOutHeader.encodeSuccess(unique: header.unique)
        }
        if handle.writable {
            do {
                try await client.flushFork(handle.forkRefNum)
            } catch {
                return encodeAFPError(error, unique: header.unique)
            }
        }
        return FuseOutHeader.encodeSuccess(unique: header.unique)
    }

    private func handleRelease(header: FuseInHeader, payload: Data) async -> Data {
        guard let req = FuseReleaseIn.decode(from: payload) else {
            return FuseOutHeader.encodeSuccess(unique: header.unique)
        }
        if let handle = openFiles.removeValue(forKey: req.fh) {
            try? await client.closeFork(handle.forkRefNum)
        }
        return FuseOutHeader.encodeSuccess(unique: header.unique)
    }

    // MARK: - MKDIR / UNLINK / RMDIR / RENAME

    private func handleMkdir(header: FuseInHeader, payload: Data) async -> Data {
        guard !config.readOnly else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .erofs)
        }
        guard let req = FuseMkdirIn.decode(from: payload), !req.name.isEmpty else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }

        let parentAFPDirID = AFPFuseItemCache.afpDirectoryID(forFuseNodeID: header.nodeid)
        let afpName = posixNameToAFP(req.name)

        do {
            let newDirID = try await client.createDirectory(
                volumeID: config.volumeID,
                directoryID: parentAFPDirID,
                name: afpName
            )
            let item: AFPFuseItem
            if var info = try? await client.getFileDirParams(volumeID: config.volumeID, directoryID: parentAFPDirID, path: afpName) {
                if info.parentDirectoryID == 0 { info.parentDirectoryID = parentAFPDirID }
                if info.name.isEmpty { info.name = afpName }
                item = AFPFuseItem(from: info, parentDirectoryID: parentAFPDirID)
            } else {
                var fallback = AFPFileInfo(nodeID: newDirID, parentDirectoryID: parentAFPDirID, isDirectory: true, name: afpName)
                fallback.creationDate = Date()
                fallback.modificationDate = Date()
                item = AFPFuseItem(from: fallback, parentDirectoryID: parentAFPDirID)
            }
            cache.upsert(item)
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: makeEntryOut(for: item).encode())
        } catch {
            return encodeAFPError(error, unique: header.unique)
        }
    }

    private func handleDelete(header: FuseInHeader, payload: Data, expectDirectory: Bool) async -> Data {
        guard !config.readOnly else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .erofs)
        }
        guard let rawName = payload.readCString(at: 0), !rawName.isEmpty else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }

        let parentAFPDirID = AFPFuseItemCache.afpDirectoryID(forFuseNodeID: header.nodeid)
        let afpName = posixNameToAFP(rawName)

        if let existing = cache.get(parentAFPDirID: parentAFPDirID, name: afpName) {
            if expectDirectory && !existing.isDirectory {
                return FuseOutHeader.encodeError(unique: header.unique, errno: .enotdir)
            }
            if !expectDirectory && existing.isDirectory {
                return FuseOutHeader.encodeError(unique: header.unique, errno: .eisdir)
            }
        }

        do {
            try await client.delete(volumeID: config.volumeID, directoryID: parentAFPDirID, path: afpName)
            if let existing = cache.get(parentAFPDirID: parentAFPDirID, name: afpName), existing.isDirectory {
                cache.removeChildren(ofParentAFPDirID: existing.afpNodeID)
            }
            cache.remove(parentAFPDirID: parentAFPDirID, name: afpName)
            return FuseOutHeader.encodeSuccess(unique: header.unique)
        } catch {
            return encodeAFPError(error, unique: header.unique)
        }
    }

    private func handleRename(header: FuseInHeader, payload: Data, isRename2: Bool) async -> Data {
        guard !config.readOnly else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .erofs)
        }
        guard let req = isRename2 ? FuseRenameIn.decodeRename2(from: payload) : FuseRenameIn.decodeRename1(from: payload),
              !req.oldName.isEmpty, !req.newName.isEmpty else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        if (req.flags & FuseProtocolConstants.renameExchange) != 0 {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .eopnotsupp)
        }

        let srcDirID = AFPFuseItemCache.afpDirectoryID(forFuseNodeID: header.nodeid)
        let dstDirID = AFPFuseItemCache.afpDirectoryID(forFuseNodeID: req.newDir)
        let srcAFPName = posixNameToAFP(req.oldName)
        let dstAFPName = posixNameToAFP(req.newName)

        do {
            // POSIX rename overwrites existing destination unless RENAME_NOREPLACE is set.
            if (req.flags & FuseProtocolConstants.renameNoReplace) == 0 {
                if (try? await client.getFileDirParams(volumeID: config.volumeID, directoryID: dstDirID, path: dstAFPName)) != nil {
                    try await client.delete(volumeID: config.volumeID, directoryID: dstDirID, path: dstAFPName)
                    cache.remove(parentAFPDirID: dstDirID, name: dstAFPName)
                }
            }

            if srcDirID == dstDirID {
                try await client.rename(
                    volumeID: config.volumeID,
                    directoryID: srcDirID,
                    oldPath: srcAFPName,
                    newName: dstAFPName
                )
            } else {
                try await client.moveAndRename(
                    volumeID: config.volumeID,
                    sourceDirectoryID: srcDirID,
                    destDirectoryID: dstDirID,
                    sourcePath: srcAFPName,
                    destPath: "",
                    newName: dstAFPName
                )
            }

            if var moved = cache.get(parentAFPDirID: srcDirID, name: srcAFPName) {
                moved.parentDirectoryID = dstDirID
                moved.name = dstAFPName
                cache.upsert(moved)
            } else {
                cache.remove(parentAFPDirID: srcDirID, name: srcAFPName)
            }

            return FuseOutHeader.encodeSuccess(unique: header.unique)
        } catch {
            return encodeAFPError(error, unique: header.unique)
        }
    }

    // MARK: - STATFS & ACCESS

    private func handleStatfs(header: FuseInHeader) async -> Data {
        do {
            let vol = try await client.getVolumeParams(config.volumeID)
            let bsize = max(UInt32(512), vol.blockSize)
            let totalBlocks = vol.totalBytes / UInt64(bsize)
            let freeBlocks = vol.freeBytes / UInt64(bsize)
            let out = FuseStatfsOut(
                blocks: totalBlocks,
                bfree: freeBlocks,
                bavail: freeBlocks,
                bsize: bsize,
                namelen: 31,
                frsize: bsize
            )
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out.encode())
        } catch {
            return encodeAFPError(error, unique: header.unique)
        }
    }

    private func handleAccess(header: FuseInHeader, payload: Data) -> Data {
        guard payload.count >= 4 else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        let mask = payload.readLE32(at: 0)
        if config.readOnly && (mask & FuseProtocolConstants.wOK) != 0 {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .erofs)
        }
        return FuseOutHeader.encodeSuccess(unique: header.unique)
    }

    // MARK: - Extended Attributes (Classic Mac Resource Fork & FinderInfo)

    private func handleListxattr(header: FuseInHeader, payload: Data) async -> Data {
        guard let req = FuseGetxattrIn.decode(from: payload) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        guard let item = cache.get(fuseNodeID: header.nodeid) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .enoent)
        }

        var names: [String] = []
        if !item.isDirectory && item.resourceForkLength > 0 {
            names.append(AFPFuseXattrName.resourceFork)
        }
        if let fi = item.finderInfo, !fi.data.isEmpty {
            names.append(AFPFuseXattrName.finderInfo)
        }

        var listData = Data()
        for name in names {
            listData.append(contentsOf: name.utf8)
            listData.append(0)
        }

        if req.size == 0 {
            var out = Data(capacity: 8)
            out.appendLE32(UInt32(listData.count))
            out.appendLE32(0)
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out)
        }
        if Int(req.size) < listData.count {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .erange)
        }
        return FuseOutHeader.encodeSuccess(unique: header.unique, payload: listData)
    }

    private func handleGetxattr(header: FuseInHeader, payload: Data) async -> Data {
        guard let req = FuseGetxattrIn.decode(from: payload) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        guard let item = cache.get(fuseNodeID: header.nodeid) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .enoent)
        }

        let xattrData: Data
        switch req.name {
        case AFPFuseXattrName.finderInfo:
            guard let fi = item.finderInfo, !fi.data.isEmpty else {
                return FuseOutHeader.encodeError(unique: header.unique, errno: .enodata)
            }
            xattrData = fi.data

        case AFPFuseXattrName.resourceFork:
            guard !item.isDirectory, item.resourceForkLength > 0 else {
                return FuseOutHeader.encodeError(unique: header.unique, errno: .enodata)
            }
            if req.size == 0 {
                var out = Data(capacity: 8)
                out.appendLE32(UInt32(clamping: item.resourceForkLength))
                out.appendLE32(0)
                return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out)
            }
            do {
                let ref = try await client.openFork(
                    volumeID: config.volumeID,
                    directoryID: item.parentDirectoryID,
                    path: item.name,
                    resourceFork: true,
                    accessMode: .readOnly
                )
                do {
                    let length = Int32(clamping: item.resourceForkLength)
                    xattrData = try await client.read(forkRefNum: ref, offset: 0, length: length)
                    try await client.closeFork(ref)
                } catch {
                    try? await client.closeFork(ref)
                    throw error
                }
            } catch {
                return encodeAFPError(error, unique: header.unique)
            }

        default:
            return FuseOutHeader.encodeError(unique: header.unique, errno: .enodata)
        }

        if req.size == 0 {
            var out = Data(capacity: 8)
            out.appendLE32(UInt32(xattrData.count))
            out.appendLE32(0)
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out)
        }
        if Int(req.size) < xattrData.count {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .erange)
        }
        return FuseOutHeader.encodeSuccess(unique: header.unique, payload: xattrData)
    }

    private func handleSetxattr(header: FuseInHeader, payload: Data) async -> Data {
        guard !config.readOnly else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .erofs)
        }
        guard let req = FuseSetxattrIn.decode(from: payload) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        guard var item = cache.get(fuseNodeID: header.nodeid) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .enoent)
        }

        do {
            switch req.name {
            case AFPFuseXattrName.finderInfo:
                guard req.value.count == 32 else {
                    return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
                }
                let fi = FinderInfo(data: req.value)
                let afpDirID = item.afpNodeID == 2 ? UInt32(2) : item.parentDirectoryID
                let afpPath = item.afpNodeID == 2 ? "" : item.name
                try await client.setFileDirParams(
                    volumeID: config.volumeID,
                    directoryID: afpDirID,
                    path: afpPath,
                    finderInfo: fi
                )
                item.finderInfo = fi
                cache.upsert(item)
                return FuseOutHeader.encodeSuccess(unique: header.unique)

            case AFPFuseXattrName.resourceFork:
                guard !item.isDirectory else {
                    return FuseOutHeader.encodeError(unique: header.unique, errno: .eisdir)
                }
                let ref = try await client.openFork(
                    volumeID: config.volumeID,
                    directoryID: item.parentDirectoryID,
                    path: item.name,
                    resourceFork: true,
                    accessMode: .readWrite
                )
                do {
                    try await client.setForkParams(ref, length: 0, resourceFork: true)
                    let maxChunk = max(512, await client.maximumWriteSize)
                    var written = 0
                    while written < req.value.count {
                        let end = min(written + maxChunk, req.value.count)
                        let slice = Data(req.value[written..<end])
                        _ = try await client.write(forkRefNum: ref, offset: Int32(written), data: slice)
                        written = end
                    }
                    try await client.flushFork(ref)
                    try await client.closeFork(ref)
                } catch {
                    try? await client.closeFork(ref)
                    throw error
                }
                item.resourceForkLength = Int64(req.value.count)
                cache.upsert(item)
                return FuseOutHeader.encodeSuccess(unique: header.unique)

            default:
                return FuseOutHeader.encodeError(unique: header.unique, errno: .eopnotsupp)
            }
        } catch {
            return encodeAFPError(error, unique: header.unique)
        }
    }

    private func handleRemovexattr(header: FuseInHeader, payload: Data) async -> Data {
        guard !config.readOnly else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .erofs)
        }
        guard let name = payload.readCString(at: 0) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        guard var item = cache.get(fuseNodeID: header.nodeid) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .enoent)
        }

        guard name == AFPFuseXattrName.resourceFork, !item.isDirectory else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .enodata)
        }

        do {
            let ref = try await client.openFork(
                volumeID: config.volumeID,
                directoryID: item.parentDirectoryID,
                path: item.name,
                resourceFork: true,
                accessMode: .readWrite
            )
            do {
                try await client.setForkParams(ref, length: 0, resourceFork: true)
                try await client.closeFork(ref)
            } catch {
                try? await client.closeFork(ref)
                throw error
            }
            item.resourceForkLength = 0
            cache.upsert(item)
            return FuseOutHeader.encodeSuccess(unique: header.unique)
        } catch {
            return encodeAFPError(error, unique: header.unique)
        }
    }

    // MARK: - Attribute & Name Helpers

    private func allocateHandleID() -> UInt64 {
        let fh = nextHandleID
        nextHandleID &+= 1
        if nextHandleID == 0 { nextHandleID = 1 }
        return fh
    }

    private func makeEntryOut(for item: AFPFuseItem) -> FuseEntryOut {
        FuseEntryOut(
            nodeid: item.fuseNodeID,
            generation: 1,
            entryValid: config.entryTimeoutSeconds,
            attrValid: config.attrTimeoutSeconds,
            attr: makeAttr(for: item)
        )
    }

    private func makeAttr(for item: AFPFuseItem) -> FuseAttr {
        let mtime = unixTimestamp(item.modificationDate ?? item.creationDate)
        let ctime = unixTimestamp(item.creationDate ?? item.modificationDate)
        let isWritable = !config.readOnly && !item.attributes.contains(.writeInhibit)
        let mode: UInt32
        let size: UInt64
        let nlink: UInt32
        if item.isDirectory {
            mode = FuseProtocolConstants.sIfDir | (isWritable ? 0o755 : 0o555)
            size = 0
            nlink = 2 + UInt32(item.offspringCount)
        } else {
            mode = FuseProtocolConstants.sIfReg | (isWritable ? 0o644 : 0o444)
            size = UInt64(max(0, item.dataForkLength))
            nlink = 1
        }
        let blocks = (size + 511) / 512
        return FuseAttr(
            ino: item.fuseNodeID,
            size: size,
            blocks: blocks,
            atime: mtime,
            mtime: mtime,
            ctime: ctime,
            mode: mode,
            nlink: nlink,
            uid: config.uid,
            gid: config.gid
        )
    }

    private func unixTimestamp(_ date: Date?) -> UInt64 {
        guard let date else { return 0 }
        return UInt64(max(0, Int64(date.timeIntervalSince1970)))
    }

    /// Classic Mac AFP names allow `/` (path separator is `:`), whereas POSIX uses `/`.
    /// Map `/` <-> `:` symmetrically at the FUSE boundary just like macOS HFS+/FSKit.
    public func afpNameToPosix(_ name: String) -> String {
        name.replacingOccurrences(of: "/", with: ":")
    }

    public func posixNameToAFP(_ name: String) -> String {
        name.replacingOccurrences(of: ":", with: "/")
    }

    private func encodeAFPError(_ error: Error, unique: UInt64) -> Data {
        if let afpErr = error as? AFPError {
            switch afpErr {
            case .readOnlyMode:
                return FuseOutHeader.encodeError(unique: unique, errno: .erofs)
            case .afpError(let code, _):
                return FuseOutHeader.encodeError(unique: unique, errno: mapAFPCodeToLinuxErrno(code))
            default:
                return FuseOutHeader.encodeError(unique: unique, errno: .eio)
            }
        }
        return FuseOutHeader.encodeError(unique: unique, errno: .eio)
    }

    private func mapAFPCodeToLinuxErrno(_ code: Int32) -> FuseErrno {
        switch AFPResultCode(rawValue: code) {
        case .objectNotFound, .idNotFound, .itemNotFound, .dirNotFound:
            return .enoent
        case .objectExists:
            return .eexist
        case .accessDenied, .userNotAuth:
            return .eacces
        case .objectLocked:
            return .eperm
        case .dirNotEmpty:
            return .enotempty
        case .objectTypeErr:
            return .enotdir
        case .volLocked:
            return .erofs
        case .diskFull:
            return .enospc
        case .fileBusy, .denyConflict:
            return .ebusy
        case .paramErr:
            return .einval
        case .callNotSupported:
            return .enosys
        default:
            return .eio
        }
    }
}
