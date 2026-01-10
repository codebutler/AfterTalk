// AFPClient.swift
// ClassicShareFS
//
// High-level AFP client for Classic Mac OS (AFP 2.1/2.2)
// Designed for connecting to System 7/8/9 Personal File Sharing

import BinaryParsing
import Foundation
import Utilities
import Logging
import AppleTalkCore

/// AFP client for connecting to vintage Mac file servers
public actor AFPClient {
    private let logger = Logger(label: "com.classicshare.afp")

    private let transport: AFPTransport
    private let transportKind: TransportKind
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

    private enum TransportKind {
        case dsi
        case appleTalk
        case unknown
    }

    // MARK: - Initialization

    public init(host: String, port: UInt16 = 548) {
        self.transport = DSITransport(host: host, port: port)
        self.transportKind = .dsi
    }

    public init(appleTalkInterface: String, serverSLS: AppleTalkAddress, localNode: UInt8 = 1, ioFactory: (@Sendable () throws -> AppleTalkDatagramIO)? = nil) {
        self.transport = AppleTalkTransport(interface: appleTalkInterface, serverSLS: serverSLS, localNode: localNode, ioFactory: ioFactory)
        self.transportKind = .appleTalk
    }

    init(transport: AFPTransport) {
        self.transport = transport
        if transport is AppleTalkTransport {
            self.transportKind = .appleTalk
        } else if transport is DSITransport {
            self.transportKind = .dsi
        } else {
            self.transportKind = .unknown
        }
    }

    // MARK: - Connection

    /// Connect to the AFP server
    public func connect() async throws {
        logger.info("Connecting to AFP server...")

        // Step 1: Establish TCP connection and get server info
        // Note: Some servers (like Mac OS 9) close the connection after GetStatus,
        // so we need to be prepared to reconnect
        try await transport.connect()

        // Step 2: Get server info (server may close connection after this)
        let statusData = try await transport.getServerStatus()
        serverInfo = try AFPServerInfo(data: statusData)

        if let info = serverInfo {
            logger.info("Connected to '\(info.serverName)' (\(info.machineType))")
            logger.debug("Supported versions: \(info.afpVersions)")
            logger.debug("Supported UAMs: \(info.uamList)")

            // Negotiate version (prefer highest supported)
            // Note: Classic servers use "AFPVersion X.X" format, modern use "AFPX.X"
            if info.afpVersions.contains("AFP2.2") || info.afpVersions.contains("AFPVersion 2.2") {
                negotiatedVersion = .afp22
            } else if info.afpVersions.contains("AFP2.1") || info.afpVersions.contains("AFPVersion 2.1") {
                negotiatedVersion = .afp21
            } else if info.afpVersions.contains("AFP2.0") || info.afpVersions.contains("AFPVersion 2.0") {
                negotiatedVersion = .afp20
            } else {
                throw AFPError.unsupportedVersion("Server versions \(info.afpVersions) not supported (need AFP 2.0+)")
            }
            logger.info("Negotiated version \(negotiatedVersion.rawValue)")
        }

        // Step 3: Reconnect and open the DSI session
        // Classic Mac OS servers close the connection after GetStatus
        await transport.disconnect()
        try await transport.connect()
        try await transport.openSession()
    }

    /// Disconnect from the server
    public func disconnect() async {
        logger.info("Disconnecting from AFP server...")

        // Clear local state immediately - don't try to send close commands
        // as the connection may be in a bad state
        openForks.removeAll()
        openVolumes.removeAll()
        isLoggedIn = false

        // DSI disconnect will send close session packet (fire-and-forget)
        await transport.disconnect()
    }

    // MARK: - Server Info

    /// Get server information
    public var serverName: String {
        return serverInfo?.serverName ?? "Unknown"
    }

    public var machineType: String {
        return serverInfo?.machineType ?? "Unknown"
    }

    public var supportedUAMs: [String] {
        return serverInfo?.uamList ?? []
    }

    // MARK: - Authentication

    /// Check if server supports a UAM (case-insensitive, whitespace-tolerant)
    private func supportsUAM(_ uamName: String) -> Bool {
        let uams = serverInfo?.uamList ?? []
        let normalizedName = uamName.lowercased().trimmingCharacters(in: .whitespaces)
        return uams.contains { uam in
            uam.lowercased().trimmingCharacters(in: .whitespaces) == normalizedName
        }
    }

    /// Get the actual UAM name from server that matches (for sending in login command)
    private func getMatchingUAM(_ uamName: String) -> String? {
        let uams = serverInfo?.uamList ?? []
        let normalizedName = uamName.lowercased().trimmingCharacters(in: .whitespaces)
        return uams.first { uam in
            uam.lowercased().trimmingCharacters(in: .whitespaces) == normalizedName
        }
    }

    /// Login as guest (No User Authent)
    public func loginGuest() async throws {
        let uams = serverInfo?.uamList ?? []

        guard supportsUAM("No User Authent") else {
            throw AFPError.unsupportedUAM("Guest login not supported. Server UAMs: \(uams)")
        }

        let loginCmd = AFPCommandBuilder.loginGuest(afpVersion: negotiatedVersion.rawValue)
        _ = try await transport.sendAFPCommand(loginCmd)

        isLoggedIn = true
        logger.info("Logged in as guest")
    }

    /// Login with username and password
    /// Tries all supported authentication methods until one succeeds
    public func login(username: String, password: String) async throws {
        // Determine best available UAM (use actual name from server for exact match)
        let uams = serverInfo?.uamList ?? []

        // Build list of available methods to try (in order of preference)
        // For AppleTalk: prioritize 2-Way Randnum since it's confirmed working from packet captures
        // For DSI: prioritize Cleartext since modern servers handle it fine
        var methods: [(name: String, uam: String, login: () async throws -> Void)] = []

        if transportKind == .appleTalk {
            // AppleTalk: 2-Way Randnum first (confirmed working via EtherTalk capture)
            if let uamName = getMatchingUAM("2-Way Randnum exchange") {
                methods.append((
                    name: "2-Way Randnum exchange",
                    uam: uamName,
                    login: { [self] in try await loginTwoWayRandNum(username: username, password: password, uamName: uamName) }
                ))
            }
            if let uamName = getMatchingUAM("Randnum Exchange") {
                methods.append((
                    name: "Randnum Exchange",
                    uam: uamName,
                    login: { [self] in try await loginRandNum(username: username, password: password, uamName: uamName) }
                ))
            }
            if let uamName = getMatchingUAM("Cleartxt Passwrd") {
                methods.append((
                    name: "Cleartxt Passwrd",
                    uam: uamName,
                    login: { [self] in try await loginCleartext(username: username, password: password, uamName: uamName) }
                ))
            }
        } else {
            // DSI/TCP: Cleartext first (works fine over encrypted/local connections)
            if let uamName = getMatchingUAM("Cleartxt Passwrd") {
                methods.append((
                    name: "Cleartxt Passwrd",
                    uam: uamName,
                    login: { [self] in try await loginCleartext(username: username, password: password, uamName: uamName) }
                ))
            }
            if let uamName = getMatchingUAM("Randnum Exchange") {
                methods.append((
                    name: "Randnum Exchange",
                    uam: uamName,
                    login: { [self] in try await loginRandNum(username: username, password: password, uamName: uamName) }
                ))
            }
            if let uamName = getMatchingUAM("2-Way Randnum exchange") {
                methods.append((
                    name: "2-Way Randnum exchange",
                    uam: uamName,
                    login: { [self] in try await loginTwoWayRandNum(username: username, password: password, uamName: uamName) }
                ))
            }
        }

        guard !methods.isEmpty else {
            throw AFPError.unsupportedUAM("No supported authentication method. Server UAMs: \(uams)")
        }

        // Try each method until one succeeds
        var lastError: Error?
        for method in methods {
            logger.debug("Trying \(method.name) authentication...")
            do {
                try await method.login()
                logger.info("\(method.name) authentication succeeded")
                return
            } catch {
                logger.debug("\(method.name) failed: \(error)")
                lastError = error

                // Some errors should not be retried (access denied, bad password, etc.)
                if let afpError = error as? AFPError {
                    if case .afpError(let code, _) = afpError {
                        switch AFPResultCode(rawValue: code) {
                        case .accessDenied, .userNotAuth:
                            // These indicate wrong credentials, don't try other methods
                            throw error
                        default:
                            break
                        }
                    }
                }
                // Continue to next method
            }
        }

        // All methods failed
        throw lastError ?? AFPError.unsupportedUAM("All authentication methods failed. Server UAMs: \(uams)")
    }

    /// Login with cleartext password (for very old servers)
    private func loginCleartext(username: String, password: String, uamName: String) async throws {
        logger.debug("Attempting cleartext login for '\(username)' with UAM '\(uamName)'")

        func shouldRetry(_ error: AFPError, allowBadVers: Bool) -> Bool {
            if case .protocolError(let message) = error,
               message.contains("ATP response timeout") {
                return true
            }
            if allowBadVers,
               case .afpError(let code, _) = error,
               code == AFPResultCode.badVersNum.rawValue {
                return true
            }
            return false
        }

        let allowBadVersRetry = (transportKind != .dsi)
        let versionString = negotiatedVersion.rawValue
        // FPLogin format: CommandCode + AFPVersion + UAM + Username + Password
        // Real AppleTalk (captured from Mac OS 9) has NO padding byte after command.
        // Try "no flags" first for AppleTalk since that's the correct format.
        let variants: [(String, () -> Data)] = (transportKind == .appleTalk)
            ? [
                ("no flags", { AFPCommandBuilder.loginCleartext(
                    afpVersion: versionString,
                    uamName: uamName,
                    username: username,
                    password: password
                ) }),
                ("flags byte", { AFPCommandBuilder.loginCleartext(
                    afpVersion: versionString,
                    uamName: uamName,
                    username: username,
                    password: password,
                    padAfterCommand: true
                ) }),
                ("id field", { AFPCommandBuilder.loginCleartext(
                    afpVersion: versionString,
                    uamName: uamName,
                    username: username,
                    password: password,
                    includeID: true
                ) })
            ]
            : [
                ("no flags", { AFPCommandBuilder.loginCleartext(
                    afpVersion: versionString,
                    uamName: uamName,
                    username: username,
                    password: password
                ) }),
                ("flags byte", { AFPCommandBuilder.loginCleartext(
                    afpVersion: versionString,
                    uamName: uamName,
                    username: username,
                    password: password,
                    padAfterCommand: true
                ) }),
                ("id field", { AFPCommandBuilder.loginCleartext(
                    afpVersion: versionString,
                    uamName: uamName,
                    username: username,
                    password: password,
                    includeID: true
                ) })
            ]

        var lastError: AFPError?
        for (label, build) in variants {
            let cmd = build()
            logger.trace("Login command (\(label)) (\(cmd.count) bytes): \(cmd.hexDump)")
            do {
                _ = try await transport.sendAFPCommand(cmd)
                lastError = nil
                break
            } catch let error as AFPError {
                lastError = error
                if shouldRetry(error, allowBadVers: allowBadVersRetry) {
                    if case .afpError(let code, _) = error,
                       code == AFPResultCode.badVersNum.rawValue {
                        logger.debug("Login rejected (BadVersNum), trying next format")
                    } else {
                        logger.debug("Login timeout, trying next format")
                    }
                    continue
                }
                throw error
            }
        }
        if let lastError {
            throw lastError
        }

        isLoggedIn = true
        logger.info("Logged in as '\(username)' (cleartext)")
    }

    /// Login with Randnum Exchange (more secure)
    private func loginRandNum(username: String, password: String, uamName: String) async throws {
        logger.debug("Attempting Randnum Exchange login for '\(username)' with UAM '\(uamName)'")

        // Stage 1: Send username, get challenge
        let stage1Cmd = AFPCommandBuilder.loginRandNumStage1(
            afpVersion: negotiatedVersion.rawValue,
            uamName: uamName,
            username: username
        )

        let challengeData: Data
        do {
            // Some servers return success with challenge in payload
            challengeData = try await transport.sendAFPCommand(stage1Cmd)
        } catch let error as AFPError {
            if error.isAuthContinue, let payload = error.responsePayload, payload.count >= 8 {
                // Expected - authContinue with challenge in payload
                challengeData = payload
            } else {
                throw error
            }
        }

        // The authContinue response format is: ID (2 bytes) + Random challenge (8 bytes)
        // Total: 10 bytes minimum
        guard challengeData.count >= 10 else {
            throw AFPError.protocolError("Invalid Randnum challenge (got \(challengeData.count) bytes, need 10)")
        }

        // Skip the 2-byte ID and extract the 8-byte challenge
        let challenge = Data(challengeData[2..<10])
        logger.debug("Got Randnum challenge: \(challenge.map { String(format: "%02x", $0) }.joined())")

        // Stage 2: Encrypt challenge with password and send back
        let encryptedResponse = try RandNumAuth.encryptChallenge(
            challenge: challenge,
            password: password
        )

        let stage2Cmd = AFPCommandBuilder.loginRandNumStage2(encryptedChallenge: encryptedResponse)
        _ = try await transport.sendAFPCommand(stage2Cmd)

        isLoggedIn = true
        logger.info("Logged in as '\(username)' (Randnum Exchange)")
    }

    /// Login with 2-Way Randnum Exchange (mutual authentication)
    private func loginTwoWayRandNum(username: String, password: String, uamName: String) async throws {
        logger.debug("Attempting 2-Way Randnum Exchange login for '\(username)' with UAM '\(uamName)'")

        // Create session with our random challenge
        let session = RandNumAuth.TwoWaySession()

        // Stage 1: Send username, get server's challenge
        let stage1Cmd = AFPCommandBuilder.loginTwoWayRandNumStage1(
            afpVersion: negotiatedVersion.rawValue,
            uamName: uamName,
            username: username
        )

        let challengeData: Data
        do {
            challengeData = try await transport.sendAFPCommand(stage1Cmd)
        } catch let error as AFPError {
            if error.isAuthContinue, let payload = error.responsePayload, payload.count >= 8 {
                challengeData = payload
            } else {
                throw error
            }
        }

        // Response format: ID (2 bytes) + Server challenge (8 bytes)
        guard challengeData.count >= 10 else {
            throw AFPError.protocolError("Invalid 2-Way Randnum challenge (got \(challengeData.count) bytes, need 10)")
        }

        let contID = UInt16(challengeData[0]) << 8 | UInt16(challengeData[1])
        let serverChallenge = Data(challengeData[2..<10])
        logger.debug("Got 2-Way server challenge: \(serverChallenge.map { String(format: "%02x", $0) }.joined())")

        // Stage 2: Encrypt server's challenge + send our challenge
        // 2-Way Randnum uses shifted key (each byte << 1) per AFP 2.1 spec
        let encryptedServerChallenge = try RandNumAuth.encryptChallenge(
            challenge: serverChallenge,
            password: password,
            shiftKey: true
        )

        let stage2Cmd = AFPCommandBuilder.loginTwoWayRandNumStage2(
            encryptedServerChallenge: encryptedServerChallenge,
            clientChallenge: session.clientChallenge,
            contID: contID
        )

        let serverResponse: Data
        do {
            serverResponse = try await transport.sendAFPCommand(stage2Cmd)
        } catch let error as AFPError {
            // Check if this is a success with response payload
            if error.isAuthContinue, let payload = error.responsePayload {
                serverResponse = payload
            } else {
                throw error
            }
        }

        // Verify server's response (server should have encrypted our challenge)
        guard serverResponse.count >= 8 else {
            throw AFPError.protocolError("Invalid 2-Way Randnum server response (got \(serverResponse.count) bytes, need 8)")
        }

        let encryptedClientChallenge = Data(serverResponse.prefix(8))
        let verified = try RandNumAuth.verifyTwoWayResponse(
            serverResponse: encryptedClientChallenge,
            password: password,
            session: session
        )

        guard verified else {
            throw AFPError.authenticationFailed("Server failed mutual authentication")
        }

        isLoggedIn = true
        logger.info("Logged in as '\(username)' (2-Way Randnum Exchange)")
    }

    // MARK: - Volume Operations

    /// Get list of available volumes
    public func getVolumes() async throws -> [(name: String, hasPassword: Bool)] {
        guard isLoggedIn else {
            throw AFPError.notConnected
        }

        let cmd = AFPCommandBuilder.getServerParams()
        let response = try await transport.sendAFPCommand(cmd)

        let result = try AFPCommandBuilder.parseServerParams(data: response)
        return result.volumes
    }

    /// Open a volume by name
    public func openVolume(name: String, password: String? = nil) async throws -> UInt16 {
        guard isLoggedIn else {
            throw AFPError.notConnected
        }

        logger.info("Opening volume '\(name)'")

        // Use minimal bitmap for better compatibility with older servers
        let bitmap: VolumeBitmap = [.volumeID, .attributes, .name]
        logger.debug("Opening volume '\(name)' with password: \(password != nil)")

        let cmd = AFPCommandBuilder.openVolume(
            name: name,
            bitmap: bitmap,
            password: password
        )
        let response = try await transport.sendAFPCommand(cmd)

        let volumeInfo = try AFPCommandBuilder.parseOpenVolume(
            data: response,
            bitmap: bitmap
        )

        openVolumes[volumeInfo.volumeID] = volumeInfo

        logger.info("Opened volume '\(name)' (ID: \(volumeInfo.volumeID))")
        return volumeInfo.volumeID
    }

    /// Close an open volume
    public func closeVolume(_ volumeID: UInt16) async throws {
        guard openVolumes[volumeID] != nil else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }

        let cmd = AFPCommandBuilder.closeVolume(volumeID: volumeID)
        _ = try await transport.sendAFPCommand(cmd)

        openVolumes.removeValue(forKey: volumeID)
        logger.info("Closed volume \(volumeID)")
    }

    /// Get cached volume information
    public func getVolumeInfo(_ volumeID: UInt16) -> AFPVolumeInfo? {
        return openVolumes[volumeID]
    }

    /// Get fresh volume parameters from server (includes free/total bytes)
    public func getVolumeParams(_ volumeID: UInt16) async throws -> AFPVolumeInfo {
        guard openVolumes[volumeID] != nil else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }

        // Don't request .name - we already have it from openVolume
        // Requesting it with other fields causes offset parsing issues
        let bitmap: VolumeBitmap = [
            .volumeID, .attributes,
            .bytesFree, .bytesTotal, .blockSize,
            .creationDate, .modificationDate
        ]

        let cmd = AFPCommandBuilder.getVolumeParams(volumeID: volumeID, bitmap: bitmap)
        let response = try await transport.sendAFPCommand(cmd)

        return try AFPCommandBuilder.parseOpenVolume(data: response, bitmap: bitmap)
    }

    // MARK: - Directory Operations

    /// Enumerate directory contents (handles pagination automatically)
    public func enumerate(
        volumeID: UInt16,
        directoryID: UInt32,
        startIndex: UInt16 = 1
    ) async throws -> [AFPFileInfo] {
        // Use bitmap with useful fields for AFP 2.x / HFS compatibility
        let fileBitmap: FileBitmap = [
            .attributes,
            .finderInfo,
            .dataForkLength,
            .resourceForkLength,
            .longName,
        ]

        let dirBitmap: FileBitmap = [
            .attributes,
            .finderInfo,
            .offspringCount,
            .longName,
        ]

        let reqCount: UInt16 = 100
        var allItems: [AFPFileInfo] = []
        var currentIndex = startIndex

        // Loop to handle pagination - AFP may return fewer items than reqCount
        // due to MaxReplySize limits, so continue as long as we get ANY items
        while true {
            let cmd = AFPCommandBuilder.enumerate(
                volumeID: volumeID,
                directoryID: directoryID,
                fileBitmap: fileBitmap,
                directoryBitmap: dirBitmap,
                reqCount: reqCount,
                startIndex: currentIndex,
                path: ""
            )

            do {
                let response = try await transport.sendAFPCommand(cmd)
                let items = try parseEnumerateResponse(response, fileBitmap: fileBitmap, dirBitmap: dirBitmap)

                // No more items - we're done
                if items.isEmpty {
                    break
                }

                allItems.append(contentsOf: items)

                // Move to next batch
                currentIndex += UInt16(items.count)
            } catch let error as AFPError {
                // objectNotFound means we've enumerated past the end - that's OK
                if case .afpError(let code, _) = error,
                   code == AFPResultCode.objectNotFound.rawValue {
                    break
                }
                throw error
            }
        }

        return allItems
    }

    /// Get file or directory parameters
    public func getFileDirParams(
        volumeID: UInt16,
        directoryID: UInt32,
        path: String
    ) async throws -> AFPFileInfo {
        // Use bitmap with useful fields for AFP 2.x / HFS compatibility
        let fileBitmap: FileBitmap = [
            .attributes,
            .finderInfo,
            .longName,
            .nodeID,
            .dataForkLength,
            .resourceForkLength,
        ]
        let dirBitmap: FileBitmap = [
            .attributes,
            .finderInfo,
            .longName,
            .nodeID,
            .offspringCount,
        ]

        let cmd = AFPCommandBuilder.getFileDirParams(
            volumeID: volumeID,
            directoryID: directoryID,
            fileBitmap: fileBitmap,
            directoryBitmap: dirBitmap,
            path: path
        )

        let response = try await transport.sendAFPCommand(cmd)
        return try parseFileDirParams(response, fileBitmap: fileBitmap, dirBitmap: dirBitmap)
    }

    /// Set file or directory parameters (e.g., FinderInfo)
    public func setFileDirParams(
        volumeID: UInt16,
        directoryID: UInt32,
        path: String,
        finderInfo: FinderInfo
    ) async throws {
        let cmd = AFPCommandBuilder.setFileDirParams(
            volumeID: volumeID,
            directoryID: directoryID,
            path: path,
            bitmap: [.finderInfo],
            finderInfo: finderInfo.data
        )

        _ = try await transport.sendAFPCommand(cmd)
        logger.debug("Set FinderInfo for '\(path)'")
    }

    /// Create a directory
    public func createDirectory(
        volumeID: UInt16,
        directoryID: UInt32,
        name: String
    ) async throws -> UInt32 {
        let cmd = AFPCommandBuilder.createDirectory(
            volumeID: volumeID,
            directoryID: directoryID,
            name: name
        )

        let response = try await transport.sendAFPCommand(cmd)

        // Response is just the new directory ID
        guard response.count >= 4 else {
            throw AFPError.protocolError("Invalid CreateDir response")
        }
        return response.readUInt32(at: 0)
    }

    // MARK: - File Operations

    /// Create a new file
    public func createFile(
        volumeID: UInt16,
        directoryID: UInt32,
        name: String
    ) async throws {
        let cmd = AFPCommandBuilder.createFile(
            volumeID: volumeID,
            directoryID: directoryID,
            name: name,
            softCreate: true
        )

        _ = try await transport.sendAFPCommand(cmd)
        logger.debug("Created file '\(name)'")
    }

    /// Delete a file or empty directory
    public func delete(
        volumeID: UInt16,
        directoryID: UInt32,
        path: String
    ) async throws {
        let cmd = AFPCommandBuilder.delete(
            volumeID: volumeID,
            directoryID: directoryID,
            path: path
        )

        _ = try await transport.sendAFPCommand(cmd)
        logger.debug("Deleted '\(path)'")
    }

    /// Rename a file or directory
    public func rename(
        volumeID: UInt16,
        directoryID: UInt32,
        oldPath: String,
        newName: String
    ) async throws {
        let cmd = AFPCommandBuilder.rename(
            volumeID: volumeID,
            directoryID: directoryID,
            oldPath: oldPath,
            newName: newName
        )

        _ = try await transport.sendAFPCommand(cmd)
        logger.debug("Renamed '\(oldPath)' to '\(newName)'")
    }

    // MARK: - Fork Operations

    /// Open a fork for reading/writing
    public func openFork(
        volumeID: UInt16,
        directoryID: UInt32,
        path: String,
        resourceFork: Bool = false,
        accessMode: ForkAccessMode = .readOnly
    ) async throws -> UInt16 {
        let cmd = AFPCommandBuilder.openFork(
            volumeID: volumeID,
            directoryID: directoryID,
            path: path,
            resourceFork: resourceFork,
            accessMode: accessMode
        )

        let response = try await transport.sendAFPCommand(cmd)
        let result = try AFPCommandBuilder.parseOpenFork(data: response)

        openForks[result.forkRefNum] = OpenForkInfo(
            volumeID: volumeID,
            directoryID: directoryID,
            name: path,
            isResourceFork: resourceFork,
            accessMode: accessMode
        )

        logger.debug(
            "Opened \(resourceFork ? "resource" : "data") fork of '\(path)' (ref: \(result.forkRefNum))"
        )
        return result.forkRefNum
    }

    /// Close an open fork
    public func closeFork(_ forkRefNum: UInt16) async throws {
        let cmd = AFPCommandBuilder.closeFork(forkRefNum: forkRefNum)
        _ = try await transport.sendAFPCommand(cmd)

        openForks.removeValue(forKey: forkRefNum)
        logger.debug("Closed fork \(forkRefNum)")
    }

    /// Read data from an open fork
    public func read(forkRefNum: UInt16, offset: Int32, length: Int32) async throws -> Data {
        guard length > 0 else { return Data() }

        let cmd = AFPCommandBuilder.read(
            forkRefNum: forkRefNum,
            offset: offset,
            length: length
        )

        let response = try await transport.sendAFPCommand(cmd)
        return response
    }

    /// Write data to an open fork
    public func write(forkRefNum: UInt16, offset: Int32, data: Data) async throws -> Int32 {
        guard !data.isEmpty else { return offset }

        let cmd = AFPCommandBuilder.write(
            forkRefNum: forkRefNum,
            offset: offset,
            length: Int32(data.count)
        )

        // Use DSI write command which sends command + data
        let response = try await transport.sendAFPWrite(cmd, writeData: data)

        // Response contains the last written offset
        guard response.count >= 4 else {
            return offset + Int32(data.count)
        }
        return Int32(bitPattern: response.readUInt32(at: 0))
    }

    /// Flush fork to disk
    public func flushFork(_ forkRefNum: UInt16) async throws {
        let cmd = AFPCommandBuilder.flushFork(forkRefNum: forkRefNum)
        _ = try await transport.sendAFPCommand(cmd)
    }

    // MARK: - Response Parsing

    private func parseEnumerateResponse(
        _ data: Data,
        fileBitmap: FileBitmap,
        dirBitmap: FileBitmap
    ) throws -> [AFPFileInfo] {
        return try data.withParserSpan { input in
            let returnedFileBitmap = FileBitmap(rawValue: try UInt16(parsingBigEndian: &input))
            let returnedDirBitmap = FileBitmap(rawValue: try UInt16(parsingBigEndian: &input))
            let actualCount = try UInt16(parsingBigEndian: &input)

            var items: [AFPFileInfo] = []

            for _ in 0..<actualCount {
                // Each entry starts with length byte
                let entryLengthPos = input.startPosition
                let entryLength = try UInt8(parsing: &input)
                let entryStart = input.startPosition

                // First byte of parameters contains isDirectory flag
                let paddingAndFlags = try UInt8(parsing: &input)
                let isDirectory = (paddingAndFlags & 0x80) != 0

                // Create a span for just this entry (excluding the length byte)
                var entrySpan = try input.seeking(toAbsoluteOffset: entryStart)

                let bitmap = isDirectory ? returnedDirBitmap : returnedFileBitmap
                let info = try parseFileInfo(
                    input: &entrySpan,
                    bitmap: bitmap,
                    isDirectory: isDirectory,
                    hasPadByte: false,
                    baseOffset: entryStart
                )
                items.append(info)

                // Move to next entry - entry length INCLUDES the length byte itself
                let nextEntryPos = entryLengthPos + Int(entryLength)
                input = try input.seeking(toAbsoluteOffset: nextEntryPos)
            }

            return items
        }
    }

    private func parseFileDirParams(
        _ data: Data,
        fileBitmap: FileBitmap,
        dirBitmap: FileBitmap
    ) throws -> AFPFileInfo {
        return try data.withParserSpan { input in
            let returnedFileBitmap = FileBitmap(rawValue: try UInt16(parsingBigEndian: &input))
            let returnedDirBitmap = FileBitmap(rawValue: try UInt16(parsingBigEndian: &input))

            // Check if directory (high bit of padding byte after bitmaps)
            let byte = try UInt8(parsing: &input)
            let isDirectory = (byte & 0x80) != 0

            // Go back to after bitmaps
            var paramsSpan = try input.seeking(toAbsoluteOffset: 4)

            let bitmap = isDirectory ? returnedDirBitmap : returnedFileBitmap
            return try parseFileInfo(
                input: &paramsSpan,
                bitmap: bitmap,
                isDirectory: isDirectory,
                hasPadByte: true,
                baseOffset: 4
            )
        }
    }

    private func parseFileInfo(
        input: inout ParserSpan,
        bitmap: FileBitmap,
        isDirectory: Bool,
        hasPadByte: Bool,
        baseOffset: Int
    ) throws -> AFPFileInfo {
        var info = AFPFileInfo()
        info.isDirectory = isDirectory

        // Skip FileDirFlag byte (contains isDirectory flag in high bit)
        _ = try UInt8(parsing: &input)
        // Skip pad byte for word alignment (FPGetFileDirParams has this, FPEnumerate doesn't)
        if hasPadByte {
            _ = try UInt8(parsing: &input)
        }

        // Record position after flags - this is where fixed params start
        // Name offsets are relative to this position
        let fixedParamsStart = input.startPosition

        // AFP parameters are returned in strict bit order (0-15)
        // Fixed-size fields come first, variable-length offsets point to data at end

        // Bit 0: Attributes (UInt16)
        if bitmap.contains(.attributes) {
            info.attributes = AFPFileInfo.FileAttributes(rawValue: try UInt16(parsingBigEndian: &input))
        }

        // Bit 1: Parent DirID (UInt32)
        if bitmap.contains(.parentDirID) {
            info.parentDirectoryID = try UInt32(parsingBigEndian: &input)
        }

        // Bit 2: Create Date (UInt32)
        if bitmap.contains(.creationDate) {
            info.creationDate = try Date(parsingAFPTimestamp: &input)
        }

        // Bit 3: Mod Date (UInt32)
        if bitmap.contains(.modificationDate) {
            info.modificationDate = try Date(parsingAFPTimestamp: &input)
        }

        // Bit 4: Backup Date (UInt32)
        if bitmap.contains(.backupDate) {
            info.backupDate = try Date(parsingAFPTimestamp: &input)
        }

        // Bit 5: Finder Info (32 bytes)
        if bitmap.contains(.finderInfo) {
            let finderData = try Data(parsing: &input, byteCount: 32)
            info.finderInfo = FinderInfo(data: finderData)
        }

        // Bit 6: Long Name - 2-byte offset to variable-length name
        var longNameOffset: UInt16 = 0
        if bitmap.contains(.longName) {
            longNameOffset = try UInt16(parsingBigEndian: &input)
        }

        // Bit 7: Short Name - 2-byte offset to variable-length name
        var shortNameOffset: UInt16 = 0
        if bitmap.contains(.shortName) {
            shortNameOffset = try UInt16(parsingBigEndian: &input)
        }

        // Bit 8: Node ID (UInt32)
        if bitmap.contains(.nodeID) {
            info.nodeID = try UInt32(parsingBigEndian: &input)
        }

        // Bit 9: Data Fork Length (file, UInt32) or Offspring Count (dir, UInt16)
        if isDirectory {
            if bitmap.contains(.offspringCount) {
                info.offspringCount = try UInt16(parsingBigEndian: &input)
            }
        } else {
            if bitmap.contains(.dataForkLength) {
                info.dataForkLength = Int64(try UInt32(parsingBigEndian: &input))
            }
        }

        // Bit 10: Resource Fork Length (file only, UInt32)
        if !isDirectory && bitmap.contains(.resourceForkLength) {
            info.resourceForkLength = Int64(try UInt32(parsingBigEndian: &input))
        }

        // Now read variable-length name data using the offset
        // Offset is from the start of fixed params (after pad byte)
        if longNameOffset > 0 {
            var nameSpan = try input.seeking(toAbsoluteOffset: fixedParamsStart + Int(longNameOffset))
            info.name = try String(parsingMacRomanPascal: &nameSpan)
        } else if shortNameOffset > 0 {
            var nameSpan = try input.seeking(toAbsoluteOffset: fixedParamsStart + Int(shortNameOffset))
            info.name = try String(parsingMacRomanPascal: &nameSpan)
        }

        return info
    }
}
