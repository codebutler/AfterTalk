// HFSTypeCreator.swift
// AfterTalkFS
//
// HFS Type and Creator code handling for Classic Mac OS file metadata

import BinaryParsing
#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// Represents a 4-character Type or Creator code from Classic Mac OS
/// These codes identify file types and the applications that created them
public struct FourCharCode: Equatable, Hashable, CustomStringConvertible, Sendable {
    public let value: UInt32

    public init(_ value: UInt32) {
        self.value = value
    }

    public init(_ string: String) {
        var result: UInt32 = 0
        let chars = Array(string.utf8.prefix(4))
        for (index, char) in chars.enumerated() {
            result |= UInt32(char) << (24 - index * 8)
        }
        // Pad with spaces if less than 4 characters
        for index in chars.count..<4 {
            result |= UInt32(0x20) << (24 - index * 8)  // ASCII space
        }
        self.value = result
    }

    public init(bytes: [UInt8]) {
        precondition(bytes.count == 4)
        self.value = UInt32(bytes[0]) << 24 |
                     UInt32(bytes[1]) << 16 |
                     UInt32(bytes[2]) << 8 |
                     UInt32(bytes[3])
    }

    public init(data: Data) {
        precondition(data.count >= 4)
        // Use BinaryParsing for cleaner big-endian read
        do {
            self.value = try data.withParserSpan { input in
                try UInt32(parsingBigEndian: &input)
            }
        } catch {
            // Should never happen with precondition above
            self.value = 0
        }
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

    // Extended Finder Info (additional 16 bytes)
    public var iconID: Int16
    public var reserved: [UInt8]  // 6 bytes
    public var scriptCode: Int8
    public var extendedFlags: Int8
    public var commentID: Int16
    public var homeDirectoryID: Int32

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

    /// Initialize from raw data
    /// - Parameters:
    ///   - data: 32-byte FinderInfo data
    ///   - isDirectory: Whether this is directory info (DInfo) vs file info (FInfo).
    ///                  Defaults to false for backward compatibility.
    public init(data: Data, isDirectory: Bool = false) {
        precondition(data.count >= 32)

        self.isDirectory = isDirectory
        self.rawHeader = Data(data.subdata(in: 0..<8))
        self.finderFlags = FinderFlags(rawValue: data.readUInt16(at: 8))
        self.location = (
            v: Int16(bitPattern: data.readUInt16(at: 10)),
            h: Int16(bitPattern: data.readUInt16(at: 12))
        )
        self.reservedFolder = data.readUInt16(at: 14)

        // Extended info
        self.iconID = Int16(bitPattern: data.readUInt16(at: 16))
        self.reserved = Array(data.subdata(in: 18..<24))
        self.scriptCode = Int8(bitPattern: data[24])
        self.extendedFlags = Int8(bitPattern: data[25])
        self.commentID = Int16(bitPattern: data.readUInt16(at: 26))
        self.homeDirectoryID = Int32(bitPattern: data.readUInt32(at: 28))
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
