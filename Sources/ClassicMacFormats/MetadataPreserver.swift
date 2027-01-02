// MetadataPreserver.swift
// ClassicMacFormats
//
// Local FinderInfo handling via extended attributes
// Note: FinderInfo is a macOS concept and these APIs are macOS-only

#if os(macOS)
#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Darwin

/// Reads and writes Finder info and resource forks of local files, natively on macOS and as AppleDouble
/// files elsewhere.
public enum MetadataPreserver {
    private static let finderInfoAttr = "com.apple.FinderInfo"

    /// Get FinderInfo from local file's extended attributes
    public static func getFinderInfo(at path: String) -> FinderInfo? {
        let size = unsafe getxattr(path, finderInfoAttr, nil, 0, 0, 0)
        guard size == 32 else { return nil }

        var buffer = [UInt8](repeating: 0, count: 32)
        let result = unsafe getxattr(path, finderInfoAttr, &buffer, 32, 0, 0)
        guard result == 32 else { return nil }

        return FinderInfo(data: Data(buffer))
    }

    /// Set FinderInfo on local file via extended attributes.
    ///
    /// - Returns: `false` when the disk does not store it.
    @discardableResult
    public static func setFinderInfo(_ info: FinderInfo, at path: String) -> Bool {
        let data = info.data
        return unsafe data.withUnsafeBytes { buffer in
            unsafe setxattr(path, finderInfoAttr, buffer.baseAddress, 32, 0, 0) == 0
        }
    }

    /// Read resource fork from local file's named fork
    public static func readResourceFork(at path: String) -> Data? {
        let rsrcPath = path + "/..namedfork/rsrc"
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: rsrcPath)), !data.isEmpty else {
            return nil
        }
        return data
    }

    /// Store a resource fork and, if there is one, the Finder info with a local file.
    public static func writeResourceFork(_ resourceFork: Data, at path: String, finderInfo: FinderInfo?) throws {
        try resourceFork.write(to: URL(fileURLWithPath: path + "/..namedfork/rsrc"))
        if let finderInfo, !setFinderInfo(finderInfo, at: path) {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: path])
        }
    }
}
#else
#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

#if os(WASI)
// Stub for WASI - FinderInfo is macOS-specific
/// Reads and writes Finder info and resource forks of local files, natively on macOS and as AppleDouble
/// files elsewhere.
public enum MetadataPreserver {
    public static func getFinderInfo(at path: String) -> FinderInfo? { nil }
    @discardableResult
    public static func setFinderInfo(_ info: FinderInfo, at path: String) -> Bool { true }
    public static func readResourceFork(at path: String) -> Data? { nil }
}
#else
// Cross-platform Linux fallback using AppleDouble (._filename) sidecars
/// Reads and writes Finder info and resource forks of local files, natively on macOS and as AppleDouble
/// files elsewhere.
public enum MetadataPreserver {
    /// Where the sidecar of the file at `path` is.
    public static func appleDoubleURL(for path: String) -> URL {
        let url = URL(fileURLWithPath: path)
        return url.deletingLastPathComponent().appendingPathComponent("._" + url.lastPathComponent)
    }

    /// A link in its place is not followed: it could lead out of the folders that somebody may read.
    private static func readSidecar(of path: String) -> AppleDouble.ParsedData? {
        let url = appleDoubleURL(for: path)
        guard !url.isSymbolicLinkItself, let data = try? Data(contentsOf: url) else { return nil }
        return AppleDouble.parse(data)
    }

    public static func getFinderInfo(at path: String) -> FinderInfo? {
        guard let parsed = readSidecar(of: path),
              let fi = parsed.finderInfo,
              fi.count >= 32 else {
            return nil
        }
        // macOS keeps extended attributes inside this entry, after the 32 bytes of Finder
        // information (RFC 1740 entry ID 9), so the entry is often longer.
        return FinderInfo(data: Data(fi.prefix(32)))
    }

    /// Set FinderInfo in the file's sidecar, keeping its resource fork, dates and extended attributes.
    ///
    /// - Returns: `false` when the sidecar could not be written, or holds something else.
    @discardableResult
    public static func setFinderInfo(_ info: FinderInfo, at path: String) -> Bool {
        do {
            try updateSidecar(at: path) { existing, file in
                AppleDouble.replacingFinderInfo(info.data, in: file)
                    ?? AppleDouble.build(finderInfo: info.data, resourceFork: existing?.resourceFork, dates: existing?.dates)
            }
            return true
        } catch {
            return false
        }
    }

    /// Replace the file's sidecar, handing its current contents to `build`, parsed and as they are. A sidecar that exists but can't be read
    /// is left alone: it may hold the only copy of a resource fork.
    private static func updateSidecar(at path: String, build: (AppleDouble.ParsedData?, Data) -> Data) throws {
        let sidecar = appleDoubleURL(for: path)
        var existing: AppleDouble.ParsedData?
        var data = Data()
        if FileManager.default.fileExists(atPath: sidecar.path) {
            data = try Data(contentsOf: sidecar)
            existing = AppleDouble.parse(data)
            guard existing != nil || data.isEmpty else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: sidecar.path])
            }
        }
        try build(existing, data).write(to: sidecar, options: .atomic)
    }

    public static func readResourceFork(at path: String) -> Data? {
        guard let parsed = readSidecar(of: path),
              let rsrc = parsed.resourceFork,
              !rsrc.isEmpty else {
            return nil
        }
        return rsrc
    }

    /// Delete the sidecar of a file that has been replaced, so that the new file does not get the old one's
    /// resource fork and Finder information. A `._` file that is not AppleDouble is not ours and stays.
    public static func removeSidecar(at path: String) throws {
        let sidecar = appleDoubleURL(for: path)
        guard let data = try? Data(contentsOf: sidecar), AppleDouble.parse(data) != nil else { return }
        try FileManager.default.removeItem(at: sidecar)
    }

    /// Store a resource fork in the file's sidecar. Without `finderInfo`, the sidecar keeps what it has.
    public static func writeResourceFork(_ resourceFork: Data, at path: String, finderInfo: FinderInfo?) throws {
        try updateSidecar(at: path) { existing, _ in
            AppleDouble.build(
                finderInfo: finderInfo?.data ?? existing?.finderInfo,
                resourceFork: resourceFork,
                dates: existing?.dates
            )
        }
    }
}
#endif
#endif
import Utilities
