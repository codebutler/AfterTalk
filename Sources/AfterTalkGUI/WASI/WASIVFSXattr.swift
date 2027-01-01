// WASIVFSXattr.swift
// AfterTalkGUI
//
// WASI host imports and Swift wrapper for native virtual filesystem extended
// attributes (`com.apple.ResourceFork`, `com.apple.FinderInfo`, and
// `org.aftertalk.ProDOSInfo`) backed by `wasi-shim.js` and persisted directly
// inside each VFS node's IndexedDB record (`persistence.mjs`).

#if os(WASI)

import Foundation

// MARK: - WASI Host Imports ("aftertalk_gui")

/// Reads an extended attribute value from the browser WASI VFS (`wasi-shim.js`).
///
/// - When `outCap == 0`, returns the required byte length without writing to `outPtr`.
/// - When `outCap > 0`, copies up to `outCap` bytes into `outPtr` and returns the byte count written.
/// - Returns `-1` when `path` or attribute `name` does not exist.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_vfs_getxattr")
func aftertalk_vfs_getxattr(
    _ pathPtr: UnsafeRawPointer?,
    _ pathLen: Int32,
    _ namePtr: UnsafeRawPointer?,
    _ nameLen: Int32,
    _ outPtr: UnsafeMutableRawPointer?,
    _ outCap: Int32
) -> Int32

/// Sets or replaces an extended attribute on an existing file or directory node in
/// the browser WASI VFS (`wasi-shim.js`), firing the IndexedDB persistence dirty callback.
///
/// Returns `0` on success or `-1` on error (e.g., missing path or empty attribute name).
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_vfs_setxattr")
func aftertalk_vfs_setxattr(
    _ pathPtr: UnsafeRawPointer?,
    _ pathLen: Int32,
    _ namePtr: UnsafeRawPointer?,
    _ nameLen: Int32,
    _ valPtr: UnsafeRawPointer?,
    _ valLen: Int32
) -> Int32

/// Removes an extended attribute from an existing file or directory node in the
/// browser WASI VFS (`wasi-shim.js`), firing the IndexedDB persistence dirty callback.
///
/// Returns `0` on success or `-1` when the path or attribute does not exist.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_vfs_removexattr")
func aftertalk_vfs_removexattr(
    _ pathPtr: UnsafeRawPointer?,
    _ pathLen: Int32,
    _ namePtr: UnsafeRawPointer?,
    _ nameLen: Int32
) -> Int32

/// Lists extended attribute names on a file or directory node in the browser WASI VFS
/// as NUL-separated UTF-8 strings (matching POSIX `listxattr(2)`).
///
/// - When `outCap == 0`, returns the required byte length without writing to `outPtr`.
/// - When `outCap > 0`, copies up to `outCap` bytes into `outPtr` and returns the byte count written.
/// - Returns `-1` when `path` does not exist.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_vfs_listxattr")
func aftertalk_vfs_listxattr(
    _ pathPtr: UnsafeRawPointer?,
    _ pathLen: Int32,
    _ outPtr: UnsafeMutableRawPointer?,
    _ outCap: Int32
) -> Int32

// MARK: - Swift VFS Extended Attribute API

/// Reads and writes extended attributes in the browser's file system.
///
/// Safe Swift wrapper around the browser WASI VFS extended attribute host imports
/// (`aftertalk_vfs_getxattr`, `aftertalk_vfs_setxattr`, `aftertalk_vfs_removexattr`,
/// `aftertalk_vfs_listxattr`).
///
/// Used by `WASIVFSVolume` to store Classic Mac HFS resource forks (`com.apple.ResourceFork`),
/// 32-byte FinderInfo (`com.apple.FinderInfo`), and explicit Apple IIgs GS/OS ProDOS info
/// (`org.aftertalk.ProDOSInfo`) directly on real VFS files in `/home/aftertalk/Shared/`.
enum WASIVFSXattr {
    /// Standard macOS extended attribute name for Classic Mac Resource Fork bytes
    /// (*Inside Macintosh: More Macintosh Toolbox*, Ch. 1).
    static let resourceFork = "com.apple.ResourceFork"

    /// Standard macOS extended attribute name for the 32-byte Classic Mac HFS FinderInfo
    /// (`FInfo + FXInfo` for files, `DInfo + DXInfo` for folders; *Inside AppleTalk, 2nd Ed.*,
    /// Ch. 13, pp. 13-16–13-18).
    static let finderInfo = "com.apple.FinderInfo"

    /// Extended attribute name for explicit 6-byte AFP 2.0+ ProDOS Info (bit 13 `0x2000`;
    /// *Inside AppleTalk, 2nd Ed.*, Ch. 13, pp. 13-18–13-20). Written only when explicitly
    /// set or non-default.
    static let proDOSInfo = "org.aftertalk.ProDOSInfo"

    /// The 16-bit AFP file or directory attributes, such as the locks (*Inside AppleTalk, 2nd Ed.*,
    /// Ch. 13, pp. 13-18 to 13-21). Only written when one is set.
    static let afpAttributes = "org.aftertalk.AFPAttributes"

