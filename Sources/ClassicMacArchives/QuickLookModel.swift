// QuickLookModel.swift
// ClassicMacArchives
//
// Pure-Swift, WASI-safe Quick Look preview classification, archive/disk-image summary
// inspection, and browser selection-stepping logic shared across AfterTalk frontends.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import ClassicMacFormats
import Utilities

// MARK: - Quick Look Preview Category

/// High-level Quick Look preview category determined from Classic Mac HFS metadata,
/// filename extensions, and optional content inspection.
///
/// Designed as a clean, extensible classification layer so upcoming Classic Mac previewers
/// (such as MacPaint `'PNTG'`, HyperCard `'STAK'`, and structured ResEdit inspectors) can
/// attach cleanly to the Quick Look pipeline without rewriting viewer presentation logic.
public enum QuickLookPreviewCategory: Equatable, Hashable, Sendable {
    /// Directory / folder (rendered with the Classic Mac Fallback Info Card).
    case folder
    /// QuickDraw `PICT` v1/v2 image (`'PICT'` HFS type, `.pict`/`.pct`, or PICT opcodes).
    case pict
    /// Classic Macintosh MacPaint 1-bit monochrome bitmap (`'PNTG'` HFS type or `.pntg`/`.mpnt`/`.mac`).
    case macPaint
    /// Classic Macintosh HyperCard 1.x/2.x stack (`'STAK'` HFS type, `.stak`/`.hc`/`.stack`, or `'STAK'` magic).
    case hyperCard
    /// Standard raster image (PNG, JPEG, GIF, WebP, BMP, TIFF) with detected format label.
    case rasterImage(format: String)
    /// Classic Mac audio (`'sfil'` System 7 Sound suitcase or standalone `'snd '` resource).
    case sound
    /// SimpleText / TeachText styled document (`'TEXT'` data fork paired with `'styl'` resource).
    case styledText
    /// Plain text document (MacRoman or UTF-8).
    case plainText
    /// Classic Mac archive container (StuffIt, BinHex 4.0, MacBinary, or Mac ZIP).
    case archive(ClassicMacArchiveFormat)
    /// Classic Mac or retro disk image (`.dsk`, `.img`, `.smi`, `.hfv`, `.iso`, `.toast`, `.hda`).
    case diskImage
    /// Applications, system files, or unrecognized binary files (Classic Mac Fallback Info Card).
    case binaryFallback
}

// MARK: - Quick Look Archive & Disk Image Summaries

/// A single top-level entry displayed in a Quick Look archive or disk-image summary card.
public struct QuickLookArchiveEntrySummary: Equatable, Sendable {
    /// Display name of the file or folder inside the archive or volume.
    public let name: String
    /// `true` if the entry is a directory/folder.
    public let isDirectory: Bool
    /// Combined uncompressed data + resource fork size in bytes (0 for folders).
    public let sizeBytes: Int64
    /// Optional short type/kind badge (e.g. `"TEXT"`, `"APPL"`, `"Folder"`).
    public let kindLabel: String

    /// Create a top-level entry summary for Quick Look archive/disk-image inspection.
    public init(name: String, isDirectory: Bool, sizeBytes: Int64, kindLabel: String) {
        self.name = name
        self.isDirectory = isDirectory
        self.sizeBytes = sizeBytes
        self.kindLabel = kindLabel
    }
}

/// Summary metadata and top-level entry preview for an archive or disk image shown in Quick Look.
public struct QuickLookArchiveSummary: Equatable, Sendable {
    /// Underlying archive or disk-image container format.
    public let format: ClassicMacArchiveFormat
    /// Human-readable container format title (e.g. `"StuffIt 5 Archive"`, `"HFS Disk Image (Disk Copy 4.2)"`).
    public let formatLabel: String
    /// Total number of items inside the archive or top-level volume directory.
    public let itemCount: Int
    /// Optional total uncompressed payload size (or HFS volume capacity) in bytes.
    public let uncompressedBytes: Int64?
    /// Optional available free bytes (populated for HFS disk images).
    public let freeBytes: Int64?
    /// Optional secondary detail line (e.g. HFS volume name or MacBinary wrapped file Type/Creator).
    public let detailSubtitle: String?
    /// Top-level file/folder entries (bounded for crisp Quick Look display).
    public let topLevelEntries: [QuickLookArchiveEntrySummary]
    /// `true` when the item can be opened directly in the Platinum Disk Image Browser.
    public let canOpenInBrowser: Bool
    /// `true` when full inspection was deferred because the file exceeded the preview read cap.
    public let isPartialMetadataOnly: Bool

