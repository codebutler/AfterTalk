// SMBErrors.swift
// SMBServer
//
// Error types for SMB server operations

import Foundation

/// Errors that can occur during SMB server operations
public enum SMBError: Error, Sendable {
    // Connection errors
    case notConnected
    case connectionFailed(underlying: Error)
    case bindFailed(port: UInt16, underlying: Error)
    case listenFailed(underlying: Error)
    case acceptFailed(underlying: Error)

    // Authentication errors
    case authenticationFailed(String)
    case unauthorized

    // Share/tree errors
    case shareNotFound(String)
    case shareAccessDenied(String)
    case invalidSharePath(String)

    // File/directory errors
    case fileNotFound(String)
    case directoryNotFound(String)
    case pathNotFound(String)
    case fileExists(String)
    case directoryNotEmpty(String)
    case notADirectory(String)
    case notAFile(String)
    case invalidHandle
    case handleExpired
    case accessDenied
    case readOnlyMode

    // Operation errors
    case invalidParameter(String)
    case unsupportedOperation(String)
    case bufferOverflow
    case endOfFile
    case diskFull
    case sharingViolation

    // Protocol errors
    case protocolError(String)
    case invalidCommand(UInt16)
    case unsupportedInfoClass(UInt8)

    // Internal errors
    case internalError(String)
    case backendError(underlying: Error)

    /// Map to NT status code for SMB protocol
    public var ntStatus: UInt32 {
        switch self {
        case .notConnected, .connectionFailed:
            return 0xC000006D  // STATUS_LOGON_FAILURE
        case .bindFailed, .listenFailed, .acceptFailed:
            return 0xC00000B5  // STATUS_IO_TIMEOUT
        case .authenticationFailed, .unauthorized:
            return 0xC000006D  // STATUS_LOGON_FAILURE
        case .shareNotFound:
            return 0xC00000CC  // STATUS_BAD_NETWORK_NAME
        case .shareAccessDenied:
            return 0xC0000022  // STATUS_ACCESS_DENIED
        case .invalidSharePath:
            return 0xC0000033  // STATUS_OBJECT_NAME_INVALID
        case .fileNotFound, .pathNotFound:
            return 0xC0000034  // STATUS_OBJECT_NAME_NOT_FOUND
        case .directoryNotFound:
            return 0xC000003A  // STATUS_OBJECT_PATH_NOT_FOUND
        case .fileExists:
            return 0xC0000035  // STATUS_OBJECT_NAME_COLLISION
        case .directoryNotEmpty:
            return 0xC0000101  // STATUS_DIRECTORY_NOT_EMPTY
        case .notADirectory:
            return 0xC0000103  // STATUS_NOT_A_DIRECTORY
        case .notAFile:
            return 0xC00000BA  // STATUS_FILE_IS_A_DIRECTORY
        case .invalidHandle, .handleExpired:
            return 0xC0000008  // STATUS_INVALID_HANDLE
        case .accessDenied, .readOnlyMode:
            return 0xC0000022  // STATUS_ACCESS_DENIED
        case .invalidParameter:
            return 0xC000000D  // STATUS_INVALID_PARAMETER
        case .unsupportedOperation:
            return 0xC00000BB  // STATUS_NOT_SUPPORTED
        case .bufferOverflow:
            return 0x80000005  // STATUS_BUFFER_OVERFLOW
        case .endOfFile:
            return 0xC0000011  // STATUS_END_OF_FILE
        case .diskFull:
            return 0xC000007F  // STATUS_DISK_FULL
        case .sharingViolation:
            return 0xC0000043  // STATUS_SHARING_VIOLATION
        case .protocolError, .invalidCommand:
            return 0xC00000BB  // STATUS_NOT_SUPPORTED
        case .unsupportedInfoClass:
            return 0xC0000003  // STATUS_INVALID_INFO_CLASS
        case .internalError, .backendError:
            return 0xC0000001  // STATUS_UNSUCCESSFUL
        }
    }

    /// Map to POSIX errno
    public var posixErrno: Int32 {
        switch self {
        case .notConnected, .connectionFailed:
            return ENOTCONN
        case .bindFailed, .listenFailed, .acceptFailed:
            return EADDRINUSE
        case .authenticationFailed, .unauthorized:
            return EACCES
        case .shareNotFound, .fileNotFound, .directoryNotFound, .pathNotFound:
            return ENOENT
        case .shareAccessDenied, .accessDenied, .readOnlyMode:
            return EACCES
        case .invalidSharePath:
            return EINVAL
        case .fileExists:
            return EEXIST
        case .directoryNotEmpty:
            return ENOTEMPTY
        case .notADirectory:
            return ENOTDIR
        case .notAFile:
            return EISDIR
        case .invalidHandle, .handleExpired:
            return EBADF
        case .invalidParameter:
            return EINVAL
        case .unsupportedOperation, .unsupportedInfoClass:
            return ENOTSUP
        case .bufferOverflow:
            return EOVERFLOW
        case .endOfFile:
            return 0  // Not really an error
        case .diskFull:
            return ENOSPC
        case .sharingViolation:
            return EBUSY
        case .protocolError, .invalidCommand:
            return EPROTO
        case .internalError, .backendError:
            return EIO
        }
    }
}

