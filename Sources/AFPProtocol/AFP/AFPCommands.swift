// AFPCommands.swift
// ClassicShareFS
//
// AFP command codes and command builders for AFP 2.1/2.2
// Focused on Classic Mac OS (System 7/8/9) Personal File Sharing compatibility

import BinaryParsing
import Foundation
import Shared
import Utilities

// MARK: - AFP Command Codes

/// AFP command codes (subset for AFP 2.1/2.2)
enum AFPCommand: UInt8 {
    // Session Commands
    case login = 18
    case loginCont = 19
    case logout = 20
    case getServerParams = 16
    case getServerInfo = 15
    case changePassword = 36

    // Volume Commands
    case openVol = 24
    case closeVol = 2
    case getVolParams = 17
    case setVolParams = 32

    // Directory Commands
    case openDir = 25
    case closeDir = 3
    case enumerate = 9
    case createDir = 6
    case getFileDirParams = 34
    case setFileDirParams = 35
    case setDirParams = 29

    // File Commands
    case createFile = 7
    case delete = 8
    case rename = 28
    case moveAndRename = 23
    case copyFile = 5
    case setFileParams = 30

    // Fork Commands
    case openFork = 26
    case closeFork = 4
    case read = 27
    case write = 33
    case flushFork = 11
    case getForkParams = 14
    case setForkParams = 31

    // Misc Commands
    case byteRangeLock = 1
    case flush = 10
    case mapID = 21
    case mapName = 22

    // Desktop Database Commands
    case openDT = 48      // 0x30 - Open desktop database
    case closeDT = 49     // 0x31 - Close desktop database
    case getIcon = 51     // 0x33 - Get icon by creator/type/iconType
    case getIconInfo = 52 // 0x34 - Enumerate icons for a creator
}

// MARK: - AFP Command Builder

/// Builds AFP command packets for AFP 2.1/2.2
public struct AFPCommandBuilder {
    private var data: Data

    /// Create builder with automatic padding byte after command code.
    /// Use this for commands that have a Pad byte after CommandCode, such as:
    /// FPRead, FPCloseFork, FPFlushFork, FPCloseVol, FPCloseDir, FPDelete,
    /// FPRename, FPCreateDir, FPEnumerate, FPGetFileDirParams, FPOpenVol,
    /// FPGetVolParams, FPLogout, FPGetSrvrParams, FPLoginCont
    init(command: AFPCommand) {
        data = Data(capacity: 256)
        data.append(command.rawValue)
        data.append(0x00)  // Padding byte
    }

    /// Create builder WITHOUT automatic padding (command code only).
    /// Use this for commands that have a Flag/Flags byte immediately after CommandCode:
    /// FPLogin, FPWrite, FPByteRangeLock, FPOpenFork, FPCreateFile
    init(commandRaw: AFPCommand) {
        data = Data(capacity: 256)
        data.append(commandRaw.rawValue)
    }

    // MARK: - Writing Primitives

    mutating func writeUInt8(_ value: UInt8) {
        data.append(value)
    }

    mutating func writeInt8(_ value: Int8) {
        data.append(UInt8(bitPattern: value))
    }

    mutating func writeUInt16(_ value: UInt16) {
        data.append(contentsOf: value.bigEndianBytes)
    }

    mutating func writeInt16(_ value: Int16) {
        writeUInt16(UInt16(bitPattern: value))
    }

    mutating func writeUInt32(_ value: UInt32) {
        data.append(contentsOf: value.bigEndianBytes)
    }

    mutating func writeInt32(_ value: Int32) {
        writeUInt32(UInt32(bitPattern: value))
    }

    mutating func writeUInt64(_ value: UInt64) {
        data.append(contentsOf: value.bigEndianBytes)
    }

    mutating func writeInt64(_ value: Int64) {
        writeUInt64(UInt64(bitPattern: value))
    }

    mutating func writeData(_ bytes: Data) {
        data.append(bytes)
    }

    mutating func writeBytes(_ bytes: [UInt8]) {
        data.append(contentsOf: bytes)
    }

    // MARK: - AFP String Types

