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

    /// If true, no response should be sent for this command (e.g., CANCEL per MS-SMB2 3.3.5.16)
    public let suppressResponse: Bool

    public init(header: SMB2Header, body: Data, asyncId: UInt64? = nil, fileId: SMB2FileId? = nil, suppressResponse: Bool = false) {
        self.header = header
        self.body = body
        self.asyncId = asyncId
        self.fileId = fileId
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
    private let sessionManager: SMBSessionManager
    private let logger: Logger

    /// Backend for file operations
    private var backend: SMBBackend?

    public init(sessionManager: SMBSessionManager, logger: Logger? = nil) {
        self.sessionManager = sessionManager
        self.logger = logger ?? Logger(label: "com.codebutler.aftertalk.smb.handler")
    }

    /// Set the backend for file operations
    public func setBackend(_ backend: SMBBackend) {
        self.backend = backend
    }

    /// Handle an incoming SMB message (SMB1 or SMB2), including compound requests
    public func handleMessage(data: Data, connection: SMBConnection) async throws -> Data {
        // Check if this is an SMB1 negotiate request
        if data.count >= 4 {
            let protocolId = data.withUnsafeBytes { ptr -> UInt32 in
                ptr.loadUnaligned(fromByteOffset: 0, as: UInt32.self)
            }

            if protocolId == SMB1_PROTOCOL_ID {
                // SMB1 negotiate - respond with SMB2 negotiate response to upgrade
                return try await handleSMB1Negotiate(data: data, connection: connection)
            }
        }

        // Process all commands in the message (compound requests)
        var results: [SMBCommandResult] = []
        var offset = 0
        let remoteAddr = await connection.remoteAddress

        // Track file ID for related operations in compound requests
        var previousFileId: SMB2FileId? = nil

        while offset < data.count {
            // Extract the data for this command
            let commandData = data.subdata(in: offset..<data.count)
            let decoder = SMB2Decoder(data: commandData)
            let header = try decoder.decodeHeader()

            let isRelated = header.flags.contains(.relatedOperations)
            logger.info("Received \(header.command) from \(remoteAddr), messageId=\(header.messageId), sessionId=\(header.sessionId), treeId=\(header.treeId), nextCommand=\(header.nextCommand), related=\(isRelated)")

            let context = SMBCommandContext(
                connection: connection,
                sessionId: header.sessionId,
                treeId: header.treeId,
                logger: logger
            )

            let result: SMBCommandResult
            do {
                result = try await dispatchCommand(
                    header: header,
                    decoder: decoder,
                    context: context,
                    previousFileId: isRelated ? previousFileId : nil
                )
            } catch let error as NTStatus {
                logger.info("Command \(header.command) returned error: \(error)")
                result = buildErrorResponse(header: header, status: error, context: context)
            } catch {
                logger.error("Command handler error: \(error)")
                result = buildErrorResponse(header: header, status: .internalError, context: context)
            }

            // Track file ID for subsequent related commands
            if let fileId = result.fileId {
                previousFileId = fileId
            }

            results.append(result)

            // Move to next command if this is a compound request
            if header.nextCommand != 0 {
                offset += Int(header.nextCommand)
            } else {
                break
            }
        }

        // Filter out suppressed responses (e.g., CANCEL per MS-SMB2 3.3.5.16)
        let respondableResults = results.filter { !$0.suppressResponse }

        // If all responses are suppressed, return empty data
        if respondableResults.isEmpty {
            return Data()
        }

        // Build compound response if multiple commands
        if respondableResults.count == 1 {
            // Single command - simple encoding
            let encoder = SMB2Encoder()
            encoder.encodeHeader(respondableResults[0].header)
            encoder.writeData(respondableResults[0].body)
            return encoder.finish()
        }

        // Multiple commands - compound response
        // Each response must be 8-byte aligned, and nextCommand must be set
        var responseData = Data()
        for (index, result) in respondableResults.enumerated() {
            let encoder = SMB2Encoder()

            // For compound responses, set nextCommand except for the last response
            var responseHeader = result.header
            let headerSize = 64  // SMB2 header is 64 bytes
            let bodySize = result.body.count

            if index < respondableResults.count - 1 {
                // Calculate next command offset (must be 8-byte aligned)
                let responseSize = headerSize + bodySize
                let alignedSize = (responseSize + 7) & ~7
                responseHeader.nextCommand = UInt32(alignedSize)

                encoder.encodeHeader(responseHeader)
                encoder.writeData(result.body)

                var encodedResponse = encoder.finish()
                // Pad to 8-byte alignment
                let padding = alignedSize - responseSize
                if padding > 0 {
                    encodedResponse.append(contentsOf: [UInt8](repeating: 0, count: padding))
                }
                responseData.append(encodedResponse)
            } else {
                // Last response - nextCommand = 0
                responseHeader.nextCommand = 0
                encoder.encodeHeader(responseHeader)
                encoder.writeData(result.body)
                responseData.append(encoder.finish())
            }
        }

        logger.debug("Compound response: \(respondableResults.count) commands, \(responseData.count) bytes")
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
            return try await handleLock(header: header, decoder: decoder, context: context)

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
            logger.warning("SERVER_TO_CLIENT_NOTIFICATION: unexpected")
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

    // MARK: - SMB1 Handling

    /// Handle SMB1 negotiate request by responding with SMB2 negotiate response
    /// This is how modern SMB servers upgrade clients from SMB1 to SMB2/3
    private func handleSMB1Negotiate(data: Data, connection: SMBConnection) async throws -> Data {
        // SMB1 header is 32 bytes after the 4-byte protocol ID
        // We only need to verify this is a negotiate command (0x72) and respond with SMB2
        guard data.count >= 36 else {
            throw SMB2DecoderError.insufficientData(expected: 36, available: data.count)
        }

        // SMB1 header: ProtocolID(4) + Command(1) + ...
        // Command is at offset 4
        let command = data[4]
        guard command == 0x72 else {  // SMB_COM_NEGOTIATE
            logger.warning("Received non-negotiate SMB1 command: 0x\(String(command, radix: 16))")
            throw NTStatus.invalidParameter
        }

        logger.info("Received SMB1 negotiate, responding with SMB2 negotiate")

        // Begin negotiation on the connection
        await connection.beginNegotiation()

        // Use wildcard dialect (0x02FF) to trigger client to send SMB2 NEGOTIATE
        // This allows negotiation of SMB 3.0+ which supports AAPL extensions
        let selectedDialect = SMB2Dialect.wildcard

        // Build SMB2 negotiate response
        let response = SMB2NegotiateResponse(
            securityMode: .signingEnabled,
            dialectRevision: selectedDialect,
            serverGuid: await sessionManager.serverGuid,
            capabilities: [],
            maxTransactSize: await connection.maxTransactSize,
            maxReadSize: await connection.maxReadSize,
            maxWriteSize: await connection.maxWriteSize,
            securityBuffer: Data()  // No SPNEGO, using guest auth
        )

        // SMB2 response header - messageId 0 for first response
        var responseHeader = SMB2Header(command: .negotiate)
        responseHeader.flags = .serverToRedir
        responseHeader.status = NTStatus.success.rawValue
        responseHeader.messageId = 0
        responseHeader.credits = 1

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

        logger.info("NEGOTIATE: dialects=\(request.dialects.map { String(format: "0x%04X", $0.rawValue) })")

        await context.connection.beginNegotiation()

        // Select the highest dialect we support
        // SMB 3.0.2 supports AAPL extensions for macOS Finder
        // SMB 3.1.1 requires preauth contexts which we don't implement yet
        var selectedDialect: SMB2Dialect = .smb202
        for dialect in [SMB2Dialect.smb302, SMB2Dialect.smb300, SMB2Dialect.smb210, SMB2Dialect.smb202] {
            if request.dialects.contains(dialect) {
                selectedDialect = dialect
                break
            }
        }

        await context.connection.completeNegotiation(dialect: selectedDialect)
        logger.info("NEGOTIATE: selected dialect \(selectedDialect)")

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
        responseHeader.credits = 64  // Grant more credits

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

        // Log the security buffer for debugging
        if !request.securityBuffer.isEmpty {
            logger.debug("SESSION_SETUP: securityBuffer (\(request.securityBuffer.count) bytes): \(request.securityBuffer.prefix(64).map { String(format: "%02x", $0) }.joined(separator: " "))")
        }

        // Check if this is an NTLMSSP message
        let ntlmsspResult = parseNTLMSSP(data: request.securityBuffer)

        switch ntlmsspResult {
        case .negotiate(let isRawNTLMSSP):
            // Client sent NTLMSSP_NEGOTIATE - respond with challenge
            logger.info("SESSION_SETUP: NTLMSSP_NEGOTIATE received (raw=\(isRawNTLMSSP)), sending challenge")

            await context.connection.beginSessionSetup()

            // Create a temporary session for the authentication process
            let session = await context.connection.createSession(flags: [])

            // Build NTLMSSP_CHALLENGE response
            let challengeToken = buildNTLMSSPChallenge()
            logger.debug("NTLMSSP_CHALLENGE (\(challengeToken.count) bytes): \(challengeToken.map { String(format: "%02x", $0) }.joined(separator: " "))")

            // If client sent raw NTLMSSP, respond with raw NTLMSSP; otherwise wrap in SPNEGO
            let securityBuffer: Data
            if isRawNTLMSSP {
                securityBuffer = challengeToken
                logger.debug("Sending raw NTLMSSP response (\(securityBuffer.count) bytes)")
            } else {
                securityBuffer = wrapInSPNEGO(ntlmsspToken: challengeToken, isComplete: false)
                logger.debug("SPNEGO response (\(securityBuffer.count) bytes): \(securityBuffer.prefix(100).map { String(format: "%02x", $0) }.joined(separator: " "))")
            }

            let response = SMB2SessionSetupResponse(sessionFlags: [], securityBuffer: securityBuffer)
            let sessionId = await session.sessionId
            logger.debug("SessionSetup response: status=MORE_PROCESSING_REQUIRED, sessionId=\(sessionId), securityBuffer=\(securityBuffer.count) bytes")

            var responseHeader = header
            responseHeader.flags = .serverToRedir
            responseHeader.status = NTStatus.moreProcessingRequired.rawValue
            responseHeader.sessionId = await session.sessionId
            responseHeader.credits = 1

            let encoder = SMB2Encoder()
            encoder.encodeSessionSetupResponse(response)

            let responseData = encoder.finish()
            logger.debug("Full SESSION_SETUP response (\(responseData.count) bytes): \(responseData.prefix(80).map { String(format: "%02x", $0) }.joined(separator: " "))...")

            return SMBCommandResult(header: responseHeader, body: responseData)

        case .auth(let isRawNTLMSSP):
            // Client sent NTLMSSP_AUTH - accept as guest
            logger.info("SESSION_SETUP: NTLMSSP_AUTH received (raw=\(isRawNTLMSSP)), accepting as guest")

            // Get existing session or create new one
            let session: SMBSession
            if let existing = await context.connection.getSession(header.sessionId) {
                session = existing
            } else {
                session = await context.connection.createSession(flags: .isGuest)
            }

            await context.connection.markAuthenticated()

            // Build success response with empty security buffer
            let spnegoResponse = wrapInSPNEGO(ntlmsspToken: Data(), isComplete: true)
            let response = SMB2SessionSetupResponse(sessionFlags: .isGuest, securityBuffer: spnegoResponse)

            var responseHeader = header
            responseHeader.flags = .serverToRedir
            responseHeader.status = NTStatus.success.rawValue
            responseHeader.sessionId = await session.sessionId
            responseHeader.credits = 1

            let encoder = SMB2Encoder()
            encoder.encodeSessionSetupResponse(response)

            return SMBCommandResult(header: responseHeader, body: encoder.finish())

        case .unknown:
            // Unknown or empty - try simple guest authentication
            logger.info("SESSION_SETUP: No NTLMSSP, attempting simple guest auth")

            await context.connection.beginSessionSetup()
            let session = await context.connection.createSession(flags: .isGuest)
            await context.connection.markAuthenticated()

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
    }

    // MARK: - NTLMSSP Helpers

    private enum NTLMSSPMessageType {
        case negotiate(isRaw: Bool)  // isRaw = true if not wrapped in SPNEGO
        case auth(isRaw: Bool)
        case unknown
    }

    /// Parse NTLMSSP message from security buffer (may be wrapped in SPNEGO)
    private func parseNTLMSSP(data: Data) -> NTLMSSPMessageType {
        guard data.count >= 8 else { return .unknown }

        // Look for NTLMSSP signature either directly or inside SPNEGO
        let ntlmsspSignature: [UInt8] = [0x4E, 0x54, 0x4C, 0x4D, 0x53, 0x53, 0x50, 0x00] // "NTLMSSP\0"

        // Check if it starts with SPNEGO (ASN.1 SEQUENCE or APPLICATION)
        if data[0] == 0x60 || data[0] == 0xA0 || data[0] == 0xA1 {
            // SPNEGO wrapper - look for NTLMSSP inside
            if let range = data.range(of: Data(ntlmsspSignature)) {
                let msgTypeOffset = range.upperBound
                if msgTypeOffset + 4 <= data.count {
                    let msgType = data[msgTypeOffset]
                    switch msgType {
                    case 1: return .negotiate(isRaw: false)
                    case 3: return .auth(isRaw: false)
                    default: return .unknown
                    }
                }
            }
        } else if data.prefix(8) == Data(ntlmsspSignature) {
            // Direct NTLMSSP (no SPNEGO wrapper)
            if data.count >= 12 {
                let msgType = data[8]
                switch msgType {
                case 1: return .negotiate(isRaw: true)
                case 3: return .auth(isRaw: true)
                default: return .unknown
                }
            }
        }

        return .unknown
    }

    /// Build an NTLMSSP_CHALLENGE message for anonymous authentication
    private func buildNTLMSSPChallenge() -> Data {
        var challenge = Data()

        // NTLMSSP signature
        challenge.append(contentsOf: [0x4E, 0x54, 0x4C, 0x4D, 0x53, 0x53, 0x50, 0x00])

        // Message type: NTLMSSP_CHALLENGE (2)
        challenge.append(contentsOf: withUnsafeBytes(of: UInt32(2).littleEndian) { Array($0) })

        // Target name: "WORKGROUP" in UTF-16LE
        let targetName = "WORKGROUP".data(using: .utf16LittleEndian)!

        // Fixed header: 56 bytes (includes 8-byte Version field when NTLMSSP_NEGOTIATE_VERSION set)
        let headerSize: UInt32 = 56
        let targetNameOffset: UInt32 = headerSize
        challenge.append(contentsOf: withUnsafeBytes(of: UInt16(targetName.count).littleEndian) { Array($0) })  // TargetNameLen
        challenge.append(contentsOf: withUnsafeBytes(of: UInt16(targetName.count).littleEndian) { Array($0) })  // TargetNameMaxLen
        challenge.append(contentsOf: withUnsafeBytes(of: targetNameOffset.littleEndian) { Array($0) })  // TargetNameOffset

        // Negotiate flags - compatible with client flags
        // NTLMSSP_NEGOTIATE_KEY_EXCH (0x40000000) | NTLMSSP_NEGOTIATE_128 (0x20000000) |
        // NTLMSSP_NEGOTIATE_VERSION (0x02000000) | NTLMSSP_NEGOTIATE_TARGET_INFO (0x00800000) |
        // NTLMSSP_NEGOTIATE_EXTENDED_SESSIONSECURITY (0x00080000) |
        // NTLMSSP_TARGET_TYPE_SERVER (0x00020000) | NTLMSSP_NEGOTIATE_ALWAYS_SIGN (0x00008000) |
        // NTLMSSP_NEGOTIATE_NTLM (0x00000200) | NTLMSSP_REQUEST_TARGET (0x00000004) |
        // NTLMSSP_NEGOTIATE_UNICODE (0x00000001)
        let flags: UInt32 = 0x628A8215
        challenge.append(contentsOf: withUnsafeBytes(of: flags.littleEndian) { Array($0) })

        // Server challenge (8 bytes)
        challenge.append(contentsOf: [0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF])

        // Reserved (8 bytes)
        challenge.append(contentsOf: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])

        // Target info fields
        var targetInfo = Data()
        // MsvAvNbDomainName (type 2)
        targetInfo.append(contentsOf: withUnsafeBytes(of: UInt16(2).littleEndian) { Array($0) })
        targetInfo.append(contentsOf: withUnsafeBytes(of: UInt16(targetName.count).littleEndian) { Array($0) })
        targetInfo.append(targetName)
        // MsvAvEOL (type 0, length 0)
        targetInfo.append(contentsOf: [0x00, 0x00, 0x00, 0x00])

        let targetInfoOffset = targetNameOffset + UInt32(targetName.count)
        challenge.append(contentsOf: withUnsafeBytes(of: UInt16(targetInfo.count).littleEndian) { Array($0) })  // TargetInfoLen
        challenge.append(contentsOf: withUnsafeBytes(of: UInt16(targetInfo.count).littleEndian) { Array($0) })  // TargetInfoMaxLen
        challenge.append(contentsOf: withUnsafeBytes(of: targetInfoOffset.littleEndian) { Array($0) })  // TargetInfoOffset

        // Version field (8 bytes) - REQUIRED when NTLMSSP_NEGOTIATE_VERSION is set
        // ProductMajorVersion(1), ProductMinorVersion(1), ProductBuild(2), Reserved(3), NTLMRevisionCurrent(1)
        challenge.append(0x06)  // Major version 6 (Vista/Server 2008)
        challenge.append(0x01)  // Minor version 1 (7/Server 2008 R2)
        challenge.append(contentsOf: withUnsafeBytes(of: UInt16(7600).littleEndian) { Array($0) })  // Build 7600
        challenge.append(contentsOf: [0x00, 0x00, 0x00])  // Reserved
        challenge.append(0x0F)  // NTLMSSP_REVISION_W2K3 = 0x0F

        // Append variable data (payload)
        challenge.append(targetName)
        challenge.append(targetInfo)

        return challenge
    }

    /// Wrap NTLMSSP token in SPNEGO
    private func wrapInSPNEGO(ntlmsspToken: Data, isComplete: Bool) -> Data {
        if ntlmsspToken.isEmpty && isComplete {
            // For final success response, return minimal SPNEGO accept-completed
            // negTokenResp: [1] SEQUENCE { negResult [0] accept-completed (0) }
            return Data([
                0xA1, 0x07,  // [1] context tag, length 7
                0x30, 0x05,  // SEQUENCE, length 5
                0xA0, 0x03,  // [0] (negResult), length 3
                0x0A, 0x01, 0x00  // ENUMERATED, length 1, value 0 (accept-completed)
            ])
        }

        // NTLMSSP OID: 1.3.6.1.4.1.311.2.2.10 encoded as ASN.1
        let ntlmsspOID: [UInt8] = [0x06, 0x0A, 0x2B, 0x06, 0x01, 0x04, 0x01, 0x82, 0x37, 0x02, 0x02, 0x0A]

        // For challenge response, wrap in negTokenResp with accept-incomplete
        // negTokenResp ::= [1] SEQUENCE {
        //   negResult [0] ENUMERATED (1 = accept-incomplete)
        //   supportedMech [1] OID (NTLMSSP)
        //   responseToken [2] OCTET STRING (NTLMSSP token)
        // }

        var spnego = Data()

        // Build from inside out - first calculate responseToken
        let tokenLength = ntlmsspToken.count

        // responseToken: [2] OCTET STRING
        var responseToken = Data()
        responseToken.append(0xA2)  // [2] context tag
        appendASN1Length(to: &responseToken, length: tokenLength + 2 + asn1LengthSize(tokenLength))
        responseToken.append(0x04)  // OCTET STRING
        appendASN1Length(to: &responseToken, length: tokenLength)
        responseToken.append(ntlmsspToken)

        // supportedMech: [1] OID
        var supportedMech = Data()
        supportedMech.append(0xA1)  // [1] context tag
        supportedMech.append(UInt8(ntlmsspOID.count))
        supportedMech.append(contentsOf: ntlmsspOID)

        // negResult: [0] ENUMERATED 1 (accept-incomplete)
        let negResult: [UInt8] = [0xA0, 0x03, 0x0A, 0x01, 0x01]

        // SEQUENCE content
        let sequenceContent = Data(negResult) + supportedMech + responseToken
        let sequenceLength = sequenceContent.count

        // Build the complete SPNEGO token
        spnego.append(0xA1)  // [1] context tag for negTokenResp
        appendASN1Length(to: &spnego, length: sequenceLength + 2 + asn1LengthSize(sequenceLength))
        spnego.append(0x30)  // SEQUENCE
        appendASN1Length(to: &spnego, length: sequenceLength)
        spnego.append(sequenceContent)

        return spnego
    }

    /// Calculate ASN.1 length encoding size
    private func asn1LengthSize(_ length: Int) -> Int {
        if length < 128 { return 1 }
        if length < 256 { return 2 }
        return 3
    }

    /// Append ASN.1 length encoding to data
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

        // Determine share type - IPC$ is a named pipe share, others are disk
        let isIPC = shareName.uppercased() == "IPC$"

        // Share flags for disk shares - enable caching and access-based enumeration
        let shareFlags: SMB2ShareFlags = isIPC ? [] : [.manualCaching]

        let response = SMB2TreeConnectResponse(
            shareType: isIPC ? .pipe : .disk,
            shareFlags: shareFlags,
            capabilities: [],
            maximalAccess: 0x001F01FF  // Full access
        )

        logger.debug("TREE_CONNECT response: shareType=\(isIPC ? "pipe" : "disk"), flags=\(shareFlags.rawValue), access=0x001F01FF")

        var responseHeader = header
        responseHeader.flags = .serverToRedir
        responseHeader.status = NTStatus.success.rawValue
        responseHeader.treeId = treeConnection.treeId
        responseHeader.credits = 64  // Grant more credits for client operations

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
        logger.info("CREATE: name=\(fileName) disposition=\(request.createDisposition) ctxOffset=\(request.createContextsOffset) ctxLen=\(request.createContextsLength)")

        // Parse CREATE contexts if present
        var aaplRequest: AAPLServerQueryRequest?

        if request.createContextsLength > 0 && request.createContextsOffset > 0 {
            logger.info("CREATE: parsing contexts at offset \(request.createContextsOffset), length \(request.createContextsLength)")
            do {
                let contexts = try decoder.decodeCreateContexts(
                    contextOffset: request.createContextsOffset,
                    contextLength: request.createContextsLength
                )
                logger.info("CREATE: parsed \(contexts.count) contexts: \(contexts.map { $0.name })")

                // Look for AAPL context
                for ctx in contexts {
                    if ctx.name == SMB2_CREATE_TAG_AAPL {
                        aaplRequest = try decoder.decodeAAPLServerQuery(data: ctx.data)
                        logger.info("CREATE: AAPL context found, requestBitmap=\(aaplRequest!.requestBitmap.rawValue), clientCaps=\(aaplRequest!.clientCapabilities.rawValue)")
                        break
                    }
                }
            } catch {
                logger.warning("Failed to parse CREATE contexts: \(error)")
            }
        }

        guard let session = await context.connection.getSession(header.sessionId) else {
            throw NTStatus.userSessionDeleted
        }

        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }

        // IPC$ is for named pipes
        if tree.shareName.uppercased() == "IPC$" {
            // Support srvsvc for share enumeration
            if fileName.lowercased() == "srvsvc" {
                logger.debug("CREATE on IPC$ (named pipe): srvsvc - opening pipe")
                let openFile = tree.addOpenFile(path: fileName, isDirectory: false, isPipe: true)

                let response = SMB2CreateResponse(
                    createAction: SMB2CreateAction.opened.rawValue,
                    creationTime: 0,
                    lastAccessTime: 0,
                    lastWriteTime: 0,
                    changeTime: 0,
                    allocationSize: 4096,
                    endOfFile: 0,
                    fileAttributes: 0x80,  // Normal
                    fileId: openFile.fileId
                )

                var responseHeader = header
                responseHeader.flags = .serverToRedir
                responseHeader.status = NTStatus.success.rawValue
                responseHeader.credits = 1

                let encoder = SMB2Encoder()
                encoder.encodeCreateResponse(response)
                return SMBCommandResult(header: responseHeader, body: encoder.finish(), fileId: openFile.fileId)
            }

            logger.debug("CREATE on IPC$ (named pipe): \(fileName) - not supported")
            throw NTStatus.notSupported
        }

        // Check if backend is available
        guard let backend = backend else {
            throw NTStatus.notSupported
        }

        // Parse stream name from path (e.g., "file.txt:AFP_Resource:$DATA")
        let (basePath, streamName) = parseStreamPath(fileName)
        logger.info("CREATE: basePath=\(basePath) stream=\(streamName ?? "nil")")

        // Handle stream opens
        if let streamName = streamName {
            // Streams cannot be on directories
            let isDirectoryRequest = (request.createOptions & 0x0001) != 0  // FILE_DIRECTORY_FILE
            if isDirectoryRequest {
                throw NTStatus.invalidParameter
            }

            // Verify base file exists
            let fileInfo = try await backend.getFileInfo(path: SMBPath(basePath), tree: tree)
            if fileInfo.isDirectory {
                throw NTStatus.invalidParameter
            }

            // Get stream size from backend
            let streams = try await backend.getStreamInfo(path: SMBPath(basePath), tree: tree)
            let streamSize = streams.first { $0.name == streamName }?.size ?? 0
            let allocationSize = (streamSize + 4095) & ~4095  // Round up to 4K

            // Grant oplock for caching - at least Level II (read caching)
            let grantedOplock: UInt8 = min(request.requestedOplockLevel, 0x01)  // Grant up to Level II

            // Create open file handle for the stream, tracking granted oplock level
            let openFile = tree.addOpenFile(path: basePath, streamName: streamName, isDirectory: false, oplockLevel: grantedOplock)

            var response = SMB2CreateResponse(
                createAction: SMB2CreateAction.opened.rawValue,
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

            var responseHeader = header
            responseHeader.flags = .serverToRedir
            responseHeader.status = NTStatus.success.rawValue
            responseHeader.credits = 1

            let encoder = SMB2Encoder()
            encoder.encodeCreateResponse(response)
            return SMBCommandResult(header: responseHeader, body: encoder.finish(), fileId: openFile.fileId)
        }

        // Determine if this should be a directory
        let isDirectoryRequest = (request.createOptions & 0x0001) != 0  // FILE_DIRECTORY_FILE

        // Get file info from backend
        let disposition = SMB2CreateDisposition(rawValue: request.createDisposition) ?? .open
        let fileInfo = try await backend.create(
            path: SMBPath(basePath),
            disposition: disposition,
            isDirectory: isDirectoryRequest,
            tree: tree
        )

        // Grant oplock for caching - at least Level II (read caching) so Finder can cache
        // Level II (0x01) = shared read caching, safe for our read-mostly workload
        let grantedOplock: UInt8 = min(request.requestedOplockLevel, 0x01)  // Grant up to Level II

        // Create open file handle, tracking granted oplock level
        let openFile = tree.addOpenFile(path: basePath, isDirectory: fileInfo.isDirectory, oplockLevel: grantedOplock)

        // Build response
        var response = SMB2CreateResponse(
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
        response.oplockLevel = grantedOplock

        // Handle AAPL extension response
        var aaplResponseData: Data?
        if let aaplReq = aaplRequest {
            // Build AAPL response with our server capabilities
            // - supportsReadDirAttr: efficient directory listings with inline metadata
            // - supportsOSXCopyfile: enables named streams for resource forks (AFP_Resource)
            // - unixBased: we support Unix-style permissions
            // Without supportsOSXCopyfile, Finder falls back to AppleDouble (._*) files
            let serverCaps: AAPLServerCaps = [.supportsReadDirAttr, .supportsOSXCopyfile, .unixBased]
            let volumeCaps: AAPLVolumeCaps = []

            var aaplResponse = AAPLServerQueryResponse(
                replyBitmap: aaplReq.requestBitmap
            )

            if aaplReq.requestBitmap.contains(.serverCaps) {
                aaplResponse.serverCapabilities = serverCaps
            }
            if aaplReq.requestBitmap.contains(.volumeCaps) {
                aaplResponse.volumeCapabilities = volumeCaps
            }
            if aaplReq.requestBitmap.contains(.modelInfo) {
                aaplResponse.modelString = "AfterTalk"
            }

            // Mark connection as AAPL-negotiated
            await context.connection.setAAPLNegotiated(
                serverCaps: serverCaps,
                clientCaps: aaplReq.clientCapabilities
            )

            // Encode AAPL response
            let responseEncoder = SMB2Encoder()
            aaplResponseData = responseEncoder.encodeAAPLServerQueryResponse(aaplResponse)

            logger.info("CREATE: AAPL response, serverCaps=\(serverCaps.rawValue), replyBitmap=\(aaplResponse.replyBitmap.rawValue)")
        }

        var responseHeader = header
        responseHeader.flags = .serverToRedir
        responseHeader.status = NTStatus.success.rawValue
        responseHeader.credits = 1

        let encoder = SMB2Encoder()

        // If AAPL response needed, we need to update the response with context info
        if let aaplData = aaplResponseData {
            // Build CREATE context for AAPL response
            var aaplContext = SMB2CreateContext(name: SMB2_CREATE_TAG_AAPL, data: aaplData)
            aaplContext.next = 0  // Last context

            // Calculate where context will be placed
            // CREATE response is 89 bytes (structureSize), context follows after padding to 8-byte boundary
            let responseBodySize = 88  // CREATE response body without context
            let paddedSize = (responseBodySize + 7) & ~7
            let contextOffset = UInt32(SMB2_HEADER_SIZE + paddedSize)

            // Encode context first to get its size
            let contextEncoder = SMB2Encoder()
            contextEncoder.encodeCreateContext(aaplContext)
            let contextData = contextEncoder.finish()

            // Update response with context info
            response.createContextsOffset = contextOffset
            response.createContextsLength = UInt32(contextData.count)

            encoder.encodeCreateResponse(response)

            // Pad to 8-byte boundary
            encoder.pad(to: 8)

            // Append context
            encoder.writeData(contextData)
        } else {
            encoder.encodeCreateResponse(response)
        }

        return SMBCommandResult(header: responseHeader, body: encoder.finish(), fileId: openFile.fileId)
    }

    private func handleClose(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext,
        previousFileId: SMB2FileId? = nil
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeCloseRequest()

        // Use previousFileId for related operations in compound requests
        let fileId = (request.fileId == .invalid && previousFileId != nil) ? previousFileId! : request.fileId
        logger.debug("CLOSE: fileId=\(fileId) (request=\(request.fileId), previous=\(String(describing: previousFileId)))")

        guard let session = await context.connection.getSession(header.sessionId) else {
            throw NTStatus.userSessionDeleted
        }

        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }

        // Get the open file to check delete-on-close flag before removing
        if let openFile = tree.getOpenFile(fileId), openFile.deleteOnClose {
            // Delete the file from the backend
            let smbPath = SMBPath(openFile.path)
            if let backend = backend {
                do {
                    try await backend.delete(path: smbPath, tree: tree)
                    logger.debug("CLOSE: Deleted file on close: '\(openFile.path)'")
                } catch {
                    // Log but don't fail the close - file might already be deleted
                    logger.warning("CLOSE: Failed to delete on close '\(openFile.path)': \(error)")
                }
            }
        }

        // Remove the open file
        _ = tree.removeOpenFile(fileId)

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
        context: SMBCommandContext,
        previousFileId: SMB2FileId? = nil
    ) async throws -> SMBCommandResult {
        let _ = try decoder.decodeFlushRequest()
        // Note: Flush doesn't use file ID in our implementation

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
        context: SMBCommandContext,
        previousFileId: SMB2FileId? = nil
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeReadRequest()

        // Use previousFileId for related operations in compound requests
        let fileId = (request.fileId == .invalid && previousFileId != nil) ? previousFileId! : request.fileId
        logger.debug("READ: offset=\(request.offset) length=\(request.length) fileId=\(fileId)")

        guard let session = await context.connection.getSession(header.sessionId) else {
            throw NTStatus.userSessionDeleted
        }

        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }

        guard let openFile = tree.getOpenFile(fileId) else {
            throw NTStatus.fileInvalidFileId
        }

        // Handle named pipe reads
        if openFile.isPipe {
            guard let pipeData = openFile.pipeData else {
                // No response data available yet
                throw NTStatus.pipeEmpty
            }

            // Return the stored response
            let data = pipeData
            openFile.pipeData = nil  // Consume the response
            logger.debug("READ from pipe: returning \(data.count) bytes")

            let response = SMB2ReadResponse(data: data)

            var responseHeader = header
            responseHeader.flags = .serverToRedir
            responseHeader.status = NTStatus.success.rawValue
            responseHeader.credits = 1

            let encoder = SMB2Encoder()
            encoder.encodeReadResponse(response)

            return SMBCommandResult(header: responseHeader, body: encoder.finish())
        }

        guard let backend = backend else {
            throw NTStatus.notSupported
        }

        // Read from stream or data fork based on openFile.streamName
        let data: Data
        if let streamName = openFile.streamName {
            data = try await backend.readStream(
                path: SMBPath(openFile.path),
                streamName: streamName,
                offset: request.offset,
                length: request.length,
                tree: tree
            )
        } else {
            data = try await backend.read(
                path: SMBPath(openFile.path),
                offset: request.offset,
                length: request.length,
                tree: tree
            )
        }

        // Per MS-SMB2 section 2.2.20: If 0 bytes returned, must return STATUS_END_OF_FILE
        if data.isEmpty {
            throw NTStatus.endOfFile
        }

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
        context: SMBCommandContext,
        previousFileId: SMB2FileId? = nil
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeWriteRequest()

        // Use previousFileId for related operations in compound requests
        let fileId = (request.fileId == .invalid && previousFileId != nil) ? previousFileId! : request.fileId
        logger.debug("WRITE: offset=\(request.offset) length=\(request.length) fileId=\(fileId)")

        guard let session = await context.connection.getSession(header.sessionId) else {
            throw NTStatus.userSessionDeleted
        }

        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }

        guard let openFile = tree.getOpenFile(fileId) else {
            throw NTStatus.fileInvalidFileId
        }

        // Handle named pipe writes
        if openFile.isPipe {
            // This is an RPC request to the srvsvc pipe
            // Build the NetShareEnumAll response
            let shares: [SMBShareInfo]
            if let backend = backend {
                shares = try await backend.listShares()
            } else {
                shares = []
            }

            let rpcResponse = buildNetShareEnumAllResponse(shares: shares, requestData: request.data)
            openFile.pipeData = rpcResponse
            logger.debug("WRITE to pipe: stored \(rpcResponse.count) bytes for READ")

            let response = SMB2WriteResponse(count: UInt32(request.data.count))

            var responseHeader = header
            responseHeader.flags = .serverToRedir
            responseHeader.status = NTStatus.success.rawValue
            responseHeader.credits = 1

            let encoder = SMB2Encoder()
            encoder.encodeWriteResponse(response)

            return SMBCommandResult(header: responseHeader, body: encoder.finish())
        }

        guard let backend = backend else {
            throw NTStatus.notSupported
        }

        // Write to stream or data fork based on openFile.streamName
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

        var responseHeader = header
        responseHeader.flags = .serverToRedir
        responseHeader.status = NTStatus.success.rawValue
        responseHeader.credits = 1

        let encoder = SMB2Encoder()
        encoder.encodeWriteResponse(response)

        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    /// Build a DCE/RPC Bind_Ack response
    private func buildDCERPCBindAck(requestData: Data) -> Data {
        // Parse call ID from request (bytes 12-15)
        var callId: UInt32 = 1
        if requestData.count >= 16 {
            callId = requestData.withUnsafeBytes { ptr -> UInt32 in
                ptr.loadUnaligned(fromByteOffset: 12, as: UInt32.self)
            }
        }

        var response = Data()

        // DCE/RPC Bind_Ack Header
        response.append(0x05)  // Version 5
        response.append(0x00)  // Version minor 0
        response.append(0x0C)  // Bind_Ack packet type
        response.append(0x03)  // Flags: first + last fragment

        // Data representation (little-endian, ASCII, IEEE float)
        response.append(contentsOf: [0x10, 0x00, 0x00, 0x00])

        // Frag length - will be filled in at the end
        let fragLengthOffset = response.count
        response.append(contentsOf: [0x00, 0x00])  // Placeholder

        response.append(contentsOf: [0x00, 0x00])  // Auth length
        response.append(contentsOf: withUnsafeBytes(of: callId.littleEndian) { Array($0) })  // Call ID

        // Max transmit frag
        response.append(contentsOf: withUnsafeBytes(of: UInt16(4280).littleEndian) { Array($0) })
        // Max receive frag
        response.append(contentsOf: withUnsafeBytes(of: UInt16(4280).littleEndian) { Array($0) })
        // Association group
        response.append(contentsOf: [0x01, 0x00, 0x00, 0x00])

        // Secondary address (port string) - "\\PIPE\\srvsvc" null terminated
        let portString = "\\PIPE\\srvsvc\0"
        let portData = portString.data(using: .ascii) ?? Data()
        response.append(contentsOf: withUnsafeBytes(of: UInt16(portData.count).littleEndian) { Array($0) })
        response.append(portData)

        // Align to 4 bytes
        while response.count % 4 != 0 {
            response.append(0x00)
        }

        // Number of results (1 context)
        response.append(0x01)
        response.append(0x00)
        response.append(0x00)
        response.append(0x00)

        // Context result - acceptance
        response.append(contentsOf: [0x00, 0x00])  // Result: acceptance
        response.append(contentsOf: [0x00, 0x00])  // Reason: not specified

        // Transfer syntax (NDR)
        // UUID: 8a885d04-1ceb-11c9-9fe8-08002b104860
        response.append(contentsOf: [0x04, 0x5d, 0x88, 0x8a])
        response.append(contentsOf: [0xeb, 0x1c])
        response.append(contentsOf: [0xc9, 0x11])
        response.append(contentsOf: [0x9f, 0xe8, 0x08, 0x00, 0x2b, 0x10, 0x48, 0x60])
        // Version 2.0
        response.append(contentsOf: [0x02, 0x00, 0x00, 0x00])

        // Fill in frag length
        let fragLength = UInt16(response.count)
        response[fragLengthOffset] = UInt8(fragLength & 0xFF)
        response[fragLengthOffset + 1] = UInt8((fragLength >> 8) & 0xFF)

        return response
    }

    /// Build a minimal DCE/RPC NetShareEnumAll response
    private func buildNetShareEnumAllResponse(shares: [SMBShareInfo], requestData: Data) -> Data {
        // Parse call ID from request DCE/RPC header (bytes 12-15)
        var callId: UInt32 = 1
        if requestData.count >= 16 {
            callId = requestData.withUnsafeBytes { ptr -> UInt32 in
                ptr.loadUnaligned(fromByteOffset: 12, as: UInt32.self)
            }
        }

        // Build the response
        var response = Data()

        // DCE/RPC Response Header (24 bytes)
        response.append(0x05)  // Version 5
        response.append(0x00)  // Version minor 0
        response.append(0x02)  // Response packet type
        response.append(0x03)  // Flags: first + last fragment
        response.append(contentsOf: [0x10, 0x00, 0x00, 0x00])  // Data representation (little-endian)

        // Frag length - will be filled in at the end
        let fragLengthOffset = response.count
        response.append(contentsOf: [0x00, 0x00])  // Placeholder for frag length

        response.append(contentsOf: [0x00, 0x00])  // Auth length (0)
        response.append(contentsOf: withUnsafeBytes(of: callId.littleEndian) { Array($0) })  // Call ID

        // Allocation hint (will fill in later)
        let allocHintOffset = response.count
        response.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Placeholder

        response.append(contentsOf: [0x00, 0x00])  // Context ID
        response.append(contentsOf: [0x00, 0x00])  // Cancel count + reserved

        // NetShareEnumAll Response Stub Data
        let stubStart = response.count

        // Level (1 = SHARE_INFO_1)
        response.append(contentsOf: withUnsafeBytes(of: UInt32(1).littleEndian) { Array($0) })

        // SHARE_ENUM_STRUCT
        response.append(contentsOf: withUnsafeBytes(of: UInt32(1).littleEndian) { Array($0) })  // Level

        // SHARE_INFO_1_CONTAINER pointer
        response.append(contentsOf: withUnsafeBytes(of: UInt32(0x00020000).littleEndian) { Array($0) })  // Referent ID

        // SHARE_INFO_1_CONTAINER
        let shareCount = UInt32(shares.count)
        response.append(contentsOf: withUnsafeBytes(of: shareCount.littleEndian) { Array($0) })  // EntriesRead

        // Pointer to share array
        if shares.isEmpty {
            response.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // NULL pointer
        } else {
            response.append(contentsOf: withUnsafeBytes(of: UInt32(0x00020004).littleEndian) { Array($0) })  // Referent ID
        }

        // Share array (conformant array)
        if !shares.isEmpty {
            response.append(contentsOf: withUnsafeBytes(of: shareCount.littleEndian) { Array($0) })  // Max count

            // First pass: SHARE_INFO_1 structures (pointers to names)
            for (index, _) in shares.enumerated() {
                // shi1_netname pointer (unique ID for each)
                response.append(contentsOf: withUnsafeBytes(of: UInt32(0x00020008 + UInt32(index) * 8).littleEndian) { Array($0) })
                // shi1_type (0 = STYPE_DISKTREE for disk share)
                response.append(contentsOf: withUnsafeBytes(of: UInt32(0).littleEndian) { Array($0) })
                // shi1_remark pointer
                response.append(contentsOf: withUnsafeBytes(of: UInt32(0x0002000C + UInt32(index) * 8).littleEndian) { Array($0) })
            }

            // Second pass: actual strings (as conformant varying strings)
            for share in shares {
                // Share name (wide string)
                let nameData = (share.name + "\0").data(using: .utf16LittleEndian) ?? Data()
                let nameLen = UInt32(share.name.count + 1)
                response.append(contentsOf: withUnsafeBytes(of: nameLen.littleEndian) { Array($0) })  // Max count
                response.append(contentsOf: withUnsafeBytes(of: UInt32(0).littleEndian) { Array($0) })  // Offset
                response.append(contentsOf: withUnsafeBytes(of: nameLen.littleEndian) { Array($0) })  // Actual count
                response.append(nameData)

                // Align to 4 bytes
                while response.count % 4 != 0 {
                    response.append(0x00)
                }

                // Remark (empty string)
                let remarkLen: UInt32 = 1
                response.append(contentsOf: withUnsafeBytes(of: remarkLen.littleEndian) { Array($0) })  // Max count
                response.append(contentsOf: withUnsafeBytes(of: UInt32(0).littleEndian) { Array($0) })  // Offset
                response.append(contentsOf: withUnsafeBytes(of: remarkLen.littleEndian) { Array($0) })  // Actual count
                response.append(contentsOf: [0x00, 0x00])  // Empty null-terminated wide string

                // Align to 4 bytes
                while response.count % 4 != 0 {
                    response.append(0x00)
                }
            }
        }

        // TotalEntries
        response.append(contentsOf: withUnsafeBytes(of: shareCount.littleEndian) { Array($0) })

        // ResumeHandle pointer (NULL)
        response.append(contentsOf: [0x00, 0x00, 0x00, 0x00])

        // Windows error code (ERROR_SUCCESS = 0)
        response.append(contentsOf: [0x00, 0x00, 0x00, 0x00])

        // Fill in frag length
        let fragLength = UInt16(response.count)
        response[fragLengthOffset] = UInt8(fragLength & 0xFF)
        response[fragLengthOffset + 1] = UInt8((fragLength >> 8) & 0xFF)

        // Fill in allocation hint (stub data size)
        let stubSize = UInt32(response.count - stubStart)
        let stubBytes = withUnsafeBytes(of: stubSize.littleEndian) { Array($0) }
        response[allocHintOffset] = stubBytes[0]
        response[allocHintOffset + 1] = stubBytes[1]
        response[allocHintOffset + 2] = stubBytes[2]
        response[allocHintOffset + 3] = stubBytes[3]

        return response
    }

    private func handleLock(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeLockRequest()
        logger.debug("LOCK: fileId=\(request.fileId) lockCount=\(request.lockCount)")

        // Validate session
        guard let session = await context.connection.getSession(context.sessionId) else {
            throw NTStatus.userSessionDeleted
        }

        // Get tree connection
        guard let tree = await session.getTreeConnection(context.treeId) else {
            throw NTStatus.networkNameDeleted
        }

        // Get open file
        guard let openFile = tree.getOpenFile(request.fileId) else {
            throw NTStatus.fileInvalid
        }

        // Process each lock element
        for lockElement in request.locks {
            let isUnlock = lockElement.flags.contains(.unlock)
            let isShared = lockElement.flags.contains(.sharedLock)
            let failImmediately = lockElement.flags.contains(.failImmediately)

            logger.debug("LOCK element: offset=\(lockElement.offset) length=\(lockElement.length) flags=\(lockElement.flags.rawValue) unlock=\(isUnlock) shared=\(isShared)")

            if isUnlock {
                // Release the lock
                let released = openFile.releaseLock(
                    offset: lockElement.offset,
                    length: lockElement.length,
                    sessionId: context.sessionId
                )
                if !released {
                    // Lock not found - return error
                    logger.warning("LOCK: unlock failed - lock not found at offset=\(lockElement.offset) length=\(lockElement.length)")
                    throw NTStatus.rangeNotLocked
                }
                logger.debug("LOCK: released lock at offset=\(lockElement.offset) length=\(lockElement.length)")
            } else {
                // Acquire the lock
                let newLock = ByteRangeLock(
                    offset: lockElement.offset,
                    length: lockElement.length,
                    isShared: isShared,
                    sessionId: context.sessionId
                )

                if let conflict = openFile.acquireLock(newLock) {
                    // Lock conflict
                    logger.debug("LOCK: conflict with existing lock at offset=\(conflict.offset) length=\(conflict.length) sessionId=\(conflict.sessionId)")

                    // If fail immediately is set (or we don't support blocking), return immediately
                    // For now, we don't support blocking locks - always fail immediately
                    if failImmediately || true {
                        throw NTStatus.lockNotGranted
                    }
                    // Future: could implement blocking by returning STATUS_PENDING and using async notification
                }
                logger.debug("LOCK: acquired lock at offset=\(lockElement.offset) length=\(lockElement.length) shared=\(isShared)")
            }
        }

        // All locks processed successfully
        var responseHeader = header
        responseHeader.flags = .serverToRedir
        responseHeader.status = NTStatus.success.rawValue
        responseHeader.credits = 1

        let encoder = SMB2Encoder()
        encoder.encodeLockResponse(SMB2LockResponse())

        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    /// Handle SMB2 CANCEL request
    ///
    /// Per MS-SMB2 section 3.3.5.16, the server MUST NOT send a response to a CANCEL request.
    /// The MessageId (or AsyncId for async operations) in the header identifies the request to cancel.
    ///
    /// Current implementation is minimal - it acknowledges the cancel but doesn't track pending operations.
    /// Full implementation would require tracking pending async operations (e.g., CHANGE_NOTIFY)
    /// and cancelling them when a matching CANCEL is received.
    private func handleCancel(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        let _ = try decoder.decodeCancelRequest()

        // Check if this is an async cancel (flags contain ASYNC_COMMAND)
        let isAsync = header.flags.contains(.asyncCommand)

        if isAsync {
            // For async cancellation, the AsyncId in the header identifies the operation to cancel
            // The AsyncId would be stored in the reserved/asyncId field for async headers
            logger.info("CANCEL: async cancel requested, asyncId=\(header.reserved)")
            // TODO: Look up and cancel the pending async operation by AsyncId
        } else {
            // For sync cancellation, the MessageId identifies the operation to cancel
            logger.info("CANCEL: sync cancel requested, messageId=\(header.messageId)")
            // TODO: Look up and cancel the pending operation by MessageId
        }

        // Per MS-SMB2 3.3.5.16: "The server MUST NOT send a response to a received SMB2 CANCEL Request."
        // Return a result with suppressResponse=true to indicate no response should be sent
        var responseHeader = header
        responseHeader.flags = .serverToRedir
        responseHeader.status = NTStatus.success.rawValue
        responseHeader.credits = 0

        return SMBCommandResult(header: responseHeader, body: Data(), suppressResponse: true)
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
        context: SMBCommandContext,
        previousFileId: SMB2FileId? = nil
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeQueryDirectoryRequest()

        // Use previousFileId for related operations in compound requests
        let fileId = (request.fileId == .invalid && previousFileId != nil) ? previousFileId! : request.fileId
        logger.debug("QUERY_DIRECTORY: pattern=\(request.fileName) class=\(request.fileInformationClass) flags=\(request.flags) fileId=\(fileId)")

        guard let session = await context.connection.getSession(header.sessionId) else {
            throw NTStatus.userSessionDeleted
        }

        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }

        guard let openFile = tree.getOpenFile(fileId) else {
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
            path: SMBPath(openFile.path),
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

        // Check if AAPL extension is negotiated for inline metadata
        let aaplEnabled = await context.connection.supportsReadDirAttr

        // Encode directory entries
        let outputBuffer = encodeDirectoryEntries(
            entries: entries,
            infoClass: request.fileInformationClass,
            maxSize: request.outputBufferLength,
            aaplEnabled: aaplEnabled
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

    /// Handle SMB2 CHANGE_NOTIFY request
    /// For now, this implements a simple version that immediately returns an empty buffer.
    /// A more complete implementation would track watchers and notify on file changes.
    private func handleChangeNotify(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext,
        previousFileId: SMB2FileId? = nil
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeChangeNotifyRequest()

        // Use previousFileId for related operations in compound requests
        let fileId = (request.fileId == .invalid && previousFileId != nil) ? previousFileId! : request.fileId

        logger.debug("CHANGE_NOTIFY: fileId=\(fileId) flags=\(request.flags.rawValue) filter=\(request.completionFilter.rawValue) outputBufLen=\(request.outputBufferLength)")

        guard let session = await context.connection.getSession(header.sessionId) else {
            throw NTStatus.userSessionDeleted
        }

        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }

        guard let openFile = tree.getOpenFile(fileId) else {
            throw NTStatus.fileInvalidFileId
        }

        logger.debug("CHANGE_NOTIFY: watching directory '\(openFile.path)' watchTree=\(request.flags.contains(.watchTree))")

        // Simple implementation: immediately return an empty buffer (no changes detected)
        // This satisfies the protocol requirements but won't trigger automatic refreshes.
        // A full implementation would:
        // 1. Register a watcher on the directory
        // 2. Pend the request (don't respond immediately)
        // 3. When a file change occurs, send the response with FILE_NOTIFY_INFORMATION
        // 4. Handle CANCEL requests to clean up pending watchers

        let response = SMB2ChangeNotifyResponse(outputBuffer: Data())

        var responseHeader = header
        responseHeader.flags = .serverToRedir
        responseHeader.status = NTStatus.success.rawValue
        responseHeader.credits = 1

        let encoder = SMB2Encoder()
        encoder.encodeChangeNotifyResponse(response)

        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    private func handleQueryInfo(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext,
        previousFileId: SMB2FileId? = nil
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeQueryInfoRequest()

        // Use previousFileId for related operations in compound requests
        let fileId = (request.fileId == .invalid && previousFileId != nil) ? previousFileId! : request.fileId
        logger.debug("QUERY_INFO: infoType=\(request.infoType) class=\(request.fileInfoClass) fileId=\(fileId)")

        guard let session = await context.connection.getSession(header.sessionId) else {
            throw NTStatus.userSessionDeleted
        }

        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }

        guard let openFile = tree.getOpenFile(fileId) else {
            throw NTStatus.fileInvalidFileId
        }

        guard let backend = backend else {
            throw NTStatus.notSupported
        }

        let outputBuffer: Data
        if request.infoType == SMB2InfoType.file.rawValue {
            // Handle FileStreamInformation specially - needs stream info from backend
            if request.fileInfoClass == SMB2FileInfoClass.streamInformation.rawValue {
                let streams = try await backend.getStreamInfo(path: SMBPath(openFile.path), tree: tree)

                // Convert to encoder format with allocation sizes
                let streamData = streams.map { stream -> (name: String, size: UInt64, allocationSize: UInt64) in
                    let allocSize = (stream.size + 4095) & ~4095  // Round up to 4K
                    return (name: stream.name, size: stream.size, allocationSize: allocSize)
                }

                let encoder = SMB2Encoder()
                encoder.encodeFileStreamInfo(streams: streamData)
                outputBuffer = encoder.finish()
            } else {
                // Other file information classes
                let fileInfo = try await backend.getFileInfo(path: SMBPath(openFile.path), tree: tree)
                outputBuffer = encodeFileInfo(
                    fileInfo: fileInfo,
                    infoClass: request.fileInfoClass
                )
            }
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

    // FileInfoClass values for SET_INFO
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

        // Use previousFileId for related operations in compound requests
        let fileId = (request.fileId == .invalid && previousFileId != nil) ? previousFileId! : request.fileId
        logger.debug("SET_INFO: infoType=\(request.infoType) class=\(request.fileInfoClass) fileId=\(fileId) bufLen=\(request.buffer.count)")

        guard let session = await context.connection.getSession(header.sessionId) else {
            throw NTStatus.userSessionDeleted
        }

        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }

        guard let openFile = tree.getOpenFile(fileId) else {
            throw NTStatus.invalidHandle
        }

        // Only handle file info type (0x01)
        guard request.infoType == SMB2InfoType.file.rawValue else {
            throw NTStatus.invalidInfoClass
        }

        let buffer = request.buffer

        guard let backend = backend else {
            throw NTStatus.accessDenied
        }

        switch request.fileInfoClass {
        case FileBasicInformation:
            // FileBasicInformation: Set timestamps and attributes
            // Format: CreationTime(8), LastAccessTime(8), LastWriteTime(8), ChangeTime(8), FileAttributes(4)
            guard buffer.count >= 36 else {
                throw NTStatus.infoLengthMismatch
            }

            let creationTime = buffer.readUInt64LE(at: 0)
            let lastAccessTime = buffer.readUInt64LE(at: 8)
            let lastWriteTime = buffer.readUInt64LE(at: 16)
            // changeTime at offset 24 (we don't use it separately)
            // attributes at offset 32 (we don't modify attributes for now)

            // Convert FILETIME to Date (0 or -1 means don't change)
            let creationDate = SMBFileInfoResponse.fileTimeToDate(creationTime)
            let modificationDate = SMBFileInfoResponse.fileTimeToDate(lastWriteTime)

            // We ignore lastAccessTime for Classic Mac systems (no concept of access time)
            _ = lastAccessTime

            if creationDate != nil || modificationDate != nil {
                let smbPath = SMBPath(openFile.path)
                try await backend.setFileTimestamps(
                    path: smbPath,
                    creationTime: creationDate,
                    modificationTime: modificationDate,
                    tree: tree
                )
            }
            logger.debug("SET_INFO: FileBasicInformation for '\(openFile.path)'")

        case FileDispositionInformation:
            // FileDispositionInformation: Mark for delete on close
            // Format: DeletePending (1 byte)
            guard buffer.count >= 1 else {
                throw NTStatus.infoLengthMismatch
            }

            let deletePending = buffer[0] != 0
            openFile.deleteOnClose = deletePending
            logger.debug("SET_INFO: FileDispositionInformation deleteOnClose=\(deletePending) for '\(openFile.path)'")

        case FileRenameInformation:
            // FileRenameInformation: Rename file
            // Format: ReplaceIfExists(1), Reserved(7), RootDirectory(8), FileNameLength(4), FileName(var)
            guard buffer.count >= 20 else {
                throw NTStatus.infoLengthMismatch
            }

            // let replaceIfExists = buffer[0] != 0  // We ignore this for now
            // RootDirectory at offset 8 (8 bytes) - we only support same-directory renames
            let fileNameLength = buffer.readUInt32LE(at: 16)

            guard buffer.count >= 20 + Int(fileNameLength) else {
                throw NTStatus.infoLengthMismatch
            }

            // Parse UTF-16LE filename
            let fileNameData = buffer.subdata(in: 20..<(20 + Int(fileNameLength)))
            guard let newFileName = String(data: fileNameData, encoding: .utf16LittleEndian) else {
                throw NTStatus.invalidParameter
            }

            // Build new path (same directory, new name)
            let oldPath = SMBPath(openFile.path)
            let newPath = SMBPath(components: oldPath.parent.components + [newFileName])

            try await backend.rename(oldPath: oldPath, newPath: newPath, tree: tree)
            logger.debug("SET_INFO: FileRenameInformation '\(openFile.path)' -> '\(newPath.cacheKey)'")

        case FileEndOfFileInformation:
            // FileEndOfFileInformation: Truncate/extend file
            // Format: EndOfFile (8 bytes)
            guard buffer.count >= 8 else {
                throw NTStatus.infoLengthMismatch
            }

            let endOfFile = buffer.readUInt64LE(at: 0)
            let smbPath = SMBPath(openFile.path)
            try await backend.truncateFile(path: smbPath, newSize: endOfFile, tree: tree)
            logger.debug("SET_INFO: FileEndOfFileInformation size=\(endOfFile) for '\(openFile.path)'")

        default:
            // Unknown info class - log and succeed silently for compatibility
            logger.warning("SET_INFO: Unhandled fileInfoClass=\(request.fileInfoClass) for '\(openFile.path)'")
        }

        var responseHeader = header
        responseHeader.flags = .serverToRedir
        responseHeader.status = NTStatus.success.rawValue
        responseHeader.credits = 1

        let encoder = SMB2Encoder()
        encoder.encodeSetInfoResponse(SMB2SetInfoResponse())

        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }

    /// FSCTL_PIPE_TRANSACT - combined write/read for named pipes
    private let FSCTL_PIPE_TRANSACT: UInt32 = 0x0011C017

    /// FSCTL_SRV_ENUMERATE_SNAPSHOTS - enumerate VSS snapshots
    private let FSCTL_SRV_ENUMERATE_SNAPSHOTS: UInt32 = 0x00140078

    private func handleIoctl(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext,
        previousFileId: SMB2FileId? = nil
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeIoctlRequest()

        logger.debug("IOCTL: ctlCode=0x\(String(request.ctlCode, radix: 16))")

        // Handle FSCTL_PIPE_TRANSACT for named pipes (used for RPC)
        if request.ctlCode == FSCTL_PIPE_TRANSACT {
            guard let session = await context.connection.getSession(header.sessionId) else {
                throw NTStatus.userSessionDeleted
            }

            guard let tree = await session.getTreeConnection(header.treeId) else {
                throw NTStatus.networkNameDeleted
            }

            // Use previousFileId for related operations in compound requests
            let fileId = (request.fileId == .invalid && previousFileId != nil) ? previousFileId! : request.fileId
            guard let openFile = tree.getOpenFile(fileId), openFile.isPipe else {
                throw NTStatus.invalidHandle
            }

            let inputHex = request.inputBuffer.prefix(32).map { String(format: "%02x", $0) }.joined(separator: " ")
            logger.debug("FSCTL_PIPE_TRANSACT on pipe '\(openFile.path)': input=\(request.inputBuffer.count) bytes: \(inputHex)...")

            // Parse DCE/RPC packet type (byte 2)
            guard request.inputBuffer.count >= 3 else {
                throw NTStatus.invalidParameter
            }
            let rpcPacketType = request.inputBuffer[2]
            logger.debug("DCE/RPC version=\(request.inputBuffer[0]).\(request.inputBuffer[1]) packet type: 0x\(String(rpcPacketType, radix: 16))")

            let rpcResponse: Data
            if rpcPacketType == 0x0B {
                // Bind request - respond with Bind_Ack
                rpcResponse = buildDCERPCBindAck(requestData: request.inputBuffer)
                let outputHex = rpcResponse.prefix(32).map { String(format: "%02x", $0) }.joined(separator: " ")
                logger.debug("FSCTL_PIPE_TRANSACT: returning Bind_Ack (\(rpcResponse.count) bytes): \(outputHex)...")
            } else if rpcPacketType == 0x00 {
                // Request - respond with NetShareEnumAll
                let shares: [SMBShareInfo]
                if let backend = backend {
                    shares = try await backend.listShares()
                } else {
                    shares = []
                }
                rpcResponse = buildNetShareEnumAllResponse(shares: shares, requestData: request.inputBuffer)
                let outputHex = rpcResponse.prefix(32).map { String(format: "%02x", $0) }.joined(separator: " ")
                logger.debug("FSCTL_PIPE_TRANSACT: returning NetShareEnumAll (\(rpcResponse.count) bytes): \(outputHex)...")
            } else {
                logger.warning("Unknown DCE/RPC packet type: 0x\(String(rpcPacketType, radix: 16))")
                throw NTStatus.notSupported
            }

            var response = SMB2IoctlResponse(
                ctlCode: request.ctlCode,
                fileId: request.fileId,
                outputBuffer: rpcResponse
            )
            response.flags = request.flags

            var responseHeader = header
            responseHeader.flags = .serverToRedir
            responseHeader.status = NTStatus.success.rawValue
            responseHeader.credits = 1

            let encoder = SMB2Encoder()
            encoder.encodeIoctlResponse(response)

            return SMBCommandResult(header: responseHeader, body: encoder.finish())
        }

        // Handle FSCTL_SRV_ENUMERATE_SNAPSHOTS - return empty snapshot list
        if request.ctlCode == FSCTL_SRV_ENUMERATE_SNAPSHOTS {
            logger.debug("FSCTL_SRV_ENUMERATE_SNAPSHOTS: returning empty snapshot list")

            // Response: NumberOfSnapShots (4) + NumberOfSnapShotsReturned (4) + SnapShotArraySize (4)
            var outputBuffer = Data(count: 12)
            outputBuffer[0...3] = Data([0, 0, 0, 0])  // NumberOfSnapShots = 0
            outputBuffer[4...7] = Data([0, 0, 0, 0])  // NumberOfSnapShotsReturned = 0
            outputBuffer[8...11] = Data([0, 0, 0, 0]) // SnapShotArraySize = 0

            let response = SMB2IoctlResponse(
                ctlCode: request.ctlCode,
                fileId: request.fileId,
                outputBuffer: outputBuffer
            )

            var responseHeader = header
            responseHeader.flags = .serverToRedir
            responseHeader.status = NTStatus.success.rawValue
            responseHeader.credits = 1

            let encoder = SMB2Encoder()
            encoder.encodeIoctlResponse(response)

            return SMBCommandResult(header: responseHeader, body: encoder.finish())
        }

        // Most IOCTLs are not supported in our minimal implementation
        logger.debug("IOCTL 0x\(String(request.ctlCode, radix: 16)): not supported")
        throw NTStatus.notSupported
    }

    // MARK: - Helpers

    /// Parse SMB stream path: "file.txt:AFP_Resource:$DATA" -> ("file.txt", "AFP_Resource")
    private func parseStreamPath(_ path: String) -> (basePath: String, streamName: String?) {
        guard !path.isEmpty, let colonIndex = path.firstIndex(of: ":") else {
            return (path, nil)
        }
        let basePath = String(path[..<colonIndex])
        var streamPart = String(path[path.index(after: colonIndex)...])

        // Remove :$DATA suffix if present
        if streamPart.hasSuffix(":$DATA") {
            streamPart = String(streamPart.dropLast(6))
        }
        if streamPart.isEmpty { return (basePath, nil) }

        // Normalize common stream names
        switch streamPart.lowercased() {
        case "afp_resource", "com.apple.resourcefork":
            return (basePath, "AFP_Resource")
        case "afp_afpinfo", "com.apple.finderinfo":
            return (basePath, "AFP_AfpInfo")
        default:
            return (basePath, streamPart)
        }
    }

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
        maxSize: UInt32,
        aaplEnabled: Bool = false
    ) -> Data {
        let encoder = SMB2Encoder()
        var remainingSize = Int(maxSize)
        var previousEntryStart: Int? = nil

        for (index, entry) in entries.enumerated() {
            let entryStart = encoder.count

            // Encode based on info class
            // When AAPL is enabled, use repurposed fields for inline metadata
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
                fileName: entry.fileName,
                aaplEnabled: aaplEnabled,
                resourceForkSize: entry.resourceForkSize,
                finderInfo: entry.finderInfo,
                unixMode: entry.unixMode,
                maxAccess: entry.maxAccess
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
            // FILE_CASE_SENSITIVE_SEARCH (0x01) + FILE_CASE_PRESERVED_NAMES (0x02) + FILE_NAMED_STREAMS (0x00040000)
            // FILE_NAMED_STREAMS is required for Finder to use stream syntax instead of AppleDouble
            encoder.encodeFSAttributeInfo(
                fileSystemAttributes: 0x00040003,
                maximumComponentNameLength: 255,
                fileSystemName: "AfterTalk"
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

    // MARK: - OPLOCK_BREAK

    /// Handle OPLOCK_BREAK acknowledgment from client
    /// MS-SMB2 Section 3.3.5.22
    ///
    /// This is called when a client acknowledges an oplock break notification we sent.
    /// In our minimal implementation, we don't actually send oplock break notifications
    /// (we never forcibly break an oplock), but we still need to handle the case where
    /// a client sends an acknowledgment for an oplock level change.
    private func handleOplockBreak(
        header: SMB2Header,
        decoder: SMB2Decoder,
        context: SMBCommandContext
    ) async throws -> SMBCommandResult {
        let request = try decoder.decodeOplockBreakAcknowledgment()

        logger.debug("OPLOCK_BREAK: acknowledgment received, fileId=\(request.fileId), requestedLevel=\(request.oplockLevel)")

        guard let session = await context.connection.getSession(header.sessionId) else {
            throw NTStatus.userSessionDeleted
        }

        guard let tree = await session.getTreeConnection(header.treeId) else {
            throw NTStatus.networkNameDeleted
        }

        guard let openFile = tree.getOpenFile(request.fileId) else {
            throw NTStatus.invalidHandle
        }

        // Validate the requested oplock level transition
        // Per MS-SMB2, the only valid transitions are:
        // - Batch/Exclusive -> Level II or None
        // - Level II -> None
        let currentLevel = openFile.oplockLevel
        let requestedLevel = request.oplockLevel

        // Validate the transition is a downgrade (not an upgrade)
        let isValidTransition: Bool
        switch currentLevel {
        case SMB2OplockLevel.batch.rawValue, SMB2OplockLevel.exclusive.rawValue:
            // Can downgrade to Level II or None
            isValidTransition = requestedLevel == SMB2OplockLevel.levelII.rawValue ||
                               requestedLevel == SMB2OplockLevel.none.rawValue
        case SMB2OplockLevel.levelII.rawValue:
            // Can only downgrade to None
            isValidTransition = requestedLevel == SMB2OplockLevel.none.rawValue
        case SMB2OplockLevel.none.rawValue:
            // Already at None - accept but it's a no-op
            isValidTransition = requestedLevel == SMB2OplockLevel.none.rawValue
        default:
            // Unknown current level - be permissive
            isValidTransition = true
        }

        if !isValidTransition {
            logger.warning("OPLOCK_BREAK: invalid oplock transition from \(currentLevel) to \(requestedLevel)")
            throw NTStatus.invalidOplockProtocol
        }

        // Update the tracked oplock level
        openFile.oplockLevel = requestedLevel
        logger.debug("OPLOCK_BREAK: oplock level changed from \(currentLevel) to \(requestedLevel) for '\(openFile.path)'")

        // Build response (echoes back the new oplock level)
        let response = SMB2OplockBreak(oplockLevel: requestedLevel, fileId: request.fileId)

        var responseHeader = header
        responseHeader.flags = .serverToRedir
        responseHeader.status = NTStatus.success.rawValue
        responseHeader.credits = 1

        let encoder = SMB2Encoder()
        encoder.encodeOplockBreakResponse(response)

        return SMBCommandResult(header: responseHeader, body: encoder.finish())
    }
}