    /// Create a Quick Look archive or disk-image summary.
    public init(
        format: ClassicMacArchiveFormat,
        formatLabel: String,
        itemCount: Int,
        uncompressedBytes: Int64? = nil,
        freeBytes: Int64? = nil,
        detailSubtitle: String? = nil,
        topLevelEntries: [QuickLookArchiveEntrySummary] = [],
        canOpenInBrowser: Bool = false,
        isPartialMetadataOnly: Bool = false
    ) {
        self.format = format
        self.formatLabel = formatLabel
        self.itemCount = itemCount
        self.uncompressedBytes = uncompressedBytes
        self.freeBytes = freeBytes
        self.detailSubtitle = detailSubtitle
        self.topLevelEntries = topLevelEntries
        self.canOpenInBrowser = canOpenInBrowser
        self.isPartialMetadataOnly = isPartialMetadataOnly
    }
}

// MARK: - Quick Look Classifier

/// Pure-Swift classifier and archive summary inspector for Finder-style Quick Look.
public enum QuickLookClassifier {
    /// Additional retro disk-image filename extensions recognized alongside ``ClassicMacArchiveFormat``.
    private static let extraDiskImageExtensions: Set<String> = [
        "iso", "toast", "hda", "cdr",
    ]

    /// Standard HFS raster image type codes mapped to human-readable format names.
    private static let imageHFSTypes: [String: String] = [
        "PNGf": "PNG",
        "JPEG": "JPEG",
        "GIFf": "GIF",
        "BMPf": "BMP",
        "TIFF": "TIFF",
        "WEBP": "WebP",
    ]

    /// Standard raster image filename extensions mapped to human-readable format names.
    private static let imageExtensions: [String: String] = [
        "png": "PNG",
        "jpg": "JPEG",
        "jpeg": "JPEG",
        "gif": "GIF",
        "webp": "WebP",
        "bmp": "BMP",
        "tif": "TIFF",
        "tiff": "TIFF",
    ]

    /// Known plain-text filename extensions.
    private static let textExtensions: Set<String> = [
        "txt", "text", "md", "markdown", "applescript", "c", "h", "cpp", "hpp",
        "m", "mm", "swift", "py", "rb", "js", "mjs", "cjs", "ts", "json", "xml",
        "plist", "html", "htm", "css", "sh", "zsh", "bash", "yml", "yaml", "toml",
        "ini", "cfg", "conf", "log", "csv", "tsv", "ps", "eps", "patch", "diff",
        "readme",
    ]

    /// Known Classic Mac executable, system, and binary-only HFS file types that should
    /// render directly as a Classic Mac Fallback Info Card rather than attempting text decoding.
    private static let knownBinaryHFSTypes: Set<String> = [
        "APPL", "INIT", "cdev", "ZSYS", "zsys", "DFIL", "FFIL", "PREF",
        "shlb", "cfrg", "appe", "dfil", "rdev", "DRVR", "WDEF", "CDEF",
        "MDEF", "LDEF", "FKEY", "PRER", "PRES", "adrp", "alis",
    ]

    /// Extract the lowercase path extension from a filename without relying on `NSString` bridging.
    public static func lowercaseExtension(of filename: String) -> String {
        guard let dot = filename.lastIndex(of: "."), dot != filename.startIndex else {
            return ""
        }
        let next = filename.index(after: dot)
        guard next < filename.endIndex else { return "" }
        return filename[next...].lowercased()
    }

