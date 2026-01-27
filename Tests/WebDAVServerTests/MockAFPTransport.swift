// MockAFPTransport.swift
// AfterTalkFSTests
//
// Mock AFPTransport for testing AFPClient without network access

import Foundation
@testable import AFPProtocol

/// Mock AFP transport for testing
/// Allows pre-configured responses and command recording
public actor MockAFPTransport: AFPTransport {
    // MARK: - State

    private var isConnected = false
    private var sessionOpen = false

    // MARK: - Configuration

    /// Server status data to return from getServerStatus
    public var serverStatusData: Data = MockAFPTransport.makeServerStatus()

    /// Error to throw on connect (nil = success)
    public var connectError: Error?

    /// Error to throw on getServerStatus
    public var getStatusError: Error?

    /// Error to throw on openSession
    public var openSessionError: Error?

    /// Pre-configured responses for AFP commands
    /// Key: AFP command byte, Value: response data or error
    public var commandResponses: [UInt8: Result<Data, Error>] = [:]

    /// Pre-configured responses for AFP write commands
    public var writeResponses: [UInt8: Result<Data, Error>] = [:]

    /// Default response when no specific response is configured
    public var defaultCommandResponse: Result<Data, Error> = .success(Data())

    /// Recorded commands for verification
    public private(set) var recordedCommands: [(command: UInt8, data: Data)] = []

    /// Recorded write commands for verification
    public private(set) var recordedWrites: [(command: UInt8, commandData: Data, writeData: Data)] = []

    /// Enumerate responses for pagination testing
    public var enumerateResponses: [Data] = []
    public var enumerateResponseIndex: Int = 0
    public var enumerateErrorAfterResponses: Error?

    /// Icon info responses for pagination testing
    public var iconInfoResponses: [Data] = []
    public var iconInfoResponseIndex: Int = 0

    /// Dynamic command handlers for complex test scenarios
    /// Called with command data, returns response or error
    public var dynamicCommandHandlers: [UInt8: (Data) -> Result<Data, Error>] = [:]

    // MARK: - AFPTransport Protocol

    public func connect() async throws {
        if let error = connectError {
            throw error
        }
        isConnected = true
    }

    public func disconnect() async {
        isConnected = false
        sessionOpen = false
    }

    public func getServerStatus() async throws -> Data {
        if let error = getStatusError {
            throw error
        }
        return serverStatusData
    }

    public func openSession() async throws {
        if let error = openSessionError {
            throw error
        }
        sessionOpen = true
    }

    public func sendAFPCommand(_ commandData: Data) async throws -> Data {
        guard commandData.count > 0 else {
            throw AFPError.protocolError("Empty command data")
        }

        let commandByte = commandData[0]
        recordedCommands.append((command: commandByte, data: commandData))

        // Special handling for enumerate (command 9) with pagination support
        if commandByte == 9 && !enumerateResponses.isEmpty {
            if enumerateResponseIndex < enumerateResponses.count {
                let response = enumerateResponses[enumerateResponseIndex]
                enumerateResponseIndex += 1
                return response
            } else if let error = enumerateErrorAfterResponses {
                throw error
            }
        }

        // Special handling for getIconInfo (command 52) with pagination support
        if commandByte == 52 && !iconInfoResponses.isEmpty {
            if iconInfoResponseIndex < iconInfoResponses.count {
                let response = iconInfoResponses[iconInfoResponseIndex]
                iconInfoResponseIndex += 1
                return response
            } else {
                // End of icons - return itemNotFound
                throw AFPError.afpError(code: -5012)
            }
        }

        // Check for dynamic handler first (allows call-count based responses)
        if let handler = dynamicCommandHandlers[commandByte] {
            let result = handler(commandData)
            switch result {
            case .success(let data):
                return data
            case .failure(let error):
                throw error
            }
        }

        if let response = commandResponses[commandByte] {
            switch response {
            case .success(let data):
                return data
            case .failure(let error):
                throw error
            }
        }

        switch defaultCommandResponse {
        case .success(let data):
            return data
        case .failure(let error):
            throw error
        }
    }

    public func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        guard commandData.count > 0 else {
            throw AFPError.protocolError("Empty command data")
        }

        let commandByte = commandData[0]
        recordedWrites.append((command: commandByte, commandData: commandData, writeData: writeData))

        // Check for dynamic handler first (allows call-count based responses)
        if let handler = dynamicCommandHandlers[commandByte] {
            let result = handler(writeData)
            switch result {
            case .success(let data):
                return data
            case .failure(let error):
                throw error
            }
        }

        // Check write-specific responses first
        if let response = writeResponses[commandByte] {
            switch response {
            case .success(let data):
                return data
            case .failure(let error):
                throw error
            }
        }

        // Fall back to regular command responses
        if let response = commandResponses[commandByte] {
            switch response {
            case .success(let data):
                return data
            case .failure(let error):
                throw error
            }
        }

        switch defaultCommandResponse {
        case .success(let data):
            return data
        case .failure(let error):
            throw error
        }
    }

    // MARK: - Test Helpers

    /// Reset all recorded state
    public func reset() {
        isConnected = false
        sessionOpen = false
        recordedCommands = []
        recordedWrites = []
        enumerateResponseIndex = 0
        iconInfoResponseIndex = 0
    }

    /// Check if a specific command was sent
    public func wasCommandSent(_ commandByte: UInt8) -> Bool {
        recordedCommands.contains { $0.command == commandByte }
    }

    /// Count how many times a command was sent
    public func commandCount(_ commandByte: UInt8) -> Int {
        recordedCommands.filter { $0.command == commandByte }.count
    }

    // MARK: - Mock Data Builders

    /// Create mock AFP server status data
    /// - Parameters:
    ///   - serverName: Server name (default "MockServer")
    ///   - machineType: Machine type (default "Macintosh")
    ///   - versions: Supported AFP versions (default AFP2.1, AFP2.2)
    ///   - uams: Supported UAMs (default No User Authent, Cleartxt Passwrd)
    /// - Returns: Properly formatted AFP server status data
    public static func makeServerStatus(
        serverName: String = "MockServer",
        machineType: String = "Macintosh",
        versions: [String] = ["AFP2.1", "AFP2.2"],
        uams: [String] = ["No User Authent", "Cleartxt Passwrd"]
    ) -> Data {
        var data = Data()

        // Calculate offsets (header is 10 bytes + server name + padding)
        let headerSize = 10
        let serverNameBytes = serverName.asMacFilename
        let serverNameLen = serverNameBytes.count + 1  // +1 for length byte
        let paddedServerNameLen = serverNameLen + (serverNameLen % 2)  // Align to even

        let machineTypeOffset = headerSize + paddedServerNameLen
        let machineTypeBytes = machineType.asMacFilename
        let machineTypeLen = machineTypeBytes.count + 1

        let versionsOffset = machineTypeOffset + machineTypeLen + (machineTypeLen % 2)
        var versionsData = Data([UInt8(versions.count)])
        for v in versions {
            let vBytes = v.asMacFilename
            versionsData.append(UInt8(vBytes.count))
            versionsData.append(contentsOf: vBytes)
        }

        let uamOffset = versionsOffset + versionsData.count + (versionsData.count % 2)
        var uamData = Data([UInt8(uams.count)])
        for u in uams {
            let uBytes = u.asMacFilename
            uamData.append(UInt8(uBytes.count))
            uamData.append(contentsOf: uBytes)
        }

        let iconOffset: UInt16 = 0  // No icon
        let flags: UInt16 = 0x0000  // No special flags

        // Write header
        data.append(contentsOf: withUnsafeBytes(of: UInt16(machineTypeOffset).bigEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: UInt16(versionsOffset).bigEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: UInt16(uamOffset).bigEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: iconOffset.bigEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: flags.bigEndian) { Array($0) })

        // Write server name (Pascal string)
        data.append(UInt8(serverNameBytes.count))
        data.append(contentsOf: serverNameBytes)
        if serverNameLen % 2 != 0 {
            data.append(0)  // Padding
        }

        // Write machine type
        data.append(UInt8(machineTypeBytes.count))
        data.append(contentsOf: machineTypeBytes)
        if machineTypeLen % 2 != 0 {
            data.append(0)  // Padding
        }

        // Write versions
        data.append(versionsData)
        if versionsData.count % 2 != 0 {
            data.append(0)  // Padding
        }

        // Write UAMs
        data.append(uamData)

        return data
    }

    /// Create mock login response
    public static func makeLoginResponse() -> Data {
        // Successful login returns empty payload
        return Data()
    }

    /// Create mock volume list response
    public static func makeVolumeListResponse(volumes: [String]) -> Data {
        var data = Data()
        data.append(UInt8(volumes.count))
        for vol in volumes {
            let volBytes = vol.asMacFilename
            data.append(UInt8(volBytes.count))
            data.append(contentsOf: volBytes)
        }
        return data
    }

    /// Create mock FPOpenVol response
    /// The standard bitmap used by AFPClient is [.volumeID, .attributes, .name] = 0x0121
    /// Response format:
    /// - 2 bytes: bitmap (0x0121)
    /// - 2 bytes: attributes (if bit 0x0001 set)
    /// - 2 bytes: volumeID (if bit 0x0020 set)
    /// - 2 bytes: name offset (if bit 0x0100 set)
    /// - N bytes: pascal string name
    /// - Parameters:
    ///   - volumeID: Volume ID to return
    ///   - name: Volume name (default "TestVol")
    public static func makeOpenVolResponse(volumeID: UInt16, bitmap: UInt16 = 0x0121, name: String = "TestVol") -> Data {
        var data = Data()
        // Bitmap (returned fields)
        data.append(contentsOf: withUnsafeBytes(of: bitmap.bigEndian) { Array($0) })

        // Calculate offsets - fixed fields come first
        // Attributes at offset 0 from params start (which is byte 2)
        // VolumeID follows attributes
        // Name offset is next

        var currentOffset = 0  // Offset from params start

        // Attributes (bit 0x0001) - 2 bytes
        if bitmap & 0x0001 != 0 {
            let attributes: UInt16 = 0x0000  // No special attributes
            data.append(contentsOf: withUnsafeBytes(of: attributes.bigEndian) { Array($0) })
            currentOffset += 2
        }

        // Signature (bit 0x0002) - 2 bytes
        if bitmap & 0x0002 != 0 {
            let signature: UInt16 = 0x4854  // "HT" for HFS
            data.append(contentsOf: withUnsafeBytes(of: signature.bigEndian) { Array($0) })
            currentOffset += 2
        }

        // Creation date (bit 0x0004) - 4 bytes
        if bitmap & 0x0004 != 0 {
            let timestamp: UInt32 = 0
            data.append(contentsOf: withUnsafeBytes(of: timestamp.bigEndian) { Array($0) })
            currentOffset += 4
        }

        // Modification date (bit 0x0008) - 4 bytes
        if bitmap & 0x0008 != 0 {
            let timestamp: UInt32 = 0
            data.append(contentsOf: withUnsafeBytes(of: timestamp.bigEndian) { Array($0) })
            currentOffset += 4
        }

        // Backup date (bit 0x0010) - 4 bytes
        if bitmap & 0x0010 != 0 {
            let timestamp: UInt32 = 0
            data.append(contentsOf: withUnsafeBytes(of: timestamp.bigEndian) { Array($0) })
            currentOffset += 4
        }

        // VolumeID (bit 0x0020) - 2 bytes
        if bitmap & 0x0020 != 0 {
            data.append(contentsOf: withUnsafeBytes(of: volumeID.bigEndian) { Array($0) })
            currentOffset += 2
        }

        // Bytes free (bit 0x0040) - 4 bytes
        if bitmap & 0x0040 != 0 {
            let freeBytes: UInt32 = 1024 * 1024 * 100  // 100 MB free
            data.append(contentsOf: withUnsafeBytes(of: freeBytes.bigEndian) { Array($0) })
            currentOffset += 4
        }

        // Bytes total (bit 0x0080) - 4 bytes
        if bitmap & 0x0080 != 0 {
            let totalBytes: UInt32 = 1024 * 1024 * 500  // 500 MB total
            data.append(contentsOf: withUnsafeBytes(of: totalBytes.bigEndian) { Array($0) })
            currentOffset += 4
        }

        // Name offset (bit 0x0100) - 2 bytes pointing to where name data is
        if bitmap & 0x0100 != 0 {
            // Name offset points to current position (after all fixed fields)
            // Offset is from params start (byte 2 in the response)
            let nameOffset = UInt16(currentOffset + 2)  // +2 for the name offset field itself
            data.append(contentsOf: withUnsafeBytes(of: nameOffset.bigEndian) { Array($0) })

            // Name as Pascal string
            let nameBytes = name.data(using: .macOSRoman) ?? Data(name.utf8)
            data.append(UInt8(nameBytes.count))
            data.append(contentsOf: nameBytes)
        }

        return data
    }

    /// Create mock FPGetVolParms response
    public static func makeGetVolParamsResponse(
        volumeID: UInt16,
        freeBytes: UInt32,
        totalBytes: UInt32,
        blockSize: UInt32 = 512
    ) -> Data {
        // Bitmap for [.volumeID, .attributes, .bytesFree, .bytesTotal, .blockSize, .creationDate, .modificationDate]
        let bitmap: UInt16 = 0x08EF

        var data = Data()
        data.append(contentsOf: withUnsafeBytes(of: bitmap.bigEndian) { Array($0) })

        // Attributes
        let attributes: UInt16 = 0x0000
        data.append(contentsOf: withUnsafeBytes(of: attributes.bigEndian) { Array($0) })

        // Signature
        let signature: UInt16 = 0x4854
        data.append(contentsOf: withUnsafeBytes(of: signature.bigEndian) { Array($0) })

        // Creation date
        let timestamp: UInt32 = 0
        data.append(contentsOf: withUnsafeBytes(of: timestamp.bigEndian) { Array($0) })

        // Modification date
        data.append(contentsOf: withUnsafeBytes(of: timestamp.bigEndian) { Array($0) })

        // VolumeID
        data.append(contentsOf: withUnsafeBytes(of: volumeID.bigEndian) { Array($0) })

        // Bytes free
        data.append(contentsOf: withUnsafeBytes(of: freeBytes.bigEndian) { Array($0) })

        // Bytes total
        data.append(contentsOf: withUnsafeBytes(of: totalBytes.bigEndian) { Array($0) })

        // Block size
        data.append(contentsOf: withUnsafeBytes(of: blockSize.bigEndian) { Array($0) })

        return data
    }

    /// Create mock FPOpenFork response
    public static func makeOpenForkResponse(forkRefNum: UInt16, forkLength: UInt32 = 0) -> Data {
        var data = Data()
        // Bitmap (0 = no extra params)
        let bitmap: UInt16 = 0
        data.append(contentsOf: withUnsafeBytes(of: bitmap.bigEndian) { Array($0) })
        // Fork reference number
        data.append(contentsOf: withUnsafeBytes(of: forkRefNum.bigEndian) { Array($0) })
        return data
    }

    /// File item for enumerate response
    public struct FileItem {
        let name: String
        let isDirectory: Bool
        let nodeID: UInt32
        let dataForkLength: UInt32
        let resourceForkLength: UInt32

        public init(
            name: String,
            isDirectory: Bool,
            nodeID: UInt32,
            dataForkLength: UInt32 = 0,
            resourceForkLength: UInt32 = 0
        ) {
            self.name = name
            self.isDirectory = isDirectory
            self.nodeID = nodeID
            self.dataForkLength = dataForkLength
            self.resourceForkLength = resourceForkLength
        }
    }

    /// Create mock FPEnumerate response
    public static func makeEnumerateResponse(items: [FileItem]) -> Data {
        var data = Data()

        // File bitmap (classicFile): attributes, parentDirID, nodeID, creationDate, modDate, dataForkLen, resForkLen, finderInfo, longName
        // = 0x0001 | 0x0002 | 0x0100 | 0x0004 | 0x0008 | 0x0200 | 0x0400 | 0x0020 | 0x0040 = 0x076F
        let fileBitmap: UInt16 = 0x076F
        // Dir bitmap (classicDirectory): attributes, parentDirID, nodeID, creationDate, modDate, offspringCount, finderInfo, longName
        // = 0x0001 | 0x0002 | 0x0100 | 0x0004 | 0x0008 | 0x0200 | 0x0020 | 0x0040 = 0x036F
        let dirBitmap: UInt16 = 0x036F

        data.append(contentsOf: withUnsafeBytes(of: fileBitmap.bigEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: dirBitmap.bigEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: UInt16(items.count).bigEndian) { Array($0) })

        for item in items {
            var entry = Data()

            // FileDirFlag (bit 7 = isDirectory)
            let flags: UInt8 = item.isDirectory ? 0x80 : 0x00
            entry.append(flags)

            // Parameters in bitmap order
            // Attributes (bit 0)
            let attributes: UInt16 = 0
            entry.append(contentsOf: withUnsafeBytes(of: attributes.bigEndian) { Array($0) })

            // Parent DirID (bit 1)
            let parentDirID: UInt32 = 2
            entry.append(contentsOf: withUnsafeBytes(of: parentDirID.bigEndian) { Array($0) })

            // Creation date (bit 2)
            let creationDate: UInt32 = 0
            entry.append(contentsOf: withUnsafeBytes(of: creationDate.bigEndian) { Array($0) })

            // Modification date (bit 3)
            let modDate: UInt32 = 0
            entry.append(contentsOf: withUnsafeBytes(of: modDate.bigEndian) { Array($0) })

            // Finder Info (bit 5) - 32 bytes
            entry.append(Data(repeating: 0, count: 32))

            // Long name offset (bit 6) - will be filled in
            let nameOffsetPosition = entry.count
            entry.append(contentsOf: [0x00, 0x00])  // Placeholder

            // Node ID (bit 8)
            entry.append(contentsOf: withUnsafeBytes(of: item.nodeID.bigEndian) { Array($0) })

            // Data fork length or offspring count (bit 9)
            if item.isDirectory {
                let offspringCount: UInt16 = 0
                entry.append(contentsOf: withUnsafeBytes(of: offspringCount.bigEndian) { Array($0) })
            } else {
                entry.append(contentsOf: withUnsafeBytes(of: item.dataForkLength.bigEndian) { Array($0) })
            }

            // Resource fork length (bit 10) - files only
            if !item.isDirectory {
                entry.append(contentsOf: withUnsafeBytes(of: item.resourceForkLength.bigEndian) { Array($0) })
            }

            // Update name offset (from start of entry after flags)
            let nameOffset = UInt16(entry.count - 1)  // -1 because offset is from after flags byte
            entry[nameOffsetPosition] = UInt8((nameOffset >> 8) & 0xFF)
            entry[nameOffsetPosition + 1] = UInt8(nameOffset & 0xFF)

            // Long name (Pascal string)
            let nameBytes = item.name.data(using: .macOSRoman) ?? Data(item.name.utf8)
            entry.append(UInt8(nameBytes.count))
            entry.append(nameBytes)

            // Pad entry to even length
            if entry.count % 2 != 0 {
                entry.append(0)
            }

            // Entry length byte (includes the length byte itself)
            let entryLength = UInt8(entry.count + 1)
            data.append(entryLength)
            data.append(entry)
        }

        return data
    }

    /// Create mock FPGetFileDirParams response
    public static func makeFileDirParamsResponse(
        name: String,
        isDirectory: Bool,
        nodeID: UInt32,
        dataForkLength: UInt32 = 0,
        resourceForkLength: UInt32 = 0
    ) -> Data {
        var data = Data()

        let fileBitmap: UInt16 = 0x076F
        let dirBitmap: UInt16 = 0x036F

        data.append(contentsOf: withUnsafeBytes(of: fileBitmap.bigEndian) { Array($0) })
        data.append(contentsOf: withUnsafeBytes(of: dirBitmap.bigEndian) { Array($0) })

        // FileDirFlag + pad
        let flags: UInt8 = isDirectory ? 0x80 : 0x00
        data.append(flags)
        data.append(0x00)  // Pad byte

        // Record start of params for name offset calculation
        let paramsStart = data.count

        // Attributes (bit 0)
        let attributes: UInt16 = 0
        data.append(contentsOf: withUnsafeBytes(of: attributes.bigEndian) { Array($0) })

        // Parent DirID (bit 1)
        let parentDirID: UInt32 = 2
        data.append(contentsOf: withUnsafeBytes(of: parentDirID.bigEndian) { Array($0) })

        // Creation date (bit 2)
        let creationDate: UInt32 = 0
        data.append(contentsOf: withUnsafeBytes(of: creationDate.bigEndian) { Array($0) })

        // Modification date (bit 3)
        let modDate: UInt32 = 0
        data.append(contentsOf: withUnsafeBytes(of: modDate.bigEndian) { Array($0) })

        // Finder Info (bit 5) - 32 bytes
        data.append(Data(repeating: 0, count: 32))

        // Long name offset (bit 6)
        let nameOffsetPosition = data.count
        data.append(contentsOf: [0x00, 0x00])  // Placeholder

        // Node ID (bit 8)
        data.append(contentsOf: withUnsafeBytes(of: nodeID.bigEndian) { Array($0) })

        // Data fork length or offspring count (bit 9)
        if isDirectory {
            let offspringCount: UInt16 = 0
            data.append(contentsOf: withUnsafeBytes(of: offspringCount.bigEndian) { Array($0) })
        } else {
            data.append(contentsOf: withUnsafeBytes(of: dataForkLength.bigEndian) { Array($0) })
        }

        // Resource fork length (bit 10) - files only
        if !isDirectory {
            data.append(contentsOf: withUnsafeBytes(of: resourceForkLength.bigEndian) { Array($0) })
        }

        // Update name offset
        let nameOffset = UInt16(data.count - paramsStart)
        data[nameOffsetPosition] = UInt8((nameOffset >> 8) & 0xFF)
        data[nameOffsetPosition + 1] = UInt8(nameOffset & 0xFF)

        // Long name (Pascal string)
        let nameBytes = name.data(using: .macOSRoman) ?? Data(name.utf8)
        data.append(UInt8(nameBytes.count))
        data.append(nameBytes)

        return data
    }

    /// Create mock FPGetIconInfo response
    public static func makeIconInfoResponse(
        iconTag: UInt32,
        fileType: String,
        iconType: UInt8,
        iconSize: UInt16
    ) -> Data {
        var data = Data()

        // Icon tag
        data.append(contentsOf: withUnsafeBytes(of: iconTag.bigEndian) { Array($0) })

        // File type (4 chars)
        let typeBytes = fileType.data(using: .macOSRoman) ?? Data(fileType.utf8)
        var paddedType = Data(repeating: 0x20, count: 4)  // Pad with spaces
        for (i, byte) in typeBytes.prefix(4).enumerated() {
            paddedType[i] = byte
        }
        data.append(paddedType)

        // Icon type
        data.append(iconType)

        // Pad
        data.append(0x00)

        // Icon size
        data.append(contentsOf: withUnsafeBytes(of: iconSize.bigEndian) { Array($0) })

        return data
    }
}

// MARK: - String Extension for MacRoman
extension String {
    var asMacFilename: Data {
        // Simple ASCII to MacRoman conversion for testing
        return data(using: .macOSRoman) ?? Data(utf8)
    }
}
