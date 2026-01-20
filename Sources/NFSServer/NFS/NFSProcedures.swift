// NFSProcedures.swift
// NFSServer
//
// NFSv3 procedure handlers

import Foundation
import Logging

/// Handles NFS3 procedure calls
public struct NFSProcedureHandler: Sendable {
    private let logger = Logger(label: "com.classicshare.nfs.procedures")
    private let volumes: @Sendable (UInt16) -> NFSBackendVolume?
    private let handleMap: NFSFileHandleMap

    public init(
        volumes: @escaping @Sendable (UInt16) -> NFSBackendVolume?,
        handleMap: NFSFileHandleMap
    ) {
        self.volumes = volumes
        self.handleMap = handleMap
    }

    /// Handle an NFS RPC call
    public func handleCall(_ call: RPCCallMessage) async -> Data {
        guard let procedure = NFS3Procedure(rawValue: call.procedure) else {
            return RPCReplyBuilder.procedureUnavailable(xid: call.xid)
        }

        do {
            let body = try await handleProcedure(procedure, body: call.body)
            return RPCReplyBuilder.success(xid: call.xid, body: body)
        } catch let error as NFSBackendError {
            return makeErrorResponse(call.xid, status: error.nfsStatus, procedure: procedure)
        } catch {
            logger.error("NFS procedure \(procedure) failed: \(error)")
            return makeErrorResponse(call.xid, status: .serverFault, procedure: procedure)
        }
    }

    private func handleProcedure(_ procedure: NFS3Procedure, body: Data) async throws -> Data {
        var reader = XDRReader(data: body)

        switch procedure {
        case .null:
            return Data()

        case .getattr:
            return try await handleGetAttr(&reader)

        case .setattr:
            return try await handleSetAttr(&reader)

        case .lookup:
            return try await handleLookup(&reader)

        case .access:
            return try await handleAccess(&reader)

        case .readlink:
            return try await handleReadlink(&reader)

        case .read:
            return try await handleRead(&reader)

        case .write:
            return try await handleWrite(&reader)

        case .create:
            return try await handleCreate(&reader)

        case .mkdir:
            return try await handleMkdir(&reader)

        case .symlink:
            throw NFSBackendError.notSupported

        case .mknod:
            throw NFSBackendError.notSupported

        case .remove:
            return try await handleRemove(&reader)

        case .rmdir:
            return try await handleRmdir(&reader)

        case .rename:
            return try await handleRename(&reader)

        case .link:
            throw NFSBackendError.notSupported

        case .readdir:
            return try await handleReaddir(&reader)

        case .readdirplus:
            return try await handleReaddirPlus(&reader)

        case .fsstat:
            return try await handleFsstat(&reader)

        case .fsinfo:
            return try await handleFsinfo(&reader)

        case .pathconf:
            return try await handlePathconf(&reader)

        case .commit:
            return try await handleCommit(&reader)
        }
    }

    // MARK: - Procedure Implementations

    private func handleGetAttr(_ reader: inout XDRReader) async throws -> Data {
        let handle = try NFS3FileHandle(reader: &reader)
        let (volume, nodeID) = try await resolveHandle(handle)

        let attr = try await volume.getAttr(nodeID: nodeID)

        var writer = XDRWriter()
        writer.writeUInt32(NFS3Status.ok.rawValue)
        attr.write(to: &writer)
        return writer.bytes
    }

    private func handleSetAttr(_ reader: inout XDRReader) async throws -> Data {
        let handle = try NFS3FileHandle(reader: &reader)
        let newAttr = try NFS3SetAttr(reader: &reader)
        let guardCtime = try reader.readBool()
        if guardCtime {
            _ = try NFS3Time(reader: &reader)  // guard time, ignored
        }

        let (volume, nodeID) = try await resolveHandle(handle)
        let wcc = try await volume.setAttr(nodeID: nodeID, attributes: newAttr)

        var writer = XDRWriter()
        writer.writeUInt32(NFS3Status.ok.rawValue)
        wcc.write(to: &writer)
        return writer.bytes
    }

