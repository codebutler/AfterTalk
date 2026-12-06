// SMB2Messages.swift
// SMBServer
//
// SMB2 request and response message structures

import Foundation

// MARK: - NEGOTIATE

/// SMB2 NEGOTIATE Request (Section 2.2.3)
public struct SMB2NegotiateRequest: Sendable {
    public static let structureSize: UInt16 = 36

    public var dialectCount: UInt16
    public var securityMode: SMB2SecurityMode
    public var reserved: UInt16 = 0
    public var capabilities: SMB2Capabilities
    public var clientGuid: UUID
    public var negotiateContextOffset: UInt32 = 0
    public var negotiateContextCount: UInt16 = 0
    public var reserved2: UInt16 = 0
    public var dialects: [SMB2Dialect]

    public init() {
        dialectCount = 0
        securityMode = []
        capabilities = []
        clientGuid = UUID()
        dialects = []
    }
}

/// SMB2 NEGOTIATE Response (Section 2.2.4)
public struct SMB2NegotiateResponse: Sendable {
    public static let structureSize: UInt16 = 65

    public var securityMode: SMB2SecurityMode
    public var dialectRevision: SMB2Dialect
    public var negotiateContextCount: UInt16 = 0
    public var serverGuid: UUID
    public var capabilities: SMB2Capabilities
    public var maxTransactSize: UInt32
    public var maxReadSize: UInt32
    public var maxWriteSize: UInt32
    public var systemTime: UInt64  // FILETIME
    public var serverStartTime: UInt64  // FILETIME
    public var securityBufferOffset: UInt16
    public var securityBufferLength: UInt16
    public var negotiateContextOffset: UInt32 = 0
    public var securityBuffer: Data

    public init(
        securityMode: SMB2SecurityMode = .signingEnabled,
        dialectRevision: SMB2Dialect = .smb210,
        serverGuid: UUID = UUID(),
        capabilities: SMB2Capabilities = [],
        maxTransactSize: UInt32 = 65536,
        maxReadSize: UInt32 = 65536,
        maxWriteSize: UInt32 = 65536,
        securityBuffer: Data = Data()
    ) {
        self.securityMode = securityMode
        self.dialectRevision = dialectRevision
        self.serverGuid = serverGuid
        self.capabilities = capabilities
        self.maxTransactSize = maxTransactSize
        self.maxReadSize = maxReadSize
        self.maxWriteSize = maxWriteSize
        self.systemTime = Self.currentFileTime()
        self.serverStartTime = Self.currentFileTime()
        self.securityBufferOffset = 128  // After header + response
        self.securityBufferLength = UInt16(securityBuffer.count)
        self.securityBuffer = securityBuffer
    }

    /// Current time in FILETIME format (100-nanosecond intervals since Jan 1, 1601)
    static func currentFileTime() -> UInt64 {
        // FILETIME epoch is January 1, 1601
        // Unix epoch is January 1, 1970
        // Difference is 11644473600 seconds
        let unixTime = Date().timeIntervalSince1970
        let fileTime = (unixTime + 11644473600) * 10_000_000
        return UInt64(fileTime)
    }
}

// MARK: - SESSION_SETUP

/// SMB2 SESSION_SETUP Request (Section 2.2.5)
public struct SMB2SessionSetupRequest: Sendable {
    public static let structureSize: UInt16 = 25

    public var flags: UInt8 = 0
    public var securityMode: SMB2SecurityMode
    public var capabilities: SMB2Capabilities
    public var channel: UInt32 = 0
    public var securityBufferOffset: UInt16
    public var securityBufferLength: UInt16
    public var previousSessionId: UInt64 = 0
    public var securityBuffer: Data

    public init() {
        securityMode = []
        capabilities = []
        securityBufferOffset = 0
        securityBufferLength = 0
        securityBuffer = Data()
    }
}

/// SMB2 SESSION_SETUP Response (Section 2.2.6)
public struct SMB2SessionSetupResponse: Sendable {
    public static let structureSize: UInt16 = 9

    public var sessionFlags: SMB2SessionFlags
    public var securityBufferOffset: UInt16
    public var securityBufferLength: UInt16
    public var securityBuffer: Data

    public init(sessionFlags: SMB2SessionFlags = .isGuest, securityBuffer: Data = Data()) {
        self.sessionFlags = sessionFlags
        self.securityBufferOffset = UInt16(SMB2_HEADER_SIZE + 8)  // After header + response fields
        self.securityBufferLength = UInt16(securityBuffer.count)
        self.securityBuffer = securityBuffer
    }
}

// MARK: - LOGOFF

