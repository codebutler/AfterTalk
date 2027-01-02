// FileTypeDetector.swift
// ClassicMacFormats
//
// Detects Mac type/creator codes from file content and extensions

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Detects Mac type/creator codes from file magic signatures and extensions
public struct FileTypeDetector {
    /// A Mac type/creator code pair
    public struct TypeCreator: Sendable {
        public let type: String       // 4-char type code
        public let creator: String    // 4-char creator code
        public let description: String

        public init(type: String, creator: String, description: String) {
            self.type = type
            self.creator = creator
            self.description = description
        }

        public var displayString: String {
            "\(type)/\(creator) (\(description))"
        }
    }

    /// A magic signature rule
    private struct MagicRule {
        let offset: Int
        let magic: Data
        let mask: Data?        // Optional mask for partial matching
        let result: TypeCreator

        func matches(_ data: Data) -> Bool {
            guard data.count >= offset + magic.count else { return false }
            let start = data.startIndex + offset
            let slice = data[start..<(start + magic.count)]

            if let mask = mask {
                // Apply mask before comparing
                for i in 0..<magic.count {
                    let dataByte = slice[slice.startIndex + i]
                    let magicByte = magic[i]
                    let maskByte = mask[i]
                    if (dataByte & maskByte) != (magicByte & maskByte) {
                        return false
                    }
                }
                return true
            } else {
                return slice.elementsEqual(magic)
            }
        }
    }

    // MARK: - Magic Signature Database

    /// Magic rules checked in order (most specific first)
    private static let magicRules: [MagicRule] = [
        // BinHex 4.0 - has distinctive text header
        MagicRule(
            offset: 0,
            magic: Data("(This file must be converted with BinHex".utf8),
            mask: nil,
            result: TypeCreator(type: "TEXT", creator: "BnHq", description: "BinHex 4.0")
        ),

        // StuffIt archives
        MagicRule(
            offset: 0,
            // StuffIt 5. Only the start of the word would also fit a read-me about StuffIt.
            magic: Data("StuffIt (c)1997-".utf8),
            mask: nil,
            result: TypeCreator(type: "SIT!", creator: "SIT!", description: "StuffIt Archive")
        ),
        MagicRule(
            offset: 0,
            magic: Data("SIT!".utf8),
            mask: nil,
            result: TypeCreator(type: "SIT!", creator: "SIT!", description: "StuffIt Archive")
        ),

        // HyperCard Stack ('STAK' magic at offset 4, after 4-byte block size)
        MagicRule(
            offset: 4,
            magic: Data("STAK".utf8),
            mask: nil,
            result: TypeCreator(type: "STAK", creator: "WILD", description: "HyperCard Stack")
        ),

        // Images
        MagicRule(
            offset: 0,
            magic: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),  // PNG header
            mask: nil,
            result: TypeCreator(type: "PNGf", creator: "GKON", description: "PNG Image")
        ),
        MagicRule(
            offset: 0,
            magic: Data([0xFF, 0xD8, 0xFF]),  // JPEG SOI + marker
            mask: nil,
            result: TypeCreator(type: "JPEG", creator: "GKON", description: "JPEG Image")
        ),
        MagicRule(
            offset: 0,
            magic: Data("GIF87a".utf8),
            mask: nil,
            result: TypeCreator(type: "GIFf", creator: "GKON", description: "GIF Image")
        ),
        MagicRule(
            offset: 0,
            magic: Data("GIF89a".utf8),
            mask: nil,
            result: TypeCreator(type: "GIFf", creator: "GKON", description: "GIF Image")
        ),
        MagicRule(
            offset: 0,
            magic: Data([0x49, 0x49, 0x2A, 0x00]),  // TIFF little-endian
            mask: nil,
            result: TypeCreator(type: "TIFF", creator: "GKON", description: "TIFF Image")
        ),
        MagicRule(
            offset: 0,
            magic: Data([0x4D, 0x4D, 0x00, 0x2A]),  // TIFF big-endian
            mask: nil,
            result: TypeCreator(type: "TIFF", creator: "GKON", description: "TIFF Image")
        ),
        MagicRule(
            offset: 0,
            // BMP: "BM", file size, 4 reserved zero bytes, offset of the pixels, and the size of the next
            // header (little-endian, always below 256). The zeros tell it from text that begins with "BM".
            magic: Data("BM".utf8) + Data(count: 16),
            mask: Data([0xFF, 0xFF, 0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0, 0, 0xFF, 0xFF, 0xFF]),
            result: TypeCreator(type: "BMPf", creator: "GKON", description: "BMP Image")
        ),

