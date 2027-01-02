// ClassicMacUnpacker.swift
// ClassicMacArchives
//
// Pure-Swift recursive multi-layer Classic Mac archive unpacker.
// Automatically peels nested BinHex 4.0 (.hqx) -> MacBinary I/II/III (.bin) ->
// StuffIt Classic/5 (.sit) -> macOS ZIP (.zip) -> HFS / Disk Copy 4.2 / NDIF / APM
// disk images (.dsk, .img, .smi) while preserving 100% of data forks, resource forks,
// 32-byte FinderInfo, Type/Creator codes, and creation/modification timestamps
// (WASI/Linux/macOS safe, .strictMemorySafety()).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import ClassicMacFormats

/// Policy controlling how ``ClassicMacUnpacker`` responds when an inner file inside an already
/// unpacked container still matches a supported archive signature at ``ClassicMacUnpackOptions/maxDepth``.
///
/// - ``keepAsLeaf``: Stop recursing at `maxDepth`, emit the inner archive file intact as a leaf
///   ``ClassicMacUnpackedNode/file(_:)``, and set ``ClassicMacUnpackResult/hitDepthLimit`` to `true`.
///   This keeps legitimate deep Macintosh Garden distributions usable (e.g., an HFS disk image at
///   layer 4 that happens to contain a legacy `.sit` extra) while strictly bounding recursion depth.
/// - ``fail``: Throw ``ClassicMacArchiveError/archiveLimitExceeded(_:)`` whenever archive nesting
///   exceeds `maxDepth`.
public enum ClassicMacUnpackDepthLimitPolicy: String, Equatable, Sendable {
    /// Leave archives beyond `maxDepth` intact as leaf files and record `hitDepthLimit = true`.
    case keepAsLeaf
    /// Leave archives beyond `maxDepth` as they are and say nothing: the caller only wants the outer ones unpacked.
    case keepWithoutWarning
    /// Abort unpacking with ``ClassicMacArchiveError/archiveLimitExceeded(_:)``.
    case fail
}

/// Safety guards and decoding options for ``ClassicMacUnpacker``.
///
/// Defends against zip bombs, BinHex RLE90 expansion bombs, StuffIt decompression bombs,
/// deeply nested wrapper chains, and maliciously huge HFS/archive entry counts using 64-bit
/// byte counters safe across both 64-bit native hosts and 32-bit `wasm32` WASI targets.
public struct ClassicMacUnpackOptions: Equatable, Sendable {
    /// Maximum number of nested archive layers to peel (default `4`, covering typical 4-layer
    /// Macintosh Garden chains such as `.hqx` -> `.bin` -> `.sit` -> `.img`).
    public var maxDepth: Int

    /// Maximum cumulative unpacked byte count (data fork + resource fork) permitted across all
    /// emitted files (default 256 MiB).
    public var maxTotalBytes: Int64

    /// Maximum unpacked byte count (data fork + resource fork) permitted for any single file or
    /// intermediate decoded payload (default 128 MiB).
    public var maxSingleFileBytes: Int64

    /// Maximum total number of file and directory entries permitted across the unpacked tree
    /// (default 4,096).
    public var maxFileCount: Int

    /// When `true`, peels Classic HFS, Disk Copy 4.2, Disk Copy 6.x NDIF (`'bcem'`), and
    /// Apple Partition Map disk images (`.dsk`, `.img`, `.smi`) into folder trees.
    public var unpackDiskImages: Bool

    /// When `true`, peels PKZIP / lossless macOS `.zip` (`__MACOSX` AppleDouble v2) archives.
    public var unpackMacZip: Bool

    /// Behavior when an inner file at `maxDepth` is itself a recognized archive container.
    public var depthLimitPolicy: ClassicMacUnpackDepthLimitPolicy

    /// Default safety configuration (`maxDepth: 4`, `maxTotalBytes: 256 MiB`,
    /// `maxSingleFileBytes: 128 MiB`, `maxFileCount: 4,096`, disk images & `.zip` enabled).
    public static let defaultOptions = ClassicMacUnpackOptions()

    /// Unpacks one archive and leaves the archives inside it as they are, like a plain "unzip".
    public static let outerArchiveOnly = ClassicMacUnpackOptions(
        maxDepth: 1, maxFileCount: MacZipArchive.defaultMaxEntries, depthLimitPolicy: .keepWithoutWarning
    )

    /// Initialize unpack options with explicit safety limits and layer toggles.
    public init(
        maxDepth: Int = 4,
        maxTotalBytes: Int64 = 256 * 1024 * 1024,
        maxSingleFileBytes: Int64 = 128 * 1024 * 1024,
        maxFileCount: Int = 4096,
        unpackDiskImages: Bool = true,
        unpackMacZip: Bool = true,
        depthLimitPolicy: ClassicMacUnpackDepthLimitPolicy = .keepAsLeaf
    ) {
        self.maxDepth = max(1, maxDepth)
        self.maxTotalBytes = max(1, maxTotalBytes)
        self.maxSingleFileBytes = max(1, maxSingleFileBytes)
        self.maxFileCount = max(1, maxFileCount)
        self.unpackDiskImages = unpackDiskImages
        self.unpackMacZip = unpackMacZip
        self.depthLimitPolicy = depthLimitPolicy
    }
}

/// Record describing one archive or disk-image layer peeled by ``ClassicMacUnpacker``.
///
/// Layers are recorded in peel order so callers (Platinum Finder summary banners, CLI dry-run
/// output, and MCP JSON payloads) can show the exact chain unwrapped, such as
/// `BinHex 4.0 -> MacBinary III -> StuffIt 5 -> Disk Copy 4.2`.
public struct ClassicMacUnpackLayer: Equatable, Sendable {
    /// Zero-based recursion depth at which this layer was peeled (`0` = outermost container).
    public let depth: Int

    /// High-level format family detected for this layer.
    public let format: ClassicMacArchiveFormat

    /// Human-readable format and container version label (e.g., `"BinHex 4.0"`, `"MacBinary III"`,
    /// `"StuffIt 5"`, `"Disk Copy 6 NDIF"`, `"Mac .zip"`).
    public let label: String

    /// Filename or HFS volume name of the container peeled at this step.
    public let sourceName: String

    /// Initialize an unwrapped layer descriptor.
    public init(depth: Int, format: ClassicMacArchiveFormat, label: String, sourceName: String) {
        self.depth = depth
        self.format = format
        self.label = label
        self.sourceName = sourceName
    }
}

/// A folder in the unpacked Classic Mac tree carrying optional 32-byte HFS `FinderInfo`
/// (`DInfo` + `DXInfo`), creation/modification timestamps, and ordered child nodes.
///
/// Mirrors the Classic Mac OS File Manager directory catalog record (*Inside Macintosh: Files*,
/// Ch. 2, `cdrDirRec`, pp. 2-71..2-73) so directory Finder flags, label colors, window rectangles,
/// and timestamps survive recursive unpacking and AFP upload intact.
public struct ClassicMacUnpackedDirectory: Equatable, Sendable {
    /// Classic Mac folder name (decoded from MacRoman/UTF-8).
    public var name: String