    /// Classify an item's Quick Look preview category from its HFS metadata and filename alone
    /// (before downloading or reading fork bytes).
    public static func classifyMetadata(
        name: String,
        isDirectory: Bool,
        fileType: ClassicMacFormats.FourCharCode? = nil,
        creator: ClassicMacFormats.FourCharCode? = nil,
        dataForkLength: Int64 = 0,
        resourceForkLength: Int64 = 0
    ) -> QuickLookPreviewCategory {
        if isDirectory {
            return .folder
        }

        let ext = lowercaseExtension(of: name)
        let typeStr = (fileType?.value ?? 0) != 0 ? fileType?.stringValue : nil
        let creatorStr = (creator?.value ?? 0) != 0 ? creator?.stringValue : nil

        // 1. Disk images & Classic Mac archives (checked before generic TEXT because BinHex is 'TEXT'/'BnHq')
        if let archiveFormat = ClassicMacArchiveFormat.detect(
            filename: name,
            fileType: fileType,
            creator: creator
        ) {
            return archiveFormat == .diskImage ? .diskImage : .archive(archiveFormat)
        }
        if extraDiskImageExtensions.contains(ext) {
            return .diskImage
        }

        // 2. QuickDraw PICT
        if typeStr == "PICT" || ext == "pict" || ext == "pct" {
            return .pict
        }

        // 2b. MacPaint ('PNTG') 1-bit bitmap documents
        if typeStr == "PNTG" || ext == "pntg" || ext == "mpnt" || ext == "mac" {
            return .macPaint
        }

        // 2c. HyperCard ('STAK') 1.x / 2.x stacks
        if typeStr == "STAK" || ext == "stak" || ext == "hc" || ext == "stack" {
            return .hyperCard
        }

        // 3. Standard raster images
        if let typeStr, let fmt = imageHFSTypes[typeStr] {
            return .rasterImage(format: fmt)
        }
        if let fmt = imageExtensions[ext] {
            return .rasterImage(format: fmt)
        }

        // 4. Classic Mac Audio ('sfil' System 7 Sound & standalone 'snd ' files)
        // Note: Classic Mac TrueType/bitmap fonts can also use 'sfil' with creator 'DMOV',
        // whereas System 7 Sounds use 'sfil' with creator 'movr' (or empty creator).
        if typeStr == "snd " || ext == "snd" || ext == "sfil" {
            return .sound
        }
        if typeStr == "sfil" && creatorStr != "DMOV" {
            return .sound
        }

        // 5. Text / SimpleText documents (upgraded to .styledText when a 'styl' resource is present)
        if typeStr == "TEXT" || typeStr == "ttro" || textExtensions.contains(ext) {
            return .plainText
        }

        // 6. Known Classic Mac executables, extensions, control panels, and system files
        if let typeStr, knownBinaryHFSTypes.contains(typeStr) {
            return .binaryFallback
        }

        // 7. Unknown file with zero data fork and non-empty resource fork -> let fallback / sound check decide
        _ = (dataForkLength, resourceForkLength)
        return .binaryFallback
    }

    /// Returns `true` when an item initially classified as `.binaryFallback` has no known
    /// binary HFS type code and is worth probing by content magic (e.g. untyped files on a share).
    public static func shouldProbeDataFork(
        name: String,
        isDirectory: Bool,
        fileType: ClassicMacFormats.FourCharCode?,
        dataForkLength: Int64
    ) -> Bool {
        guard !isDirectory, dataForkLength > 0 else { return false }
        if let ft = fileType, ft.value != 0, ft.value != 0x3F3F_3F3F {
            let typeStr = ft.stringValue
            if knownBinaryHFSTypes.contains(typeStr) {
                return false
            }
        }
        let ext = lowercaseExtension(of: name)
        if ["exe", "dll", "so", "dylib", "o", "a", "wasm", "rom", "pdf"].contains(ext) {
            return false
        }
        return true
    }