/// SMB2 LOGOFF Request (Section 2.2.7)
public struct SMB2LogoffRequest: Sendable {
    public static let structureSize: UInt16 = 4
    public var reserved: UInt16 = 0

    public init() {}
}

/// SMB2 LOGOFF Response (Section 2.2.8)
public struct SMB2LogoffResponse: Sendable {
    public static let structureSize: UInt16 = 4
    public var reserved: UInt16 = 0
}

// MARK: - TREE_CONNECT

/// SMB2 TREE_CONNECT Request (Section 2.2.9)
public struct SMB2TreeConnectRequest: Sendable {
    public static let structureSize: UInt16 = 9

    public var flags: UInt16 = 0
    public var pathOffset: UInt16
    public var pathLength: UInt16
    public var path: String  // UNC path e.g. \\server\share

    public init() {
        pathOffset = 0
        pathLength = 0
        path = ""
    }
}

/// SMB2 TREE_CONNECT Response (Section 2.2.10)
public struct SMB2TreeConnectResponse: Sendable {
    public static let structureSize: UInt16 = 16

    public var shareType: SMB2ShareType
    public var reserved: UInt8 = 0
    public var shareFlags: SMB2ShareFlags
    public var capabilities: SMB2ShareCapabilities
    public var maximalAccess: UInt32

    public init(
        shareType: SMB2ShareType = .disk,
        shareFlags: SMB2ShareFlags = [],
        capabilities: SMB2ShareCapabilities = [],
        maximalAccess: UInt32 = 0x001F01FF  // Full access
    ) {
        self.shareType = shareType
        self.shareFlags = shareFlags
        self.capabilities = capabilities
        self.maximalAccess = maximalAccess
    }
}

// MARK: - TREE_DISCONNECT

/// SMB2 TREE_DISCONNECT Request (Section 2.2.11)
public struct SMB2TreeDisconnectRequest: Sendable {
    public static let structureSize: UInt16 = 4
    public var reserved: UInt16 = 0

    public init() {}
}

/// SMB2 TREE_DISCONNECT Response (Section 2.2.12)
public struct SMB2TreeDisconnectResponse: Sendable {
    public static let structureSize: UInt16 = 4
    public var reserved: UInt16 = 0
}

// MARK: - CREATE

/// SMB2 CREATE Request (Section 2.2.13)
public struct SMB2CreateRequest: Sendable {
    public static let structureSize: UInt16 = 57

    public var securityFlags: UInt8 = 0
    public var requestedOplockLevel: UInt8 = 0
    public var impersonationLevel: UInt32 = 2  // Impersonation
    public var smbCreateFlags: UInt64 = 0
    public var reserved: UInt64 = 0
    public var desiredAccess: UInt32
    public var fileAttributes: UInt32
    public var shareAccess: UInt32
    public var createDisposition: UInt32
    public var createOptions: UInt32
    public var nameOffset: UInt16
    public var nameLength: UInt16
    public var createContextsOffset: UInt32 = 0
    public var createContextsLength: UInt32 = 0
    public var name: String  // File name

    public init() {
        desiredAccess = 0
        fileAttributes = 0
        shareAccess = 0
        createDisposition = 0
        createOptions = 0
        nameOffset = 0
        nameLength = 0
        name = ""
    }
}

/// SMB2 CREATE Response (Section 2.2.14)
public struct SMB2CreateResponse: Sendable {
    public static let structureSize: UInt16 = 89

    public var oplockLevel: UInt8 = 0
    public var flags: UInt8 = 0
    public var createAction: UInt32
    public var creationTime: UInt64
    public var lastAccessTime: UInt64
    public var lastWriteTime: UInt64
    public var changeTime: UInt64
    public var allocationSize: UInt64
    public var endOfFile: UInt64
    public var fileAttributes: UInt32
    public var reserved2: UInt32 = 0
    public var fileId: SMB2FileId
    public var createContextsOffset: UInt32 = 0
    public var createContextsLength: UInt32 = 0

    public init(
        createAction: UInt32 = 1,  // FILE_OPENED
        creationTime: UInt64 = 0,
        lastAccessTime: UInt64 = 0,
        lastWriteTime: UInt64 = 0,
        changeTime: UInt64 = 0,
        allocationSize: UInt64 = 0,
        endOfFile: UInt64 = 0,
        fileAttributes: UInt32 = 0,
        fileId: SMB2FileId = SMB2FileId()
    ) {
        self.createAction = createAction
        self.creationTime = creationTime
        self.lastAccessTime = lastAccessTime
        self.lastWriteTime = lastWriteTime
        self.changeTime = changeTime
        self.allocationSize = allocationSize
        self.endOfFile = endOfFile
        self.fileAttributes = fileAttributes
        self.fileId = fileId
    }
}