    private func handleLookup(_ reader: inout XDRReader) async throws -> Data {
        let dirHandle = try NFS3FileHandle(reader: &reader)
        let name = try reader.readString()

        let (volume, dirNodeID) = try await resolveHandle(dirHandle)
        let result = try await volume.lookup(dirNodeID: dirNodeID, name: name)

        var writer = XDRWriter()
        writer.writeUInt32(NFS3Status.ok.rawValue)
        result.handle.write(to: &writer)

        // Post-op attributes of found object
        if let attr = result.attributes {
            attr.writeAsPostOp(to: &writer)
        } else {
            NFS3FileAttr.writeEmptyPostOp(to: &writer)
        }

        // Post-op attributes of directory
        if let dirAttr = result.dirAttributes {
            dirAttr.writeAsPostOp(to: &writer)
        } else {
            NFS3FileAttr.writeEmptyPostOp(to: &writer)
        }

        return writer.bytes
    }

    private func handleAccess(_ reader: inout XDRReader) async throws -> Data {
        let handle = try NFS3FileHandle(reader: &reader)
        let requested = NFS3AccessBits(rawValue: try reader.readUInt32())

        let (volume, nodeID) = try await resolveHandle(handle)
        let (granted, attr) = try await volume.access(nodeID: nodeID, requested: requested)

        var writer = XDRWriter()
        writer.writeUInt32(NFS3Status.ok.rawValue)
        if let attr = attr {
            attr.writeAsPostOp(to: &writer)
        } else {
            NFS3FileAttr.writeEmptyPostOp(to: &writer)
        }
        writer.writeUInt32(granted.rawValue)
        return writer.bytes
    }

    private func handleReadlink(_ reader: inout XDRReader) async throws -> Data {
        let handle = try NFS3FileHandle(reader: &reader)

        let (volume, nodeID) = try await resolveHandle(handle)
        let (target, attr) = try await volume.readlink(nodeID: nodeID)

        var writer = XDRWriter()
        writer.writeUInt32(NFS3Status.ok.rawValue)
        if let attr = attr {
            attr.writeAsPostOp(to: &writer)
        } else {
            NFS3FileAttr.writeEmptyPostOp(to: &writer)
        }
        writer.writeString(target)
        return writer.bytes
    }

    private func handleRead(_ reader: inout XDRReader) async throws -> Data {
        let handle = try NFS3FileHandle(reader: &reader)
        let offset = try reader.readUInt64()
        let count = try reader.readUInt32()

        let (volume, nodeID) = try await resolveHandle(handle)
        let result = try await volume.read(nodeID: nodeID, offset: offset, count: count)

        var writer = XDRWriter()
        writer.writeUInt32(NFS3Status.ok.rawValue)
        if let attr = result.attributes {
            attr.writeAsPostOp(to: &writer)
        } else {
            NFS3FileAttr.writeEmptyPostOp(to: &writer)
        }
        writer.writeUInt32(UInt32(result.data.count))  // count
        writer.writeBool(result.eof)                    // eof
        writer.writeOpaque(result.data)                 // data
        return writer.bytes
    }

    private func handleWrite(_ reader: inout XDRReader) async throws -> Data {
        let handle = try NFS3FileHandle(reader: &reader)
        let offset = try reader.readUInt64()
        _ = try reader.readUInt32()  // count (we use data.count instead)
        let stable = NFS3WriteStable(rawValue: try reader.readUInt32()) ?? .fileSync
        let data = try reader.readOpaque()

        let (volume, nodeID) = try await resolveHandle(handle)
        let result = try await volume.write(nodeID: nodeID, offset: offset, data: data, stable: stable)

        var writer = XDRWriter()
        writer.writeUInt32(NFS3Status.ok.rawValue)
        result.wcc.write(to: &writer)
        writer.writeUInt32(result.count)
        writer.writeUInt32(result.committed.rawValue)
        writer.writeUInt64(result.verf)
        return writer.bytes
    }