    /// Write a Pascal-style string (length byte + string)
    /// Uses MacRoman encoding for Classic Mac OS compatibility
    mutating func writePascalString(_ string: String) {
        let encoded = MacRomanCodec.encodeWithReplacement(string)
        let length = min(encoded.count, 255)
        writeUInt8(UInt8(length))
        data.append(encoded.prefix(length))
    }

    /// Write a short name (up to 31 chars, MacRoman)
    /// This is the HFS filename limit
    mutating func writeShortName(_ name: String) {
        // Handle empty pathname specially - don't sanitize (which would convert to "Untitled")
        if name.isEmpty {
            writeUInt8(0)  // Empty string: just length byte 0
            return
        }
        let sanitized = name.asMacFilename(forHFSPlus: false)
        let encoded = MacRomanCodec.encodeWithReplacement(sanitized)
        let length = min(encoded.count, 31)
        writeUInt8(UInt8(length))
        data.append(encoded.prefix(length))
    }

    /// Write an AFP pathname (type byte + name)
    mutating func writePathname(_ path: String, type: PathnameType = .shortName) {
        writeUInt8(type.rawValue)

        switch type {
        case .shortName:
            writeShortName(path)
        case .longName:
            // Long name: up to 255 chars, MacRoman
            writePascalString(path)
        case .utf8Name:
            // Not used for AFP 2.x, but included for completeness
            writePascalString(path)
        }
    }

    /// Write a fixed-length password (8 bytes, null-padded)
    mutating func writePassword(_ password: String) {
        var passBytes = Array(password.prefix(8).utf8)
        while passBytes.count < 8 {
            passBytes.append(0)
        }
        writeBytes(passBytes)
    }

    // MARK: - Padding

    mutating func pad(to boundary: Int) {
        let remainder = data.count % boundary
        if remainder != 0 {
            let padding = boundary - remainder
            for _ in 0..<padding {
                data.append(0)
            }
        }
    }

    mutating func padToEven() {
        if data.count % 2 != 0 {
            data.append(0)
        }
    }

    // MARK: - Build

    func build() -> Data {
        return data
    }

    var count: Int {
        return data.count
    }
}

// MARK: - Pre-built Commands for AFP 2.1/2.2

extension AFPCommandBuilder {

    // MARK: - Session Commands

    /// FPLogin - Guest login (No User Authent)
    static func loginGuest(afpVersion: String = "AFP2.2") -> Data {
        var cmd = AFPCommandBuilder(commandRaw: .login)
        cmd.writePascalString(afpVersion)
        cmd.writePascalString("No User Authent")
        return cmd.build()
    }

    /// FPLogin - Cleartext password login
    static func loginCleartext(afpVersion: String = "AFP2.2",
                                uamName: String = "Cleartxt Passwrd",
                                username: String,
                                password: String) -> Data {
        var cmd = AFPCommandBuilder(commandRaw: .login)
        cmd.writePascalString(afpVersion)
        cmd.writePascalString(uamName)
        cmd.writePascalString(username)
        cmd.padToEven()
        cmd.writePassword(password)
        return cmd.build()
    }

    /// FPLogin - Randnum Exchange login (Stage 1: send username)
    static func loginRandNumStage1(afpVersion: String = "AFP2.2",
                                    uamName: String = "Randnum Exchange",
                                    username: String) -> Data {
        var cmd = AFPCommandBuilder(commandRaw: .login)
        cmd.writePascalString(afpVersion)
        cmd.writePascalString(uamName)
        cmd.writePascalString(username)
        return cmd.build()
    }

    /// FPLoginCont - Randnum Exchange login (Stage 2: send encrypted response)
    static func loginRandNumStage2(encryptedChallenge: Data, contID: UInt16 = 0) -> Data {
        var cmd = AFPCommandBuilder(command: .loginCont)
        // ID field (2 bytes) - continuation ID, typically 0 for Randnum Exchange
        cmd.writeUInt16(contID)
        cmd.writeData(encryptedChallenge)
        return cmd.build()
    }

    /// FPLogin - 2-Way Randnum Exchange login (Stage 1: send username)
    static func loginTwoWayRandNumStage1(afpVersion: String = "AFP2.2",
                                          uamName: String = "2-Way Randnum exchange",
                                          username: String) -> Data {
        var cmd = AFPCommandBuilder(commandRaw: .login)
        cmd.writePascalString(afpVersion)
        cmd.writePascalString(uamName)
        cmd.writePascalString(username)
        return cmd.build()
    }

