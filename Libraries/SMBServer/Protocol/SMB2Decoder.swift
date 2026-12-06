// SMB2Decoder.swift
// SMBServer
//
// Parses SMB2 messages from wire format (little-endian)

import Foundation

/// Error type for SMB2 decoding errors
public enum SMB2DecoderError: Error, Sendable {
    case insufficientData(expected: Int, available: Int)
    case invalidProtocolId(UInt32)
    case invalidStructureSize(expected: UInt16, got: UInt16)
    case unknownCommand(UInt16)
    case invalidDialect(UInt16)
    case bufferOverrun
    case invalidString
}

/// Decodes SMB2 messages from wire format
public final class SMB2Decoder {
    /// Maximum number of lock elements permitted in a single LOCK request
    public static let maxLockCount: Int = 1024
    /// Maximum number of CREATE contexts permitted in a single CREATE request
    public static let maxCreateContexts: Int = 64

    private let data: Data
    private var offset: Int
    /// Byte offset where the SMB2 header began (nil if decoding a body-only buffer without header)
    private var headerBaseOffset: Int?

    public init(data: Data) {
        self.data = data
        self.offset = 0
        self.headerBaseOffset = nil
    }

    /// Reset to beginning of data
    public func reset() {
        offset = 0
        headerBaseOffset = nil
    }

    /// Current position in data
    public var position: Int {
        offset
    }

    /// Remaining bytes available
    public var remaining: Int {
        data.count - offset
    }

    /// Skip a number of bytes
    public func skip(_ count: Int) throws {
        guard count >= 0, count <= data.count - offset else {
            throw SMB2DecoderError.insufficientData(expected: max(0, count), available: remaining)
        }
        offset += count
    }

    /// Seek to an absolute position
    public func seek(to position: Int) throws {
        guard position >= 0 && position <= data.count else {
            throw SMB2DecoderError.bufferOverrun
        }
        offset = position
    }

    /// Resolve a wire offset (measured from start of SMB2 header) to an index inside `data`,
    /// validating bounds and advancing to that offset.
    private func seekToWireField(wireOffset: Int, length: Int) throws {
        guard length >= 0 else {
            throw SMB2DecoderError.bufferOverrun
        }
        let target: Int
        if let base = headerBaseOffset {
            // Full SMB2 message (header + body): wireOffset is relative to header start
            target = base + wireOffset
        } else {
            // Standalone body-only buffer (unit tests): wireOffset includes the 64-byte header
            target = wireOffset - SMB2_HEADER_SIZE
        }
        guard target >= offset, target <= data.count, length <= data.count - target else {
            throw SMB2DecoderError.bufferOverrun
        }
        offset = target
    }

    // MARK: - Primitive Types

    public func readUInt8() throws -> UInt8 {
        guard 1 <= data.count - offset else {
            throw SMB2DecoderError.insufficientData(expected: 1, available: remaining)
        }
        let value = data[data.startIndex + offset]
        offset += 1
        return value
    }

    public func readUInt16() throws -> UInt16 {
        guard 2 <= data.count - offset else {
            throw SMB2DecoderError.insufficientData(expected: 2, available: remaining)
        }
        let value = data.withUnsafeBytes { ptr -> UInt16 in
            ptr.loadUnaligned(fromByteOffset: offset, as: UInt16.self)
        }
        offset += 2
        return UInt16(littleEndian: value)
    }