    /// Detect standard raster image format magic bytes (PNG, JPEG, GIF, WebP, BMP, TIFF).
    public static func detectStandardImageFormat(_ data: Data) -> String? {
        guard data.count >= 4 else { return nil }
        let b0 = data.byte(at: 0) ?? 0
        let b1 = data.byte(at: 1) ?? 0
        let b2 = data.byte(at: 2) ?? 0
        let b3 = data.byte(at: 3) ?? 0

        if b0 == 0x89 && b1 == 0x50 && b2 == 0x4E && b3 == 0x47 { return "PNG" }
        if b0 == 0xFF && b1 == 0xD8 && b2 == 0xFF { return "JPEG" }
        if b0 == 0x47 && b1 == 0x49 && b2 == 0x46 && b3 == 0x38 { return "GIF" }
        if b0 == 0x42 && b1 == 0x4D { return "BMP" }
        if data.count >= 12,
           b0 == 0x52 && b1 == 0x49 && b2 == 0x46 && b3 == 0x46,
           data.byte(at: 8) == 0x57 && data.byte(at: 9) == 0x45 && data.byte(at: 10) == 0x42 && data.byte(at: 11) == 0x50 {
            return "WebP"
        }
        if (b0 == 0x49 && b1 == 0x49 && b2 == 0x2A && b3 == 0x00)
            || (b0 == 0x4D && b1 == 0x4D && b2 == 0x00 && b3 == 0x2A) {
            return "TIFF"
        }
        return nil
    }

    /// Heuristic check returning `true` if `data` appears to be readable UTF-8 or MacRoman text
    /// rather than arbitrary binary bytes.
    public static func looksLikePlainText(_ data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        let sampleLen = min(data.count, 4096)
        var controlCount = 0
        var nonASCII = 0

        for i in 0..<sampleLen {
            let b = data.byte(at: i) ?? 0
            if b == 0x00 {
                // NUL bytes strongly indicate binary content.
                return false
            }
            if b < 0x20 && b != 0x09 && b != 0x0A && b != 0x0D && b != 0x0C {
                controlCount += 1
            } else if b == 0x7F {
                controlCount += 1
            } else if b >= 0x80 {
                nonASCII += 1
            }
        }

        // Allow up to 2% unusual control bytes; if > 30% high bytes, require valid UTF-8.
        if controlCount * 50 > sampleLen {
            return false
        }
        if nonASCII * 10 > sampleLen * 3 {
            let prefix = data.safeSubdata(offset: 0, length: sampleLen) ?? data
            // The sample can end inside a character, which has up to four bytes.
            let cut = data.count > sampleLen ? 3 : 0
            if (0...cut).contains(where: { String(data: prefix.dropLast($0), encoding: .utf8) != nil }) {
                return true
            }
            // High ratio of non-UTF-8 high bytes is likely compressed/binary rather than MacRoman prose.
            return false
        }
        return true
    }

    /// Refine a metadata category using loaded data-fork (and optional resource-fork) bytes.
    public static func refineCategory(
        initial: QuickLookPreviewCategory,
        filename: String,
        dataFork: Data,
        hasStylResource: Bool = false,
        hasSoundResource: Bool = false
    ) -> QuickLookPreviewCategory {
        switch initial {
        case .folder:
            return .folder
        case .sound:
            if hasSoundResource || MacSoundDecoder.decode(dataFork) != nil {
                return .sound
            }
            return .binaryFallback
        case .plainText:
            if hasStylResource {
                return .styledText
            }
            return .plainText
        case .pict, .macPaint, .hyperCard, .rasterImage, .styledText, .archive, .diskImage:
            return initial
        case .binaryFallback:
            if hasSoundResource && dataFork.isEmpty {
                return .sound
            }
            if !dataFork.isEmpty {
                if HyperCardStackDecoder.looksLikeHyperCardStack(dataFork) {
                    return .hyperCard
                }
                if MacPICTDecoder.looksLikePICT(dataFork) {
                    return .pict
                }
                if MacPaintDecoder.looksLikeMacPaint(dataFork) {
                    return .macPaint
                }
                if let imgFmt = detectStandardImageFormat(dataFork) {
                    return .rasterImage(format: imgFmt)
                }
                if let detectedArchive = ClassicMacArchiveFormat.detect(data: dataFork, filename: nil) {
                    return detectedArchive == .diskImage ? .diskImage : .archive(detectedArchive)
                }
                if looksLikePlainText(dataFork) {
                    return hasStylResource ? .styledText : .plainText
                }
            }
            _ = filename
            return .binaryFallback
        }
    }

