// FileTransferService.swift
// AfterTalkClient
//
// Streaming file transfers shared by the CLI and the GUI.
//
// Both frontends previously read a whole fork into a `Data` before writing it
// out, so a large file's memory cost was its size, and both accepted a short
// read as the end of the file — which turns a dropped connection into a
// silently truncated download that reports success.

public import AFPProtocol
import Foundation
import Logging
import ClassicMacFormats
import Utilities

/// Copies files to and from a server in parts, so that large ones don't fill the memory.
public actor FileTransferService {
    private let logger = Logger(label: "com.codebutler.aftertalk.transfer")
    private let client: AFPClient

    /// Bytes moved per read or write.
    ///
    /// Large enough to keep the protocol busy, small enough that memory use
    /// does not scale with file size.
    public static let chunkSize: Int32 = 64 * 1024

    /// How much to send per write request on this connection.
    ///
    /// Reads can use the full chunk, but a write larger than the server
    /// expects is not merely slow: Mac OS 9 drops the session. The transport
    /// knows what the server said it would take.
    private func writeChunkSize() async -> Int {
        let transportLimit = await client.maximumWriteSize
        guard transportLimit > 0 else { return Int(Self.chunkSize) }
        return min(Int(Self.chunkSize), transportLimit)
    }

    public init(client: AFPClient) {
        self.client = client
    }

    // MARK: - Download

    /// Downloads one file, streaming it to disk.
    ///
    /// - Parameter progress: called as bytes arrive, independently of the
    ///   final result.
    public func download(
        _ request: TransferRequest,
        progress: (@Sendable (TransferProgress) -> Void)? = nil
    ) async -> OperationOutcome {
        guard case .download(let remote, let destination) = request.direction else {
            return .failed(message: "download called with an upload request")
        }

        do {
            try checkDestination(destination, policy: request.collisionPolicy)
        } catch TransferError.destinationExists(let url) {
            if request.collisionPolicy == .skip {
                return .partial(results: [(url.lastPathComponent, .skipped(reason: "already exists"))])
            }
            return .failed(message: TransferError.destinationExists(url).localizedDescription)
        } catch {
            return .failed(message: error.localizedDescription)
        }

        // Look up the size and metadata now, from the item's own parent
        // directory rather than from wherever the browser currently is.
        let info: AFPFileInfo
        do {
            info = try await client.getFileDirParams(
                volumeID: remote.volumeID,
                directoryID: remote.parentDirectoryID,
                path: remote.name
            )
        } catch {
            return .failed(message: "could not read \(remote.name): \(error.localizedDescription)")
        }

        let longestFork = max(
            info.dataForkLength,
            request.metadata.contains(.resourceFork) ? info.resourceForkLength : 0
        )
        if longestFork > AFPLimits.maximumForkSize {
            return .failed(
                message: TransferError.fileTooLarge(
                    size: longestFork, limit: AFPLimits.maximumForkSize
                ).localizedDescription)
        }

        // Stage into a temporary file beside the destination, then move it into
        // place. A failed or cancelled transfer therefore never leaves a
        // half-written file where the user asked for a complete one, and never
        // destroys an existing file it was going to replace.
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".aftertalk-\(UUID().uuidString).partial")

        var bytesTransferred: Int64 = 0
        var stagingCreated = false

        do {
            _ = FileManager.default.createFile(atPath: staging.path, contents: nil)
            stagingCreated = true
            let output = try FileHandle(forWritingTo: staging)
            defer { try? output.close() }

            bytesTransferred = try await streamFork(
                remote: remote,
                resourceFork: false,
                expectedLength: info.dataForkLength,
                output: output,
                progress: { transferred in
                    progress?(
                        TransferProgress(
                            bytesTransferred: transferred,
                            totalBytes: info.dataForkLength,
                            entriesCompleted: 0,
                            totalEntries: 1,
                            currentEntry: remote.name
                        ))
                }
            )

            try output.close()

            if request.metadata.contains(.resourceFork), info.resourceForkLength > 0 {
                try await downloadResourceFork(
                    remote: remote, info: info, destination: staging)
            }

            if request.metadata.contains(.finderInfo), let finderInfo = info.finderInfo {
                try MetadataWriter.writeFinderInfo(finderInfo.data, to: staging)
            }

            if request.metadata.contains(.timestamps) {
                if let created = info.creationDate {
                    try? MetadataWriter.writeCreationDate(created, to: staging)
                }
                if let modified = info.modificationDate {
                    try MetadataWriter.writeModificationDate(modified, to: staging)
                }
            }

            staging.markAsDownloaded()

            // Commit data file and any companion AppleDouble sidecar (`._*` on non-Darwin hosts).
            let stagingSidecar = MetadataWriter.appleDoubleURL(for: staging)
            let destinationSidecar = MetadataWriter.appleDoubleURL(for: destination)
            let fm = FileManager.default

            if fm.fileExists(atPath: destination.path) {
                // By default macOS keeps the replaced file's extended attributes, and with them its old resource
                // fork and type.
                _ = try fm.replaceItemAt(
                    destination, withItemAt: staging, backupItemName: nil, options: .usingNewMetadataOnly
                )
            } else {
                try fm.moveItem(at: staging, to: destination)
            }

            if fm.fileExists(atPath: stagingSidecar.path) {
                if fm.fileExists(atPath: destinationSidecar.path) {
                    try fm.removeItem(at: destinationSidecar)
                }
                try fm.moveItem(at: stagingSidecar, to: destinationSidecar)
            } else if fm.fileExists(atPath: destinationSidecar.path) {
                // Remove stale sidecar if replacing a file that no longer has AppleDouble metadata.
                try? fm.removeItem(at: destinationSidecar)
            }

            return .succeeded(bytesTransferred: bytesTransferred)
        } catch is CancellationError {
            if stagingCreated {
                try? FileManager.default.removeItem(at: staging)
                try? FileManager.default.removeItem(at: MetadataWriter.appleDoubleURL(for: staging))
            }
            return .cancelled(completed: [], partialEntry: remote.name)
        } catch {
            if stagingCreated {
                try? FileManager.default.removeItem(at: staging)
                try? FileManager.default.removeItem(at: MetadataWriter.appleDoubleURL(for: staging))
            }
            return .failed(message: "\(remote.name): \(error.localizedDescription)")
        }
    }

    /// Reads a fork in bounded chunks, writing each one out before asking for
    /// the next.
    private func streamFork(
        remote: RemoteItemReference,
        resourceFork: Bool,
        expectedLength: Int64,
        output: FileHandle,
        progress: (Int64) -> Void
    ) async throws -> Int64 {
        guard expectedLength > 0 else { return 0 }

        let forkRef = try await client.openFork(
            volumeID: remote.volumeID,
            directoryID: remote.parentDirectoryID,
            path: remote.name,
            resourceFork: resourceFork,
            accessMode: .readOnly
        )
        return try await closing(forkRef) {
            var transferred: Int64 = 0
            while transferred < expectedLength {
                try Task.checkCancellation()

                let remaining = expectedLength - transferred
                let toRead = Int32(min(Int64(Self.chunkSize), remaining))
                let chunk = try await client.read(
                    forkRefNum: forkRef, offset: Int32(transferred), length: toRead)

                if chunk.isEmpty {
                    // The fork ended early. Accepting this as "done", which both
                    // frontends did, produces a truncated file that reports
                    // success.
                    throw TransferError.prematureEndOfFile(
                        expected: expectedLength, received: transferred)
                }

                try output.write(contentsOf: chunk)
                transferred += Int64(chunk.count)
                progress(transferred)
            }

            return transferred
        }
    }

    private func downloadResourceFork(
        remote: RemoteItemReference,
        info: AFPFileInfo,
        destination: URL
    ) async throws {
        let folder = try PrivateTemporaryFolder.make(prefix: "aftertalk-rsrc-")
        defer { try? FileManager.default.removeItem(at: folder) }
        let buffer = folder.appendingPathComponent("fork", isDirectory: false)
        _ = FileManager.default.createFile(atPath: buffer.path, contents: nil)

        let handle = try FileHandle(forWritingTo: buffer)
        _ = try await streamFork(
            remote: remote,
            resourceFork: true,
            expectedLength: info.resourceForkLength,
            output: handle,
            progress: { _ in }
        )
        try handle.close()

        let data = try Data(contentsOf: buffer)
        try MetadataWriter.writeResourceFork(data, to: destination)
    }

    // MARK: - Upload

    /// Uploads one local file, streaming it from disk.
    public func upload(
        _ request: TransferRequest,
        volumeID: UInt16,
        progress: (@Sendable (TransferProgress) -> Void)? = nil
    ) async -> OperationOutcome {
        guard case .upload(let source, let directoryID, let name) = request.direction else {
            return .failed(message: "upload called with a download request")
        }

        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        } catch {
            return .failed(message: "could not read \(source.lastPathComponent): \(error.localizedDescription)")
        }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0

        if size > AFPLimits.maximumForkSize {
            return .failed(
                message: TransferError.fileTooLarge(
                    size: size, limit: AFPLimits.maximumForkSize
                ).localizedDescription)
        }

        // Ask the server whether the destination exists before deciding, rather
        // than discovering it half way through.
        let exists = await remoteExists(volumeID: volumeID, directoryID: directoryID, name: name)
        if exists {
            switch request.collisionPolicy {
            case .fail:
                return .failed(message: "\(name) already exists on the server")
            case .skip:
                return .partial(results: [(name, .skipped(reason: "already exists"))])
            case .replace:
                break
            }
        }

        // Declared outside the do-block so the catch can tell "nothing was
        // sent" from "some bytes were sent and the connection then dropped".
        var bytesSent: Int64 = 0

        do {
            // A hard create on an existing file empties both forks. Without it
            // a replace would write the new contents over the start of the old
            // ones and leave the tail of a longer file behind, and a resource
            // fork the new file does not have would survive attached to it.
            try await client.createFile(
                volumeID: volumeID, directoryID: directoryID, name: name,
                hardCreate: exists)

            let forkRef = try await client.openFork(
                volumeID: volumeID,
                directoryID: directoryID,
                path: name,
                resourceFork: false,
                accessMode: .readWrite
            )
            return try await closing(forkRef) {
                let input = try FileHandle(forReadingFrom: source)
                defer { try? input.close() }

                let writeChunk = await writeChunkSize()
                var offset: Int64 = 0
                while offset < size {
                    try Task.checkCancellation()

                    let remaining = size - offset
                    let toRead = Int(min(Int64(writeChunk), remaining))
                    guard let chunk = try input.read(upToCount: toRead), !chunk.isEmpty else {
                        throw TransferError.prematureEndOfFile(expected: size, received: offset)
                    }

                    let written = try await client.write(
                        forkRefNum: forkRef, offset: Int32(offset), data: chunk)
                    // The server reports the offset just past the last byte it
                    // wrote. A short write is not a failure — over ASP the server
                    // takes at most one quantum per request, so a large chunk is
                    // expected to come back short — but no progress at all is,
                    // because continuing would spin forever writing nothing.
                    guard Int64(written) > offset else {
                        throw TransferError.prematureEndOfFile(
                            expected: size, received: Int64(written))
                    }
                    guard Int64(written) <= offset + Int64(chunk.count) else {
                        throw TransferError.prematureEndOfFile(
                            expected: size, received: Int64(written))
                    }

                    if Int64(written) != offset + Int64(chunk.count) {
                        // The server took less than was offered, so the next read
                        // has to start where it actually stopped rather than where
                        // the file handle happens to be.
                        try input.seek(toOffset: UInt64(written))
                    }
                    offset = Int64(written)
                    bytesSent = offset
                    progress?(
                        TransferProgress(
                            bytesTransferred: offset,
                            totalBytes: size,
                            entriesCompleted: 0,
                            totalEntries: 1,
                            currentEntry: name
                        ))
                }

                // Ask the server to commit the data fork before moving on, so a
                // failure here is reported rather than discovered later.
                try await client.flushFork(forkRef)

                if request.metadata.contains(.resourceFork),
                   let resourceFork = MetadataWriter.readResourceFork(at: source),
                   !resourceFork.isEmpty {
                    try await uploadResourceFork(
                        resourceFork,
                        volumeID: volumeID,
                        directoryID: directoryID,
                        name: name
                    )
                }

                if request.metadata.contains(.finderInfo),
                   let rawFinderInfo = MetadataWriter.readFinderInfo(at: source),
                   rawFinderInfo.count >= 32 {
                    // A metadata failure fails the transfer: a file that arrives
                    // without its type and creator opens as the wrong thing on a
                    // Classic Mac, which is not a successful copy.
                    try await client.setFileDirParams(
                        volumeID: volumeID,
                        directoryID: directoryID,
                        path: name,
                        finderInfo: FinderInfo(data: Data(rawFinderInfo.prefix(32)))
                    )
                }

                return .succeeded(bytesTransferred: offset)
            }
        } catch is CancellationError {
            return .cancelled(completed: [], partialEntry: name)
        } catch {
            // An upload that died on a dropped connection after sending data
            // has an unknown result: the server may have applied some of it.
            // Reporting that as a plain failure invites a retry, and a retried
            // write is a write applied twice.
            if Self.isConnectionFailure(error), bytesSent > 0 {
                return .uncertain(
                    operation: "Upload of \(name)",
                    detail: "the connection dropped after \(bytesSent) bytes had been sent"
                )
            }
            return .failed(message: "\(name): \(error.localizedDescription)")
        }
    }

    /// Whether an error means the connection went away rather than the server
    /// refusing the request.
    ///
    /// A refusal is definite — the server said no. A disconnect is not: the
    /// request may have arrived and been carried out.
    static func isConnectionFailure(_ error: any Error) -> Bool {
        if error is CancellationError { return false }
        if let dsiError = error as? DSIError {
            switch dsiError {
            case .connectionClosed, .notConnected, .timeout, .sessionClosed:
                return true
            default:
                return false
            }
        }
        if let afpError = error as? AFPError {
            if case .notConnected = afpError { return true }
        }
        return false
    }

    private func uploadResourceFork(
        _ data: Data,
        volumeID: UInt16,
        directoryID: UInt32,
        name: String
    ) async throws {
        guard data.count <= Int(AFPLimits.maximumForkSize) else {
            throw TransferError.fileTooLarge(
                size: Int64(data.count), limit: AFPLimits.maximumForkSize)
        }

        let forkRef = try await client.openFork(
            volumeID: volumeID,
            directoryID: directoryID,
            path: name,
            resourceFork: true,
            accessMode: .readWrite
        )
        return try await closing(forkRef) {
            let writeChunk = await writeChunkSize()
            var offset = 0
            while offset < data.count {
                try Task.checkCancellation()
                let end = min(offset + writeChunk, data.count)
                let chunk = data.subdata(in: offset..<end)
                let written = try await client.write(
                    forkRefNum: forkRef, offset: Int32(offset), data: chunk)
                // As with the data fork: a short write is the server taking one
                // quantum, not a failure. No progress is a failure.
                guard Int(written) > offset, Int(written) <= end else {
                    throw TransferError.prematureEndOfFile(
                        expected: Int64(data.count), received: Int64(written))
                }
                offset = Int(written)
            }

            try await client.flushFork(forkRef)
        }
    }

    /// Runs `transfer`, then closes the fork before it returns, also after an error or a cancellation: the caller may
    /// delete the partial file, which a server refuses while a fork is open. A cancelled task can't send requests, so
    /// another one does.
    private func closing<Result>(_ forkRef: UInt16, _ transfer: () async throws -> Result) async throws -> Result {
        let close = { [client] in await Task { try? await client.closeFork(forkRef) }.value }
        do {
            let result = try await transfer()
            await close()
            return result
        } catch {
            await close()
            throw error
        }
    }

    private func remoteExists(volumeID: UInt16, directoryID: UInt32, name: String) async -> Bool {
        do {
            _ = try await client.getFileDirParams(
                volumeID: volumeID, directoryID: directoryID, path: name)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Helpers

    private func checkDestination(_ url: URL, policy: CollisionPolicy) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        switch policy {
        case .replace:
            return
        case .fail, .skip:
            throw TransferError.destinationExists(url)
        }
    }
}
