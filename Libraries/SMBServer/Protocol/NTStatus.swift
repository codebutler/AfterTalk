// NTStatus.swift
// SMBServer
//
// NT Status codes for SMB2 responses
// Reference: [MS-ERREF] Section 2.3

import Foundation

/// NT Status codes
public enum NTStatus: UInt32, Sendable, Error {
    // Success codes
    case success = 0x00000000
    case pending = 0x00000103
    case notify_cleanup = 0x0000010B
    case notify_enum_dir = 0x0000010C

    // Information codes (0x40000000 range)
    case bufferOverflow = 0x80000005
    case noMoreFiles = 0x80000006
    case noMoreEntries = 0x8000001A

    // Warning codes
    case objectNameExists = 0x40000000

    // Error codes (0xC0000000 range)
    case unsuccessful = 0xC0000001
    case internalError = 0xC00000E5
    case notImplemented = 0xC0000002
    case invalidInfoClass = 0xC0000003
    case infoLengthMismatch = 0xC0000004
    case accessViolation = 0xC0000005
    case invalidHandle = 0xC0000008
    case invalidParameter = 0xC000000D
    case noSuchDevice = 0xC000000E
    case noSuchFile = 0xC000000F
    case invalidDeviceRequest = 0xC0000010
    case endOfFile = 0xC0000011
    case moreProcessingRequired = 0xC0000016
    case accessDenied = 0xC0000022
    case bufferTooSmall = 0xC0000023
    case objectTypeMismatch = 0xC0000024
    case objectNameInvalid = 0xC0000033
    case objectNameNotFound = 0xC0000034
    case objectNameCollision = 0xC0000035
    case objectPathInvalid = 0xC0000039
    case objectPathNotFound = 0xC000003A
    case objectPathSyntaxBad = 0xC000003B
    case dataOverrun = 0xC000003C
    case sharingViolation = 0xC0000043
    case quotaExceeded = 0xC0000044
    case fileIsADirectory = 0xC00000BA
    case notSupported = 0xC00000BB
    case networkNameDeleted = 0xC00000C9
    case badNetworkName = 0xC00000CC
    case requestNotAccepted = 0xC00000D0
    case notSameDevice = 0xC00000D4
    case directoryNotEmpty = 0xC0000101
    case notADirectory = 0xC0000103
    case fileClosed = 0xC0000128
    case fileInvalid = 0xC0000098
    case cannotDelete = 0xC0000121
    case fileRenamed = 0xC00000D5
    case processIsTerminating = 0xC000010A
    case fileDeleted = 0xC0000123
    case fileInvalidFileId = 0xC0000129
    case networkOpenRestriction = 0xC0000201
    case userSessionDeleted = 0xC0000203
    case networkSessionExpired = 0xC000035C
    case smbBadFID = 0x00060001  // SMB-specific

    // Authentication errors
    case logonFailure = 0xC000006D
    case accountRestriction = 0xC000006E
    case invalidLogonHours = 0xC000006F
    case invalidWorkstation = 0xC0000070
    case passwordExpired = 0xC0000071
    case accountDisabled = 0xC0000072
    case wrongPassword = 0xC000006A
    case noSuchUser = 0xC0000064

    // File system errors
    case diskFull = 0xC000007F
    case mediaMayHaveChanged = 0x8000001E
    case mediaWriteProtected = 0xC00000A2
    case fileLockConflict = 0xC0000054
    case lockNotGranted = 0xC0000055
    case rangeNotLocked = 0xC000007E

    // Pipe status codes
    case pipeEmpty = 0xC00000D9
    case pipeDisconnected = 0xC00000B0
    case pipeBusy = 0xC00000AE

    // Oplock errors
    case invalidOplockProtocol = 0xC00000E3

    // Misc
    case cancelled = 0xC0000120
    case invalidNetworkResponse = 0xC00000C3
    case unexpectedNetworkError = 0xC00000C4
    case badNetworkPath = 0xC00000BE
    case networkBusy = 0xC00000BF
    case connectionDisconnected = 0xC000020C
    case connectionReset = 0xC000020D
    case notFound = 0xC0000225
    case pathNotCovered = 0xC0000257
    case dfsUnavailable = 0xC000026D
    case serverUnavailable = 0xC0000466

    /// Check if this is a success status
    public var isSuccess: Bool {
        rawValue == 0 || (rawValue & 0xC0000000) == 0
    }

    /// Check if this is an error status
    public var isError: Bool {
        (rawValue & 0xC0000000) == 0xC0000000
    }

    /// Check if this is a warning status
    public var isWarning: Bool {
        (rawValue & 0x80000000) != 0 && !isError
    }

    public var description: String {
        switch self {
        case .success: return "STATUS_SUCCESS"
        case .pending: return "STATUS_PENDING"
        case .bufferOverflow: return "STATUS_BUFFER_OVERFLOW"
        case .noMoreFiles: return "STATUS_NO_MORE_FILES"
        case .noMoreEntries: return "STATUS_NO_MORE_ENTRIES"
        case .invalidParameter: return "STATUS_INVALID_PARAMETER"
        case .noSuchFile: return "STATUS_NO_SUCH_FILE"
        case .accessDenied: return "STATUS_ACCESS_DENIED"
        case .objectNameNotFound: return "STATUS_OBJECT_NAME_NOT_FOUND"
        case .objectNameCollision: return "STATUS_OBJECT_NAME_COLLISION"
        case .objectPathNotFound: return "STATUS_OBJECT_PATH_NOT_FOUND"
        case .sharingViolation: return "STATUS_SHARING_VIOLATION"
        case .fileIsADirectory: return "STATUS_FILE_IS_A_DIRECTORY"
        case .notADirectory: return "STATUS_NOT_A_DIRECTORY"
        case .directoryNotEmpty: return "STATUS_DIRECTORY_NOT_EMPTY"
        case .endOfFile: return "STATUS_END_OF_FILE"
        case .badNetworkName: return "STATUS_BAD_NETWORK_NAME"
        case .userSessionDeleted: return "STATUS_USER_SESSION_DELETED"
        case .notSupported: return "STATUS_NOT_SUPPORTED"
        case .moreProcessingRequired: return "STATUS_MORE_PROCESSING_REQUIRED"
        case .logonFailure: return "STATUS_LOGON_FAILURE"
        default: return String(format: "STATUS_0x%08X", rawValue)
        }
    }
}