    /// FPLoginCont - 2-Way Randnum Exchange (Stage 2: send encrypted challenge + our challenge)
    static func loginTwoWayRandNumStage2(encryptedServerChallenge: Data,
                                          clientChallenge: Data,
                                          contID: UInt16 = 0) -> Data {
        var cmd = AFPCommandBuilder(command: .loginCont)
        // ID field (2 bytes) - continuation ID from server
        cmd.writeUInt16(contID)
        // Encrypted server challenge (8 bytes) + client challenge (8 bytes)
        cmd.writeData(encryptedServerChallenge)
        cmd.writeData(clientChallenge)
        return cmd.build()
    }

    /// FPLogout
    static func logout() -> Data {
        let cmd = AFPCommandBuilder(command: .logout)
        return cmd.build()
    }

    /// FPGetSrvrParms - Get list of volumes
    static func getServerParams() -> Data {
        let cmd = AFPCommandBuilder(command: .getServerParams)
        return cmd.build()
    }

    // MARK: - Volume Commands

    /// FPOpenVol - Open a volume
    /// Note: VolumeName is a Pascal string, NOT an AFP pathname (no type byte)
    static func openVolume(name: String, bitmap: VolumeBitmap = .basic, password: String? = nil) -> Data {
        var cmd = AFPCommandBuilder(command: .openVol)
        cmd.writeUInt16(bitmap.rawValue)
        cmd.writePascalString(name)  // Just Pascal string, no pathname type byte

        if let password = password {
            cmd.padToEven()
            cmd.writePassword(password)
        }

        return cmd.build()
    }

    /// FPCloseVol - Close a volume
    static func closeVolume(volumeID: UInt16) -> Data {
        var cmd = AFPCommandBuilder(command: .closeVol)
        cmd.writeUInt16(volumeID)
        return cmd.build()
    }

    /// FPGetVolParms - Get volume parameters
    static func getVolumeParams(volumeID: UInt16, bitmap: VolumeBitmap = .full) -> Data {
        var cmd = AFPCommandBuilder(command: .getVolParams)
        cmd.writeUInt16(volumeID)
        cmd.writeUInt16(bitmap.rawValue)
        return cmd.build()
    }

    // MARK: - Directory Commands

    /// FPEnumerate - List directory contents
    static func enumerate(volumeID: UInt16,
                          directoryID: UInt32,
                          fileBitmap: FileBitmap,
                          directoryBitmap: FileBitmap,
                          reqCount: UInt16 = 100,
                          startIndex: UInt16 = 1,
                          path: String = "") -> Data {
        var cmd = AFPCommandBuilder(command: .enumerate)
        cmd.writeUInt16(volumeID)
        cmd.writeUInt32(directoryID)
        cmd.writeUInt16(fileBitmap.rawValue)
        cmd.writeUInt16(directoryBitmap.rawValue)
        cmd.writeUInt16(reqCount)
        cmd.writeUInt16(startIndex)
        cmd.writeUInt16(AFPConstants.enumerateMaxReplySize)
        cmd.writePathname(path, type: .longName)
        // AFP 2.x requires even-byte alignment
        if cmd.count % 2 != 0 {
            cmd.writeUInt8(0)
        }
        return cmd.build()
    }

    /// FPGetFileDirParms - Get file or directory parameters
    static func getFileDirParams(volumeID: UInt16,
                                  directoryID: UInt32,
                                  fileBitmap: FileBitmap,
                                  directoryBitmap: FileBitmap,
                                  path: String) -> Data {
        var cmd = AFPCommandBuilder(command: .getFileDirParams)
        cmd.writeUInt16(volumeID)
        cmd.writeUInt32(directoryID)
        cmd.writeUInt16(fileBitmap.rawValue)
        cmd.writeUInt16(directoryBitmap.rawValue)
        cmd.writePathname(path, type: .longName)
        // AFP 2.x requires even-byte alignment
        if cmd.count % 2 != 0 {
            cmd.writeUInt8(0)
        }
        return cmd.build()
    }

