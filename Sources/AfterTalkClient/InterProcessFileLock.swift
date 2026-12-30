// InterProcessFileLock.swift
// AfterTalkClient
//
// Advisory lock that lets several AfterTalk processes (daemon, CLI, desktop app) change one
// file by reading, editing and replacing it without losing each other's edits.

#if !os(WASI)

public import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Exclusive advisory lock on a sibling `.lock` file, held for the duration of a closure.
///
/// The lock is on a separate file because the protected file is replaced with `rename(2)`: a
/// lock on the old inode would not stop a process that opens the new one. The kernel releases
/// the lock when the process ends, so a crash leaves nothing to clean up.
public enum InterProcessFileLock {
    /// Runs `body` while holding the lock for `url`.
    ///
    /// Blocks until the lock is free. Call it from a dispatch queue, not from an `async`
    /// function or an actor.
    public static func withExclusiveLock<T>(for url: URL, _ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let path = url.path + ".lock"
        let fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw EncryptedCredentialStoreError.ioFailure("Cannot open lock file '\(path)' (errno \(errno)).")
        }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else {
                throw EncryptedCredentialStoreError.ioFailure("Cannot lock '\(path)' (errno \(errno)).")
            }
        }
        return try body()
    }
}

#endif
