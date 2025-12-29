// HFSTypeCreator.swift
// RetroMountFS
//
// HFS Type and Creator code handling for Classic Mac OS file metadata

import Foundation

/// Represents a 4-character Type or Creator code from Classic Mac OS
/// These codes identify file types and the applications that created them
struct FourCharCode: Equatable, Hashable, CustomStringConvertible {
    let value: UInt32

    init(_ value: UInt32) {
        self.value = value
    }

    init(_ string: String) {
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

    init(bytes: [UInt8]) {
        precondition(bytes.count == 4)
        self.value = UInt32(bytes[0]) << 24 |
                     UInt32(bytes[1]) << 16 |
                     UInt32(bytes[2]) << 8 |
                     UInt32(bytes[3])
    }

    init(data: Data) {
        precondition(data.count >= 4)
        self.value = UInt32(data[0]) << 24 |
                     UInt32(data[1]) << 16 |
                     UInt32(data[2]) << 8 |
                     UInt32(data[3])
    }

    var stringValue: String {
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

    var bytes: [UInt8] {
        return [
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF)
        ]
    }

    var data: Data {
        return Data(bytes)
    }

    var description: String {
        return "'\(stringValue)'"
    }

    // MARK: - Common Type Codes

    static let text = FourCharCode("TEXT")
    static let binary = FourCharCode("BINA")
    static let application = FourCharCode("APPL")
    static let folder = FourCharCode("fold")
    static let disk = FourCharCode("disk")
    static let alias = FourCharCode("alis")
    static let jpeg = FourCharCode("JPEG")
    static let gif = FourCharCode("GIFf")
    static let png = FourCharCode("PNGf")
    static let pdf = FourCharCode("PDF ")
    static let mp3 = FourCharCode("MPG3")
    static let aiff = FourCharCode("AIFF")
    static let wave = FourCharCode("WAVE")
    static let movie = FourCharCode("MooV")
    static let stuffit = FourCharCode("SITD")
    static let zip = FourCharCode("ZIP ")

    // MARK: - Common Creator Codes

    static let simpleText = FourCharCode("ttxt")
    static let finder = FourCharCode("MACS")
    static let unknown = FourCharCode("????")
}

/// Complete Finder Info structure (32 bytes for files, 32 bytes for folders)
struct FinderInfo {
    /// File type code (4 bytes)
    var fileType: FourCharCode

    /// Creator code (4 bytes)
    var creator: FourCharCode

    /// Finder flags (2 bytes)
    var finderFlags: FinderFlags

    /// Location in parent window (4 bytes: 2 for v, 2 for h)
    var location: (v: Int16, h: Int16)

    /// Reserved/window folder (2 bytes)
    var reservedFolder: UInt16

    // Extended Finder Info (additional 16 bytes)
    var iconID: Int16
    var reserved: [UInt8]  // 6 bytes
    var scriptCode: Int8
    var extendedFlags: Int8
    var commentID: Int16
    var homeDirectoryID: Int32

    init() {
        self.fileType = FourCharCode(0)
        self.creator = FourCharCode(0)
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

    init(data: Data) {
        precondition(data.count >= 32)

        self.fileType = FourCharCode(data: data.subdata(in: 0..<4))
        self.creator = FourCharCode(data: data.subdata(in: 4..<8))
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

    var data: Data {
        var result = Data(capacity: 32)

        result.append(fileType.data)
        result.append(creator.data)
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
struct FinderFlags: OptionSet {
    let rawValue: UInt16

    static let isOnDesk = FinderFlags(rawValue: 0x0001)
    static let color = FinderFlags(rawValue: 0x000E)  // 3 bits for label color
    static let requiresSwitchLaunch = FinderFlags(rawValue: 0x0020)
    static let isShared = FinderFlags(rawValue: 0x0040)
    static let hasNoINITs = FinderFlags(rawValue: 0x0080)
    static let hasBeenInited = FinderFlags(rawValue: 0x0100)
    static let hasCustomIcon = FinderFlags(rawValue: 0x0400)
    static let isStationery = FinderFlags(rawValue: 0x0800)
    static let nameLocked = FinderFlags(rawValue: 0x1000)
    static let hasBundle = FinderFlags(rawValue: 0x2000)
    static let isInvisible = FinderFlags(rawValue: 0x4000)
    static let isAlias = FinderFlags(rawValue: 0x8000)

    init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    init() {
        self.rawValue = 0
    }

    /// Get the label color (0-7)
    var labelColor: Int {
        return Int((rawValue & 0x000E) >> 1)
    }

    /// Set the label color (0-7)
    mutating func setLabelColor(_ color: Int) {
        let masked = rawValue & ~FinderFlags.color.rawValue
        let colorBits = UInt16((color & 0x07) << 1)
        self = FinderFlags(rawValue: masked | colorBits)
    }
}

// MARK: - UTI Mapping

extension FourCharCode {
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
