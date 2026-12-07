// SMB2Encoder.swift
// SMBServer
//
// Serializes SMB2 messages to wire format (little-endian)

import Foundation

/// Encodes SMB2 messages to wire format
public final class SMB2Encoder {
    private var buffer: Data

    public init(capacity: Int = 4096) {
        buffer = Data(capacity: capacity)
    }

    /// Reset the encoder for reuse
    public func reset() {
        buffer.removeAll(keepingCapacity: true)
    }

    /// Get the encoded data
    public func finish() -> Data {
        return buffer
    }

    /// Current size of encoded data
    public var count: Int {
        buffer.count
    }

    /// Truncate encoded buffer back to a prior byte offset (e.g., when an entry exceeds max output size)
    public func truncate(to newCount: Int) {
        guard newCount >= 0 && newCount < buffer.count else { return }
        buffer.removeSubrange(newCount..<buffer.count)
    }

    // MARK: - Primitive Types

    public func writeUInt8(_ value: UInt8) {
        buffer.append(value)
    }

    public func writeUInt16(_ value: UInt16) {
        var v = value.littleEndian
        buffer.append(contentsOf: withUnsafeBytes(of: &v) { Array($0) })
    }

    public func writeUInt32(_ value: UInt32) {
        var v = value.littleEndian
        buffer.append(contentsOf: withUnsafeBytes(of: &v) { Array($0) })
    }

    public func writeUInt64(_ value: UInt64) {
        var v = value.littleEndian
        buffer.append(contentsOf: withUnsafeBytes(of: &v) { Array($0) })
    }

    public func writeData(_ data: Data) {
        buffer.append(data)
    }

    public func writeBytes(_ bytes: [UInt8]) {
        buffer.append(contentsOf: bytes)
    }

    public func writeZeros(_ count: Int) {
        buffer.append(contentsOf: [UInt8](repeating: 0, count: count))
    }

    public func writeUUID(_ uuid: UUID) {
        // UUID is stored in Microsoft GUID format (mixed-endian)
        let bytes = uuid.uuid
        // First 3 fields are little-endian, last 2 are big-endian
        writeUInt32(UInt32(bytes.0) | UInt32(bytes.1) << 8 | UInt32(bytes.2) << 16 | UInt32(bytes.3) << 24)
        writeUInt16(UInt16(bytes.4) | UInt16(bytes.5) << 8)
        writeUInt16(UInt16(bytes.6) | UInt16(bytes.7) << 8)
        writeBytes([bytes.8, bytes.9, bytes.10, bytes.11, bytes.12, bytes.13, bytes.14, bytes.15])
    }

    public func writeFileId(_ fileId: SMB2FileId) {
        writeUInt64(fileId.persistent)
        writeUInt64(fileId.volatile)
    }

    /// Write a string as UTF-16LE
    public func writeUTF16LE(_ string: String) {
        for codeUnit in string.utf16 {
            writeUInt16(codeUnit)
        }
    }

    /// Pad to alignment boundary
    public func pad(to alignment: Int) {
        let remainder = buffer.count % alignment
        if remainder != 0 {
            writeZeros(alignment - remainder)
        }
    }

    /// Patch a UInt32 value at a specific offset in the buffer
    public func patchUInt32(at offset: Int, value: UInt32) {
        guard offset + 4 <= buffer.count else { return }
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { bytes in
            for i in 0..<4 {
                buffer[offset + i] = bytes[i]
            }
        }
    }

    // MARK: - Header

    public func encodeHeader(_ header: SMB2Header) {
        writeUInt32(header.protocolId)
        writeUInt16(header.structureSize)
        writeUInt16(header.creditCharge)
        writeUInt32(header.status)
        writeUInt16(header.command.rawValue)
        writeUInt16(header.credits)
        writeUInt32(header.flags.rawValue)
        writeUInt32(header.nextCommand)
        writeUInt64(header.messageId)
        writeUInt32(header.reserved)
        writeUInt32(header.treeId)
        writeUInt64(header.sessionId)
        writeUInt64(header.signature.0)
        writeUInt64(header.signature.1)
    }

