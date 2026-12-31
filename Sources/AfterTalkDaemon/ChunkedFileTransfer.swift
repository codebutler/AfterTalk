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

    /// Validates that `rawPath` resolves inside one of `config`'s allowed browse roots and is
    /// not one of the daemon's own configuration or key files.
    ///
    /// - Parameter configURL: Location of `daemon.json`, whose sibling files are protected.
    /// - Returns: The path with every symbolic link resolved.
    public static func validatePath(_ rawPath: String, config: DaemonConfig, configURL: URL? = nil) throws -> URL {
        let expanded = DaemonConfigStore.expandPath(rawPath)
        guard !expanded.isEmpty else {
            throw DaemonError.invalidArgument("File transfer path must not be empty.")
        }
        // `resolvingSymlinksInPath` leaves components that do not exist as they are, so this
        // also works for a new file. The last component must be resolved too: a link inside an
        // allowed folder could otherwise point anywhere.
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        var resolved = parent.appendingPathComponent(url.lastPathComponent)
        if let link = try? FileManager.default.destinationOfSymbolicLink(atPath: resolved.path) {
            let target = (link.hasPrefix("/") ? URL(fileURLWithPath: link) : parent.appendingPathComponent(link))
                .standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
            // A dangling link resolves to itself. Writing through it would create its target.
            guard FileManager.default.fileExists(atPath: target.path) else {
                throw DaemonError.unauthorized("Transfer path '\(resolved.path)' is a broken symbolic link.")
            }
            resolved = target
        }

        let isAllowed = RemoteHostPathBrowser.effectiveAllowedRoots(for: config).contains { root in
            contains(root: URL(fileURLWithPath: root).resolvingSymlinksInPath().standardizedFileURL.path, resolved.path)
        }
        guard isAllowed else {
            throw DaemonError.unauthorized("Transfer path '\(resolved.path)' is outside the daemon's allowed browse roots.")
        }
        let isProtected = protectedPaths(config: config, configURL: configURL).contains {
            contains(root: $0, resolved.path)
        }
        guard !isProtected else {
            throw DaemonError.unauthorized("Transfer path '\(resolved.path)' belongs to the daemon's own configuration and keys.")
        }
        return resolved
    }

    /// Validates a path that a client with `role` wants to read.
    ///
    /// Without configured roots the root is the whole home folder, with SSH keys and browser
    /// profiles in it. A `read_only` client may therefore read files only from folders that the
    /// owner listed in `allowed_browse_roots`.
    public static func validateDownloadPath(
        _ rawPath: String,
        config: DaemonConfig,
        configURL: URL? = nil,
        role: AdminRole
    ) throws -> URL {
        let hasConfiguredRoots = config.remoteManagement.allowedBrowseRoots.contains {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard role == .admin || hasConfiguredRoots else {
            throw DaemonError.unauthorized(
                "File downloads require the 'admin' role unless 'allowed_browse_roots' is set in the daemon configuration."
            )
        }
        return try validatePath(rawPath, config: config, configURL: configURL)
    }

    /// Files and folders that hold the daemon's configuration, keys and secrets. No role can
    /// transfer them: whoever has the identity key can pose as this daemon.
    private static func protectedPaths(config: DaemonConfig, configURL: URL?) -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        // Whole folders that only AfterTalk uses.
        var urls = [
            home.appendingPathComponent(".config/aftertalk"),
            home.appendingPathComponent("Library/Application Support/AfterTalk"),
            home.appendingPathComponent("Library/Application Support/AfterTalkGUI"),
        ]
        if let xdg = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
            urls.append(URL(fileURLWithPath: DaemonConfigStore.expandPath(xdg)).appendingPathComponent("aftertalk"))
        }
        // A configuration elsewhere may share its folder with other files, so protect by name.
        let configFile = configURL ?? DaemonConfigStore.defaultConfigURL()
        let folder = configFile.deletingLastPathComponent()
        urls.append(configFile)
        urls.append(folder.appendingPathComponent(configFile.lastPathComponent + ".lock"))
        urls.append(DaemonConfigStore.statusFileURL(for: config, configURL: configFile))
        for name in [
            "daemon-identity.json", "client-identity.json", "credentials.enc", "credentials.enc.lock",
            "credentials.key", "lan-tls-cert.pem", "lan-tls-key.pem",
        ] {
            urls.append(folder.appendingPathComponent(name))
        }
        let lan = config.remoteManagement.lanFallback
        for custom in [config.credentialsPath, config.credentialsKeyPath, lan.privateKeyPath] {
            if let custom, !custom.isEmpty {
                urls.append(URL(fileURLWithPath: DaemonConfigStore.expandPath(custom)))
            }
        }
        return urls.map { $0.resolvingSymlinksInPath().standardizedFileURL.path }
    }

    /// Whether `path` is `root` or lies below it.
    private static func contains(root: String, _ path: String) -> Bool {
        #if os(macOS)
        // The default macOS file system ignores case, so "DAEMON.JSON" is the same file.
        let root = root.lowercased(), path = path.lowercased()
        #endif
        return path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    // MARK: - Daemon-Side Channel Handlers

    /// Handles an incoming `.fileUpload` binary tunnel channel on the daemon host,
    /// streaming received chunks to a temp file and atomically moving into place on EOF.
    ///
    /// The file replaces an existing one only after an explicit `.eof` and, when the client
    /// announced them, a matching `total_bytes` and `sha256`. A closed channel or a lost
    /// connection discards the upload.
    static func acceptUpload(
        channel: BinaryTunnelChannel,
        request: BinaryTunnelOpenRequest,
        dispatcher: RemoteAdminDispatcher,
        role: AdminRole
    ) async -> BinaryTunnelOpenAck {
        guard role == .admin else {
            return BinaryTunnelOpenAck(ok: false, error: "File uploads require the 'admin' role.")
        }
        guard let rawPath = request.params["path"]?.stringValue else {
            return BinaryTunnelOpenAck(ok: false, error: "Missing required 'path' parameter for file_upload.")
        }
        let writer: StagedFileWriter
        let expectedBytes: UInt64?
        do {
            expectedBytes = try DaemonServiceConfigParser.optionalInteger(
                request.params["total_bytes"], "total_bytes", in: 0...UInt64(Int.max)
            )
            writer = StagedFileWriter(destination: try await dispatcher.validateWritablePath(rawPath))
        } catch {
            return BinaryTunnelOpenAck(ok: false, error: error.localizedDescription)
        }
        let expectedSHA256 = request.params["sha256"]?.stringValue

        Task {
            do {
                try await writer.open(expectedByteCount: expectedBytes)
                for await chunk in channel.incoming {
                    try await writer.write(chunk)
                }
                guard await channel.receivedEOF() else {
                    throw DaemonError.operationFailed("Upload ended before the file was complete.")
                }
                let summary = try await writer.commit(expectedByteCount: expectedBytes, expectedSHA256: expectedSHA256)

                // Send final CBOR summary frame back over the channel, then EOF.
                if let summaryBytes = try? CBORCodableEncoder().encode(summary) {
                    try? await channel.send(summaryBytes)
                }
                try? await channel.sendEOF()
            } catch {
                await writer.discard()
                await channel.sendError(error.localizedDescription)
            }
        }

        return BinaryTunnelOpenAck(
            ok: true,
            metadata: ["destination": .string(writer.destination.path)]
        )
    }

    /// Handles an incoming `.fileDownload` binary tunnel channel on the daemon host,
    /// streaming file chunks with flow control and returning total size in metadata.
    static func acceptDownload(
        channel: BinaryTunnelChannel,
        request: BinaryTunnelOpenRequest,
        dispatcher: RemoteAdminDispatcher,
        role: AdminRole
    ) async -> BinaryTunnelOpenAck {
        guard let rawPath = request.params["path"]?.stringValue else {
            return BinaryTunnelOpenAck(ok: false, error: "Missing required 'path' parameter for file_download.")
        }
        let sourceURL: URL
        let fileSize: UInt64
        do {
            sourceURL = try await dispatcher.validateReadablePath(rawPath, role: role)
            fileSize = try await runFileIO { try regularFileSize(at: sourceURL) }
        } catch {
            return BinaryTunnelOpenAck(ok: false, error: error.localizedDescription)
        }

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

    /// Size of a regular file. Folders, devices and FIFOs are refused, as reading one of the
    /// latter may never end.
    static func regularFileSize(at url: URL) throws -> UInt64 {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular else {
            throw DaemonError.operationFailed("File not found or not a regular file: \(url.path)")
        }
        return (attributes[.size] as? NSNumber)?.uint64Value ?? 0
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
        let complete = await channel.receivedEOF()
        let remoteError = await channel.lastError()
        await channel.close()
        if let remoteError {
            throw DaemonError.operationFailed(remoteError)
        }
        let localSHA = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        // Only the summary shows that the daemon stored the file. A closed channel without one
        // means the upload was lost.
        guard complete,
              let summary = try? CBORCodableDecoder().decode(ChunkedTransferSummary.self, from: summaryData) else {
            throw DaemonError.operationFailed("The connection closed before the daemon confirmed the upload.")
        }
        guard summary.sha256Hex.lowercased() == localSHA else {
            throw DaemonError.operationFailed("Upload SHA-256 mismatch: local=\(localSHA), remote=\(summary.sha256Hex)")
        }
        return summary
    }

    /// Streams a remote file from `remotePath` on the daemon host to `localURL` with SHA-256 digest.
    ///
    /// An existing file at `localURL` is replaced only when the whole file has arrived.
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

        let writer = StagedFileWriter(destination: localURL)
        do {
            try await writer.open()
            var received: UInt64 = 0
            for await chunk in channel.incoming {
                try await writer.write(chunk)
                received += UInt64(chunk.count)
                onProgress?(received, totalBytes)
            }
            if let err = await channel.lastError() {
                throw DaemonError.operationFailed(err)
            }
            guard await channel.receivedEOF() else {
                throw DaemonError.operationFailed("The connection closed before the download was complete.")
            }
            // More than `total_bytes` is fine: a log file may grow while it is being read.
            guard received >= totalBytes else {
                throw DaemonError.operationFailed("The download is incomplete: \(received) of \(totalBytes) bytes arrived.")
            }
            let summary = try await writer.commit(expectedByteCount: nil, expectedSHA256: nil)
            await channel.close()
            return summary
        } catch {
            await writer.discard()
            await channel.close()
            throw error
        }
    }

    /// Runs a call that may block for long, such as `getaddrinfo`, without holding up file I/O.
    static func runBlocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                cont.resume(with: Result { try work() })
            }
        }
    }

    static func runFileIO<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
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