    private func handleCreate(_ reader: inout XDRReader) async throws -> Data {
        let dirHandle = try NFS3FileHandle(reader: &reader)
        let name = try reader.readString()
        let mode = NFS3CreateMode(rawValue: try reader.readUInt32()) ?? .unchecked

        var attr = NFS3SetAttr()
        if mode != .exclusive {
            attr = try NFS3SetAttr(reader: &reader)
        } else {
            // Exclusive create uses verifier instead of attributes
            _ = try reader.readUInt64()  // createverf
        }

        let (volume, dirNodeID) = try await resolveHandle(dirHandle)
        let result = try await volume.create(dirNodeID: dirNodeID, name: name, attributes: attr, mode: mode)

        var writer = XDRWriter()
        writer.writeUInt32(NFS3Status.ok.rawValue)

        // Handle (optional)
        if let handle = result.handle {
            writer.writeUInt32(1)  // handle follows
            handle.write(to: &writer)
        } else {
            writer.writeUInt32(0)
        }

        // Post-op attributes
        if let objAttr = result.attributes {
            objAttr.writeAsPostOp(to: &writer)
        } else {
            NFS3FileAttr.writeEmptyPostOp(to: &writer)
        }

        // Directory WCC
        result.wcc.write(to: &writer)

        return writer.bytes
    }

    private func handleMkdir(_ reader: inout XDRReader) async throws -> Data {
        let dirHandle = try NFS3FileHandle(reader: &reader)
        let name = try reader.readString()
        let attr = try NFS3SetAttr(reader: &reader)

        let (volume, dirNodeID) = try await resolveHandle(dirHandle)
        let result = try await volume.mkdir(dirNodeID: dirNodeID, name: name, attributes: attr)

        var writer = XDRWriter()
        writer.writeUInt32(NFS3Status.ok.rawValue)

        if let handle = result.handle {
            writer.writeUInt32(1)
            handle.write(to: &writer)
        } else {
            writer.writeUInt32(0)
        }

        if let objAttr = result.attributes {
            objAttr.writeAsPostOp(to: &writer)
        } else {
            NFS3FileAttr.writeEmptyPostOp(to: &writer)
        }

        result.wcc.write(to: &writer)

        return writer.bytes
    }

    private func handleRemove(_ reader: inout XDRReader) async throws -> Data {
        let dirHandle = try NFS3FileHandle(reader: &reader)
        let name = try reader.readString()

        let (volume, dirNodeID) = try await resolveHandle(dirHandle)
        let wcc = try await volume.remove(dirNodeID: dirNodeID, name: name)

        var writer = XDRWriter()
        writer.writeUInt32(NFS3Status.ok.rawValue)
        wcc.write(to: &writer)
        return writer.bytes
    }

    private func handleRmdir(_ reader: inout XDRReader) async throws -> Data {
        let dirHandle = try NFS3FileHandle(reader: &reader)
        let name = try reader.readString()

        let (volume, dirNodeID) = try await resolveHandle(dirHandle)
        let wcc = try await volume.rmdir(dirNodeID: dirNodeID, name: name)

        var writer = XDRWriter()
        writer.writeUInt32(NFS3Status.ok.rawValue)
        wcc.write(to: &writer)
        return writer.bytes
    }

    private func handleRename(_ reader: inout XDRReader) async throws -> Data {
        let fromDirHandle = try NFS3FileHandle(reader: &reader)
        let fromName = try reader.readString()
        let toDirHandle = try NFS3FileHandle(reader: &reader)
        let toName = try reader.readString()

        let (fromVolume, fromDirNodeID) = try await resolveHandle(fromDirHandle)
        let (toVolume, toDirNodeID) = try await resolveHandle(toDirHandle)

        // Must be same volume
        guard fromVolume.volumeID == toVolume.volumeID else {
            throw NFSBackendError.notSupported
        }

        let (fromWcc, toWcc) = try await fromVolume.rename(
            fromDirNodeID: fromDirNodeID,
            fromName: fromName,
            toDirNodeID: toDirNodeID,
            toName: toName
        )

        var writer = XDRWriter()
        writer.writeUInt32(NFS3Status.ok.rawValue)
        fromWcc.write(to: &writer)
        toWcc.write(to: &writer)
        return writer.bytes
    }