        // PDF
        MagicRule(
            offset: 0,
            magic: Data("%PDF".utf8),
            mask: nil,
            result: TypeCreator(type: "PDF ", creator: "CARO", description: "PDF Document")
        ),

        // Audio formats
        MagicRule(
            offset: 0,
            magic: Data("FORM".utf8),  // AIFF/AIFF-C (check for AIFF at offset 8)
            mask: nil,
            result: TypeCreator(type: "AIFF", creator: "SCPL", description: "AIFF Audio")
        ),
        MagicRule(
            offset: 0,
            magic: Data("RIFF".utf8),  // WAV (RIFF container)
            mask: nil,
            result: TypeCreator(type: "WAVE", creator: "SCPL", description: "WAV Audio")
        ),
        MagicRule(
            offset: 0,
            // MP3 with ID3 tag. The next byte is the version, 2 to 4, where text has a letter or a space.
            magic: Data("ID3".utf8) + Data(count: 1),
            mask: Data([0xFF, 0xFF, 0xFF, 0xF0]),
            result: TypeCreator(type: "Mp3 ", creator: "TVOD", description: "MP3 Audio")
        ),
        MagicRule(
            offset: 0,
            magic: Data([0xFF, 0xFB]),  // MP3 frame sync
            mask: nil,
            result: TypeCreator(type: "Mp3 ", creator: "TVOD", description: "MP3 Audio")
        ),
        MagicRule(
            offset: 0,
            magic: Data([0xFF, 0xFA]),  // MP3 frame sync (variant)
            mask: nil,
            result: TypeCreator(type: "Mp3 ", creator: "TVOD", description: "MP3 Audio")
        ),

        // Archives
        MagicRule(
            offset: 0,
            magic: Data([0x50, 0x4B, 0x03, 0x04]),  // ZIP
            mask: nil,
            result: TypeCreator(type: "ZIP ", creator: "SITx", description: "ZIP Archive")
        ),
        MagicRule(
            offset: 0,
            magic: Data([0x1F, 0x8B]),  // Gzip
            mask: nil,
            result: TypeCreator(type: "Gzip", creator: "Gzip", description: "Gzip Compressed")
        ),
        MagicRule(
            offset: 0,
            magic: Data([0x42, 0x5A, 0x68]),  // Bzip2 "BZh"
            mask: nil,
            result: TypeCreator(type: "Bzp2", creator: "Bzp2", description: "Bzip2 Compressed")
        ),

        // Video
        MagicRule(
            offset: 4,
            magic: Data("ftyp".utf8),  // MP4/M4V/MOV modern
            mask: nil,
            result: TypeCreator(type: "MooV", creator: "TVOD", description: "QuickTime Movie")
        ),
        MagicRule(
            offset: 4,
            magic: Data("moov".utf8),  // QuickTime
            mask: nil,
            result: TypeCreator(type: "MooV", creator: "TVOD", description: "QuickTime Movie")
        ),
        MagicRule(
            offset: 4,
            magic: Data("mdat".utf8),  // QuickTime data
            mask: nil,
            result: TypeCreator(type: "MooV", creator: "TVOD", description: "QuickTime Movie")
        ),

        // Rich text
        MagicRule(
            offset: 0,
            magic: Data("{\\rtf".utf8),
            mask: nil,
            result: TypeCreator(type: "RTF ", creator: "MSWD", description: "Rich Text Format")
        ),