    /// Inspect an archive or disk image payload into a Quick Look summary card and optional parsed `HFSVolume`.
    ///
    /// - Parameter resourceFork: The file's resource fork. A Disk Copy 6 (NDIF) image has its chunk map
    ///   there and cannot be read without it (docs/reverse-engineering/08-archives-media.md, section 3.2).
    public static func inspectArchiveSummary(
        data: Data,
        resourceFork: Data? = nil,
        filename: String,
        formatHint: ClassicMacArchiveFormat? = nil,
        maxEntries: Int = 50
    ) -> (summary: QuickLookArchiveSummary, volume: HFSVolume?)? {
        let detected = formatHint ?? ClassicMacArchiveFormat.detect(data: data, filename: filename)
        let ext = lowercaseExtension(of: filename)

        // 1. Disk images (HFS / Disk Copy 4.2 and 6 / APM / ISO / Toast / HDA)
        if detected == .diskImage || extraDiskImageExtensions.contains(ext) {
            if let volume = try? HFSVolume.parse(dataFork: data, resourceFork: resourceFork) {
                let rootItems = volume.contents(ofDirectoryID: HFSVolume.rootDirectoryID).filter { item in
                    !item.finderInfo.finderFlags.contains(.isInvisible)
                        && item.name != "Desktop DB"
                        && item.name != "Desktop DF"
                        && item.name != "Desktop"
                }.sorted { a, b in
                    if a.isDirectory != b.isDirectory { return a.isDirectory }
                    return a.name.lowercased() < b.name.lowercased()
                }
                let entries = rootItems.prefix(maxEntries).map { item in
                    QuickLookArchiveEntrySummary(
                        name: item.name,
                        isDirectory: item.isDirectory,
                        sizeBytes: item.isDirectory ? 0 : (item.dataForkLength + item.resourceForkLength),
                        kindLabel: item.isDirectory ? "Folder" : formattedTypeBadge(item.finderInfo.fileType)
                    )
                }
                let summary = QuickLookArchiveSummary(
                    format: .diskImage,
                    formatLabel: "HFS Disk Image (\(volume.containerFormat.rawValue))",
                    itemCount: rootItems.count,
                    uncompressedBytes: volume.totalBytes,
                    freeBytes: volume.freeBytes,
                    detailSubtitle: "Volume \"\(volume.volumeName)\"",
                    topLevelEntries: entries,
                    canOpenInBrowser: true
                )
                return (summary, volume)
            }

            let fallbackLabel: String = switch ext {
            case "iso": "ISO 9660 Disc Image"
            case "toast": "Toast Disc Image"
            case "hda": "Hard Disk Image (.hda)"
            default: "Disk Image"
            }
            let summary = QuickLookArchiveSummary(
                format: .diskImage,
                formatLabel: fallbackLabel,
                itemCount: 0,
                uncompressedBytes: Int64(data.count),
                detailSubtitle: "Not a Classic HFS volume (or requires external mounting)",
                topLevelEntries: [],
                canOpenInBrowser: false
            )
            return (summary, nil)
        }

        // 2. StuffIt Classic / StuffIt 5
        if detected == .stuffIt || StuffItArchive.isStuffIt(data) {
            let sitData: Data
            if BinHex4.isBinHex(data), let decoded = try? BinHex4.decode(data) {
                sitData = decoded.dataFork
            } else if MacBinary.detectVersion(data) != nil, let decoded = try? MacBinary.decode(data) {
                sitData = decoded.dataFork
            } else {
                sitData = data
            }

            if let archive = try? StuffItArchive.parse(sitData) {
                let versionLabel: String = switch archive.version {
                case .stuffIt5: "StuffIt 5 Archive"
                case .classic: "StuffIt Classic Archive"
                }
                let totalBytes = archive.entries.reduce(Int64(0)) {
                    $0 + $1.unpackedByteCount
                }
                let topLevel = archive.entries.filter { $0.pathComponents.count == 1 }
                let sourceEntries = topLevel.isEmpty ? archive.entries : topLevel
                let sorted = sourceEntries.sorted { a, b in
                    if a.isDirectory != b.isDirectory { return a.isDirectory }
                    return a.name.lowercased() < b.name.lowercased()
                }
                let entries = sorted.prefix(maxEntries).map { entry in
                    QuickLookArchiveEntrySummary(
                        name: entry.name,
                        isDirectory: entry.isDirectory,
                        sizeBytes: entry.isDirectory ? 0 : entry.unpackedByteCount,
                        kindLabel: entry.isDirectory ? "Folder" : formattedTypeBadge(entry.fileType)
                    )
                }
                let summary = QuickLookArchiveSummary(
                    format: .stuffIt,
                    formatLabel: versionLabel,
                    itemCount: archive.entries.count,
                    uncompressedBytes: totalBytes,
                    detailSubtitle: "\(topLevel.count) top-level \(topLevel.count == 1 ? "item" : "items")"
                        + (archive.truncation == nil ? "" : ", incomplete archive"),
                    topLevelEntries: entries,
                    canOpenInBrowser: false
                )
                return (summary, nil)
            }
        }

        // 3. Mac ZIP Archive
        if detected == .macZip || MacZipArchive.isZip(data) {
            if let archive = try? MacZipArchive.parse(data) {
                let totalBytes = archive.entries.reduce(Int64(0)) {
                    $0 + Int64($1.dataFork.count + $1.resourceFork.count)
                }
                let topLevel = topLevelZipEntries(archive.entries, maxEntries: maxEntries)
                let summary = QuickLookArchiveSummary(
                    format: .macZip,
                    formatLabel: "Mac ZIP Archive",
                    itemCount: archive.entries.count,
                    uncompressedBytes: totalBytes,
                    detailSubtitle: "\(topLevel.count) top-level \(topLevel.count == 1 ? "item" : "items")",
                    topLevelEntries: topLevel,
                    canOpenInBrowser: false
                )
                return (summary, nil)
            }
        }

        // 4. BinHex 4.0
        if detected == .binHex || BinHex4.isBinHex(data) {
            if let decoded = try? BinHex4.decode(data) {
                let innerVol = try? HFSVolume.parse(dataFork: decoded.dataFork, resourceFork: decoded.resourceFork)
                let totalSize = Int64(decoded.dataFork.count + decoded.resourceFork.count)
                let tc = formattedTypeCreator(type: decoded.fileType, creator: decoded.creator)
                let entry = QuickLookArchiveEntrySummary(
                    name: decoded.filename,
                    isDirectory: false,
                    sizeBytes: totalSize,
                    kindLabel: formattedTypeBadge(decoded.fileType)
                )
                let subtitle = tc.isEmpty
                    ? "Wraps \"\(decoded.filename)\""
                    : "Wraps \"\(decoded.filename)\" (\(tc))"
                let summary = QuickLookArchiveSummary(
                    format: .binHex,
                    formatLabel: "BinHex 4.0 Archive",
                    itemCount: 1,
                    uncompressedBytes: totalSize,
                    detailSubtitle: subtitle,
                    topLevelEntries: [entry],
                    canOpenInBrowser: innerVol != nil
                )
                return (summary, innerVol)
            }
        }

        // 5. MacBinary I / II / III
        if detected == .macBinary || MacBinary.detectVersion(data) != nil {
            if let decoded = try? MacBinary.decode(data) {
                let verLabel: String = switch MacBinary.detectVersion(data) {
                case .v1: "MacBinary I"
                case .v2: "MacBinary II"
                case .v3: "MacBinary III"
                case nil: "MacBinary Archive"
                }
                let innerVol = try? HFSVolume.parse(dataFork: decoded.dataFork, resourceFork: decoded.resourceFork)
                let totalSize = Int64(decoded.dataFork.count + decoded.resourceFork.count)
                let tc = formattedTypeCreator(type: decoded.fileType, creator: decoded.creator)
                let entry = QuickLookArchiveEntrySummary(
                    name: decoded.filename,
                    isDirectory: false,
                    sizeBytes: totalSize,
                    kindLabel: formattedTypeBadge(decoded.fileType)
                )
                let subtitle = tc.isEmpty
                    ? "Wraps \"\(decoded.filename)\""
                    : "Wraps \"\(decoded.filename)\" (\(tc))"
                let summary = QuickLookArchiveSummary(
                    format: .macBinary,
                    formatLabel: verLabel,
                    itemCount: 1,
                    uncompressedBytes: totalSize,
                    detailSubtitle: subtitle,
                    topLevelEntries: [entry],
                    canOpenInBrowser: innerVol != nil
                )
                return (summary, innerVol)
            }
        }

        return nil
    }

