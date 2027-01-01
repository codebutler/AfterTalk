// FileOwnership.swift
// Utilities
//
// Keeps the files of a service usable by its own user when `sudo` changes them.

#if !os(WASI)

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The owner of new files that a command run with `sudo` writes for somebody else.
///
/// The daemon runs as its own user. A settings or key file that root replaces would belong to root
/// and, with mode 0600, lock the daemon out at its next start.
public enum FileOwnership {
    /// Gives a file that root has just created to the owner of the file it will replace, or to the
    /// owner of its folder if there is no such file or it belongs to root. Does nothing for other users.
    ///
    /// - Parameters:
    ///   - descriptor: The new file, created by this process with `O_EXCL`.
    ///   - path: Where the file will be in the end.
    public static func inherit(_ descriptor: Int32, at path: String) {
        guard geteuid() == 0 else { return }
        var info = stat()
        if unsafe lstat(path, &info) != 0 || info.st_uid == 0 {
            let folder = path.lastIndex(of: "/").map { $0 == path.startIndex ? "/" : String(path[..<$0]) } ?? "."
            guard unsafe stat(folder, &info) == 0 else { return }
        }
        guard info.st_uid != 0 else { return }
        _ = fchown(descriptor, info.st_uid, info.st_gid)
    }
}

#endif
