// LocalForkHandle.swift
// AFPServer
//
// An open data or resource fork of a file in a shared folder on this computer.

#if !os(WASI)
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import AFPProtocol
import Logging
import Utilities

/// An open data or resource fork of a file in a shared folder.
actor LocalForkHandle: ForkHandle {
    /// File system calls block, so they run on the fork's own queue.
    private nonisolated let ioExecutor = BlockingIOExecutor(label: "com.codebutler.aftertalk.fork.io")
    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe ioExecutor.asUnownedSerialExecutor() }

    private let logger = Logger(label: "com.codebutler.aftertalk.fork")
    private let url: URL
    private let readOnly: Bool
    private let isResourceFork: Bool
    /// `url` is an AppleDouble file containing the fork, not the fork itself.
    private let isSidecar: Bool
    private let quotaTracker: VolumeQuotaTracker?
    private var fileHandle: FileHandle?

    init(
        url: URL,
        readOnly: Bool,
        isResourceFork: Bool,
        isSidecar: Bool = false,
        quotaTracker: VolumeQuotaTracker? = nil
    ) {
        self.url = url
        self.readOnly = readOnly
        self.isResourceFork = isResourceFork
        self.isSidecar = isSidecar
        self.quotaTracker = quotaTracker
    }

    /// Open the file now (creating a writable resource fork's sidecar).
    func openNow() throws {
        do {
            if readOnly { _ = try readingHandle() } else { _ = try writingHandle() }
        } catch {
            throw AFPVolumeError(hostError: error, "Failed to open \(url.lastPathComponent)")
        }
    }

    func read(offset: Int64, length: Int32) async throws -> Data {
        // Inside AppleTalk Ch. 13 p. 13-124 (`FPRead`): negative offset or length is invalid.
        guard offset >= 0, length >= 0 else {
            throw AFPVolumeError(.paramErr, "Negative read offset or length")
        }
        guard let handle = try readingHandle() else { return Data() }
        // The throwing calls: `readData(ofLength:)` ends the process on any I/O error.
        var count = Int(length)
        var base: UInt64 = 0
        if isSidecar {
            let layout = try AppleDoubleSidecar(reading: handle)
            guard UInt64(offset) < layout.forkLength else { return Data() }
            count = min(count, Int(clamping: layout.forkLength - UInt64(offset)))
            base = layout.forkOffset
        }
        do {
            try handle.seek(toOffset: base + UInt64(offset))
        } catch {
            // Linux refuses offsets past the largest file of the file system (ext4: 16 TB) with EINVAL. For
            // the client that is a read past the end of the fork: kFPEOFErr, Inside AppleTalk p. 13-124.
            guard try handle.seekToEnd() <= base + UInt64(offset) else { throw error }
            return Data()
        }
        return try handle.read(upToCount: count) ?? Data()
    }

    func write(offset: Int64, data: Data) async throws -> Int64 {
        if readOnly {
            logger.warning("LocalForkHandle.write: readOnly=\(readOnly) isResourceFork=\(isResourceFork) url=\(url.path)")
            throw AFPVolumeError.accessDenied
        }
        // Guard against negative offsets and signed Int64 end-of-write overflow (e.g., crafted
        // AFP 3.0+ FPWriteExt offset = Int64.max - 5 with >= 6 bytes).
        guard offset >= 0 else {
            throw AFPVolumeError(.paramErr, "Negative write offset")
        }
        let (newEnd, overflow) = offset.addingReportingOverflow(Int64(data.count))
        guard !overflow else {
            throw AFPVolumeError(.paramErr, "Write offset + length overflows Int64")
        }
        // Checked before anything is written or counted: the fork's place in the AppleDouble file is added
        // to the offset, and bytes past the limit would stay on the disk without belonging to the fork.
        if isSidecar { _ = try AppleDoubleSidecar.lengthField(UInt64(newEnd)) }

        let handle = try writingHandle()
        let unlock = lockSidecar(handle)
        defer { unlock() }
        let currentLength = try currentFileLength(handle)
        let growthBytes: UInt64 = newEnd > currentLength ? UInt64(newEnd - currentLength) : 0

        if growthBytes > 0 {
            try quotaTracker?.reserveGrowth(growthBytes)
        }

        do {
            if isSidecar {
                let layout = try AppleDoubleSidecar(reading: handle)
                try handle.seek(toOffset: layout.forkOffset + UInt64(offset))
                try handle.write(contentsOf: data)
                if UInt64(newEnd) > layout.forkLength {
                    try layout.setForkLength(UInt64(newEnd), in: handle)
                }
            } else {
                try handle.seek(toOffset: UInt64(offset))
                try handle.write(contentsOf: data)
            }
            return newEnd
        } catch {
            if growthBytes > 0 {
                quotaTracker?.recordShrink(growthBytes)
            }
            if Self.isNoSpaceError(error) {
                throw AFPVolumeError.diskFull
            }
            throw error
        }
    }

    func getLength() async throws -> Int64 {
        guard let handle = try readingHandle() else { return 0 }
        return try currentFileLength(handle)
    }

    func setLength(_ length: Int64) async throws {
        if readOnly {
            throw AFPVolumeError.accessDenied
        }

        let handle = try writingHandle()
        let unlock = lockSidecar(handle)
        defer { unlock() }
        let currentLength = try currentFileLength(handle)
        let growthBytes: UInt64 = length > currentLength ? UInt64(length - currentLength) : 0
        let shrinkBytes: UInt64 = length < currentLength ? UInt64(currentLength - length) : 0

        if growthBytes > 0 {
            try quotaTracker?.reserveGrowth(growthBytes)
        }

        do {
            if isSidecar {
                let layout = try AppleDoubleSidecar(reading: handle)
                try layout.setForkLength(UInt64(length), in: handle)
                try handle.truncate(atOffset: layout.forkOffset + UInt64(length))
            } else {
                try handle.truncate(atOffset: UInt64(length))
            }
            if shrinkBytes > 0 {
                quotaTracker?.recordShrink(shrinkBytes)
            }
        } catch {
            if growthBytes > 0 {
                quotaTracker?.recordShrink(growthBytes)
            }
            if Self.isNoSpaceError(error) {
                throw AFPVolumeError.diskFull
            }
            throw error
        }
    }

    private var activeSyncCount = 0
    private var isClosing = false
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []

    /// Flush buffered writes for `FPFlushFork` (`0x0B`; *Inside AppleTalk* Ch. 13 p. 13-78).
    func flush() async throws {
        guard !readOnly, !isClosing, let handle = fileHandle else { return }
        activeSyncCount += 1
        defer {
            activeSyncCount -= 1
            if activeSyncCount == 0 && !closeWaiters.isEmpty {
                let waiters = closeWaiters
                closeWaiters.removeAll()
                waiters.forEach { $0.resume() }
            }
        }
        try await AFPVolumeDurableSync.syncFileDescriptor(handle.fileDescriptor, fullSync: false)
    }

    /// Durably commit fork data and metadata to stable storage for `FPSyncFork` (`0x4F`;
    /// *Apple Filing Protocol Reference*, AFP 3.2+).
    ///
    /// Uses `fcntl(fd, F_FULLFSYNC)` (with `fsync` fallback) on macOS and `fsync(fd)` on Linux,
    /// dispatched off Swift's cooperative thread pool.
    func sync() async throws {
        guard !isClosing, let handle = fileHandle else { return }
        activeSyncCount += 1
        defer {
            activeSyncCount -= 1
            if activeSyncCount == 0 && !closeWaiters.isEmpty {
                let waiters = closeWaiters
                closeWaiters.removeAll()
                waiters.forEach { $0.resume() }
            }
        }
        try await AFPVolumeDurableSync.syncFileDescriptor(handle.fileDescriptor, fullSync: true)
    }

    func close() async throws {
        isClosing = true
        while activeSyncCount > 0 {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                if activeSyncCount == 0 {
                    cont.resume()
                } else {
                    closeWaiters.append(cont)
                }
            }
        }
        try fileHandle?.close()
        fileHandle = nil
    }

    /// Keeps other handles of the same AppleDouble file from changing it until the returned function is called.
    ///
    /// The length of the fork is a field in the file. Two handles that extend the fork at the same time would both read
    /// the old length, and the smaller of the new ones could be stored last. `flock(2)` locks belong to one opening of
    /// a file, so they also work between handles of one process. Waiting is fine on the fork's own queue.
    private func lockSidecar(_ handle: FileHandle) -> () -> Void {
        guard isSidecar else { return {} }
        let descriptor = handle.fileDescriptor
        while flock(descriptor, LOCK_EX) != 0 {
            // Some network disks have no locks. The fork can still be written there.
            guard errno == EINTR else { return {} }
        }
        return { _ = flock(descriptor, LOCK_UN) }
    }

    private func currentFileLength(_ handle: FileHandle) throws -> Int64 {
        if isSidecar { return Int64(clamping: try AppleDoubleSidecar(reading: handle).forkLength) }
        return Int64(clamping: try handle.seekToEnd())
    }

    private static func isNoSpaceError(_ error: any Error) -> Bool {
        if let posix = error as? POSIXError, posix.code == .ENOSPC {
            return true
        }
        let nsErr = error as NSError
        if nsErr.domain == NSPOSIXErrorDomain && nsErr.code == Int(ENOSPC) {
            return true
        }
        if let underlying = nsErr.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(ENOSPC) {
            return true
        }
        return false
    }

    /// The open file, or nil for a resource fork that does not exist, which reads as empty
    /// (*Inside AppleTalk* Ch. 13 p. 13-22, "File forks": either fork of a file can be empty).
    ///
    /// Opening can fail on any call: the process may be out of file descriptors.
    private func readingHandle() throws -> FileHandle? {
        if let fileHandle { return fileHandle }
        if isResourceFork && !FileManager.default.fileExists(atPath: url.path) { return nil }
        let handle = try FileHandle(forReadingFrom: url)
        fileHandle = handle
        return handle
    }

    /// The open file, created if needed. Callers refuse read-only forks first.
    private func writingHandle() throws -> FileHandle {
        if let fileHandle { return fileHandle }
        if isSidecar { try AppleDoubleSidecar.makeWritable(at: url) }
        // On macOS a file without a resource fork has no `..namedfork/rsrc`, and only `O_CREAT`
        // makes one: `FileManager.createFile` fails there. The descriptor is kept because an
        // empty fork need not outlive it.
        let descriptor = unsafe open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o666)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        fileHandle = handle
        return handle
    }
}

#endif // !os(WASI)