    /// Build a lightweight metadata-only summary card for an archive or disk image that exceeds
    /// the Quick Look preview read cap so the user can still click "Open in Browser" or extract.
    public static func metadataOnlyArchiveSummary(
        filename: String,
        format: ClassicMacArchiveFormat,
        fileSize: Int64
    ) -> QuickLookArchiveSummary {
        let ext = lowercaseExtension(of: filename)
        let label: String = switch format {
        case .diskImage:
            switch ext {
            case "iso": "ISO 9660 Disc Image"
            case "toast": "Toast Disc Image"
            case "hda": "Hard Disk Image (.hda)"
            default: "Classic Mac Disk Image"
            }
        case .stuffIt: "StuffIt Archive"
        case .binHex: "BinHex 4.0 Archive"
        case .macBinary: "MacBinary Archive"
        case .macZip: "Mac ZIP Archive"
        }
        return QuickLookArchiveSummary(
            format: format,
            formatLabel: label,
            itemCount: 0,
            uncompressedBytes: fileSize,
            detailSubtitle: "Large file — open directly to inspect full contents",
            topLevelEntries: [],
            canOpenInBrowser: format == .diskImage,
            isPartialMetadataOnly: true
        )
    }

    private static func topLevelZipEntries(
        _ entries: [MacZipEntry],
        maxEntries: Int
    ) -> [QuickLookArchiveEntrySummary] {
        var seen: Set<String> = []
        var result: [QuickLookArchiveEntrySummary] = []

        for entry in entries {
            guard let top = entry.pathComponents.first, !top.isEmpty else { continue }
            guard seen.insert(top).inserted else { continue }
            let isDir = entry.isDirectory || entry.pathComponents.count > 1
            let size = isDir ? Int64(0) : Int64(entry.dataFork.count + entry.resourceFork.count)
            let kind = isDir ? "Folder" : formattedTypeBadge(entry.finderInfo?.fileType)
            result.append(QuickLookArchiveEntrySummary(
                name: top,
                isDirectory: isDir,
                sizeBytes: size,
                kindLabel: kind
            ))
        }

        return result
            .sorted { a, b in
                if a.isDirectory != b.isDirectory { return a.isDirectory }
                return a.name.lowercased() < b.name.lowercased()
            }
            .prefix(maxEntries)
            .map { $0 }
    }