    public func readUInt32() throws -> UInt32 {
        guard 4 <= data.count - offset else {
            throw SMB2DecoderError.insufficientData(expected: 4, available: remaining)
        }
        let value = data.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
        }
        offset += 4
        return UInt32(littleEndian: value)
    }

    public func readUInt64() throws -> UInt64 {
        guard 8 <= data.count - offset else {
            throw SMB2DecoderError.insufficientData(expected: 8, available: remaining)
        }
        let value = data.withUnsafeBytes { ptr -> UInt64 in
            ptr.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
        }
        offset += 8
        return UInt64(littleEndian: value)
    }

    public func readData(_ count: Int) throws -> Data {
        guard count >= 0, count <= data.count - offset else {
            throw SMB2DecoderError.insufficientData(expected: max(0, count), available: remaining)
        }
        let start = data.startIndex + offset
        let value = Data(data[start..<(start + count)])
        offset += count
        return value
    }

    public func readBytes(_ count: Int) throws -> [UInt8] {
        guard count >= 0, count <= data.count - offset else {
            throw SMB2DecoderError.insufficientData(expected: max(0, count), available: remaining)
        }
        let start = data.startIndex + offset
        let value = Array(data[start..<(start + count)])
        offset += count
        return value
    }

    public func readUUID() throws -> UUID {
        // UUID is stored in Microsoft GUID format (mixed-endian)
        let data1 = try readUInt32()
        let data2 = try readUInt16()
        let data3 = try readUInt16()
        let bytes = try readBytes(8)

        // Convert back from GUID format
        let uuid = UUID(uuid: (
            UInt8(data1 & 0xFF),
            UInt8((data1 >> 8) & 0xFF),
            UInt8((data1 >> 16) & 0xFF),
            UInt8((data1 >> 24) & 0xFF),
            UInt8(data2 & 0xFF),
            UInt8((data2 >> 8) & 0xFF),
            UInt8(data3 & 0xFF),
            UInt8((data3 >> 8) & 0xFF),
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7]
        ))
        return uuid
    }

    public func readFileId() throws -> SMB2FileId {
        let persistent = try readUInt64()
        let volatile = try readUInt64()
        return SMB2FileId(persistent: persistent, volatile: volatile)
    }

    /// Read a UTF-16LE string of specified byte length
    public func readUTF16LE(byteCount: Int) throws -> String {
        guard byteCount >= 0 else {
            throw SMB2DecoderError.bufferOverrun
        }
        guard byteCount > 0 else {
            return ""
        }
        let bytes = try readData(byteCount)
        guard let string = String(data: bytes, encoding: .utf16LittleEndian) else {
            throw SMB2DecoderError.invalidString
        }
        // Remove null terminator if present
        return string.replacingOccurrences(of: "\0", with: "")
    }

    // MARK: - Header

    public func decodeHeader() throws -> SMB2Header {
        let startPos = offset
        let protocolId = try readUInt32()
        guard protocolId == SMB2_PROTOCOL_ID else {
            throw SMB2DecoderError.invalidProtocolId(protocolId)
        }

        let structureSize = try readUInt16()
        guard structureSize == 64 else {
            throw SMB2DecoderError.invalidStructureSize(expected: 64, got: structureSize)
        }

        let creditCharge = try readUInt16()
        let status = try readUInt32()

        let commandRaw = try readUInt16()
        guard let command = SMB2Command(rawValue: commandRaw) else {
            throw SMB2DecoderError.unknownCommand(commandRaw)
        }

        let credits = try readUInt16()
        let flags = SMB2Flags(rawValue: try readUInt32())
        let nextCommand = try readUInt32()
        let messageId = try readUInt64()
        let reserved = try readUInt32()
        let treeId = try readUInt32()
        let sessionId = try readUInt64()
        let sig0 = try readUInt64()
        let sig1 = try readUInt64()

        headerBaseOffset = startPos

        return SMB2Header(
            protocolId: protocolId,
            structureSize: structureSize,
            creditCharge: creditCharge,
            status: status,
            command: command,
            credits: credits,
            flags: flags,
            nextCommand: nextCommand,
            messageId: messageId,
            reserved: reserved,
            treeId: treeId,
            sessionId: sessionId,
            signature: (sig0, sig1)
        )
    }

    // MARK: - Requests

    public func decodeNegotiateRequest() throws -> SMB2NegotiateRequest {
        let _ = try readUInt16()  // structureSize (should be 36)
        let dialectCount = try readUInt16()
        let securityMode = SMB2SecurityMode(rawValue: try readUInt16())
        let _ = try readUInt16() // Reserved
        let capabilities = SMB2Capabilities(rawValue: try readUInt32())
        let clientGuid = try readUUID()

        // NegotiateContextOffset/Count or ClientStartTime depending on dialect
        let _ = try readUInt32()  // negotiateContextOffset
        let _ = try readUInt16()  // negotiateContextCount
        let _ = try readUInt16()  // Reserved2

        // Read dialects
        var dialects: [SMB2Dialect] = []
        for _ in 0..<dialectCount {
            let dialectRaw = try readUInt16()
            if let dialect = SMB2Dialect(rawValue: dialectRaw) {
                dialects.append(dialect)
            }
        }

        var request = SMB2NegotiateRequest()
        request.dialectCount = dialectCount
        request.securityMode = securityMode
        request.capabilities = capabilities
        request.clientGuid = clientGuid
        request.dialects = dialects
        return request
    }

    public func decodeSessionSetupRequest() throws -> SMB2SessionSetupRequest {
        let _ = try readUInt16()  // structureSize
        let flags = try readUInt8()
        let securityMode = SMB2SecurityMode(rawValue: UInt16(try readUInt8()))
        let capabilities = SMB2Capabilities(rawValue: try readUInt32())
        let channel = try readUInt32()
        let securityBufferOffset = try readUInt16()
        let securityBufferLength = try readUInt16()
        let previousSessionId = try readUInt64()

        // Read security buffer
        let securityBuffer: Data
        if securityBufferLength > 0 {
            try seekToWireField(wireOffset: Int(securityBufferOffset), length: Int(securityBufferLength))
            securityBuffer = try readData(Int(securityBufferLength))
        } else {
            securityBuffer = Data()
        }

        var request = SMB2SessionSetupRequest()
        request.flags = flags
        request.securityMode = securityMode
        request.capabilities = capabilities
        request.channel = channel
        request.securityBufferOffset = securityBufferOffset
        request.securityBufferLength = securityBufferLength
        request.previousSessionId = previousSessionId
        request.securityBuffer = securityBuffer
        return request
    }

    public func decodeLogoffRequest() throws -> SMB2LogoffRequest {
        let _ = try readUInt16()  // structureSize
        let _ = try readUInt16()  // reserved
        return SMB2LogoffRequest()
    }

    public func decodeTreeConnectRequest() throws -> SMB2TreeConnectRequest {
        let _ = try readUInt16()  // structureSize
        let flags = try readUInt16()
        let pathOffset = try readUInt16()
        let pathLength = try readUInt16()

        // Read path (offset is from start of SMB2 header)
        let path: String
        if pathLength > 0 {
            try seekToWireField(wireOffset: Int(pathOffset), length: Int(pathLength))
            path = try readUTF16LE(byteCount: Int(pathLength))
        } else {
            path = ""
        }

        var request = SMB2TreeConnectRequest()
        request.flags = flags
        request.pathOffset = pathOffset
        request.pathLength = pathLength
        request.path = path
        return request
    }

    public func decodeTreeDisconnectRequest() throws -> SMB2TreeDisconnectRequest {
        let _ = try readUInt16()  // structureSize
        let _ = try readUInt16()  // reserved
        return SMB2TreeDisconnectRequest()
    }

    public func decodeCreateRequest() throws -> SMB2CreateRequest {
        let _ = try readUInt16()  // structureSize
        let securityFlags = try readUInt8()
        let requestedOplockLevel = try readUInt8()
        let impersonationLevel = try readUInt32()
        let smbCreateFlags = try readUInt64()
        let reserved = try readUInt64()
        let desiredAccess = try readUInt32()
        let fileAttributes = try readUInt32()
        let shareAccess = try readUInt32()
        let createDisposition = try readUInt32()
        let createOptions = try readUInt32()
        let nameOffset = try readUInt16()
        let nameLength = try readUInt16()
        let createContextsOffset = try readUInt32()
        let createContextsLength = try readUInt32()

        // Read filename (offset is from start of SMB2 header)
        let fileName: String
        if nameLength > 0 {
            try seekToWireField(wireOffset: Int(nameOffset), length: Int(nameLength))
            fileName = try readUTF16LE(byteCount: Int(nameLength))
        } else {
            fileName = ""
        }

        var request = SMB2CreateRequest()
        request.securityFlags = securityFlags
        request.requestedOplockLevel = requestedOplockLevel
        request.impersonationLevel = impersonationLevel
        request.smbCreateFlags = smbCreateFlags
        request.reserved = reserved
        request.desiredAccess = desiredAccess
        request.fileAttributes = fileAttributes
        request.shareAccess = shareAccess
        request.createDisposition = createDisposition
        request.createOptions = createOptions
        request.nameOffset = nameOffset
        request.nameLength = nameLength
        request.createContextsOffset = createContextsOffset
        request.createContextsLength = createContextsLength
        request.name = fileName
        return request
    }

    public func decodeCloseRequest() throws -> SMB2CloseRequest {
        let _ = try readUInt16()  // structureSize
        let flags = try readUInt16()
        let _ = try readUInt32()  // reserved
        let fileId = try readFileId()

        var request = SMB2CloseRequest()
        request.flags = flags
        request.fileId = fileId
        return request
    }

    public func decodeReadRequest() throws -> SMB2ReadRequest {
        let _ = try readUInt16()  // structureSize
        let padding = try readUInt8()
        let flags = try readUInt8()
        let length = try readUInt32()
        let readOffset = try readUInt64()
        let fileId = try readFileId()
        let minimumCount = try readUInt32()
        let channel = try readUInt32()
        let remainingBytes = try readUInt32()
        let readChannelInfoOffset = try readUInt16()
        let readChannelInfoLength = try readUInt16()

        var request = SMB2ReadRequest()
        request.padding = padding
        request.flags = flags
        request.length = length
        request.offset = readOffset
        request.fileId = fileId
        request.minimumCount = minimumCount
        request.channel = channel
        request.remainingBytes = remainingBytes
        request.readChannelInfoOffset = readChannelInfoOffset
        request.readChannelInfoLength = readChannelInfoLength
        return request
    }

    public func decodeWriteRequest() throws -> SMB2WriteRequest {
        let _ = try readUInt16()  // structureSize
        let dataOffset = try readUInt16()
        let length = try readUInt32()
        let writeOffset = try readUInt64()
        let fileId = try readFileId()
        let channel = try readUInt32()
        let remainingBytes = try readUInt32()
        let writeChannelInfoOffset = try readUInt16()
        let writeChannelInfoLength = try readUInt16()
        let flags = try readUInt32()

        // Read data (offset is from start of SMB2 header)
        let data: Data
        if length > 0 {
            guard let byteLen = Int(exactly: length) else {
                throw SMB2DecoderError.bufferOverrun
            }
            try seekToWireField(wireOffset: Int(dataOffset), length: byteLen)
            data = try readData(byteLen)
        } else {
            data = Data()
        }

        var request = SMB2WriteRequest()
        request.dataOffset = dataOffset
        request.length = length
        request.offset = writeOffset
        request.fileId = fileId
        request.channel = channel
        request.remainingBytes = remainingBytes
        request.writeChannelInfoOffset = writeChannelInfoOffset
        request.writeChannelInfoLength = writeChannelInfoLength
        request.flags = flags
        request.data = data
        return request
    }

    public func decodeFlushRequest() throws -> SMB2FlushRequest {
        let _ = try readUInt16()  // structureSize
        let _ = try readUInt16()  // reserved1
        let _ = try readUInt32()  // reserved2
        let fileId = try readFileId()

        var request = SMB2FlushRequest()
        request.fileId = fileId
        return request
    }

    public func decodeLockRequest() throws -> SMB2LockRequest {
        let _ = try readUInt16()  // structureSize
        let lockCount = try readUInt16()
        let lockSequence = try readUInt32()
        let fileId = try readFileId()

        // Bound lockCount before allocating to prevent OOM from hostile lock requests
        let count = Int(lockCount)
        guard count <= Self.maxLockCount, count * 24 <= remaining else {
            throw SMB2DecoderError.insufficientData(expected: count * 24, available: remaining)
        }

        // Parse the locks array (each element is 24 bytes)
        var locks: [SMB2LockElement] = []
        locks.reserveCapacity(count)
        for _ in 0..<lockCount {
            let lockOffset = try readUInt64()
            let lockLength = try readUInt64()
            let flags = SMB2LockFlags(rawValue: try readUInt32())
            let reserved = try readUInt32()
            locks.append(SMB2LockElement(
                offset: lockOffset,
                length: lockLength,
                flags: flags,
                reserved: reserved
            ))
        }

        var request = SMB2LockRequest()
        request.lockCount = lockCount
        request.lockSequence = lockSequence
        request.fileId = fileId
        request.locks = locks
        return request
    }

    public func decodeEchoRequest() throws -> SMB2EchoRequest {
        let _ = try readUInt16()  // structureSize
        let _ = try readUInt16()  // reserved
        return SMB2EchoRequest()
    }

    public func decodeCancelRequest() throws -> SMB2CancelRequest {
        let _ = try readUInt16()  // structureSize
        let _ = try readUInt16()  // reserved
        return SMB2CancelRequest()
    }

    public func decodeQueryDirectoryRequest() throws -> SMB2QueryDirectoryRequest {
        let _ = try readUInt16()  // structureSize
        let fileInformationClass = try readUInt8()
        let flags = try readUInt8()
        let fileIndex = try readUInt32()
        let fileId = try readFileId()
        let fileNameOffset = try readUInt16()
        let fileNameLength = try readUInt16()
        let outputBufferLength = try readUInt32()

        // Read filename pattern (offset is from start of SMB2 header)
        let fileName: String
        if fileNameLength > 0 {
            try seekToWireField(wireOffset: Int(fileNameOffset), length: Int(fileNameLength))
            fileName = try readUTF16LE(byteCount: Int(fileNameLength))
        } else {
            fileName = "*"
        }

        var request = SMB2QueryDirectoryRequest()
        request.fileInformationClass = fileInformationClass
        request.flags = flags
        request.fileIndex = fileIndex
        request.fileId = fileId
        request.fileNameOffset = fileNameOffset
        request.fileNameLength = fileNameLength
        request.outputBufferLength = outputBufferLength
        request.fileName = fileName
        return request
    }

    public func decodeQueryInfoRequest() throws -> SMB2QueryInfoRequest {
        let _ = try readUInt16()  // structureSize
        let infoType = try readUInt8()
        let fileInfoClass = try readUInt8()
        let outputBufferLength = try readUInt32()
        let inputBufferOffset = try readUInt16()
        let _ = try readUInt16()  // reserved
        let inputBufferLength = try readUInt32()
        let additionalInformation = try readUInt32()
        let flags = try readUInt32()
        let fileId = try readFileId()

        var request = SMB2QueryInfoRequest()
        request.infoType = infoType
        request.fileInfoClass = fileInfoClass
        request.outputBufferLength = outputBufferLength
        request.inputBufferOffset = inputBufferOffset
        request.inputBufferLength = inputBufferLength
        request.additionalInformation = additionalInformation
        request.flags = flags
        request.fileId = fileId
        return request
    }

    public func decodeSetInfoRequest() throws -> SMB2SetInfoRequest {
        let _ = try readUInt16()  // structureSize
        let infoType = try readUInt8()
        let fileInfoClass = try readUInt8()
        let bufferLength = try readUInt32()
        let bufferOffset = try readUInt16()
        let _ = try readUInt16()  // reserved
        let additionalInformation = try readUInt32()
        let fileId = try readFileId()

        // Read buffer (offset is from start of SMB2 header)
        let buffer: Data
        if bufferLength > 0 {
            guard let byteLen = Int(exactly: bufferLength) else {
                throw SMB2DecoderError.bufferOverrun
            }
            try seekToWireField(wireOffset: Int(bufferOffset), length: byteLen)
            buffer = try readData(byteLen)
        } else {
            buffer = Data()
        }

        var request = SMB2SetInfoRequest()
        request.infoType = infoType
        request.fileInfoClass = fileInfoClass
        request.bufferLength = bufferLength
        request.bufferOffset = bufferOffset
        request.additionalInformation = additionalInformation
        request.fileId = fileId
        request.buffer = buffer
        return request
    }

    public func decodeIoctlRequest() throws -> SMB2IoctlRequest {
        let _ = try readUInt16()  // structureSize
        let _ = try readUInt16()  // reserved
        let ctlCode = try readUInt32()
        let fileId = try readFileId()
        let inputOffset = try readUInt32()
        let inputCount = try readUInt32()
        let maxInputResponse = try readUInt32()
        let outputOffset = try readUInt32()
        let outputCount = try readUInt32()
        let maxOutputResponse = try readUInt32()
        let flags = try readUInt32()
        let _ = try readUInt32()  // reserved2

        // Read input buffer if present
        let inputBuffer: Data
        if inputCount > 0 {
            guard let byteLen = Int(exactly: inputCount), let inOff = Int(exactly: inputOffset) else {
                throw SMB2DecoderError.bufferOverrun
            }
            try seekToWireField(wireOffset: inOff, length: byteLen)
            inputBuffer = try readData(byteLen)
        } else {
            inputBuffer = Data()
        }

        var request = SMB2IoctlRequest()
        request.ctlCode = ctlCode
        request.fileId = fileId
        request.inputOffset = inputOffset
        request.inputCount = inputCount
        request.maxInputResponse = maxInputResponse
        request.outputOffset = outputOffset
        request.outputCount = outputCount
        request.maxOutputResponse = maxOutputResponse
        request.flags = flags
        request.inputBuffer = inputBuffer
        return request
    }

    /// Decode OPLOCK_BREAK acknowledgment from client
    /// MS-SMB2 Section 2.2.24.1: StructureSize(2) + OplockLevel(1) + Reserved(1) + Reserved2(4) + FileId(16) = 24 bytes
    public func decodeOplockBreakAcknowledgment() throws -> SMB2OplockBreak {
        let _ = try readUInt16()  // structureSize (24)
        let oplockLevel = try readUInt8()
        let _ = try readUInt8()   // reserved (1 byte)
        let _ = try readUInt32()  // reserved2 (4 bytes)
        let fileId = try readFileId()

        return SMB2OplockBreak(oplockLevel: oplockLevel, fileId: fileId)
    }

    /// Decode CHANGE_NOTIFY request
    /// MS-SMB2 Section 2.2.35
    public func decodeChangeNotifyRequest() throws -> SMB2ChangeNotifyRequest {
        let _ = try readUInt16()  // structureSize (should be 32)
        let flags = SMB2ChangeNotifyFlags(rawValue: try readUInt16())
        let outputBufferLength = try readUInt32()
        let fileId = try readFileId()
        let completionFilter = SMB2CompletionFilter(rawValue: try readUInt32())
        let _ = try readUInt32()  // reserved

        return SMB2ChangeNotifyRequest(
            flags: flags,
            outputBufferLength: outputBufferLength,
            fileId: fileId,
            completionFilter: completionFilter
        )
    }
}