    // MARK: - Responses

    public func encodeNegotiateResponse(_ response: SMB2NegotiateResponse) {
        let structStart = buffer.count
        writeUInt16(SMB2NegotiateResponse.structureSize)
        writeUInt16(response.securityMode.rawValue)
        writeUInt16(response.dialectRevision.rawValue)
        writeUInt16(response.negotiateContextCount)
        writeUUID(response.serverGuid)
        writeUInt32(response.capabilities.rawValue)
        writeUInt32(response.maxTransactSize)
        writeUInt32(response.maxReadSize)
        writeUInt32(response.maxWriteSize)
        writeUInt64(response.systemTime)
        writeUInt64(response.serverStartTime)

        // Security buffer offset is relative to start of SMB2 header
        let securityBufferOffset = UInt16(SMB2_HEADER_SIZE + (buffer.count - structStart) + 8)
        writeUInt16(securityBufferOffset)
        writeUInt16(UInt16(response.securityBuffer.count))
        writeUInt32(response.negotiateContextOffset)

        // Security buffer
        writeData(response.securityBuffer)
    }

    public func encodeSessionSetupResponse(_ response: SMB2SessionSetupResponse) {
        writeUInt16(SMB2SessionSetupResponse.structureSize)
        writeUInt16(response.sessionFlags.rawValue)

        // Security buffer offset is relative to start of SMB2 header
        let securityBufferOffset = UInt16(SMB2_HEADER_SIZE + 8)
        writeUInt16(securityBufferOffset)
        writeUInt16(UInt16(response.securityBuffer.count))

        // Security buffer
        writeData(response.securityBuffer)
    }

    public func encodeLogoffResponse(_ response: SMB2LogoffResponse) {
        writeUInt16(SMB2LogoffResponse.structureSize)
        writeUInt16(response.reserved)
    }

    public func encodeTreeConnectResponse(_ response: SMB2TreeConnectResponse) {
        writeUInt16(SMB2TreeConnectResponse.structureSize)
        writeUInt8(response.shareType.rawValue)
        writeUInt8(response.reserved)
        writeUInt32(response.shareFlags.rawValue)
        writeUInt32(response.capabilities.rawValue)
        writeUInt32(response.maximalAccess)
    }

    public func encodeTreeDisconnectResponse(_ response: SMB2TreeDisconnectResponse) {
        writeUInt16(SMB2TreeDisconnectResponse.structureSize)
        writeUInt16(response.reserved)
    }

    public func encodeCreateResponse(_ response: SMB2CreateResponse) {
        writeUInt16(SMB2CreateResponse.structureSize)
        writeUInt8(response.oplockLevel)
        writeUInt8(response.flags)
        writeUInt32(response.createAction)
        writeUInt64(response.creationTime)
        writeUInt64(response.lastAccessTime)
        writeUInt64(response.lastWriteTime)
        writeUInt64(response.changeTime)
        writeUInt64(response.allocationSize)
        writeUInt64(response.endOfFile)
        writeUInt32(response.fileAttributes)
        writeUInt32(response.reserved2)
        writeFileId(response.fileId)
        writeUInt32(response.createContextsOffset)
        writeUInt32(response.createContextsLength)
    }

    public func encodeCloseResponse(_ response: SMB2CloseResponse) {
        writeUInt16(SMB2CloseResponse.structureSize)
        writeUInt16(response.flags)
        writeUInt32(response.reserved)
        writeUInt64(response.creationTime)
        writeUInt64(response.lastAccessTime)
        writeUInt64(response.lastWriteTime)
        writeUInt64(response.changeTime)
        writeUInt64(response.allocationSize)
        writeUInt64(response.endOfFile)
        writeUInt32(response.fileAttributes)
    }

