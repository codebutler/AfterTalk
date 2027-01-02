// HFSTypeCreator.swift
// AfterTalkFS
//
// HFS Type and Creator code handling for Classic Mac OS file metadata

public import BinaryParsing
#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

/// Represents a 4-character Type or Creator code from Classic Mac OS
/// These codes identify file types and the applications that created them
public struct FourCharCode: Equatable, Hashable, CustomStringConvertible, Sendable {
    public let value: UInt32

    public init(_ value: UInt32) {
        self.value = value
    }

    public init(_ string: String) {
        var result: UInt32 = 0
        let macBytes = MacRomanCodec.encodeWithReplacement(string)
        let chars = Array(macBytes.prefix(4))
        for (index, char) in chars.enumerated() {
            result |= UInt32(char) << (24 - index * 8)
        }
        // Pad with spaces if less than 4 characters
        for index in chars.count..<4 {
            result |= UInt32(0x20) << (24 - index * 8)  // ASCII space
        }
        self.value = result
    }

    /// A code that a person or program gives as text, or `nil` if it is not exactly 4 Mac Roman characters.
    /// The initializer without a label cuts a longer text off and fills a shorter one up.
    public init?(exactly string: String) {
        guard let bytes = MacRomanCodec.encode(string) else { return nil }
        self.init(parsingBytes: Array(bytes))
    }

    /// Failable initializer from exactly 4 bytes
    public init?(parsingBytes bytes: [UInt8]) {
        guard bytes.count == 4 else { return nil }
        self.value = UInt32(bytes[0]) << 24 |
                     UInt32(bytes[1]) << 16 |
                     UInt32(bytes[2]) << 8 |
                     UInt32(bytes[3])
    }

    /// Failable slice-safe initializer from Data (requires at least 4 bytes)
    public init?(parsing data: Data) {
        guard data.count >= 4 else { return nil }
        self.value = data.readUInt32(at: 0)
    }

    /// Initialize from bytes (safe: returns 0 if count != 4 instead of trapping)
    public init(bytes: [UInt8]) {
        guard bytes.count == 4 else {
            self.value = 0
            return
        }
        self.value = UInt32(bytes[0]) << 24 |
                     UInt32(bytes[1]) << 16 |
                     UInt32(bytes[2]) << 8 |
                     UInt32(bytes[3])
    }

    /// Initialize from Data (slice-safe: returns 0 if count < 4 instead of trapping)
    public init(data: Data) {
        guard data.count >= 4 else {
            self.value = 0
            return
        }
        self.value = data.readUInt32(at: 0)
    }

    /// Parse a FourCharCode using BinaryParsing
    public init(parsing input: inout ParserSpan) throws(ParsingError) {
        self.value = try UInt32(parsingBigEndian: &input)
    }

    public var stringValue: String {
        var chars: [UInt8] = []
        chars.append(UInt8((value >> 24) & 0xFF))
        chars.append(UInt8((value >> 16) & 0xFF))
        chars.append(UInt8((value >> 8) & 0xFF))
        chars.append(UInt8(value & 0xFF))

        // Convert bytes to string, handling non-printable characters
        return chars.map { byte -> Character in
            if byte >= 32 && byte < 127 {
                return Character(UnicodeScalar(byte))
            } else {
                return "."
            }
        }.reduce("") { $0 + String($1) }
    }

    public var bytes: [UInt8] {
        return [
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF)
        ]
    }

    public var data: Data {
        return Data(bytes)
    }

    public var description: String {
        return "'\(stringValue)'"
    }

    // MARK: - Common Type Codes

    public static let text = FourCharCode("TEXT")
    public static let binary = FourCharCode("BINA")
    public static let application = FourCharCode("APPL")
    public static let folder = FourCharCode("fold")
    public static let disk = FourCharCode("disk")
    public static let alias = FourCharCode("alis")
    public static let jpeg = FourCharCode("JPEG")
    public static let gif = FourCharCode("GIFf")
    public static let png = FourCharCode("PNGf")
    public static let pdf = FourCharCode("PDF ")
    public static let mp3 = FourCharCode("MPG3")
    public static let aiff = FourCharCode("AIFF")
    public static let wave = FourCharCode("WAVE")
    public static let movie = FourCharCode("MooV")
    public static let stuffit = FourCharCode("SITD")
    public static let zip = FourCharCode("ZIP ")

    // MARK: - Common Creator Codes

    public static let simpleText = FourCharCode("ttxt")
    public static let finder = FourCharCode("MACS")
    public static let unknown = FourCharCode("????")
}

