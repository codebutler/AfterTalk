// StuffItArchive.swift
// ClassicMacArchives
//
// Parser and extractor for StuffIt Classic (1.5-4.x: SIT! / rLau) and StuffIt 5
// ("StuffIt (c)1997-...") archives, preserving folder trees, data forks, resource
// forks, Type/Creator, Finder flags, and timestamps (WASI/Linux/macOS safe).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

/// Format generation of a StuffIt archive.
public enum StuffItFormatVersion: Equatable, Sendable {
    case classic(UInt8) // StuffIt 1.5 - 4.x (SIT! / rLau)
    case stuffIt5       // StuffIt 5.x ("StuffIt (c)1997-...")
}

/// An entry (file or folder) inside a StuffIt archive.
public struct StuffItEntry: Equatable, Sendable {
    /// Relative path components from the archive root (e.g., `["Apps", "SimpleText"]`).
    public let pathComponents: [String]
    public let name: String
    public let isDirectory: Bool
    public let fileType: Utilities.FourCharCode
    public let creator: Utilities.FourCharCode
    public let finderFlags: FinderFlags
    public let creationDate: Date?
    public let modificationDate: Date?
    public let dataMethod: UInt8
    public let resourceMethod: UInt8
    public let dataUncompressedLength: Int
    public let resourceUncompressedLength: Int
    public let isEncrypted: Bool

    internal let dataOffset: Int
    internal let dataCompressedLength: Int
    internal let dataCRC: UInt16
    internal let resourceOffset: Int
    internal let resourceCompressedLength: Int
    internal let resourceCRC: UInt16
    internal let verifyCRCs: Bool

    public var relativePath: String {
        pathComponents.joined(separator: "/")
    }
}

/// Parsed StuffIt archive capable of listing entries and extracting forks with metadata.
public struct StuffItArchive: Sendable {
    public let version: StuffItFormatVersion
    public let entries: [StuffItEntry]
    private let rawData: Data

    private static let classicSignatures: Set<UInt32> = [
        0x5349_5421, // "SIT!"
        0x5354_3436, // "ST46"
        0x5354_3530, // "ST50"
        0x5354_3630, // "ST60"
        0x5354_3635, // "ST65"
        0x5354_696E, // "STin"
        0x5354_6932, // "STi2"
        0x5354_6933, // "STi3"
        0x5354_6934, // "STi4"
    ]
    private static let rLauSignature: UInt32 = 0x724C_6175 // "rLau"
    private static let stuffIt5EntryMagic: UInt32 = 0xA5A5_A5A5
    private static let stuffItXPrefix = Data("StuffIt!".utf8)
    private static let stuffIt5Prefix = Data("StuffIt (c)1997-".utf8)

    /// Quick detection check for StuffIt Classic or StuffIt 5 archives.
    public static func isStuffIt(_ data: Data) -> Bool {
        if data.count >= 22 {
            let sig = data.readUInt32(at: 0)
            let rLau = data.readUInt32(at: 10)
            if classicSignatures.contains(sig) && rLau == rLauSignature {
                return true
            }
        }
        if data.count >= 100, let head = data.safeSubdata(offset: 0, length: 16), head == stuffIt5Prefix {
            return true
        }
        if data.count >= 16, let head = data.safeSubdata(offset: 0, length: 8), head == stuffItXPrefix {
            return true
        }
        return false
    }

    /// Parse a StuffIt Classic (1.5–4.x) or StuffIt 5 archive from raw bytes.
    public static func parse(_ data: Data) throws -> StuffItArchive {
        // Detect StuffIt X (.sitx) explicitly and return a descriptive error
        if data.count >= 8, data.safeSubdata(offset: 0, length: 8) == stuffItXPrefix {
            throw ClassicMacArchiveError.unsupportedCompressionMethod(
                0xFF,
                name: "StuffIt X (.sitx) archives are not supported"
            )
        }

        // StuffIt 5 ("StuffIt (c)1997-...")
        if data.count >= 100, data.safeSubdata(offset: 0, length: 16) == stuffIt5Prefix {
            return try parseStuffIt5(data)
        }

        // StuffIt Classic (SIT! / rLau)
        if data.count >= 22 {
            let sig = data.readUInt32(at: 0)
            let rLau = data.readUInt32(at: 10)
            if classicSignatures.contains(sig) && rLau == rLauSignature {
                return try parseClassic(data)
            }
        }

        throw ClassicMacArchiveError.invalidFormat("Data does not start with a recognized StuffIt archive signature")
    }