    public func encodeReadResponse(_ response: SMB2ReadResponse) {
        writeUInt16(SMB2ReadResponse.structureSize)
        writeUInt8(response.dataOffset)
        writeUInt8(response.reserved)
        writeUInt32(response.dataLength)
        writeUInt32(response.dataRemaining)
        writeUInt32(response.reserved2)

        // Data follows
        writeData(response.data)
    }

    public func encodeWriteResponse(_ response: SMB2WriteResponse) {
        writeUInt16(SMB2WriteResponse.structureSize)
        writeUInt16(response.reserved)
        writeUInt32(response.count)
        writeUInt32(response.remaining)
        writeUInt16(response.writeChannelInfoOffset)
        writeUInt16(response.writeChannelInfoLength)
    }

    public func encodeFlushResponse(_ response: SMB2FlushResponse) {
        writeUInt16(SMB2FlushResponse.structureSize)
        writeUInt16(response.reserved)
    }

    public func encodeLockResponse(_ response: SMB2LockResponse) {
        writeUInt16(SMB2LockResponse.structureSize)
        writeUInt16(response.reserved)
    }

    public func encodeEchoResponse(_ response: SMB2EchoResponse) {
        writeUInt16(SMB2EchoResponse.structureSize)
        writeUInt16(response.reserved)
    }

    public func encodeQueryDirectoryResponse(_ response: SMB2QueryDirectoryResponse) {
        writeUInt16(SMB2QueryDirectoryResponse.structureSize)

        // Output buffer offset is relative to start of SMB2 header
        let outputBufferOffset = UInt16(SMB2_HEADER_SIZE + 8)
        writeUInt16(outputBufferOffset)
        writeUInt32(response.outputBufferLength)

        // Output buffer
        writeData(response.outputBuffer)
    }

    public func encodeQueryInfoResponse(_ response: SMB2QueryInfoResponse) {
        writeUInt16(SMB2QueryInfoResponse.structureSize)

        // Output buffer offset is relative to start of SMB2 header
        let outputBufferOffset = UInt16(SMB2_HEADER_SIZE + 8)
        writeUInt16(outputBufferOffset)
        writeUInt32(response.outputBufferLength)

        // Output buffer
        writeData(response.outputBuffer)
    }

    public func encodeSetInfoResponse(_ response: SMB2SetInfoResponse) {
        writeUInt16(SMB2SetInfoResponse.structureSize)
    }

    public func encodeIoctlResponse(_ response: SMB2IoctlResponse) {
        writeUInt16(SMB2IoctlResponse.structureSize)  // 49
        writeUInt16(response.reserved)  // 0
        writeUInt32(response.ctlCode)
        writeFileId(response.fileId)

        // Per MS-SMB2 section 2.2.32:
        // InputOffset: offset from SMB2 header to Buffer (64 + 48 = 112)
        // InputCount: SHOULD be 0 for response
        // OutputOffset: InputOffset + InputCount rounded to 8
        // OutputCount: size of output data

        let inputOffset = UInt32(SMB2_HEADER_SIZE + 48)  // 112
        let inputCount: UInt32 = 0
        let outputOffset = inputOffset  // Since inputCount is 0, no rounding needed
        let outputCount = UInt32(response.outputBuffer.count)

        writeUInt32(inputOffset)
        writeUInt32(inputCount)
        writeUInt32(outputOffset)
        writeUInt32(outputCount)

        writeUInt32(0)  // Flags: MUST be 0
        writeUInt32(0)  // Reserved2: MUST be 0

        // Output buffer
        writeData(response.outputBuffer)
    }

    public func encodeErrorResponse(_ response: SMB2ErrorResponse) {
        writeUInt16(SMB2ErrorResponse.structureSize)
        writeUInt8(response.errorContextCount)
        writeUInt8(response.reserved)
        writeUInt32(response.byteCount)
        writeData(response.errorData)
    }