extension SMBError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Not connected to SMB server"
        case .connectionFailed(let error):
            return "Connection failed: \(error.localizedDescription)"
        case .bindFailed(let port, let error):
            return "Failed to bind to port \(port): \(error.localizedDescription)"
        case .listenFailed(let error):
            return "Failed to listen: \(error.localizedDescription)"
        case .acceptFailed(let error):
            return "Failed to accept connection: \(error.localizedDescription)"
        case .authenticationFailed(let message):
            return "Authentication failed: \(message)"
        case .unauthorized:
            return "Unauthorized"
        case .shareNotFound(let name):
            return "Share not found: \(name)"
        case .shareAccessDenied(let name):
            return "Access denied to share: \(name)"
        case .invalidSharePath(let path):
            return "Invalid share path: \(path)"
        case .fileNotFound(let path):
            return "File not found: \(path)"
        case .directoryNotFound(let path):
            return "Directory not found: \(path)"
        case .pathNotFound(let path):
            return "Path not found: \(path)"
        case .fileExists(let path):
            return "File already exists: \(path)"
        case .directoryNotEmpty(let path):
            return "Directory not empty: \(path)"
        case .notADirectory(let path):
            return "Not a directory: \(path)"
        case .notAFile(let path):
            return "Not a file: \(path)"
        case .invalidHandle:
            return "Invalid file handle"
        case .handleExpired:
            return "File handle has expired"
        case .accessDenied:
            return "Access denied"
        case .readOnlyMode:
            return "Server is in read-only mode"
        case .invalidParameter(let message):
            return "Invalid parameter: \(message)"
        case .unsupportedOperation(let op):
            return "Unsupported operation: \(op)"
        case .bufferOverflow:
            return "Buffer overflow"
        case .endOfFile:
            return "End of file"
        case .diskFull:
            return "Disk full"
        case .sharingViolation:
            return "Sharing violation"
        case .protocolError(let message):
            return "Protocol error: \(message)"
        case .invalidCommand(let cmd):
            return "Invalid command: 0x\(String(cmd, radix: 16))"
        case .unsupportedInfoClass(let cls):
            return "Unsupported info class: 0x\(String(cls, radix: 16))"
        case .internalError(let message):
            return "Internal error: \(message)"
        case .backendError(let error):
            return "Backend error: \(error.localizedDescription)"
        }
    }
}

/// NT Status codes used by SMB protocol
public struct NTStatus {
    public static let success: UInt32 = 0x00000000
    public static let pending: UInt32 = 0x00000103
    public static let bufferOverflow: UInt32 = 0x80000005
    public static let noMoreFiles: UInt32 = 0x80000006
    public static let unsuccessful: UInt32 = 0xC0000001
    public static let notImplemented: UInt32 = 0xC0000002
    public static let invalidInfoClass: UInt32 = 0xC0000003
    public static let invalidHandle: UInt32 = 0xC0000008
    public static let invalidParameter: UInt32 = 0xC000000D
    public static let noSuchFile: UInt32 = 0xC000000F
    public static let endOfFile: UInt32 = 0xC0000011
    public static let moreProcessingRequired: UInt32 = 0xC0000016
    public static let accessDenied: UInt32 = 0xC0000022
    public static let bufferTooSmall: UInt32 = 0xC0000023
    public static let objectNameInvalid: UInt32 = 0xC0000033
    public static let objectNameNotFound: UInt32 = 0xC0000034
    public static let objectNameCollision: UInt32 = 0xC0000035
    public static let objectPathNotFound: UInt32 = 0xC000003A
    public static let objectPathSyntaxBad: UInt32 = 0xC000003B
    public static let sharingViolation: UInt32 = 0xC0000043
    public static let logonFailure: UInt32 = 0xC000006D
    public static let diskFull: UInt32 = 0xC000007F
    public static let fileIsADirectory: UInt32 = 0xC00000BA
    public static let notSupported: UInt32 = 0xC00000BB
    public static let badNetworkName: UInt32 = 0xC00000CC
    public static let directoryNotEmpty: UInt32 = 0xC0000101
    public static let notADirectory: UInt32 = 0xC0000103
    public static let userSessionDeleted: UInt32 = 0xC0000203
    public static let networkSessionExpired: UInt32 = 0xC000035C
}
