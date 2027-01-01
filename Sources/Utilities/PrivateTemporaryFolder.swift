// PrivateTemporaryFolder.swift
// Utilities
//
// Temporary files that other accounts on the computer cannot read.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Makes folders for temporary files.
///
/// On Linux all accounts share `/tmp`, and a file written there is readable by everyone until it is deleted. So a
/// file with somebody's data belongs in a folder from here, never directly in the temporary folder.
public enum PrivateTemporaryFolder {
    /// Creates a new folder that only the current user can open. The caller deletes it.
    ///
    /// - Parameter prefix: The start of the folder's name, such as `aftertalk-print-`.
    public static func make(prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        #if os(WASI)
        // The browser's file system has no accounts and no permissions.
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        #else
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        #endif
        return url
    }
}