    /// Encode OPLOCK_BREAK response (acknowledgment from server)
    /// MS-SMB2 Section 2.2.24.1: StructureSize(2) + OplockLevel(1) + Reserved(1) + Reserved2(4) + FileId(16) = 24 bytes
    public func encodeOplockBreakResponse(_ response: SMB2OplockBreak) {
        writeUInt16(SMB2OplockBreak.structureSize)  // 24
        writeUInt8(response.oplockLevel)
        writeUInt8(response.reserved)               // Reserved (1 byte)
        writeUInt32(response.reserved2)             // Reserved2 (4 bytes)
        writeFileId(response.fileId)
    }

    /// Encode OPLOCK_BREAK notification (server to client)
    /// MS-SMB2 Section 2.2.23.1
    /// Note: This uses the same format as the response but is sent unsolicited by the server
    public func encodeOplockBreakNotification(_ notification: SMB2OplockBreak) {
        // Same encoding as response
        encodeOplockBreakResponse(notification)
    }

    public func encodeChangeNotifyResponse(_ response: SMB2ChangeNotifyResponse) {
        writeUInt16(SMB2ChangeNotifyResponse.structureSize)  // 9

        // Output buffer offset is relative to start of SMB2 header
        let outputBufferOffset = UInt16(SMB2_HEADER_SIZE + 8)
        writeUInt16(outputBufferOffset)
        writeUInt32(response.outputBufferLength)

        // Output buffer (array of FILE_NOTIFY_INFORMATION structures)
        writeData(response.outputBuffer)
    }

    /// Encode an array of FileNotifyInformation structures
    /// Returns the serialized data for use in a CHANGE_NOTIFY response buffer
    public func encodeFileNotifyInformationArray(_ notifications: [FileNotifyInformation]) -> Data {
        let encoder = SMB2Encoder()

        for (index, notification) in notifications.enumerated() {
            let entryStart = encoder.count
            let nameData = notification.fileName.data(using: .utf16LittleEndian) ?? Data()

            // NextEntryOffset (4 bytes) - 0 for last entry, will patch for non-last entries
            encoder.writeUInt32(0)  // Placeholder

            // Action (4 bytes)
            encoder.writeUInt32(notification.action.rawValue)

            // FileNameLength (4 bytes)
            encoder.writeUInt32(UInt32(nameData.count))

            // FileName (variable)
            encoder.writeData(nameData)

            // Pad to 4-byte alignment for next entry (except last)
            if index < notifications.count - 1 {
                encoder.pad(to: 4)

                // Update the NextEntryOffset now that we know the aligned size
                let nextOffset = encoder.count - entryStart
                encoder.patchUInt32(at: entryStart, value: UInt32(nextOffset))
            }
        }

        return encoder.finish()
    }

    // MARK: - File Info Encoding

    /// Encode FILE_BASIC_INFORMATION
    public func encodeFileBasicInfo(
        creationTime: UInt64,
        lastAccessTime: UInt64,
        lastWriteTime: UInt64,
        changeTime: UInt64,
        fileAttributes: UInt32
    ) {
        writeUInt64(creationTime)
        writeUInt64(lastAccessTime)
        writeUInt64(lastWriteTime)
        writeUInt64(changeTime)
        writeUInt32(fileAttributes)
        writeUInt32(0)  // Reserved
    }

    /// Encode FILE_STANDARD_INFORMATION
    public func encodeFileStandardInfo(
        allocationSize: UInt64,
        endOfFile: UInt64,
        numberOfLinks: UInt32,
        deletePending: Bool,
        isDirectory: Bool
    ) {
        writeUInt64(allocationSize)
        writeUInt64(endOfFile)
        writeUInt32(numberOfLinks)
        writeUInt8(deletePending ? 1 : 0)
        writeUInt8(isDirectory ? 1 : 0)
        writeUInt16(0)  // Reserved
    }

