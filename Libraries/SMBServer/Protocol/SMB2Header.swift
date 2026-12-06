// SMB2Header.swift
// SMBServer
//
// SMB2 packet header structure and command codes

import Foundation

/// SMB1 Protocol identifier: 0xFF 'S' 'M' 'B' (little-endian: 0x424D53FF)
let SMB1_PROTOCOL_ID: UInt32 = 0x424D53FF

/// SMB2 Protocol identifier: 0xFE 'S' 'M' 'B' (little-endian: 0x424D53FE)
let SMB2_PROTOCOL_ID: UInt32 = 0x424D53FE

/// SMB2 Header size in bytes
let SMB2_HEADER_SIZE = 64

/// SMB2 Command codes (Section 2.2.1)
public enum SMB2Command: UInt16, Sendable {
    case negotiate = 0x0000
    case sessionSetup = 0x0001
    case logoff = 0x0002
    case treeConnect = 0x0003
    case treeDisconnect = 0x0004
    case create = 0x0005
    case close = 0x0006
    case flush = 0x0007
    case read = 0x0008
    case write = 0x0009
    case lock = 0x000A
    case ioctl = 0x000B
    case cancel = 0x000C
    case echo = 0x000D
    case queryDirectory = 0x000E
    case changeNotify = 0x000F
    case queryInfo = 0x0010
    case setInfo = 0x0011
    case oplockBreak = 0x0012
    case serverToClientNotification = 0x0013
}

/// SMB2 Header Flags (Section 2.2.1)
public struct SMB2Flags: OptionSet, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    /// Response flag - indicates message is a response
    public static let serverToRedir = SMB2Flags(rawValue: 0x00000001)
    /// Async command - uses AsyncId instead of TreeId
    public static let asyncCommand = SMB2Flags(rawValue: 0x00000002)
    /// Related operations in compound request
    public static let relatedOperations = SMB2Flags(rawValue: 0x00000004)
    /// Message is signed
    public static let signed = SMB2Flags(rawValue: 0x00000008)
    /// Priority mask (SMB 3.1.1)
    public static let priorityMask = SMB2Flags(rawValue: 0x00000070)
    /// DFS operation
    public static let dfsOperations = SMB2Flags(rawValue: 0x10000000)
    /// Replay operation (SMB 3.x)
    public static let replayOperation = SMB2Flags(rawValue: 0x20000000)
}

/// SMB2 Packet Header (64 bytes)
/// Section 2.2.1 - SYNC variant (most common)
public struct SMB2Header: Sendable {
    public var protocolId: UInt32 = SMB2_PROTOCOL_ID
    public var structureSize: UInt16 = 64
    public var creditCharge: UInt16 = 0
    public var status: UInt32 = 0  // NT Status for responses, ChannelSequence for requests (SMB 3.x)
    public var command: SMB2Command
    public var credits: UInt16 = 0  // CreditRequest (request) or CreditResponse (response)
    public var flags: SMB2Flags = []
    public var nextCommand: UInt32 = 0  // Offset to next command in compound
    public var messageId: UInt64 = 0
    public var reserved: UInt32 = 0  // Reserved in SYNC, high bits of AsyncId in ASYNC
    public var treeId: UInt32 = 0  // TreeId in SYNC, low bits of AsyncId in ASYNC
    public var sessionId: UInt64 = 0
    public var signature: (UInt64, UInt64) = (0, 0)  // 16 bytes

    public init(command: SMB2Command) {
        self.command = command
    }

    /// Full initializer for decoder
    public init(
        protocolId: UInt32,
        structureSize: UInt16,
        creditCharge: UInt16,
        status: UInt32,
        command: SMB2Command,
        credits: UInt16,
        flags: SMB2Flags,
        nextCommand: UInt32,
        messageId: UInt64,
        reserved: UInt32,
        treeId: UInt32,
        sessionId: UInt64,
        signature: (UInt64, UInt64)
    ) {
        self.protocolId = protocolId
        self.structureSize = structureSize
        self.creditCharge = creditCharge
        self.status = status
        self.command = command
        self.credits = credits
        self.flags = flags
        self.nextCommand = nextCommand
        self.messageId = messageId
        self.reserved = reserved
        self.treeId = treeId
        self.sessionId = sessionId
        self.signature = signature
    }

    /// Create a response header from a request header (always clears request-only flags and zeroes signature)
    public static func response(
        to request: SMB2Header,
        status: NTStatus = .success,
        credits: UInt16 = 1
    ) -> SMB2Header {
        var response = SMB2Header(command: request.command)
        response.creditCharge = request.creditCharge
        response.status = status.rawValue
        response.flags = [.serverToRedir]
        response.nextCommand = 0
        response.messageId = request.messageId
        response.reserved = 0
        response.sessionId = request.sessionId
        response.treeId = request.treeId
        response.credits = credits
        response.signature = (0, 0)
        return response
    }
}

