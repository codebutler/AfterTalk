// MacZipWriter.swift
// Incremental writer for macOS-Finder-compatible `.zip` archives.

public import Foundation
import ClassicMacFormats

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Writes a macOS-Finder-compatible `.zip` one entry at a time.
///
/// ``MacZipArchive/encode(_:compress:)`` needs every fork of every file in memory at once. An
/// export of a whole AFP volume can be larger than that, so this writer passes each finished
/// record to `sink` and keeps only the central directory (46 bytes plus name and timestamps per
/// record, APPNOTE §4.3.12). At most one entry's forks are in memory at a time.
///
/// Records follow APPNOTE §4.3.6: local file header and data for each entry, then the central
/// directory, then the End of Central Directory record. ZIP64 is not written, so an archive over
/// 4 GiB or with more than 65,535 records throws instead of producing a damaged file.
public struct MacZipWriter {
    /// One physical ZIP record: a file, a directory, or a `__MACOSX` sidecar.
    struct ZipRecord {
        let entryName: String
        let isDirectory: Bool
        let payload: Data
        let creationDate: Date?
        let modificationDate: Date?
    }

    private let compress: Bool
    private let sink: (Data) throws -> Void
    private var centralDirectory = Data()
    private var recordCount = 0
    private var emittedMacOSXDirs: Set<String> = []
    /// Every path used by a file or folder, without the `/` a folder's record name ends in: on disk,
    /// `Note` and `Note/` cannot exist side by side.
    private var takenPaths: Set<String> = []
    /// The path each folder is written under. It differs from the key when a file already had that path.
    private var folderPaths: [String: [String]] = [:]
    private var emittedFolders: Set<String> = []

    /// Bytes passed to the sink so far. 64-bit so the 4 GiB check also works on wasm32.
    public private(set) var bytesWritten: Int64 = 0

    /// - Parameters:
    ///   - compress: Use DEFLATE (method 8) where it is smaller than Store (method 0).
    ///   - sink: Receives the archive bytes in order.
    public init(compress: Bool = true, sink: @escaping (Data) throws -> Void) {
        self.compress = compress
        self.sink = sink
    }

    /// Append one file or folder, followed by its `__MACOSX/._<name>` AppleDouble sidecar if it
    /// has a resource fork or FinderInfo.
    ///
    /// - Throws: ``ClassicMacArchiveError`` for an unsafe path or an exceeded ZIP limit, or the
    ///   sink's own error. The archive is unusable after a throw.
    public mutating func append(_ entry: MacZipEntry) throws {
        let expanded = try expand(entry)
        for record in expanded.regular + expanded.sidecars { try write(record) }
    }

    /// Write the central directory and the End of Central Directory record (APPNOTE §4.3.16).
    /// Nothing may be appended afterwards.
    public mutating func finish() throws {
        guard let cdOffset = UInt32(exactly: bytesWritten),
              let cdSize = UInt32(exactly: centralDirectory.count),
              let totalEntries = UInt16(exactly: recordCount) else {
            throw ClassicMacArchiveError.corruptedStructure("ZIP central directory exceeds 4 GiB standard ZIP limit")
        }
        var trailer = centralDirectory
        MacZipArchive.appendUInt32LE(&trailer, MacZipArchive.eocdSignature)
        MacZipArchive.appendUInt16LE(&trailer, 0) // disk number
        MacZipArchive.appendUInt16LE(&trailer, 0) // disk with CD start
        MacZipArchive.appendUInt16LE(&trailer, totalEntries)
        MacZipArchive.appendUInt16LE(&trailer, totalEntries)
        MacZipArchive.appendUInt32LE(&trailer, cdSize)
        MacZipArchive.appendUInt32LE(&trailer, cdOffset)
        MacZipArchive.appendUInt16LE(&trailer, 0) // archive comment length
        try emit(trailer)
    }

    private mutating func emit(_ bytes: Data) throws {
        try sink(bytes)
        bytesWritten += Int64(bytes.count)
    }

