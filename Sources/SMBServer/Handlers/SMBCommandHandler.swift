// SMBCommandHandler.swift
// SMBServer
//
// Main SMB2 command dispatcher and handler protocol

import Foundation
import Logging

/// Result of handling an SMB2 command
public struct SMBCommandResult: Sendable {
    /// Response header
    public let header: SMB2Header

    /// Encoded response body
    public let body: Data

    /// Optional async response (for compound requests)
    public let asyncId: UInt64?

    public init(header: SMB2Header, body: Data, asyncId: UInt64? = nil) {
        self.header = header
        self.body = body
        self.asyncId = asyncId
    }
}

/// Context for handling SMB2 commands
public struct SMBCommandContext: Sendable {
    /// The connection this command arrived on
    public let connection: SMBConnection

    /// Session ID from the request header (may be 0 if not yet authenticated)
    public let sessionId: UInt64

    /// Tree ID from the request header
    public let treeId: UInt32

    /// Logger
    public let logger: Logger

    public init(connection: SMBConnection, sessionId: UInt64, treeId: UInt32, logger: Logger) {
        self.connection = connection
        self.sessionId = sessionId
        self.treeId = treeId
        self.logger = logger
    }
}

/// Main command handler that dispatches to specific handlers
public actor SMBCommandHandler {
    private let sessionManager: SMBSessionManager
    private let logger: Logger

    /// Backend for file operations
    private var backend: SMBBackend?

    public init(sessionManager: SMBSessionManager, logger: Logger? = nil) {
        self.sessionManager = sessionManager
        self.logger = logger ?? Logger(label: "com.classicshare.smb.handler")
    }

    /// Set the backend for file operations
    public func setBackend(_ backend: SMBBackend) {
        self.backend = backend
    }

    /// Handle an incoming SMB2 message
    public func handleMessage(data: Data, connection: SMBConnection) async throws -> Data {
        let decoder = SMB2Decoder(data: data)
        let header = try decoder.decodeHeader()

        let remoteAddr = await connection.remoteAddress
        logger.debug("Received \(header.command) from \(remoteAddr)")

        let context = SMBCommandContext(
            connection: connection,
            sessionId: header.sessionId,
            treeId: header.treeId,
            logger: logger
        )

        let result: SMBCommandResult
        do {
            result = try await dispatchCommand(header: header, decoder: decoder, context: context)
        } catch let error as NTStatus {
            logger.debug("Command \(header.command) returned error: \(error)")
            result = buildErrorResponse(header: header, status: error, context: context)
        } catch {
            logger.error("Command handler error: \(error)")
            result = buildErrorResponse(header: header, status: .internalError, context: context)
        }

        // Encode the response
        let encoder = SMB2Encoder()
        encoder.encodeHeader(result.header)
        encoder.writeData(result.body)

        return encoder.finish()
    }

    /// Dispatch to the appropriate command handler
    private func dispatchCommand(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        switch header.command {
        case .negotiate:
            return try await handleNegotiate(header: header, decoder: decoder, context: context)

        case .sessionSetup:
            return try await handleSessionSetup(header: header, decoder: decoder, context: context)

        case .logoff:
            return try await handleLogoff(header: header, decoder: decoder, context: context)

        case .treeConnect:
            return try await handleTreeConnect(header: header, decoder: decoder, context: context)

        case .treeDisconnect:
            return try await handleTreeDisconnect(header: header, decoder: decoder, context: context)

        case .create:
            return try await handleCreate(header: header, decoder: decoder, context: context)

        case .close:
            return try await handleClose(header: header, decoder: decoder, context: context)

        case .flush:
            return try await handleFlush(header: header, decoder: decoder, context: context)

        case .read:
            return try await handleRead(header: header, decoder: decoder, context: context)

        case .write:
            return try await handleWrite(header: header, decoder: decoder, context: context)

        case .lock:
            throw NTStatus.notSupported

        case .ioctl:
            return try await handleIoctl(header: header, decoder: decoder, context: context)

        case .cancel:
            throw NTStatus.notSupported

        case .echo:
            return try await handleEcho(header: header, decoder: decoder, context: context)

        case .queryDirectory:
            return try await handleQueryDirectory(header: header, decoder: decoder, context: context)

        case .changeNotify:
            throw NTStatus.notSupported

        case .queryInfo:
            return try await handleQueryInfo(header: header, decoder: decoder, context: context)

        case .setInfo:
            return try await handleSetInfo(header: header, decoder: decoder, context: context)

        case .oplockBreak:
            throw NTStatus.notSupported

        case .serverToClientNotification:
            // Server-to-client only command, shouldn't be received by server
            throw NTStatus.invalidParameter
        }
    }

    /// Build an error response
    private func buildErrorResponse(
        header: SMB2Header,
        status: NTStatus,
        context: SMBCommandContext
    ) -> SMBCommandResult {
        var responseHeader = header
        responseHeader.flags.insert(.serverToRedir)
        responseHeader.status = status.rawValue
        responseHeader.credits = 1

        let encoder = SMB2Encoder()
        encoder.encodeErrorResponse(SMB2ErrorResponse())

        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    // MARK: - Command Handlers

    private func handleNegotiate(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeNegotiateRequest()

        logger.info("NEGOTIATE: dialects=\(request.dialects.map { $0.rawValue })")

        await context.connection.beginNegotiation()

        // Select the highest dialect we support (SMB 2.1 or 2.0.2)
        var selectedDialect: SMB2Dialect = .smb202
        for dialect in [SMB2Dialect.smb210, SMB2Dialect.smb202] {
            if request.dialects.contains(dialect) {
                selectedDialect = dialect
                break
            }
        }

        await context.connection.completeNegotiation(dialect: selectedDialect)

        // Build response
        var response = SMB2NegotiateResponse(
            securityMode: .signingEnabled,
            dialectRevision: selectedDialect,
            serverGuid: await sessionManager.serverGuid,
            capabilities: [],
            maxTransactSize: await context.connection.maxTransactSize,
            maxReadSize: await context.connection.maxReadSize,
            maxWriteSize: await context.connection.maxWriteSize,
            securityBuffer: Data()  // No SPNEGO, using guest auth
        )

        // Clear security buffer for guest mode
        response.securityBuffer = Data()

        var responseHeader = header
        responseHeader.flags = .serverToRedir
        responseHeader.status = NTStatus.success.rawValue
        responseHeader.credits = 1

        let encoder = SMB2Encoder()
        encoder.encodeNegotiateResponse(response)

        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    private func handleSessionSetup(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        let _ = try decoder.decodeSessionSetupRequest()

        logger.info("SESSION_SETUP: guest authentication")

        await context.connection.beginSessionSetup()

        // Create a guest session
        let session = await context.connection.createSession(flags: .isGuest)

        await context.connection.markAuthenticated()

        // Build response
        let response = SMB2SessionSetupResponse(sessionFlags: .isGuest, securityBuffer: Data())

        var responseHeader = header
        responseHeader.flags = .serverToRedir
        responseHeader.status = NTStatus.success.rawValue
        responseHeader.sessionId = await session.sessionId
        responseHeader.credits = 1

        let encoder = SMB2Encoder()
        encoder.encodeSessionSetupResponse(response)

        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    private func handleLogoff(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        let _ = try decoder.decodeLogoffRequest()

        logger.info("LOGOFF: session=\(header.sessionId)")

        // Remove the session
        _ = await context.connection.removeSession(header.sessionId)

        var responseHeader = header
        responseHeader.flags = .serverToRedir
        responseHeader.status = NTStatus.success.rawValue
        responseHeader.credits = 1

        let encoder = SMB2Encoder()
        encoder.encodeLogoffResponse(SMB2LogoffResponse())

        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    private func handleTreeConnect(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeTreeConnectRequest()

        // Parse the UNC path: \\server\share
        let shareName = parseShareName(from: request.path)
        logger.info("TREE_CONNECT: path=\(request.path) share=\(shareName)")

        guard let session = await context.connection.getSession(header.sessionId) else {
            throw NTStatus.userSessionDeleted
        }

        // Add tree connection
        let treeConnection = await session.addTreeConnection(shareName: shareName)

        let response = SMB2TreeConnectResponse(
            shareType: .disk,
            shareFlags: [],
            capabilities: [],
            maximalAccess: 0x001F01FF  // Full access
        )

        var responseHeader = header
        responseHeader.flags = .serverToRedir
        responseHeader.status = NTStatus.success.rawValue
        responseHeader.treeId = treeConnection.treeId
        responseHeader.credits = 1

        let encoder = SMB2Encoder()
        encoder.encodeTreeConnectResponse(response)

        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    private func handleTreeDisconnect(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        let _ = try decoder.decodeTreeDisconnectRequest()

        logger.info("TREE_DISCONNECT: tree=\(header.treeId)")

        if let session = await context.connection.getSession(header.sessionId) {
            _ = await session.removeTreeConnection(header.treeId)
        }

        var responseHeader = header
        responseHeader.flags = .serverToRedir
        responseHeader.status = NTStatus.success.rawValue
        responseHeader.credits = 1

        let encoder = SMB2Encoder()
        encoder.encodeTreeDisconnectResponse(SMB2TreeDisconnectResponse())

        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    private func handleCreate(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeCreateRequest()

        let fileName = request.name.isEmpty ? "" : request.name
        logger.info("CREATE: name=\(fileName) disposition=\(request.createDisposition)")

        guard let session = await context.connection.getSession(header.sessionId) else {
            throw NTStatus.userSessionDeleted
        }

        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }

        // Check if backend is available
        guard let backend = backend else {
            throw NTStatus.notSupported
        }

        // Determine if this should be a directory
        let isDirectoryRequest = (request.createOptions & 0x0001) != 0  // FILE_DIRECTORY_FILE

        // Get file info from backend
        let disposition = SMB2CreateDisposition(rawValue: request.createDisposition) ?? .open
        let fileInfo = try await backend.create(
            path: fileName,
            disposition: disposition,
            isDirectory: isDirectoryRequest,
            tree: tree
        )

        // Create open file handle
        let openFile = tree.addOpenFile(path: fileName, isDirectory: fileInfo.isDirectory)

        // Build response
        let response = SMB2CreateResponse(
            createAction: SMB2CreateAction.opened.rawValue,
            creationTime: fileInfo.creationTime,
            lastAccessTime: fileInfo.lastAccessTime,
            lastWriteTime: fileInfo.lastWriteTime,
            changeTime: fileInfo.changeTime,
            allocationSize: fileInfo.allocationSize,
            endOfFile: fileInfo.endOfFile,
            fileAttributes: fileInfo.fileAttributes,
            fileId: openFile.fileId
        )

        var responseHeader = header
        responseHeader.flags = .serverToRedir
        responseHeader.status = NTStatus.success.rawValue
        responseHeader.credits = 1

        let encoder = SMB2Encoder()
        encoder.encodeCreateResponse(response)

        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    private func handleClose(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeCloseRequest()

        logger.debug("CLOSE: fileId=\(request.fileId)")

        guard let session = await context.connection.getSession(header.sessionId) else {
            throw NTStatus.userSessionDeleted
        }

        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }

        // Remove the open file
        _ = tree.removeOpenFile(request.fileId)

        var responseHeader = header
        responseHeader.flags = .serverToRedir
        responseHeader.status = NTStatus.success.rawValue
        responseHeader.credits = 1

        let encoder = SMB2Encoder()
        encoder.encodeCloseResponse(SMB2CloseResponse())

        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    private func handleFlush(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        let _ = try decoder.decodeFlushRequest()

        var responseHeader = header
        responseHeader.flags = .serverToRedir
        responseHeader.status = NTStatus.success.rawValue
        responseHeader.credits = 1

        let encoder = SMB2Encoder()
        encoder.encodeFlushResponse(SMB2FlushResponse())

        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    private func handleRead(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeReadRequest()

        logger.debug("READ: offset=\(request.offset) length=\(request.length)")

        guard let session = await context.connection.getSession(header.sessionId) else {
            throw NTStatus.userSessionDeleted
        }

        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }

        guard let openFile = tree.getOpenFile(request.fileId) else {
            throw NTStatus.fileInvalidFileId
        }

        guard let backend = backend else {
            throw NTStatus.notSupported
        }

        let data = try await backend.read(
            path: openFile.path,
            offset: request.offset,
            length: request.length,
            tree: tree
        )

        let response = SMB2ReadResponse(data: data)

        var responseHeader = header
        responseHeader.flags = .serverToRedir
        responseHeader.status = NTStatus.success.rawValue
        responseHeader.credits = 1

        let encoder = SMB2Encoder()
        encoder.encodeReadResponse(response)

        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    private func handleWrite(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeWriteRequest()

        logger.debug("WRITE: offset=\(request.offset) length=\(request.length)")

        guard let session = await context.connection.getSession(header.sessionId) else {
            throw NTStatus.userSessionDeleted
        }

        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }

        guard let openFile = tree.getOpenFile(request.fileId) else {
            throw NTStatus.fileInvalidFileId
        }

        guard let backend = backend else {
            throw NTStatus.notSupported
        }

        let bytesWritten = try await backend.write(
            path: openFile.path,
            offset: request.offset,
            data: request.data,
            tree: tree
        )

        let response = SMB2WriteResponse(count: bytesWritten)

        var responseHeader = header
        responseHeader.flags = .serverToRedir
        responseHeader.status = NTStatus.success.rawValue
        responseHeader.credits = 1

        let encoder = SMB2Encoder()
        encoder.encodeWriteResponse(response)

        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    private func handleEcho(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        let _ = try decoder.decodeEchoRequest()

        var responseHeader = header
        responseHeader.flags = .serverToRedir
        responseHeader.status = NTStatus.success.rawValue
        responseHeader.credits = 1

        let encoder = SMB2Encoder()
        encoder.encodeEchoResponse(SMB2EchoResponse())

        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    private func handleQueryDirectory(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeQueryDirectoryRequest()

        logger.debug("QUERY_DIRECTORY: pattern=\(request.fileName) class=\(request.fileInformationClass) flags=\(request.flags) fileId=\(request.fileId)")

        guard let session = await context.connection.getSession(header.sessionId) else {
            throw NTStatus.userSessionDeleted
        }

        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }

        guard let openFile = tree.getOpenFile(request.fileId) else {
            throw NTStatus.fileInvalidFileId
        }

        guard let backend = backend else {
            throw NTStatus.notSupported
        }

        // Check if we need to restart the scan
        let restartScan = (request.flags & 0x01) != 0
        if restartScan {
            openFile.enumerationIndex = 0
            openFile.enumerationPattern = request.fileName
        }

        // Get directory entries from backend
        let entries = try await backend.queryDirectory(
            path: openFile.path,
            pattern: openFile.enumerationPattern ?? request.fileName,
            startIndex: openFile.enumerationIndex,
            maxEntries: 100,
            tree: tree
        )

        logger.debug("QUERY_DIRECTORY: path='\(openFile.path)' startIndex=\(openFile.enumerationIndex) entries=\(entries.count)")

        if entries.isEmpty {
            logger.debug("QUERY_DIRECTORY: returning noMoreFiles")
            throw NTStatus.noMoreFiles
        }

        // Update enumeration index
        openFile.enumerationIndex += entries.count

        // Encode directory entries
        let outputBuffer = encodeDirectoryEntries(
            entries: entries,
            infoClass: request.fileInformationClass,
            maxSize: request.outputBufferLength
        )

        let response = SMB2QueryDirectoryResponse(outputBuffer: outputBuffer)

        var responseHeader = header
        responseHeader.flags = .serverToRedir
        responseHeader.status = NTStatus.success.rawValue
        responseHeader.credits = 1

        let encoder = SMB2Encoder()
        encoder.encodeQueryDirectoryResponse(response)

        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    private func handleQueryInfo(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeQueryInfoRequest()

        logger.debug("QUERY_INFO: infoType=\(request.infoType) class=\(request.fileInfoClass)")

        guard let session = await context.connection.getSession(header.sessionId) else {
            throw NTStatus.userSessionDeleted
        }

        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }

        guard let openFile = tree.getOpenFile(request.fileId) else {
            throw NTStatus.fileInvalidFileId
        }

        guard let backend = backend else {
            throw NTStatus.notSupported
        }

        let outputBuffer: Data
        if request.infoType == SMB2InfoType.file.rawValue {
            // File information
            let fileInfo = try await backend.getFileInfo(path: openFile.path, tree: tree)
            outputBuffer = encodeFileInfo(
                fileInfo: fileInfo,
                infoClass: request.fileInfoClass
            )
        } else if request.infoType == SMB2InfoType.filesystem.rawValue {
            // Filesystem information
            outputBuffer = encodeFilesystemInfo(
                infoClass: request.fileInfoClass,
                tree: tree
            )
        } else {
            throw NTStatus.invalidInfoClass
        }

        let response = SMB2QueryInfoResponse(outputBuffer: outputBuffer)

        var responseHeader = header
        responseHeader.flags = .serverToRedir
        responseHeader.status = NTStatus.success.rawValue
        responseHeader.credits = 1

        let encoder = SMB2Encoder()
        encoder.encodeQueryInfoResponse(response)

        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    private func handleSetInfo(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeSetInfoRequest()

        logger.debug("SET_INFO: infoType=\(request.infoType) class=\(request.fileInfoClass)")

        // For now, acknowledge but don't actually do anything
        // A full implementation would handle rename, delete, timestamps, etc.

        var responseHeader = header
        responseHeader.flags = .serverToRedir
        responseHeader.status = NTStatus.success.rawValue
        responseHeader.credits = 1

        let encoder = SMB2Encoder()
        encoder.encodeSetInfoResponse(SMB2SetInfoResponse())

        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    private func handleIoctl(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeIoctlRequest()

        logger.debug("IOCTL: ctlCode=0x\(String(request.ctlCode, radix: 16))")

        // Most IOCTLs are not supported in our minimal implementation
        throw NTStatus.notSupported
    }

    // MARK: - Helpers

    private func parseShareName(from path: String) -> String {
        // Path is in UNC format: \\server\share
        let components = path.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .map(String.init)

        // Return the share name (second component after server)
        if components.count >= 2 {
            return components[1]
        }
        return path
    }

    private func encodeDirectoryEntries(
        entries: [SMBDirectoryEntry],
        infoClass: UInt8,
        maxSize: UInt32
    ) -> Data {
        let encoder = SMB2Encoder()
        var remainingSize = Int(maxSize)
        var previousEntryStart: Int? = nil

        for (index, entry) in entries.enumerated() {
            let entryStart = encoder.count

            // Encode based on info class
            encoder.encodeFileBothDirInfo(
                nextEntryOffset: 0,  // Will be patched for non-last entries
                fileIndex: UInt32(index),
                creationTime: entry.creationTime,
                lastAccessTime: entry.lastAccessTime,
                lastWriteTime: entry.lastWriteTime,
                changeTime: entry.changeTime,
                endOfFile: entry.endOfFile,
                allocationSize: entry.allocationSize,
                fileAttributes: entry.fileAttributes,
                eaSize: 0,
                fileId: entry.fileId,
                fileName: entry.fileName
            )

            let entrySize = encoder.count - entryStart

            // Check if we exceeded max size
            if entrySize > remainingSize {
                // Remove this entry and stop
                break
            }
            remainingSize -= entrySize

            // Pad to 8-byte boundary
            encoder.pad(to: 8)

            // Patch the previous entry's nextEntryOffset to point to this entry
            if let prevStart = previousEntryStart {
                let nextOffset = UInt32(entryStart - prevStart)
                encoder.patchUInt32(at: prevStart, value: nextOffset)
            }

            previousEntryStart = entryStart
        }

        return encoder.finish()
    }

    private func encodeFileInfo(fileInfo: SMBFileInfoResponse, infoClass: UInt8) -> Data {
        let encoder = SMB2Encoder()

        switch infoClass {
        case SMB2FileInfoClass.basicInformation.rawValue:
            encoder.encodeFileBasicInfo(
                creationTime: fileInfo.creationTime,
                lastAccessTime: fileInfo.lastAccessTime,
                lastWriteTime: fileInfo.lastWriteTime,
                changeTime: fileInfo.changeTime,
                fileAttributes: fileInfo.fileAttributes
            )

        case SMB2FileInfoClass.standardInformation.rawValue:
            encoder.encodeFileStandardInfo(
                allocationSize: fileInfo.allocationSize,
                endOfFile: fileInfo.endOfFile,
                numberOfLinks: 1,
                deletePending: false,
                isDirectory: fileInfo.isDirectory
            )

        case SMB2FileInfoClass.networkOpenInformation.rawValue:
            encoder.encodeFileNetworkOpenInfo(
                creationTime: fileInfo.creationTime,
                lastAccessTime: fileInfo.lastAccessTime,
                lastWriteTime: fileInfo.lastWriteTime,
                changeTime: fileInfo.changeTime,
                allocationSize: fileInfo.allocationSize,
                endOfFile: fileInfo.endOfFile,
                fileAttributes: fileInfo.fileAttributes
            )

        case SMB2FileInfoClass.allInformation.rawValue:
            encoder.encodeFileAllInfo(
                creationTime: fileInfo.creationTime,
                lastAccessTime: fileInfo.lastAccessTime,
                lastWriteTime: fileInfo.lastWriteTime,
                changeTime: fileInfo.changeTime,
                fileAttributes: fileInfo.fileAttributes,
                allocationSize: fileInfo.allocationSize,
                endOfFile: fileInfo.endOfFile,
                numberOfLinks: 1,
                deletePending: false,
                isDirectory: fileInfo.isDirectory,
                fileId: 0,
                eaSize: 0,
                accessFlags: 0x001F01FF,
                currentByteOffset: 0,
                mode: 0,
                alignmentRequirement: 0,
                fileName: fileInfo.fileName
            )

        default:
            // Return basic info as fallback
            encoder.encodeFileBasicInfo(
                creationTime: fileInfo.creationTime,
                lastAccessTime: fileInfo.lastAccessTime,
                lastWriteTime: fileInfo.lastWriteTime,
                changeTime: fileInfo.changeTime,
                fileAttributes: fileInfo.fileAttributes
            )
        }

        return encoder.finish()
    }

    private func encodeFilesystemInfo(infoClass: UInt8, tree: SMBTreeConnection) -> Data {
        let encoder = SMB2Encoder()

        switch infoClass {
        case SMB2FSInfoClass.volumeInformation.rawValue:
            encoder.encodeFSVolumeInfo(
                volumeCreationTime: SMB2NegotiateResponse.currentFileTime(),
                volumeSerialNumber: 0x12345678,
                supportsObjects: false,
                volumeLabel: tree.shareName
            )

        case SMB2FSInfoClass.sizeInformation.rawValue:
            // Report 100GB total, 50GB free
            encoder.encodeFSSizeInfo(
                totalAllocationUnits: 25_600_000,  // 100GB in 4K units
                availableAllocationUnits: 12_800_000,  // 50GB in 4K units
                sectorsPerAllocationUnit: 8,
                bytesPerSector: 512
            )

        case SMB2FSInfoClass.attributeInformation.rawValue:
            encoder.encodeFSAttributeInfo(
                fileSystemAttributes: 0x03,  // Case-sensitive + preserved
                maximumComponentNameLength: 255,
                fileSystemName: "ClassicShare"
            )

        case SMB2FSInfoClass.deviceInformation.rawValue:
            encoder.encodeFSDeviceInfo(
                deviceType: 0x07,  // FILE_DEVICE_DISK
                characteristics: 0x20  // FILE_DEVICE_IS_MOUNTED
            )

        default:
            // Return size info as fallback
            encoder.encodeFSSizeInfo(
                totalAllocationUnits: 25_600_000,
                availableAllocationUnits: 12_800_000,
                sectorsPerAllocationUnit: 8,
                bytesPerSector: 512
            )
        }

        return encoder.finish()
    }
}