// MARK: - CLOSE

/// SMB2 CLOSE Request (Section 2.2.15)
public struct SMB2CloseRequest: Sendable {
    public static let structureSize: UInt16 = 24

    public var flags: UInt16 = 0
    public var reserved: UInt32 = 0
    public var fileId: SMB2FileId

    public init(fileId: SMB2FileId = SMB2FileId()) {
        self.fileId = fileId
    }
}

/// SMB2 CLOSE Response (Section 2.2.16)
public struct SMB2CloseResponse: Sendable {
    public static let structureSize: UInt16 = 60

    public var flags: UInt16 = 0
    public var reserved: UInt32 = 0
    public var creationTime: UInt64 = 0
    public var lastAccessTime: UInt64 = 0
    public var lastWriteTime: UInt64 = 0
    public var changeTime: UInt64 = 0
    public var allocationSize: UInt64 = 0
    public var endOfFile: UInt64 = 0
    public var fileAttributes: UInt32 = 0

    public init() {}
}

// MARK: - READ

/// SMB2 READ Request (Section 2.2.19)
public struct SMB2ReadRequest: Sendable {
    public static let structureSize: UInt16 = 49

    public var padding: UInt8 = 0
    public var flags: UInt8 = 0
    public var length: UInt32
    public var offset: UInt64
    public var fileId: SMB2FileId
    public var minimumCount: UInt32 = 0
    public var channel: UInt32 = 0
    public var remainingBytes: UInt32 = 0
    public var readChannelInfoOffset: UInt16 = 0
    public var readChannelInfoLength: UInt16 = 0

    public init(fileId: SMB2FileId = SMB2FileId(), offset: UInt64 = 0, length: UInt32 = 0) {
        self.fileId = fileId
        self.offset = offset
        self.length = length
    }
}

/// SMB2 READ Response (Section 2.2.20)
public struct SMB2ReadResponse: Sendable {
    public static let structureSize: UInt16 = 17

    public var dataOffset: UInt8
    public var reserved: UInt8 = 0
    public var dataLength: UInt32
    public var dataRemaining: UInt32 = 0
    public var reserved2: UInt32 = 0
    public var data: Data

    public init(data: Data = Data()) {
        self.dataOffset = UInt8(SMB2_HEADER_SIZE + 16)  // After header + response fields
        self.dataLength = UInt32(data.count)
        self.data = data
    }
}

// MARK: - WRITE

/// SMB2 WRITE Request (Section 2.2.21)
public struct SMB2WriteRequest: Sendable {
    public static let structureSize: UInt16 = 49

    public var dataOffset: UInt16
    public var length: UInt32
    public var offset: UInt64
    public var fileId: SMB2FileId
    public var channel: UInt32 = 0
    public var remainingBytes: UInt32 = 0
    public var writeChannelInfoOffset: UInt16 = 0
    public var writeChannelInfoLength: UInt16 = 0
    public var flags: UInt32 = 0
    public var data: Data

    public init(fileId: SMB2FileId = SMB2FileId(), offset: UInt64 = 0, data: Data = Data()) {
        self.dataOffset = UInt16(SMB2_HEADER_SIZE + 48)
        self.length = UInt32(data.count)
        self.offset = offset
        self.fileId = fileId
        self.data = data
    }
}

/// SMB2 WRITE Response (Section 2.2.22)
public struct SMB2WriteResponse: Sendable {
    public static let structureSize: UInt16 = 17

    public var reserved: UInt16 = 0
    public var count: UInt32
    public var remaining: UInt32 = 0
    public var writeChannelInfoOffset: UInt16 = 0
    public var writeChannelInfoLength: UInt16 = 0

    public init(count: UInt32 = 0) {
        self.count = count
    }
}

// MARK: - FLUSH

/// SMB2 FLUSH Request (Section 2.2.17)
public struct SMB2FlushRequest: Sendable {
    public static let structureSize: UInt16 = 24

    public var reserved1: UInt16 = 0
    public var reserved2: UInt32 = 0
    public var fileId: SMB2FileId

    public init(fileId: SMB2FileId = SMB2FileId()) {
        self.fileId = fileId
    }
}

/// SMB2 FLUSH Response (Section 2.2.18)
public struct SMB2FlushResponse: Sendable {
    public static let structureSize: UInt16 = 4
    public var reserved: UInt16 = 0

    public init() {}
}

// MARK: - LOCK