    /// Encode FILE_NETWORK_OPEN_INFORMATION
    public func encodeFileNetworkOpenInfo(
        creationTime: UInt64,
        lastAccessTime: UInt64,
        lastWriteTime: UInt64,
        changeTime: UInt64,
        allocationSize: UInt64,
        endOfFile: UInt64,
        fileAttributes: UInt32
    ) {
        writeUInt64(creationTime)
        writeUInt64(lastAccessTime)
        writeUInt64(lastWriteTime)
        writeUInt64(changeTime)
        writeUInt64(allocationSize)
        writeUInt64(endOfFile)
        writeUInt32(fileAttributes)
        writeUInt32(0)  // Reserved
    }

    /// Encode FILE_ALL_INFORMATION
    public func encodeFileAllInfo(
        creationTime: UInt64,
        lastAccessTime: UInt64,
        lastWriteTime: UInt64,
        changeTime: UInt64,
        fileAttributes: UInt32,
        allocationSize: UInt64,
        endOfFile: UInt64,
        numberOfLinks: UInt32,
        deletePending: Bool,
        isDirectory: Bool,
        fileId: UInt64,
        eaSize: UInt32,
        accessFlags: UInt32,
        currentByteOffset: UInt64,
        mode: UInt32,
        alignmentRequirement: UInt32,
        fileName: String
    ) {
        // Basic info
        writeUInt64(creationTime)
        writeUInt64(lastAccessTime)
        writeUInt64(lastWriteTime)
        writeUInt64(changeTime)
        writeUInt32(fileAttributes)
        writeUInt32(0)  // Reserved

        // Standard info
        writeUInt64(allocationSize)
        writeUInt64(endOfFile)
        writeUInt32(numberOfLinks)
        writeUInt8(deletePending ? 1 : 0)
        writeUInt8(isDirectory ? 1 : 0)
        writeUInt16(0)  // Reserved

        // Internal info
        writeUInt64(fileId)

        // EA info
        writeUInt32(eaSize)

        // Access info
        writeUInt32(accessFlags)

        // Position info
        writeUInt64(currentByteOffset)

        // Mode info
        writeUInt32(mode)

        // Alignment info
        writeUInt32(alignmentRequirement)

        // Name info
        let nameData = fileName.data(using: .utf16LittleEndian) ?? Data()
        writeUInt32(UInt32(nameData.count))
        writeData(nameData)
    }

    // MARK: - Filesystem Info Encoding

    /// Encode FILE_FS_SIZE_INFORMATION
    public func encodeFSSizeInfo(
        totalAllocationUnits: UInt64,
        availableAllocationUnits: UInt64,
        sectorsPerAllocationUnit: UInt32,
        bytesPerSector: UInt32
    ) {
        writeUInt64(totalAllocationUnits)
        writeUInt64(availableAllocationUnits)
        writeUInt32(sectorsPerAllocationUnit)
        writeUInt32(bytesPerSector)
    }

    /// Encode FILE_FS_ATTRIBUTE_INFORMATION
    public func encodeFSAttributeInfo(
        fileSystemAttributes: UInt32,
        maximumComponentNameLength: UInt32,
        fileSystemName: String
    ) {
        let nameData = fileSystemName.data(using: .utf16LittleEndian) ?? Data()
        writeUInt32(fileSystemAttributes)
        writeUInt32(maximumComponentNameLength)
        writeUInt32(UInt32(nameData.count))
        writeData(nameData)
    }

    /// Encode FILE_FS_VOLUME_INFORMATION
    public func encodeFSVolumeInfo(
        volumeCreationTime: UInt64,
        volumeSerialNumber: UInt32,
        supportsObjects: Bool,
        volumeLabel: String
    ) {
        let labelData = volumeLabel.data(using: .utf16LittleEndian) ?? Data()
        writeUInt64(volumeCreationTime)
        writeUInt32(volumeSerialNumber)
        writeUInt32(UInt32(labelData.count))
        writeUInt8(supportsObjects ? 1 : 0)
        writeUInt8(0)  // Reserved
        writeData(labelData)
    }

    /// Encode FILE_FS_DEVICE_INFORMATION
    public func encodeFSDeviceInfo(
        deviceType: UInt32,
        characteristics: UInt32
    ) {
        writeUInt32(deviceType)
        writeUInt32(characteristics)
    }