    /// Optional 32-byte Classic Mac directory `FinderInfo` (`DInfo` + `DXInfo`).
    public var finderInfo: FinderInfo?

    /// Folder creation timestamp (converted from Mac 1904-epoch seconds when available).
    public var creationDate: Date?

    /// Folder modification timestamp (converted from Mac 1904-epoch seconds when available).
    public var modificationDate: Date?

    /// Ordered child files and subfolders contained within this directory.
    public var children: [ClassicMacUnpackedNode]

    /// Initialize an unpacked Classic Mac directory node.
    public init(
        name: String,
        finderInfo: FinderInfo? = nil,
        creationDate: Date? = nil,
        modificationDate: Date? = nil,
        children: [ClassicMacUnpackedNode] = []
    ) {
        self.name = name
        self.finderInfo = finderInfo
        self.creationDate = creationDate
        self.modificationDate = modificationDate
        self.children = children
    }

    /// Memberwise equality comparing optional `FinderInfo` by its 32-byte wire payload.
    public static func == (lhs: ClassicMacUnpackedDirectory, rhs: ClassicMacUnpackedDirectory) -> Bool {
        lhs.name == rhs.name
            && lhs.finderInfo?.isDirectory == rhs.finderInfo?.isDirectory
            && lhs.finderInfo?.data == rhs.finderInfo?.data
            && lhs.creationDate == rhs.creationDate
            && lhs.modificationDate == rhs.modificationDate
            && lhs.children == rhs.children
    }
}

/// A ready-to-write file or folder emitted by ``ClassicMacUnpacker``.
public enum ClassicMacUnpackedNode: Equatable, Sendable {
    /// A Classic Mac file carrying complete data fork, resource fork, 32-byte FinderInfo, and timestamps.
    case file(ClassicMacFile)

    /// A Classic Mac directory with optional 32-byte directory FinderInfo, timestamps, and child nodes.
    case directory(ClassicMacUnpackedDirectory)

    /// Leaf name of this file or directory.
    public var name: String {
        switch self {
        case .file(let f): return f.filename
        case .directory(let d): return d.name
        }
    }

    /// `true` if this node is a directory; `false` for a file.
    public var isDirectory: Bool {
        if case .directory = self { return true }
        return false
    }
}

/// Flattened pre-order view of a ``ClassicMacUnpackedNode`` with its full relative path components.
///
/// Useful for CLI listings, MCP JSON responses, and sequential local/AFP extraction pipelines.
public struct ClassicMacUnpackedFlatEntry: Equatable, Sendable {
    /// Path components relative to the unpacked root (e.g., `["System Disk", "Applications", "SimpleText"]`).
    public let pathComponents: [String]

    /// `true` when this entry is a directory.
    public let isDirectory: Bool

    /// Populated when `isDirectory == false`.
    public let file: ClassicMacFile?

    /// Optional 32-byte directory `FinderInfo` when `isDirectory == true`.
    public let directoryFinderInfo: FinderInfo?

    /// Creation timestamp of the file or directory.
    public let creationDate: Date?

    /// Modification timestamp of the file or directory.
    public let modificationDate: Date?

    /// Slash-joined relative path within the unpacked tree.
    public var relativePath: String {
        pathComponents.joined(separator: "/")
    }

    /// Leaf filename or folder name.
    public var name: String {
        pathComponents.last ?? ""
    }

    /// Memberwise equality comparing optional directory `FinderInfo` by its 32-byte payload.
    public static func == (lhs: ClassicMacUnpackedFlatEntry, rhs: ClassicMacUnpackedFlatEntry) -> Bool {
        lhs.pathComponents == rhs.pathComponents
            && lhs.isDirectory == rhs.isDirectory
            && lhs.file == rhs.file
            && lhs.directoryFinderInfo?.isDirectory == rhs.directoryFinderInfo?.isDirectory
            && lhs.directoryFinderInfo?.data == rhs.directoryFinderInfo?.data
            && lhs.creationDate == rhs.creationDate
            && lhs.modificationDate == rhs.modificationDate
    }
}

/// Complete output of a recursive ``ClassicMacUnpacker`` run.
///
/// Combines the ready-to-write Classic Mac file/folder tree (``nodes``) with structured metadata
/// about every peeled archive layer (``layers`` / ``layerChainSummary``), aggregate fork byte
/// counts, and any non-fatal warnings encountered on unsupported inner files.
public struct ClassicMacUnpackResult: Equatable, Sendable {
    /// Original filename supplied for the outermost archive.
    public let sourceName: String

    /// Top-level ready-to-write Classic Mac files and folders.
    public let nodes: [ClassicMacUnpackedNode]

    /// Ordered list of every archive or disk-image layer peeled during unpacking.
    public let layers: [ClassicMacUnpackLayer]

    /// Non-fatal diagnostic warnings (e.g., an encrypted or `.sitx` inner archive kept as a leaf).
    public let warnings: [String]

    /// Number of damaged or unreadable entries that were left out, each with one of the ``warnings``.
    /// The rest of a StuffIt archive that was cut off counts as one.
    public let skippedEntryCount: Int

    /// Total number of leaf files emitted across the entire tree.
    public let fileCount: Int

    /// Total number of directories emitted across the entire tree.
    public let directoryCount: Int

    /// Cumulative data fork byte count across all emitted files.
    public let totalDataForkBytes: Int64

    /// Cumulative resource fork byte count across all emitted files.
    public let totalResourceForkBytes: Int64

    /// Number of nested archive layers peeled on the deepest branch (1-based).
    public let maxDepthReached: Int

    /// `true` when at least one inner archive stopped peeling because ``ClassicMacUnpackOptions/maxDepth``
    /// was reached under ``ClassicMacUnpackDepthLimitPolicy/keepAsLeaf``.
    public let hitDepthLimit: Bool

    /// Total unpacked payload bytes (`totalDataForkBytes + totalResourceForkBytes`).
    public var totalBytes: Int64 {
        totalDataForkBytes + totalResourceForkBytes
    }

    /// Concise arrow-joined summary of the unwrapped layer chain
    /// (e.g., `"BinHex 4.0 → MacBinary III → StuffIt 5 → Disk Copy 4.2"`).
    ///
    /// Groups layers by depth in ascending order and deduplicates identical labels at the same
    /// depth so an archive containing multiple sibling disk images formats cleanly.
    public var layerChainSummary: String {
        layerChainSummary(separator: " → ")
    }

    /// Format the unwrapped layer chain with a custom separator (e.g., `" -> "` for pure-ASCII
    /// Classic Mac Geneva/Charcoal bitmap fonts that omit `U+2192`).
    public func layerChainSummary(separator: String) -> String {
        guard !layers.isEmpty else { return "" }
        let maxD = layers.map(\.depth).max() ?? 0
        var parts: [String] = []
        parts.reserveCapacity(maxD + 1)
        for d in 0...maxD {
            var seen: [String] = []
            for layer in layers where layer.depth == d {
                if !seen.contains(layer.label) {
                    seen.append(layer.label)
                }
            }
            if !seen.isEmpty {
                parts.append(seen.joined(separator: " + "))
            }
        }
        return parts.joined(separator: separator)
    }

