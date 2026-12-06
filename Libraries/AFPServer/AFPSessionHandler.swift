// AFPSessionHandler.swift
// AFPServer
//
// Handles a single AFP 2.x client session, dispatching commands to handlers.

import BinaryParsing
import Foundation
import AppleTalkCore
import Logging
import AFPProtocol
import Utilities

/// Handles a single AFP session (one connected client)
public actor AFPSessionHandler {
    private let logger = Logger(label: "com.codebutler.aftertalk.session")

    private let session: any AFPServerSession
    private let serverName: String
    private let volumes: [AFPServerVolume]
    private let authConfig: AFPServerAuthConfig

    // Session state
    private var isLoggedIn = false
    private var username: String?
    private var negotiatedVersion: String = "AFPVersion 2.1"
    private var openVolumes: [UInt16: AFPServerVolume] = [:]
    private var openForks: [UInt16: OpenFork] = [:]
    private var nextForkRef: UInt16 = 1
    private let maxOpenForks = 256

    struct OpenFork {
        let volume: AFPServerVolume
        let directoryID: UInt32
        let path: String
        let handle: ForkHandle
        let isResourceFork: Bool
    }

    public init(
        session: any AFPServerSession,
        serverName: String,
        volumes: [AFPServerVolume],
        authConfig: AFPServerAuthConfig = AFPServerAuthConfig()
    ) {
        self.session = session
        self.serverName = serverName
        self.volumes = volumes
        self.authConfig = authConfig
    }

    /// Main session loop
    public func run() async {
        logger.info("Session \(session.sessionID) started from \(session.clientDescription)")

        do {
            while true {
                let command = try await session.receiveCommand()
                let response = await handleCommand(command)
                logger.debug("Response: error=\(response.errorCode) payload=\(response.payload.count) bytes")
                try await session.sendResponse(response)
            }
        } catch {
            logger.info("Session \(session.sessionID) ended: \(error)")
        }

        await cleanup()
    }

    public func close() async {
        await session.close()
        await cleanup()
    }

    private func cleanup() async {
        for (_, fork) in openForks {
            try? await fork.handle.close()
        }
        openForks.removeAll()
        openVolumes.removeAll()
    }

    // MARK: - Command Dispatch

    public func handleCommand(_ command: AFPIncomingCommand) async -> AFPServerResponse {
        let code = command.commandCode

        logger.debug("AFP command 0x\(String(format: "%02X", code)) (\(afpCommandName(code))) payload=\(command.payload.count) bytes")

        // Central authentication gate: only FPLogin, FPLogout, and FPGetSrvrMsg are allowed before login
        if !isLoggedIn && code != 0x12 && code != 0x14 && code != 0x26 {
            return .error(AFPResultCode.userNotAuth.rawValue)
        }

        switch code {
        case 0x12:  // FPLogin
            return await handleLogin(command.payload)
        case 0x14:  // FPLogout
            return await handleLogout()
        case 0x10:  // FPGetSrvrParms
            return await handleGetServerParams()
        case 0x18:  // FPOpenVol
            return await handleOpenVol(command.payload)
        case 0x02:  // FPCloseVol
            return await handleCloseVol(command.payload)
        case 0x09:  // FPEnumerate
            return await handleEnumerate(command.payload)
        case 0x22:  // FPGetFileDirParms
            return await handleGetFileDirParams(command.payload)
        case 0x1A:  // FPOpenFork
            return await handleOpenFork(command.payload)
        case 0x04:  // FPCloseFork
            return await handleCloseFork(command.payload)
        case 0x1B:  // FPRead
            return await handleRead(command.payload)
        case 0x21:  // FPWrite
            return await handleWrite(command.payload, writeData: command.writeData)
        case 0x07:  // FPCreateFile
            return await handleCreateFile(command.payload)
        case 0x06:  // FPCreateDir
            return await handleCreateDir(command.payload)
        case 0x08:  // FPDelete
            return await handleDelete(command.payload)
        case 0x1C:  // FPRename
            return await handleRename(command.payload)
        case 0x11:  // FPGetVolParms
            return await handleGetVolParams(command.payload)
        case 0x0A:  // FPFlush
            return await handleFlush(command.payload)
        case 0x0B:  // FPFlushFork
            return await handleFlushFork(command.payload)
        case 0x0E:  // FPGetForkParms
            return await handleGetForkParms(command.payload)
        case 0x25:  // FPGetUserInfo
            return await handleGetUserInfo(command.payload)
        case 0x23:  // FPSetFileDirParms
            return await handleSetFileDirParms(command.payload)
        case 0x26:  // FPGetSrvrMsg
            return await handleGetServerMessage(command.payload)
        case 0x1F:  // FPSetForkParms
            return await handleSetForkParms(command.payload)
        default:
            logger.warning("Unsupported AFP command: 0x\(String(format: "%02X", code))")
            return .error(AFPResultCode.callNotSupported.rawValue)
        }
    }

    // MARK: - Session Commands

    private func handleLogin(_ payload: Data) async -> AFPServerResponse {
        // FPLogin format:
        // [0]: CommandCode (0x12)
        // [1+]: AFP version (Pascal string)
        // [n+]: UAM name (Pascal string)
        // [m+]: UAM-specific user auth info (for Cleartxt Passwrd: Pascal username + even pad + 8-byte null-padded password)
        guard payload.count >= 3 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        do {
            let parsed: (version: String, uam: String, authInfo: Data) = try payload.withParserSpan { input in
                _ = try UInt8(parsing: &input)
                let version = try String(parsingMacRomanPascal: &input)
                let uam = try String(parsingMacRomanPascal: &input)
                let remainingCount = input.count
                let authBytes = remainingCount > 0 ? Data(try Array<UInt8>(parsing: &input, byteCount: remainingCount)) : Data()
                return (version, uam, authBytes)
            }

            let supportedVersions = ["AFPVersion 2.0", "AFPVersion 2.1", "AFP2.0", "AFP2.1"]
            guard supportedVersions.contains(parsed.version) else {
                logger.warning("Unsupported AFP version: \(parsed.version)")
                return .error(AFPResultCode.badVersNum.rawValue)
            }

            if parsed.uam == "No User Authent" {
                guard authConfig.allowGuest else {
                    return .error(AFPResultCode.badUAM.rawValue)
                }
                isLoggedIn = true
                username = "guest"
                negotiatedVersion = parsed.version
                logger.info("Guest login successful")
                return .success()
            } else if parsed.uam == "Cleartxt Passwrd" && !authConfig.users.isEmpty {
                // Inside AppleTalk Ch. 13: UserAuthInfo = Pascal username + pad byte if username Pascal string ends on odd offset
                // relative to start of FPLogin command + 8-byte null-padded password.
                let prefixLen = payload.count - parsed.authInfo.count
                guard !parsed.authInfo.isEmpty else {
                    return .error(AFPResultCode.userNotAuth.rawValue)
                }
                let userLen = Int(parsed.authInfo[0])
                guard parsed.authInfo.count >= 1 + userLen else {
                    return .error(AFPResultCode.paramErr.rawValue)
                }
                let userBytes = parsed.authInfo.subdata(in: 1..<(1 + userLen))
                let user = MacRomanCodec.decode(userBytes) ?? ""
                var pwOffset = 1 + userLen
                // Pad to even boundary from start of command
                if (prefixLen + pwOffset) % 2 != 0 {
                    pwOffset += 1
                }
                guard parsed.authInfo.count >= pwOffset + 8 else {
                    return .error(AFPResultCode.paramErr.rawValue)
                }
                let pwRaw = parsed.authInfo.subdata(in: pwOffset..<(pwOffset + 8))
                let trimmedPwBytes = pwRaw.prefix { $0 != 0 }
                let password = MacRomanCodec.decode(Data(trimmedPwBytes)) ?? ""

                guard authConfig.verify(username: user, password: password) else {
                    return .error(AFPResultCode.userNotAuth.rawValue)
                }
                isLoggedIn = true
                username = user
                negotiatedVersion = parsed.version
                logger.info("Authenticated login successful for user '\(user)'")
                return .success()
            } else {
                logger.warning("Unsupported UAM: \(parsed.uam)")
                return .error(AFPResultCode.badUAM.rawValue)
            }
        } catch {
            return .error(AFPResultCode.paramErr.rawValue)
        }
    }

    private func handleLogout() async -> AFPServerResponse {
        logger.info("Logout")
        isLoggedIn = false
        username = nil
        await cleanup()
        return .success()
    }

    private func handleGetServerParams() async -> AFPServerResponse {
        var response = Data()

        let afpEpoch: TimeInterval = 946_684_800
        let timestamp = UInt32(bitPattern: Int32(Date().timeIntervalSince1970 - afpEpoch))
        response.append(contentsOf: timestamp.bigEndianBytes)

        response.append(UInt8(min(volumes.count, 255)))

        for volume in volumes.prefix(255) {
            let flags: UInt8 = 0x00
            response.append(flags)

            let nameBytes = MacRomanCodec.encodeWithReplacement(volume.name)
            response.append(UInt8(min(nameBytes.count, 27)))
            response.append(nameBytes.prefix(27))
        }

        return .success(response)
    }

    // MARK: - Volume Commands

    private func handleOpenVol(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 5 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        do {
            let (bitmap, volumeName) = try payload.withParserSpan { input in
                _ = try UInt8(parsing: &input)
                _ = try UInt8(parsing: &input)
                let bmp = try UInt16(parsingBigEndian: &input)
                let name = try String(parsingMacRomanPascal: &input)
                return (bmp, name)
            }

            guard let volume = volumes.first(where: { $0.name == volumeName }) else {
                return .error(AFPResultCode.objectNotFound.rawValue)
            }

            openVolumes[volume.volumeID] = volume
            return await buildVolumeParamsResponse(volume: volume, bitmap: bitmap)
        } catch {
            return .error(AFPResultCode.paramErr.rawValue)
        }
    }

    private func handleCloseVol(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 4 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let volumeID = UInt16(payload[2]) << 8 | UInt16(payload[3])
        openVolumes.removeValue(forKey: volumeID)
        return .success()
    }

    private func handleGetVolParams(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 6 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let volumeID = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let bitmap = UInt16(payload[4]) << 8 | UInt16(payload[5])

        guard let volume = openVolumes[volumeID] else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        return await buildVolumeParamsResponse(volume: volume, bitmap: bitmap)
    }

    private func buildVolumeParamsResponse(volume: AFPServerVolume, bitmap: UInt16) async -> AFPServerResponse {
        var response = Data()

        // Return the bitmap (2 bytes)
        response.append(contentsOf: bitmap.bigEndianBytes)
        let paramsStart = response.count  // 2

        let info = await volume.getVolumeInfo()

        if bitmap & 0x0001 != 0 {  // Attributes
            response.append(contentsOf: info.attributes.bigEndianBytes)
        }
        if bitmap & 0x0002 != 0 {  // Signature (2 = fixed Directory ID / HFS)
            response.append(contentsOf: UInt16(2).bigEndianBytes)
        }
        if bitmap & 0x0004 != 0 {  // Creation date
            response.append(contentsOf: info.creationDate.bigEndianBytes)
        }
        if bitmap & 0x0008 != 0 {  // Modification date
            response.append(contentsOf: info.modificationDate.bigEndianBytes)
        }
        if bitmap & 0x0010 != 0 {  // Backup date
            response.append(contentsOf: UInt32(0x80000000).bigEndianBytes)
        }
        if bitmap & 0x0020 != 0 {  // Volume ID
            response.append(contentsOf: volume.volumeID.bigEndianBytes)
        }
        if bitmap & 0x0040 != 0 {  // Bytes free
            response.append(contentsOf: UInt32(min(info.freeBytes, UInt64(UInt32.max))).bigEndianBytes)
        }
        if bitmap & 0x0080 != 0 {  // Bytes total
            response.append(contentsOf: UInt32(min(info.totalBytes, UInt64(UInt32.max))).bigEndianBytes)
        }

        // Reserve placeholder for Volume Name Offset (patched AFTER fixed fields like BlockSize!)
        var nameOffsetPos: Int? = nil
        if bitmap & 0x0100 != 0 {
            nameOffsetPos = response.count
            response.append(contentsOf: UInt16(0).bigEndianBytes)
        }
        if bitmap & 0x0800 != 0 {  // Block size
            response.append(contentsOf: info.blockSize.bigEndianBytes)
        }

        // Patch name offset relative to start of volume parameters (after 2-byte bitmap) and append name
        if let offsetPos = nameOffsetPos {
            let relativeOffset = UInt16(response.count - paramsStart)
            response[offsetPos] = UInt8((relativeOffset >> 8) & 0xFF)
            response[offsetPos + 1] = UInt8(relativeOffset & 0xFF)

            let nameBytes = MacRomanCodec.encodeWithReplacement(volume.name)
            response.append(UInt8(min(nameBytes.count, 27)))
            response.append(nameBytes.prefix(27))
        }

        return .success(response)
    }

    // MARK: - Directory Commands

    private func handleEnumerate(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 19 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let parsed: (volumeID: UInt16, directoryID: UInt32, fileBitmap: UInt16, dirBitmap: UInt16, reqCount: UInt16, startIndex: UInt16, maxReplySize: UInt16, path: String)
        do {
            parsed = try payload.withParserSpan { input in
                _ = try UInt8(parsing: &input)  // Command
                _ = try UInt8(parsing: &input)  // Pad
                let volumeID = try UInt16(parsingBigEndian: &input)
                let directoryID = try UInt32(parsingBigEndian: &input)
                let fileBitmap = try UInt16(parsingBigEndian: &input)
                let dirBitmap = try UInt16(parsingBigEndian: &input)
                let reqCount = try UInt16(parsingBigEndian: &input)
                let startIndex = try UInt16(parsingBigEndian: &input)
                let maxReplySize = try UInt16(parsingBigEndian: &input)
                let path = try parseAFPPathname(&input)
                return (volumeID, directoryID, fileBitmap, dirBitmap, reqCount, startIndex, maxReplySize, path)
            }
        } catch {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        // Reject completely empty bitmaps per AFP 2.x spec
        guard parsed.fileBitmap != 0 || parsed.dirBitmap != 0 else {
            return .error(AFPResultCode.bitmapErr.rawValue)
        }
        guard parsed.reqCount > 0, parsed.startIndex > 0 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        guard let volume = openVolumes[parsed.volumeID] else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        do {
            let allItems = try await volume.enumerate(directoryID: parsed.directoryID, path: parsed.path)

            // Filter by requested bitmaps: omit files if fileBitmap == 0, omit dirs if dirBitmap == 0
            let filteredItems = allItems.filter { item in
                item.isDirectory ? (parsed.dirBitmap != 0) : (parsed.fileBitmap != 0)
            }

            let startIdx = Int(parsed.startIndex) - 1
            if startIdx >= filteredItems.count {
                return .error(AFPResultCode.objectNotFound.rawValue)
            }

            let endIdx = min(startIdx + Int(parsed.reqCount), filteredItems.count)
            let replyBudget = min(Int(parsed.maxReplySize), kATPMaxTransactionPayload)

            var response = Data()
            response.append(contentsOf: parsed.fileBitmap.bigEndianBytes)
            response.append(contentsOf: parsed.dirBitmap.bigEndianBytes)
            let countOffset = response.count
            response.append(contentsOf: UInt16(0).bigEndianBytes)  // ActualCount placeholder

            var actualCount: UInt16 = 0
            for item in filteredItems[startIdx..<endIdx] {
                let entryData = buildFileDirEntry(
                    item: item,
                    fileBitmap: parsed.fileBitmap,
                    dirBitmap: parsed.dirBitmap,
                    includePadByte: false
                )

                let entryWithLengthByte = entryData.count + 1
                let needsPad = (entryWithLengthByte % 2 != 0)
                let entryLen = needsPad ? entryWithLengthByte + 1 : entryWithLengthByte

                // Entry length field in FPEnumerate is a single UInt8 (max 254 even)
                guard entryLen <= 254 else {
                    continue
                }

                // Enforce MaxReplySize and ATP packet budget
                if response.count + entryLen > replyBudget {
                    if actualCount == 0 {
                        return .error(AFPResultCode.paramErr.rawValue)
                    }
                    break
                }

                response.append(UInt8(entryLen))
                response.append(entryData)
                if needsPad {
                    response.append(0)
                }
                actualCount += 1
            }

            if actualCount == 0 {
                return .error(AFPResultCode.objectNotFound.rawValue)
            }

            response[countOffset] = UInt8((actualCount >> 8) & 0xFF)
            response[countOffset + 1] = UInt8(actualCount & 0xFF)

            return .success(response)
        } catch let afpError as AFPVolumeError {
            return .error(afpError.resultCode)
        } catch {
            logger.error("Enumerate FAILED: \(error)")
            return .error(AFPResultCode.miscErr.rawValue)
        }
    }

    private func handleGetFileDirParams(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 13 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let parsed: (volumeID: UInt16, directoryID: UInt32, fileBitmap: UInt16, dirBitmap: UInt16, path: String)
        do {
            parsed = try payload.withParserSpan { input in
                _ = try UInt8(parsing: &input)
                _ = try UInt8(parsing: &input)
                let volumeID = try UInt16(parsingBigEndian: &input)
                let directoryID = try UInt32(parsingBigEndian: &input)
                let fileBitmap = try UInt16(parsingBigEndian: &input)
                let dirBitmap = try UInt16(parsingBigEndian: &input)
                let path = try parseAFPPathname(&input)
                return (volumeID, directoryID, fileBitmap, dirBitmap, path)
            }
        } catch {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        guard let volume = openVolumes[parsed.volumeID] else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        do {
            let item = try await volume.getFileDirParams(directoryID: parsed.directoryID, path: parsed.path)

            var response = Data()
            let actualFileBitmap = item.isDirectory ? UInt16(0) : parsed.fileBitmap
            let actualDirBitmap = item.isDirectory ? parsed.dirBitmap : UInt16(0)

            response.append(contentsOf: actualFileBitmap.bigEndianBytes)
            response.append(contentsOf: actualDirBitmap.bigEndianBytes)

            let entryData = buildFileDirEntry(
                item: item,
                fileBitmap: actualFileBitmap,
                dirBitmap: actualDirBitmap,
                includePadByte: true
            )
            response.append(entryData)

            return .success(response)
        } catch let afpError as AFPVolumeError {
            return .error(afpError.resultCode)
        } catch {
            return .error(AFPResultCode.objectNotFound.rawValue)
        }
    }

    // MARK: - Fork Commands

    private func handleOpenFork(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 13 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        guard openForks.count < maxOpenForks else {
            return .error(AFPResultCode.tooManyFilesOpen.rawValue)
        }

        let flags = payload[1]
        let volumeID = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let directoryID = UInt32(payload[4]) << 24 | UInt32(payload[5]) << 16 |
                          UInt32(payload[6]) << 8 | UInt32(payload[7])
        let bitmap = UInt16(payload[8]) << 8 | UInt16(payload[9])
        let accessMode = UInt16(payload[10]) << 8 | UInt16(payload[11])
        let isResourceFork = (flags & 0x80) != 0

        let path: String
        do {
            path = try Data(payload.suffix(from: 12)).withParserSpan { input in
                try parseAFPPathname(&input)
            }
        } catch {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        guard let volume = openVolumes[volumeID] else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        do {
            let handle = try await volume.openFork(
                directoryID: directoryID,
                path: path,
                resourceFork: isResourceFork,
                accessMode: accessMode
            )

            guard let forkRef = allocateForkRef() else {
                try? await handle.close()
                return .error(AFPResultCode.tooManyFilesOpen.rawValue)
            }

            let fileInfo: ServerFileInfo
            do {
                fileInfo = try await volume.getFileDirParams(directoryID: directoryID, path: path)
            } catch {
                try? await handle.close()
                throw error
            }

            openForks[forkRef] = OpenFork(
                volume: volume,
                directoryID: directoryID,
                path: path,
                handle: handle,
                isResourceFork: isResourceFork
            )

            let forkLength = await handle.getLength()
            var response = Data()
            response.append(contentsOf: bitmap.bigEndianBytes)
            response.append(contentsOf: forkRef.bigEndianBytes)
            appendFileParams(
                to: &response,
                paramsStart: 4,
                fileInfo: fileInfo,
                bitmap: bitmap,
                overrideForkLength: (isResourceFork: isResourceFork, length: forkLength)
            )

            return .success(response)
        } catch let afpError as AFPVolumeError {
            return .error(afpError.resultCode)
        } catch {
            return .error(AFPResultCode.objectNotFound.rawValue)
        }
    }

    private func handleCloseFork(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 4 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let forkRef = UInt16(payload[2]) << 8 | UInt16(payload[3])
        guard let fork = openForks.removeValue(forKey: forkRef) else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        try? await fork.handle.close()
        return .success()
    }

    private func handleFlushFork(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 4 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }
        let forkRef = UInt16(payload[2]) << 8 | UInt16(payload[3])
        guard openForks[forkRef] != nil else {
            return .error(AFPResultCode.paramErr.rawValue)
        }
        return .success()
    }

    private func handleGetForkParms(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 6 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let forkRef = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let bitmap = UInt16(payload[4]) << 8 | UInt16(payload[5])

        guard let fork = openForks[forkRef] else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        // Validate fork-specific length bit
        if (bitmap & 0x0200 != 0 && fork.isResourceFork) ||
           (bitmap & 0x0400 != 0 && !fork.isResourceFork) {
            return .error(AFPResultCode.bitmapErr.rawValue)
        }

        let forkLength = await fork.handle.getLength()
        let fileInfo = (try? await fork.volume.getFileDirParams(directoryID: fork.directoryID, path: fork.path)) ?? ServerFileInfo()

        var response = Data()
        response.append(contentsOf: bitmap.bigEndianBytes)
        appendFileParams(
            to: &response,
            paramsStart: 2,
            fileInfo: fileInfo,
            bitmap: bitmap,
            overrideForkLength: (isResourceFork: fork.isResourceFork, length: forkLength)
        )

        return .success(response)
    }

    private func handleSetForkParms(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 10 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let forkRef = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let bitmap = UInt16(payload[4]) << 8 | UInt16(payload[5])
        let rawForkLength = Int32(bitPattern:
            UInt32(payload[6]) << 24 | UInt32(payload[7]) << 16 |
            UInt32(payload[8]) << 8 | UInt32(payload[9])
        )
        guard rawForkLength >= 0 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        guard let fork = openForks[forkRef] else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let expectedBit: UInt16 = fork.isResourceFork ? 0x0400 : 0x0200
        if bitmap != expectedBit && bitmap != 0x0200 && bitmap != 0x0400 && bitmap != 0x0600 {
            return .error(AFPResultCode.bitmapErr.rawValue)
        }

        do {
            try await fork.handle.setLength(Int64(rawForkLength))
            return .success()
        } catch let error as AFPVolumeError {
            return .error(error.resultCode)
        } catch {
            return .error(AFPResultCode.miscErr.rawValue)
        }
    }

    private func handleRead(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 12 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let forkRef = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let offset = Int64(Int32(bigEndian: payload.subdata(in: 4..<8).withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }))
        let reqCount = Int32(bigEndian: payload.subdata(in: 8..<12).withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        let newLineMask: UInt8 = payload.count >= 14 ? payload[12] : 0
        let newLineChar: UInt8 = payload.count >= 14 ? payload[13] : 0

        guard offset >= 0, reqCount >= 0 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        guard let fork = openForks[forkRef] else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        if reqCount == 0 {
            return .success(Data())
        }

        let maxReadSize = Int32(kATPMaxTransactionPayload)
        let actualCount = min(reqCount, maxReadSize)

        do {
            var data = try await fork.handle.read(offset: offset, length: actualCount)

            if data.isEmpty {
                return .error(AFPResultCode.eofErr.rawValue)
            }

            // Inside AppleTalk Ch. 13: NewLineMask / NewLineChar terminates read inclusively on first match
            if newLineMask != 0 {
                let target = newLineChar & newLineMask
                if let matchIndex = data.firstIndex(where: { ($0 & newLineMask) == target }) {
                    let endIndex = data.index(after: matchIndex)
                    data = Data(data[data.startIndex..<endIndex])
                    return .success(data)
                }
            }

            let forkLength = await fork.handle.getLength()
            let newOffset = offset + Int64(data.count)
            if data.count < Int(actualCount) && newOffset >= forkLength {
                return AFPServerResponse(errorCode: AFPResultCode.eofErr.rawValue, payload: data)
            }

            return .success(data)
        } catch let afpError as AFPVolumeError {
            return .error(afpError.resultCode)
        } catch {
            return .error(AFPResultCode.miscErr.rawValue)
        }
    }

    private func handleWrite(_ payload: Data, writeData: Data?) async -> AFPServerResponse {
        guard payload.count >= 12 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let flag = payload[1]
        let forkRef = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let offset = Int64(Int32(bigEndian: payload.subdata(in: 4..<8).withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }))
        let reqCount = Int32(bigEndian: payload.subdata(in: 8..<12).withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })

        guard reqCount >= 0 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        guard let fork = openForks[forkRef] else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        // Per AFP 2.x spec: StartEndFlag (bit 7) means Offset is relative to END of fork (forkLength + offset)
        let actualOffset: Int64
        if (flag & 0x80) != 0 {
            let currentLen = await fork.handle.getLength()
            actualOffset = currentLen + offset
        } else {
            actualOffset = offset
        }

        guard actualOffset >= 0 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        // Zero-byte write succeeds and returns current offset
        if reqCount == 0 {
            guard let offset32 = Int32(exactly: actualOffset) else {
                return .error(AFPResultCode.paramErr.rawValue)
            }
            return .success(Data(offset32.bigEndianBytes))
        }

        guard let data = writeData, !data.isEmpty else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let sliceToWrite = data.count > Int(reqCount) ? Data(data.prefix(Int(reqCount))) : data
        guard actualOffset + Int64(sliceToWrite.count) <= Int64(Int32.max) else {
            return .error(AFPResultCode.diskFull.rawValue)
        }

        do {
            let written = try await fork.handle.write(offset: actualOffset, data: sliceToWrite)
            guard let written32 = Int32(exactly: written) else {
                return .error(AFPResultCode.diskFull.rawValue)
            }
            return .success(Data(written32.bigEndianBytes))
        } catch let afpError as AFPVolumeError {
            return .error(afpError.resultCode)
        } catch {
            return .error(AFPResultCode.miscErr.rawValue)
        }
    }

    // MARK: - File Management Commands

    private func handleCreateFile(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 9 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let flag = payload[1]
        let hardCreate = (flag & 0x80) != 0
        let volumeID = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let directoryID = UInt32(payload[4]) << 24 | UInt32(payload[5]) << 16 |
                          UInt32(payload[6]) << 8 | UInt32(payload[7])

        let path: String
        do {
            path = try Data(payload.suffix(from: 8)).withParserSpan { input in
                try parseAFPPathname(&input)
            }
        } catch {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        guard let volume = openVolumes[volumeID] else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        do {
            try await volume.createFile(directoryID: directoryID, name: path, hardCreate: hardCreate)
            return .success()
        } catch let afpError as AFPVolumeError {
            return .error(afpError.resultCode)
        } catch {
            return .error(AFPResultCode.miscErr.rawValue)
        }
    }

    private func handleCreateDir(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 9 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let volumeID = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let directoryID = UInt32(payload[4]) << 24 | UInt32(payload[5]) << 16 |
                          UInt32(payload[6]) << 8 | UInt32(payload[7])

        let path: String
        do {
            path = try Data(payload.suffix(from: 8)).withParserSpan { input in
                try parseAFPPathname(&input)
            }
        } catch {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        guard let volume = openVolumes[volumeID] else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        do {
            let newDirID = try await volume.createDirectory(directoryID: directoryID, name: path)
            return .success(Data(newDirID.bigEndianBytes))
        } catch let afpError as AFPVolumeError {
            return .error(afpError.resultCode)
        } catch {
            return .error(AFPResultCode.miscErr.rawValue)
        }
    }

    private func handleDelete(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 9 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let volumeID = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let directoryID = UInt32(payload[4]) << 24 | UInt32(payload[5]) << 16 |
                          UInt32(payload[6]) << 8 | UInt32(payload[7])

        let path: String
        do {
            path = try Data(payload.suffix(from: 8)).withParserSpan { input in
                try parseAFPPathname(&input)
            }
        } catch {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        guard let volume = openVolumes[volumeID] else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        do {
            try await volume.delete(directoryID: directoryID, path: path)
            return .success()
        } catch let afpError as AFPVolumeError {
            return .error(afpError.resultCode)
        } catch {
            return .error(AFPResultCode.miscErr.rawValue)
        }
    }

    private func handleRename(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 9 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let volumeID = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let directoryID = UInt32(payload[4]) << 24 | UInt32(payload[5]) << 16 |
                          UInt32(payload[6]) << 8 | UInt32(payload[7])

        let (oldPath, newName): (String, String)
        do {
            (oldPath, newName) = try Data(payload.suffix(from: 8)).withParserSpan { input in
                let old = try parseAFPPathname(&input)
                let new = try parseAFPPathname(&input)
                return (old, new)
            }
        } catch {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        guard let volume = openVolumes[volumeID] else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        do {
            try await volume.rename(directoryID: directoryID, oldPath: oldPath, newName: newName)
            return .success()
        } catch let afpError as AFPVolumeError {
            return .error(afpError.resultCode)
        } catch {
            return .error(AFPResultCode.miscErr.rawValue)
        }
    }

    // MARK: - Flush, User Info, SetFileDirParms, Server Messages

    private func handleFlush(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 4 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }
        let volumeID = UInt16(payload[2]) << 8 | UInt16(payload[3])
        guard openVolumes[volumeID] != nil else {
            return .error(AFPResultCode.paramErr.rawValue)
        }
        return .success()
    }

    private func handleGetUserInfo(_ payload: Data) async -> AFPServerResponse {
        // Inside AppleTalk Ch. 13 / AFP 2.1:
        // [0]: CommandCode (0x25)
        // [1]: Flags (bit 0 = ThisUser)
        // [2-5]: UserID (ALWAYS 4 bytes — ignored when ThisUser bit is 1!)
        // [6-7]: Bitmap
        guard payload.count >= 8 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let flags = payload[1]
        let bitmap = UInt16(payload[6]) << 8 | UInt16(payload[7])
        let thisUser = (flags & 0x01) != 0
        let requestedUID = UInt32(payload[2]) << 24 | UInt32(payload[3]) << 16 |
                           UInt32(payload[4]) << 8 | UInt32(payload[5])

        if !thisUser && requestedUID != 0xFFFFFFFF {
            return .error(AFPResultCode.itemNotFound.rawValue)
        }

        var response = Data()
        response.append(contentsOf: bitmap.bigEndianBytes)

        if bitmap & 0x0001 != 0 {  // User ID
            let uid: UInt32 = (username == "guest" || username == nil) ? 0xFFFFFFFF : 501
            response.append(contentsOf: uid.bigEndianBytes)
        }
        if bitmap & 0x0002 != 0 {  // Primary Group ID
            let gid: UInt32 = (username == "guest" || username == nil) ? 0xFFFFFFFF : 20
            response.append(contentsOf: gid.bigEndianBytes)
        }

        return .success(response)
    }

    private func handleSetFileDirParms(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 12 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let volumeID = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let directoryID = UInt32(payload[4]) << 24 | UInt32(payload[5]) << 16 |
                          UInt32(payload[6]) << 8 | UInt32(payload[7])

        guard let volume = openVolumes[volumeID] else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        if volume.isReadOnly {
            return .error(AFPResultCode.volLocked.rawValue)
        }

        let path: String
        do {
            path = try Data(payload.suffix(from: 10)).withParserSpan { input in
                try parseAFPPathname(&input)
            }
        } catch {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        // Verify target exists and is contained within volume
        do {
            _ = try await volume.getFileDirParams(directoryID: directoryID, path: path)
            return .success()
        } catch let afpError as AFPVolumeError {
            return .error(afpError.resultCode)
        } catch {
            return .error(AFPResultCode.objectNotFound.rawValue)
        }
    }

    private func handleGetServerMessage(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 6 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let messageType = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let bitmap = UInt16(payload[4]) << 8 | UInt16(payload[5])

        var response = Data()
        response.append(contentsOf: messageType.bigEndianBytes)
        response.append(contentsOf: bitmap.bigEndianBytes)

        if bitmap & 0x0001 != 0 {
            response.append(0)  // Empty Pascal string
        }

        return .success(response)
    }

    // MARK: - Helpers

    /// Parse an AFP 2.x Pathname (1-byte pathType + 1-byte length + MacRoman bytes, preserving '\0' separators)
    private func parseAFPPathname(_ input: inout ParserSpan) throws -> String {
        let pathType = try UInt8(parsing: &input)
        // PathType 1 = short name, 2 = long name (AFP 2.x)
        guard pathType == 1 || pathType == 2 else {
            throw AFPVolumeError.paramErr
        }
        let len = Int(try UInt8(parsing: &input))
        if len == 0 {
            return ""
        }
        let rawBytes = try Array<UInt8>(parsing: &input, byteCount: len)
        // Decode each null-separated component via MacRomanCodec and rejoin with '\0' so volume validates every segment
        var components: [String] = []
        var current: [UInt8] = []
        for byte in rawBytes {
            if byte == 0 {
                components.append(MacRomanCodec.decode(Data(current)) ?? "")
                current.removeAll(keepingCapacity: true)
            } else {
                current.append(byte)
            }
        }
        components.append(MacRomanCodec.decode(Data(current)) ?? "")
        return components.joined(separator: "\0")
    }

    private func allocateForkRef() -> UInt16? {
        for _ in 0..<maxOpenForks {
            let ref = nextForkRef
            nextForkRef &+= 1
            if nextForkRef == 0 { nextForkRef = 1 }
            if openForks[ref] == nil {
                return ref
            }
        }
        return nil
    }

    private func appendFileParams(
        to response: inout Data,
        paramsStart: Int,
        fileInfo: ServerFileInfo,
        bitmap: UInt16,
        overrideForkLength: (isResourceFork: Bool, length: Int64)?
    ) {
        if bitmap & 0x0001 != 0 {  // Attributes
            response.append(contentsOf: fileInfo.attributes.bigEndianBytes)
        }
        if bitmap & 0x0002 != 0 {  // Parent DirID
            response.append(contentsOf: fileInfo.parentDirectoryID.bigEndianBytes)
        }
        if bitmap & 0x0004 != 0 {  // Creation date
            response.append(contentsOf: fileInfo.creationDate.bigEndianBytes)
        }
        if bitmap & 0x0008 != 0 {  // Modification date
            response.append(contentsOf: fileInfo.modificationDate.bigEndianBytes)
        }
        if bitmap & 0x0010 != 0 {  // Backup date
            response.append(contentsOf: UInt32(0x80000000).bigEndianBytes)
        }
        if bitmap & 0x0020 != 0 {  // FinderInfo (32 bytes)
            let fi = fileInfo.finderInfo.count == 32 ? fileInfo.finderInfo : Data(count: 32)
            response.append(fi)
        }

        var longNameOffsetPos: Int? = nil
        var shortNameOffsetPos: Int? = nil
        if bitmap & 0x0040 != 0 {
            longNameOffsetPos = response.count
            response.append(contentsOf: UInt16(0).bigEndianBytes)
        }
        if bitmap & 0x0080 != 0 {
            shortNameOffsetPos = response.count
            response.append(contentsOf: UInt16(0).bigEndianBytes)
        }
        if bitmap & 0x0100 != 0 {  // NodeID
            response.append(contentsOf: fileInfo.nodeID.bigEndianBytes)
        }
        if bitmap & 0x0200 != 0 {  // Data fork length
            let len: Int64
            if let override = overrideForkLength, !override.isResourceFork {
                len = override.length
            } else {
                len = fileInfo.dataForkLength
            }
            response.append(contentsOf: UInt32(clamping: max(0, len)).bigEndianBytes)
        }
        if bitmap & 0x0400 != 0 {  // Resource fork length
            let len: Int64
            if let override = overrideForkLength, override.isResourceFork {
                len = override.length
            } else {
                len = fileInfo.resourceForkLength
            }
            response.append(contentsOf: UInt32(clamping: max(0, len)).bigEndianBytes)
        }

        let nameBytes = MacRomanCodec.encodeWithReplacement(fileInfo.name)
        if let offsetPos = longNameOffsetPos {
            let namePosition = response.count - paramsStart
            response[offsetPos] = UInt8((namePosition >> 8) & 0xFF)
            response[offsetPos + 1] = UInt8(namePosition & 0xFF)
            response.append(UInt8(min(nameBytes.count, 31)))
            response.append(nameBytes.prefix(31))
        }
        if let offsetPos = shortNameOffsetPos {
            let namePosition = response.count - paramsStart
            response[offsetPos] = UInt8((namePosition >> 8) & 0xFF)
            response[offsetPos + 1] = UInt8(namePosition & 0xFF)
            response.append(UInt8(min(nameBytes.count, 12)))
            response.append(nameBytes.prefix(12))
        }
    }

    private func buildFileDirEntry(item: ServerFileInfo, fileBitmap: UInt16, dirBitmap: UInt16, includePadByte: Bool = false) -> Data {
        var entry = Data()

        entry.append(item.isDirectory ? 0x80 : 0x00)
        if includePadByte {
            entry.append(0x00)
        }

        let bitmap = item.isDirectory ? dirBitmap : fileBitmap

        if bitmap & 0x0001 != 0 {
            entry.append(contentsOf: item.attributes.bigEndianBytes)
        }
        if bitmap & 0x0002 != 0 {
            entry.append(contentsOf: item.parentDirectoryID.bigEndianBytes)
        }
        if bitmap & 0x0004 != 0 {
            entry.append(contentsOf: item.creationDate.bigEndianBytes)
        }
        if bitmap & 0x0008 != 0 {
            entry.append(contentsOf: item.modificationDate.bigEndianBytes)
        }
        if bitmap & 0x0010 != 0 {
            entry.append(contentsOf: UInt32(0x80000000).bigEndianBytes)
        }
        if bitmap & 0x0020 != 0 {
            let fi = item.finderInfo.count == 32 ? item.finderInfo : Data(count: 32)
            entry.append(fi)
        }

        var longNameOffset: Int? = nil
        var shortNameOffset: Int? = nil
        if bitmap & 0x0040 != 0 {
            longNameOffset = entry.count
            entry.append(contentsOf: UInt16(0).bigEndianBytes)
        }
        if bitmap & 0x0080 != 0 {
            shortNameOffset = entry.count
            entry.append(contentsOf: UInt16(0).bigEndianBytes)
        }
        if bitmap & 0x0100 != 0 {
            entry.append(contentsOf: item.nodeID.bigEndianBytes)
        }

        if item.isDirectory {
            if bitmap & 0x0200 != 0 {
                entry.append(contentsOf: item.offspringCount.bigEndianBytes)
            }
            if bitmap & 0x0400 != 0 {
                entry.append(contentsOf: UInt32(0).bigEndianBytes)
            }
            if bitmap & 0x0800 != 0 {
                entry.append(contentsOf: UInt32(0).bigEndianBytes)
            }
            if bitmap & 0x1000 != 0 {
                let accessRights: UInt32 = 0x87_07_07_07
                entry.append(contentsOf: accessRights.bigEndianBytes)
            }
        } else {
            if bitmap & 0x0200 != 0 {
                entry.append(contentsOf: UInt32(clamping: max(0, item.dataForkLength)).bigEndianBytes)
            }
            if bitmap & 0x0400 != 0 {
                entry.append(contentsOf: UInt32(clamping: max(0, item.resourceForkLength)).bigEndianBytes)
            }
        }

        let baseOffset = includePadByte ? 2 : 1
        let nameBytes = MacRomanCodec.encodeWithReplacement(item.name)

        if let offsetPos = longNameOffset {
            let relativeOffset = UInt16(entry.count - baseOffset)
            entry[offsetPos] = UInt8((relativeOffset >> 8) & 0xFF)
            entry[offsetPos + 1] = UInt8(relativeOffset & 0xFF)
            entry.append(UInt8(min(nameBytes.count, 31)))
            entry.append(nameBytes.prefix(31))
        }

        if let offsetPos = shortNameOffset {
            let relativeOffset = UInt16(entry.count - baseOffset)
            entry[offsetPos] = UInt8((relativeOffset >> 8) & 0xFF)
            entry[offsetPos + 1] = UInt8(relativeOffset & 0xFF)
            entry.append(UInt8(min(nameBytes.count, 12)))
            entry.append(nameBytes.prefix(12))
        }

        return entry
    }

    private func afpCommandName(_ code: UInt8) -> String {
        switch code {
        case 0x02: return "CloseVol"
        case 0x04: return "CloseFork"
        case 0x06: return "CreateDir"
        case 0x07: return "CreateFile"
        case 0x08: return "Delete"
        case 0x09: return "Enumerate"
        case 0x0A: return "Flush"
        case 0x0B: return "FlushFork"
        case 0x0E: return "GetForkParms"
        case 0x10: return "GetSrvrParms"
        case 0x11: return "GetVolParms"
        case 0x12: return "Login"
        case 0x14: return "Logout"
        case 0x18: return "OpenVol"
        case 0x1A: return "OpenFork"
        case 0x1B: return "Read"
        case 0x1C: return "Rename"
        case 0x1F: return "SetForkParms"
        case 0x21: return "Write"
        case 0x22: return "GetFileDirParms"
        case 0x23: return "SetFileDirParms"
        case 0x25: return "GetUserInfo"
        case 0x26: return "GetSrvrMsg"
        default: return "Unknown"
        }
    }
}