        // HTML
        MagicRule(
            offset: 0,
            magic: Data("<!DOCTYPE html".utf8),
            mask: nil,
            result: TypeCreator(type: "TEXT", creator: "MOSS", description: "HTML Document")
        ),
        MagicRule(
            offset: 0,
            magic: Data("<html".utf8),
            mask: nil,
            result: TypeCreator(type: "TEXT", creator: "MOSS", description: "HTML Document")
        ),
        MagicRule(
            offset: 0,
            magic: Data("<HTML".utf8),
            mask: nil,
            result: TypeCreator(type: "TEXT", creator: "MOSS", description: "HTML Document")
        ),

        // PostScript
        MagicRule(
            offset: 0,
            magic: Data("%!PS".utf8),
            mask: nil,
            result: TypeCreator(type: "TEXT", creator: "vgrd", description: "PostScript")
        ),

        // Executables
        MagicRule(
            offset: 0,
            magic: Data([0xCA, 0xFE, 0xBA, 0xBE]),  // Mach-O fat binary
            mask: nil,
            result: TypeCreator(type: "APPL", creator: "????", description: "Mac Application")
        ),
        MagicRule(
            offset: 0,
            magic: Data([0xFE, 0xED, 0xFA, 0xCE]),  // Mach-O 32-bit
            mask: nil,
            result: TypeCreator(type: "APPL", creator: "????", description: "Mac Application")
        ),
        MagicRule(
            offset: 0,
            magic: Data([0xFE, 0xED, 0xFA, 0xCF]),  // Mach-O 64-bit
            mask: nil,
            result: TypeCreator(type: "APPL", creator: "????", description: "Mac Application")
        ),
    ]

    // MARK: - Extension Fallback Map

    /// Extension-based type/creator mappings (lowercase extensions)
    private static let extensionMap: [String: TypeCreator] = [
        // Text
        "txt": TypeCreator(type: "TEXT", creator: "ttxt", description: "Plain Text"),
        "text": TypeCreator(type: "TEXT", creator: "ttxt", description: "Plain Text"),
        "md": TypeCreator(type: "TEXT", creator: "ttxt", description: "Markdown"),
        "markdown": TypeCreator(type: "TEXT", creator: "ttxt", description: "Markdown"),
        "rtf": TypeCreator(type: "RTF ", creator: "MSWD", description: "Rich Text Format"),

        // Source code
        "c": TypeCreator(type: "TEXT", creator: "CWIE", description: "C Source"),
        "h": TypeCreator(type: "TEXT", creator: "CWIE", description: "C Header"),
        "cpp": TypeCreator(type: "TEXT", creator: "CWIE", description: "C++ Source"),
        "hpp": TypeCreator(type: "TEXT", creator: "CWIE", description: "C++ Header"),
        "m": TypeCreator(type: "TEXT", creator: "CWIE", description: "Objective-C Source"),
        "swift": TypeCreator(type: "TEXT", creator: "CWIE", description: "Swift Source"),
        "java": TypeCreator(type: "TEXT", creator: "CWIE", description: "Java Source"),
        "py": TypeCreator(type: "TEXT", creator: "Pyth", description: "Python Script"),
        "rb": TypeCreator(type: "TEXT", creator: "Ruby", description: "Ruby Script"),
        "js": TypeCreator(type: "TEXT", creator: "ttxt", description: "JavaScript"),
        "json": TypeCreator(type: "TEXT", creator: "ttxt", description: "JSON"),
        "xml": TypeCreator(type: "TEXT", creator: "ttxt", description: "XML"),
        "yaml": TypeCreator(type: "TEXT", creator: "ttxt", description: "YAML"),
        "yml": TypeCreator(type: "TEXT", creator: "ttxt", description: "YAML"),
        "sh": TypeCreator(type: "TEXT", creator: "ttxt", description: "Shell Script"),

        // Web
        "html": TypeCreator(type: "TEXT", creator: "MOSS", description: "HTML Document"),
        "htm": TypeCreator(type: "TEXT", creator: "MOSS", description: "HTML Document"),
        "css": TypeCreator(type: "TEXT", creator: "ttxt", description: "CSS Stylesheet"),

        // Images
        "jpg": TypeCreator(type: "JPEG", creator: "GKON", description: "JPEG Image"),
        "jpeg": TypeCreator(type: "JPEG", creator: "GKON", description: "JPEG Image"),
        "png": TypeCreator(type: "PNGf", creator: "GKON", description: "PNG Image"),
        "gif": TypeCreator(type: "GIFf", creator: "GKON", description: "GIF Image"),
        "tif": TypeCreator(type: "TIFF", creator: "GKON", description: "TIFF Image"),
        "tiff": TypeCreator(type: "TIFF", creator: "GKON", description: "TIFF Image"),
        "bmp": TypeCreator(type: "BMPf", creator: "GKON", description: "BMP Image"),
        "psd": TypeCreator(type: "8BPS", creator: "8BIM", description: "Photoshop Document"),
        "eps": TypeCreator(type: "EPSF", creator: "ART5", description: "EPS Image"),
        "pct": TypeCreator(type: "PICT", creator: "ttxt", description: "PICT Image"),
        "pict": TypeCreator(type: "PICT", creator: "ttxt", description: "PICT Image"),
        "pntg": TypeCreator(type: "PNTG", creator: "MPNT", description: "MacPaint Document"),
        "mpnt": TypeCreator(type: "PNTG", creator: "MPNT", description: "MacPaint Document"),
        "mac": TypeCreator(type: "PNTG", creator: "MPNT", description: "MacPaint Document"),
        "stak": TypeCreator(type: "STAK", creator: "WILD", description: "HyperCard Stack"),
        "hc": TypeCreator(type: "STAK", creator: "WILD", description: "HyperCard Stack"),
        "ico": TypeCreator(type: "ICO ", creator: "GKON", description: "Windows Icon"),
        "icns": TypeCreator(type: "icns", creator: "MACS", description: "Mac Icon"),
        "svg": TypeCreator(type: "TEXT", creator: "GKON", description: "SVG Image"),

        // Audio
        "aif": TypeCreator(type: "AIFF", creator: "SCPL", description: "AIFF Audio"),
        "aiff": TypeCreator(type: "AIFF", creator: "SCPL", description: "AIFF Audio"),
        "wav": TypeCreator(type: "WAVE", creator: "SCPL", description: "WAV Audio"),
        "mp3": TypeCreator(type: "Mp3 ", creator: "TVOD", description: "MP3 Audio"),
        "m4a": TypeCreator(type: "M4A ", creator: "hook", description: "AAC Audio"),
        "aac": TypeCreator(type: "M4A ", creator: "hook", description: "AAC Audio"),
        "flac": TypeCreator(type: "FLAC", creator: "FLAC", description: "FLAC Audio"),
        "ogg": TypeCreator(type: "OggS", creator: "OggS", description: "Ogg Audio"),
        "mid": TypeCreator(type: "Midi", creator: "SCPL", description: "MIDI"),
        "midi": TypeCreator(type: "Midi", creator: "SCPL", description: "MIDI"),

        // Video
        "mov": TypeCreator(type: "MooV", creator: "TVOD", description: "QuickTime Movie"),
        "mp4": TypeCreator(type: "MooV", creator: "TVOD", description: "MPEG-4 Video"),
        "m4v": TypeCreator(type: "M4V ", creator: "TVOD", description: "MPEG-4 Video"),
        "avi": TypeCreator(type: "VfW ", creator: "TVOD", description: "AVI Video"),
        "mkv": TypeCreator(type: "MKV ", creator: "TVOD", description: "Matroska Video"),
        "wmv": TypeCreator(type: "WMV ", creator: "TVOD", description: "Windows Media Video"),
        "flv": TypeCreator(type: "FLV ", creator: "TVOD", description: "Flash Video"),
        "webm": TypeCreator(type: "WEBM", creator: "TVOD", description: "WebM Video"),

        // Documents
        "pdf": TypeCreator(type: "PDF ", creator: "CARO", description: "PDF Document"),
        "doc": TypeCreator(type: "WDBN", creator: "MSWD", description: "Word Document"),
        "docx": TypeCreator(type: "WDBN", creator: "MSWD", description: "Word Document"),
        "xls": TypeCreator(type: "XLS8", creator: "XCEL", description: "Excel Spreadsheet"),
        "xlsx": TypeCreator(type: "XLS8", creator: "XCEL", description: "Excel Spreadsheet"),
        "ppt": TypeCreator(type: "SLD8", creator: "PPT3", description: "PowerPoint"),
        "pptx": TypeCreator(type: "SLD8", creator: "PPT3", description: "PowerPoint"),
        "ps": TypeCreator(type: "TEXT", creator: "vgrd", description: "PostScript"),

        // Archives
        "zip": TypeCreator(type: "ZIP ", creator: "SITx", description: "ZIP Archive"),
        "sit": TypeCreator(type: "SIT!", creator: "SIT!", description: "StuffIt Archive"),
        "sitx": TypeCreator(type: "SITD", creator: "SITx", description: "StuffIt X Archive"),
        "hqx": TypeCreator(type: "TEXT", creator: "BnHq", description: "BinHex 4.0"),
        "bin": TypeCreator(type: "BINA", creator: "PSPT", description: "MacBinary"),
        "gz": TypeCreator(type: "Gzip", creator: "Gzip", description: "Gzip Compressed"),
        "tgz": TypeCreator(type: "Gzip", creator: "Gzip", description: "Gzipped Tar"),
        "bz2": TypeCreator(type: "Bzp2", creator: "Bzp2", description: "Bzip2 Compressed"),
        "tar": TypeCreator(type: "TARF", creator: "SITx", description: "Tar Archive"),
        "rar": TypeCreator(type: "RARf", creator: "SITx", description: "RAR Archive"),
        "7z": TypeCreator(type: "7ZIP", creator: "SITx", description: "7-Zip Archive"),
        "dmg": TypeCreator(type: "dImg", creator: "ddsk", description: "Disk Image"),
        "img": TypeCreator(type: "dImg", creator: "ddsk", description: "Disk Copy Image"),
        "dsk": TypeCreator(type: "dImg", creator: "ddsk", description: "Disk Image"),
        "cpt": TypeCreator(type: "PACT", creator: "CPCT", description: "Compact Pro Archive"),
        "iso": TypeCreator(type: "rohd", creator: "dCpy", description: "ISO Disk Image"),
        "toast": TypeCreator(type: "CDr4", creator: "TOAS", description: "Toast Image"),
        "smi": TypeCreator(type: "dImg", creator: "ddsk", description: "Self-Mounting Image"),
        "sea": TypeCreator(type: "APPL", creator: "aust", description: "Self-Extracting Archive"),

        // Fonts
        "ttf": TypeCreator(type: "tfil", creator: "DMOV", description: "TrueType Font"),
        "otf": TypeCreator(type: "OTTO", creator: "DMOV", description: "OpenType Font"),
        "dfont": TypeCreator(type: "dfon", creator: "DMOV", description: "Data Fork Font"),

        // Data
        "csv": TypeCreator(type: "TEXT", creator: "XCEL", description: "CSV Data"),
        "tsv": TypeCreator(type: "TEXT", creator: "XCEL", description: "TSV Data"),
        "sql": TypeCreator(type: "TEXT", creator: "ttxt", description: "SQL Script"),
        "db": TypeCreator(type: "DBAS", creator: "SQLI", description: "Database"),
        "sqlite": TypeCreator(type: "DBAS", creator: "SQLI", description: "SQLite Database"),

        // Config
        "plist": TypeCreator(type: "plis", creator: "plnm", description: "Property List"),
        "ini": TypeCreator(type: "TEXT", creator: "ttxt", description: "INI Config"),
        "cfg": TypeCreator(type: "TEXT", creator: "ttxt", description: "Config File"),
        "conf": TypeCreator(type: "TEXT", creator: "ttxt", description: "Config File"),
        "log": TypeCreator(type: "TEXT", creator: "ttxt", description: "Log File"),
    ]

    // MARK: - Detection

    /// Detect type/creator from file data and optional filename
    /// - Parameters:
    ///   - data: File content (at least first 1KB recommended)
    ///   - filename: Optional filename for extension-based fallback
    /// - Returns: Detected type/creator or nil if unknown
    public static func detect(data: Data, filename: String? = nil) -> TypeCreator? {
        // NSString.pathExtension without Foundation: the text after the
        // last ".", unless that dot leads the name or ends it.
        var ext = ""
        if let filename, let dot = filename.lastIndex(of: "."), dot != filename.startIndex,
           filename.index(after: dot) != filename.endIndex {
            ext = filename[filename.index(after: dot)...].lowercased()
        }

        // Some signatures only name a container that many formats share.
        switch detectContainer(data, fileExtension: ext) {
        case .known(let result): return result
        case .unknownContent: return extensionMap[ext]
        case .notAContainer: break
        }

        // Try magic signature matching first
        for rule in magicRules {
            if rule.matches(data) {
                return rule.result
            }
        }

        // Fall back to extension-based detection
        return extensionMap[ext]
    }

    private enum ContainerContent {
        case notAContainer
        case known(TypeCreator)
        /// A container whose content the file name has to tell.
        case unknownContent
    }

    /// Look inside the generic containers: RIFF (WAV, AVI, WebP), IFF `FORM` (AIFF and others), ISO base media
    /// files with an `ftyp` box (ISO/IEC 14496-12 §4.3: movies, AAC audio, HEIC pictures) and ZIP (Office files).
    private static func detectContainer(_ data: Data, fileExtension ext: String) -> ContainerContent {
        func ascii(at offset: Int) -> String? {
            guard data.count >= offset + 4 else { return nil }
            let start = data.startIndex + offset
            return String(decoding: data[start..<(start + 4)], as: UTF8.self)
        }
        func byExtension(_ name: String) -> ContainerContent {
            extensionMap[name].map { .known($0) } ?? .unknownContent
        }

        switch ascii(at: 0) {
        case "RIFF":
            switch ascii(at: 8) {
            case "WAVE": return .notAContainer
            case "AVI ": return byExtension("avi")
            default: return .unknownContent
            }
        case "FORM":
            return ["AIFF", "AIFC"].contains(ascii(at: 8)) ? .notAContainer : .unknownContent
        case "PK\u{03}\u{04}":
            return ["docx", "xlsx", "pptx"].contains(ext) ? byExtension(ext) : .notAContainer
        default:
            break
        }
        guard ascii(at: 4) == "ftyp" else { return .notAContainer }
        switch ascii(at: 8) {
        case "M4A ", "M4B ", "M4P ":
            return byExtension("m4a")
        case "heic", "heix", "hevc", "hevx", "heim", "heis", "mif1", "msf1", "avif", "avis":
            return .unknownContent
        default:
            return ["m4a", "m4v", "mp4"].contains(ext) ? byExtension(ext) : .notAContainer
        }
    }

    #if !os(WASI)
    /// Detect type/creator from a local file path
    /// - Parameter path: Path to local file
    /// - Returns: Detected type/creator or nil if unknown
    public static func detect(path: String) -> TypeCreator? {
        let url = URL(fileURLWithPath: path)

        // Only regular files have content worth sniffing. Opening a FIFO, device, or socket with
        // `FileHandle(forReadingFrom:)` can block the calling thread indefinitely (a FIFO waits for
        // a writer), which would stall the whole volume when automatic Type/Creator restoration is
        // on. `attributesOfItem` reads inode metadata without opening the file, so fall back to the
        // extension map for anything that is not a regular file.
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        guard (attrs?[.type] as? FileAttributeType) == .typeRegular else {
            return extensionMap[url.pathExtension.lowercased()]
        }

        // Read first 1KB for magic detection
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            // Can't read file, try extension only
            let ext = url.pathExtension.lowercased()
            return extensionMap[ext]
        }

        defer { try? handle.close() }

        let data = handle.readData(ofLength: 1024)
        return detect(data: data, filename: url.lastPathComponent)
    }
    #endif
}
