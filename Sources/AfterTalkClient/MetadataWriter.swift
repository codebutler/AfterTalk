// MetadataWriter.swift
// AfterTalkClient
//
// Writing Classic Mac metadata onto a local file.
//
// macOS stores resource forks and Finder info as extended attributes; Linux has
// neither, so the same information goes into an AppleDouble sidecar. Either way
// a failure is reported rather than dropped: a file that arrives without its
// resource fork is not the file that was asked for, and the user needs to know.

public import Foundation
import Utilities

#if canImport(Darwin)
import Darwin
#endif

public enum MetadataWriter {

    /// Writes Finder information.
    public static func writeFinderInfo(_ finderInfo: Data, to url: URL) throws {
        guard finderInfo.count >= 32 else {
            throw TransferError.metadataFailed("Finder info must be 32 bytes")
        }
        let payload = Data(finderInfo.prefix(32))

        #if canImport(Darwin)
        try setExtendedAttribute(
            name: ClassicMacMetadata.finderInfo, value: payload, url: url)
        #else
        try updateAppleDouble(for: url) { existing in
            AppleDouble.build(
                finderInfo: payload,
                resourceFork: existing.flatMap { AppleDouble.parse($0)?.resourceFork }
            )
        }
        #endif
    }

    /// Writes a resource fork.
    public static func writeResourceFork(_ data: Data, to url: URL) throws {
        guard !data.isEmpty else { return }

        #if canImport(Darwin)
        try setExtendedAttribute(
            name: ClassicMacMetadata.resourceFork, value: data, url: url)
        #else
        try updateAppleDouble(for: url) { existing in
            AppleDouble.build(
                finderInfo: existing.flatMap { AppleDouble.parse($0)?.finderInfo },
                resourceFork: data
            )
        }
        #endif
    }

    /// Sets the modification date.
    public static func writeModificationDate(_ date: Date, to url: URL) throws {
        do {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        } catch {
            throw TransferError.metadataFailed(
                "could not set the modification date: \(error.localizedDescription)")
        }
    }

    /// Reads a resource fork back off a local file, if it has one.
    public static func readResourceFork(at url: URL) -> Data? {
        #if canImport(Darwin)
        return getExtendedAttribute(name: ClassicMacMetadata.resourceFork, url: url)
        #else
        guard let raw = try? Data(contentsOf: appleDoubleURL(for: url)) else { return nil }
        return AppleDouble.parse(raw)?.resourceFork
        #endif
    }

    /// The size of a local file's resource fork, without reading it.
    ///
    /// Callers that only need a size — a progress threshold, a total — should
    /// not pay for the bytes.
    public static func resourceForkLength(at url: URL) -> Int64 {
        #if canImport(Darwin)
        let length = getxattr(url.path, ClassicMacMetadata.resourceFork, nil, 0, 0, 0)
        return length > 0 ? Int64(length) : 0
        #else
        guard let raw = try? Data(contentsOf: appleDoubleURL(for: url)) else { return 0 }
        return Int64(AppleDouble.parse(raw)?.resourceFork?.count ?? 0)
        #endif
    }

    /// Reads Finder information back off a local file, if it has any.
    public static func readFinderInfo(at url: URL) -> Data? {
        #if canImport(Darwin)
        return getExtendedAttribute(name: ClassicMacMetadata.finderInfo, url: url)
        #else
        guard let raw = try? Data(contentsOf: appleDoubleURL(for: url)) else { return nil }
        return AppleDouble.parse(raw)?.finderInfo
        #endif
    }

    // MARK: - Platform specifics

    #if canImport(Darwin)
    private static func setExtendedAttribute(name: String, value: Data, url: URL) throws {
        let result = value.withUnsafeBytes { raw in
            setxattr(url.path, name, raw.baseAddress, raw.count, 0, 0)
        }
        guard result == 0 else {
            // Previously the return value was discarded, so a filesystem that
            // does not support extended attributes lost the metadata silently.
            throw TransferError.metadataFailed("setxattr \(name) failed with errno \(errno)")
        }
    }

    private static func getExtendedAttribute(name: String, url: URL) -> Data? {
        let length = getxattr(url.path, name, nil, 0, 0, 0)
        guard length > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: length)
        let read = buffer.withUnsafeMutableBytes { raw in
            getxattr(url.path, name, raw.baseAddress, raw.count, 0, 0)
        }
        guard read > 0 else { return nil }
        return Data(buffer.prefix(read))
    }
    #endif

    /// The AppleDouble sidecar path for a file.
    public static func appleDoubleURL(for url: URL) -> URL {
        url.deletingLastPathComponent()
            .appendingPathComponent("._" + url.lastPathComponent)
    }

    private static func updateAppleDouble(for url: URL, transform: (Data?) -> Data) throws {
        let sidecar = appleDoubleURL(for: url)
        let existing = try? Data(contentsOf: sidecar)

        // A sidecar that is present but unparseable is a visible problem, not
        // something to overwrite in silence — it may be someone else's data.
        if let existing, !existing.isEmpty, AppleDouble.parse(existing) == nil {
            throw TransferError.metadataFailed(
                "\(sidecar.lastPathComponent) exists but is not a valid AppleDouble file")
        }

        let updated = transform(existing)
        do {
            #if os(WASI)
            try updated.write(to: sidecar)
            #else
            try updated.write(to: sidecar, options: .atomic)
            #endif
        } catch {
            throw TransferError.metadataFailed(
                "could not write \(sidecar.lastPathComponent): \(error.localizedDescription)")
        }
    }
}