    /// Suggested wrapper folder name when an unpack result contains multiple top-level nodes
    /// (e.g., `"ClassicApp.sit.hqx"` -> `"ClassicApp Folder"`).
    public var suggestedWrapperFolderName: String {
        let stem = ClassicMacUnpacker.stripArchiveExtensions(from: sourceName)
        let base = stem.isEmpty ? "Unpacked Archive" : stem
        return "\(base) Folder"
    }

    /// Pre-order flattened sequence of all directories and files in ``nodes``.
    ///
    /// Names come straight from the archive and are untrusted: they can contain `/` or be `..`.
    /// Sanitize every component before using it to build a local or remote path.
    public var flattenedEntries: [ClassicMacUnpackedFlatEntry] {
        var result: [ClassicMacUnpackedFlatEntry] = []
        func visit(_ list: [ClassicMacUnpackedNode], prefix: [String]) {
            for node in list {
                switch node {
                case .file(let file):
                    result.append(ClassicMacUnpackedFlatEntry(
                        pathComponents: prefix + [file.filename],
                        isDirectory: false,
                        file: file,
                        directoryFinderInfo: nil,
                        creationDate: file.creationDate,
                        modificationDate: file.modificationDate
                    ))
                case .directory(let dir):
                    let comps = prefix + [dir.name]
                    result.append(ClassicMacUnpackedFlatEntry(
                        pathComponents: comps,
                        isDirectory: true,
                        file: nil,
                        directoryFinderInfo: dir.finderInfo,
                        creationDate: dir.creationDate,
                        modificationDate: dir.modificationDate
                    ))
                    visit(dir.children, prefix: comps)
                }
            }
        }
        visit(nodes, prefix: [])
        return result
    }

    /// All emitted files paired with their relative path components.
    public var flattenedFiles: [(pathComponents: [String], file: ClassicMacFile)] {
        flattenedEntries.compactMap { entry in
            guard !entry.isDirectory, let file = entry.file else { return nil }
            return (entry.pathComponents, file)
        }
    }
}

/// Pure-Swift recursive multi-layer Classic Mac archive unpacker.
///
/// Automatically peels arbitrarily nested combinations of vintage Macintosh transport wrappers,
/// archives, and disk images using AfterTalk's spec-verified codecs in `ClassicMacArchives`:
/// 1. **BinHex 4.0 (`.hqx`)** — RFC 1741 Section 3 6-bit armor + RLE90 + triple CRC-16-CCITT
///    (`StuffIt Expander 5.5` `HQXEnginePPC.pef`, `StuffIt Deluxe 7.0` `binhex.pef`,
///    `docs/reverse-engineering/08-archives-media.md` §2.3 & §2.5).
/// 2. **StuffIt Classic (`SIT!`/`rLau`, 1.5–4.x) & StuffIt 5 (`"StuffIt (c)1997-..."`)** —
///    Methods 0/1/2/3/13/15(Arsenic) + CRC-16-IBM / IEEE CRC-32 (`StuffIt Expander 5.5`
///    `UnStuffEnginePPC.pef` `FUN_1000f8c0`/`FUN_1000ce6c`/`FUN_1000d334`,
///    `docs/reverse-engineering/08-archives-media.md` §2.1–§2.4).
/// 3. **PKZIP & lossless macOS `.zip` (`__MACOSX` AppleDouble v2)** — PKWARE APPNOTE 6.3.10 +
///    RFC 1740 AppleDouble Entry IDs 2 (Resource Fork), 8 (Dates), and 9 (32-byte FinderInfo).
/// 4. **MacBinary I / II / III (`.bin`, `.macbin`)** — Dennis Brothers *MacBinary II Standard*
///    (1987) & Leonard Rosenthol *MacBinary III Standard* (1996) (`macbin.pef` `FUN_10007a80`,
///    `docs/reverse-engineering/08-archives-media.md` §2.3).
/// 5. **Classic HFS, Disk Copy 4.2, Disk Copy 6.x NDIF (`'bcem'`), & Apple Partition Map
///    (`.dsk`, `.img`, `.smi`, `.hfv`, `.iso`, `.toast`)** — *Inside Macintosh: Files* (1992) Ch. 2,
///    *Inside Macintosh: Devices* (1994) Ch. 3, Apple *Disk Copy 4.2* `CODE` ID `1`, and
///    `Disk Copy 6.3.2` `DRVR` ID `0` (`.HDI`) & `Disk_Copy_6.3.2.pef` (`docs/reverse-engineering/08-archives-media.md` §3.1–§3.2).
///
/// ### Dual-Fork Preservation Across Layers
/// Unlike naive unpackers that pass only the data fork to inner decoders, ``ClassicMacUnpacker``
/// forwards **both** `dataFork` and `resourceFork` at every step. This guarantees that Disk Copy 6.x
/// NDIF `.img` and Self-Mounting Image (`.smi`, `'APPL'`/`'oneb'` or `'sImg'`) payloads wrapped
/// inside `.hqx`, `.bin`, `.sit`, or `.zip` retain their resource-fork `'bcem'` chunk map and
/// unpack transparently (`docs/reverse-engineering/08-archives-media.md` §3.2 & §4 #22).
public enum ClassicMacUnpacker {
    /// Known Classic Mac archive and disk-image extensions stripped when computing a clean
    /// display stem (ordered lowercase, without leading dot).
    private static let archiveExtensions: Set<String> = [
        "hqx", "bin", "macbin", "sit", "sitx", "sea", "zip",
        "dsk", "img", "smi", "hfv", "iso", "toast", "hda",
    ]

    /// Mutable accounting state enforced across all recursive peel frames.
    private struct Budget {
        let options: ClassicMacUnpackOptions
        var emittedFileBytes: Int64 = 0
        var intermediateBytes: Int64 = 0
        var entryCount: Int = 0
        var fileCount: Int = 0
        var directoryCount: Int = 0
        var totalDataForkBytes: Int64 = 0
        var totalResourceForkBytes: Int64 = 0
        var maxDepthReached: Int = 0
        var hitDepthLimit: Bool = false
        /// How many folders surround the archive that is being read.
        var folderDepth: Int = 0
        var layers: [ClassicMacUnpackLayer] = []
        var warnings: [String] = []
        var skippedEntries = 0

        /// Effective cap on any single decoded/extracted file or container.
        var singleFileLimit: Int64 {
            min(options.maxSingleFileBytes, options.maxTotalBytes)
        }

        /// Generous but strictly bounded cumulative intermediate-work cap proportional to
        /// `maxTotalBytes * (maxDepth + 1)` so multi-layer legitimate archives succeed while
        /// nested expansion bombs cannot exhaust host or WASI memory.
        var intermediateWorkLimit: Int64 {
            let multiplier = Int64(max(2, options.maxDepth + 1))
            let (product, overflow) = options.maxTotalBytes.multipliedReportingOverflow(by: multiplier)
            return overflow ? Int64.max : product
        }