    private func handleReaddir(_ reader: inout XDRReader) async throws -> Data {
        let dirHandle = try NFS3FileHandle(reader: &reader)
        let cookie = try reader.readUInt64()
        let cookieVerf = try reader.readUInt64()
        let count = try reader.readUInt32()

        let (volume, dirNodeID) = try await resolveHandle(dirHandle)
        let (result, dirAttr, verf) = try await volume.readdir(
            nodeID: dirNodeID,
            cookie: cookie,
            cookieVerf: cookieVerf,
            count: count
        )

        var writer = XDRWriter()
        writer.writeUInt32(NFS3Status.ok.rawValue)

        if let dirAttr = dirAttr {
            dirAttr.writeAsPostOp(to: &writer)
        } else {
            NFS3FileAttr.writeEmptyPostOp(to: &writer)
        }

        writer.writeUInt64(verf)  // cookie verifier

        // Write entries
        for entry in result.entries {
            writer.writeUInt32(1)  // entry follows
            writer.writeUInt64(entry.fileID)
            writer.writeString(entry.name)
            writer.writeUInt64(entry.cookie)
        }
        writer.writeUInt32(0)  // no more entries
        writer.writeBool(result.eof)

        return writer.bytes
    }

    private func handleReaddirPlus(_ reader: inout XDRReader) async throws -> Data {
        let dirHandle = try NFS3FileHandle(reader: &reader)
        let cookie = try reader.readUInt64()
        let cookieVerf = try reader.readUInt64()
        let dirCount = try reader.readUInt32()
        let maxCount = try reader.readUInt32()

        let (volume, dirNodeID) = try await resolveHandle(dirHandle)
        let (result, dirAttr, verf) = try await volume.readdirplus(
            nodeID: dirNodeID,
            cookie: cookie,
            cookieVerf: cookieVerf,
            dirCount: dirCount,
            maxCount: maxCount
        )

        var writer = XDRWriter()
        writer.writeUInt32(NFS3Status.ok.rawValue)

        if let dirAttr = dirAttr {
            dirAttr.writeAsPostOp(to: &writer)
        } else {
            NFS3FileAttr.writeEmptyPostOp(to: &writer)
        }

        writer.writeUInt64(verf)

        for entry in result.entries {
            writer.writeUInt32(1)  // entry follows
            writer.writeUInt64(entry.fileID)
            writer.writeString(entry.name)
            writer.writeUInt64(entry.cookie)

            // Post-op attributes
            if let attr = entry.attributes {
                attr.writeAsPostOp(to: &writer)
            } else {
                NFS3FileAttr.writeEmptyPostOp(to: &writer)
            }

            // Handle (optional)
            if let handle = entry.fileHandle {
                writer.writeUInt32(1)
                handle.write(to: &writer)
            } else {
                writer.writeUInt32(0)
            }
        }
        writer.writeUInt32(0)  // no more entries
        writer.writeBool(result.eof)

        return writer.bytes
    }

    private func handleFsstat(_ reader: inout XDRReader) async throws -> Data {
        let handle = try NFS3FileHandle(reader: &reader)

        let (volume, _) = try await resolveHandle(handle)
        let (stats, attr) = try await volume.fsstat()

        var writer = XDRWriter()
        writer.writeUInt32(NFS3Status.ok.rawValue)

        if let attr = attr {
            attr.writeAsPostOp(to: &writer)
        } else {
            NFS3FileAttr.writeEmptyPostOp(to: &writer)
        }

        writer.writeUInt64(stats.totalBytes)
        writer.writeUInt64(stats.freeBytes)
        writer.writeUInt64(stats.availableBytes)
        writer.writeUInt64(stats.totalFiles)
        writer.writeUInt64(stats.freeFiles)
        writer.writeUInt64(stats.availableFiles)
        writer.writeUInt32(stats.invarsec)

        return writer.bytes
    }

