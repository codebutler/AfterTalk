// RemoteAFPForkHandle.swift
// AFPServer
//
// An open fork of a file on another AFP server.

#if !os(WASI)
public import Foundation
import AFPProtocol
import Utilities

/// Which upstream file an open fork belongs to.
///
/// *Inside AppleTalk, 2nd Ed.* Ch. 13 (pp. 13-15 to 13-22): a file number identifies a file within its
/// volume, and the creation date is set when the file is created. Neither is enough here: some
/// servers give a file put in another's place the same number, and a copy can keep the date.
struct RemoteFileIdentity: Sendable {
    let nodeID: UInt32
    let creationDate: Date?

    /// Both the node ID and the creation date are known and the same. A server that numbers its files
    /// anew when it restarts fails this, and its open files have to be opened again.
    func matches(_ other: RemoteFileIdentity) -> Bool {
        nodeID == other.nodeID && creationDate != nil && creationDate == other.creationDate
    }
}

/// ``ForkHandle`` delegating open data-fork and resource-fork I/O directly to an open fork
/// on an upstream AFP-over-TCP (DSI) server managed by ``RemoteAFPProxyVolume``.
///
/// Handles transparent fork re-opening if the upstream TCP/DSI connection drops mid-transfer,
/// and propagates exact AFP error codes back to downstream Classic Mac / P2P clients.
public actor RemoteAFPForkHandle: ForkHandle {
    private let proxy: RemoteAFPProxyVolume
    private var upstreamForkRef: UInt16
    private var sessionGeneration: UInt64
    private let directoryID: UInt32
    private let path: String
    private let isResourceFork: Bool
    private let accessMode: ForkAccessMode
    private let isReadOnly: Bool
    /// The opened file's entry in the proxy, checked again whenever the fork is reopened.
    private let fileID: UUID
    private var isClosed: Bool = false

    init(
        proxy: RemoteAFPProxyVolume,
        fileID: UUID,
        upstreamForkRef: UInt16,
        sessionGeneration: UInt64,
        directoryID: UInt32,
        path: String,
        isResourceFork: Bool,
        accessMode: ForkAccessMode,
        isReadOnly: Bool
    ) {
        self.fileID = fileID
        self.proxy = proxy
        self.upstreamForkRef = upstreamForkRef
        self.sessionGeneration = sessionGeneration
        self.directoryID = directoryID
        self.path = path
        self.isResourceFork = isResourceFork
        self.accessMode = accessMode
        self.isReadOnly = isReadOnly
    }

    /// Execute a fork I/O closure on the active upstream `AFPClient`, transparently re-opening
    /// the upstream session and fork once if the TCP/DSI connection dropped.
    private func withFork<T: Sendable>(
        _ operation: @Sendable (AFPClient, UInt16) async throws -> T
    ) async throws -> T {
        guard !isClosed else {
            throw AFPVolumeError(.paramErr, "fork is closed")
        }
        let active = try await proxy.activeClientForFork(
            currentForkRef: upstreamForkRef,
            generation: sessionGeneration,
            directoryID: directoryID,
            path: path,
            isResourceFork: isResourceFork,
            accessMode: accessMode,
            fileID: fileID
        )
        upstreamForkRef = active.forkRef
        sessionGeneration = active.generation

        do {
            return try await operation(active.client, active.forkRef)
        } catch {
            guard RemoteAFPProxyVolume.isRecoverableTransportError(error) else {
                throw RemoteAFPProxyVolume.mapUpstreamError(error)
            }
            let reopened = try await proxy.reopenForkAfterFailure(
                failedGeneration: active.generation,
                directoryID: directoryID,
                path: path,
                isResourceFork: isResourceFork,
                accessMode: accessMode,
                fileID: fileID
            )
            upstreamForkRef = reopened.forkRef
            sessionGeneration = reopened.generation
            do {
                return try await operation(reopened.client, reopened.forkRef)
            } catch {
                throw RemoteAFPProxyVolume.mapUpstreamError(error)
            }
        }
    }

    /// Read up to `length` bytes starting at `offset` (`FPReadExt` on AFP 3.0+, `FPRead` on AFP 2.x).
    public func read(offset: Int64, length: Int32) async throws -> Data {
        try await withFork { client, forkRef in
            try await client.readExt(forkRefNum: forkRef, offset: offset, length: length)
        }
    }

    /// Write `data` starting at `offset` (`FPWriteExt` on AFP 3.0+, `FPWrite` on AFP 2.x),
    /// returning the new ending byte offset (`LastWritten`).
    public func write(offset: Int64, data: Data) async throws -> Int64 {
        guard !isReadOnly else {
            throw AFPVolumeError.accessDenied
        }
        return try await withFork { client, forkRef in
            try await client.writeExt(forkRefNum: forkRef, offset: offset, data: data)
        }
    }

    /// Query the live byte length of this open fork (`FPGetForkParms`, `0x0E`).
    public func getLength() async throws -> Int64 {
        let rsrc = isResourceFork
        return try await withFork { client, forkRef in
            try await client.getForkLength(forkRef, resourceFork: rsrc)
        }
    }

    /// Resize or truncate this open fork (`FPSetForkParms`, `0x1F`).
    public func setLength(_ length: Int64) async throws {
        guard !isReadOnly else {
            throw AFPVolumeError.accessDenied
        }
        let rsrc = isResourceFork
        try await withFork { client, forkRef in
            try await client.setForkParams(forkRef, length: length, resourceFork: rsrc)
        }
    }

    /// Flush buffered writes for this fork upstream (`FPFlushFork`, `0x0B`).
    public func flush() async throws {
        try await withFork { client, forkRef in
            try await client.flushFork(forkRef)
        }
    }

    /// Durably sync this fork upstream (`FPSyncFork`, `0x4F` on AFP 3.2+ with `FPFlushFork` fallback).
    public func sync() async throws {
        try await withFork { client, forkRef in
            try await client.syncFork(forkRef)
        }
    }

    /// Close the upstream fork (`FPCloseFork`, `0x04`).
    public func close() async throws {
        try await close(reason: .client)
    }

    /// Close the upstream fork, suppressing transport errors during `.cleanup` teardown.
    public func close(reason: ForkCloseReason) async throws {
        guard !isClosed else { return }
        isClosed = true
        do {
            try await proxy.closeUpstreamFork(upstreamForkRef, generation: sessionGeneration, fileID: fileID)
        } catch {
            if reason == .client {
                throw RemoteAFPProxyVolume.mapUpstreamError(error)
            }
        }
    }
}

extension AFPTreeLimit {
    /// Counts one folder and the path that is kept for it.
    mutating func count(_ path: [String]?) throws {
        try count(items: 1)
        if let path { try count(path: path.last ?? "", names: path.count) }
    }
}

#endif // !os(WASI)