/// SMB2 LOCK_ELEMENT structure (Section 2.2.26.1)
/// Represents a single byte-range lock
public struct SMB2LockElement: Sendable {
    /// Starting offset of the lock range
    public var offset: UInt64

    /// Length of the lock range
    public var length: UInt64

    /// Lock flags
    public var flags: SMB2LockFlags

    /// Reserved (must be 0)
    public var reserved: UInt32

    public init(offset: UInt64 = 0, length: UInt64 = 0, flags: SMB2LockFlags = [], reserved: UInt32 = 0) {
        self.offset = offset
        self.length = length
        self.flags = flags
        self.reserved = reserved
    }
}

/// SMB2 Lock Flags (Section 2.2.26.1)
public struct SMB2LockFlags: OptionSet, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    /// Shared (read) lock - multiple clients can hold shared locks
    public static let sharedLock = SMB2LockFlags(rawValue: 0x00000001)

    /// Exclusive (write) lock - only one client can hold
    public static let exclusiveLock = SMB2LockFlags(rawValue: 0x00000002)

    /// Unlock a previously held lock
    public static let unlock = SMB2LockFlags(rawValue: 0x00000004)

    /// Fail immediately if lock cannot be granted (don't wait)
    public static let failImmediately = SMB2LockFlags(rawValue: 0x00000010)
}

/// SMB2 LOCK Request (Section 2.2.26)
public struct SMB2LockRequest: Sendable {
    public static let structureSize: UInt16 = 48

    public var lockCount: UInt16
    public var lockSequence: UInt32  // LockSequenceIndex (4 bits) + LockSequenceNumber (28 bits)
    public var fileId: SMB2FileId

    /// Array of lock elements
    public var locks: [SMB2LockElement]

    public init(lockCount: UInt16 = 0, lockSequence: UInt32 = 0, fileId: SMB2FileId = SMB2FileId(), locks: [SMB2LockElement] = []) {
        self.lockCount = lockCount
        self.lockSequence = lockSequence
        self.fileId = fileId
        self.locks = locks
    }
}

/// SMB2 LOCK Response (Section 2.2.27)
public struct SMB2LockResponse: Sendable {
    public static let structureSize: UInt16 = 4
    public var reserved: UInt16 = 0

    public init() {}
}

// MARK: - ECHO

/// SMB2 ECHO Request (Section 2.2.28)
public struct SMB2EchoRequest: Sendable {
    public static let structureSize: UInt16 = 4
    public var reserved: UInt16 = 0

    public init() {}
}

/// SMB2 ECHO Response (Section 2.2.29)
public struct SMB2EchoResponse: Sendable {
    public static let structureSize: UInt16 = 4
    public var reserved: UInt16 = 0

    public init() {}
}

// MARK: - CANCEL

/// SMB2 CANCEL Request (Section 2.2.30)
/// Note: CANCEL has no body beyond the 4-byte structure. The MessageId or AsyncId
/// in the header identifies the request to cancel. Per MS-SMB2 3.3.5.16, the server
/// does not send a response to CANCEL requests.
public struct SMB2CancelRequest: Sendable {
    public static let structureSize: UInt16 = 4
    public var reserved: UInt16 = 0

    public init() {}
}

// MARK: - QUERY_DIRECTORY

/// SMB2 QUERY_DIRECTORY Request (Section 2.2.33)
public struct SMB2QueryDirectoryRequest: Sendable {
    public static let structureSize: UInt16 = 33

    public var fileInformationClass: UInt8
    public var flags: UInt8
    public var fileIndex: UInt32
    public var fileId: SMB2FileId
    public var fileNameOffset: UInt16
    public var fileNameLength: UInt16
    public var outputBufferLength: UInt32
    public var fileName: String  // Search pattern, e.g. "*"

    public init() {
        fileInformationClass = 0
        flags = 0
        fileIndex = 0
        fileId = SMB2FileId()
        fileNameOffset = 0
        fileNameLength = 0
        outputBufferLength = 0
        fileName = ""
    }
}

/// SMB2 QUERY_DIRECTORY Response (Section 2.2.34)
public struct SMB2QueryDirectoryResponse: Sendable {
    public static let structureSize: UInt16 = 9

    public var outputBufferOffset: UInt16
    public var outputBufferLength: UInt32
    public var outputBuffer: Data

    public init(outputBuffer: Data = Data()) {
        self.outputBufferOffset = UInt16(SMB2_HEADER_SIZE + 8)
        self.outputBufferLength = UInt32(outputBuffer.count)
        self.outputBuffer = outputBuffer
    }
}

// MARK: - QUERY_INFO