    /// Extract a single file entry into a `ClassicMacFile` with both forks and full Finder metadata.
    public func extract(_ entry: StuffItEntry) throws -> ClassicMacFile {
        guard !entry.isDirectory else {
            throw ClassicMacArchiveError.invalidFormat("Cannot extract directory entry '\(entry.name)' as a file")
        }
        if entry.isEncrypted {
            throw ClassicMacArchiveError.encryptedArchive("Entry '\(entry.name)' is password-protected")
        }

        let rsrcFork: Data
        if entry.resourceUncompressedLength > 0 {
            guard let comp = rawData.safeSubdata(offset: entry.resourceOffset, length: entry.resourceCompressedLength) else {
                throw ClassicMacArchiveError.truncatedData("Resource fork truncated for '\(entry.name)'")
            }
            rsrcFork = try StuffItDecompressor.decompress(
                comp,
                method: entry.resourceMethod,
                uncompressedLength: entry.resourceUncompressedLength
            )
            if entry.verifyCRCs && entry.resourceCRC != 0 {
                let actual = ClassicMacCRC.ibm(rsrcFork)
                if actual != entry.resourceCRC {
                    throw ClassicMacArchiveError.checksumMismatch(
                        context: "StuffIt resource fork '\(entry.name)'",
                        expected: UInt32(entry.resourceCRC),
                        actual: UInt32(actual)
                    )
                }
            }
        } else {
            rsrcFork = Data()
        }

        let dataFork: Data
        if entry.dataUncompressedLength > 0 {
            guard let comp = rawData.safeSubdata(offset: entry.dataOffset, length: entry.dataCompressedLength) else {
                throw ClassicMacArchiveError.truncatedData("Data fork truncated for '\(entry.name)'")
            }
            dataFork = try StuffItDecompressor.decompress(
                comp,
                method: entry.dataMethod,
                uncompressedLength: entry.dataUncompressedLength
            )
            if entry.verifyCRCs && entry.dataCRC != 0 {
                let actual = ClassicMacCRC.ibm(dataFork)
                if actual != entry.dataCRC {
                    throw ClassicMacArchiveError.checksumMismatch(
                        context: "StuffIt data fork '\(entry.name)'",
                        expected: UInt32(entry.dataCRC),
                        actual: UInt32(actual)
                    )
                }
            }
        } else {
            dataFork = Data()
        }

        return ClassicMacFile(
            filename: entry.name,
            fileType: entry.fileType,
            creator: entry.creator,
            finderFlags: entry.finderFlags,
            creationDate: entry.creationDate,
            modificationDate: entry.modificationDate,
            dataFork: dataFork,
            resourceFork: rsrcFork
        )
    }

    // MARK: - StuffIt Classic (1.5 - 4.x)

