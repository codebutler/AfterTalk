// AFPVolumeDurableSync.swift
// AFPServer
//
// Makes sure that flushed files are really on the disk.

#if !os(WASI)
import Foundation
import AFPProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Utilities

/// Off-cooperative-pool durable filesystem sync helpers for AFP 3.2 `FPSyncDir` (`0x4E`) and
/// `FPSyncFork` (`0x4F`).
///
/// Authoritative references:
/// - *Apple Filing Protocol Reference* (AFP 3.2+, `FPSyncDir` / `FPSyncFork`)
/// - Apple Time Machine Network Interface Specification (requires `F_FULLFSYNC` on macOS
///   to flush drive write caches and prevent `.sparsebundle` corruption on power loss)
/// - Netatalk `etc/afpd/fork.c` (`afp_syncfork`) & `etc/afpd/directory.c` (`afp_syncdir`)
///
/// Dispatches blocking `open`/`fcntl`/`fsync`/`close` syscalls onto a dedicated non-cooperative
/// `DispatchQueue` so Swift's cooperative thread pool is never blocked (verified under
/// `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`).
enum AFPVolumeDurableSync {
    private static let syncQueue = DispatchQueue(
        label: "com.codebutler.aftertalk.afp.durablesync",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// Durably commit an open file descriptor to stable storage.
    ///
    /// - Parameters:
    ///   - fd: Open POSIX file descriptor.
    ///   - fullSync: When `true` (`FPSyncFork` / `FPSyncDir`), attempts `fcntl(fd, F_FULLFSYNC)`
    ///     on macOS first and falls back to `fsync(fd)` if the underlying filesystem returns an
    ///     error (e.g. `ENOTSUP` / `EINVAL` on virtual filesystems). On Linux uses `fsync(fd)`.
    static func syncFileDescriptor(_ fd: Int32, fullSync: Bool) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            syncQueue.async {
                if let err = performSync(fd: fd, fullSync: fullSync) {
                    cont.resume(throwing: err)
                } else {
                    cont.resume(returning: ())
                }
            }
        }
    }

    /// Open a directory at `path` read-only and durably commit its directory entries/metadata
    /// (`FPSyncDir`, `0x4E`).
    static func syncDirectory(at path: String) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            syncQueue.async {
                let fd = unsafe open(path, O_RDONLY | O_DIRECTORY)
                if fd < 0 {
                    let err = errno
                    if err == ENOENT || err == ENOTDIR {
                        cont.resume(throwing: AFPVolumeError.dirNotFound)
                    } else {
                        cont.resume(throwing: AFPVolumeError(.miscErr, "open dir for sync failed: errno=\(err)"))
                    }
                    return
                }
                defer { close(fd) }
                if let err = performSync(fd: fd, fullSync: true) {
                    cont.resume(throwing: err)
                } else {
                    cont.resume(returning: ())
                }
            }
        }
    }

    private static func performSync(fd: Int32, fullSync: Bool) -> AFPVolumeError? {
        #if canImport(Darwin)
        if fullSync {
            if fcntl(fd, F_FULLFSYNC) == 0 {
                return nil
            }
            // Fall back to fsync() on filesystems that do not support F_FULLFSYNC.
        }
        if fsync(fd) == 0 {
            return nil
        }
        return AFPVolumeError(.miscErr, "fsync failed: errno=\(errno)")
        #elseif canImport(Glibc)
        _ = fullSync
        if fsync(fd) == 0 {
            return nil
        }
        return AFPVolumeError(.miscErr, "fsync failed: errno=\(errno)")
        #else
        _ = (fd, fullSync)
        return nil
        #endif
    }
}

#endif // !os(WASI)
