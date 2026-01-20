// MetadataPreserver.swift
// ClassicShareCLI
//
// Local FinderInfo handling via extended attributes
// Note: FinderInfo is a macOS concept and these APIs are macOS-only

#if os(macOS)
import Foundation
import Darwin
import Utilities

enum MetadataPreserver {
    private static let finderInfoAttr = "com.apple.FinderInfo"

    /// Get FinderInfo from local file's extended attributes
    static func getFinderInfo(at path: String) -> FinderInfo? {
        let size = getxattr(path, finderInfoAttr, nil, 0, 0, 0)
        guard size == 32 else { return nil }

        var buffer = [UInt8](repeating: 0, count: 32)
        let result = getxattr(path, finderInfoAttr, &buffer, 32, 0, 0)
        guard result == 32 else { return nil }

        return FinderInfo(data: Data(buffer))
    }

    /// Set FinderInfo on local file via extended attributes
    static func setFinderInfo(_ info: FinderInfo, at path: String) {
        let data = info.data
        data.withUnsafeBytes { buffer in
            _ = setxattr(path, finderInfoAttr, buffer.baseAddress, 32, 0, 0)
        }
    }
}
#else
import Foundation
import Utilities

// Stub for Linux - FinderInfo is macOS-specific
enum MetadataPreserver {
    static func getFinderInfo(at path: String) -> FinderInfo? { nil }
    static func setFinderInfo(_ info: FinderInfo, at path: String) {}
}
#endif