    // MARK: - Stream Information Encoding

    /// Encode FILE_STREAM_INFORMATION (class 0x16)
    /// Per MS-FSCC 2.4.37
    public func encodeFileStreamInfo(streams: [(name: String, size: UInt64, allocationSize: UInt64)]) {
        for (index, stream) in streams.enumerated() {
            let entryStart = buffer.count
            let nameData = stream.name.data(using: .utf16LittleEndian) ?? Data()

            // NextEntryOffset (4 bytes) - 0 for last entry, will patch for non-last entries
            writeUInt32(0)  // Placeholder

            // StreamNameLength (4 bytes)
            writeUInt32(UInt32(nameData.count))

            // StreamSize (8 bytes)
            writeUInt64(stream.size)

            // StreamAllocationSize (8 bytes)
            writeUInt64(stream.allocationSize)

            // StreamName (variable)
            writeData(nameData)

            // Pad to 8-byte alignment for next entry (except last)
            if index < streams.count - 1 {
                pad(to: 8)
                let nextOffset = buffer.count - entryStart
                patchUInt32(at: entryStart, value: UInt32(nextOffset))
            }
        }
    }

    // MARK: - Directory Entry Encoding

    /// Encode FILE_DIRECTORY_INFORMATION (class 0x01, MS-FSCC 2.4.10)
    public func encodeFileDirectoryInfo(
        nextEntryOffset: UInt32,
        fileIndex: UInt32,
        creationTime: UInt64,
        lastAccessTime: UInt64,
        lastWriteTime: UInt64,
        changeTime: UInt64,
        endOfFile: UInt64,
        allocationSize: UInt64,
        fileAttributes: UInt32,
        fileName: String
    ) {
        let nameData = fileName.data(using: .utf16LittleEndian) ?? Data()
        writeUInt32(nextEntryOffset)
        writeUInt32(fileIndex)
        writeUInt64(creationTime)
        writeUInt64(lastAccessTime)
        writeUInt64(lastWriteTime)
        writeUInt64(changeTime)
        writeUInt64(endOfFile)
        writeUInt64(allocationSize)
        writeUInt32(fileAttributes)
        writeUInt32(UInt32(nameData.count))
        writeData(nameData)
    }

    /// Encode FILE_FULL_DIR_INFORMATION (class 0x02, MS-FSCC 2.4.14)
    public func encodeFileFullDirInfo(
        nextEntryOffset: UInt32,
        fileIndex: UInt32,
        creationTime: UInt64,
        lastAccessTime: UInt64,
        lastWriteTime: UInt64,
        changeTime: UInt64,
        endOfFile: UInt64,
        allocationSize: UInt64,
        fileAttributes: UInt32,
        eaSize: UInt32,
        fileName: String
    ) {
        let nameData = fileName.data(using: .utf16LittleEndian) ?? Data()
        writeUInt32(nextEntryOffset)
        writeUInt32(fileIndex)
        writeUInt64(creationTime)
        writeUInt64(lastAccessTime)
        writeUInt64(lastWriteTime)
        writeUInt64(changeTime)
        writeUInt64(endOfFile)
        writeUInt64(allocationSize)
        writeUInt32(fileAttributes)
        writeUInt32(UInt32(nameData.count))
        writeUInt32(eaSize)
        writeData(nameData)
    }