/// SMB2 QUERY_INFO Request (Section 2.2.37)
public struct SMB2QueryInfoRequest: Sendable {
    public static let structureSize: UInt16 = 41

    public var infoType: UInt8
    public var fileInfoClass: UInt8
    public var outputBufferLength: UInt32
    public var inputBufferOffset: UInt16 = 0
    public var reserved: UInt16 = 0
    public var inputBufferLength: UInt32 = 0
    public var additionalInformation: UInt32 = 0
    public var flags: UInt32 = 0
    public var fileId: SMB2FileId

    public init() {
        infoType = 0
        fileInfoClass = 0
        outputBufferLength = 0
        fileId = SMB2FileId()
    }
}

/// SMB2 QUERY_INFO Response (Section 2.2.38)
public struct SMB2QueryInfoResponse: Sendable {
    public static let structureSize: UInt16 = 9

    public var outputBufferOffset: UInt16
    public var outputBufferLength: UInt32
    public var outputBuffer: Data

    public init(outputBuffer: Data = Data()) {
        self.outputBufferOffset = UInt16(SMB2_HEADER_SIZE + 8)
        self.outputBufferLength = UInt32(outputBuffer.count)
        self.outputBuffer = outputBuffer
    }
}

// MARK: - SET_INFO

/// SMB2 SET_INFO Request (Section 2.2.39)
public struct SMB2SetInfoRequest: Sendable {
    public static let structureSize: UInt16 = 33

    public var infoType: UInt8
    public var fileInfoClass: UInt8
    public var bufferLength: UInt32
    public var bufferOffset: UInt16
    public var reserved: UInt16 = 0
    public var additionalInformation: UInt32 = 0
    public var fileId: SMB2FileId
    public var buffer: Data

    public init() {
        infoType = 0
        fileInfoClass = 0
        bufferLength = 0
        bufferOffset = 0
        fileId = SMB2FileId()
        buffer = Data()
    }
}

/// SMB2 SET_INFO Response (Section 2.2.40)
public struct SMB2SetInfoResponse: Sendable {
    public static let structureSize: UInt16 = 2

    public init() {}
}

// MARK: - OPLOCK_BREAK

/// SMB2 Oplock Levels (MS-SMB2 Section 2.2.14, 2.2.23)
public enum SMB2OplockLevel: UInt8, Sendable {
    case none = 0x00        // No oplock
    case levelII = 0x01     // Shared read cache (Level II)
    case exclusive = 0x08   // Exclusive cache
    case batch = 0x09       // Batch oplock
    case lease = 0xFF       // Lease-based oplock (SMB2.1+)
}

/// SMB2 OPLOCK_BREAK Notification/Acknowledgment (MS-SMB2 Section 2.2.23)
/// Structure size is 24 bytes.
/// Used for both:
/// 1. Server-to-client notification (server breaks client's oplock)
/// 2. Client-to-server acknowledgment (client acknowledges the break)
public struct SMB2OplockBreak: Sendable {
    public static let structureSize: UInt16 = 24

    /// The new oplock level
    /// For notification: level to downgrade to
    /// For acknowledgment: level client is willing to accept
    public var oplockLevel: UInt8

    /// Reserved (1 byte)
    public var reserved: UInt8 = 0

    /// Reserved2 (4 bytes per MS-SMB2 2.2.23.1 / 2.2.24.1)
    public var reserved2: UInt32 = 0

    /// File ID for the file whose oplock is being broken
    public var fileId: SMB2FileId

    public init(oplockLevel: UInt8 = 0, fileId: SMB2FileId = SMB2FileId()) {
        self.oplockLevel = oplockLevel
        self.fileId = fileId
    }

    public init(oplockLevel: SMB2OplockLevel, fileId: SMB2FileId) {
        self.oplockLevel = oplockLevel.rawValue
        self.fileId = fileId
    }
}

// MARK: - ERROR Response

/// SMB2 ERROR Response (Section 2.2.2)
public struct SMB2ErrorResponse: Sendable {
    public static let structureSize: UInt16 = 9

    public var errorContextCount: UInt8 = 0
    public var reserved: UInt8 = 0
    public var byteCount: UInt32 = 0
    public var errorData: Data = Data()

    public init() {}
}

// MARK: - File Information Classes

/// File Information Types (InfoType field)
public enum SMB2InfoType: UInt8, Sendable {
    case file = 0x01
    case filesystem = 0x02
    case security = 0x03
    case quota = 0x04
}

