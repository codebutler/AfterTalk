// AFPSessionHandler.swift
// AfterTalkCLI
//
// Handles a single AFP client session, dispatching commands to handlers.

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

    // Session state
    private var isLoggedIn = false
    private var username: String?
    private var negotiatedVersion: String = "AFPVersion 2.1"
    private var openVolumes: [UInt16: AFPServerVolume] = [:]
    private var openForks: [UInt16: OpenFork] = [:]
    private var nextForkRef: UInt16 = 1

    struct OpenFork {
        let volume: AFPServerVolume
        let handle: ForkHandle
        let isResourceFork: Bool
    }

    public init(session: any AFPServerSession, serverName: String, volumes: [AFPServerVolume]) {
        self.session = session
        self.serverName = serverName
        self.volumes = volumes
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
        // Close all open forks
        for (_, fork) in openForks {
            try? await fork.handle.close()
        }
        openForks.removeAll()
        openVolumes.removeAll()
    }

    // MARK: - Command Dispatch

    private func handleCommand(_ command: AFPIncomingCommand) async -> AFPServerResponse {
        let code = command.commandCode

        logger.debug("AFP command 0x\(String(format: "%02X", code)) (\(afpCommandName(code))) payload=\(command.payload.count) bytes")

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
        case 0x0E:  // FPGetForkParms
            return await handleGetForkParms(command.payload)
        case 0x25:  // FPGetUserInfo (37)
            return await handleGetUserInfo(command.payload)
        case 0x23:  // FPSetFileDirParms
            return await handleSetFileDirParms(command.payload)
        case 0x26:  // FPGetSrvrMsg (38)
            return await handleGetServerMessage(command.payload)
        case 0x1F:  // FPSetForkParms
            return await handleSetForkParms(command.payload)
        default:
            logger.warning("Unsupported AFP command: 0x\(String(format: "%02X", code))")
            return .error(AFPServerResultCode.callNotSupported.rawValue)
        }
    }

    // MARK: - Session Commands

    private func handleLogin(_ payload: Data) async -> AFPServerResponse {
        // FPLogin format:
        // [0]: CommandCode (0x12)
        // [1+]: AFP version (Pascal string)
        // [n+]: UAM name (Pascal string)
        // [m+]: User name (Pascal string, for some UAMs)

        guard payload.count >= 3 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        do {
            let (afpVersion, uamName) = try payload.withParserSpan { input in
                _ = try UInt8(parsing: &input)  // Skip command code
                let version = try String(parsingMacRomanPascal: &input)
                let uam = try String(parsingMacRomanPascal: &input)
                return (version, uam)
            }

            logger.debug("Login: version='\(afpVersion)' UAM='\(uamName)'")

            // Validate version
            let supportedVersions = ["AFPVersion 2.0", "AFPVersion 2.1", "AFP2.0", "AFP2.1"]
            guard supportedVersions.contains(afpVersion) else {
                logger.warning("Unsupported AFP version: \(afpVersion)")
                return .error(AFPServerResultCode.badVersNum.rawValue)
            }

            // Validate UAM
            if uamName == "No User Authent" {
                // Guest login
                isLoggedIn = true
                username = "guest"
                negotiatedVersion = afpVersion
                logger.info("Guest login successful")
                return .success()
            } else {
                // We only support guest for now
                logger.warning("Unsupported UAM: \(uamName)")
                return .error(AFPServerResultCode.badUAM.rawValue)
            }
        } catch {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }
    }

    private func handleLogout() async -> AFPServerResponse {
        logger.info("Logout")
        isLoggedIn = false
        username = nil
        return .success()
    }

    private func handleGetServerParams() async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        // FPGetSrvrParms response:
        // [0-3]: Server time (AFP timestamp)
        // [4]: Volume count
        // Then for each volume:
        //   [0]: Flags (bit 0 = has password)
        //   [1+]: Volume name (Pascal string)

        var response = Data()

        // Server time (AFP epoch: Jan 1, 2000)
        let now = Date()
        let afpEpoch: TimeInterval = 946_684_800  // Jan 1, 2000 UTC
        let timestamp = UInt32(bitPattern: Int32(now.timeIntervalSince1970 - afpEpoch))
        response.append(contentsOf: timestamp.bigEndianBytes)

        // Volume count
        response.append(UInt8(volumes.count))

        // Volume list
        for volume in volumes {
            let flags: UInt8 = 0x00  // No password
            response.append(flags)

            // Volume name (Pascal string, MacRoman)
            let nameBytes = volume.name.data(using: .macOSRoman) ?? volume.name.data(using: .utf8) ?? Data()
            response.append(UInt8(min(nameBytes.count, 27)))
            response.append(nameBytes.prefix(27))
        }

        return .success(response)
    }

    // MARK: - Volume Commands

    private func handleOpenVol(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        // FPOpenVol format:
        // [0]: CommandCode (0x18)
        // [1]: Pad
        // [2-3]: Bitmap
        // [4+]: Volume name (Pascal string)

        guard payload.count >= 5 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        do {
            let (bitmap, volumeName) = try payload.withParserSpan { input in
                _ = try UInt8(parsing: &input)  // Command
                _ = try UInt8(parsing: &input)  // Pad
                let bmp = try UInt16(parsingBigEndian: &input)
                let name = try String(parsingMacRomanPascal: &input)
                return (bmp, name)
            }

            logger.debug("OpenVol: '\(volumeName)' bitmap=0x\(String(format: "%04X", bitmap))")

            // Find volume
            guard let volume = volumes.first(where: { $0.name == volumeName }) else {
                return .error(AFPServerResultCode.objectNotFound.rawValue)
            }

            // Track as open
            openVolumes[volume.volumeID] = volume

            // Build response with requested parameters
            return await buildVolumeParamsResponse(volume: volume, bitmap: bitmap)
        } catch {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }
    }

    private func handleCloseVol(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 4 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let volumeID = UInt16(payload[2]) << 8 | UInt16(payload[3])
        openVolumes.removeValue(forKey: volumeID)

        logger.debug("CloseVol: \(volumeID)")
        return .success()
    }

    private func handleGetVolParams(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 6 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let volumeID = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let bitmap = UInt16(payload[4]) << 8 | UInt16(payload[5])

        guard let volume = openVolumes[volumeID] else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        return await buildVolumeParamsResponse(volume: volume, bitmap: bitmap)
    }

    private func buildVolumeParamsResponse(volume: AFPServerVolume, bitmap: UInt16) async -> AFPServerResponse {
        var response = Data()

        // Return the bitmap
        response.append(contentsOf: UInt16(bitmap).bigEndianBytes)
        logger.debug("OpenVol/GetVolParms: bitmap=0x\(String(format: "%04X", bitmap))")

        // Get volume info
        let info = await volume.getVolumeInfo()

        // Return parameters in bitmap order
        if bitmap & 0x0001 != 0 {  // Attributes
            response.append(contentsOf: info.attributes.bigEndianBytes)
        }
        if bitmap & 0x0002 != 0 {  // Signature
            // Volume signature:
            // 1 = flat (MFS - early Macintosh)
            // 2 = fixed Directory ID (HFS - standard hierarchical)
            // 3 = variable Directory ID
            response.append(contentsOf: UInt16(2).bigEndianBytes)  // Fixed Directory ID (HFS)
        }
        if bitmap & 0x0004 != 0 {  // Creation date
            response.append(contentsOf: info.creationDate.bigEndianBytes)
        }
        if bitmap & 0x0008 != 0 {  // Modification date
            response.append(contentsOf: info.modificationDate.bigEndianBytes)
        }
        if bitmap & 0x0010 != 0 {  // Backup date
            response.append(contentsOf: UInt32(0x80000000).bigEndianBytes)  // Never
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
        if bitmap & 0x0100 != 0 {  // Name
            // Name is at variable offset - store offset to where name will be
            let nameOffset = UInt16(response.count - 2 + 2)  // Relative to bitmap
            response.append(contentsOf: nameOffset.bigEndianBytes)
        }
        if bitmap & 0x0800 != 0 {  // Block size
            response.append(contentsOf: info.blockSize.bigEndianBytes)
        }

        // Append name at the end if requested
        if bitmap & 0x0100 != 0 {
            let nameBytes = volume.name.data(using: .macOSRoman) ?? Data()
            response.append(UInt8(min(nameBytes.count, 27)))
            response.append(nameBytes.prefix(27))
        }

        logger.trace("OpenVol/GetVolParms response: \(response.count) bytes = \(response.map { String(format: "%02X", $0) }.joined(separator: " "))")
        return .success(response)
    }

    // MARK: - Directory Commands

    private func handleEnumerate(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        // FPEnumerate format:
        // [0]: Command
        // [1]: Pad
        // [2-3]: VolumeID
        // [4-7]: DirectoryID
        // [8-9]: FileBitmap
        // [10-11]: DirBitmap
        // [12-13]: ReqCount
        // [14-15]: StartIndex
        // [16-17]: MaxReplySize
        // [18+]: Pathname

        guard payload.count >= 19 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let parsed: (volumeID: UInt16, directoryID: UInt32, fileBitmap: UInt16, dirBitmap: UInt16, reqCount: UInt16, startIndex: UInt16, path: String)?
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
                _ = try UInt16(parsingBigEndian: &input)  // MaxReplySize
                _ = try UInt8(parsing: &input)  // pathType
                let path = try String(parsingMacRomanPascal: &input)
                return (volumeID, directoryID, fileBitmap, dirBitmap, reqCount, startIndex, path)
            }
        } catch {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        guard let p = parsed else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let volumeID = p.volumeID
        let directoryID = p.directoryID
        let fileBitmap = p.fileBitmap
        let dirBitmap = p.dirBitmap
        let reqCount = p.reqCount
        let startIndex = p.startIndex
        let path = p.path

        logger.debug("Enumerate: vol=\(volumeID) dir=\(directoryID) path='\(path)' start=\(startIndex) count=\(reqCount) fileBitmap=0x\(String(format: "%04X", fileBitmap)) dirBitmap=0x\(String(format: "%04X", dirBitmap))")

        guard let volume = openVolumes[volumeID] else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        do {
            let items = try await volume.enumerate(directoryID: directoryID, path: path)

            // Apply startIndex and count
            let startIdx = max(1, Int(startIndex)) - 1  // AFP uses 1-based indexing
            let endIdx = min(startIdx + Int(reqCount), items.count)

            if startIdx >= items.count {
                return .error(AFPServerResultCode.objectNotFound.rawValue)
            }

            let returnItems = Array(items[startIdx..<endIdx])

            // Build response
            var response = Data()
            response.append(contentsOf: fileBitmap.bigEndianBytes)
            response.append(contentsOf: dirBitmap.bigEndianBytes)
            response.append(contentsOf: UInt16(returnItems.count).bigEndianBytes)

            for item in returnItems {
                let entryData = buildFileDirEntry(item: item, fileBitmap: fileBitmap, dirBitmap: dirBitmap)

                // Calculate entry length including length byte itself and any padding
                // Entry length = 1 (length byte) + entryData.count + padding (if needed)
                // The entry must be padded to an even total length
                let entryWithLengthByte = entryData.count + 1
                let needsPad = (entryWithLengthByte % 2 != 0)
                let entryLen = needsPad ? entryWithLengthByte + 1 : entryWithLengthByte

                logger.trace("Enumerate entry: dataCount=\(entryData.count) entryLen=\(entryLen) needsPad=\(needsPad)")

                response.append(UInt8(min(entryLen, 255)))
                response.append(entryData)

                // Pad to even boundary - ALWAYS add pad if entry needs it
                if needsPad {
                    response.append(0)
                }
            }

            logger.debug("Enumerate response: \(returnItems.count) items, \(response.count) bytes")
            logger.trace("Enumerate hex: \(response.map { String(format: "%02X", $0) }.joined(separator: " "))")
            return .success(response)

        } catch {
            logger.error("Enumerate FAILED: \(error)")
            return .error(AFPServerResultCode.miscErr.rawValue)
        }
    }

    private func handleGetFileDirParams(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 13 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let parsed: (volumeID: UInt16, directoryID: UInt32, fileBitmap: UInt16, dirBitmap: UInt16, path: String)?
        do {
            parsed = try payload.withParserSpan { input in
                _ = try UInt8(parsing: &input)  // Command
                _ = try UInt8(parsing: &input)  // Pad
                let volumeID = try UInt16(parsingBigEndian: &input)
                let directoryID = try UInt32(parsingBigEndian: &input)
                let fileBitmap = try UInt16(parsingBigEndian: &input)
                let dirBitmap = try UInt16(parsingBigEndian: &input)
                _ = try UInt8(parsing: &input)  // pathType
                let path = try String(parsingMacRomanPascal: &input)
                return (volumeID, directoryID, fileBitmap, dirBitmap, path)
            }
        } catch {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        guard let p = parsed else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let volumeID = p.volumeID
        let directoryID = p.directoryID
        let fileBitmap = p.fileBitmap
        let dirBitmap = p.dirBitmap
        let path = p.path

        logger.debug("GetFileDirParams: vol=\(volumeID) dir=\(directoryID) path='\(path)' fileBitmap=0x\(String(format: "%04X", fileBitmap)) dirBitmap=0x\(String(format: "%04X", dirBitmap))")

        guard let volume = openVolumes[volumeID] else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        do {
            let item = try await volume.getFileDirParams(directoryID: directoryID, path: path)

            var response = Data()
            let actualFileBitmap = item.isDirectory ? UInt16(0) : fileBitmap
            let actualDirBitmap = item.isDirectory ? dirBitmap : UInt16(0)

            response.append(contentsOf: actualFileBitmap.bigEndianBytes)
            response.append(contentsOf: actualDirBitmap.bigEndianBytes)

            let entryData = buildFileDirEntry(
                item: item,
                fileBitmap: actualFileBitmap,
                dirBitmap: actualDirBitmap,
                includePadByte: true  // FPGetFileDirParams includes pad byte
            )
            response.append(entryData)

            logger.trace("GetFileDirParams response: \(response.count) bytes, isDir=\(item.isDirectory), hex=\(response.map { String(format: "%02X", $0) }.joined(separator: " "))")
            return .success(response)

        } catch {
            logger.error("GetFileDirParams FAILED: \(error)")
            if let afpError = error as? AFPVolumeError {
                return .error(afpError.resultCode)
            }
            return .error(AFPServerResultCode.objectNotFound.rawValue)
        }
    }

    // MARK: - Fork Commands

    private func handleOpenFork(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        // FPOpenFork format:
        // [0]: Command (0x1A)
        // [1]: Flags (0x80 = resource fork)
        // [2-3]: VolumeID
        // [4-7]: DirectoryID
        // [8-9]: Bitmap
        // [10-11]: AccessMode
        // [12+]: Pathname

        guard payload.count >= 13 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let flags = payload[1]
        let volumeID = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let directoryID = UInt32(payload[4]) << 24 | UInt32(payload[5]) << 16 |
                          UInt32(payload[6]) << 8 | UInt32(payload[7])
        let bitmap = UInt16(payload[8]) << 8 | UInt16(payload[9])
        let accessMode = UInt16(payload[10]) << 8 | UInt16(payload[11])

        let isResourceFork = (flags & 0x80) != 0

        // Parse pathname
        let path: String
        do {
            path = try Data(payload.suffix(from: 12)).withParserSpan { input in
                _ = try UInt8(parsing: &input)  // pathType
                return try String(parsingMacRomanPascal: &input)
            }
        } catch {
            path = ""
        }

        logger.debug("OpenFork: vol=\(volumeID) dir=\(directoryID) path='\(path)' rsrc=\(isResourceFork) mode=0x\(String(format: "%04X", accessMode)) bitmap=0x\(String(format: "%04X", bitmap))")

        guard let volume = openVolumes[volumeID] else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        do {
            let handle = try await volume.openFork(
                directoryID: directoryID,
                path: path,
                resourceFork: isResourceFork,
                accessMode: accessMode
            )

            let forkRef = allocateForkRef()
            openForks[forkRef] = OpenFork(volume: volume, handle: handle, isResourceFork: isResourceFork)

            // Build response with file parameters in bitmap order
            // The FPOpenFork response uses the same FILE BITMAP as FPGetFileDirParams
            var response = Data()
            response.append(contentsOf: bitmap.bigEndianBytes)
            response.append(contentsOf: forkRef.bigEndianBytes)

            // Get file info for requested parameters
            let fileInfo = try await volume.getFileDirParams(directoryID: directoryID, path: path)

            // File parameters in bitmap order (same as buildFileDirEntry)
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
                response.append(contentsOf: UInt32(0x80000000).bigEndianBytes)  // Never
            }
            if bitmap & 0x0020 != 0 {  // FinderInfo (32 bytes)
                response.append(fileInfo.finderInfo)
            }

            // Track name offset positions for variable-length fields
            var longNameOffsetPos: Int? = nil
            var shortNameOffsetPos: Int? = nil
            let paramsStart = 4  // After bitmap (2) + forkRef (2)

            if bitmap & 0x0040 != 0 {  // Long name offset
                longNameOffsetPos = response.count
                response.append(contentsOf: UInt16(0).bigEndianBytes)  // Placeholder
            }
            if bitmap & 0x0080 != 0 {  // Short name offset
                shortNameOffsetPos = response.count
                response.append(contentsOf: UInt16(0).bigEndianBytes)  // Placeholder
            }
            if bitmap & 0x0100 != 0 {  // NodeID
                response.append(contentsOf: fileInfo.nodeID.bigEndianBytes)
            }

            // Fork length - use the actual fork length from the handle
            let forkLength = await handle.getLength()
            if bitmap & 0x0200 != 0 {  // Data fork length
                if !isResourceFork {
                    let len = UInt32(min(forkLength, Int64(UInt32.max)))
                    logger.debug("OpenFork: returning data fork length=\(forkLength) as \(len)")
                    response.append(contentsOf: len.bigEndianBytes)
                } else {
                    // Opening resource fork but requesting data fork length - return data fork length from file info
                    let len = UInt32(min(fileInfo.dataForkLength, Int64(UInt32.max)))
                    response.append(contentsOf: len.bigEndianBytes)
                }
            }
            if bitmap & 0x0400 != 0 {  // Resource fork length
                if isResourceFork {
                    let len = UInt32(min(forkLength, Int64(UInt32.max)))
                    logger.debug("OpenFork: returning resource fork length=\(forkLength) as \(len)")
                    response.append(contentsOf: len.bigEndianBytes)
                } else {
                    // Opening data fork but requesting resource fork length - return resource fork length from file info
                    let len = UInt32(min(fileInfo.resourceForkLength, Int64(UInt32.max)))
                    response.append(contentsOf: len.bigEndianBytes)
                }
            }

            // Append variable-length names at end and update offsets
            let nameBytes = fileInfo.name.data(using: .macOSRoman) ?? fileInfo.name.data(using: .utf8) ?? Data()
            if let offsetPos = longNameOffsetPos {
                let namePosition = response.count - paramsStart  // Relative to start of parameters
                response[offsetPos] = UInt8((namePosition >> 8) & 0xFF)
                response[offsetPos + 1] = UInt8(namePosition & 0xFF)
                response.append(UInt8(min(nameBytes.count, 31)))
                response.append(nameBytes.prefix(31))
            }
            if let offsetPos = shortNameOffsetPos {
                let namePosition = response.count - paramsStart  // Relative to start of parameters
                response[offsetPos] = UInt8((namePosition >> 8) & 0xFF)
                response[offsetPos + 1] = UInt8(namePosition & 0xFF)
                response.append(UInt8(min(nameBytes.count, 12)))
                response.append(nameBytes.prefix(12))
            }

            let responseHex = response.map { String(format: "%02X", $0) }.joined(separator: " ")
            logger.trace("OpenFork: assigned ref=\(forkRef) response=\(responseHex)")
            return .success(response)

        } catch {
            logger.error("OpenFork failed: \(error)")
            if let afpError = error as? AFPVolumeError {
                return .error(afpError.resultCode)
            }
            return .error(AFPServerResultCode.objectNotFound.rawValue)
        }
    }

    private func handleCloseFork(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 4 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let forkRef = UInt16(payload[2]) << 8 | UInt16(payload[3])

        logger.debug("CloseFork: ref=\(forkRef)")

        guard let fork = openForks.removeValue(forKey: forkRef) else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        try? await fork.handle.close()
        return .success()
    }

    private func handleGetForkParms(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        // FPGetForkParms format:
        // [0]: Command (0x0E)
        // [1]: Pad
        // [2-3]: OForkRefNum
        // [4-5]: Bitmap

        guard payload.count >= 6 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let forkRef = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let bitmap = UInt16(payload[4]) << 8 | UInt16(payload[5])

        logger.debug("GetForkParms: ref=\(forkRef) bitmap=0x\(String(format: "%04X", bitmap))")

        guard let fork = openForks[forkRef] else {
            logger.error("GetForkParms: unknown fork ref \(forkRef)")
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        // Build response with requested parameters
        var response = Data()
        response.append(contentsOf: bitmap.bigEndianBytes)

        // Get current fork length
        let forkLength = await fork.handle.getLength()

        // File parameters in bitmap order (same as FPGetFileDirParms file bitmap)
        if bitmap & 0x0001 != 0 {  // Attributes
            response.append(contentsOf: UInt16(0).bigEndianBytes)
        }
        if bitmap & 0x0002 != 0 {  // Parent DirID
            response.append(contentsOf: UInt32(2).bigEndianBytes)  // Root as default
        }
        if bitmap & 0x0004 != 0 {  // Creation date
            response.append(contentsOf: UInt32(0).bigEndianBytes)
        }
        if bitmap & 0x0008 != 0 {  // Modification date
            response.append(contentsOf: UInt32(0).bigEndianBytes)
        }
        if bitmap & 0x0010 != 0 {  // Backup date
            response.append(contentsOf: UInt32(0x80000000).bigEndianBytes)
        }
        if bitmap & 0x0020 != 0 {  // FinderInfo (32 bytes)
            response.append(Data(count: 32))
        }
        if bitmap & 0x0040 != 0 {  // Long name offset - not supported here
            response.append(contentsOf: UInt16(0).bigEndianBytes)
        }
        if bitmap & 0x0080 != 0 {  // Short name offset - not supported here
            response.append(contentsOf: UInt16(0).bigEndianBytes)
        }
        if bitmap & 0x0100 != 0 {  // NodeID
            response.append(contentsOf: UInt32(0).bigEndianBytes)
        }

        // Fork lengths - return the appropriate one based on which fork is open
        if bitmap & 0x0200 != 0 {  // Data fork length
            if !fork.isResourceFork {
                let len = UInt32(min(forkLength, Int64(UInt32.max)))
                logger.debug("GetForkParms: returning data fork length=\(forkLength) as \(len)")
                response.append(contentsOf: len.bigEndianBytes)
            } else {
                // Can't get data fork length when resource fork is open
                return .error(AFPServerResultCode.bitmapErr.rawValue)
            }
        }
        if bitmap & 0x0400 != 0 {  // Resource fork length
            if fork.isResourceFork {
                let len = UInt32(min(forkLength, Int64(UInt32.max)))
                logger.debug("GetForkParms: returning resource fork length=\(forkLength) as \(len)")
                response.append(contentsOf: len.bigEndianBytes)
            } else {
                // Can't get resource fork length when data fork is open
                return .error(AFPServerResultCode.bitmapErr.rawValue)
            }
        }

        let responseHex = response.map { String(format: "%02X", $0) }.joined(separator: " ")
        logger.trace("GetForkParms response: \(responseHex)")
        return .success(response)
    }

    private func handleSetForkParms(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        // FPSetForkParms format:
        // [0]: Command (0x1F)
        // [1]: Pad
        // [2-3]: OForkRefNum
        // [4-5]: Bitmap (same as File Bitmap, but only fork length bit allowed)
        // [6-9]: Fork Length

        guard payload.count >= 10 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let forkRef = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let bitmap = UInt16(payload[4]) << 8 | UInt16(payload[5])
        let forkLength = Int64(UInt32(payload[6]) << 24 | UInt32(payload[7]) << 16 |
                               UInt32(payload[8]) << 8 | UInt32(payload[9]))

        logger.debug("SetForkParms: ref=\(forkRef) bitmap=0x\(String(format: "%04X", bitmap)) length=\(forkLength)")

        guard let fork = openForks[forkRef] else {
            logger.error("SetForkParms: unknown fork ref \(forkRef)")
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        // Validate bitmap - only the appropriate fork length bit is allowed
        // 0x0200 = Data Fork Length, 0x0400 = Resource Fork Length
        let expectedBit: UInt16 = fork.isResourceFork ? 0x0400 : 0x0200

        // Allow either the specific fork length bit, or both (some clients may set both)
        if bitmap != expectedBit && bitmap != 0x0200 && bitmap != 0x0400 && bitmap != 0x0600 {
            logger.error("SetForkParms: invalid bitmap 0x\(String(format: "%04X", bitmap)) for \(fork.isResourceFork ? "resource" : "data") fork")
            return .error(AFPServerResultCode.bitmapErr.rawValue)
        }

        do {
            try await fork.handle.setLength(forkLength)
            logger.debug("SetForkParms: successfully set fork length to \(forkLength)")
            return .success()
        } catch let error as AFPVolumeError {
            logger.error("SetForkParms failed: \(error)")
            return .error(error.resultCode)
        } catch {
            logger.error("SetForkParms failed: \(error)")
            return .error(AFPServerResultCode.miscErr.rawValue)
        }
    }

    private func handleRead(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        // FPRead format:
        // [0]: Command
        // [1]: Pad
        // [2-3]: ForkRefNum
        // [4-7]: Offset
        // [8-11]: ReqCount
        // [12]: NewLineMask
        // [13]: NewLineChar

        guard payload.count >= 12 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let forkRef = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let offset = Int64(Int32(bigEndian: payload.subdata(in: 4..<8).withUnsafeBytes { $0.load(as: Int32.self) }))
        let reqCount = Int32(bigEndian: payload.subdata(in: 8..<12).withUnsafeBytes { $0.load(as: Int32.self) })

        // ATP can send kATPMaxPacketsPerTransaction packets × kATPMaxPayloadSize bytes max
        // Classic Mac OS ATP buffers are sized for LocalTalk limits even on EtherTalk
        let maxReadSize: Int32 = Int32(kATPMaxTransactionPayload)
        let actualCount = min(reqCount, maxReadSize)

        logger.debug("Read: ref=\(forkRef) offset=\(offset) count=\(reqCount) (limited to \(actualCount))")

        guard let fork = openForks[forkRef] else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        do {
            let data = try await fork.handle.read(offset: offset, length: actualCount)

            if data.isEmpty && reqCount > 0 {
                // Read at/past EOF with nothing to return
                return .error(AFPServerResultCode.eofErr.rawValue)
            }

            // Check if we hit EOF during this read (read less than requested)
            // According to AFP spec: "If the server reaches the end of fork...
            // it returns all data read up to that point along with an EOFErr"
            let forkLength = await fork.handle.getLength()
            let newOffset = offset + Int64(data.count)
            if data.count < Int(actualCount) && newOffset >= forkLength {
                logger.debug("Read hit EOF: returned \(data.count) bytes, fork length=\(forkLength)")
                return AFPServerResponse(errorCode: AFPServerResultCode.eofErr.rawValue, payload: data)
            }

            return .success(data)

        } catch {
            logger.error("Read failed: \(error)")
            return .error(AFPServerResultCode.miscErr.rawValue)
        }
    }

    private func handleWrite(_ payload: Data, writeData: Data?) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        // FPWrite format:
        // [0]: Command
        // [1]: Flag
        // [2-3]: ForkRefNum
        // [4-7]: Offset
        // [8-11]: ReqCount

        guard payload.count >= 12 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let flag = payload[1]
        let forkRef = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let offset = Int64(Int32(bigEndian: payload.subdata(in: 4..<8).withUnsafeBytes { $0.load(as: Int32.self) }))
        let reqCount = Int32(bigEndian: payload.subdata(in: 8..<12).withUnsafeBytes { $0.load(as: Int32.self) })

        logger.debug("Write: ref=\(forkRef) offset=\(offset) count=\(reqCount) dataLen=\(writeData?.count ?? 0)")

        guard let fork = openForks[forkRef] else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        guard let data = writeData, !data.isEmpty else {
            // No data provided
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        do {
            let actualOffset = (flag & 0x80) != 0
                ? await fork.handle.getLength()  // End-relative
                : offset

            let written = try await fork.handle.write(offset: actualOffset, data: data)

            // Response: last written offset (4 bytes)
            var response = Data()
            response.append(contentsOf: Int32(written).bigEndianBytes)

            return .success(response)

        } catch {
            logger.error("Write failed: \(error)")
            if let afpError = error as? AFPVolumeError {
                return .error(afpError.resultCode)
            }
            return .error(AFPServerResultCode.miscErr.rawValue)
        }
    }

    // MARK: - File Management Commands

    private func handleCreateFile(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        // FPCreateFile format:
        // [0]: Command
        // [1]: Flag (0x80 = hard create)
        // [2-3]: VolumeID
        // [4-7]: DirectoryID
        // [8+]: Pathname

        guard payload.count >= 9 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let flag = payload[1]
        let volumeID = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let directoryID = UInt32(payload[4]) << 24 | UInt32(payload[5]) << 16 |
                          UInt32(payload[6]) << 8 | UInt32(payload[7])

        let path: String
        do {
            path = try Data(payload.suffix(from: 8)).withParserSpan { input in
                _ = try UInt8(parsing: &input)  // pathType
                return try String(parsingMacRomanPascal: &input)
            }
        } catch {
            path = ""
        }

        logger.debug("CreateFile: vol=\(volumeID) dir=\(directoryID) path='\(path)'")

        guard let volume = openVolumes[volumeID] else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        do {
            try await volume.createFile(directoryID: directoryID, name: path)
            return .success()
        } catch {
            logger.error("CreateFile failed: \(error)")
            if let afpError = error as? AFPVolumeError {
                return .error(afpError.resultCode)
            }
            return .error(AFPServerResultCode.miscErr.rawValue)
        }
    }

    private func handleCreateDir(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 9 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let volumeID = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let directoryID = UInt32(payload[4]) << 24 | UInt32(payload[5]) << 16 |
                          UInt32(payload[6]) << 8 | UInt32(payload[7])

        let path: String
        do {
            path = try Data(payload.suffix(from: 8)).withParserSpan { input in
                _ = try UInt8(parsing: &input)  // pathType
                return try String(parsingMacRomanPascal: &input)
            }
        } catch {
            path = ""
        }

        logger.debug("CreateDir: vol=\(volumeID) dir=\(directoryID) path='\(path)'")

        guard let volume = openVolumes[volumeID] else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        do {
            let newDirID = try await volume.createDirectory(directoryID: directoryID, name: path)

            // Response: new directory ID
            var response = Data()
            response.append(contentsOf: newDirID.bigEndianBytes)

            return .success(response)
        } catch {
            logger.error("CreateDir failed: \(error)")
            if let afpError = error as? AFPVolumeError {
                return .error(afpError.resultCode)
            }
            return .error(AFPServerResultCode.miscErr.rawValue)
        }
    }

    private func handleDelete(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 9 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let volumeID = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let directoryID = UInt32(payload[4]) << 24 | UInt32(payload[5]) << 16 |
                          UInt32(payload[6]) << 8 | UInt32(payload[7])

        let path: String
        do {
            path = try Data(payload.suffix(from: 8)).withParserSpan { input in
                _ = try UInt8(parsing: &input)  // pathType
                return try String(parsingMacRomanPascal: &input)
            }
        } catch {
            path = ""
        }

        logger.debug("Delete: vol=\(volumeID) dir=\(directoryID) path='\(path)'")

        guard let volume = openVolumes[volumeID] else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        do {
            try await volume.delete(directoryID: directoryID, path: path)
            return .success()
        } catch {
            logger.error("Delete failed: \(error)")
            if let afpError = error as? AFPVolumeError {
                return .error(afpError.resultCode)
            }
            return .error(AFPServerResultCode.miscErr.rawValue)
        }
    }

    private func handleRename(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 9 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let volumeID = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let directoryID = UInt32(payload[4]) << 24 | UInt32(payload[5]) << 16 |
                          UInt32(payload[6]) << 8 | UInt32(payload[7])

        let (oldPath, newName): (String, String)
        do {
            (oldPath, newName) = try Data(payload.suffix(from: 8)).withParserSpan { input in
                _ = try UInt8(parsing: &input)  // pathType1
                let old = try String(parsingMacRomanPascal: &input)
                _ = try UInt8(parsing: &input)  // pathType2
                let new = try String(parsingMacRomanPascal: &input)
                return (old, new)
            }
        } catch {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        logger.debug("Rename: vol=\(volumeID) dir=\(directoryID) '\(oldPath)' -> '\(newName)'")

        guard let volume = openVolumes[volumeID] else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        do {
            try await volume.rename(directoryID: directoryID, oldPath: oldPath, newName: newName)
            return .success()
        } catch {
            logger.error("Rename failed: \(error)")
            if let afpError = error as? AFPVolumeError {
                return .error(afpError.resultCode)
            }
            return .error(AFPServerResultCode.miscErr.rawValue)
        }
    }

    // MARK: - Helpers

    private func allocateForkRef() -> UInt16 {
        let ref = nextForkRef
        nextForkRef &+= 1
        if nextForkRef == 0 { nextForkRef = 1 }
        return ref
    }

    private func buildFileDirEntry(item: ServerFileInfo, fileBitmap: UInt16, dirBitmap: UInt16, includePadByte: Bool = false) -> Data {
        var entry = Data()

        // First byte indicates if it's a directory (FileDirFlag)
        entry.append(item.isDirectory ? 0x80 : 0x00)
        // Pad byte only for FPGetFileDirParams, NOT for FPEnumerate
        if includePadByte {
            entry.append(0x00)
        }

        let bitmap = item.isDirectory ? dirBitmap : fileBitmap

        // Build parameters in bitmap order
        if bitmap & 0x0001 != 0 {  // Attributes
            entry.append(contentsOf: item.attributes.bigEndianBytes)
        }
        if bitmap & 0x0002 != 0 {  // Parent DirID
            entry.append(contentsOf: item.parentDirectoryID.bigEndianBytes)
        }
        if bitmap & 0x0004 != 0 {  // Creation date
            entry.append(contentsOf: item.creationDate.bigEndianBytes)
        }
        if bitmap & 0x0008 != 0 {  // Modification date
            entry.append(contentsOf: item.modificationDate.bigEndianBytes)
        }
        if bitmap & 0x0010 != 0 {  // Backup date
            entry.append(contentsOf: UInt32(0x80000000).bigEndianBytes)  // Never
        }
        if bitmap & 0x0020 != 0 {  // FinderInfo (32 bytes)
            entry.append(item.finderInfo)
        }

        // Store position for name offsets
        var longNameOffset: Int? = nil
        var shortNameOffset: Int? = nil

        if bitmap & 0x0040 != 0 {  // Long name offset
            longNameOffset = entry.count
            entry.append(contentsOf: UInt16(0).bigEndianBytes)  // Placeholder
        }
        if bitmap & 0x0080 != 0 {  // Short name offset
            shortNameOffset = entry.count
            entry.append(contentsOf: UInt16(0).bigEndianBytes)  // Placeholder
        }

        if bitmap & 0x0100 != 0 {  // NodeID
            entry.append(contentsOf: item.nodeID.bigEndianBytes)
        }

        if item.isDirectory {
            // Directory-specific parameters
            if bitmap & 0x0200 != 0 {  // Offspring count
                entry.append(contentsOf: item.offspringCount.bigEndianBytes)
            }
            if bitmap & 0x0400 != 0 {  // Owner ID (4 bytes)
                // Use 0 (no owner) for guest access
                entry.append(contentsOf: UInt32(0).bigEndianBytes)
            }
            if bitmap & 0x0800 != 0 {  // Group ID (4 bytes)
                // Use 0 (no group) for guest access
                entry.append(contentsOf: UInt32(0).bigEndianBytes)
            }
            if bitmap & 0x1000 != 0 {  // Access Rights (4 bytes)
                // Access Rights format (big-endian):
                // Byte 0: User Access Rights Summary
                //   - Bit 7: Owner bit (user is owner)
                //   - Bit 2: Write
                //   - Bit 1: Read
                //   - Bit 0: Search
                // Byte 1: World rights (same bits 0-2)
                // Byte 2: Group rights (same bits 0-2)
                // Byte 3: Owner rights (same bits 0-2)
                //
                // For guest access with full permissions:
                // User = 0x87 (owner + write + read + search)
                // World/Group/Owner = 0x07 (write + read + search)
                let accessRights: UInt32 = 0x87_07_07_07
                entry.append(contentsOf: accessRights.bigEndianBytes)
            }
        } else {
            // File-specific parameters
            if bitmap & 0x0200 != 0 {  // Data fork length
                let dataLen = UInt32(min(item.dataForkLength, Int64(UInt32.max)))
                logger.trace("buildFileDirEntry: dataForkLength=\(item.dataForkLength) encoded as \(dataLen)")
                entry.append(contentsOf: dataLen.bigEndianBytes)
            }
            if bitmap & 0x0400 != 0 {  // Resource fork length
                entry.append(contentsOf: UInt32(min(item.resourceForkLength, Int64(UInt32.max))).bigEndianBytes)
            }
        }

        // Append names at end and update offsets
        // CRITICAL: The offset is relative to the position AFTER FileDirFlag (and pad byte if present)
        // - For FPEnumerate (includePadByte=false): offset relative to position 1
        // - For FPGetFileDirParams (includePadByte=true): offset relative to position 2
        let baseOffset = includePadByte ? 2 : 1
        let nameBytes = item.name.data(using: .macOSRoman) ?? item.name.data(using: .utf8) ?? Data()

        if let offsetPos = longNameOffset {
            let namePosition = entry.count  // Absolute position in entry
            let relativeOffset = UInt16(namePosition - baseOffset)  // Relative to client's fixedParamsStart
            logger.trace("buildFileDirEntry: longNameOffset pos=\(offsetPos), namePos=\(namePosition), relativeOffset=\(relativeOffset)")
            entry[offsetPos] = UInt8((relativeOffset >> 8) & 0xFF)
            entry[offsetPos + 1] = UInt8(relativeOffset & 0xFF)

            // Long name (Pascal string, up to 31 chars)
            entry.append(UInt8(min(nameBytes.count, 31)))
            entry.append(nameBytes.prefix(31))
        }

        if let offsetPos = shortNameOffset {
            let namePosition = entry.count  // Absolute position in entry
            let relativeOffset = UInt16(namePosition - baseOffset)  // Relative to client's fixedParamsStart
            entry[offsetPos] = UInt8((relativeOffset >> 8) & 0xFF)
            entry[offsetPos + 1] = UInt8(relativeOffset & 0xFF)

            // Short name (Pascal string, up to 12 chars - 8.3 format)
            // For simplicity, use truncated long name
            entry.append(UInt8(min(nameBytes.count, 12)))
            entry.append(nameBytes.prefix(12))
        }

        logger.trace("buildFileDirEntry: name='\(item.name)' isDir=\(item.isDirectory) bitmap=0x\(String(format: "%04X", bitmap)) entry.count=\(entry.count) fullHex=\(entry.map { String(format: "%02X", $0) }.joined(separator: " "))")
        return entry
    }

    // MARK: - Flush and Sync

    private func handleFlush(_ payload: Data) async -> AFPServerResponse {
        // FPFlush request:
        // [0]: CommandCode (0x0A)
        // [1]: Pad
        // [2-3]: VolumeID

        guard payload.count >= 4 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let volumeID = UInt16(payload[2]) << 8 | UInt16(payload[3])

        logger.debug("Flush: volID=\(volumeID)")

        // We don't buffer writes, so just return success
        return .success()
    }

    // MARK: - User Info and Server Messages

    private func handleGetUserInfo(_ payload: Data) async -> AFPServerResponse {
        // FPGetUserInfo request:
        // [0]: CommandCode (0x0E)
        // [1]: Flags (bit 0 = ThisUser)
        // [2-5]: UserID (only if ThisUser bit is 0)
        // [n-n+1]: Bitmap of requested info

        guard payload.count >= 4 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let (flags, userID, bitmap): (UInt8, UInt32, UInt16)
        do {
            (flags, userID, bitmap) = try payload.withParserSpan { input in
                _ = try UInt8(parsing: &input)  // Skip command code
                let flg = try UInt8(parsing: &input)
                let thisUser = (flg & 0x01) != 0
                var uid: UInt32 = 0
                if !thisUser {
                    uid = try UInt32(parsingBigEndian: &input)
                }
                let bmp = try UInt16(parsingBigEndian: &input)
                return (flg, uid, bmp)
            }
        } catch {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }
        let thisUser = (flags & 0x01) != 0

        logger.debug("GetUserInfo: flags=0x\(String(format: "%02X", flags)) thisUser=\(thisUser) userID=\(userID) bitmap=0x\(String(format: "%04X", bitmap))")

        // Response format:
        // [0-1]: Bitmap
        // [2-5]: UserID (if bit 0 set)
        // [6-7]: Primary Group ID (if bit 1 set)

        var response = Data()
        response.append(contentsOf: bitmap.bigEndianBytes)

        // Bit 0: User ID
        if bitmap & 0x0001 != 0 {
            // For guest, use 0xFFFFFFFF (nobody)
            let guestID: UInt32 = 0xFFFFFFFF
            response.append(contentsOf: guestID.bigEndianBytes)
        }

        // Bit 1: Primary Group ID
        if bitmap & 0x0002 != 0 {
            // For guest, use 0xFFFFFFFF (nogroup)
            let guestGroupID: UInt32 = 0xFFFFFFFF
            response.append(contentsOf: guestGroupID.bigEndianBytes)
        }

        // Bit 2: UUID (AFP 3.0+, not supported here)
        // Bit 3: UUID Group (AFP 3.2+, not supported here)

        logger.debug("GetUserInfo response: \(response.count) bytes")
        return .success(response)
    }

    private func handleSetFileDirParms(_ payload: Data) async -> AFPServerResponse {
        // FPSetFileDirParms request:
        // [0]: CommandCode (0x23)
        // [1]: Pad
        // [2-3]: VolumeID
        // [4-7]: DirectoryID
        // [8-9]: Bitmap
        // [10+]: Pathname
        // [n+]: Parameters based on bitmap

        guard payload.count >= 10 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let volumeID = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let directoryID = UInt32(payload[4]) << 24 | UInt32(payload[5]) << 16 |
                          UInt32(payload[6]) << 8 | UInt32(payload[7])
        let bitmap = UInt16(payload[8]) << 8 | UInt16(payload[9])

        let path: String
        do {
            path = try Data(payload.suffix(from: 10)).withParserSpan { input in
                _ = try UInt8(parsing: &input)  // path type
                return try String(parsingMacRomanPascal: &input)
            }
        } catch {
            path = ""
        }

        logger.debug("SetFileDirParms: volID=\(volumeID) dirID=\(directoryID) bitmap=0x\(String(format: "%04X", bitmap)) path='\(path)'")

        // For now, just return success without actually setting parameters
        // A real implementation would parse the bitmap and update FinderInfo, dates, etc.
        // This is acceptable since we're read-mostly and many parameters are transient

        guard openVolumes[volumeID] != nil else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        logger.debug("SetFileDirParms: acknowledged (not persisted)")
        return .success()
    }

    private func handleGetServerMessage(_ payload: Data) async -> AFPServerResponse {
        // FPGetSrvrMsg request:
        // [0]: CommandCode (0x30)
        // [1]: Pad
        // [2-3]: Message type (0 = login, 1 = server)
        // [4-5]: Message bitmap

        guard payload.count >= 6 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let (messageType, bitmap): (UInt16, UInt16)
        do {
            (messageType, bitmap) = try payload.withParserSpan { input in
                _ = try UInt8(parsing: &input)  // Skip command code
                _ = try UInt8(parsing: &input)  // Skip pad
                let mtype = try UInt16(parsingBigEndian: &input)
                let bmp = try UInt16(parsingBigEndian: &input)
                return (mtype, bmp)
            }
        } catch {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        logger.debug("GetSrvrMsg: type=\(messageType) bitmap=0x\(String(format: "%04X", bitmap))")

        // Response format:
        // [0-1]: Message type
        // [2-3]: Bitmap
        // [4+]: Message (if bitmap bit 0 set) - UTF-8 offset + string

        var response = Data()
        response.append(contentsOf: messageType.bigEndianBytes)
        response.append(contentsOf: bitmap.bigEndianBytes)

        // If requesting message text (bit 0), return empty message
        if bitmap & 0x0001 != 0 {
            // For AFP 2.x, this is a Pascal string
            // Return empty string (length 0)
            response.append(0)  // Empty Pascal string
        }

        logger.debug("GetSrvrMsg response: \(response.count) bytes")
        return .success(response)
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