    private static func formattedTypeBadge(_ code: ClassicMacFormats.FourCharCode?) -> String {
        guard let code, code.value != 0, code.value != 0x3F3F_3F3F else { return "File" }
        let raw = code.stringValue
        return raw.contains(where: { !$0.isWhitespace }) ? raw : "File"
    }

    private static func formattedTypeCreator(
        type: ClassicMacFormats.FourCharCode,
        creator: ClassicMacFormats.FourCharCode
    ) -> String {
        let hasType = type.value != 0
        let hasCreator = creator.value != 0
        guard hasType || hasCreator else { return "" }
        let t = hasType ? "'\(type.stringValue)'" : "—"
        let c = hasCreator ? "'\(creator.stringValue)'" : "—"
        return "\(t) / \(c)"
    }
}

// MARK: - Quick Look Selection Stepper

/// Boundary behavior when stepping Quick Look selection past the start or end of a folder.
public enum QuickLookStepMode: Equatable, Sendable {
    /// Stop at index `0` and `count - 1` (matches macOS Finder arrow navigation).
    case clamp
    /// Wrap from the last item back to `0`, and from `0` back to `count - 1`.
    case wrap
}

/// Position metadata for Quick Look header navigation controls (`◀`, `▶`, `"3 of 12"`).
public struct QuickLookPosition: Equatable, Sendable {
    /// Zero-based index of the active item in the browser's current display order.
    public let index: Int
    /// Total number of navigable items in the browser's current display order.
    public let count: Int
    /// `true` when stepping backward (`-1`) moves to a different item.
    public let canStepPrevious: Bool
    /// `true` when stepping forward (`+1`) moves to a different item.
    public let canStepNext: Bool