extension FinderFlags {
    /// The flags for an item that is new to a Mac, for example one that was unpacked there.
    ///
    /// The Finder takes an item with `hasBeenInited` for one it knows. It does not read the icons of
    /// such an application, and leaves the item where it is, which can be a corner that many others
    /// have too (*Macintosh Toolbox Essentials*, Finder Interface, p. 7-49). StuffIt clears the same
    /// two bits with the mask 0xFEFE (docs/reverse-engineering/08-archives-media.md, section 2.5).
    public var forNewItem: FinderFlags {
        subtracting([.hasBeenInited, .isOnDesk])
    }
}

extension FinderInfo {
    /// This information with ``FinderFlags/forNewItem``.
    public var forNewItem: FinderInfo {
        var info = self
        info.finderFlags = finderFlags.forNewItem
        return info
    }
}

/// Complete Finder Info structure (32 bytes for files, 32 bytes for folders)
///
/// Files use FInfo structure: type (4) + creator (4) + flags (2) + location (4) + folder (2)
/// Directories use DInfo structure: windowRect (8) + flags (2) + location (4) + view (2)
///
/// The first 8 bytes are interpreted differently based on whether this is a file or directory.
public struct FinderInfo: Sendable {
    /// Whether this FinderInfo represents a directory (DInfo) vs file (FInfo)
    public var isDirectory: Bool

    /// Raw first 8 bytes - interpreted as type+creator for files, windowRect for directories
    private var rawHeader: Data

    /// File type code (4 bytes) - only meaningful for files
    /// Returns zero FourCharCode for directories
    public var fileType: FourCharCode {
        get {
            guard !isDirectory else { return FourCharCode(0) }
            return FourCharCode(data: rawHeader.subdata(in: 0..<4))
        }
        set {
            // Only allow setting for files
            guard !isDirectory else { return }
            let bytes = newValue.bytes
            for i in 0..<4 {
                rawHeader[i] = bytes[i]
            }
        }
    }

    /// Creator code (4 bytes) - only meaningful for files
    /// Returns zero FourCharCode for directories
    public var creator: FourCharCode {
        get {
            guard !isDirectory else { return FourCharCode(0) }
            return FourCharCode(data: rawHeader.subdata(in: 4..<8))
        }
        set {
            // Only allow setting for files
            guard !isDirectory else { return }
            let bytes = newValue.bytes
            for i in 0..<4 {
                rawHeader[4 + i] = bytes[i]
            }
        }
    }

    /// Window rectangle for directories (8 bytes: top, left, bottom, right as Int16)
    /// Returns nil for files
    public var windowRect: (top: Int16, left: Int16, bottom: Int16, right: Int16)? {
        get {
            guard isDirectory else { return nil }
            return (
                top: Int16(bitPattern: rawHeader.readUInt16(at: 0)),
                left: Int16(bitPattern: rawHeader.readUInt16(at: 2)),
                bottom: Int16(bitPattern: rawHeader.readUInt16(at: 4)),
                right: Int16(bitPattern: rawHeader.readUInt16(at: 6))
            )
        }
        set {
            guard isDirectory, let rect = newValue else { return }
            let topBytes = UInt16(bitPattern: rect.top).bigEndianBytes
            let leftBytes = UInt16(bitPattern: rect.left).bigEndianBytes
            let bottomBytes = UInt16(bitPattern: rect.bottom).bigEndianBytes
            let rightBytes = UInt16(bitPattern: rect.right).bigEndianBytes
            rawHeader[0] = topBytes[0]; rawHeader[1] = topBytes[1]
            rawHeader[2] = leftBytes[0]; rawHeader[3] = leftBytes[1]
            rawHeader[4] = bottomBytes[0]; rawHeader[5] = bottomBytes[1]
            rawHeader[6] = rightBytes[0]; rawHeader[7] = rightBytes[1]
        }
    }

    /// Finder flags (2 bytes)
    public var finderFlags: FinderFlags

    /// Location in parent window (4 bytes: 2 for v, 2 for h)
    public var location: (v: Int16, h: Int16)

    /// Reserved/window folder (2 bytes) for files, view type (2 bytes) for directories
    public var reservedFolder: UInt16

    /// Directory view mode (frView) — only meaningful for directories.
    /// Lower 3 bits: 0 = icon, 1 = small icon, 2+ = list variants (by name, date, size, kind)
    public var dirViewMode: UInt16 {
        get { reservedFolder & 0x07 }
        set { reservedFolder = (reservedFolder & ~0x07) | (newValue & 0x07) }
    }

