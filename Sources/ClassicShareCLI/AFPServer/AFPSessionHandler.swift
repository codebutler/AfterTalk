// AFPSessionHandler.swift
// ClassicShareCLI
//
// Handles a single AFP client session, dispatching commands to handlers.

import Foundation
import AppleTalkCore
import Logging
import AFPProtocol
import Utilities

/// Handles a single AFP session (one connected client)
public actor AFPSessionHandler {
    private let logger = Logger(label: "com.classicshare.session")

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

        logger.debug("Session \(session.sessionID): AFP command 0x\(String(format: "%02X", code)) (\(afpCommandName(code)))")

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

        var reader = DataReader(data: payload)
        _ = try? reader.readUInt8()  // Skip command code

        guard let afpVersion = try? reader.readMacRomanPascalString(),
              let uamName = try? reader.readMacRomanPascalString() else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        logger.info("Login: version='\(afpVersion)' UAM='\(uamName)'")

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

        var reader = DataReader(data: payload)
        _ = try? reader.readUInt8()  // Command
        _ = try? reader.readUInt8()  // Pad

        guard let bitmap = try? reader.readUInt16(),
              let volumeName = try? reader.readMacRomanPascalString() else {
            return .error(AFPServerResultCode.paramErr.rawValue)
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

        // Get volume info
        let info = await volume.getVolumeInfo()

        // Return parameters in bitmap order
        if bitmap & 0x0001 != 0 {  // Attributes
            response.append(contentsOf: info.attributes.bigEndianBytes)
        }
        if bitmap & 0x0002 != 0 {  // Signature
            response.append(contentsOf: UInt16(1).bigEndianBytes)  // Non-flat volume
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

        var reader = DataReader(data: payload)
        _ = try? reader.readUInt8()  // Command
        _ = try? reader.readUInt8()  // Pad

        guard let volumeID = try? reader.readUInt16(),
              let directoryID = try? reader.readUInt32(),
              let fileBitmap = try? reader.readUInt16(),
              let dirBitmap = try? reader.readUInt16(),
              let reqCount = try? reader.readUInt16(),
              let startIndex = try? reader.readUInt16(),
              let _ = try? reader.readUInt16() else {  // MaxReplySize
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        // Parse pathname
        let pathType = (try? reader.readUInt8()) ?? 1
        let path = (try? reader.readMacRomanPascalString()) ?? ""

        logger.debug("Enumerate: vol=\(volumeID) dir=\(directoryID) path='\(path)' start=\(startIndex) count=\(reqCount)")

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
                // Entry length (includes the 2-byte length field)
                let entryLen = UInt16(entryData.count + 2)
                response.append(contentsOf: entryLen.bigEndianBytes)
                response.append(entryData)

                // Pad to even boundary
                if response.count % 2 != 0 {
                    response.append(0)
                }
            }

            return .success(response)

        } catch {
            logger.error("Enumerate failed: \(error)")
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

        var reader = DataReader(data: payload)
        _ = try? reader.readUInt8()  // Command
        _ = try? reader.readUInt8()  // Pad

        guard let volumeID = try? reader.readUInt16(),
              let directoryID = try? reader.readUInt32(),
              let fileBitmap = try? reader.readUInt16(),
              let dirBitmap = try? reader.readUInt16() else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let pathType = (try? reader.readUInt8()) ?? 1
        let path = (try? reader.readMacRomanPascalString()) ?? ""

        logger.debug("GetFileDirParams: vol=\(volumeID) dir=\(directoryID) path='\(path)'")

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
                dirBitmap: actualDirBitmap
            )
            response.append(entryData)

            return .success(response)

        } catch {
            logger.error("GetFileDirParams failed: \(error)")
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
        var reader = DataReader(data: payload.subdata(in: 12..<payload.count))
        let pathType = (try? reader.readUInt8()) ?? 1
        let path = (try? reader.readMacRomanPascalString()) ?? ""

        logger.debug("OpenFork: vol=\(volumeID) dir=\(directoryID) path='\(path)' rsrc=\(isResourceFork) mode=0x\(String(format: "%04X", accessMode))")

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

            // Build response
            var response = Data()
            response.append(contentsOf: bitmap.bigEndianBytes)
            response.append(contentsOf: forkRef.bigEndianBytes)

            // If bitmap requests fork length
            if bitmap & 0x0001 != 0 {  // Data fork length
                let length = await handle.getLength()
                response.append(contentsOf: UInt32(min(length, Int64(UInt32.max))).bigEndianBytes)
            }

            logger.debug("OpenFork: assigned ref=\(forkRef)")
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

        logger.debug("Read: ref=\(forkRef) offset=\(offset) count=\(reqCount)")

        guard let fork = openForks[forkRef] else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        do {
            let data = try await fork.handle.read(offset: offset, length: reqCount)

            if data.isEmpty && reqCount > 0 {
                return .error(AFPServerResultCode.eofErr.rawValue)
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

        var reader = DataReader(data: payload.subdata(in: 8..<payload.count))
        let pathType = (try? reader.readUInt8()) ?? 1
        let path = (try? reader.readMacRomanPascalString()) ?? ""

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

        var reader = DataReader(data: payload.subdata(in: 8..<payload.count))
        let pathType = (try? reader.readUInt8()) ?? 1
        let path = (try? reader.readMacRomanPascalString()) ?? ""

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

        var reader = DataReader(data: payload.subdata(in: 8..<payload.count))
        let pathType = (try? reader.readUInt8()) ?? 1
        let path = (try? reader.readMacRomanPascalString()) ?? ""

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

        var reader = DataReader(data: payload.subdata(in: 8..<payload.count))
        let pathType1 = (try? reader.readUInt8()) ?? 1
        let oldPath = (try? reader.readMacRomanPascalString()) ?? ""
        let pathType2 = (try? reader.readUInt8()) ?? 1
        let newName = (try? reader.readMacRomanPascalString()) ?? ""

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

    private func buildFileDirEntry(item: ServerFileInfo, fileBitmap: UInt16, dirBitmap: UInt16) -> Data {
        var entry = Data()

        // First byte indicates if it's a directory
        entry.append(item.isDirectory ? 0x80 : 0x00)
        entry.append(0x00)  // Pad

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

        // Store position for name offset
        var nameOffset: Int? = nil
        if bitmap & 0x0040 != 0 {  // Long name offset
            nameOffset = entry.count
            entry.append(contentsOf: UInt16(0).bigEndianBytes)  // Placeholder
        }

        if bitmap & 0x0100 != 0 {  // NodeID
            entry.append(contentsOf: item.nodeID.bigEndianBytes)
        }

        if item.isDirectory {
            if bitmap & 0x0200 != 0 {  // Offspring count
                entry.append(contentsOf: item.offspringCount.bigEndianBytes)
            }
        } else {
            if bitmap & 0x0200 != 0 {  // Data fork length
                entry.append(contentsOf: UInt32(min(item.dataForkLength, Int64(UInt32.max))).bigEndianBytes)
            }
            if bitmap & 0x0400 != 0 {  // Resource fork length
                entry.append(contentsOf: UInt32(min(item.resourceForkLength, Int64(UInt32.max))).bigEndianBytes)
            }
        }

        // Append name at end and update offset
        if let offsetPos = nameOffset {
            let actualOffset = UInt16(entry.count)
            entry[offsetPos] = UInt8((actualOffset >> 8) & 0xFF)
            entry[offsetPos + 1] = UInt8(actualOffset & 0xFF)

            // Name (Pascal string, MacRoman)
            let nameBytes = item.name.data(using: .macOSRoman) ?? item.name.data(using: .utf8) ?? Data()
            entry.append(UInt8(min(nameBytes.count, 31)))
            entry.append(nameBytes.prefix(31))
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
        case 0x10: return "GetSrvrParms"
        case 0x11: return "GetVolParms"
        case 0x12: return "Login"
        case 0x14: return "Logout"
        case 0x18: return "OpenVol"
        case 0x1A: return "OpenFork"
        case 0x1B: return "Read"
        case 0x1C: return "Rename"
        case 0x21: return "Write"
        case 0x22: return "GetFileDirParms"
        default: return "Unknown"
        }
    }
}