// MARK: - CREATE Context Decoding

extension SMB2Decoder {
    /// Decode CREATE contexts from a CREATE request
    /// - Parameters:
    ///   - contextOffset: Offset from start of SMB2 header to first context
    ///   - contextLength: Total length of all contexts
    /// - Returns: Array of parsed CREATE contexts
    public func decodeCreateContexts(contextOffset: UInt32, contextLength: UInt32) throws -> [SMB2CreateContext] {
        guard contextLength > 0 && contextOffset > 0 else { return [] }

        var contexts: [SMB2CreateContext] = []

        guard let contextStart = Int(exactly: contextOffset),
              let ctxLen = Int(exactly: contextLength),
              contextStart >= 0,
              ctxLen <= data.count - contextStart else {
            throw SMB2DecoderError.insufficientData(
                expected: Int(clamping: UInt64(contextOffset) + UInt64(contextLength)),
                available: data.count
            )
        }
        let contextEnd = contextStart + ctxLen

        // Save current position and seek to contexts
        let savedOffset = offset
        try seek(to: contextStart)

        var bytesRemaining = ctxLen

        while bytesRemaining > 0 {
            guard contexts.count < Self.maxCreateContexts else {
                throw SMB2DecoderError.bufferOverrun
            }
            let entryStart = offset
            guard contextEnd - entryStart >= 16 else {
                throw SMB2DecoderError.insufficientData(expected: 16, available: contextEnd - entryStart)
            }

            // Read context header (16 bytes)
            let next = try readUInt32()
            let nameOffset = try readUInt16()
            let nameLength = try readUInt16()
            let reserved = try readUInt16()
            let dataOffset = try readUInt16()
            let dataLength = try readUInt32()

            let entryLimit = next == 0 ? contextEnd : min(contextEnd, entryStart + Int(clamping: next))
            if next != 0 {
                // Next MUST advance at least past the 16-byte header and remain within contextEnd
                guard next >= 16,
                      let nextInt = Int(exactly: next),
                      nextInt <= bytesRemaining,
                      entryStart + nextInt <= contextEnd else {
                    throw SMB2DecoderError.bufferOverrun
                }
            }

            // Read name (CREATE context names are ASCII, not UTF-16LE)
            let nameStart = entryStart + Int(nameOffset)
            guard nameStart >= entryStart + 16, Int(nameLength) <= entryLimit - nameStart else {
                throw SMB2DecoderError.bufferOverrun
            }
            try seek(to: nameStart)
            let nameData = try readData(Int(nameLength))
            let name = String(data: nameData, encoding: .ascii) ?? String(data: nameData, encoding: .utf8) ?? ""

            // Read data
            var contextData = Data()
            if dataLength > 0 {
                guard let dLen = Int(exactly: dataLength) else {
                    throw SMB2DecoderError.bufferOverrun
                }
                let dataStart = entryStart + Int(dataOffset)
                guard dataStart >= entryStart + 16, dLen <= entryLimit - dataStart else {
                    throw SMB2DecoderError.bufferOverrun
                }
                try seek(to: dataStart)
                contextData = try readData(dLen)
            }

            var context = SMB2CreateContext()
            context.next = next
            context.nameOffset = nameOffset
            context.nameLength = nameLength
            context.reserved = reserved
            context.dataOffset = dataOffset
            context.dataLength = dataLength
            context.name = name
            context.data = contextData

            contexts.append(context)

            // Move to next context
            if next == 0 {
                break
            }
            let consumed = Int(next)
            bytesRemaining -= consumed
            try seek(to: entryStart + consumed)
        }

        // Restore position
        try seek(to: savedOffset)

        return contexts
    }

