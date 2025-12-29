// AFPClient.swift
// RetroMountFS
//
// High-level AFP client for Classic Mac OS (AFP 2.1/2.2)
// Designed for connecting to System 7/8/9 Personal File Sharing

import Foundation
import os.log

/// AFP client for connecting to vintage Mac file servers
actor AFPClient {
    private let logger = Logger(subsystem: "com.retromount.fs", category: "AFP")

    private let dsi: DSISession
    private var isLoggedIn = false
    private var negotiatedVersion: AFPVersion = .afp22
    private var serverInfo: AFPServerInfo?

    // Volume tracking
    private var openVolumes: [UInt16: AFPVolumeInfo] = [:]

    // Fork tracking
    private var openForks: [UInt16: OpenForkInfo] = [:]

    struct OpenForkInfo {
        let volumeID: UInt16
        let directoryID: UInt32
        let name: String
        let isResourceFork: Bool
        let accessMode: ForkAccessMode
    }

    // MARK: - Initialization

    init(host: String, port: UInt16 = 548) {
        self.dsi = DSISession(host: host, port: port)
    }

    // MARK: - Connection

    /// Connect to the AFP server
    func connect() async throws {
        logger.info("Connecting to AFP server...")

        try await dsi.connect()

        // Get server info to determine supported versions and UAMs
        let statusData = try await dsi.getServerStatus()
        serverInfo = try AFPServerInfo(data: statusData)

        if let info = serverInfo {
            logger.info("Connected to '\(info.serverName)' (\(info.machineType))")
            logger.debug("Supported versions: \(info.afpVersions)")
            logger.debug("Supported UAMs: \(info.uamList)")

            // Negotiate version (prefer AFP 2.2, fall back to 2.1)
            if info.afpVersions.contains("AFP2.2") {
                negotiatedVersion = .afp22
            } else if info.afpVersions.contains("AFP2.1") {
                negotiatedVersion = .afp21
            } else {
                throw AFPError.unsupportedVersion("Server does not support AFP 2.1 or 2.2")
            }
        }
    }

    /// Disconnect from the server
    func disconnect() async {
        logger.info("Disconnecting from AFP server...")

        // Close all open forks
        for forkRefNum in openForks.keys {
            try? await closeFork(forkRefNum)
        }

        // Close all volumes
        for volumeID in openVolumes.keys {
            try? await closeVolume(volumeID)
        }

        // Logout if logged in
        if isLoggedIn {
            let logoutCmd = AFPCommandBuilder.logout()
            _ = try? await dsi.sendAFPCommand(logoutCmd)
            isLoggedIn = false
        }

        await dsi.disconnect()
    }

    // MARK: - Server Info

    /// Get server information
    var serverName: String {
        return serverInfo?.serverName ?? "Unknown"
    }

    var machineType: String {
        return serverInfo?.machineType ?? "Unknown"
    }

    var supportedUAMs: [String] {
        return serverInfo?.uamList ?? []
    }

    // MARK: - Authentication

    /// Login as guest (No User Authent)
    func loginGuest() async throws {
        guard serverInfo?.uamList.contains("No User Authent") ?? false else {
            throw AFPError.unsupportedUAM("Guest login not supported by server")
        }

        let loginCmd = AFPCommandBuilder.loginGuest(afpVersion: negotiatedVersion.rawValue)
        _ = try await dsi.sendAFPCommand(loginCmd)

        isLoggedIn = true
        logger.info("Logged in as guest")
    }

    /// Login with username and password
    func login(username: String, password: String) async throws {
        // Determine best available UAM
        let uams = serverInfo?.uamList ?? []

        if uams.contains("Randnum Exchange") {
            try await loginRandNum(username: username, password: password)
        } else if uams.contains("Cleartxt Passwrd") {
            try await loginCleartext(username: username, password: password)
        } else {
            throw AFPError.unsupportedUAM("No supported authentication method")
        }
    }

    /// Login with cleartext password (for very old servers)
    private func loginCleartext(username: String, password: String) async throws {
        logger.debug("Attempting cleartext login for '\(username)'")

        let loginCmd = AFPCommandBuilder.loginCleartext(
            afpVersion: negotiatedVersion.rawValue,
            username: username,
            password: password
        )
        _ = try await dsi.sendAFPCommand(loginCmd)

        isLoggedIn = true
        logger.info("Logged in as '\(username)' (cleartext)")
    }

    /// Login with Randnum Exchange (more secure)
    private func loginRandNum(username: String, password: String) async throws {
        logger.debug("Attempting Randnum Exchange login for '\(username)'")

        // Stage 1: Send username, get challenge
        let stage1Cmd = AFPCommandBuilder.loginRandNumStage1(
            afpVersion: negotiatedVersion.rawValue,
            username: username
        )

        let challengeData: Data
        do {
            challengeData = try await dsi.sendAFPCommand(stage1Cmd)
        } catch let error as AFPError {
            if case .afpError(let code) = error,
               code == AFPResultCode.authContinue.rawValue {
                // Expected - we need to continue with stage 2
                // The challenge is in the error response... but we need to handle this differently
                throw error  // For now, let the caller handle this
            }
            throw error
        }

        // We expect to get an authContinue error with the challenge
        // The challenge is 8 bytes of random data from the server

        guard challengeData.count >= 8 else {
            throw AFPError.protocolError("Invalid Randnum challenge (too short)")
        }

        let challenge = challengeData.prefix(8)

        // Stage 2: Encrypt challenge with password and send back
        let encryptedResponse = try RandNumAuth.encryptChallenge(
            challenge: Data(challenge),
            password: password
        )

        let stage2Cmd = AFPCommandBuilder.loginRandNumStage2(encryptedChallenge: encryptedResponse)
        _ = try await dsi.sendAFPCommand(stage2Cmd)

        isLoggedIn = true
        logger.info("Logged in as '\(username)' (Randnum Exchange)")
    }

    // MARK: - Volume Operations

    /// Get list of available volumes
    func getVolumes() async throws -> [(name: String, hasPassword: Bool)] {
        guard isLoggedIn else {
            throw AFPError.notConnected
        }

        let cmd = AFPCommandBuilder.getServerParams()
        let response = try await dsi.sendAFPCommand(cmd)

        let result = try AFPCommandBuilder.parseServerParams(data: response)
        return result.volumes
    }

    /// Open a volume by name
    func openVolume(name: String, password: String? = nil) async throws -> UInt16 {
        guard isLoggedIn else {
            throw AFPError.notConnected
        }

        logger.info("Opening volume '\(name)'")

        let cmd = AFPCommandBuilder.openVolume(
            name: name,
            bitmap: [.volumeID, .attributes, .name, .bytesFree, .bytesTotal],
            password: password
        )
        let response = try await dsi.sendAFPCommand(cmd)

        let volumeInfo = try AFPCommandBuilder.parseOpenVolume(
            data: response,
            bitmap: [.volumeID, .attributes, .name, .bytesFree, .bytesTotal]
        )

        openVolumes[volumeInfo.volumeID] = volumeInfo

        logger.info("Opened volume '\(name)' (ID: \(volumeInfo.volumeID))")
        return volumeInfo.volumeID
    }

    /// Close an open volume
    func closeVolume(_ volumeID: UInt16) async throws {
        guard openVolumes[volumeID] != nil else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }

        let cmd = AFPCommandBuilder.closeVolume(volumeID: volumeID)
        _ = try await dsi.sendAFPCommand(cmd)

        openVolumes.removeValue(forKey: volumeID)
        logger.info("Closed volume \(volumeID)")
    }

    /// Get volume information
    func getVolumeInfo(_ volumeID: UInt16) -> AFPVolumeInfo? {
        return openVolumes[volumeID]
    }

    // MARK: - Directory Operations

    /// Enumerate directory contents
    func enumerate(volumeID: UInt16,
                   directoryID: UInt32,
                   startIndex: UInt16 = 1) async throws -> [AFPFileInfo] {
        // Use 32-bit bitmaps for AFP 2.x
        let fileBitmap: FileBitmap = [
            .attributes, .parentDirID, .nodeID,
            .creationDate, .modificationDate,
            .dataForkLength, .resourceForkLength,
            .longName
        ]

        let dirBitmap: FileBitmap = [
            .attributes, .parentDirID, .nodeID,
            .creationDate, .modificationDate,
            .offspringCount,
            .longName
        ]

        let cmd = AFPCommandBuilder.enumerate(
            volumeID: volumeID,
            directoryID: directoryID,
            fileBitmap: fileBitmap,
            directoryBitmap: dirBitmap,
            reqCount: 100,
            startIndex: startIndex,
            path: ""
        )

        let response = try await dsi.sendAFPCommand(cmd)
        return try parseEnumerateResponse(response, fileBitmap: fileBitmap, dirBitmap: dirBitmap)
    }

    /// Get file or directory parameters
    func getFileDirParams(volumeID: UInt16,
                           directoryID: UInt32,
                           path: String) async throws -> AFPFileInfo {
        let bitmap: FileBitmap = [
            .attributes, .parentDirID, .nodeID,
            .creationDate, .modificationDate,
            .dataForkLength, .resourceForkLength, .finderInfo,
            .longName
        ]

        let cmd = AFPCommandBuilder.getFileDirParams(
            volumeID: volumeID,
            directoryID: directoryID,
            fileBitmap: bitmap,
            directoryBitmap: bitmap,
            path: path
        )

        let response = try await dsi.sendAFPCommand(cmd)
        return try parseFileDirParams(response, fileBitmap: bitmap, dirBitmap: bitmap)
    }

    /// Create a directory
    func createDirectory(volumeID: UInt16,
                          directoryID: UInt32,
                          name: String) async throws -> UInt32 {
        let cmd = AFPCommandBuilder.createDirectory(
            volumeID: volumeID,
            directoryID: directoryID,
            name: name
        )

        let response = try await dsi.sendAFPCommand(cmd)

        // Response is just the new directory ID
        guard response.count >= 4 else {
            throw AFPError.protocolError("Invalid CreateDir response")
        }
        return response.readUInt32(at: 0)
    }

    // MARK: - File Operations

    /// Create a new file
    func createFile(volumeID: UInt16,
                    directoryID: UInt32,
                    name: String) async throws {
        let cmd = AFPCommandBuilder.createFile(
            volumeID: volumeID,
            directoryID: directoryID,
            name: name,
            softCreate: true
        )

        _ = try await dsi.sendAFPCommand(cmd)
        logger.debug("Created file '\(name)'")
    }

    /// Delete a file or empty directory
    func delete(volumeID: UInt16,
                directoryID: UInt32,
                path: String) async throws {
        let cmd = AFPCommandBuilder.delete(
            volumeID: volumeID,
            directoryID: directoryID,
            path: path
        )

        _ = try await dsi.sendAFPCommand(cmd)
        logger.debug("Deleted '\(path)'")
    }

    /// Rename a file or directory
    func rename(volumeID: UInt16,
                directoryID: UInt32,
                oldPath: String,
                newName: String) async throws {
        let cmd = AFPCommandBuilder.rename(
            volumeID: volumeID,
            directoryID: directoryID,
            oldPath: oldPath,
            newName: newName
        )

        _ = try await dsi.sendAFPCommand(cmd)
        logger.debug("Renamed '\(oldPath)' to '\(newName)'")
    }

    // MARK: - Fork Operations

    /// Open a fork for reading/writing
    func openFork(volumeID: UInt16,
                   directoryID: UInt32,
                   path: String,
                   resourceFork: Bool = false,
                   accessMode: ForkAccessMode = .readOnly) async throws -> UInt16 {
        let cmd = AFPCommandBuilder.openFork(
            volumeID: volumeID,
            directoryID: directoryID,
            path: path,
            resourceFork: resourceFork,
            accessMode: accessMode
        )

        let response = try await dsi.sendAFPCommand(cmd)
        let result = try AFPCommandBuilder.parseOpenFork(data: response)

        openForks[result.forkRefNum] = OpenForkInfo(
            volumeID: volumeID,
            directoryID: directoryID,
            name: path,
            isResourceFork: resourceFork,
            accessMode: accessMode
        )

        logger.debug("Opened \(resourceFork ? "resource" : "data") fork of '\(path)' (ref: \(result.forkRefNum))")
        return result.forkRefNum
    }

    /// Close an open fork
    func closeFork(_ forkRefNum: UInt16) async throws {
        let cmd = AFPCommandBuilder.closeFork(forkRefNum: forkRefNum)
        _ = try await dsi.sendAFPCommand(cmd)

        openForks.removeValue(forKey: forkRefNum)
        logger.debug("Closed fork \(forkRefNum)")
    }

    /// Read data from an open fork
    func read(forkRefNum: UInt16, offset: Int32, length: Int32) async throws -> Data {
        guard length > 0 else { return Data() }

        let cmd = AFPCommandBuilder.read(
            forkRefNum: forkRefNum,
            offset: offset,
            length: length
        )

        let response = try await dsi.sendAFPCommand(cmd)
        return response
    }

    /// Write data to an open fork
    func write(forkRefNum: UInt16, offset: Int32, data: Data) async throws -> Int32 {
        guard !data.isEmpty else { return offset }

        let cmd = AFPCommandBuilder.write(
            forkRefNum: forkRefNum,
            offset: offset,
            length: Int32(data.count)
        )

        // Use DSI write command which sends command + data
        let response = try await dsi.sendAFPWrite(cmd, writeData: data)

        // Response contains the last written offset
        guard response.count >= 4 else {
            return offset + Int32(data.count)
        }
        return Int32(bitPattern: response.readUInt32(at: 0))
    }

    /// Flush fork to disk
    func flushFork(_ forkRefNum: UInt16) async throws {
        let cmd = AFPCommandBuilder.flushFork(forkRefNum: forkRefNum)
        _ = try await dsi.sendAFPCommand(cmd)
    }

    // MARK: - Response Parsing

    private func parseEnumerateResponse(_ data: Data,
                                         fileBitmap: FileBitmap,
                                         dirBitmap: FileBitmap) throws -> [AFPFileInfo] {
        var reader = DataReader(data: data)

        let returnedFileBitmap = FileBitmap(rawValue: try reader.readUInt16())
        let returnedDirBitmap = FileBitmap(rawValue: try reader.readUInt16())
        let actualCount = try reader.readUInt16()

        var items: [AFPFileInfo] = []

        for _ in 0..<actualCount {
            // Each entry starts with length byte
            let entryLength = try reader.readUInt8()
            let entryStart = reader.offset

            // First byte of parameters contains isDirectory flag
            let paddingAndFlags = try reader.readUInt8()
            let isDirectory = (paddingAndFlags & 0x80) != 0

            // Re-read from entry start
            try reader.seek(to: entryStart)

            let bitmap = isDirectory ? returnedDirBitmap : returnedFileBitmap
            let info = try parseFileInfo(reader: &reader, bitmap: bitmap, isDirectory: isDirectory)
            items.append(info)

            // Move to next entry (in case we didn't read everything)
            try reader.seek(to: entryStart + Int(entryLength))
        }

        return items
    }

    private func parseFileDirParams(_ data: Data,
                                     fileBitmap: FileBitmap,
                                     dirBitmap: FileBitmap) throws -> AFPFileInfo {
        var reader = DataReader(data: data)

        let returnedFileBitmap = FileBitmap(rawValue: try reader.readUInt16())
        let returnedDirBitmap = FileBitmap(rawValue: try reader.readUInt16())

        // Check if directory (high bit of padding byte after bitmaps)
        let byte = try reader.readUInt8()
        let isDirectory = (byte & 0x80) != 0

        // Go back and read properly
        try reader.seek(to: 4)  // After bitmaps

        let bitmap = isDirectory ? returnedDirBitmap : returnedFileBitmap
        return try parseFileInfo(reader: &reader, bitmap: bitmap, isDirectory: isDirectory)
    }

    private func parseFileInfo(reader: inout DataReader,
                                bitmap: FileBitmap,
                                isDirectory: Bool) throws -> AFPFileInfo {
        var info = AFPFileInfo()
        info.isDirectory = isDirectory

        // Skip padding byte
        _ = try reader.readUInt8()

        if bitmap.contains(.attributes) {
            info.attributes = AFPFileInfo.FileAttributes(rawValue: try reader.readUInt16())
        }
        if bitmap.contains(.parentDirID) {
            info.parentDirectoryID = try reader.readUInt32()
        }
        if bitmap.contains(.creationDate) {
            info.creationDate = Date(afpTimestamp: try reader.readUInt32())
        }
        if bitmap.contains(.modificationDate) {
            info.modificationDate = Date(afpTimestamp: try reader.readUInt32())
        }
        if bitmap.contains(.backupDate) {
            info.backupDate = Date(afpTimestamp: try reader.readUInt32())
        }
        if bitmap.contains(.finderInfo) {
            let finderData = try reader.readData(count: 32)
            info.finderInfo = FinderInfo(data: finderData)
        }

        if isDirectory {
            if bitmap.contains(.offspringCount) {
                info.offspringCount = try reader.readUInt16()
            }
        } else {
            if bitmap.contains(.dataForkLength) {
                info.dataForkLength = Int64(try reader.readUInt32())
            }
            if bitmap.contains(.resourceForkLength) {
                info.resourceForkLength = Int64(try reader.readUInt32())
            }
        }

        // Name comes at the end (variable length)
        if bitmap.contains(.longName) || bitmap.contains(.shortName) {
            // Name offset is stored as 2-byte offset from start of fixed part
            // For simplicity, we'll try to read a Pascal string
            // This is a simplification - full implementation needs offset handling
            info.name = try reader.readMacRomanPascalString()
        }

        if bitmap.contains(.nodeID) {
            info.nodeID = try reader.readUInt32()
        }

        return info
    }
}