    // Extended Finder Info (additional 16 bytes)
    // For files (FXInfo): iconID, reserved, scriptCode, extendedFlags, commentID, homeDirectoryID
    // For directories (DXInfo): scrollPosition, openChain, scriptCode, extendedFlags, commentID, putAwayID
    public var iconID: Int16
    public var reserved: [UInt8] {  // Always normalized to 6 bytes
        didSet {
            if reserved.count != 6 {
                reserved = Self.normalizeReserved(reserved)
            }
        }
    }
    public var scriptCode: Int8
    public var extendedFlags: Int8
    public var commentID: Int16
    public var homeDirectoryID: Int32

    private static func normalizeReserved(_ bytes: [UInt8]) -> [UInt8] {
        if bytes.count == 6 { return bytes }
        if bytes.count > 6 { return Array(bytes.prefix(6)) }
        return bytes + [UInt8](repeating: 0, count: 6 - bytes.count)
    }

    /// Scroll position within the Finder window (frScroll) — only meaningful for directories.
    /// Stored in bytes 16-19 (iconID + reserved[0..1] when viewed as FXInfo).
    public var scrollPosition: (v: Int16, h: Int16) {
        get {
            let v = iconID
            let h = Int16(bitPattern: UInt16(reserved[0]) << 8 | UInt16(reserved[1]))
            return (v: v, h: h)
        }
        set {
            iconID = newValue.v
            let hBytes = UInt16(bitPattern: newValue.h).bigEndianBytes
            reserved[0] = hBytes[0]
            reserved[1] = hBytes[1]
        }
    }

    /// Directory ID chain of open folders (frOpenChain) — only meaningful for directories.
    /// Stored in bytes 20-23 (reserved[2..5] when viewed as FXInfo).
    public var openChain: Int32 {
        get {
            Int32(bitPattern:
                UInt32(reserved[2]) << 24 | UInt32(reserved[3]) << 16 |
                UInt32(reserved[4]) << 8  | UInt32(reserved[5])
            )
        }
        set {
            let bytes = UInt32(bitPattern: newValue).bigEndianBytes
            reserved[2] = bytes[0]
            reserved[3] = bytes[1]
            reserved[4] = bytes[2]
            reserved[5] = bytes[3]
        }
    }

    public init(isDirectory: Bool = false) {
        self.isDirectory = isDirectory
        self.rawHeader = Data(count: 8)
        self.finderFlags = FinderFlags()
        self.location = (0, 0)
        self.reservedFolder = 0
        self.iconID = 0
        self.reserved = [0, 0, 0, 0, 0, 0]
        self.scriptCode = 0
        self.extendedFlags = 0
        self.commentID = 0
        self.homeDirectoryID = 0
    }

    /// Failable slice-safe initializer from raw 32-byte FinderInfo data
    public init?(parsing data: Data, isDirectory: Bool = false) {
        guard data.count >= 32 else { return nil }

        self.isDirectory = isDirectory
        self.rawHeader = data.safeSubdata(offset: 0, length: 8) ?? Data(count: 8)
        self.finderFlags = FinderFlags(rawValue: data.readUInt16(at: 8))
        self.location = (
            v: Int16(bitPattern: data.readUInt16(at: 10)),
            h: Int16(bitPattern: data.readUInt16(at: 12))
        )
        self.reservedFolder = data.readUInt16(at: 14)

        // Extended info
        self.iconID = Int16(bitPattern: data.readUInt16(at: 16))
        self.reserved = Array(data.safeSubdata(offset: 18, length: 6) ?? Data(count: 6))
        self.scriptCode = Int8(bitPattern: data.byte(at: 24) ?? 0)
        self.extendedFlags = Int8(bitPattern: data.byte(at: 25) ?? 0)
        self.commentID = Int16(bitPattern: data.readUInt16(at: 26))
        self.homeDirectoryID = Int32(bitPattern: data.readUInt32(at: 28))
    }

    /// Initialize from raw data (slice-safe; pads short input with zeros instead of trapping)
    /// - Parameters:
    ///   - data: 32-byte FinderInfo data
    ///   - isDirectory: Whether this is directory info (DInfo) vs file info (FInfo).
    ///                  Defaults to false for backward compatibility.
    public init(data: Data, isDirectory: Bool = false) {
        if let parsed = FinderInfo(parsing: data, isDirectory: isDirectory) {
            self = parsed
            return
        }
        var padded = Data(data.prefix(32))
        if padded.count < 32 {
            padded.append(Data(count: 32 - padded.count))
        }
        self = FinderInfo(parsing: padded, isDirectory: isDirectory) ?? FinderInfo(isDirectory: isDirectory)
    }

