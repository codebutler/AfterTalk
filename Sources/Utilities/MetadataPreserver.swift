// MetadataPreserver.swift
// Utilities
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

    /// Set FinderInfo on local file via extended attributes
    public static func setFinderInfo(_ info: FinderInfo, at path: String) {
        let data = info.data
        unsafe data.withUnsafeBytes { buffer in
            _ = unsafe setxattr(path, finderInfoAttr, buffer.baseAddress, 32, 0, 0)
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
}
#else
#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

#if os(WASI)
// Stub for WASI - FinderInfo is macOS-specific
public enum MetadataPreserver {
    public static func getFinderInfo(at path: String) -> FinderInfo? { nil }
    public static func setFinderInfo(_ info: FinderInfo, at path: String) {}
    public static func readResourceFork(at path: String) -> Data? { nil }
}
#else
// Cross-platform Linux fallback using AppleDouble (._filename) sidecars
public enum MetadataPreserver {
    private static func appleDoubleURL(for path: String) -> URL {
        let url = URL(fileURLWithPath: path)
        return url.deletingLastPathComponent().appendingPathComponent("._" + url.lastPathComponent)
    }

    public static func getFinderInfo(at path: String) -> FinderInfo? {
        guard let data = try? Data(contentsOf: appleDoubleURL(for: path)),
              let parsed = AppleDouble.parse(data),
              let fi = parsed.finderInfo,
              fi.count >= 32 else {
            return nil
        }
        // macOS keeps extended attributes inside this entry, after the 32 bytes of Finder
        // information (RFC 1740 entry ID 9), so the entry is often longer.
        return FinderInfo(data: Data(fi.prefix(32)))
    }

    public static func setFinderInfo(_ info: FinderInfo, at path: String) {
        let sidecar = appleDoubleURL(for: path)
        let existingRsrc = (try? Data(contentsOf: sidecar))
            .flatMap { AppleDouble.parse($0) }?.resourceFork
        let encoded = AppleDouble.build(finderInfo: info.data, resourceFork: existingRsrc)
        try? encoded.write(to: sidecar, options: .atomic)
    }

    public static func readResourceFork(at path: String) -> Data? {
        guard let data = try? Data(contentsOf: appleDoubleURL(for: path)),
              let parsed = AppleDouble.parse(data),
              let rsrc = parsed.resourceFork,
              !rsrc.isEmpty else {
            return nil
        }
        return rsrc
    }

    public static func writeResourceFork(_ resourceFork: Data, at path: String, finderInfo: FinderInfo?) throws {
        let sidecar = appleDoubleURL(for: path)
        let encoded = AppleDouble.build(finderInfo: finderInfo?.data, resourceFork: resourceFork)
        try encoded.write(to: sidecar, options: .atomic)
    }
}
#endif
#endif