        /// Limits the folders around a file, counted across all archives. Everything that walks through the result
        /// calls itself for each level, and threads other than the main one have a small stack.
        func checkFolderDepth(_ depth: Int, name: String) throws {
            guard folderDepth + depth <= StuffItArchive.maxFolderDepth else {
                // Not a limit error, so that an archive inside another one is kept whole.
                throw ClassicMacArchiveError.corruptedStructure(
                    "'\(name)' is in more than \(StuffItArchive.maxFolderDepth) nested folders"
                )
            }
        }

        mutating func chargeEntry(isDirectory: Bool, name: String) throws {
            let next = entryCount + 1
            guard next <= options.maxFileCount else {
                throw ClassicMacArchiveError.archiveLimitExceeded(
                    "Entry count exceeded limit of \(options.maxFileCount) while unpacking '\(name)'"
                )
            }
            entryCount = next
            if isDirectory {
                directoryCount += 1
            } else {
                fileCount += 1
            }
        }

        /// Count `bytes` of decoded data against the cumulative work limit.
        ///
        /// - Parameter limit: Most bytes this one item may have; ``singleFileLimit`` when `nil`.
        mutating func chargeIntermediateBytes(_ bytes: Int64, limit: Int64? = nil, context: String) throws {
            let itemLimit = limit ?? singleFileLimit
            guard bytes >= 0 else {
                throw ClassicMacArchiveError.corruptedStructure("Negative byte count in '\(context)'")
            }
            guard bytes <= itemLimit else {
                throw ClassicMacArchiveError.archiveLimitExceeded(
                    "'\(context)' size (\(bytes) bytes) exceeds single-file limit (\(itemLimit) bytes)"
                )
            }
            let (next, overflow) = intermediateBytes.addingReportingOverflow(bytes)
            guard !overflow && next <= intermediateWorkLimit else {
                throw ClassicMacArchiveError.archiveLimitExceeded(
                    "Cumulative intermediate unpacked size exceeded safety limit (\(intermediateWorkLimit) bytes) at '\(context)'"
                )
            }
            intermediateBytes = next
        }

        mutating func chargeLeafFile(_ file: ClassicMacFile) throws {
            let dataLen = Int64(file.dataFork.count)
            let rsrcLen = Int64(file.resourceFork.count)
            let combined = dataLen + rsrcLen
            guard combined <= singleFileLimit else {
                throw ClassicMacArchiveError.archiveLimitExceeded(
                    "File '\(file.filename)' (\(combined) bytes) exceeds single-file limit (\(singleFileLimit) bytes)"
                )
            }
            let (nextTotal, overflow) = emittedFileBytes.addingReportingOverflow(combined)
            guard !overflow && nextTotal <= options.maxTotalBytes else {
                throw ClassicMacArchiveError.archiveLimitExceeded(
                    "Total unpacked size exceeded limit of \(options.maxTotalBytes) bytes at '\(file.filename)'"
                )
            }
            try chargeEntry(isDirectory: false, name: file.filename)
            emittedFileBytes = nextTotal
            totalDataForkBytes += dataLen
            totalResourceForkBytes += rsrcLen
        }

        /// Remaining byte budget clamped safely to `Int` (32-bit safe on `wasm32`).
        func clampedSingleLimitInt() -> Int {
            Int(min(singleFileLimit, Int64(Int.max)))
        }

        /// What is left of ``intermediateWorkLimit``.
        func remainingIntermediateBytes() -> Int64 {
            max(1, intermediateWorkLimit - intermediateBytes)
        }

        /// Remaining entry count budget.
        func remainingEntries() -> Int {
            max(1, options.maxFileCount - entryCount)
        }
    }

    // MARK: - Format Detection & Helpers

    /// Content-based probe determining which Classic Mac archive or disk image layer is present
    /// in `(dataFork, resourceFork)`.
    ///
    /// Probes in descending order of signature specificity — BinHex 4.0 -> StuffIt -> PKZIP ->
    /// MacBinary -> Classic HFS / DC42 / APM / NDIF — deliberately checking **MacBinary before
    /// HFSVolume** so a MacBinary-wrapped disk image (`.img.bin`, `.smi.bin`) peels its MacBinary
    /// wrapper as an explicit layer (preserving its resource fork for NDIF `'bcem'`!) before
    /// peeling the embedded disk image on the next recursion step.
    public static func detectArchiveFormat(
        dataFork: Data,
        resourceFork: Data? = nil,
        options: ClassicMacUnpackOptions = .defaultOptions
    ) -> ClassicMacArchiveFormat? {
        if BinHex4.isBinHex(dataFork) {
            return .binHex
        }
        if StuffItArchive.isStuffIt(dataFork) {
            return .stuffIt
        }
        if options.unpackMacZip && MacZipArchive.isZip(dataFork) {
            return .macZip
        }
        if MacBinary.detectVersion(dataFork) != nil {
            return .macBinary
        }
        if options.unpackDiskImages && HFSVolume.isDiskImage(dataFork: dataFork, resourceFork: resourceFork) {
            return .diskImage
        }
        return nil
    }

    /// Strip one or more trailing known Classic Mac archive/disk-image extensions in pure Swift
    /// (zero `NSString` bridging, WASI `FoundationEssentials` safe).
    ///
    /// Example: `"Marathon.img.sit.bin.hqx"` -> `"Marathon"`.
    public static func stripArchiveExtensions(from filename: String) -> String {
        var current = filename
        while let dotIdx = current.lastIndex(of: ".") {
            let extStart = current.index(after: dotIdx)
            let ext = String(current[extStart...]).lowercased()
            guard archiveExtensions.contains(ext) else { break }
            let prefix = String(current[..<dotIdx])
            guard !prefix.isEmpty else { break }
            current = prefix
        }
        return current
    }

    /// Extract the lowercase extension after the final `.` without `NSString` bridging.
    private static func lowercaseExtension(of filename: String) -> String? {
        guard let dotIdx = filename.lastIndex(of: ".") else { return nil }
        let extStart = filename.index(after: dotIdx)
        guard extStart < filename.endIndex else { return nil }
        return String(filename[extStart...]).lowercased()
    }

    // MARK: - Public Unpack Entry Points

    /// Recursively unpack a Classic Mac archive or disk image from raw fork bytes.
    ///
    /// Peels nested layers up to `options.maxDepth`, verifying checksums and enforcing single-file,
    /// cumulative-byte, and entry-count guards at every layer. Preserves 100% of leaf data forks,
    /// resource forks, 32-byte FinderInfo, Type/Creator codes, Finder flags, lock attributes,
    /// comments, and creation/modification timestamps.
    ///
    /// - Parameters:
    ///   - dataFork: Raw data fork bytes of the outermost archive or disk image.
    ///   - resourceFork: Optional resource fork bytes (required for bare Disk Copy 6.x NDIF `.img`/`.smi`).
    ///   - filename: Display filename of the outermost input (used in layer records and fallback names).
    ///   - options: Recursion depth, size/count bomb guards, and format toggles.
    /// - Returns: A ``ClassicMacUnpackResult`` containing the extracted tree and unwrapped layer summary.
    /// - Throws: ``ClassicMacArchiveError`` if the outermost input is not a recognized archive, is
    ///   corrupted/truncated/encrypted, or breaches any configured safety limit.
    public static func unpack(
        dataFork: Data,
        resourceFork: Data? = nil,
        filename: String = "Archive",
        options: ClassicMacUnpackOptions = .defaultOptions
    ) throws -> ClassicMacUnpackResult {
        guard let outerFormat = detectArchiveFormat(dataFork: dataFork, resourceFork: resourceFork, options: options) else {
            throw ClassicMacArchiveError.invalidFormat(
                "'\(filename)' is not a recognized Classic Mac archive or HFS disk image"
            )
        }

        var budget = Budget(options: options)
        let nodes = try peelLayer(
            format: outerFormat,
            dataFork: dataFork,
            resourceFork: resourceFork,
            sourceName: filename,
            depth: 0,
            budget: &budget
        )

        return ClassicMacUnpackResult(
            sourceName: filename,
            nodes: nodes,
            layers: budget.layers,
            warnings: budget.warnings,
            skippedEntryCount: budget.skippedEntries,
            fileCount: budget.fileCount,
            directoryCount: budget.directoryCount,
            totalDataForkBytes: budget.totalDataForkBytes,
            totalResourceForkBytes: budget.totalResourceForkBytes,
            maxDepthReached: budget.maxDepthReached,
            hitDepthLimit: budget.hitDepthLimit
        )
    }