/// File Information Classes for QUERY_INFO
public enum SMB2FileInfoClass: UInt8, Sendable {
    // File info classes (InfoType = 0x01)
    case basicInformation = 0x04
    case standardInformation = 0x05
    case internalInformation = 0x06
    case eaInformation = 0x07
    case accessInformation = 0x08
    case nameInformation = 0x09
    case renameInformation = 0x0A
    case dispositionInformation = 0x0D
    case positionInformation = 0x0E
    case fullEaInformation = 0x0F
    case modeInformation = 0x10
    case alignmentInformation = 0x11
    case allInformation = 0x12
    case allocationInformation = 0x13
    case endOfFileInformation = 0x14
    case streamInformation = 0x16
    case compressionInformation = 0x1C
    case networkOpenInformation = 0x22
    case attributeTagInformation = 0x23
    case idBothDirectoryInformation = 0x25
    case idFullDirectoryInformation = 0x26
    case normalizedNameInformation = 0x30
    case idInformation = 0x3B
}

/// Filesystem Information Classes for QUERY_INFO
public enum SMB2FSInfoClass: UInt8, Sendable {
    case volumeInformation = 0x01
    case labelInformation = 0x02
    case sizeInformation = 0x03
    case deviceInformation = 0x04
    case attributeInformation = 0x05
    case controlInformation = 0x06
    case fullSizeInformation = 0x07
    case objectIdInformation = 0x08
    case driverPathInformation = 0x09
    case sectorSizeInformation = 0x0B
}

/// Directory Information Classes for QUERY_DIRECTORY
public enum SMB2DirectoryInfoClass: UInt8, Sendable {
    case directoryInformation = 0x01
    case fullDirectoryInformation = 0x02
    case bothDirectoryInformation = 0x03
    case namesInformation = 0x0C
    case idBothDirectoryInformation = 0x25
    case idFullDirectoryInformation = 0x26
}

// MARK: - Create Disposition values

public enum SMB2CreateDisposition: UInt32, Sendable {
    case supersede = 0     // If exists, overwrite. If not, create.
    case open = 1          // If exists, open. If not, fail.
    case create = 2        // If exists, fail. If not, create.
    case openIf = 3        // If exists, open. If not, create.
    case overwrite = 4     // If exists, overwrite. If not, fail.
    case overwriteIf = 5   // If exists, overwrite. If not, create.
}

// MARK: - Create Action results

public enum SMB2CreateAction: UInt32, Sendable {
    case superseded = 0
    case opened = 1
    case created = 2
    case overwritten = 3
}

// MARK: - IOCTL

/// SMB2 IOCTL Request (Section 2.2.31)
public struct SMB2IoctlRequest: Sendable {
    public static let structureSize: UInt16 = 57

    public var reserved: UInt16 = 0
    public var ctlCode: UInt32
    public var fileId: SMB2FileId
    public var inputOffset: UInt32
    public var inputCount: UInt32
    public var maxInputResponse: UInt32
    public var outputOffset: UInt32
    public var outputCount: UInt32
    public var maxOutputResponse: UInt32
    public var flags: UInt32
    public var reserved2: UInt32 = 0
    public var inputBuffer: Data

    public init() {
        ctlCode = 0
        fileId = SMB2FileId()
        inputOffset = 0
        inputCount = 0
        maxInputResponse = 0
        outputOffset = 0
        outputCount = 0
        maxOutputResponse = 0
        flags = 0
        inputBuffer = Data()
    }
}

/// SMB2 IOCTL Response (Section 2.2.32)
public struct SMB2IoctlResponse: Sendable {
    public static let structureSize: UInt16 = 49

    public var reserved: UInt16 = 0
    public var ctlCode: UInt32
    public var fileId: SMB2FileId
    public var inputOffset: UInt32
    public var inputCount: UInt32
    public var outputOffset: UInt32
    public var outputCount: UInt32
    public var flags: UInt32
    public var reserved2: UInt32 = 0
    public var outputBuffer: Data

    public init(ctlCode: UInt32 = 0, fileId: SMB2FileId = SMB2FileId(), outputBuffer: Data = Data()) {
        self.ctlCode = ctlCode
        self.fileId = fileId
        self.inputOffset = 0
        self.inputCount = 0
        self.outputOffset = UInt32(SMB2_HEADER_SIZE + 48)
        self.outputCount = UInt32(outputBuffer.count)
        self.flags = 0
        self.outputBuffer = outputBuffer
    }
}

// MARK: - IOCTL Control Codes

public enum SMB2CtlCode: UInt32, Sendable {
    case fsctlDfsGetReferrals = 0x00060194
    case fsctlPipeTransceive = 0x0011C017
    case fsctlPipeWait = 0x00110018
    case fsctlValidateNegotiateInfo = 0x00140204
    case fsctlQueryNetworkInterfaceInfo = 0x001401FC
    case fsctlFileLevelTrim = 0x00098208
    case fsctlCreateOrGetObjectId = 0x000900C0
}

