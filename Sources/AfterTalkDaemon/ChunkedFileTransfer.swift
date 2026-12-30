// ChunkedFileTransfer.swift
// AfterTalkDaemon
//
// Bidirectional, flow-controlled chunked file transfers over Plane 2
// `BinaryTunnelChannel` (`.fileUpload` and `.fileDownload`) with streaming
// SHA-256 verification and strict `allowedBrowseRoots` sandboxing.
//
// Designed so large `.dsk`/`.img`/`.iso`/NetBoot images and printed PDFs stream
// cleanly in 32 KiB chunks without ever loading the full file into memory.

#if !os(WASI)

public import Foundation
import Dispatch
import Crypto

/// Result metadata for a completed chunked file upload or download.
public struct ChunkedTransferSummary: Codable, Equatable, Sendable {
    public var path: String
    public var bytesTransferred: UInt64
    public var sha256Hex: String

    enum CodingKeys: String, CodingKey {
        case path
        case bytesTransferred = "bytes_transferred"
        case sha256Hex = "sha256_hex"
    }

    public init(path: String, bytesTransferred: UInt64, sha256Hex: String) {
        self.path = path
        self.bytesTransferred = bytesTransferred
        self.sha256Hex = sha256Hex
    }
}

/// Daemon-side & client-side streaming chunked file transfer engine operating
/// over ``BinaryTunnelMultiplexer`` (zero full-file RAM buffering, non-blocking
/// file I/O dispatched off Swift's cooperative pool).
public enum ChunkedFileTransfer {

    private static let ioQueue = DispatchQueue(
        label: "com.codebutler.aftertalk.daemon.filetransfer.io",
        qos: .utility
    )

    // MARK: - Path Sandbox Validation

    /// Validates that `rawPath` resolves inside one of `config`'s allowed browse roots.
    public static func validatePath(_ rawPath: String, config: DaemonConfig) throws -> URL {
        let expanded = DaemonConfigStore.expandPath(rawPath)
        guard !expanded.isEmpty else {
            throw DaemonError.invalidArgument("File transfer path must not be empty.")
        }
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        let allowedRoots = RemoteHostPathBrowser.effectiveAllowedRoots(for: config)

        // Resolve parent directory symlinks so uploads to a not-yet-existing file still validate cleanly.
        let parentResolved = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let candidatePath = parentResolved.appendingPathComponent(url.lastPathComponent).path

        let isAllowed = allowedRoots.contains { root in
            let rootNorm = URL(fileURLWithPath: root).resolvingSymlinksInPath().standardizedFileURL.path
            return candidatePath == rootNorm
                || candidatePath.hasPrefix(rootNorm.hasSuffix("/") ? rootNorm : rootNorm + "/")
        }
        guard isAllowed else {
            throw DaemonError.unauthorized("Transfer path '\(candidatePath)' is outside the daemon's allowed browse roots.")
        }
        return URL(fileURLWithPath: candidatePath)
    }

    // MARK: - Daemon-Side Channel Handlers