    /// FPCreateDir - Create a directory
    static func createDirectory(volumeID: UInt16,
                                 directoryID: UInt32,
                                 name: String) -> Data {
        var cmd = AFPCommandBuilder(command: .createDir)
        cmd.writeUInt16(volumeID)
        cmd.writeUInt32(directoryID)
        cmd.writePathname(name, type: .longName)
        // AFP 2.x requires even-byte alignment
        if cmd.count % 2 != 0 {
            cmd.writeUInt8(0)
        }
        return cmd.build()
    }

    // MARK: - File Commands

    /// FPCreateFile - Create a new file
    /// Note: FPCreateFile has Flag byte immediately after command (no padding)
    static func createFile(volumeID: UInt16,
                           directoryID: UInt32,
                           name: String,
                           softCreate: Bool = true) -> Data {
        var cmd = AFPCommandBuilder(commandRaw: .createFile)
        cmd.writeUInt8(softCreate ? 0x00 : 0x80)  // Flag: 0x00=soft create, 0x80=hard create
        cmd.writeUInt16(volumeID)
        cmd.writeUInt32(directoryID)
        // Use longName (type 2) for better compatibility with Classic Mac OS
        cmd.writePathname(name, type: .longName)
        // AFP 2.x requires even-byte alignment
        if cmd.count % 2 != 0 {
            cmd.writeUInt8(0)
        }
        return cmd.build()
    }

    /// FPDelete - Delete a file or empty directory
    static func delete(volumeID: UInt16,
                       directoryID: UInt32,
                       path: String) -> Data {
        var cmd = AFPCommandBuilder(command: .delete)
        cmd.writeUInt16(volumeID)
        cmd.writeUInt32(directoryID)
        cmd.writePathname(path, type: .longName)
        // AFP 2.x requires even-byte alignment
        if cmd.count % 2 != 0 {
            cmd.writeUInt8(0)
        }
        return cmd.build()
    }

    /// FPRename - Rename a file or directory
    static func rename(volumeID: UInt16,
                       directoryID: UInt32,
                       oldPath: String,
                       newName: String) -> Data {
        var cmd = AFPCommandBuilder(command: .rename)
        cmd.writeUInt16(volumeID)
        cmd.writeUInt32(directoryID)
        cmd.writePathname(oldPath, type: .longName)
        cmd.writePathname(newName, type: .longName)
        // AFP 2.x requires even-byte alignment
        if cmd.count % 2 != 0 {
            cmd.writeUInt8(0)
        }
        return cmd.build()
    }

    /// FPSetFileDirParms - Set file or directory parameters (e.g., FinderInfo, timestamps)
    /// Parameters must be written in bitmap order: creationDate, modificationDate, backupDate, finderInfo
    static func setFileDirParams(volumeID: UInt16,
                                  directoryID: UInt32,
                                  path: String,
                                  bitmap: FileBitmap,
                                  creationDate: Date? = nil,
                                  modificationDate: Date? = nil,
                                  backupDate: Date? = nil,
                                  finderInfo: Data? = nil) -> Data {
        var cmd = AFPCommandBuilder(command: .setFileDirParams)
        cmd.writeUInt16(volumeID)
        cmd.writeUInt32(directoryID)
        cmd.writeUInt16(bitmap.rawValue)
        cmd.writePathname(path, type: .longName)
        cmd.padToEven()

        // Write parameters in bitmap order (bits 0, 1 = attributes, parentDirID not writable)
        // Bit 2: Creation Date
        if bitmap.contains(.creationDate), let date = creationDate {
            cmd.writeUInt32(date.afpTimestamp)
        }
        // Bit 3: Modification Date
        if bitmap.contains(.modificationDate), let date = modificationDate {
            cmd.writeUInt32(date.afpTimestamp)
        }
        // Bit 4: Backup Date
        if bitmap.contains(.backupDate), let date = backupDate {
            cmd.writeUInt32(date.afpTimestamp)
        }
        // Bit 5: Finder Info
        if bitmap.contains(.finderInfo), let info = finderInfo {
            cmd.writeData(info)
        }
        return cmd.build()
    }

    // MARK: - Fork Commands