    /// Encode FILE_BOTH_DIR_INFORMATION (class 0x03, MS-FSCC 2.4.8)
    public func encodeFileBothDirInfoNoId(
        nextEntryOffset: UInt32,
        fileIndex: UInt32,
        creationTime: UInt64,
        lastAccessTime: UInt64,
        lastWriteTime: UInt64,
        changeTime: UInt64,
        endOfFile: UInt64,
        allocationSize: UInt64,
        fileAttributes: UInt32,
        eaSize: UInt32,
        fileName: String
    ) {
        let nameData = fileName.data(using: .utf16LittleEndian) ?? Data()
        writeUInt32(nextEntryOffset)
        writeUInt32(fileIndex)
        writeUInt64(creationTime)
        writeUInt64(lastAccessTime)
        writeUInt64(lastWriteTime)
        writeUInt64(changeTime)
        writeUInt64(endOfFile)
        writeUInt64(allocationSize)
        writeUInt32(fileAttributes)
        writeUInt32(UInt32(nameData.count))
        writeUInt32(eaSize)
        writeUInt8(0)   // ShortNameLength
        writeUInt8(0)   // Reserved
        writeZeros(24)  // ShortName
        writeData(nameData)
    }

    /// Encode FILE_NAMES_INFORMATION (class 0x0C, MS-FSCC 2.4.26)
    public func encodeFileNamesInfo(
        nextEntryOffset: UInt32,
        fileIndex: UInt32,
        fileName: String
    ) {
        let nameData = fileName.data(using: .utf16LittleEndian) ?? Data()
        writeUInt32(nextEntryOffset)
        writeUInt32(fileIndex)
        writeUInt32(UInt32(nameData.count))
        writeData(nameData)
    }

    /// Encode FILE_ID_FULL_DIR_INFORMATION (class 0x26, MS-FSCC 2.4.18)
    public func encodeFileIdFullDirInfo(
        nextEntryOffset: UInt32,
        fileIndex: UInt32,
        creationTime: UInt64,
        lastAccessTime: UInt64,
        lastWriteTime: UInt64,
        changeTime: UInt64,
        endOfFile: UInt64,
        allocationSize: UInt64,
        fileAttributes: UInt32,
        eaSize: UInt32,
        fileId: UInt64,
        fileName: String
    ) {
        let nameData = fileName.data(using: .utf16LittleEndian) ?? Data()
        writeUInt32(nextEntryOffset)
        writeUInt32(fileIndex)
        writeUInt64(creationTime)
        writeUInt64(lastAccessTime)
        writeUInt64(lastWriteTime)
        writeUInt64(changeTime)
        writeUInt64(endOfFile)
        writeUInt64(allocationSize)
        writeUInt32(fileAttributes)
        writeUInt32(UInt32(nameData.count))
        writeUInt32(eaSize)
        writeUInt32(0)  // Reserved
        writeUInt64(fileId)
        writeData(nameData)
    }

    /// Encode a FILE_ID_BOTH_DIR_INFORMATION entry for directory listing
    /// When aaplEnabled is true, fields are repurposed per AAPL extension:
    /// - eaSize -> maxAccess (effective permissions)
    /// - shortName -> resourceForkSize (8) + finderInfo (8) + reserved (8)
    /// - reserved2 -> unixMode
    public func encodeFileBothDirInfo(
        nextEntryOffset: UInt32,
        fileIndex: UInt32,
        creationTime: UInt64,
        lastAccessTime: UInt64,
        lastWriteTime: UInt64,
        changeTime: UInt64,
        endOfFile: UInt64,
        allocationSize: UInt64,
        fileAttributes: UInt32,
        eaSize: UInt32,
        fileId: UInt64,
        fileName: String,
        aaplEnabled: Bool = false,
        resourceForkSize: UInt64 = 0,
        finderInfo: Data? = nil,
        unixMode: UInt16 = 0,
        maxAccess: UInt32 = 0x001F01FF
    ) {
        let nameData = fileName.data(using: .utf16LittleEndian) ?? Data()

        writeUInt32(nextEntryOffset)
        writeUInt32(fileIndex)
        writeUInt64(creationTime)
        writeUInt64(lastAccessTime)
        writeUInt64(lastWriteTime)
        writeUInt64(changeTime)
        writeUInt64(endOfFile)
        writeUInt64(allocationSize)
        writeUInt32(fileAttributes)
        writeUInt32(UInt32(nameData.count))  // FileNameLength

        if aaplEnabled {
            // AAPL extension: repurpose fields for inline metadata
            // eaSize -> maxAccess (effective permissions)
            writeUInt32(maxAccess)

            // shortNameLength = 0 (no DOS 8.3 name)
            writeUInt8(0)
            // reserved1 (1 byte)
            writeUInt8(0)

            // shortName field (24 bytes) repurposed:
            // bytes 0-7: resource fork size
            writeUInt64(resourceForkSize)

            // bytes 8-15: compressed FinderInfo (first 8 bytes)
            if let fi = finderInfo, fi.count >= 8 {
                writeData(fi.prefix(8))
            } else {
                writeZeros(8)
            }

            // bytes 16-23: extended data (unused, set to 0)
            writeZeros(8)

            // reserved2 repurposed as unixMode
            writeUInt16(unixMode)
        } else {
            // Standard encoding
            writeUInt32(eaSize)
            writeUInt8(0)  // ShortNameLength
            writeUInt8(0)  // Reserved
            writeZeros(24)  // ShortName (24 bytes)
            writeUInt16(0)  // Reserved
        }

        writeUInt64(fileId)
        writeData(nameData)
    }