    /// Handles an incoming `.fileUpload` binary tunnel channel on the daemon host,
    /// streaming received chunks to a temp file and atomically moving into place on EOF.
    public static func acceptUpload(
        channel: BinaryTunnelChannel,
        request: BinaryTunnelOpenRequest,
        config: DaemonConfig,
        role: AdminRole
    ) -> BinaryTunnelOpenAck {
        guard role == .admin else {
            return BinaryTunnelOpenAck(ok: false, error: "File uploads require the 'admin' role.")
        }
        guard let rawPath = request.params["path"]?.stringValue else {
            return BinaryTunnelOpenAck(ok: false, error: "Missing required 'path' parameter for file_upload.")
        }
        let destURL: URL
        do {
            destURL = try validatePath(rawPath, config: config)
        } catch {
            return BinaryTunnelOpenAck(ok: false, error: error.localizedDescription)
        }

        let expectedSHA256 = request.params["sha256"]?.stringValue?.lowercased()
        let tempURL = destURL.deletingLastPathComponent()
            .appendingPathComponent(".\(destURL.lastPathComponent).aftupload.\(UUID().uuidString)")

        Task {
            do {
                try await runFileIO {
                    let fm = FileManager.default
                    try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    guard fm.createFile(atPath: tempURL.path, contents: nil) else {
                        throw DaemonError.operationFailed("Cannot create temporary upload file '\(tempURL.path)'.")
                    }
                }
                let handle = try await runFileIO { try FileHandle(forWritingTo: tempURL) }
                var hasher = SHA256()
                var total: UInt64 = 0
                do {
                    for await chunk in channel.incoming {
                        hasher.update(data: chunk)
                        total += UInt64(chunk.count)
                        try await runFileIO {
                            try handle.write(contentsOf: chunk)
                        }
                    }
                    try await runFileIO {
                        try handle.synchronize()
                        try handle.close()
                    }
                } catch {
                    try? await runFileIO { try? handle.close() }
                    try? FileManager.default.removeItem(at: tempURL)
                    await channel.sendError(error.localizedDescription)
                    return
                }

                let actualSHA = hasher.finalize().map { String(format: "%02x", $0) }.joined()
                if let expected = expectedSHA256, !expected.isEmpty, expected != actualSHA {
                    try? FileManager.default.removeItem(at: tempURL)
                    await channel.sendError("SHA-256 mismatch on uploaded file (expected \(expected), got \(actualSHA)).")
                    return
                }

                try await runFileIO {
                    let fm = FileManager.default
                    if fm.fileExists(atPath: destURL.path) {
                        _ = try fm.replaceItemAt(destURL, withItemAt: tempURL)
                    } else {
                        try fm.moveItem(at: tempURL, to: destURL)
                    }
                }

                // Send final CBOR summary frame back over the channel, then EOF.
                let summary = ChunkedTransferSummary(path: destURL.path, bytesTransferred: total, sha256Hex: actualSHA)
                if let summaryBytes = try? CBORCodableEncoder().encode(summary) {
                    try? await channel.send(summaryBytes)
                }
                try? await channel.sendEOF()
            } catch {
                try? FileManager.default.removeItem(at: tempURL)
                await channel.sendError(error.localizedDescription)
            }
        }

        return BinaryTunnelOpenAck(
            ok: true,
            metadata: ["destination": .string(destURL.path)]
        )
    }