    public var data: Data {
        var result = Data(capacity: 32)

        result.append(rawHeader)
        result.append(contentsOf: finderFlags.rawValue.bigEndianBytes)
        result.append(contentsOf: UInt16(bitPattern: location.v).bigEndianBytes)
        result.append(contentsOf: UInt16(bitPattern: location.h).bigEndianBytes)
        result.append(contentsOf: reservedFolder.bigEndianBytes)

        // Extended info
        result.append(contentsOf: UInt16(bitPattern: iconID).bigEndianBytes)
        result.append(contentsOf: reserved)
        result.append(UInt8(bitPattern: scriptCode))
        result.append(UInt8(bitPattern: extendedFlags))
        result.append(contentsOf: UInt16(bitPattern: commentID).bigEndianBytes)
        result.append(contentsOf: UInt32(bitPattern: homeDirectoryID).bigEndianBytes)

        return result
    }
}

/// Finder flags from the Finder Info structure
public struct FinderFlags: OptionSet, Sendable {
    public let rawValue: UInt16

    public static let isOnDesk = FinderFlags(rawValue: 0x0001)
    public static let color = FinderFlags(rawValue: 0x000E)  // 3 bits for label color
    public static let requiresSwitchLaunch = FinderFlags(rawValue: 0x0020)
    public static let isShared = FinderFlags(rawValue: 0x0040)
    public static let hasNoINITs = FinderFlags(rawValue: 0x0080)
    public static let hasBeenInited = FinderFlags(rawValue: 0x0100)
    public static let hasCustomIcon = FinderFlags(rawValue: 0x0400)
    public static let isStationery = FinderFlags(rawValue: 0x0800)
    public static let nameLocked = FinderFlags(rawValue: 0x1000)
    public static let hasBundle = FinderFlags(rawValue: 0x2000)
    public static let isInvisible = FinderFlags(rawValue: 0x4000)
    public static let isAlias = FinderFlags(rawValue: 0x8000)

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public init() {
        self.rawValue = 0
    }

    /// Get the label color (0-7)
    public var labelColor: Int {
        return Int((rawValue & 0x000E) >> 1)
    }

    /// Set the label color (0-7)
    public mutating func setLabelColor(_ color: Int) {
        let masked = rawValue & ~FinderFlags.color.rawValue
        let colorBits = UInt16((color & 0x07) << 1)
        self = FinderFlags(rawValue: masked | colorBits)
    }
}

// MARK: - UTI Mapping

public extension FourCharCode {
    /// Map common file type codes to UTI strings
    var uniformTypeIdentifier: String? {
        switch self {
        case .text: return "public.plain-text"
        case .application: return "com.apple.application"
        case .jpeg: return "public.jpeg"
        case .gif: return "com.compuserve.gif"
        case .png: return "public.png"
        case .pdf: return "com.adobe.pdf"
        case .mp3: return "public.mp3"
        case .aiff: return "public.aiff-audio"
        case .wave: return "com.microsoft.waveform-audio"
        case .movie: return "com.apple.quicktime-movie"
        case .zip: return "com.pkware.zip-archive"
        default: return nil
        }
    }

    /// Create a FourCharCode from a UTI string
    static func fromUTI(_ uti: String) -> FourCharCode? {
        switch uti {
        case "public.plain-text": return .text
        case "public.jpeg": return .jpeg
        case "com.compuserve.gif": return .gif
        case "public.png": return .png
        case "com.adobe.pdf": return .pdf
        case "public.mp3": return .mp3
        case "public.aiff-audio": return .aiff
        case "com.microsoft.waveform-audio": return .wave
        case "com.apple.quicktime-movie": return .movie
        case "com.pkware.zip-archive": return .zip
        default: return nil
        }
    }

    /// Guess type code from file extension
    static func fromExtension(_ ext: String) -> FourCharCode {
        switch ext.lowercased() {
        case "txt", "text": return .text
        case "app", "application": return .application
        case "jpg", "jpeg": return .jpeg
        case "gif": return .gif
        case "png": return .png
        case "pdf": return .pdf
        case "mp3": return .mp3
        case "aif", "aiff": return .aiff
        case "wav", "wave": return .wave
        case "mov", "qt": return .movie
        case "zip": return .zip
        case "sit": return .stuffit
        default: return .binary
        }
    }
}