// MARK: - Query Directory Flags

public struct SMB2QueryDirectoryFlags: OptionSet, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let restartScans = SMB2QueryDirectoryFlags(rawValue: 0x01)
    public static let returnSingleEntry = SMB2QueryDirectoryFlags(rawValue: 0x02)
    public static let indexSpecified = SMB2QueryDirectoryFlags(rawValue: 0x04)
    public static let reopen = SMB2QueryDirectoryFlags(rawValue: 0x10)
}

// MARK: - CREATE Context

/// SMB2 CREATE Context structure (Section 2.2.13.2)
public struct SMB2CreateContext: Sendable {
    public var next: UInt32 = 0            // Offset to next context (0 if last)
    public var nameOffset: UInt16 = 0      // Offset to name from start of this structure
    public var nameLength: UInt16 = 0
    public var reserved: UInt16 = 0
    public var dataOffset: UInt16 = 0      // Offset to data from start of this structure
    public var dataLength: UInt32 = 0
    public var name: String = ""           // Context name (e.g., "AAPL")
    public var data: Data = Data()         // Context-specific data

    public init() {}

    public init(name: String, data: Data) {
        self.name = name
        self.data = data
    }
}

// MARK: - AAPL Create Context Extension

/// AAPL Create Context tag (Apple's proprietary SMB2 extension)
public let SMB2_CREATE_TAG_AAPL = "AAPL"

/// AAPL command codes
public enum AAPLCommand: UInt32, Sendable {
    case serverQuery = 1
    case resolveId = 2
}

/// AAPL request bitmap flags - what client is requesting
public struct AAPLRequestBitmap: OptionSet, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public static let serverCaps = AAPLRequestBitmap(rawValue: 1)
    public static let volumeCaps = AAPLRequestBitmap(rawValue: 2)
    public static let modelInfo = AAPLRequestBitmap(rawValue: 4)
}

/// AAPL server capability flags
public struct AAPLServerCaps: OptionSet, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    /// Server supports returning metadata in directory enumeration
    public static let supportsReadDirAttr = AAPLServerCaps(rawValue: 1)
    /// Server supports OS X copyfile syscall
    public static let supportsOSXCopyfile = AAPLServerCaps(rawValue: 2)
    /// Server is UNIX-based
    public static let unixBased = AAPLServerCaps(rawValue: 4)
    /// Server supports NFS-style ACEs
    public static let supportsNFSACE = AAPLServerCaps(rawValue: 8)
}

/// AAPL volume capability flags
public struct AAPLVolumeCaps: OptionSet, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    /// Volume supports resolve ID
    public static let supportsResolveID = AAPLVolumeCaps(rawValue: 1)
    /// Volume is case-sensitive
    public static let caseSensitive = AAPLVolumeCaps(rawValue: 2)
    /// Volume uses full sync
    public static let fullSync = AAPLVolumeCaps(rawValue: 4)
}

/// AAPL Server Query Request (sent by client in CREATE context)
public struct AAPLServerQueryRequest: Sendable {
    public var command: UInt32 = AAPLCommand.serverQuery.rawValue
    public var reserved: UInt32 = 0
    public var requestBitmap: AAPLRequestBitmap
    public var clientCapabilities: AAPLServerCaps

    public init(requestBitmap: AAPLRequestBitmap = [], clientCapabilities: AAPLServerCaps = []) {
        self.requestBitmap = requestBitmap
        self.clientCapabilities = clientCapabilities
    }
}

/// AAPL Server Query Response (sent by server in CREATE response context)
public struct AAPLServerQueryResponse: Sendable {
    public var command: UInt32 = AAPLCommand.serverQuery.rawValue
    public var reserved: UInt32 = 0
    public var replyBitmap: AAPLRequestBitmap
    public var serverCapabilities: AAPLServerCaps?   // Present if SERVER_CAPS in bitmap
    public var volumeCapabilities: AAPLVolumeCaps?   // Present if VOLUME_CAPS in bitmap
    public var modelString: String?                   // Present if MODEL_INFO in bitmap

    public init(
        replyBitmap: AAPLRequestBitmap = [],
        serverCapabilities: AAPLServerCaps? = nil,
        volumeCapabilities: AAPLVolumeCaps? = nil,
        modelString: String? = nil
    ) {
        self.replyBitmap = replyBitmap
        self.serverCapabilities = serverCapabilities
        self.volumeCapabilities = volumeCapabilities
        self.modelString = modelString
    }
}