/// SMB2 Dialect versions (Section 2.2.3)
public enum SMB2Dialect: UInt16, Sendable, CaseIterable {
    case smb202 = 0x0202  // SMB 2.0.2
    case smb210 = 0x0210  // SMB 2.1
    case smb300 = 0x0300  // SMB 3.0
    case smb302 = 0x0302  // SMB 3.0.2
    case smb311 = 0x0311  // SMB 3.1.1
    case wildcard = 0x02FF  // SMB 2.??? (negotiate any 2.x)

    public var description: String {
        switch self {
        case .smb202: return "SMB 2.0.2"
        case .smb210: return "SMB 2.1"
        case .smb300: return "SMB 3.0"
        case .smb302: return "SMB 3.0.2"
        case .smb311: return "SMB 3.1.1"
        case .wildcard: return "SMB 2.???"
        }
    }
}

/// SMB2 Security Mode (Section 2.2.3)
public struct SMB2SecurityMode: OptionSet, Sendable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public static let signingEnabled = SMB2SecurityMode(rawValue: 0x0001)
    public static let signingRequired = SMB2SecurityMode(rawValue: 0x0002)
}

/// SMB2 Global Capabilities (Section 2.2.3)
public struct SMB2Capabilities: OptionSet, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let dfs = SMB2Capabilities(rawValue: 0x00000001)
    public static let leasing = SMB2Capabilities(rawValue: 0x00000002)
    public static let largeMTU = SMB2Capabilities(rawValue: 0x00000004)
    public static let multiChannel = SMB2Capabilities(rawValue: 0x00000008)
    public static let persistentHandles = SMB2Capabilities(rawValue: 0x00000010)
    public static let directoryLeasing = SMB2Capabilities(rawValue: 0x00000020)
    public static let encryption = SMB2Capabilities(rawValue: 0x00000040)
    public static let notifications = SMB2Capabilities(rawValue: 0x00000080)
}

/// SMB2 Session Flags (Section 2.2.6)
public struct SMB2SessionFlags: OptionSet, Sendable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public static let isGuest = SMB2SessionFlags(rawValue: 0x0001)
    public static let isNull = SMB2SessionFlags(rawValue: 0x0002)
    public static let encryptData = SMB2SessionFlags(rawValue: 0x0004)
}

/// SMB2 Share Type (Section 2.2.10)
public enum SMB2ShareType: UInt8, Sendable {
    case disk = 0x01
    case pipe = 0x02
    case print = 0x03
}

/// SMB2 Share Flags (Section 2.2.10)
public struct SMB2ShareFlags: OptionSet, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let manualCaching = SMB2ShareFlags([])
    public static let autoCaching = SMB2ShareFlags(rawValue: 0x00000010)
    public static let vdoCaching = SMB2ShareFlags(rawValue: 0x00000020)
    public static let noCaching = SMB2ShareFlags(rawValue: 0x00000030)
    public static let dfs = SMB2ShareFlags(rawValue: 0x00000001)
    public static let dfsRoot = SMB2ShareFlags(rawValue: 0x00000002)
    public static let restrictExclusiveOpens = SMB2ShareFlags(rawValue: 0x00000100)
    public static let forceSharedDelete = SMB2ShareFlags(rawValue: 0x00000200)
    public static let allowNamespaceCaching = SMB2ShareFlags(rawValue: 0x00000400)
    public static let accessBasedDirectoryEnum = SMB2ShareFlags(rawValue: 0x00000800)
    public static let forceLevelIIOplock = SMB2ShareFlags(rawValue: 0x00001000)
    public static let enableHashV1 = SMB2ShareFlags(rawValue: 0x00002000)
    public static let enableHashV2 = SMB2ShareFlags(rawValue: 0x00004000)
    public static let encryptData = SMB2ShareFlags(rawValue: 0x00008000)
}

/// SMB2 Share Capabilities (Section 2.2.10)
public struct SMB2ShareCapabilities: OptionSet, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let dfs = SMB2ShareCapabilities(rawValue: 0x00000008)
    public static let continuousAvailability = SMB2ShareCapabilities(rawValue: 0x00000010)
    public static let scaleout = SMB2ShareCapabilities(rawValue: 0x00000020)
    public static let cluster = SMB2ShareCapabilities(rawValue: 0x00000040)
    public static let asymmetric = SMB2ShareCapabilities(rawValue: 0x00000080)
    public static let redirectToOwner = SMB2ShareCapabilities(rawValue: 0x00000100)
}

/// SMB2 File ID (16 bytes)
public struct SMB2FileId: Hashable, Sendable {
    public var persistent: UInt64
    public var volatile: UInt64

    public init(persistent: UInt64 = 0, volatile: UInt64 = 0) {
        self.persistent = persistent
        self.volatile = volatile
    }

    public static let invalid = SMB2FileId(persistent: 0xFFFFFFFFFFFFFFFF, volatile: 0xFFFFFFFFFFFFFFFF)
}