    /// FPOpenFork - Open a file fork for reading/writing
    /// Note: FPOpenFork has Flag byte immediately after command (no padding)
    static func openFork(volumeID: UInt16,
                          directoryID: UInt32,
                          path: String,
                          resourceFork: Bool = false,
                          accessMode: ForkAccessMode) -> Data {
        var cmd = AFPCommandBuilder(commandRaw: .openFork)

        var flags: UInt8 = 0
        if resourceFork {
            flags |= 0x80  // Flag: 0x80 = resource fork, 0x00 = data fork
        }
        cmd.writeUInt8(flags)

        cmd.writeUInt16(volumeID)
        cmd.writeUInt32(directoryID)

        // Bitmap for fork parameters to return (0 = no extra params needed)
        // We already get file length from getFileDirParams
        let forkBitmap: UInt16 = 0x0000
        cmd.writeUInt16(forkBitmap)

        cmd.writeUInt16(accessMode.rawValue)
        cmd.writePathname(path, type: .longName)
        // AFP 2.x requires even-byte alignment
        if cmd.count % 2 != 0 {
            cmd.writeUInt8(0)
        }
        return cmd.build()
    }

    /// FPCloseFork - Close an open fork
    static func closeFork(forkRefNum: UInt16) -> Data {
        var cmd = AFPCommandBuilder(command: .closeFork)
        cmd.writeUInt16(forkRefNum)
        return cmd.build()
    }

    /// FPRead - Read from a fork (32-bit offset/length for AFP 2.x)
    static func read(forkRefNum: UInt16,
                     offset: Int32,
                     length: Int32,
                     newLineMask: UInt8 = 0,
                     newLineChar: UInt8 = 0) -> Data {
        var cmd = AFPCommandBuilder(command: .read)
        cmd.writeUInt16(forkRefNum)
        cmd.writeInt32(offset)
        cmd.writeInt32(length)
        cmd.writeUInt8(newLineMask)
        cmd.writeUInt8(newLineChar)
        return cmd.build()
    }

    /// FPWrite - Write to a fork (32-bit offset/length for AFP 2.x)
    /// Note: The actual data is sent via DSI Write, not in this command
    /// Note: FPWrite has Flag byte immediately after command (no padding)
    static func write(forkRefNum: UInt16,
                      offset: Int32,
                      length: Int32,
                      flag: UInt8 = 0) -> Data {
        var cmd = AFPCommandBuilder(commandRaw: .write)
        cmd.writeUInt8(flag)  // Flag: 0x80 = offset relative to end of fork
        cmd.writeUInt16(forkRefNum)
        cmd.writeInt32(offset)
        cmd.writeInt32(length)
        return cmd.build()
    }

    /// FPFlushFork - Flush fork to disk
    static func flushFork(forkRefNum: UInt16) -> Data {
        var cmd = AFPCommandBuilder(command: .flushFork)
        cmd.writeUInt16(forkRefNum)
        return cmd.build()
    }

    /// FPSetForkParms - Set fork parameters (e.g., fork length for truncation)
    /// Bitmap: 0x0200 = DataForkLen (32-bit), 0x0800 = ExtDataForkLen (64-bit)
    static func setForkParams(forkRefNum: UInt16, dataForkLength: Int64) -> Data {
        var cmd = AFPCommandBuilder(command: .setForkParams)
        cmd.writeUInt16(forkRefNum)

        // Use 32-bit length for Classic Mac compatibility (AFP 2.x)
        // Only use 64-bit if length exceeds 32-bit max
        if dataForkLength <= Int64(Int32.max) {
            cmd.writeUInt16(0x0200)  // Bitmap: DataForkLen (32-bit)
            cmd.writeInt32(Int32(truncatingIfNeeded: dataForkLength))
        } else {
            cmd.writeUInt16(0x0800)  // Bitmap: ExtDataForkLen (64-bit)
            cmd.writeInt64(dataForkLength)
        }
        return cmd.build()
    }

    // MARK: - Byte Range Lock