// MARK: - CHANGE_NOTIFY

/// SMB2 CHANGE_NOTIFY Request (Section 2.2.35)
public struct SMB2ChangeNotifyRequest: Sendable {
    public static let structureSize: UInt16 = 32

    public var flags: SMB2ChangeNotifyFlags
    public var outputBufferLength: UInt32
    public var fileId: SMB2FileId
    public var completionFilter: SMB2CompletionFilter
    public var reserved: UInt32 = 0

    public init(
        flags: SMB2ChangeNotifyFlags = [],
        outputBufferLength: UInt32 = 0,
        fileId: SMB2FileId = SMB2FileId(),
        completionFilter: SMB2CompletionFilter = []
    ) {
        self.flags = flags
        self.outputBufferLength = outputBufferLength
        self.fileId = fileId
        self.completionFilter = completionFilter
    }
}

/// SMB2 CHANGE_NOTIFY Response (Section 2.2.36)
public struct SMB2ChangeNotifyResponse: Sendable {
    public static let structureSize: UInt16 = 9

    public var outputBufferOffset: UInt16
    public var outputBufferLength: UInt32
    public var outputBuffer: Data  // Array of FILE_NOTIFY_INFORMATION structures

    public init(outputBuffer: Data = Data()) {
        self.outputBufferOffset = UInt16(SMB2_HEADER_SIZE + 8)
        self.outputBufferLength = UInt32(outputBuffer.count)
        self.outputBuffer = outputBuffer
    }
}

/// CHANGE_NOTIFY Request Flags (Section 2.2.35)
public struct SMB2ChangeNotifyFlags: OptionSet, Sendable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    /// Monitor changes on any file or directory contained beneath the directory specified by FileId
    public static let watchTree = SMB2ChangeNotifyFlags(rawValue: 0x0001)
}

/// CHANGE_NOTIFY CompletionFilter values (Section 2.2.35)
public struct SMB2CompletionFilter: OptionSet, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    /// Notify if a file-name changes
    public static let fileName = SMB2CompletionFilter(rawValue: 0x00000001)
    /// Notify if a directory name changes
    public static let dirName = SMB2CompletionFilter(rawValue: 0x00000002)
    /// Notify if a file's attributes change
    public static let attributes = SMB2CompletionFilter(rawValue: 0x00000004)
    /// Notify if a file's size changes
    public static let size = SMB2CompletionFilter(rawValue: 0x00000008)
    /// Notify if the last write time of a file changes
    public static let lastWrite = SMB2CompletionFilter(rawValue: 0x00000010)
    /// Notify if the last access time of a file changes
    public static let lastAccess = SMB2CompletionFilter(rawValue: 0x00000020)
    /// Notify if the creation time of a file changes
    public static let creation = SMB2CompletionFilter(rawValue: 0x00000040)
    /// Notify if a file's extended attributes (EAs) change
    public static let ea = SMB2CompletionFilter(rawValue: 0x00000080)
    /// Notify of a file's access control list (ACL) settings change
    public static let security = SMB2CompletionFilter(rawValue: 0x00000100)
    /// Notify if a named stream is added to a file
    public static let streamName = SMB2CompletionFilter(rawValue: 0x00000200)
    /// Notify if the size of a named stream is changed
    public static let streamSize = SMB2CompletionFilter(rawValue: 0x00000400)
    /// Notify if a named stream is modified
    public static let streamWrite = SMB2CompletionFilter(rawValue: 0x00000800)
}

/// FILE_NOTIFY_INFORMATION Action values (MS-FSCC Section 2.7.1)
public enum FileNotifyAction: UInt32, Sendable {
    case added = 0x00000001
    case removed = 0x00000002
    case modified = 0x00000003
    case renamedOldName = 0x00000004
    case renamedNewName = 0x00000005
    case addedStream = 0x00000006
    case removedStream = 0x00000007
    case modifiedStream = 0x00000008
    case removedByDelete = 0x00000009
    case idNotTunnelled = 0x0000000A
    case tunnelledIdCollision = 0x0000000B
}

/// FILE_NOTIFY_INFORMATION structure (MS-FSCC Section 2.7.1)
public struct FileNotifyInformation: Sendable {
    public var nextEntryOffset: UInt32  // Offset to next entry (0 if last)
    public var action: FileNotifyAction
    public var fileName: String         // UTF-16LE encoded filename

    public init(nextEntryOffset: UInt32 = 0, action: FileNotifyAction, fileName: String) {
        self.nextEntryOffset = nextEntryOffset
        self.action = action
        self.fileName = fileName
    }
}