    #if !os(WASI)
    /// Recursively unpack a local archive or disk image file on macOS or Linux.
    ///
    /// Reads the file's data fork plus any companion resource fork (macOS `..namedfork/rsrc` or
    /// RFC 1740 AppleDouble `._<filename>` sidecar) so bare Disk Copy 6.x NDIF `.img`/`.smi` files
    /// decode seamlessly alongside `.hqx`, `.bin`, `.sit`, `.zip`, `.dsk`, and `.iso` files.
    public static func unpack(
        fileURL: URL,
        options: ClassicMacUnpackOptions = .defaultOptions
    ) throws -> ClassicMacUnpackResult {
        let dataFork = try Data(contentsOf: fileURL)
        let resourceFork = loadCompanionResourceFork(for: fileURL)
        return try unpack(
            dataFork: dataFork,
            resourceFork: resourceFork,
            filename: fileURL.lastPathComponent,
            options: options
        )
    }

    /// Read a companion resource fork from macOS `..namedfork/rsrc` or an AppleDouble `._<name>`
    /// sidecar when present and non-empty.
    private static func loadCompanionResourceFork(for fileURL: URL) -> Data? {
        #if os(macOS)
        let namedForkURL = URL(fileURLWithPath: fileURL.path + "/..namedfork/rsrc")
        if let rsrc = try? Data(contentsOf: namedForkURL), !rsrc.isEmpty {
            return rsrc
        }
        #endif
        let sidecarURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent("._" + fileURL.lastPathComponent)
        if let sidecarData = try? Data(contentsOf: sidecarURL),
           let parsed = AppleDouble.parse(sidecarData),
           let rsrc = parsed.resourceFork,
           !rsrc.isEmpty {
            return rsrc
        }
        return nil
    }
    #endif

    // MARK: - Recursive Layer Peeling Engine

    /// Whether a file with ZIP content is an archive to its owner, and not a document that uses ZIP
    /// as its container (`.docx`, `.xlsx`, `.jar`, `.epub`, ...). Those must stay whole.
    ///
    /// An archive is named `.zip`, has a ZIP file type (`'ZIP '` is what Mac OS and StuffIt use,
    /// `'pZIP'` ZipIt's), or holds the `__MACOSX` folder that the Finder adds.
    private static func isZipArchive(_ file: ClassicMacFile) -> Bool {
        lowercaseExtension(of: file.filename) == "zip"
            || ["ZIP ", "pZIP"].contains(file.fileType.stringValue)
            || MacZipArchive.containsMacOSXMetadata(file.dataFork)
    }

    /// Decide whether an extracted `ClassicMacFile` should be peeled further or emitted as a leaf.
    ///
    /// Enforces `options.maxDepth` and `options.depthLimitPolicy`, and on inner layers (`depth > 0`)
    /// preserves any inner archive that cannot be read (encrypted, unsupported, damaged, or a plain
    /// file that only resembles an archive) as an untouched leaf with a warning, while always
    /// propagating safety-limit breaches (`archiveLimitExceeded`).
    ///
    /// - Parameter folderDepth: How many folders of its archive the file is in.
    private static func processExtractedFile(
        _ file: ClassicMacFile,
        depth: Int,
        folderDepth: Int = 0,
        budget: inout Budget
    ) throws -> [ClassicMacUnpackedNode] {
        budget.folderDepth += folderDepth
        defer { budget.folderDepth -= folderDepth }
        let rsrcOpt: Data? = file.resourceFork.isEmpty ? nil : file.resourceFork
        guard let nextFormat = detectArchiveFormat(
            dataFork: file.dataFork,
            resourceFork: rsrcOpt,
            options: budget.options
        ), nextFormat != .macZip || isZipArchive(file) else {
            // Plain Classic Mac file — charge leaf budget and emit verbatim.
            try budget.chargeLeafFile(file)
            return [.file(file)]
        }

        // Enforce configured recursion depth cap before peeling another layer.
        if depth >= budget.options.maxDepth {
            switch budget.options.depthLimitPolicy {
            case .fail:
                throw ClassicMacArchiveError.archiveLimitExceeded(
                    "Archive nesting depth exceeded maximum of \(budget.options.maxDepth) layers at '\(file.filename)'"
                )
            case .keepWithoutWarning:
                try budget.chargeLeafFile(file)
                return [.file(file)]
            case .keepAsLeaf:
                budget.hitDepthLimit = true
                budget.warnings.append(
                    "Kept '\(file.filename)' as-is: recursion depth limit (\(budget.options.maxDepth)) reached"
                )
                try budget.chargeLeafFile(file)
                return [.file(file)]
            }
        }

        // Peel the inner container; if that fails for any reason except a safety limit, keep the inner
        // file intact with a warning instead of discarding the rest of the archive.
        let budgetBeforePeel = budget
        do {
            return try peelLayer(
                format: nextFormat,
                dataFork: file.dataFork,
                resourceFork: rsrcOpt,
                sourceName: file.filename,
                depth: depth,
                budget: &budget
            )
        } catch let err as ClassicMacArchiveError {
            if case .archiveLimitExceeded = err {
                throw err
            }
            // Covers encrypted, unsupported and damaged inner archives, and false positives such as a
            // raw file mimicking MacBinary I or a ReadMe that quotes the BinHex 4.0 banner line.
            // Undo the counts of whatever the failed peel produced, since those nodes are discarded,
            // but keep the bytes it processed so repeated failures still use up the work budget.
            let intermediateBytes = budget.intermediateBytes
            budget = budgetBeforePeel
            budget.intermediateBytes = intermediateBytes

            let detail = err.errorDescription ?? String(describing: err)
            budget.warnings.append("Kept '\(file.filename)' as-is: \(detail)")
            try budget.chargeLeafFile(file)
            return [.file(file)]
        }
    }

