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

    /// File ID created/used by this command (for related operations in compound requests)
    public let fileId: SMB2FileId?

    /// Session ID created/used by this command (for related operations in compound requests)
    public let sessionId: UInt64?

    /// Tree ID created/used by this command (for related operations in compound requests)
    public let treeId: UInt32?

    /// If true, no response should be sent for this command (e.g., CANCEL per MS-SMB2 3.3.5.16)
    public let suppressResponse: Bool

    public init(
        header: SMB2Header,
        body: Data,
        asyncId: UInt64? = nil,
        fileId: SMB2FileId? = nil,
        sessionId: UInt64? = nil,
        treeId: UInt32? = nil,
        suppressResponse: Bool = false
    ) {
        self.header = header
        self.body = body
        self.asyncId = asyncId
        self.fileId = fileId
        self.sessionId = sessionId
        self.treeId = treeId
        self.suppressResponse = suppressResponse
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
    /// Maximum number of commands permitted in a single compound request
    public static let maxCompoundCommands: Int = 64

    private let sessionManager: SMBSessionManager
    private let logger: Logger
    private var authConfiguration: SMBAuthConfiguration

    /// Backend for file operations
    private var backend: SMBBackend?

    public init(
        sessionManager: SMBSessionManager,
        authConfiguration: SMBAuthConfiguration = .guest,
        logger: Logger? = nil
    ) {
        self.sessionManager = sessionManager
        self.authConfiguration = authConfiguration
        self.logger = logger ?? Logger(label: "com.codebutler.aftertalk.smb.handler")
    }

    /// Set the backend for file operations
    public func setBackend(_ backend: SMBBackend) {
        self.backend = backend
    }

    /// Update authentication configuration
    public func setAuthConfiguration(_ config: SMBAuthConfiguration) {
        self.authConfiguration = config
    }

    /// Close all backend resources associated with open files on a disconnecting connection
    public func cleanupConnection(_ connection: SMBConnection) async {
        let sessions = await connection.removeAllSessions()
        for session in sessions {
            await cleanupSession(session)
        }
    }

    private func cleanupSession(_ session: SMBSession) async {
        let sessionId = session.sessionId
        await session.markExpired()
        let trees = await session.removeAllTreeConnections()
        for tree in trees {
            await cleanupTree(tree, sessionId: sessionId)
        }
    }

    private func cleanupTree(_ tree: SMBTreeConnection, sessionId: UInt64) async {
        let openFiles = tree.removeAllOpenFiles()
        for openFile in openFiles {
            openFile.releaseAllLocks(forSession: sessionId)
            if !openFile.isPipe, let backend = backend {
                try? await backend.close(path: SMBPath(openFile.path), tree: tree)
            }
        }
    }

    /// Handle an incoming SMB message (SMB1 or SMB2), including compound requests
    public func handleMessage(data: Data, connection: SMBConnection) async throws -> Data {
        // Check if this is an SMB1 negotiate request
        if data.count >= 4 {
            let protocolId = data.withUnsafeBytes { ptr -> UInt32 in
                ptr.loadUnaligned(fromByteOffset: 0, as: UInt32.self)
            }

            if protocolId == SMB1_PROTOCOL_ID {
                return try await handleSMB1Negotiate(data: data, connection: connection)
            }
        }

        // Process all commands in the message (compound requests)
        var results: [SMBCommandResult] = []
        var offset = 0
        let remoteAddr = connection.remoteAddress

        // Track state for related operations in compound requests (MS-SMB2 3.3.5.2.7.2)
        var previousFileId: SMB2FileId? = nil
        var previousSessionId: UInt64? = nil
        var previousTreeId: UInt32? = nil
        var previousFailedStatus: NTStatus? = nil
        var commandCount = 0

        while offset < data.count {
            commandCount += 1
            guard commandCount <= Self.maxCompoundCommands else {
                throw NTStatus.invalidParameter
            }

            // Peek NextCommand to slice zero-copy without O(N^2) buffer duplication
            guard data.count - offset >= SMB2_HEADER_SIZE else {
                throw SMB2DecoderError.insufficientData(expected: SMB2_HEADER_SIZE, available: data.count - offset)
            }
            let rawNextCommand = data.withUnsafeBytes { ptr -> UInt32 in
                UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: offset + 20, as: UInt32.self))
            }

            let commandEnd: Int
            if rawNextCommand != 0 {
                // Per MS-SMB2 3.3.5.2.7: NextCommand must be >= 64, 8-byte aligned, and within message bounds
                guard rawNextCommand >= UInt32(SMB2_HEADER_SIZE),
                      (rawNextCommand % 8) == 0,
                      let nextOffset = Int(exactly: rawNextCommand),
                      nextOffset <= data.count - offset else {
                    throw NTStatus.invalidParameter
                }
                commandEnd = offset + nextOffset
            } else {
                commandEnd = data.count
            }

            let sliceStart = data.startIndex + offset
            let sliceEnd = data.startIndex + commandEnd
            let commandSlice = data[sliceStart..<sliceEnd]
            let decoder = SMB2Decoder(data: commandSlice)
            var header = try decoder.decodeHeader()

            let isRelated = header.flags.contains(.relatedOperations)
            logger.debug("Received \(header.command) from \(remoteAddr), messageId=\(header.messageId), sessionId=\(header.sessionId), treeId=\(header.treeId), nextCommand=\(header.nextCommand), related=\(isRelated)")

            // Per MS-SMB2 3.3.5.2.7.2: First command in compound MUST NOT have RELATED_OPERATIONS set
            if commandCount == 1 && isRelated {
                let ctx = SMBCommandContext(connection: connection, sessionId: header.sessionId, treeId: header.treeId, logger: logger)
                results.append(buildErrorResponse(header: header, status: .invalidParameter, context: ctx))
                previousFailedStatus = .invalidParameter
                if rawNextCommand == 0 { break }
                offset = commandEnd
                continue
            }

            // Inherit SessionId / TreeId for related compound commands
            if isRelated {
                if header.sessionId == UInt64.max, let prevSid = previousSessionId {
                    header.sessionId = prevSid
                }
                if header.treeId == UInt32.max, let prevTid = previousTreeId {
                    header.treeId = prevTid
                }
            } else {
                previousFailedStatus = nil
            }

            let context = SMBCommandContext(
                connection: connection,
                sessionId: header.sessionId,
                treeId: header.treeId,
                logger: logger
            )

            let result: SMBCommandResult
            if isRelated, let priorError = previousFailedStatus {
                // Per MS-SMB2 3.3.5.2.7.2: If prior related request failed, fail subsequent related requests
                result = buildErrorResponse(header: header, status: priorError, context: context)
            } else {
                do {
                    result = try await dispatchCommand(
                        header: header,
                        decoder: decoder,
                        context: context,
                        previousFileId: isRelated ? previousFileId : nil
                    )
                    if NTStatus(rawValue: result.header.status)?.isError == true {
                        previousFailedStatus = NTStatus(rawValue: result.header.status) ?? .unsuccessful
                    } else {
                        previousFailedStatus = nil
                    }
                } catch let error as NTStatus {
                    logger.debug("Command \(header.command) returned error: \(error)")
                    result = buildErrorResponse(header: header, status: error, context: context)
                    previousFailedStatus = error
                } catch is SMB2DecoderError {
                    result = buildErrorResponse(header: header, status: .invalidParameter, context: context)
                    previousFailedStatus = .invalidParameter
                } catch {
                    logger.error("Command handler error: \(error)")
                    result = buildErrorResponse(header: header, status: .internalError, context: context)
                    previousFailedStatus = .internalError
                }
            }

            // Track IDs for subsequent related commands
            if let fileId = result.fileId {
                previousFileId = fileId
            }
            if let sid = result.sessionId {
                previousSessionId = sid
            } else if header.sessionId != 0 && header.sessionId != UInt64.max {
                previousSessionId = header.sessionId
            }
            if let tid = result.treeId {
                previousTreeId = tid
            } else if header.treeId != 0 && header.treeId != UInt32.max {
                previousTreeId = header.treeId
            }

            results.append(result)

            if rawNextCommand != 0 {
                offset = commandEnd
            } else {
                break
            }
        }

        // Filter out suppressed responses (e.g., CANCEL per MS-SMB2 3.3.5.16)
        let respondableResults = results.filter { !$0.suppressResponse }
        if respondableResults.isEmpty {
            return Data()
        }

        if respondableResults.count == 1 {
            let encoder = SMB2Encoder()
            encoder.encodeHeader(respondableResults[0].header)
            encoder.writeData(respondableResults[0].body)
            return encoder.finish()
        }

        // Compound response: 8-byte aligned entries with NextCommand set on all but last
        var responseData = Data()
        for (index, result) in respondableResults.enumerated() {
            let encoder = SMB2Encoder()
            var responseHeader = result.header
            let bodySize = result.body.count

            if index < respondableResults.count - 1 {
                let responseSize = SMB2_HEADER_SIZE + bodySize
                let alignedSize = (responseSize + 7) & ~7
                responseHeader.nextCommand = UInt32(alignedSize)

                encoder.encodeHeader(responseHeader)
                encoder.writeData(result.body)

                var encodedResponse = encoder.finish()
                let padding = alignedSize - responseSize
                if padding > 0 {
                    encodedResponse.append(contentsOf: [UInt8](repeating: 0, count: padding))
                }
                responseData.append(encodedResponse)
            } else {
                responseHeader.nextCommand = 0
                encoder.encodeHeader(responseHeader)
                encoder.writeData(result.body)
                responseData.append(encoder.finish())
            }
        }

        return responseData
    }

    /// Dispatch to the appropriate command handler
    private func dispatchCommand(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext,
        previousFileId: SMB2FileId? = nil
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
            return try await handleClose(header: header, decoder: decoder, context: context, previousFileId: previousFileId)
        case .flush:
            return try await handleFlush(header: header, decoder: decoder, context: context, previousFileId: previousFileId)
        case .read:
            return try await handleRead(header: header, decoder: decoder, context: context, previousFileId: previousFileId)
        case .write:
            return try await handleWrite(header: header, decoder: decoder, context: context, previousFileId: previousFileId)
        case .lock:
            return try await handleLock(header: header, decoder: decoder, context: context, previousFileId: previousFileId)
        case .ioctl:
            return try await handleIoctl(header: header, decoder: decoder, context: context, previousFileId: previousFileId)
        case .cancel:
            return try await handleCancel(header: header, decoder: decoder, context: context)
        case .echo:
            return try await handleEcho(header: header, decoder: decoder, context: context)
        case .queryDirectory:
            return try await handleQueryDirectory(header: header, decoder: decoder, context: context, previousFileId: previousFileId)
        case .changeNotify:
            return try await handleChangeNotify(header: header, decoder: decoder, context: context, previousFileId: previousFileId)
        case .queryInfo:
            return try await handleQueryInfo(header: header, decoder: decoder, context: context, previousFileId: previousFileId)
        case .setInfo:
            return try await handleSetInfo(header: header, decoder: decoder, context: context, previousFileId: previousFileId)
        case .oplockBreak:
            return try await handleOplockBreak(header: header, decoder: decoder, context: context)
        case .serverToClientNotification:
            throw NTStatus.invalidParameter
        }
    }

    /// Require an active, authenticated (state == .valid) session
    private func requireValidSession(header: SMB2Header, connection: SMBConnection) async throws -> SMBSession {
        guard let session = await connection.getSession(header.sessionId) else {
            throw NTStatus.userSessionDeleted
        }
        guard await session.isValid else {
            throw NTStatus.userSessionDeleted
        }
        return session
    }

    /// Build a clean SMB2 error response (zeroes signature and clears request flags)
    private func buildErrorResponse(
        header: SMB2Header,
        status: NTStatus,
        context: SMBCommandContext
    ) -> SMBCommandResult {
        let responseHeader = SMB2Header.response(to: header, status: status, credits: 1)

        let encoder = SMB2Encoder()
        encoder.encodeErrorResponse(SMB2ErrorResponse())

        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    // MARK: - SMB1 Handling

    private func handleSMB1Negotiate(data: Data, connection: SMBConnection) async throws -> Data {
        guard data.count >= 36 else {
            throw SMB2DecoderError.insufficientData(expected: 36, available: data.count)
        }

        let command = data[data.startIndex + 4]
        guard command == 0x72 else {  // SMB_COM_NEGOTIATE
            throw NTStatus.invalidParameter
        }

        await connection.beginNegotiation()

        let selectedDialect = SMB2Dialect.wildcard
        let response = SMB2NegotiateResponse(
            securityMode: [],
            dialectRevision: selectedDialect,
            serverGuid: sessionManager.serverGuid,
            capabilities: [],
            maxTransactSize: connection.maxTransactSize,
            maxReadSize: connection.maxReadSize,
            maxWriteSize: connection.maxWriteSize,
            securityBuffer: Data()
        )

        var responseHeader = SMB2Header(command: .negotiate)
        responseHeader.flags = .serverToRedir
        responseHeader.status = NTStatus.success.rawValue
        responseHeader.messageId = 0
        responseHeader.credits = 1
        responseHeader.signature = (0, 0)

        let encoder = SMB2Encoder()
        encoder.encodeHeader(responseHeader)
        encoder.encodeNegotiateResponse(response)

        return encoder.finish()
    }

    // MARK: - Command Handlers

    private func handleNegotiate(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeNegotiateRequest()

        await context.connection.beginNegotiation()

        var selectedDialect: SMB2Dialect? = nil
        for dialect in [SMB2Dialect.smb302, SMB2Dialect.smb300, SMB2Dialect.smb210, SMB2Dialect.smb202] {
            if request.dialects.contains(dialect) {
                selectedDialect = dialect
                break
            }
        }
        guard let dialect = selectedDialect else {
            throw NTStatus.notSupported
        }

        // Do not claim signingEnabled unless SMB2 message signing is implemented and enforced
        let securityMode: SMB2SecurityMode = []
        let capabilities: SMB2Capabilities = []

        await context.connection.completeNegotiation(
            dialect: dialect,
            securityMode: securityMode,
            capabilities: capabilities
        )

        let response = SMB2NegotiateResponse(
            securityMode: securityMode,
            dialectRevision: dialect,
            serverGuid: sessionManager.serverGuid,
            capabilities: capabilities,
            maxTransactSize: context.connection.maxTransactSize,
            maxReadSize: context.connection.maxReadSize,
            maxWriteSize: context.connection.maxWriteSize,
            securityBuffer: Data()
        )

        let grantedCredits = max(UInt16(1), min(max(header.credits, 1), 64))
        let responseHeader = SMB2Header.response(to: header, status: .success, credits: grantedCredits)

        let encoder = SMB2Encoder()
        encoder.encodeNegotiateResponse(response)

        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    private func handleSessionSetup(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeSessionSetupRequest()
        let ntlmsspResult = parseNTLMSSP(data: request.securityBuffer)

        switch ntlmsspResult {
        case .negotiate(let isRawNTLMSSP):
            await context.connection.beginSessionSetup()

            // Create session in .inProgress state with a fresh CSPRNG server challenge
            let serverChallenge = NTLMAuth.generateServerChallenge()
            let session = await context.connection.createSession(
                flags: [],
                state: .inProgress,
                pendingChallenge: serverChallenge
            )

            let challengeToken = NTLMAuth.buildChallengeMessage(
                serverChallenge: serverChallenge,
                serverName: sessionManager.serverName
            )

            let securityBuffer: Data = isRawNTLMSSP
                ? challengeToken
                : wrapInSPNEGO(ntlmsspToken: challengeToken, isComplete: false)

            let response = SMB2SessionSetupResponse(sessionFlags: [], securityBuffer: securityBuffer)
            var responseHeader = SMB2Header.response(to: header, status: .moreProcessingRequired, credits: 1)
            responseHeader.sessionId = session.sessionId

            let encoder = SMB2Encoder()
            encoder.encodeSessionSetupResponse(response)
            return SMBCommandResult(
                header: responseHeader,
                body: encoder.finish(),
                sessionId: session.sessionId
            )

        case .auth(let isRawNTLMSSP, let ntlmPayload):
            guard let session = await context.connection.getSession(header.sessionId),
                  let challenge = await session.pendingChallenge else {
                throw NTStatus.logonFailure
            }

            let sessionFlags: SMB2SessionFlags
            let authenticatedUser: String?

            switch authConfiguration {
            case .credentials(let expectedUser, let expectedPass):
                guard let authMsg = NTLMAuth.parseAuthenticateMessage(ntlmPayload),
                      NTLMAuth.verifyNTLMv2(
                        message: authMsg,
                        serverChallenge: challenge,
                        expectedUsername: expectedUser,
                        expectedPassword: expectedPass
                      ) else {
                    _ = await context.connection.removeSession(header.sessionId)
                    await session.markExpired()
                    throw NTStatus.logonFailure
                }
                sessionFlags = []
                authenticatedUser = authMsg.username

            case .guest:
                sessionFlags = .isGuest
                authenticatedUser = NTLMAuth.parseAuthenticateMessage(ntlmPayload)?.username
            }

            await session.markValid(flags: sessionFlags, username: authenticatedUser)
            await context.connection.markAuthenticated()

            // Match client's framing (raw NTLMSSP gets empty buffer; SPNEGO gets accept-completed)
            let securityBuffer: Data = isRawNTLMSSP
                ? Data()
                : wrapInSPNEGO(ntlmsspToken: Data(), isComplete: true)

            let response = SMB2SessionSetupResponse(sessionFlags: sessionFlags, securityBuffer: securityBuffer)
            var responseHeader = SMB2Header.response(to: header, status: .success, credits: 1)
            responseHeader.sessionId = session.sessionId

            let encoder = SMB2Encoder()
            encoder.encodeSessionSetupResponse(response)
            return SMBCommandResult(
                header: responseHeader,
                body: encoder.finish(),
                sessionId: session.sessionId
            )

        case .unknown:
            // Only allow empty/guest SESSION_SETUP when explicitly running in guest mode
            guard case .guest = authConfiguration else {
                throw NTStatus.logonFailure
            }

            await context.connection.beginSessionSetup()
            let session = await context.connection.createSession(flags: .isGuest, state: .valid)
            await context.connection.markAuthenticated()

            let response = SMB2SessionSetupResponse(sessionFlags: .isGuest, securityBuffer: Data())
            var responseHeader = SMB2Header.response(to: header, status: .success, credits: 1)
            responseHeader.sessionId = session.sessionId

            let encoder = SMB2Encoder()
            encoder.encodeSessionSetupResponse(response)
            return SMBCommandResult(
                header: responseHeader,
                body: encoder.finish(),
                sessionId: session.sessionId
            )
        }
    }

    // MARK: - NTLMSSP Helpers

    private enum NTLMSSPMessageType {
        case negotiate(isRaw: Bool)
        case auth(isRaw: Bool, payload: Data)
        case unknown
    }

    private func parseNTLMSSP(data: Data) -> NTLMSSPMessageType {
        guard data.count >= 8 else { return .unknown }
        let sig = Data(NTLMAuth.signature)

        if data[data.startIndex] == 0x60 || data[data.startIndex] == 0xA0 || data[data.startIndex] == 0xA1 {
            if let range = data.range(of: sig) {
                let msgTypeOffset = range.upperBound
                if msgTypeOffset + 4 <= data.endIndex {
                    let msgType = data[msgTypeOffset]
                    switch msgType {
                    case 1: return .negotiate(isRaw: false)
                    case 3: return .auth(isRaw: false, payload: Data(data[range.lowerBound..<data.endIndex]))
                    default: return .unknown
                    }
                }
            }
        } else if data.prefix(8) == sig {
            if data.count >= 12 {
                let msgType = data[data.startIndex + 8]
                switch msgType {
                case 1: return .negotiate(isRaw: true)
                case 3: return .auth(isRaw: true, payload: data)
                default: return .unknown
                }
            }
        }

        return .unknown
    }

    private func wrapInSPNEGO(ntlmsspToken: Data, isComplete: Bool) -> Data {
        if ntlmsspToken.isEmpty && isComplete {
            return Data([
                0xA1, 0x07,
                0x30, 0x05,
                0xA0, 0x03,
                0x0A, 0x01, 0x00
            ])
        }

        let ntlmsspOID: [UInt8] = [0x06, 0x0A, 0x2B, 0x06, 0x01, 0x04, 0x01, 0x82, 0x37, 0x02, 0x02, 0x0A]
        let tokenLength = ntlmsspToken.count

        var responseToken = Data()
        responseToken.append(0xA2)
        appendASN1Length(to: &responseToken, length: tokenLength + 1 + asn1LengthSize(tokenLength))
        responseToken.append(0x04)
        appendASN1Length(to: &responseToken, length: tokenLength)
        responseToken.append(ntlmsspToken)

        var supportedMech = Data()
        supportedMech.append(0xA1)
        supportedMech.append(UInt8(ntlmsspOID.count))
        supportedMech.append(contentsOf: ntlmsspOID)

        let negResult: [UInt8] = [0xA0, 0x03, 0x0A, 0x01, 0x01]
        let sequenceContent = Data(negResult) + supportedMech + responseToken
        let sequenceLength = sequenceContent.count

        var spnego = Data()
        spnego.append(0xA1)
        appendASN1Length(to: &spnego, length: sequenceLength + 1 + asn1LengthSize(sequenceLength))
        spnego.append(0x30)
        appendASN1Length(to: &spnego, length: sequenceLength)
        spnego.append(sequenceContent)

        return spnego
    }

    private func asn1LengthSize(_ length: Int) -> Int {
        if length < 128 { return 1 }
        if length < 256 { return 2 }
        return 3
    }

    private func appendASN1Length(to data: inout Data, length: Int) {
        if length < 128 {
            data.append(UInt8(length))
        } else if length < 256 {
            data.append(0x81)
            data.append(UInt8(length))
        } else {
            data.append(0x82)
            data.append(UInt8((length >> 8) & 0xFF))
            data.append(UInt8(length & 0xFF))
        }
    }

    private func handleLogoff(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        _ = try decoder.decodeLogoffRequest()

        guard let session = await context.connection.removeSession(header.sessionId) else {
            throw NTStatus.userSessionDeleted
        }
        await cleanupSession(session)

        let responseHeader = SMB2Header.response(to: header, status: .success, credits: 1)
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
        let shareName = parseShareName(from: request.path)

        let session = try await requireValidSession(header: header, connection: context.connection)

        let isIPC = shareName.uppercased() == "IPC$"
        var canonicalShareName = shareName
        var readOnlyShare = false

        if !isIPC {
            guard !shareName.isEmpty else {
                throw NTStatus.badNetworkName
            }
            if let backend = backend {
                let shares = try await backend.listShares()
                guard let matched = shares.first(where: { $0.name.caseInsensitiveCompare(shareName) == .orderedSame }) else {
                    throw NTStatus.badNetworkName
                }
                canonicalShareName = matched.name
                readOnlyShare = await backend.isReadOnly
            }
        }

        let maximalAccess: UInt32 = readOnlyShare ? 0x001200A9 : 0x001F01FF
        let treeConnection = await session.addTreeConnection(
            shareName: canonicalShareName,
            shareType: isIPC ? .pipe : .disk,
            maximalAccess: maximalAccess
        )

        let shareFlags: SMB2ShareFlags = isIPC ? [] : [.manualCaching]
        let response = SMB2TreeConnectResponse(
            shareType: isIPC ? .pipe : .disk,
            shareFlags: shareFlags,
            capabilities: [],
            maximalAccess: maximalAccess
        )

        let grantedCredits = max(UInt16(1), min(max(header.credits, 1), 64))
        var responseHeader = SMB2Header.response(to: header, status: .success, credits: grantedCredits)
        responseHeader.treeId = treeConnection.treeId

        let encoder = SMB2Encoder()
        encoder.encodeTreeConnectResponse(response)
        return SMBCommandResult(
            header: responseHeader,
            body: encoder.finish(),
            treeId: treeConnection.treeId
        )
    }

    private func handleTreeDisconnect(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        _ = try decoder.decodeTreeDisconnectRequest()

        let session = try await requireValidSession(header: header, connection: context.connection)
        guard let tree = await session.removeTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }
        await cleanupTree(tree, sessionId: session.sessionId)

        let responseHeader = SMB2Header.response(to: header, status: .success, credits: 1)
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
        let fileName = request.name

        // Parse CREATE contexts if present
        var aaplRequest: AAPLServerQueryRequest?
        if request.createContextsLength > 0 && request.createContextsOffset > 0 {
            do {
                let contexts = try decoder.decodeCreateContexts(
                    contextOffset: request.createContextsOffset,
                    contextLength: request.createContextsLength
                )
                for ctx in contexts where ctx.name == SMB2_CREATE_TAG_AAPL {
                    aaplRequest = try decoder.decodeAAPLServerQuery(data: ctx.data)
                    break
                }
            } catch {
                logger.warning("Failed to parse CREATE contexts: \(error)")
            }
        }

        let session = try await requireValidSession(header: header, connection: context.connection)
        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }

        // IPC$ named pipes
        if tree.shareName.uppercased() == "IPC$" {
            let trimmedPipe = fileName.trimmingCharacters(in: CharacterSet(charactersIn: "\\"))
            if trimmedPipe.lowercased() == "srvsvc" {
                let openFile = tree.addOpenFile(
                    path: trimmedPipe,
                    isDirectory: false,
                    isPipe: true,
                    desiredAccess: request.desiredAccess
                )

                let response = SMB2CreateResponse(
                    createAction: SMB2CreateAction.opened.rawValue,
                    creationTime: 0,
                    lastAccessTime: 0,
                    lastWriteTime: 0,
                    changeTime: 0,
                    allocationSize: 4096,
                    endOfFile: 0,
                    fileAttributes: 0x80,
                    fileId: openFile.fileId
                )

                let responseHeader = SMB2Header.response(to: header, status: .success, credits: 1)
                let encoder = SMB2Encoder()
                encoder.encodeCreateResponse(response)
                return SMBCommandResult(header: responseHeader, body: encoder.finish(), fileId: openFile.fileId)
            }
            throw NTStatus.notSupported
        }

        guard let backend = backend else {
            throw NTStatus.notSupported
        }

        // Parse & validate path (rejects `.`, `..`, and NUL bytes)
        let validatedPath = try SMBPath.validated(fileName)
        let basePath = validatedPath.withoutStream
        let streamName = validatedPath.streamName

        // Enforce DesiredAccess & read-only mode
        let readOnly = await backend.isReadOnly
        let desiredMask = SMBAccessMask(rawValue: request.desiredAccess)
        let isWriteDesired = !desiredMask.intersection([.writeData, .appendData, .writeAttributes, .writeEA, .delete, .genericWrite, .genericAll]).isEmpty
        let disposition = SMB2CreateDisposition(rawValue: request.createDisposition) ?? .open
        let isDeleteOnClose = (request.createOptions & 0x1000) != 0

        if readOnly && (isWriteDesired || disposition != .open || isDeleteOnClose) {
            throw NTStatus.mediaWriteProtected
        }

        // Handle stream opens
        if let streamName = streamName {
            let isDirectoryRequest = (request.createOptions & 0x0001) != 0
            if isDirectoryRequest {
                throw NTStatus.invalidParameter
            }

            let fileInfo = try await backend.getFileInfo(path: basePath, tree: tree)
            if fileInfo.isDirectory {
                throw NTStatus.invalidParameter
            }

            // Match backend stream names formatted as ":\(streamName):$DATA" or exact streamName
            let streams = try await backend.getStreamInfo(path: basePath, tree: tree)
            let qualifiedName = ":\(streamName):$DATA"
            let matchedStream = streams.first {
                $0.name.caseInsensitiveCompare(qualifiedName) == .orderedSame ||
                $0.name.caseInsensitiveCompare(streamName) == .orderedSame
            }
            if matchedStream == nil && disposition == .open {
                throw NTStatus.objectNameNotFound
            }
            let streamSize = matchedStream?.size ?? 0
            let allocationSize = (streamSize + 4095) & ~4095

            let grantedOplock = grantOplockLevel(requested: request.requestedOplockLevel, isDirectory: false)
            let openFile = tree.addOpenFile(
                path: basePath.cacheKey,
                streamName: streamName,
                isDirectory: false,
                oplockLevel: grantedOplock,
                desiredAccess: request.desiredAccess == 0 ? 0x001F01FF : request.desiredAccess
            )

            var response = SMB2CreateResponse(
                createAction: matchedStream == nil ? SMB2CreateAction.created.rawValue : SMB2CreateAction.opened.rawValue,
                creationTime: fileInfo.creationTime,
                lastAccessTime: fileInfo.lastAccessTime,
                lastWriteTime: fileInfo.lastWriteTime,
                changeTime: fileInfo.changeTime,
                allocationSize: allocationSize,
                endOfFile: streamSize,
                fileAttributes: fileInfo.fileAttributes,
                fileId: openFile.fileId
            )
            response.oplockLevel = grantedOplock

            let responseHeader = SMB2Header.response(to: header, status: .success, credits: 1)
            let encoder = SMB2Encoder()
            encoder.encodeCreateResponse(response)
            return SMBCommandResult(header: responseHeader, body: encoder.finish(), fileId: openFile.fileId)
        }

        let isDirectoryRequest = (request.createOptions & 0x0001) != 0
        let isNonDirectoryRequest = (request.createOptions & 0x0040) != 0

        let existedBefore: Bool
        if disposition == .openIf || disposition == .overwriteIf || disposition == .supersede {
            existedBefore = (try? await backend.getFileInfo(path: basePath, tree: tree)) != nil
        } else {
            existedBefore = (disposition == .open || disposition == .overwrite)
        }

        let fileInfo = try await backend.create(
            path: basePath,
            disposition: disposition,
            isDirectory: isDirectoryRequest,
            tree: tree
        )

        if isDirectoryRequest && !fileInfo.isDirectory {
            throw NTStatus.notADirectory
        }
        if isNonDirectoryRequest && fileInfo.isDirectory {
            throw NTStatus.fileIsADirectory
        }

        let createAction: SMB2CreateAction
        switch disposition {
        case .open: createAction = .opened
        case .create: createAction = .created
        case .openIf: createAction = existedBefore ? .opened : .created
        case .overwrite: createAction = .overwritten
        case .overwriteIf: createAction = existedBefore ? .overwritten : .created
        case .supersede: createAction = existedBefore ? .superseded : .created
        }

        let grantedOplock = grantOplockLevel(requested: request.requestedOplockLevel, isDirectory: fileInfo.isDirectory)
        let openFile = tree.addOpenFile(
            path: basePath.cacheKey,
            isDirectory: fileInfo.isDirectory,
            oplockLevel: grantedOplock,
            desiredAccess: request.desiredAccess == 0 ? 0x001F01FF : request.desiredAccess
        )
        if isDeleteOnClose {
            openFile.deleteOnClose = true
        }

        var response = SMB2CreateResponse(
            createAction: createAction.rawValue,
            creationTime: fileInfo.creationTime,
            lastAccessTime: fileInfo.lastAccessTime,
            lastWriteTime: fileInfo.lastWriteTime,
            changeTime: fileInfo.changeTime,
            allocationSize: fileInfo.allocationSize,
            endOfFile: fileInfo.endOfFile,
            fileAttributes: fileInfo.fileAttributes,
            fileId: openFile.fileId
        )
        response.oplockLevel = grantedOplock

        var aaplResponseData: Data?
        if let aaplReq = aaplRequest {
            let serverCaps: AAPLServerCaps = [.supportsReadDirAttr, .supportsOSXCopyfile, .unixBased]
            let volumeCaps: AAPLVolumeCaps = []

            var aaplResponse = AAPLServerQueryResponse(replyBitmap: aaplReq.requestBitmap)
            if aaplReq.requestBitmap.contains(.serverCaps) {
                aaplResponse.serverCapabilities = serverCaps
            }
            if aaplReq.requestBitmap.contains(.volumeCaps) {
                aaplResponse.volumeCapabilities = volumeCaps
            }
            if aaplReq.requestBitmap.contains(.modelInfo) {
                aaplResponse.modelString = "AfterTalk"
            }

            await context.connection.setAAPLNegotiated(
                serverCaps: serverCaps,
                clientCaps: aaplReq.clientCapabilities
            )

            let responseEncoder = SMB2Encoder()
            aaplResponseData = responseEncoder.encodeAAPLServerQueryResponse(aaplResponse)
        }

        let responseHeader = SMB2Header.response(to: header, status: .success, credits: 1)
        let encoder = SMB2Encoder()

        if let aaplData = aaplResponseData {
            var aaplContext = SMB2CreateContext(name: SMB2_CREATE_TAG_AAPL, data: aaplData)
            aaplContext.next = 0

            let responseBodySize = 88
            let paddedSize = (responseBodySize + 7) & ~7
            let contextOffset = UInt32(SMB2_HEADER_SIZE + paddedSize)

            let contextEncoder = SMB2Encoder()
            contextEncoder.encodeCreateContext(aaplContext)
            let contextData = contextEncoder.finish()

            response.createContextsOffset = contextOffset
            response.createContextsLength = UInt32(contextData.count)

            encoder.encodeCreateResponse(response)
            encoder.pad(to: 8)
            encoder.writeData(contextData)
        } else {
            encoder.encodeCreateResponse(response)
        }

        return SMBCommandResult(header: responseHeader, body: encoder.finish(), fileId: openFile.fileId)
    }

    /// Compute granted oplock level per MS-SMB2 3.3.5.9 (never grant oplocks on directories or unnegotiated leases)
    private func grantOplockLevel(requested: UInt8, isDirectory: Bool) -> UInt8 {
        guard !isDirectory else { return SMB2OplockLevel.none.rawValue }
        if requested == SMB2OplockLevel.lease.rawValue {
            // Lease requests without lease context response must fall back to NONE
            return SMB2OplockLevel.none.rawValue
        }
        return min(requested, SMB2OplockLevel.levelII.rawValue)
    }

    private func handleClose(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext,
        previousFileId: SMB2FileId? = nil
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeCloseRequest()
        let fileId = (request.fileId == .invalid && previousFileId != nil) ? previousFileId! : request.fileId

        let session = try await requireValidSession(header: header, connection: context.connection)
        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }

        guard let openFile = tree.removeOpenFile(fileId) else {
            throw NTStatus.fileClosed
        }

        openFile.releaseAllLocks(forSession: session.sessionId)

        var closeResponse = SMB2CloseResponse()
        let wantPostQuery = (request.flags & 0x0001) != 0

        if !openFile.isPipe, let backend = backend {
            let smbPath = SMBPath(openFile.path)

            if wantPostQuery, let info = try? await backend.getFileInfo(path: smbPath, tree: tree) {
                closeResponse.flags = 0x0001
                closeResponse.creationTime = info.creationTime
                closeResponse.lastAccessTime = info.lastAccessTime
                closeResponse.lastWriteTime = info.lastWriteTime
                closeResponse.changeTime = info.changeTime
                closeResponse.allocationSize = info.allocationSize
                closeResponse.endOfFile = info.endOfFile
                closeResponse.fileAttributes = info.fileAttributes
            }

            try? await backend.close(path: smbPath, tree: tree)

            if openFile.deleteOnClose {
                do {
                    try await backend.delete(path: smbPath, tree: tree)
                } catch {
                    logger.warning("CLOSE: Failed to delete on close '\(openFile.path)': \(error)")
                }
            }
        }

        let responseHeader = SMB2Header.response(to: header, status: .success, credits: 1)
        let encoder = SMB2Encoder()
        encoder.encodeCloseResponse(closeResponse)
        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    private func handleFlush(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext,
        previousFileId: SMB2FileId? = nil
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeFlushRequest()
        let fileId = (request.fileId == .invalid && previousFileId != nil) ? previousFileId! : request.fileId

        let session = try await requireValidSession(header: header, connection: context.connection)
        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }
        guard tree.getOpenFile(fileId) != nil else {
            throw NTStatus.fileClosed
        }

        let responseHeader = SMB2Header.response(to: header, status: .success, credits: 1)
        let encoder = SMB2Encoder()
        encoder.encodeFlushResponse(SMB2FlushResponse())
        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    private func handleRead(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext,
        previousFileId: SMB2FileId? = nil
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeReadRequest()
        let fileId = (request.fileId == .invalid && previousFileId != nil) ? previousFileId! : request.fileId

        let session = try await requireValidSession(header: header, connection: context.connection)
        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }
        guard let openFile = tree.getOpenFile(fileId) else {
            throw NTStatus.fileClosed
        }

        if openFile.isPipe {
            guard let pipeData = openFile.pipeData, !pipeData.isEmpty else {
                throw NTStatus.pipeEmpty
            }

            let maxLen = request.length == 0 ? pipeData.count : min(Int(clamping: request.length), pipeData.count)
            let chunk = Data(pipeData.prefix(maxLen))
            let remaining = pipeData.count - maxLen
            openFile.pipeData = remaining > 0 ? Data(pipeData.dropFirst(maxLen)) : nil

            var response = SMB2ReadResponse(data: chunk)
            response.dataRemaining = UInt32(remaining)

            let responseHeader = SMB2Header.response(to: header, status: .success, credits: 1)
            let encoder = SMB2Encoder()
            encoder.encodeReadResponse(response)
            return SMBCommandResult(header: responseHeader, body: encoder.finish())
        }

        // Enforce byte-range lock checks
        guard openFile.canRead(offset: request.offset, length: UInt64(request.length), sessionId: session.sessionId) else {
            throw NTStatus.fileLockConflict
        }

        guard let backend = backend else {
            throw NTStatus.notSupported
        }

        let clampedLength = min(request.length, context.connection.maxReadSize)
        let data: Data
        if let streamName = openFile.streamName {
            data = try await backend.readStream(
                path: SMBPath(openFile.path),
                streamName: streamName,
                offset: request.offset,
                length: clampedLength,
                tree: tree
            )
        } else {
            data = try await backend.read(
                path: SMBPath(openFile.path),
                offset: request.offset,
                length: clampedLength,
                tree: tree
            )
        }

        if data.isEmpty {
            throw NTStatus.endOfFile
        }

        let response = SMB2ReadResponse(data: data)
        let responseHeader = SMB2Header.response(to: header, status: .success, credits: 1)
        let encoder = SMB2Encoder()
        encoder.encodeReadResponse(response)
        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    private func handleWrite(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext,
        previousFileId: SMB2FileId? = nil
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeWriteRequest()
        let fileId = (request.fileId == .invalid && previousFileId != nil) ? previousFileId! : request.fileId

        let session = try await requireValidSession(header: header, connection: context.connection)
        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }
        guard let openFile = tree.getOpenFile(fileId) else {
            throw NTStatus.fileClosed
        }

        if openFile.isPipe {
            let rpcResponse = try await handleSRVSvcRPC(requestData: request.data)
            openFile.pipeData = rpcResponse

            let response = SMB2WriteResponse(count: UInt32(request.data.count))
            let responseHeader = SMB2Header.response(to: header, status: .success, credits: 1)
            let encoder = SMB2Encoder()
            encoder.encodeWriteResponse(response)
            return SMBCommandResult(header: responseHeader, body: encoder.finish())
        }

        guard let backend = backend else {
            throw NTStatus.notSupported
        }
        if await backend.isReadOnly {
            throw NTStatus.mediaWriteProtected
        }

        // Enforce byte-range lock checks
        guard openFile.canWrite(offset: request.offset, length: UInt64(request.data.count), sessionId: session.sessionId) else {
            throw NTStatus.fileLockConflict
        }

        let bytesWritten: UInt32
        if let streamName = openFile.streamName {
            bytesWritten = try await backend.writeStream(
                path: SMBPath(openFile.path),
                streamName: streamName,
                offset: request.offset,
                data: request.data,
                tree: tree
            )
        } else {
            bytesWritten = try await backend.write(
                path: SMBPath(openFile.path),
                offset: request.offset,
                data: request.data,
                tree: tree
            )
        }

        let response = SMB2WriteResponse(count: bytesWritten)
        let responseHeader = SMB2Header.response(to: header, status: .success, credits: 1)
        let encoder = SMB2Encoder()
        encoder.encodeWriteResponse(response)
        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    // MARK: - Unified DCE/RPC (srvsvc) Handler

    /// Unified DCE/RPC handler used by both WRITE+READ and FSCTL_PIPE_TRANSACT
    private func handleSRVSvcRPC(requestData: Data) async throws -> Data {
        guard requestData.count >= 16 else {
            throw NTStatus.invalidParameter
        }
        let rpcPacketType = requestData[requestData.startIndex + 2]
        switch rpcPacketType {
        case 0x0B: // Bind
            return buildDCERPCBindAck(requestData: requestData)
        case 0x00: // Request
            let shares: [SMBShareInfo]
            if let backend = backend {
                shares = try await backend.listShares()
            } else {
                shares = []
            }
            return buildSRVSvcResponse(shares: shares, requestData: requestData)
        default:
            throw NTStatus.notSupported
        }
    }

    /// Build a DCE/RPC Bind_Ack response supporting multi-context Bind requests per [MS-RPCE]
    private func buildDCERPCBindAck(requestData: Data) -> Data {
        var callId: UInt32 = 1
        if requestData.count >= 16 {
            callId = requestData.withUnsafeBytes { ptr -> UInt32 in
                UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 12, as: UInt32.self))
            }
        }

        // Parse requested presentation contexts (offset 24: p_context_list_t.n_context_elem)
        // NDR 2.0 transfer syntax UUID: 8a885d04-1ceb-11c9-9fe8-08002b104860
        let ndr2UUID: [UInt8] = [
            0x04, 0x5d, 0x88, 0x8a, 0xeb, 0x1c, 0xc9, 0x11,
            0x9f, 0xe8, 0x08, 0x00, 0x2b, 0x10, 0x48, 0x60
        ]

        var contextResults: [(accepted: Bool, syntax: [UInt8], version: UInt32)] = []
        if requestData.count >= 28 {
            let numContexts = Int(requestData[requestData.startIndex + 24])
            var cursor = 28
            for _ in 0..<min(numContexts, 16) {
                guard cursor + 4 <= requestData.count else { break }
                let numTransferSyntaxes = Int(requestData[requestData.startIndex + cursor + 2])
                cursor += 4
                // Skip abstract syntax (16B UUID + 4B version = 20 bytes)
                guard cursor + 20 <= requestData.count else { break }
                cursor += 20
                var acceptedNDR = false
                for _ in 0..<numTransferSyntaxes {
                    guard cursor + 20 <= requestData.count else { break }
                    let uuidStart = requestData.startIndex + cursor
                    let uuidBytes = Array(requestData[uuidStart..<(uuidStart + 16)])
                    if uuidBytes == ndr2UUID {
                        acceptedNDR = true
                    }
                    cursor += 20
                }
                contextResults.append((accepted: acceptedNDR, syntax: ndr2UUID, version: 2))
            }
        }
        if contextResults.isEmpty {
            contextResults.append((accepted: true, syntax: ndr2UUID, version: 2))
        }

        var response = Data()
        response.append(0x05)  // Version 5
        response.append(0x00)  // Version minor 0
        response.append(0x0C)  // Bind_Ack
        response.append(0x03)  // Flags: first + last fragment
        response.append(contentsOf: [0x10, 0x00, 0x00, 0x00]) // Little-endian NDR

        let fragLengthOffset = response.count
        response.append(contentsOf: [0x00, 0x00]) // Frag length placeholder
        response.append(contentsOf: [0x00, 0x00]) // Auth length
        response.append(contentsOf: withUnsafeBytes(of: callId.littleEndian) { Array($0) })

        response.append(contentsOf: withUnsafeBytes(of: UInt16(4280).littleEndian) { Array($0) })
        response.append(contentsOf: withUnsafeBytes(of: UInt16(4280).littleEndian) { Array($0) })
        response.append(contentsOf: [0x01, 0x00, 0x00, 0x00]) // Association group

        let portString = "\\PIPE\\srvsvc\0"
        let portData = portString.data(using: .ascii) ?? Data()
        response.append(contentsOf: withUnsafeBytes(of: UInt16(portData.count).littleEndian) { Array($0) })
        response.append(portData)
        while response.count % 4 != 0 { response.append(0x00) }

        // Number of results
        response.append(UInt8(contextResults.count))
        response.append(contentsOf: [0x00, 0x00, 0x00])

        for item in contextResults {
            if item.accepted {
                response.append(contentsOf: [0x00, 0x00]) // acceptance
                response.append(contentsOf: [0x00, 0x00]) // reason: not specified
                response.append(contentsOf: item.syntax)
                response.append(contentsOf: withUnsafeBytes(of: item.version.littleEndian) { Array($0) })
            } else {
                response.append(contentsOf: [0x02, 0x00]) // provider_rejection
                response.append(contentsOf: [0x02, 0x00]) // proposed_transfer_syntaxes_not_supported
                response.append(contentsOf: [UInt8](repeating: 0, count: 20))
            }
        }

        let fragLength = UInt16(response.count)
        response[fragLengthOffset] = UInt8(fragLength & 0xFF)
        response[fragLengthOffset + 1] = UInt8((fragLength >> 8) & 0xFF)
        return response
    }

    /// Build a DCE/RPC srvsvc response (supports opnum 15 NetShareEnumAll levels 0 & 1)
    private func buildSRVSvcResponse(shares: [SMBShareInfo], requestData: Data) -> Data {
        var callId: UInt32 = 1
        var opnum: UInt16 = 15
        if requestData.count >= 24 {
            callId = requestData.withUnsafeBytes { ptr -> UInt32 in
                UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 12, as: UInt32.self))
            }
            opnum = requestData.withUnsafeBytes { ptr -> UInt16 in
                UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: 22, as: UInt16.self))
            }
        }

        // Only opnum 15 (NetShareEnumAll) is implemented; return DCE/RPC Fault (nca_op_rng_error) otherwise
        if opnum != 15 {
            var fault = Data()
            fault.append(contentsOf: [0x05, 0x00, 0x03, 0x03]) // v5.0 Fault, first+last
            fault.append(contentsOf: [0x10, 0x00, 0x00, 0x00])
            fault.append(contentsOf: withUnsafeBytes(of: UInt16(32).littleEndian) { Array($0) })
            fault.append(contentsOf: [0x00, 0x00])
            fault.append(contentsOf: withUnsafeBytes(of: callId.littleEndian) { Array($0) })
            fault.append(contentsOf: withUnsafeBytes(of: UInt32(0).littleEndian) { Array($0) }) // alloc hint
            fault.append(contentsOf: [0x00, 0x00, 0x00, 0x00]) // ctx + cancel
            fault.append(contentsOf: withUnsafeBytes(of: UInt32(0x1C010002).littleEndian) { Array($0) }) // nca_op_rng_error
            fault.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
            return fault
        }

        // Parse requested Level from NetShareEnumAll stub if present (after ServerUnc conformant string)
        var requestedLevel: UInt32 = 1
        if requestData.count >= 28 {
            var cursor = 24
            let serverPtr = requestData.withUnsafeBytes { ptr -> UInt32 in
                UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: cursor, as: UInt32.self))
            }
            cursor += 4
            if serverPtr != 0 && cursor + 12 <= requestData.count {
                let actualCount = Int(requestData.withUnsafeBytes { ptr -> UInt32 in
                    UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: cursor + 8, as: UInt32.self))
                })
                cursor += 12 + actualCount * 2
                cursor = (cursor + 3) & ~3
            }
            if cursor + 4 <= requestData.count {
                let lvl = requestData.withUnsafeBytes { ptr -> UInt32 in
                    UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: cursor, as: UInt32.self))
                }
                if lvl == 0 || lvl == 1 {
                    requestedLevel = lvl
                }
            }
        }

        var response = Data()
        response.append(0x05)  // Version 5
        response.append(0x00)  // Version minor 0
        response.append(0x02)  // Response
        response.append(0x03)  // Flags: first + last fragment
        response.append(contentsOf: [0x10, 0x00, 0x00, 0x00])

        let fragLengthOffset = response.count
        response.append(contentsOf: [0x00, 0x00])
        response.append(contentsOf: [0x00, 0x00])
        response.append(contentsOf: withUnsafeBytes(of: callId.littleEndian) { Array($0) })

        let allocHintOffset = response.count
        response.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
        response.append(contentsOf: [0x00, 0x00])
        response.append(contentsOf: [0x00, 0x00])

        let stubStart = response.count

        // InfoStruct: Level + SwitchValue + Container pointer
        response.append(contentsOf: withUnsafeBytes(of: requestedLevel.littleEndian) { Array($0) })
        response.append(contentsOf: withUnsafeBytes(of: requestedLevel.littleEndian) { Array($0) })
        response.append(contentsOf: withUnsafeBytes(of: UInt32(0x00020000).littleEndian) { Array($0) })

        let shareCount = UInt32(shares.count)
        response.append(contentsOf: withUnsafeBytes(of: shareCount.littleEndian) { Array($0) })

        if shares.isEmpty {
            response.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
        } else {
            response.append(contentsOf: withUnsafeBytes(of: UInt32(0x00020004).littleEndian) { Array($0) })
            response.append(contentsOf: withUnsafeBytes(of: shareCount.littleEndian) { Array($0) })

            for (index, share) in shares.enumerated() {
                response.append(contentsOf: withUnsafeBytes(of: UInt32(0x00020008 + UInt32(index) * 8).littleEndian) { Array($0) })
                if requestedLevel == 1 {
                    let stype: UInt32
                    switch share.type {
                    case .disk: stype = 0x00000000      // STYPE_DISKTREE
                    case .print: stype = 0x00000001     // STYPE_PRINTQ
                    case .pipe: stype = 0x80000003      // STYPE_IPC | STYPE_SPECIAL
                    }
                    response.append(contentsOf: withUnsafeBytes(of: stype.littleEndian) { Array($0) })
                    response.append(contentsOf: withUnsafeBytes(of: UInt32(0x0002000C + UInt32(index) * 8).littleEndian) { Array($0) })
                }
            }

            for share in shares {
                appendNDRUTF16String(share.name, to: &response)
                if requestedLevel == 1 {
                    appendNDRUTF16String(share.remark ?? "", to: &response)
                }
            }
        }

        response.append(contentsOf: withUnsafeBytes(of: shareCount.littleEndian) { Array($0) })
        response.append(contentsOf: [0x00, 0x00, 0x00, 0x00]) // ResumeHandle NULL
        response.append(contentsOf: [0x00, 0x00, 0x00, 0x00]) // ERROR_SUCCESS

        let fragLength = UInt16(clamping: response.count)
        response[fragLengthOffset] = UInt8(fragLength & 0xFF)
        response[fragLengthOffset + 1] = UInt8((fragLength >> 8) & 0xFF)

        let stubSize = UInt32(response.count - stubStart)
        let stubBytes = withUnsafeBytes(of: stubSize.littleEndian) { Array($0) }
        for i in 0..<4 { response[allocHintOffset + i] = stubBytes[i] }

        return response
    }

    /// Encode a null-terminated UTF-16LE conformant varying string using UTF-16 code unit count (not Character count!)
    private func appendNDRUTF16String(_ string: String, to buffer: inout Data) {
        let codeUnitCount = UInt32(string.utf16.count + 1)
        buffer.append(contentsOf: withUnsafeBytes(of: codeUnitCount.littleEndian) { Array($0) }) // MaxCount
        buffer.append(contentsOf: withUnsafeBytes(of: UInt32(0).littleEndian) { Array($0) })     // Offset
        buffer.append(contentsOf: withUnsafeBytes(of: codeUnitCount.littleEndian) { Array($0) }) // ActualCount
        for unit in string.utf16 {
            buffer.append(UInt8(unit & 0xFF))
            buffer.append(UInt8((unit >> 8) & 0xFF))
        }
        buffer.append(contentsOf: [0x00, 0x00]) // NUL terminator
        while buffer.count % 4 != 0 {
            buffer.append(0x00)
        }
    }

    private func handleLock(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext,
        previousFileId: SMB2FileId? = nil
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeLockRequest()
        let fileId = (request.fileId == .invalid && previousFileId != nil) ? previousFileId! : request.fileId

        let session = try await requireValidSession(header: header, connection: context.connection)
        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }
        guard let openFile = tree.getOpenFile(fileId) else {
            throw NTStatus.fileClosed
        }

        // Track acquired locks in this request so we roll back cleanly on partial failure
        var acquiredInThisRequest: [ByteRangeLock] = []

        do {
            for lockElement in request.locks {
                let isUnlock = lockElement.flags.contains(.unlock)
                let isShared = lockElement.flags.contains(.sharedLock)

                if isUnlock {
                    let released = openFile.releaseLock(
                        offset: lockElement.offset,
                        length: lockElement.length,
                        sessionId: session.sessionId
                    )
                    if !released {
                        throw NTStatus.rangeNotLocked
                    }
                } else {
                    let newLock = ByteRangeLock(
                        offset: lockElement.offset,
                        length: lockElement.length,
                        isShared: isShared,
                        sessionId: session.sessionId
                    )
                    if openFile.acquireLock(newLock) != nil {
                        throw NTStatus.lockNotGranted
                    }
                    acquiredInThisRequest.append(newLock)
                }
            }
        } catch {
            // Roll back locks acquired earlier in this request
            for lock in acquiredInThisRequest {
                _ = openFile.releaseLock(offset: lock.offset, length: lock.length, sessionId: lock.sessionId)
            }
            throw error
        }

        let responseHeader = SMB2Header.response(to: header, status: .success, credits: 1)
        let encoder = SMB2Encoder()
        encoder.encodeLockResponse(SMB2LockResponse())
        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    private func handleCancel(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        _ = try decoder.decodeCancelRequest()
        // Per MS-SMB2 3.3.5.16: The server MUST NOT send a response to a CANCEL request.
        let responseHeader = SMB2Header.response(to: header, status: .success, credits: 0)
        return SMBCommandResult(header: responseHeader, body: Data(), suppressResponse: true)
    }

    private func handleEcho(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        _ = try decoder.decodeEchoRequest()
        let responseHeader = SMB2Header.response(to: header, status: .success, credits: 1)
        let encoder = SMB2Encoder()
        encoder.encodeEchoResponse(SMB2EchoResponse())
        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    private func handleQueryDirectory(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext,
        previousFileId: SMB2FileId? = nil
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeQueryDirectoryRequest()
        let fileId = (request.fileId == .invalid && previousFileId != nil) ? previousFileId! : request.fileId

        let session = try await requireValidSession(header: header, connection: context.connection)
        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }
        guard let openFile = tree.getOpenFile(fileId) else {
            throw NTStatus.fileClosed
        }
        guard let backend = backend else {
            throw NTStatus.notSupported
        }

        let flags = SMB2QueryDirectoryFlags(rawValue: request.flags)
        if flags.contains(.restartScans) || flags.contains(.reopen) {
            openFile.enumerationIndex = 0
            openFile.enumerationPattern = request.fileName
        } else if openFile.enumerationPattern == nil {
            openFile.enumerationPattern = request.fileName
        }

        let maxEntries = flags.contains(.returnSingleEntry) ? 1 : 100
        let entries = try await backend.queryDirectory(
            path: SMBPath(openFile.path),
            pattern: openFile.enumerationPattern ?? request.fileName,
            startIndex: openFile.enumerationIndex,
            maxEntries: maxEntries,
            tree: tree
        )

        if entries.isEmpty {
            throw NTStatus.noMoreFiles
        }

        let aaplEnabled = await context.connection.supportsReadDirAttr
        let (outputBuffer, encodedCount) = try encodeDirectoryEntries(
            entries: entries,
            infoClass: request.fileInformationClass,
            maxSize: request.outputBufferLength,
            aaplEnabled: aaplEnabled
        )

        if encodedCount == 0 {
            throw NTStatus.bufferTooSmall
        }

        // Advance enumerationIndex ONLY by the number of entries actually written to the response buffer
        openFile.enumerationIndex += encodedCount

        let response = SMB2QueryDirectoryResponse(outputBuffer: outputBuffer)
        let responseHeader = SMB2Header.response(to: header, status: .success, credits: 1)
        let encoder = SMB2Encoder()
        encoder.encodeQueryDirectoryResponse(response)
        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    private func handleChangeNotify(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext,
        previousFileId: SMB2FileId? = nil
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeChangeNotifyRequest()
        let fileId = (request.fileId == .invalid && previousFileId != nil) ? previousFileId! : request.fileId

        let session = try await requireValidSession(header: header, connection: context.connection)
        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }
        guard tree.getOpenFile(fileId) != nil else {
            throw NTStatus.fileClosed
        }

        // Return STATUS_NOT_SUPPORTED per MS-SMB2 so clients do not spin tight-polling on empty immediate responses
        throw NTStatus.notSupported
    }

    private func handleQueryInfo(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext,
        previousFileId: SMB2FileId? = nil
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeQueryInfoRequest()
        let fileId = (request.fileId == .invalid && previousFileId != nil) ? previousFileId! : request.fileId

        let session = try await requireValidSession(header: header, connection: context.connection)
        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }
        guard let openFile = tree.getOpenFile(fileId) else {
            throw NTStatus.fileClosed
        }
        guard let backend = backend else {
            throw NTStatus.notSupported
        }

        let outputBuffer: Data
        if request.infoType == SMB2InfoType.file.rawValue {
            if request.fileInfoClass == SMB2FileInfoClass.streamInformation.rawValue {
                let streams = try await backend.getStreamInfo(path: SMBPath(openFile.path), tree: tree)
                let streamData = streams.map { stream -> (name: String, size: UInt64, allocationSize: UInt64) in
                    let allocSize = (stream.size + 4095) & ~4095
                    return (name: stream.name, size: stream.size, allocationSize: allocSize)
                }
                let encoder = SMB2Encoder()
                encoder.encodeFileStreamInfo(streams: streamData)
                outputBuffer = encoder.finish()
            } else {
                var fileInfo = try await backend.getFileInfo(path: SMBPath(openFile.path), tree: tree)
                // Stream-aware QUERY_INFO: substitute stream size when handle targets an alternate data stream
                if let streamName = openFile.streamName {
                    let streams = try await backend.getStreamInfo(path: SMBPath(openFile.path), tree: tree)
                    let qualified = ":\(streamName):$DATA"
                    let streamSize = streams.first {
                        $0.name.caseInsensitiveCompare(qualified) == .orderedSame ||
                        $0.name.caseInsensitiveCompare(streamName) == .orderedSame
                    }?.size ?? 0
                    fileInfo = SMBFileInfoResponse(
                        fileName: fileInfo.fileName,
                        isDirectory: false,
                        size: streamSize,
                        createdAt: SMBFileInfoResponse.fileTimeToDate(fileInfo.creationTime) ?? Date(timeIntervalSince1970: 0),
                        modifiedAt: SMBFileInfoResponse.fileTimeToDate(fileInfo.lastWriteTime) ?? Date(timeIntervalSince1970: 0)
                    )
                }
                outputBuffer = encodeFileInfo(
                    fileInfo: fileInfo,
                    infoClass: request.fileInfoClass,
                    deletePending: openFile.deleteOnClose
                )
            }
        } else if request.infoType == SMB2InfoType.filesystem.rawValue {
            outputBuffer = encodeFilesystemInfo(infoClass: request.fileInfoClass, tree: tree)
        } else {
            throw NTStatus.invalidInfoClass
        }

        if request.outputBufferLength > 0 && UInt64(outputBuffer.count) > UInt64(request.outputBufferLength) {
            throw NTStatus.bufferTooSmall
        }

        let response = SMB2QueryInfoResponse(outputBuffer: outputBuffer)
        let responseHeader = SMB2Header.response(to: header, status: .success, credits: 1)
        let encoder = SMB2Encoder()
        encoder.encodeQueryInfoResponse(response)
        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    private let FileBasicInformation: UInt8 = 0x04
    private let FileRenameInformation: UInt8 = 0x0A
    private let FileDispositionInformation: UInt8 = 0x0D
    private let FileEndOfFileInformation: UInt8 = 0x14

    private func handleSetInfo(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext,
        previousFileId: SMB2FileId? = nil
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeSetInfoRequest()
        let fileId = (request.fileId == .invalid && previousFileId != nil) ? previousFileId! : request.fileId

        let session = try await requireValidSession(header: header, connection: context.connection)
        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }
        guard let openFile = tree.getOpenFile(fileId) else {
            throw NTStatus.fileClosed
        }
        guard request.infoType == SMB2InfoType.file.rawValue else {
            throw NTStatus.invalidInfoClass
        }
        guard let backend = backend else {
            throw NTStatus.accessDenied
        }
        if await backend.isReadOnly {
            throw NTStatus.mediaWriteProtected
        }

        let buffer = request.buffer

        switch request.fileInfoClass {
        case FileBasicInformation:
            guard buffer.count >= 36 else {
                throw NTStatus.infoLengthMismatch
            }
            let creationTime = buffer.readUInt64LE(at: 0)
            let lastWriteTime = buffer.readUInt64LE(at: 16)
            let creationDate = SMBFileInfoResponse.fileTimeToDate(creationTime)
            let modificationDate = SMBFileInfoResponse.fileTimeToDate(lastWriteTime)

            if creationDate != nil || modificationDate != nil {
                try await backend.setFileTimestamps(
                    path: SMBPath(openFile.path),
                    creationTime: creationDate,
                    modificationTime: modificationDate,
                    tree: tree
                )
            }

        case FileDispositionInformation:
            guard buffer.count >= 1 else {
                throw NTStatus.infoLengthMismatch
            }
            openFile.deleteOnClose = buffer[buffer.startIndex] != 0

        case FileRenameInformation:
            guard buffer.count >= 20 else {
                throw NTStatus.infoLengthMismatch
            }
            let fileNameLength = buffer.readUInt32LE(at: 16)
            guard let nameBytesLen = Int(exactly: fileNameLength),
                  nameBytesLen > 0,
                  nameBytesLen <= buffer.count - 20 else {
                throw NTStatus.infoLengthMismatch
            }
            let nameStart = buffer.startIndex + 20
            let fileNameData = Data(buffer[nameStart..<(nameStart + nameBytesLen)])
            guard let rawNewName = String(data: fileNameData, encoding: .utf16LittleEndian) else {
                throw NTStatus.invalidParameter
            }
            let cleanedNewName = rawNewName.replacingOccurrences(of: "\0", with: "")
            let oldPath = SMBPath(openFile.path)

            // FileRenameInformation FileName is share-relative when it contains '\' or starts with '\';
            // otherwise treat as a new name in the same directory.
            let newPath: SMBPath
            if cleanedNewName.contains("\\") {
                newPath = try SMBPath.validated(cleanedNewName)
            } else {
                let candidate = SMBPath(components: oldPath.parent.components + [cleanedNewName])
                try candidate.validate()
                newPath = candidate
            }
            guard !newPath.isRoot else {
                throw NTStatus.objectNameInvalid
            }

            try await backend.rename(oldPath: oldPath, newPath: newPath, tree: tree)

        case FileEndOfFileInformation:
            guard buffer.count >= 8 else {
                throw NTStatus.infoLengthMismatch
            }
            let endOfFile = buffer.readUInt64LE(at: 0)
            let smbPath = SMBPath(openFile.path)
            if let streamName = openFile.streamName {
                try await backend.truncateStream(path: smbPath, streamName: streamName, newSize: endOfFile, tree: tree)
            } else {
                try await backend.truncateFile(path: smbPath, newSize: endOfFile, tree: tree)
            }

        default:
            logger.debug("SET_INFO: Unhandled fileInfoClass=\(request.fileInfoClass) for '\(openFile.path)'")
        }

        let responseHeader = SMB2Header.response(to: header, status: .success, credits: 1)
        let encoder = SMB2Encoder()
        encoder.encodeSetInfoResponse(SMB2SetInfoResponse())
        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    private let FSCTL_PIPE_TRANSACT: UInt32 = 0x0011C017
    private let FSCTL_SRV_ENUMERATE_SNAPSHOTS: UInt32 = 0x00140078
    private let FSCTL_VALIDATE_NEGOTIATE_INFO: UInt32 = 0x00140204

    private func handleIoctl(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext,
        previousFileId: SMB2FileId? = nil
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeIoctlRequest()

        // Require authenticated session and valid tree for ALL IOCTL control codes
        let session = try await requireValidSession(header: header, connection: context.connection)
        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }

        if request.ctlCode == FSCTL_VALIDATE_NEGOTIATE_INFO {
            // Per MS-SMB2 3.3.5.15.12: Return negotiated capabilities, serverGuid, securityMode, dialect
            guard let dialect = await context.connection.negotiatedDialect else {
                throw NTStatus.notSupported
            }
            let caps = await context.connection.negotiatedCapabilities
            let secMode = await context.connection.negotiatedSecurityMode

            let outEncoder = SMB2Encoder()
            outEncoder.writeUInt32(caps.rawValue)
            outEncoder.writeUUID(sessionManager.serverGuid)
            outEncoder.writeUInt16(secMode.rawValue)
            outEncoder.writeUInt16(dialect.rawValue)
            let outputBuffer = outEncoder.finish()

            if request.maxOutputResponse > 0 && UInt64(outputBuffer.count) > UInt64(request.maxOutputResponse) {
                throw NTStatus.bufferTooSmall
            }

            let response = SMB2IoctlResponse(
                ctlCode: request.ctlCode,
                fileId: request.fileId,
                outputBuffer: outputBuffer
            )
            let responseHeader = SMB2Header.response(to: header, status: .success, credits: 1)
            let encoder = SMB2Encoder()
            encoder.encodeIoctlResponse(response)
            return SMBCommandResult(header: responseHeader, body: encoder.finish())
        }

        if request.ctlCode == FSCTL_PIPE_TRANSACT {
            let fileId = (request.fileId == .invalid && previousFileId != nil) ? previousFileId! : request.fileId
            guard let openFile = tree.getOpenFile(fileId), openFile.isPipe else {
                throw NTStatus.invalidHandle
            }

            let rpcResponse = try await handleSRVSvcRPC(requestData: request.inputBuffer)
            let boundedOutput: Data
            if request.maxOutputResponse > 0 && UInt64(rpcResponse.count) > UInt64(request.maxOutputResponse) {
                boundedOutput = Data(rpcResponse.prefix(Int(request.maxOutputResponse)))
            } else {
                boundedOutput = rpcResponse
            }

            let response = SMB2IoctlResponse(
                ctlCode: request.ctlCode,
                fileId: fileId,
                outputBuffer: boundedOutput
            )
            let status: NTStatus = boundedOutput.count < rpcResponse.count ? .bufferOverflow : .success
            let responseHeader = SMB2Header.response(to: header, status: status, credits: 1)
            let encoder = SMB2Encoder()
            encoder.encodeIoctlResponse(response)
            return SMBCommandResult(header: responseHeader, body: encoder.finish())
        }

        if request.ctlCode == FSCTL_SRV_ENUMERATE_SNAPSHOTS {
            let outputBuffer = Data(count: 12)
            let response = SMB2IoctlResponse(
                ctlCode: request.ctlCode,
                fileId: request.fileId,
                outputBuffer: outputBuffer
            )
            let responseHeader = SMB2Header.response(to: header, status: .success, credits: 1)
            let encoder = SMB2Encoder()
            encoder.encodeIoctlResponse(response)
            return SMBCommandResult(header: responseHeader, body: encoder.finish())
        }

        throw NTStatus.notSupported
    }

    // MARK: - Helpers

    private func parseShareName(from path: String) -> String {
        let components = path.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .map(String.init)

        if components.count >= 2 {
            return components[1]
        }
        return path
    }

    /// Encode directory entries according to the requested SMB2DirectoryInfoClass,
    /// properly truncating overflowing entries and returning the exact count encoded.
    private func encodeDirectoryEntries(
        entries: [SMBDirectoryEntry],
        infoClass: UInt8,
        maxSize: UInt32,
        aaplEnabled: Bool = false
    ) throws -> (data: Data, count: Int) {
        guard let dirClass = SMB2DirectoryInfoClass(rawValue: infoClass) else {
            throw NTStatus.invalidInfoClass
        }

        let encoder = SMB2Encoder()
        let limit = maxSize == 0 ? Int.max : Int(clamping: maxSize)
        var previousEntryStart: Int? = nil
        var encodedCount = 0

        for (index, entry) in entries.enumerated() {
            // If we already encoded an entry, pad the previous entry to 8 bytes before starting the next
            let prePadCount = encoder.count
            if let prevStart = previousEntryStart {
                encoder.pad(to: 8)
                if encoder.count > limit {
                    encoder.truncate(to: prePadCount)
                    break
                }
                let entryStart = encoder.count
                encodeSingleDirectoryEntry(entry, index: UInt32(index), dirClass: dirClass, aaplEnabled: aaplEnabled, into: encoder)
                if encoder.count > limit {
                    // Roll back both the overflowing entry and the trailing padding on previous entry
                    encoder.truncate(to: prePadCount)
                    break
                }
                encoder.patchUInt32(at: prevStart, value: UInt32(entryStart - prevStart))
                previousEntryStart = entryStart
                encodedCount += 1
            } else {
                let entryStart = encoder.count
                encodeSingleDirectoryEntry(entry, index: UInt32(index), dirClass: dirClass, aaplEnabled: aaplEnabled, into: encoder)
                if encoder.count > limit {
                    encoder.truncate(to: entryStart)
                    break
                }
                previousEntryStart = entryStart
                encodedCount += 1
            }
        }

        return (encoder.finish(), encodedCount)
    }

    private func encodeSingleDirectoryEntry(
        _ entry: SMBDirectoryEntry,
        index: UInt32,
        dirClass: SMB2DirectoryInfoClass,
        aaplEnabled: Bool,
        into encoder: SMB2Encoder
    ) {
        switch dirClass {
        case .directoryInformation:
            encoder.encodeFileDirectoryInfo(
                nextEntryOffset: 0,
                fileIndex: index,
                creationTime: entry.creationTime,
                lastAccessTime: entry.lastAccessTime,
                lastWriteTime: entry.lastWriteTime,
                changeTime: entry.changeTime,
                endOfFile: entry.endOfFile,
                allocationSize: entry.allocationSize,
                fileAttributes: entry.fileAttributes,
                fileName: entry.fileName
            )
        case .fullDirectoryInformation:
            encoder.encodeFileFullDirInfo(
                nextEntryOffset: 0,
                fileIndex: index,
                creationTime: entry.creationTime,
                lastAccessTime: entry.lastAccessTime,
                lastWriteTime: entry.lastWriteTime,
                changeTime: entry.changeTime,
                endOfFile: entry.endOfFile,
                allocationSize: entry.allocationSize,
                fileAttributes: entry.fileAttributes,
                eaSize: 0,
                fileName: entry.fileName
            )
        case .bothDirectoryInformation:
            encoder.encodeFileBothDirInfoNoId(
                nextEntryOffset: 0,
                fileIndex: index,
                creationTime: entry.creationTime,
                lastAccessTime: entry.lastAccessTime,
                lastWriteTime: entry.lastWriteTime,
                changeTime: entry.changeTime,
                endOfFile: entry.endOfFile,
                allocationSize: entry.allocationSize,
                fileAttributes: entry.fileAttributes,
                eaSize: 0,
                fileName: entry.fileName
            )
        case .namesInformation:
            encoder.encodeFileNamesInfo(
                nextEntryOffset: 0,
                fileIndex: index,
                fileName: entry.fileName
            )
        case .idFullDirectoryInformation:
            encoder.encodeFileIdFullDirInfo(
                nextEntryOffset: 0,
                fileIndex: index,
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
        case .idBothDirectoryInformation:
            encoder.encodeFileBothDirInfo(
                nextEntryOffset: 0,
                fileIndex: index,
                creationTime: entry.creationTime,
                lastAccessTime: entry.lastAccessTime,
                lastWriteTime: entry.lastWriteTime,
                changeTime: entry.changeTime,
                endOfFile: entry.endOfFile,
                allocationSize: entry.allocationSize,
                fileAttributes: entry.fileAttributes,
                eaSize: 0,
                fileId: entry.fileId,
                fileName: entry.fileName,
                aaplEnabled: aaplEnabled,
                resourceForkSize: entry.resourceForkSize,
                finderInfo: entry.finderInfo,
                unixMode: entry.unixMode,
                maxAccess: entry.maxAccess
            )
        }
    }

    private func encodeFileInfo(fileInfo: SMBFileInfoResponse, infoClass: UInt8, deletePending: Bool = false) -> Data {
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
                deletePending: deletePending,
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
                deletePending: deletePending,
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
            encoder.encodeFSSizeInfo(
                totalAllocationUnits: 25_600_000,
                availableAllocationUnits: 12_800_000,
                sectorsPerAllocationUnit: 8,
                bytesPerSector: 512
            )

        case SMB2FSInfoClass.attributeInformation.rawValue:
            encoder.encodeFSAttributeInfo(
                fileSystemAttributes: 0x00040003,
                maximumComponentNameLength: 255,
                fileSystemName: "AfterTalk"
            )

        case SMB2FSInfoClass.deviceInformation.rawValue:
            encoder.encodeFSDeviceInfo(
                deviceType: 0x07,
                characteristics: 0x20
            )

        default:
            encoder.encodeFSSizeInfo(
                totalAllocationUnits: 25_600_000,
                availableAllocationUnits: 12_800_000,
                sectorsPerAllocationUnit: 8,
                bytesPerSector: 512
            )
        }

        return encoder.finish()
    }

    // MARK: - OPLOCK_BREAK

    private func handleOplockBreak(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeOplockBreakAcknowledgment()

        let session = try await requireValidSession(header: header, connection: context.connection)
        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }
        guard let openFile = tree.getOpenFile(request.fileId) else {
            throw NTStatus.fileClosed
        }

        let currentLevel = openFile.oplockLevel
        let requestedLevel = request.oplockLevel

        let isValidTransition: Bool
        switch currentLevel {
        case SMB2OplockLevel.batch.rawValue, SMB2OplockLevel.exclusive.rawValue:
            isValidTransition = requestedLevel == SMB2OplockLevel.levelII.rawValue ||
                               requestedLevel == SMB2OplockLevel.none.rawValue
        case SMB2OplockLevel.levelII.rawValue:
            isValidTransition = requestedLevel == SMB2OplockLevel.none.rawValue
        case SMB2OplockLevel.none.rawValue:
            isValidTransition = requestedLevel == SMB2OplockLevel.none.rawValue
        default:
            isValidTransition = true
        }

        if !isValidTransition {
            throw NTStatus.invalidOplockProtocol
        }

        openFile.oplockLevel = requestedLevel

        let response = SMB2OplockBreak(oplockLevel: requestedLevel, fileId: request.fileId)
        let responseHeader = SMB2Header.response(to: header, status: .success, credits: 1)
        let encoder = SMB2Encoder()
        encoder.encodeOplockBreakResponse(response)
        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }
}