    // MARK: - CREATE Context Encoding

    /// Encode a CREATE context for response per MS-SMB2 Section 2.2.13.2
    /// Context names (e.g. "AAPL") are ASCII bytes, and DataOffset MUST be 8-byte aligned.
    public func encodeCreateContext(_ context: SMB2CreateContext) {
        // Context header layout:
        // Next (4) + NameOffset (2) + NameLength (2) + Reserved (2) + DataOffset (2) + DataLength (4) = 16 bytes
        let headerSize = 16
        let nameData = context.name.data(using: .ascii) ?? context.name.data(using: .utf8) ?? Data()

        // Name starts right after 16-byte header
        let nameOffset: UInt16 = UInt16(headerSize)
        // DataOffset MUST be 8-byte aligned relative to start of this CREATE context structure
        let unalignedDataOffset = headerSize + nameData.count
        let alignedDataOffset = (unalignedDataOffset + 7) & ~7
        let namePadding = alignedDataOffset - unalignedDataOffset

        writeUInt32(context.next)
        writeUInt16(nameOffset)
        writeUInt16(UInt16(nameData.count))
        writeUInt16(0)  // Reserved
        writeUInt16(context.data.isEmpty ? 0 : UInt16(alignedDataOffset))
        writeUInt32(UInt32(context.data.count))

        // Write ASCII name
        writeData(nameData)

        // Pad to 8-byte alignment before data
        if !context.data.isEmpty && namePadding > 0 {
            writeZeros(namePadding)
        }

        // Write data
        writeData(context.data)

        // Pad to 8-byte alignment for next context
        pad(to: 8)
    }

    /// Encode AAPL Server Query Response
    public func encodeAAPLServerQueryResponse(_ response: AAPLServerQueryResponse) -> Data {
        let encoder = SMB2Encoder()

        // Command (4 bytes)
        encoder.writeUInt32(response.command)
        // Reserved (4 bytes)
        encoder.writeUInt32(response.reserved)
        // Reply bitmap (8 bytes)
        encoder.writeUInt64(response.replyBitmap.rawValue)

        // Server capabilities (if requested)
        if response.replyBitmap.contains(.serverCaps), let caps = response.serverCapabilities {
            encoder.writeUInt64(caps.rawValue)
        }

        // Volume capabilities (if requested)
        if response.replyBitmap.contains(.volumeCaps), let caps = response.volumeCapabilities {
            encoder.writeUInt64(caps.rawValue)
        }

        // Model info (if requested)
        if response.replyBitmap.contains(.modelInfo), let model = response.modelString {
            let modelData = model.data(using: .utf16LittleEndian) ?? Data()
            // Model info format: pad (4 bytes) + length (4 bytes) + string data
            encoder.writeUInt32(0)  // Padding
            encoder.writeUInt32(UInt32(modelData.count))
            encoder.writeData(modelData)
        }

        return encoder.finish()
    }
}
