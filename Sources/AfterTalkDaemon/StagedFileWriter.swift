// StagedFileWriter.swift
// AfterTalkDaemon
//
// Receives a file into a temporary sibling and moves it into place only when it is complete.
// Shared by tunnel uploads, tunnel downloads and the LAN HTTP upload endpoint.

#if !os(WASI)

import Foundation
import Crypto
import Utilities

/// Writes incoming bytes next to `destination` and replaces it atomically on ``commit``.
///
/// Until then an existing file at `destination` is unchanged, so a transfer that breaks off
/// never costs the owner the previous version. All file access runs on a private queue.
final class StagedFileWriter: Sendable {
    let destination: URL
    private let temporaryURL: URL
    private let queue = DispatchQueue(label: "com.codebutler.aftertalk.daemon.filetransfer.staged", qos: .utility)

    /// The open temporary file and what was written to it.
    private struct Transfer {
        var handle: FileHandle?
        var hasher = SHA256()
        var byteCount: UInt64 = 0
        var ended = false
    }

    /// Only used on `queue`, one step after the other, so the lock never makes a thread wait.
    private let transfer = Locked(Transfer())

    init(destination: URL) {
        self.destination = destination
        // In the same directory, because rename(2) is atomic only within one file system.
        self.temporaryURL = destination.deletingLastPathComponent()
            .appendingPathComponent(".aftupload.\(UUID().uuidString)")
    }

    /// Creates the temporary file, and the destination directory when it is missing.
    ///
    /// - Parameter expectedByteCount: Fails early when the volume has less space than this.
    func open(expectedByteCount: UInt64? = nil) async throws {
        try await run { [self] transfer in
            let fm = FileManager.default
            let directory = destination.deletingLastPathComponent()
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            if let expectedByteCount,
               let free = (try? fm.attributesOfFileSystem(forPath: directory.path)[.systemFreeSize] as? NSNumber)?.uint64Value,
               expectedByteCount > free {
                throw DaemonError.operationFailed("Not enough free space for \(expectedByteCount) bytes in '\(directory.path)'.")
            }
            guard fm.createFile(atPath: temporaryURL.path, contents: nil) else {
                throw DaemonError.operationFailed("Cannot create a temporary file in '\(directory.path)'.")
            }
            transfer.handle = try FileHandle(forWritingTo: temporaryURL)
        }
    }

    func write(_ data: Data) async throws {
        try await run { transfer in
            guard let handle = transfer.handle, !transfer.ended else { throw DaemonError.operationFailed("File transfer already ended.") }
            try handle.write(contentsOf: data)
            transfer.hasher.update(data: data)
            transfer.byteCount += UInt64(data.count)
        }
    }

    /// Checks size and digest and moves the file into place. The destination is untouched when
    /// this throws.
    func commit(expectedByteCount: UInt64?, expectedSHA256: String?) async throws -> ChunkedTransferSummary {
        try await run { [self] transfer in
            guard let handle = transfer.handle, !transfer.ended else { throw DaemonError.operationFailed("File transfer already ended.") }
            do {
                let digest = transfer.hasher.finalize().map { String(format: "%02x", $0) }.joined()
                if let expectedByteCount, expectedByteCount != transfer.byteCount {
                    throw DaemonError.operationFailed("Incomplete file (expected \(expectedByteCount) bytes, got \(transfer.byteCount)).")
                }
                if let expectedSHA256, !expectedSHA256.isEmpty, expectedSHA256.lowercased() != digest {
                    throw DaemonError.operationFailed("SHA-256 mismatch (expected \(expectedSHA256.lowercased()), got \(digest)).")
                }
                try handle.synchronize()
                try handle.close()
                transfer.handle = nil
                try moveIntoPlace()
                transfer.ended = true
                return ChunkedTransferSummary(path: destination.path, bytesTransferred: transfer.byteCount, sha256Hex: digest)
            } catch {
                discard(&transfer)
                throw error
            }
        }
    }

    /// Deletes the temporary file. Does nothing after a successful ``commit``.
    func discard() async {
        try? await run { [self] transfer in discard(&transfer) }
    }

    private func moveIntoPlace() throws {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: destination.path, isDirectory: &isDirectory) {
            // replaceItemAt would replace a whole folder with the file.
            guard !isDirectory.boolValue else {
                throw DaemonError.operationFailed("'\(destination.path)' is a folder.")
            }
            _ = try fm.replaceItemAt(destination, withItemAt: temporaryURL)
        } else {
            try fm.moveItem(at: temporaryURL, to: destination)
        }
    }

    private func discard(_ transfer: inout Transfer) {
        guard !transfer.ended else { return }
        transfer.ended = true
        try? transfer.handle?.close()
        transfer.handle = nil
        try? FileManager.default.removeItem(at: temporaryURL)
    }

    private func run<T: Sendable>(_ work: @escaping @Sendable (inout Transfer) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                continuation.resume(with: Result { try transfer.withLock { try work(&$0) } })
            }
        }
    }
}

#endif