    private static func parseClassic(_ data: Data) throws -> StuffItArchive {
        let formatVersion = data.byte(at: 14) ?? 1
        let declaredArchiveLen = Int(data.readUInt32(at: 6))
        let limit = (declaredArchiveLen >= 22 && declaredArchiveLen <= data.count) ? declaredArchiveLen : data.count

        var entries: [StuffItEntry] = []
        var folderStack: [String] = []
        var cursor = 22
        let entryHeaderSize = 112

        while cursor + entryHeaderSize <= limit {
            guard let header = data.safeSubdata(offset: cursor, length: entryHeaderSize) else {
                break
            }

            let storedHeaderCRC = header.readUInt16(at: 110)
            let computedHeaderCRC = ClassicMacCRC.ibm(header.subdata(in: 0..<110))
            if storedHeaderCRC != 0 && storedHeaderCRC != computedHeaderCRC {
                throw ClassicMacArchiveError.checksumMismatch(
                    context: "StuffIt classic entry header at offset \(cursor)",
                    expected: UInt32(storedHeaderCRC),
                    actual: UInt32(computedHeaderCRC)
                )
            }

            let rawRsrcMethod = header[0]
            let rawDataMethod = header[1]
            let isEncrypted = ((rawRsrcMethod & 0x80) != 0) || ((rawDataMethod & 0x80) != 0)
            let rsrcMethod = rawRsrcMethod & 0x7F
            let dataMethod = rawDataMethod & 0x7F

            // End-of-folder marker (method 33)
            if rsrcMethod == 33 || dataMethod == 33 {
                if !folderStack.isEmpty {
                    folderStack.removeLast()
                }
                cursor += entryHeaderSize
                continue
            }

            let nameLen = min(63, Int(header[2]))
            let nameData = header.subdata(in: 3..<(3 + nameLen))
            let rawName = MacRomanCodec.decode(nameData) ?? "Untitled"
            let name = rawName.isEmpty ? "Untitled" : rawName

            let fileType = Utilities.FourCharCode(header.readUInt32(at: 66))
            let creator = Utilities.FourCharCode(header.readUInt32(at: 70))
            let finderFlags = FinderFlags(rawValue: header.readUInt16(at: 74))
            let creationDate = ClassicMacDate.date(fromMacTimestamp: header.readUInt32(at: 76))
            let modificationDate = ClassicMacDate.date(fromMacTimestamp: header.readUInt32(at: 80))

            let rsrcUncompLen = Int(header.readUInt32(at: 84))
            let dataUncompLen = Int(header.readUInt32(at: 88))
            let rsrcCompLen = Int(header.readUInt32(at: 92))
            let dataCompLen = Int(header.readUInt32(at: 96))
            let rsrcCRC = header.readUInt16(at: 100)
            let dataCRC = header.readUInt16(at: 102)

            cursor += entryHeaderSize

            // Start-of-folder marker (method 32)
            if rsrcMethod == 32 || dataMethod == 32 {
                let path = folderStack + [name]
                entries.append(StuffItEntry(
                    pathComponents: path,
                    name: name,
                    isDirectory: true,
                    fileType: Utilities.FourCharCode(0),
                    creator: Utilities.FourCharCode(0),
                    finderFlags: finderFlags,
                    creationDate: creationDate,
                    modificationDate: modificationDate,
                    dataMethod: 0,
                    resourceMethod: 0,
                    dataUncompressedLength: 0,
                    resourceUncompressedLength: 0,
                    isEncrypted: isEncrypted,
                    dataOffset: 0,
                    dataCompressedLength: 0,
                    dataCRC: 0,
                    resourceOffset: 0,
                    resourceCompressedLength: 0,
                    resourceCRC: 0,
                    verifyCRCs: false
                ))
                folderStack.append(name)
                continue
            }

            let rsrcOffset = cursor
            let dataOffset = cursor + rsrcCompLen
            let nextCursor = dataOffset + dataCompLen
            guard nextCursor <= data.count else {
                throw ClassicMacArchiveError.truncatedData("StuffIt entry '\(name)' payload extends past end of archive")
            }

            entries.append(StuffItEntry(
                pathComponents: folderStack + [name],
                name: name,
                isDirectory: false,
                fileType: fileType,
                creator: creator,
                finderFlags: finderFlags,
                creationDate: creationDate,
                modificationDate: modificationDate,
                dataMethod: dataMethod & 0x0F,
                resourceMethod: rsrcMethod & 0x0F,
                dataUncompressedLength: dataUncompLen,
                resourceUncompressedLength: rsrcUncompLen,
                isEncrypted: isEncrypted,
                dataOffset: dataOffset,
                dataCompressedLength: dataCompLen,
                dataCRC: dataCRC,
                resourceOffset: rsrcOffset,
                resourceCompressedLength: rsrcCompLen,
                resourceCRC: rsrcCRC,
                verifyCRCs: true
            ))

            cursor = nextCursor
        }

        return StuffItArchive(version: .classic(formatVersion), entries: entries, rawData: data)
    }

    // MARK: - StuffIt 5 ("StuffIt (c)1997-...")