    /// Reserve the path of a new item in the folder `parent`, with a number in its name if the path is taken.
    private mutating func reservePath(_ name: String, in parent: [String]) -> [String] {
        let dot = name.lastIndex(of: ".").flatMap { $0 == name.startIndex ? nil : $0 } ?? name.endIndex
        var path = parent + [name]
        var number = 2
        while !takenPaths.insert(path.joined(separator: "/")).inserted {
            path = parent + ["\(name[..<dot]) \(number)\(name[dot...])"]
            number += 1
        }
        return path
    }

    /// The path a folder is written under, the same one for everything inside it.
    private mutating func folderPath(for components: [String]) -> [String] {
        guard let name = components.last else { return [] }
        let key = components.joined(separator: "/")
        if let known = folderPaths[key] { return known }
        let path = reservePath(name, in: folderPath(for: Array(components.dropLast())))
        folderPaths[key] = path
        return path
    }

    /// Turn one entry into its physical records. A folder that was already written is dropped, a
    /// file or folder whose path is taken by another item gets a number, and
    /// each `__MACOSX` parent folder is produced once per archive.
    mutating func expand(_ entry: MacZipEntry) throws -> (regular: [ZipRecord], sidecars: [ZipRecord]) {
        var records: [ZipRecord] = []
        var sidecarRecords: [ZipRecord] = []
        let validated = try MacZipArchive.validateEncodeComponents(entry.pathComponents)
        // Two Mac items can end up with one path here, for example when a character is replaced. Keep both.
        let cleanComponents = if entry.isDirectory {
            folderPath(for: validated)
        } else {
            reservePath(validated[validated.count - 1], in: folderPath(for: Array(validated.dropLast())))
        }
        let basePath = cleanComponents.joined(separator: "/")
        let zipName = entry.isDirectory ? "\(basePath)/" : basePath

        if !entry.isDirectory || emittedFolders.insert(basePath).inserted {
            records.append(ZipRecord(
                entryName: zipName,
                isDirectory: entry.isDirectory,
                payload: entry.isDirectory ? Data() : entry.dataFork,
                creationDate: entry.creationDate,
                modificationDate: entry.modificationDate
            ))
        }

        // Emit `__MACOSX/.../._<name>` AppleDouble v2 sidecar when resource fork, FinderInfo,
        // or explicit Classic Mac dates beyond DOS/UT are present.
        if entry.needsAppleDoubleSidecar {
            // Emit `__MACOSX/` and intermediate `__MACOSX/<parent>/` directory entries once,
            // mirroring macOS Finder / `ditto -ck --sequesterRsrc`.
            if emittedMacOSXDirs.insert("__MACOSX/").inserted {
                sidecarRecords.append(ZipRecord(
                    entryName: "__MACOSX/",
                    isDirectory: true,
                    payload: Data(),
                    creationDate: nil,
                    modificationDate: entry.modificationDate
                ))
            }
            var prefix = "__MACOSX"
            for parentComp in cleanComponents.dropLast() {
                prefix += "/\(parentComp)"
                let dirName = "\(prefix)/"
                if emittedMacOSXDirs.insert(dirName).inserted {
                    sidecarRecords.append(ZipRecord(
                        entryName: dirName,
                        isDirectory: true,
                        payload: Data(),
                        creationDate: nil,
                        modificationDate: entry.modificationDate
                    ))
                }
            }

            let fiData = entry.finderInfo?.data
            let rsrcData = entry.isDirectory || entry.resourceFork.isEmpty ? nil : entry.resourceFork
            // Emit exact 2-entry macOS `copyfile(3)` / `ditto` AppleDouble v2 layout (ID 9 then ID 2)
            // so macOS Finder Archive Utility and `/usr/bin/ditto -xk` restore FinderInfo and
            // ResourceFork natively. Creation & modification timestamps are carried in ZIP `0x5455` (`UT`).
            let adPayload = AppleDouble.buildMacOSCopyfile(
                finderInfo: fiData,
                resourceFork: rsrcData
            )
            let sidecarName = "\(prefix)/._\(cleanComponents[cleanComponents.count - 1])"
            sidecarRecords.append(ZipRecord(
                entryName: sidecarName,
                isDirectory: false,
                payload: adPayload,
                creationDate: entry.creationDate,
                modificationDate: entry.modificationDate
            ))
        }
        return (records, sidecarRecords)
    }