    private func handleFsinfo(_ reader: inout XDRReader) async throws -> Data {
        let handle = try NFS3FileHandle(reader: &reader)

        let (volume, _) = try await resolveHandle(handle)
        let (info, attr) = try await volume.fsinfo()

        var writer = XDRWriter()
        writer.writeUInt32(NFS3Status.ok.rawValue)

        if let attr = attr {
            attr.writeAsPostOp(to: &writer)
        } else {
            NFS3FileAttr.writeEmptyPostOp(to: &writer)
        }

        writer.writeUInt32(info.rtmax)
        writer.writeUInt32(info.rtpref)
        writer.writeUInt32(info.rtmult)
        writer.writeUInt32(info.wtmax)
        writer.writeUInt32(info.wtpref)
        writer.writeUInt32(info.wtmult)
        writer.writeUInt32(info.dtpref)
        writer.writeUInt64(info.maxfilesize)
        info.timeDelta.write(to: &writer)
        writer.writeUInt32(info.properties)

        return writer.bytes
    }

    private func handlePathconf(_ reader: inout XDRReader) async throws -> Data {
        let handle = try NFS3FileHandle(reader: &reader)

        let (volume, nodeID) = try await resolveHandle(handle)
        let (conf, attr) = try await volume.pathconf(nodeID: nodeID)

        var writer = XDRWriter()
        writer.writeUInt32(NFS3Status.ok.rawValue)

        if let attr = attr {
            attr.writeAsPostOp(to: &writer)
        } else {
            NFS3FileAttr.writeEmptyPostOp(to: &writer)
        }

        writer.writeUInt32(conf.linkMax)
        writer.writeUInt32(conf.nameMax)
        writer.writeBool(conf.noTrunc)
        writer.writeBool(conf.chownRestricted)
        writer.writeBool(conf.caseInsensitive)
        writer.writeBool(conf.casePreserving)

        return writer.bytes
    }

    private func handleCommit(_ reader: inout XDRReader) async throws -> Data {
        let handle = try NFS3FileHandle(reader: &reader)
        let offset = try reader.readUInt64()
        let count = try reader.readUInt32()

        let (volume, nodeID) = try await resolveHandle(handle)
        let (wcc, verf) = try await volume.commit(nodeID: nodeID, offset: offset, count: count)

        var writer = XDRWriter()
        writer.writeUInt32(NFS3Status.ok.rawValue)
        wcc.write(to: &writer)
        writer.writeUInt64(verf)
        return writer.bytes
    }

    // MARK: - Helpers

    private func resolveHandle(_ handle: NFS3FileHandle) async throws -> (NFSBackendVolume, UInt32) {
        guard let (volumeID, nodeID) = await handleMap.validateHandle(handle) else {
            throw NFSBackendError.staleHandle
        }

        guard let volume = volumes(volumeID) else {
            throw NFSBackendError.staleHandle
        }

        return (volume, nodeID)
    }

    private func makeErrorResponse(_ xid: UInt32, status: NFS3Status, procedure: NFS3Procedure) -> Data {
        var writer = XDRWriter()
        writer.writeUInt32(status.rawValue)

        // Different procedures have different error response formats
        switch procedure {
        case .getattr:
            // Just status
            break

        case .setattr, .remove, .rmdir:
            // Status + WCC
            NFS3WccData.empty.write(to: &writer)

        case .lookup:
            // Status + post-op dir attributes
            NFS3FileAttr.writeEmptyPostOp(to: &writer)

        case .access, .readlink, .read, .fsstat, .fsinfo, .pathconf:
            // Status + post-op attributes
            NFS3FileAttr.writeEmptyPostOp(to: &writer)

        case .write, .commit:
            // Status + WCC + verifier
            NFS3WccData.empty.write(to: &writer)

        case .create, .mkdir:
            // Status + post-op handle + post-op obj attrs + dir WCC
            NFS3FileAttr.writeEmptyPostOp(to: &writer)
            NFS3WccData.empty.write(to: &writer)

        case .rename:
            // Status + from WCC + to WCC
            NFS3WccData.empty.write(to: &writer)
            NFS3WccData.empty.write(to: &writer)

        case .readdir, .readdirplus:
            // Status + post-op dir attrs
            NFS3FileAttr.writeEmptyPostOp(to: &writer)

        default:
            break
        }

        return RPCReplyBuilder.success(xid: xid, body: writer.bytes)
    }
}