    /// Decode AAPL Server Query request from CREATE context data
    public func decodeAAPLServerQuery(data: Data) throws -> AAPLServerQueryRequest {
        guard data.count >= 24 else {
            throw SMB2DecoderError.insufficientData(expected: 24, available: data.count)
        }

        let command = data.withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(fromByteOffset: 0, as: UInt32.self)
        }
        guard command == AAPLCommand.serverQuery.rawValue else {
            throw SMB2DecoderError.invalidParameter
        }

        let requestBitmap = data.withUnsafeBytes { ptr -> UInt64 in
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt64.self)
        }
        let clientCaps = data.withUnsafeBytes { ptr -> UInt64 in
            ptr.loadUnaligned(fromByteOffset: 16, as: UInt64.self)
        }

        return AAPLServerQueryRequest(
            requestBitmap: AAPLRequestBitmap(rawValue: UInt64(littleEndian: requestBitmap)),
            clientCapabilities: AAPLServerCaps(rawValue: UInt64(littleEndian: clientCaps))
        )
    }
}

// MARK: - Additional Decoder Errors

extension SMB2DecoderError {
    static let invalidParameter = SMB2DecoderError.bufferOverrun
}

// MARK: - Convenience Extensions

extension SMB2Decoder {
    /// Decode a complete SMB2 message (header + body)
    public func decodeMessage() throws -> (header: SMB2Header, bodyOffset: Int) {
        let header = try decodeHeader()
        return (header, offset)
    }
}