    /// Write one record's local header and data, and remember its central directory header.
    mutating func write(_ rec: ZipRecord) throws {
        guard recordCount < Int(UInt16.max) else {
            throw ClassicMacArchiveError.corruptedStructure("ZIP entry count exceeds 65,535 limit")
        }
        let nameBytes = Data(rec.entryName.utf8)
        guard nameBytes.count <= Int(UInt16.max) else {
            throw ClassicMacArchiveError.invalidFormat("ZIP entry path exceeds 65,535 UTF-8 bytes")
        }

        let uncompressed = rec.payload
        let crc32 = ClassicMacCRC.crc32(uncompressed)

        // Compress with RFC 1951 DEFLATE (method 8) if enabled and strictly smaller than Store.
        let method: UInt16
        let storedBytes: Data
        if compress && !rec.isDirectory && !uncompressed.isEmpty {
            let deflated = DeflateCodec.deflateRaw(uncompressed)
            if deflated.count < uncompressed.count {
                method = MacZipArchive.methodDeflate
                storedBytes = deflated
            } else {
                method = MacZipArchive.methodStore
                storedBytes = uncompressed
            }
        } else {
            method = MacZipArchive.methodStore
            storedBytes = uncompressed
        }

        guard UInt32(exactly: storedBytes.count) != nil,
              UInt32(exactly: uncompressed.count) != nil,
              UInt32(exactly: bytesWritten) != nil else {
            throw ClassicMacArchiveError.corruptedStructure("ZIP archive exceeds 4 GiB standard ZIP limit")
        }

        let localHeaderOffset = UInt32(bytesWritten)
        let (dosTime, dosDate) = MacZipArchive.dosTimeDate(from: rec.modificationDate ?? rec.creationDate)
        let localExtra = MacZipArchive.buildExtendedTimestampExtra(
            modificationDate: rec.modificationDate,
            creationDate: rec.creationDate,
            isCentralDirectory: false
        )
        let cdExtra = MacZipArchive.buildExtendedTimestampExtra(
            modificationDate: rec.modificationDate,
            creationDate: rec.creationDate,
            isCentralDirectory: true
        )

        // Version needed: 20 (2.0) for Deflate or directories, 10 (1.0) for plain stored files.
        let versionNeeded: UInt16 = (method == MacZipArchive.methodDeflate || rec.isDirectory) ? 20 : 10
        // Version made by: UNIX (3 << 8) | ZIP 2.0 (20) = 0x0314.
        let versionMadeBy: UInt16 = (3 << 8) | 20
        // External attributes: UNIX mode in high 16 bits + MS-DOS directory bit (0x10) in low byte.
        let externalAttrs: UInt32 = rec.isDirectory
            ? ((UInt32(0o040755) << 16) | 0x10)
            : (UInt32(0o100644) << 16)

        var header = Data()
        // Local File Header (30 bytes + filename + extra, APPNOTE §4.3.7).
        MacZipArchive.appendUInt32LE(&header, MacZipArchive.localHeaderSignature)
        MacZipArchive.appendUInt16LE(&header, versionNeeded)
        MacZipArchive.appendUInt16LE(&header, MacZipArchive.flagUTF8)
        MacZipArchive.appendUInt16LE(&header, method)
        MacZipArchive.appendUInt16LE(&header, dosTime)
        MacZipArchive.appendUInt16LE(&header, dosDate)
        MacZipArchive.appendUInt32LE(&header, crc32)
        MacZipArchive.appendUInt32LE(&header, UInt32(storedBytes.count))
        MacZipArchive.appendUInt32LE(&header, UInt32(uncompressed.count))
        MacZipArchive.appendUInt16LE(&header, UInt16(nameBytes.count))
        MacZipArchive.appendUInt16LE(&header, UInt16(localExtra.count))
        header.append(nameBytes)
        header.append(localExtra)
        try emit(header)
        try emit(storedBytes)

        // Central Directory File Header (46 bytes + filename + extra, APPNOTE §4.3.12).
        MacZipArchive.appendUInt32LE(&centralDirectory, MacZipArchive.centralDirSignature)
        MacZipArchive.appendUInt16LE(&centralDirectory, versionMadeBy)
        MacZipArchive.appendUInt16LE(&centralDirectory, versionNeeded)
        MacZipArchive.appendUInt16LE(&centralDirectory, MacZipArchive.flagUTF8)
        MacZipArchive.appendUInt16LE(&centralDirectory, method)
        MacZipArchive.appendUInt16LE(&centralDirectory, dosTime)
        MacZipArchive.appendUInt16LE(&centralDirectory, dosDate)
        MacZipArchive.appendUInt32LE(&centralDirectory, crc32)
        MacZipArchive.appendUInt32LE(&centralDirectory, UInt32(storedBytes.count))
        MacZipArchive.appendUInt32LE(&centralDirectory, UInt32(uncompressed.count))
        MacZipArchive.appendUInt16LE(&centralDirectory, UInt16(nameBytes.count))
        MacZipArchive.appendUInt16LE(&centralDirectory, UInt16(cdExtra.count))
        MacZipArchive.appendUInt16LE(&centralDirectory, 0) // comment length
        MacZipArchive.appendUInt16LE(&centralDirectory, 0) // disk number start
        MacZipArchive.appendUInt16LE(&centralDirectory, 0) // internal file attributes
        MacZipArchive.appendUInt32LE(&centralDirectory, externalAttrs)
        MacZipArchive.appendUInt32LE(&centralDirectory, localHeaderOffset)
        centralDirectory.append(nameBytes)
        centralDirectory.append(cdExtra)
        recordCount += 1
    }
}