    /// FPByteRangeLock - Lock a range of bytes in a fork
    /// Note: FPByteRangeLock has Flags byte immediately after command (no padding)
    static func byteRangeLock(forkRefNum: UInt16,
                               offset: Int32,
                               length: Int32,
                               flags: UInt8 = 0) -> Data {
        // Flags: 0x01 = start from end, 0x80 = unlock
        var cmd = AFPCommandBuilder(commandRaw: .byteRangeLock)
        cmd.writeUInt8(flags)
        cmd.writeUInt16(forkRefNum)
        cmd.writeInt32(offset)
        cmd.writeInt32(length)
        return cmd.build()
    }

    // MARK: - Desktop Database Commands

    /// FPOpenDT - Open a volume's desktop database
    /// Returns a DTRefNum for use with other desktop database commands
    static func openDT(volumeID: UInt16) -> Data {
        var cmd = AFPCommandBuilder(command: .openDT)
        cmd.writeUInt16(volumeID)
        return cmd.build()
    }

    /// FPCloseDT - Close a desktop database
    static func closeDT(dtRefNum: UInt16) -> Data {
        var cmd = AFPCommandBuilder(command: .closeDT)
        cmd.writeUInt16(dtRefNum)
        return cmd.build()
    }

    /// FPGetIcon - Get icon data by creator/type/iconType
    /// - Parameters:
    ///   - dtRefNum: Desktop database reference from FPOpenDT
    ///   - creator: File creator code (e.g., 'ttxt' for SimpleText)
    ///   - fileType: File type code (e.g., 'TEXT')
    ///   - iconType: Icon type (1=ICN#, 2=icl4, 3=icl8, 4=ics#, 5=ics4, 6=ics8)
    ///   - length: Maximum bytes to return (should match expected icon size)
    static func getIcon(dtRefNum: UInt16,
                        creator: Utilities.FourCharCode,
                        fileType: Utilities.FourCharCode,
                        iconType: UInt8,
                        length: UInt16) -> Data {
        var cmd = AFPCommandBuilder(command: .getIcon)
        cmd.writeUInt16(dtRefNum)
        cmd.writeData(creator.data)
        cmd.writeData(fileType.data)
        cmd.writeUInt8(iconType)
        cmd.writeUInt8(0)  // Pad
        cmd.writeUInt16(length)
        return cmd.build()
    }

    /// FPGetIconInfo - Enumerate icons registered for a creator
    /// Call repeatedly with increasing iconIndex (starting at 1) until error
    /// - Parameters:
    ///   - dtRefNum: Desktop database reference from FPOpenDT
    ///   - creator: File creator code to enumerate icons for
    ///   - iconIndex: 1-based index of icon to retrieve (start at 1)
    static func getIconInfo(dtRefNum: UInt16,
                            creator: Utilities.FourCharCode,
                            iconIndex: UInt16) -> Data {
        var cmd = AFPCommandBuilder(command: .getIconInfo)
        cmd.writeUInt16(dtRefNum)
        cmd.writeData(creator.data)
        cmd.writeUInt16(iconIndex)
        return cmd.build()
    }
}

// MARK: - Response Parsers

extension AFPCommandBuilder {

    /// Parse FPGetSrvrParms response - returns list of volume names
    static func parseServerParams(data: Data) throws -> (serverTime: Date, volumes: [(name: String, hasPassword: Bool)]) {
        try data.withParserSpan { input in
            let serverTime = try Date(parsingAFPTimestamp: &input)
            let volumeCount = try UInt8(parsing: &input)

            var volumes: [(name: String, hasPassword: Bool)] = []
            for _ in 0..<volumeCount {
                let flags = try UInt8(parsing: &input)
                let hasPassword = (flags & 0x01) != 0
                let name = try String(parsingMacRomanPascal: &input)
                volumes.append((name: name, hasPassword: hasPassword))
            }

            return (serverTime: serverTime, volumes: volumes)
        }
    }