    /// One-based display string (e.g. `"3 of 12"`).
    public var displayLabel: String {
        "\(index + 1) of \(count)"
    }
}

/// Pure-Swift selection-stepping helper for Quick Look Prev/Next buttons and arrow-key scrubbing.
public enum QuickLookSelectionStepper {
    /// Compute the next zero-based index when stepping by `delta` over `count` items.
    ///
    /// - Parameters:
    ///   - current: Current zero-based selection index, or `nil` if nothing is selected.
    ///   - count: Total number of items in display order.
    ///   - delta: Step offset (typically `-1` for Previous or `+1` for Next).
    ///   - mode: Whether to clamp at ends (`.clamp`) or wrap around (`.wrap`).
    /// - Returns: The target index in `0..<count`, or `nil` when `count <= 0`.
    public static func steppedIndex(
        current: Int?,
        count: Int,
        delta: Int,
        mode: QuickLookStepMode = .clamp
    ) -> Int? {
        guard count > 0 else { return nil }
        guard let current, current >= 0, current < count else {
            return delta >= 0 ? 0 : (count - 1)
        }
        // Larger steps than there are items mean nothing more, and could overflow.
        let delta = mode == .wrap ? delta % count : max(-count, min(count, delta))
        switch mode {
        case .clamp:
            return max(0, min(count - 1, current + delta))
        case .wrap:
            let rem = (current + delta) % count
            return rem >= 0 ? rem : (rem + count)
        }
    }

    /// Step selection across an ordered list of item identifiers (such as AFP `nodeID`s).
    public static func steppedItemID<ID: Hashable>(
        orderedIDs: [ID],
        selectedIDs: Set<ID>,
        delta: Int,
        mode: QuickLookStepMode = .clamp
    ) -> (id: ID, index: Int)? {
        guard !orderedIDs.isEmpty else { return nil }
        let currentIdx = orderedIDs.firstIndex(where: { selectedIDs.contains($0) })
        guard let nextIdx = steppedIndex(
            current: currentIdx,
            count: orderedIDs.count,
            delta: delta,
            mode: mode
        ) else {
            return nil
        }
        return (orderedIDs[nextIdx], nextIdx)
    }

    /// Compute the current Quick Look position and Prev/Next button enablement for `currentID`.
    public static func position<ID: Equatable>(
        orderedIDs: [ID],
        currentID: ID?,
        mode: QuickLookStepMode = .clamp
    ) -> QuickLookPosition? {
        guard !orderedIDs.isEmpty, let currentID,
              let idx = orderedIDs.firstIndex(of: currentID) else {
            return nil
        }
        let canPrev: Bool
        let canNext: Bool
        switch mode {
        case .clamp:
            canPrev = idx > 0
            canNext = idx + 1 < orderedIDs.count
        case .wrap:
            canPrev = orderedIDs.count > 1
            canNext = orderedIDs.count > 1
        }
        return QuickLookPosition(
            index: idx,
            count: orderedIDs.count,
            canStepPrevious: canPrev,
            canStepNext: canNext
        )
    }
}