    /// Peel a single recognized archive or disk-image layer at `depth` and recurse into its contents.
    private static func peelLayer(
        format: ClassicMacArchiveFormat,
        dataFork: Data,
        resourceFork: Data?,
        sourceName: String,
        depth: Int,
        budget: inout Budget
    ) throws -> [ClassicMacUnpackedNode] {
        budget.maxDepthReached = max(budget.maxDepthReached, depth + 1)

        switch format {
        case .binHex:
            return try peelBinHex(dataFork, sourceName: sourceName, depth: depth, budget: &budget)
        case .macBinary:
            return try peelMacBinary(dataFork, sourceName: sourceName, depth: depth, budget: &budget)
        case .stuffIt:
            return try peelStuffIt(dataFork, sourceName: sourceName, depth: depth, budget: &budget)
        case .macZip:
            return try peelMacZip(dataFork, sourceName: sourceName, depth: depth, budget: &budget)
        case .diskImage:
            return try peelDiskImage(
                dataFork: dataFork,
                resourceFork: resourceFork,
                sourceName: sourceName,
                depth: depth,
                budget: &budget
            )
        }
    }

    /// Files of one archive or disk image that could not be extracted. The rest is still delivered, with a warning
    /// for each of these. When nothing could be extracted, the first error stands for the whole archive.
    ///
    /// Only the archive the user opened is treated so. One inside another archive is kept whole as a file instead,
    /// because its remaining entries would otherwise be lost.
    private struct SkippedEntries {
        let isOutermost: Bool
        var extractedAny = false
        private var firstError: ClassicMacArchiveError?

        init(isOutermost: Bool) {
            self.isOutermost = isOutermost
        }

        mutating func record(_ error: ClassicMacArchiveError, path: String, budget: inout Budget) throws {
            guard isOutermost else { throw error }
            if case .archiveLimitExceeded = error { throw error }
            firstError = firstError ?? error
            budget.skippedEntries += 1
            budget.warnings.append("Skipped '\(Self.shortened(path))': \(error.errorDescription ?? String(describing: error))")
        }

        /// The end of a long path. There can be a warning for every entry, and each is kept.
        static func shortened(_ path: String) -> String {
            path.utf8.count <= 512 ? path : "…" + path.suffix(200)
        }

        func throwIfNothingWasExtracted() throws {
            if !extractedAny, let firstError { throw firstError }
        }
    }

    // MARK: - Layer Decoders

    /// Peel a BinHex 4.0 (`.hqx`, RFC 1741) 1-to-1 single-file wrapper and recurse into the decoded file.
    private static func peelBinHex(
        _ data: Data,
        sourceName: String,
        depth: Int,
        budget: inout Budget
    ) throws -> [ClassicMacUnpackedNode] {
        // Clamp RLE90 output budget directly inside BinHex4.decode so RLE bombs fail before allocation.
        // The margin is for the header and the checksums (at most 89 bytes, RFC 1741 Section 3), which are
        // not part of the file. The forks are checked against the limit when the file is added.
        let (withMargin, overflow) = budget.clampedSingleLimitInt().addingReportingOverflow(128)
        let rleCap = overflow ? Int.max : withMargin
        let decoded: ClassicMacFile
        var expandedBytes = 0
        do {
            decoded = try BinHex4.decode(data, maxDecodedBytes: rleCap, expandedBytes: &expandedBytes)
        } catch ClassicMacArchiveError.corruptedStructure(let msg) where msg.contains("limit") {
            throw ClassicMacArchiveError.archiveLimitExceeded(msg)
        } catch {
            try budget.chargeIntermediateBytes(Int64(expandedBytes), context: sourceName)
            throw error
        }
        try budget.chargeIntermediateBytes(
            Int64(decoded.dataFork.count) + Int64(decoded.resourceFork.count),
            context: decoded.filename
        )
        budget.layers.append(ClassicMacUnpackLayer(
            depth: depth,
            format: .binHex,
            label: "BinHex 4.0",
            sourceName: sourceName
        ))
        return try processExtractedFile(decoded, depth: depth + 1, budget: &budget)
    }

    /// Peel a MacBinary I / II / III (`.bin`) 1-to-1 wrapper preserving both forks and FinderInfo.
    private static func peelMacBinary(
        _ data: Data,
        sourceName: String,
        depth: Int,
        budget: inout Budget
    ) throws -> [ClassicMacUnpackedNode] {
        let version = MacBinary.detectVersion(data)
        let decoded = try MacBinary.decode(data)
        try budget.chargeIntermediateBytes(
            Int64(decoded.dataFork.count) + Int64(decoded.resourceFork.count),
            context: decoded.filename
        )
        let label: String
        switch version {
        case .v1: label = "MacBinary I"
        case .v2: label = "MacBinary II"
        case .v3, .none: label = "MacBinary III"
        }
        budget.layers.append(ClassicMacUnpackLayer(
            depth: depth,
            format: .macBinary,
            label: label,
            sourceName: sourceName
        ))
        return try processExtractedFile(decoded, depth: depth + 1, budget: &budget)
    }

    /// Peel a StuffIt Classic (`SIT!`/`rLau`) or StuffIt 5 (`"StuffIt (c)1997-..."`) archive tree.
    private static func peelStuffIt(
        _ data: Data,
        sourceName: String,
        depth: Int,
        budget: inout Budget
    ) throws -> [ClassicMacUnpackedNode] {
        // The entry limit applies while headers are read, before every entry's folder path is stored.
        let archive = try StuffItArchive.parse(data, maxEntries: budget.remainingEntries())

        // Pre-flight declared uncompressed size check before decompressing any fork.
        var declaredBytes: Int64 = 0
        for entry in archive.entries where !entry.isDirectory {
            let entrySize = entry.unpackedByteCount
            guard entrySize <= budget.singleFileLimit else {
                throw ClassicMacArchiveError.archiveLimitExceeded(
                    "StuffIt entry '\(entry.name)' (\(entrySize) bytes) exceeds single-file limit (\(budget.singleFileLimit) bytes)"
                )
            }
            let (next, overflow) = declaredBytes.addingReportingOverflow(entrySize)
            guard !overflow && next <= budget.intermediateWorkLimit else {
                throw ClassicMacArchiveError.archiveLimitExceeded(
                    "StuffIt archive '\(sourceName)' declared uncompressed size exceeds safety limit"
                )
            }
            declaredBytes = next
        }

        let label: String
        switch archive.version {
        case .classic: label = "StuffIt Classic"
        case .stuffIt5: label = "StuffIt 5"
        }
        budget.layers.append(ClassicMacUnpackLayer(
            depth: depth,
            format: .stuffIt,
            label: label,
            sourceName: sourceName
        ))

        var failures = SkippedEntries(isOutermost: depth == 0)
        let tree = DirectoryTreeBuilder()
        for entry in archive.entries {
            let safeComps = sanitizeRelativePathComponents(entry.pathComponents)
            guard !safeComps.isEmpty else { continue }
            if entry.isDirectory {
                var dirFI = FinderInfo(isDirectory: true)
                dirFI.finderFlags = entry.finderFlags
                try tree.ensureDirectory(
                    pathComponents: safeComps,
                    finderInfo: dirFI,
                    creationDate: entry.creationDate,
                    modificationDate: entry.modificationDate,
                    budget: &budget
                )
            } else {
                // Charged first, so that an entry whose checksum turns out wrong uses up the budget too.
                try budget.chargeIntermediateBytes(entry.unpackedByteCount, context: entry.name)
                let extracted: ClassicMacFile
                do {
                    extracted = try archive.extract(entry)
                } catch let error as ClassicMacArchiveError {
                    try failures.record(error, path: safeComps.joined(separator: "/"), budget: &budget)
                    continue
                }
                failures.extractedAny = true
                let parentComps = Array(safeComps.dropLast())
                let parentBuilder = try tree.ensureDirectoryChain(parentComps, budget: &budget)
                let resolvedNodes = try processExtractedFile(extracted, depth: depth + 1, folderDepth: parentComps.count, budget: &budget)
                parentBuilder.appendNodes(resolvedNodes)
            }
        }
        if let truncation = archive.truncation {
            try failures.record(truncation, path: "the rest of \(sourceName)", budget: &budget)
        }
        try failures.throwIfNothingWasExtracted()
        return tree.buildChildren()
    }