    /// The creation date as an AFP date, seconds from January 1, 2000 UTC (Ch. 13, p. 13-13).
    static let creationDate = "org.aftertalk.CreationDate"

    /// Queries the byte length of extended attribute `name` on `path` without copying its payload.
    /// Returns `nil` when `path` or `name` does not exist.
    static func size(path: String, name: String) -> Int? {
        let pathBytes = Array(path.utf8)
        let nameBytes = Array(name.utf8)
        guard !pathBytes.isEmpty, !nameBytes.isEmpty else { return nil }
        let needed: Int32 = pathBytes.withUnsafeBytes { pBuf in
            nameBytes.withUnsafeBytes { nBuf in
                aftertalk_vfs_getxattr(
                    pBuf.baseAddress,
                    Int32(pBuf.count),
                    nBuf.baseAddress,
                    Int32(nBuf.count),
                    nil,
                    0
                )
            }
        }
        return needed >= 0 ? Int(needed) : nil
    }

    /// Reads the raw bytes of extended attribute `name` on `path`.
    /// Returns `nil` when `path` or `name` does not exist.
    static func get(path: String, name: String) -> Data? {
        let pathBytes = Array(path.utf8)
        let nameBytes = Array(name.utf8)
        guard !pathBytes.isEmpty, !nameBytes.isEmpty else { return nil }
        let needed: Int32 = pathBytes.withUnsafeBytes { pBuf in
            nameBytes.withUnsafeBytes { nBuf in
                aftertalk_vfs_getxattr(
                    pBuf.baseAddress,
                    Int32(pBuf.count),
                    nBuf.baseAddress,
                    Int32(nBuf.count),
                    nil,
                    0
                )
            }
        }
        guard needed >= 0 else { return nil }
        if needed == 0 { return Data() }

        var data = Data(count: Int(needed))
        let written: Int32 = pathBytes.withUnsafeBytes { pBuf in
            nameBytes.withUnsafeBytes { nBuf in
                data.withUnsafeMutableBytes { outBuf in
                    aftertalk_vfs_getxattr(
                        pBuf.baseAddress,
                        Int32(pBuf.count),
                        nBuf.baseAddress,
                        Int32(nBuf.count),
                        outBuf.baseAddress,
                        needed
                    )
                }
            }
        }
        guard written >= 0 else { return nil }
        if Int(written) < data.count {
            data.removeSubrange(Int(written)..<data.count)
        }
        return data
    }

    /// Writes `value` to extended attribute `name` on `path`.
    /// Returns `true` on success, `false` if `path` does not exist or `name` is empty.
    @discardableResult
    static func set(path: String, name: String, value: Data) -> Bool {
        let pathBytes = Array(path.utf8)
        let nameBytes = Array(name.utf8)
        guard !pathBytes.isEmpty, !nameBytes.isEmpty else { return false }
        let rc: Int32 = pathBytes.withUnsafeBytes { pBuf in
            nameBytes.withUnsafeBytes { nBuf in
                value.withUnsafeBytes { vBuf in
                    aftertalk_vfs_setxattr(
                        pBuf.baseAddress,
                        Int32(pBuf.count),
                        nBuf.baseAddress,
                        Int32(nBuf.count),
                        vBuf.baseAddress,
                        Int32(vBuf.count)
                    )
                }
            }
        }
        return rc == 0
    }

    /// Removes extended attribute `name` from `path`.
    /// Returns `true` if removed, `false` if `path` or `name` did not exist.
    @discardableResult
    static func remove(path: String, name: String) -> Bool {
        let pathBytes = Array(path.utf8)
        let nameBytes = Array(name.utf8)
        guard !pathBytes.isEmpty, !nameBytes.isEmpty else { return false }
        let rc: Int32 = pathBytes.withUnsafeBytes { pBuf in
            nameBytes.withUnsafeBytes { nBuf in
                aftertalk_vfs_removexattr(
                    pBuf.baseAddress,
                    Int32(pBuf.count),
                    nBuf.baseAddress,
                    Int32(nBuf.count)
                )
            }
        }
        return rc == 0
    }

    /// Lists all extended attribute names stored on `path` in sorted order.
    /// Returns `nil` when `path` does not exist.
    static func list(path: String) -> [String]? {
        let pathBytes = Array(path.utf8)
        guard !pathBytes.isEmpty else { return nil }
        let needed: Int32 = pathBytes.withUnsafeBytes { pBuf in
            aftertalk_vfs_listxattr(pBuf.baseAddress, Int32(pBuf.count), nil, 0)
        }
        guard needed >= 0 else { return nil }
        if needed == 0 { return [] }

        var raw = Data(count: Int(needed))
        let written: Int32 = pathBytes.withUnsafeBytes { pBuf in
            raw.withUnsafeMutableBytes { outBuf in
                aftertalk_vfs_listxattr(
                    pBuf.baseAddress,
                    Int32(pBuf.count),
                    outBuf.baseAddress,
                    needed
                )
            }
        }
        guard written >= 0 else { return nil }
        let slice = raw.prefix(Int(written))
        return slice.split(separator: 0, omittingEmptySubsequences: true).compactMap {
            String(bytes: $0, encoding: .utf8)
        }
    }
}

#endif