    private static func parseStuffIt5(_ data: Data) throws -> StuffItArchive {
        guard data.count >= 100 else {
            throw ClassicMacArchiveError.truncatedData("StuffIt 5 header requires at least 100 bytes")
        }

        let firstEntryOffset = Int(data.readUInt32(at: 88))
        guard firstEntryOffset >= 84 && firstEntryOffset < data.count else {
            throw ClassicMacArchiveError.corruptedStructure("Invalid StuffIt 5 first entry offset \(firstEntryOffset)")
        }

        // Map directory entry offset -> full path components
        var dirPaths: [Int: [String]] = [:]
        var entries: [StuffItEntry] = []
        var visitedOffsets: Set<Int> = []
        var pendingSiblings: [Int] = []
        var cursor = firstEntryOffset

        func popNextCursor(preferred: Int) -> Int {
            if preferred > 0 && preferred < data.count && !visitedOffsets.contains(preferred) {
                return preferred
            }
            while let next = pendingSiblings.popLast() {
                if next > 0 && next < data.count && !visitedOffsets.contains(next) {
                    return next
                }
            }
            return 0
        }

        while cursor > 0 && cursor + 48 <= data.count {
            guard visitedOffsets.insert(cursor).inserted else {
                throw ClassicMacArchiveError.corruptedStructure("Cycle detected in StuffIt 5 entry chain at \(cursor)")
            }

            let magic = data.readUInt32(at: cursor)
            guard magic == stuffIt5EntryMagic else {
                break
            }

            let version = data.byte(at: cursor + 4) ?? 1
            let headerSize = Int(data.readUInt16(at: cursor + 6))
            guard headerSize >= 48, cursor + headerSize <= data.count else {
                throw ClassicMacArchiveError.truncatedData("StuffIt 5 entry header truncated at \(cursor)")
            }

            // Verify StuffIt 5 header CRC (CRC-16-IBM over headerSize bytes with CRC field at +32..+33 zeroed)
            let storedHeaderCRC = data.readUInt16(at: cursor + 32)
            if storedHeaderCRC != 0, var headerCopy = data.safeSubdata(offset: cursor, length: headerSize) {
                headerCopy[32] = 0
                headerCopy[33] = 0
                let computed = ClassicMacCRC.ibm(headerCopy)
                if computed != storedHeaderCRC {
                    throw ClassicMacArchiveError.checksumMismatch(
                        context: "StuffIt 5 entry header at offset \(cursor)",
                        expected: UInt32(storedHeaderCRC),
                        actual: UInt32(computed)
                    )
                }
            }

            let flags = data.byte(at: cursor + 9) ?? 0
            let isDir = (flags & 0x40) != 0
            let isEncrypted = (flags & 0x20) != 0
            let creationDate = ClassicMacDate.date(fromMacTimestamp: data.readUInt32(at: cursor + 10))
            let modificationDate = ClassicMacDate.date(fromMacTimestamp: data.readUInt32(at: cursor + 14))
            let nextOffset = Int(data.readUInt32(at: cursor + 22))
            let parentOffset = Int(data.readUInt32(at: cursor + 26))
            let nameSize = Int(data.readUInt16(at: cursor + 30))
            let dataUncompLen = Int(data.readUInt32(at: cursor + 34))
            let dataCompLen = Int(data.readUInt32(at: cursor + 38))
            let dataCRC = data.readUInt16(at: cursor + 42)

            guard 48 + nameSize <= headerSize,
                  let nameData = data.safeSubdata(offset: cursor + 48, length: nameSize) else {
                throw ClassicMacArchiveError.corruptedStructure("StuffIt 5 filename exceeds header bounds")
            }
            let rawName = MacRomanCodec.decode(nameData) ?? "Untitled"
            let name = rawName.isEmpty ? "Untitled" : rawName

            let parentPath = dirPaths[parentOffset] ?? []
            let fullPath = parentPath + [name]

            // End-of-folder marker in StuffIt 5 has dataUncompLen == 0xFFFFFFFF
            if isDir && data.readUInt32(at: cursor + 34) == 0xFFFF_FFFF {
                cursor = popNextCursor(preferred: nextOffset)
                continue
            }

            // Secondary metadata header begins at cursor + headerSize
            let secStart = cursor + headerSize
            var secPos = secStart
            var fileType = Utilities.FourCharCode(0)
            var creator = Utilities.FourCharCode(0)
            var finderFlags = FinderFlags()
            var rsrcUncompLen = 0
            var rsrcCompLen = 0
            var rsrcCRC: UInt16 = 0
            var rsrcMethod: UInt8 = 0
            var hasRsrcFork = false

            if secPos + 2 <= data.count {
                let flags2 = data.readUInt16(at: secPos)
                hasRsrcFork = (flags2 & 0x01) != 0
                let baseSecSize = (version == 1) ? 32 : 36
                if secPos + baseSecSize <= data.count {
                    fileType = Utilities.FourCharCode(data.readUInt32(at: secPos + 4))
                    creator = Utilities.FourCharCode(data.readUInt32(at: secPos + 8))
                    finderFlags = FinderFlags(rawValue: data.readUInt16(at: secPos + 12))
                    secPos += baseSecSize
                }
                if !isDir && hasRsrcFork && secPos + 14 <= data.count {
                    rsrcUncompLen = Int(data.readUInt32(at: secPos))
                    rsrcCompLen = Int(data.readUInt32(at: secPos + 4))
                    rsrcCRC = data.readUInt16(at: secPos + 8)
                    rsrcMethod = data.byte(at: secPos + 12) ?? 0
                    let rsrcPassLen = Int(data.byte(at: secPos + 13) ?? 0)
                    secPos += 14 + rsrcPassLen
                }
            }

            if isDir {
                dirPaths[cursor] = fullPath
                entries.append(StuffItEntry(
                    pathComponents: fullPath,
                    name: name,
                    isDirectory: true,
                    fileType: Utilities.FourCharCode(0),
                    creator: Utilities.FourCharCode(0),
                    finderFlags: finderFlags,
                    creationDate: creationDate,
                    modificationDate: modificationDate,
                    dataMethod: 0,
                    resourceMethod: 0,
                    dataUncompressedLength: 0,
                    resourceUncompressedLength: 0,
                    isEncrypted: isEncrypted,
                    dataOffset: 0,
                    dataCompressedLength: 0,
                    dataCRC: 0,
                    resourceOffset: 0,
                    resourceCompressedLength: 0,
                    resourceCRC: 0,
                    verifyCRCs: false
                ))
                // First child of a StuffIt 5 directory sits at dataCompLen (firstChildOffset)
                let firstChildOffset = Int(data.readUInt32(at: cursor + 38))
                if firstChildOffset > cursor && firstChildOffset < data.count {
                    if nextOffset > 0 && nextOffset < data.count {
                        pendingSiblings.append(nextOffset)
                    }
                    cursor = firstChildOffset
                } else {
                    cursor = popNextCursor(preferred: nextOffset)
                }
            } else {
                let dataMethod = data.byte(at: cursor + 46) ?? 0
                let rsrcOffset = secPos
                let dataOffset = secPos + (hasRsrcFork ? rsrcCompLen : 0)

                entries.append(StuffItEntry(
                    pathComponents: fullPath,
                    name: name,
                    isDirectory: false,
                    fileType: fileType,
                    creator: creator,
                    finderFlags: finderFlags,
                    creationDate: creationDate,
                    modificationDate: modificationDate,
                    dataMethod: dataMethod,
                    resourceMethod: rsrcMethod,
                    dataUncompressedLength: dataUncompLen,
                    resourceUncompressedLength: hasRsrcFork ? rsrcUncompLen : 0,
                    isEncrypted: isEncrypted,
                    dataOffset: dataOffset,
                    dataCompressedLength: dataCompLen,
                    dataCRC: dataCRC,
                    resourceOffset: rsrcOffset,
                    resourceCompressedLength: hasRsrcFork ? rsrcCompLen : 0,
                    resourceCRC: rsrcCRC,
                    verifyCRCs: dataMethod != 15 && rsrcMethod != 15
                ))

                if nextOffset > 0 {
                    cursor = popNextCursor(preferred: nextOffset)
                } else {
                    let afterData = dataOffset + dataCompLen
                    if afterData < data.count && data.readUInt32(at: afterData) == stuffIt5EntryMagic {
                        cursor = popNextCursor(preferred: afterData)
                    } else {
                        cursor = popNextCursor(preferred: 0)
                    }
                }
            }
        }

        return StuffItArchive(version: .stuffIt5, entries: entries, rawData: data)
    }
}