    /// Peel a PKZIP / lossless macOS `.zip` (`__MACOSX` AppleDouble v2) archive tree.
    private static func peelMacZip(
        _ data: Data,
        sourceName: String,
        depth: Int,
        budget: inout Budget
    ) throws -> [ClassicMacUnpackedNode] {
        // Pass remaining byte/entry budgets directly to MacZipArchive.parse to stop zip bombs
        // during Deflate inflation before buffers can grow past the limit.
        let maxEntry = budget.clampedSingleLimitInt()
        // Cap before doubling so a caller's `maxFileCount` near `Int.max` cannot overflow and trap.
        let remaining = min(budget.remainingEntries(), MacZipArchive.defaultMaxEntries)
        let maxEntries = max(1, min(MacZipArchive.defaultMaxEntries, remaining * 2 + 16))
        // The parser keeps every entry in memory, so it gets the limit for the whole result, not the larger work
        // limit. The margin is for the headers of archives inside this one, which are not part of the result. Those
        // of `__MACOSX` files are left out by the parser (`MacZipArchive.sidecarAllowance`).
        let margin = min(budget.options.maxTotalBytes / 8, Int64(maxEntries) * 4096)
        let (withMargin, overflow) = budget.options.maxTotalBytes.addingReportingOverflow(margin)
        let maxTotal = Int(clamping: min(overflow ? Int64.max : withMargin, budget.remainingIntermediateBytes()))

        let archive: MacZipArchive
        var expandedBytes = 0
        do {
            archive = try MacZipArchive.parse(
                data,
                maxEntryBytes: maxEntry,
                maxTotalBytes: maxTotal,
                maxEntries: maxEntries,
                skippingUnsupported: depth == 0,
                expandedBytes: &expandedBytes
            )
        } catch ClassicMacArchiveError.corruptedStructure(let detail)
            where detail.contains("exceeds") && (detail.contains("limit") || detail.contains("max")) {
            throw ClassicMacArchiveError.archiveLimitExceeded(detail)
        } catch {
            try budget.chargeIntermediateBytes(
                Int64(expandedBytes), limit: budget.intermediateWorkLimit, context: sourceName
            )
            throw error
        }

        guard archive.entries.count <= budget.remainingEntries() else {
            throw ClassicMacArchiveError.archiveLimitExceeded(
                "ZIP archive '\(sourceName)' contains \(archive.entries.count) entries, exceeding limit of \(budget.options.maxFileCount)"
            )
        }

        for path in archive.skippedEntries {
            budget.skippedEntries += 1
            budget.warnings.append("Skipped '\(SkippedEntries.shortened(path))' in '\(sourceName)': unsupported compression method")
        }

        let label = archive.hasMacOSXMetadata ? "Mac .zip" : "ZIP"
        budget.layers.append(ClassicMacUnpackLayer(
            depth: depth,
            format: .macZip,
            label: label,
            sourceName: sourceName
        ))

        let tree = DirectoryTreeBuilder()
        for entry in archive.entries {
            let safeComps = sanitizeRelativePathComponents(entry.pathComponents)
            guard !safeComps.isEmpty else { continue }
            if entry.isDirectory {
                try tree.ensureDirectory(
                    pathComponents: safeComps,
                    finderInfo: entry.finderInfo,
                    creationDate: entry.creationDate,
                    modificationDate: entry.modificationDate,
                    budget: &budget
                )
            } else {
                let macFile = entry.toClassicMacFile()
                try budget.chargeIntermediateBytes(
                    Int64(macFile.dataFork.count) + Int64(macFile.resourceFork.count),
                    context: macFile.filename
                )
                let parentComps = Array(safeComps.dropLast())
                let parentBuilder = try tree.ensureDirectoryChain(parentComps, budget: &budget)
                let resolvedNodes = try processExtractedFile(macFile, depth: depth + 1, folderDepth: parentComps.count, budget: &budget)
                parentBuilder.appendNodes(resolvedNodes)
            }
        }
        return tree.buildChildren()
    }

    /// Peel a Classic HFS, Disk Copy 4.2, Disk Copy 6.x NDIF (`'bcem'`), or Apple Partition Map
    /// disk image into a directory named after the HFS volume (`drVN`), preserving all forks,
    /// 32-byte `FinderInfo` (`FInfo`+`FXInfo` / `DInfo`+`DXInfo`), lock flags, and dates.
    private static func peelDiskImage(
        dataFork: Data,
        resourceFork: Data?,
        sourceName: String,
        depth: Int,
        budget: inout Budget
    ) throws -> [ClassicMacUnpackedNode] {
        // An NDIF chunk map of a few hundred bytes can declare a 256 MiB image, so charge its expanded
        // size before HFSVolume.parse allocates it. The image is a container for many files, so it may
        // use the whole-archive limit (256 MiB by default, also the NDIF decoder's own cap); the files
        // on it are still held to the single-file limit one by one.
        if let expandedBytes = try HFSVolume.ndifExpandedByteCount(resourceFork: resourceFork) {
            try budget.chargeIntermediateBytes(
                Int64(expandedBytes),
                limit: budget.options.maxTotalBytes,
                context: sourceName
            )
        }
        let volume = try HFSVolume.parse(dataFork: dataFork, resourceFork: resourceFork)

        let label: String
        switch volume.containerFormat {
        case .rawHFS: label = "HFS Disk Image"
        case .diskCopy42: label = "Disk Copy 4.2"
        case .applePartitionMap: label = "Apple Partition Map"
        case .ndif: label = "Disk Copy 6 NDIF"
        }
        budget.layers.append(ClassicMacUnpackLayer(
            depth: depth,
            format: .diskImage,
            label: label,
            sourceName: sourceName
        ))

        let volumeFolderName: String = {
            let v = volume.volumeName
            if !v.isEmpty { return v }
            let stem = stripArchiveExtensions(from: sourceName)
            return stem.isEmpty ? "Disk Image" : stem
        }()

        try budget.chargeEntry(isDirectory: true, name: volumeFolderName)

        var visitedCNIDs: Set<UInt32> = [HFSVolume.rootDirectoryID]
        var skipped = SkippedEntries(isOutermost: depth == 0)
        let children = try extractHFSDirectory(
            volume: volume,
            directoryID: HFSVolume.rootDirectoryID,
            folderDepth: 0,
            archiveDepth: depth + 1,
            visitedCNIDs: &visitedCNIDs,
            skipped: &skipped,
            budget: &budget
        )
        try skipped.throwIfNothingWasExtracted()

        var volDirFI = FinderInfo(isDirectory: true)
        if volume.volumeFinderInfo.count == 32 {
            // Preserve volume-level MDB FinderInfo bytes only if non-directory; leave standard DInfo clean.
            volDirFI = FinderInfo(isDirectory: true)
        }
        let volumeDir = ClassicMacUnpackedDirectory(
            name: volumeFolderName,
            finderInfo: volDirFI,
            creationDate: volume.creationDate,
            modificationDate: volume.modificationDate,
            children: children
        )
        return [.directory(volumeDir)]
    }