#if !os(WASI)
/// Streams a Mac `.zip` to disk and puts it in place only when it is complete.
///
/// The archive grows in a hidden file next to the destination, so a cancelled or failed export
/// never leaves a truncated `.zip` and never damages a file that was already there.
///
/// Not `Sendable`: use one instance from one task.
public final class MacZipFileWriter {
    private let destination: URL
    /// The incomplete archive, for a caller that has to remove it when the process is interrupted.
    public let partial: URL
    private let handle: FileHandle
    private var writer: MacZipWriter
    private var isOpen = true

    /// Bytes written so far.
    public var bytesWritten: Int64 { writer.bytesWritten }

    /// Create the partial file next to `destination`.
    public init(destination: URL, compress: Bool = true) throws {
        self.destination = destination
        partial = destination.deletingLastPathComponent()
            .appendingPathComponent(".aftertalk-\(UUID().uuidString).partial")
        guard FileManager.default.createFile(atPath: partial.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            handle = try FileHandle(forWritingTo: partial)
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
        let handle = self.handle
        writer = MacZipWriter(compress: compress) { try handle.write(contentsOf: $0) }
    }

    /// Append one file or folder.
    public func append(_ entry: MacZipEntry) throws { try writer.append(entry) }

    /// Complete the archive and move it over the destination with an atomic `rename(2)`.
    public func finish() throws {
        try writer.finish()
        // Any throw from here on leaves `isOpen` set, so `deinit` removes the partial file.
        try handle.close()
        guard unsafe rename(partial.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        isOpen = false
    }

    deinit {
        // Not finished: the export was cancelled or failed, so remove what was written.
        guard isOpen else { return }
        try? handle.close()
        try? FileManager.default.removeItem(at: partial)
    }
}
#endif