    /// Parse FPOpenVol response - returns volume ID and parameters
    static func parseOpenVolume(data: Data, bitmap: VolumeBitmap) throws -> AFPVolumeInfo {
        try data.withParserSpan { input in
            var info = AFPVolumeInfo()

            // Position after bitmap for offset calculations
            let paramsStart = 2

            let returnedBitmap = VolumeBitmap(rawValue: try UInt16(parsingBigEndian: &input))

            // Read fixed fields in bit order
            if returnedBitmap.contains(.attributes) {
                info.attributes = AFPVolumeInfo.VolumeAttributes(rawValue: try UInt16(parsingBigEndian: &input))
            }
            if returnedBitmap.contains(.signature) {
                info.signature = try UInt16(parsingBigEndian: &input)
            }
            if returnedBitmap.contains(.creationDate) {
                info.creationDate = try Date(parsingAFPTimestamp: &input)
            }
            if returnedBitmap.contains(.modificationDate) {
                info.modificationDate = try Date(parsingAFPTimestamp: &input)
            }
            if returnedBitmap.contains(.backupDate) {
                info.backupDate = try Date(parsingAFPTimestamp: &input)
            }
            if returnedBitmap.contains(.volumeID) {
                info.volumeID = try UInt16(parsingBigEndian: &input)
            }
            if returnedBitmap.contains(.bytesFree) {
                info.freeBytes = UInt64(try UInt32(parsingBigEndian: &input))
            }
            if returnedBitmap.contains(.bytesTotal) {
                info.totalBytes = UInt64(try UInt32(parsingBigEndian: &input))
            }
            if returnedBitmap.contains(.blockSize) {
                info.blockSize = try UInt32(parsingBigEndian: &input)
            }

            // Variable-length field: name offset followed by actual data
            var nameOffset: UInt16 = 0
            if returnedBitmap.contains(.name) {
                nameOffset = try UInt16(parsingBigEndian: &input)
            }

            // Now read the name at offset position or current position
            if returnedBitmap.contains(.name) {
                if nameOffset > 0 && nameOffset != 0xFFFF {
                    // Use offset relative to params start - seek to that position
                    input = try input.seeking(toAbsoluteOffset: paramsStart + Int(nameOffset))
                }
                // If offset is 0 or 0xFFFF, name is at current position (after fixed fields)
                info.name = try String(parsingMacRomanPascal: &input)
            }

            return info
        }
    }

    /// Parse FPOpenFork response - returns fork reference number
    static func parseOpenFork(data: Data) throws -> (forkRefNum: UInt16, forkLength: Int64) {
        try data.withParserSpan { input in
            let bitmap = try UInt16(parsingBigEndian: &input)
            let forkRefNum = try UInt16(parsingBigEndian: &input)

            // Data fork length if requested and available
            var forkLength: Int64 = 0
            if bitmap & 0x0001 != 0 && input.count >= 4 {
                forkLength = Int64(try UInt32(parsingBigEndian: &input))
            }

            return (forkRefNum: forkRefNum, forkLength: forkLength)
        }
    }

    /// Parse FPOpenDT response - returns desktop database reference number
    static func parseOpenDT(data: Data) throws -> UInt16 {
        try data.withParserSpan { input in
            return try UInt16(parsingBigEndian: &input)
        }
    }

    /// Parse FPGetIcon response - returns actual icon data
    /// Response format: ActualLength (2 bytes) + IconBitmap (variable)
    static func parseGetIcon(data: Data) throws -> Data {
        // The response is just the icon bitmap data directly
        // ActualLength is implicit from the response data size
        return data
    }

    /// Icon info returned by FPGetIconInfo
    public struct IconInfo: Sendable {
        public let iconTag: UInt32      // Unique identifier for this icon registration
        public let fileType: Utilities.FourCharCode  // File type this icon is for
        public let iconType: UInt8      // Icon type (1-6)
        public let iconSize: UInt16     // Size of the icon data
    }

    /// Parse FPGetIconInfo response - returns icon metadata
    /// Response format: IconTag (4) + FileType (4) + IconType (1) + Pad (1) + Size (2)
    public static func parseGetIconInfo(data: Data) throws -> IconInfo {
        try data.withParserSpan { input in
            let iconTag = try UInt32(parsingBigEndian: &input)
            let fileTypeData = try Data(parsing: &input, byteCount: 4)
            let fileType = Utilities.FourCharCode(data: fileTypeData)
            let iconType = try UInt8(parsing: &input)
            _ = try UInt8(parsing: &input)  // Pad
            let iconSize = try UInt16(parsingBigEndian: &input)

            return IconInfo(
                iconTag: iconTag,
                fileType: fileType,
                iconType: iconType,
                iconSize: iconSize
            )
        }
    }
}