    /// Recursively extract one HFS directory CNID while guarding against catalog cycles and excessive depth.
    private static func extractHFSDirectory(
        volume: HFSVolume,
        directoryID: UInt32,
        folderDepth: Int,
        archiveDepth: Int,
        visitedCNIDs: inout Set<UInt32>,
        skipped: inout SkippedEntries,
        budget: inout Budget
    ) throws -> [ClassicMacUnpackedNode] {
        guard folderDepth < 64 else {
            throw ClassicMacArchiveError.archiveLimitExceeded(
                "HFS directory nesting exceeded 64 levels in volume '\(volume.volumeName)'"
            )
        }

        // The folder that stands for the volume counts as well.
        if budget.folderDepth > 0 { try budget.checkFolderDepth(folderDepth + 1, name: volume.volumeName) }

        let catalogItems = volume.contents(ofDirectoryID: directoryID).sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.name.lowercased() < b.name.lowercased()
        }

        var nodes: [ClassicMacUnpackedNode] = []
        nodes.reserveCapacity(catalogItems.count)

        for item in catalogItems {
            if item.isDirectory {
                guard visitedCNIDs.insert(item.nodeID).inserted else {
                    continue
                }
                try budget.chargeEntry(isDirectory: true, name: item.name)
                let subChildren = try extractHFSDirectory(
                    volume: volume,
                    directoryID: item.nodeID,
                    folderDepth: folderDepth + 1,
                    archiveDepth: archiveDepth,
                    visitedCNIDs: &visitedCNIDs,
                    skipped: &skipped,
                    budget: &budget
                )
                nodes.append(.directory(ClassicMacUnpackedDirectory(
                    name: item.name,
                    finderInfo: item.finderInfo,
                    creationDate: item.creationDate,
                    modificationDate: item.modificationDate,
                    children: subChildren
                )))
            } else {
                let declared = item.dataForkLength + item.resourceForkLength
                guard declared <= budget.singleFileLimit else {
                    throw ClassicMacArchiveError.archiveLimitExceeded(
                        "HFS file '\(item.name)' (\(declared) bytes) exceeds single-file limit (\(budget.singleFileLimit) bytes)"
                    )
                }
                try budget.chargeIntermediateBytes(Int64(declared), context: item.name)
                let extracted: ClassicMacFile
                do {
                    extracted = try volume.extractFile(item)
                } catch let error as ClassicMacArchiveError {
                    try skipped.record(error, path: item.name, budget: &budget)
                    continue
                }
                skipped.extractedAny = true
                let resolved = try processExtractedFile(
                    extracted, depth: archiveDepth, folderDepth: folderDepth + 1, budget: &budget)
                nodes.append(contentsOf: resolved)
            }
        }
        return nodes
    }

    // MARK: - Safe Relative Path Normalization & Tree Assembly

    /// Sanitize archive path components, stripping traversal segments (`"."`, `".."`, empty)
    /// and replacing path separators (`"/"`, `"\\"`, `":"`) with `"-"`.
    private static func sanitizeRelativePathComponents(_ components: [String]) -> [String] {
        var result: [String] = []
        result.reserveCapacity(components.count)
        for comp in components {
            if comp.isEmpty || comp == "." || comp == ".." {
                continue
            }
            var cleanedScalars = String.UnicodeScalarView()
            for scalar in comp.unicodeScalars {
                if scalar == "\0" { continue }
                if scalar == "/" || scalar == "\\" || scalar == ":" {
                    cleanedScalars.append("-")
                } else {
                    cleanedScalars.append(scalar)
                }
            }
            let cleaned = String(cleanedScalars)
            if !cleaned.isEmpty && cleaned != "." && cleaned != ".." {
                result.append(cleaned)
            }
        }
        return result
    }

    /// In-memory mutable tree builder turning flat archive entry path lists (`StuffItEntry` /
    /// `MacZipEntry`) into cleanly ordered ``ClassicMacUnpackedNode`` hierarchies while merging
    /// directory FinderInfo/timestamps and preserving insertion order.
    private final class DirectoryTreeBuilder {
        final class DirSlot {
            var name: String
            var finderInfo: FinderInfo?
            var creationDate: Date?
            var modificationDate: Date?
            var children: [ChildSlot] = []
            var subdirsByKey: [String: DirSlot] = [:]

            init(name: String) {
                self.name = name
            }

            func appendNodes(_ nodes: [ClassicMacUnpackedNode]) {
                for node in nodes {
                    children.append(.ready(node))
                }
            }

            func build() -> [ClassicMacUnpackedNode] {
                children.map { slot in
                    switch slot {
                    case .dir(let sub):
                        return .directory(ClassicMacUnpackedDirectory(
                            name: sub.name,
                            finderInfo: sub.finderInfo,
                            creationDate: sub.creationDate,
                            modificationDate: sub.modificationDate,
                            children: sub.build()
                        ))
                    case .ready(let node):
                        return node
                    }
                }
            }
        }

        enum ChildSlot {
            case dir(DirSlot)
            case ready(ClassicMacUnpackedNode)
        }

        private let root = DirSlot(name: "")

        func ensureDirectoryChain(_ components: [String], budget: inout Budget) throws -> DirSlot {
            var current = root
            try budget.checkFolderDepth(components.count, name: components.last ?? "")
            for comp in components {
                let key = comp.lowercased()
                if let existing = current.subdirsByKey[key] {
                    current = existing
                } else {
                    try budget.chargeEntry(isDirectory: true, name: comp)
                    let created = DirSlot(name: comp)
                    current.subdirsByKey[key] = created
                    current.children.append(.dir(created))
                    current = created
                }
            }
            return current
        }

        func ensureDirectory(
            pathComponents: [String],
            finderInfo: FinderInfo?,
            creationDate: Date?,
            modificationDate: Date?,
            budget: inout Budget
        ) throws {
            let slot = try ensureDirectoryChain(pathComponents, budget: &budget)
            if let finderInfo {
                slot.finderInfo = finderInfo
            }
            if let creationDate {
                slot.creationDate = creationDate
            }
            if let modificationDate {
                slot.modificationDate = modificationDate
            }
        }

        func buildChildren() -> [ClassicMacUnpackedNode] {
            root.build()
        }
    }
}