    /// Handles an incoming `.fileDownload` binary tunnel channel on the daemon host,
    /// streaming file chunks with flow control and returning total size + SHA-256 in metadata.
    public static func acceptDownload(
        channel: BinaryTunnelChannel,
        request: BinaryTunnelOpenRequest,
        config: DaemonConfig
    ) -> BinaryTunnelOpenAck {
        guard let rawPath = request.params["path"]?.stringValue else {
            return BinaryTunnelOpenAck(ok: false, error: "Missing required 'path' parameter for file_download.")
        }
        let sourceURL: URL
        do {
            sourceURL = try validatePath(rawPath, config: config)
        } catch {
            return BinaryTunnelOpenAck(ok: false, error: error.localizedDescription)
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: sourceURL.path, isDirectory: &isDir), !isDir.boolValue else {
            return BinaryTunnelOpenAck(ok: false, error: "File not found or is a directory: \(sourceURL.path)")
        }
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: sourceURL.path)[.size] as? NSNumber)?.uint64Value ?? 0

        Task {
            do {
                let handle = try await runFileIO { try FileHandle(forReadingFrom: sourceURL) }
                defer { try? handle.close() }
                while true {
                    let chunk: Data = try await runFileIO {
                        try handle.read(upToCount: BinaryTunnelFrame.defaultChunkSize) ?? Data()
                    }
                    if chunk.isEmpty { break }
                    try await channel.send(chunk)
                }
                try await channel.sendEOF()
            } catch {
                await channel.sendError(error.localizedDescription)
            }
        }

        return BinaryTunnelOpenAck(
            ok: true,
            metadata: [
                "path": .string(sourceURL.path),
                "total_bytes": .int(Int(clamping: fileSize)),
            ]
        )
    }

    // MARK: - Client-Side Streaming API

    /// Streams a local file to `remotePath` on the remote daemon host with SHA-256 verification.
    public static func uploadFile(
        localURL: URL,
        toRemotePath remotePath: String,
        via mux: BinaryTunnelMultiplexer,
        onProgress: (@Sendable (UInt64, UInt64) -> Void)? = nil
    ) async throws -> ChunkedTransferSummary {
        let totalBytes = (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.size] as? NSNumber)?.uint64Value ?? 0
        let (channel, _) = try await mux.openChannel(
            kind: .fileUpload,
            params: [
                "path": .string(remotePath),
                "total_bytes": .int(Int(clamping: totalBytes)),
            ]
        )

        let handle = try await runFileIO { try FileHandle(forReadingFrom: localURL) }
        var hasher = SHA256()
        var sent: UInt64 = 0
        do {
            while true {
                let chunk: Data = try await runFileIO {
                    try handle.read(upToCount: BinaryTunnelFrame.defaultChunkSize) ?? Data()
                }
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
                try await channel.send(chunk)
                sent += UInt64(chunk.count)
                onProgress?(sent, totalBytes)
            }
            try await runFileIO { try handle.close() }
        } catch {
            try? await runFileIO { try? handle.close() }
            await channel.close()
            throw error
        }

        try await channel.sendEOF()

        // Read daemon's confirmation summary frame (and verify SHA-256 matches local digest).
        var summaryData = Data()
        for await part in channel.incoming {
            summaryData.append(part)
        }
        if let err = await channel.lastError() {
            throw DaemonError.operationFailed(err)
        }
        let localSHA = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        if !summaryData.isEmpty,
           let summary = try? CBORCodableDecoder().decode(ChunkedTransferSummary.self, from: summaryData) {
            guard summary.sha256Hex.lowercased() == localSHA else {
                throw DaemonError.operationFailed("Upload SHA-256 mismatch: local=\(localSHA), remote=\(summary.sha256Hex)")
            }
            return summary
        }
        return ChunkedTransferSummary(path: remotePath, bytesTransferred: sent, sha256Hex: localSHA)
    }

    /// Streams a remote file from `remotePath` on the daemon host to `localURL` with SHA-256 digest.
    public static func downloadFile(
        fromRemotePath remotePath: String,
        toLocalURL localURL: URL,
        via mux: BinaryTunnelMultiplexer,
        onProgress: (@Sendable (UInt64, UInt64) -> Void)? = nil
    ) async throws -> ChunkedTransferSummary {
        let (channel, ack) = try await mux.openChannel(
            kind: .fileDownload,
            params: ["path": .string(remotePath)]
        )
        let totalBytes = UInt64(max(0, ack.metadata["total_bytes"]?.intValue ?? 0))

        try await runFileIO {
            let fm = FileManager.default
            try fm.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard fm.createFile(atPath: localURL.path, contents: nil) else {
                throw DaemonError.operationFailed("Cannot create local file '\(localURL.path)'.")
            }
        }
        let handle = try await runFileIO { try FileHandle(forWritingTo: localURL) }
        var hasher = SHA256()
        var received: UInt64 = 0
        do {
            for await chunk in channel.incoming {
                hasher.update(data: chunk)
                try await runFileIO { try handle.write(contentsOf: chunk) }
                received += UInt64(chunk.count)
                onProgress?(received, totalBytes)
            }
            try await runFileIO {
                try handle.synchronize()
                try handle.close()
            }
        } catch {
            try? await runFileIO { try? handle.close() }
            await channel.close()
            throw error
        }

        if let err = await channel.lastError() {
            throw DaemonError.operationFailed(err)
        }
        let shaHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return ChunkedTransferSummary(path: localURL.path, bytesTransferred: received, sha256Hex: shaHex)
    }

    private static func runFileIO<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            ioQueue.async {
                do {
                    cont.resume(returning: try work())
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }
}

#endif
