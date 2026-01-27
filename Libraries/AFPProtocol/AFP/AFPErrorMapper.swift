// AFPErrorMapper.swift
// AfterTalk
//
// Pure error mapping functions for AFP protocol
// Maps AFP error codes to descriptions and POSIX errno values

import Foundation

/// AFP error mapping utilities
public enum AFPErrorMapper {

    /// Describe an AFP error code
    /// - Parameter code: AFP result code
    /// - Returns: Human-readable description
    public static func describe(code: Int32) -> String {
        switch code {
        case 0:
            return "No error"
        case -5000:
            return "Access denied"
        case -5001:
            return "Authentication failed"
        case -5002:
            return "Bad UAM"
        case -5003:
            return "Bad version number"
        case -5004:
            return "Bitmap error"
        case -5005:
            return "Cannot rename"
        case -5006:
            return "Directory not empty"
        case -5007:
            return "Disk full"
        case -5008:
            return "End of file"
        case -5009:
            return "EOF error"
        case -5010:
            return "File busy"
        case -5011:
            return "Flat volume"
        case -5012:
            return "Item not found"
        case -5013:
            return "Lock error"
        case -5014:
            return "Miscellaneous error"
        case -5015:
            return "No more locks"
        case -5016:
            return "No server"
        case -5017:
            return "Object exists"
        case -5018:
            return "Object not found"
        case -5019:
            return "Parameter error"
        case -5020:
            return "Range not locked"
        case -5021:
            return "Range overlap"
        case -5022:
            return "Session closed"
        case -5023:
            return "User not authenticated"
        case -5024:
            return "Call not supported"
        case -5025:
            return "Object type error"
        case -5026:
            return "Too many files open"
        case -5027:
            return "Server going down"
        case -5028:
            return "Cannot delete"
        case -5029:
            return "Icon type error"
        case -5030:
            return "Volume locked"
        case -5031:
            return "Object locked"
        case -5032:
            return "Contains shared error"
        case -5033:
            return "ID not found"
        case -5034:
            return "ID exists"
        case -5035:
            return "Different volume"
        case -5036:
            return "Catalog changed"
        case -5037:
            return "Same object error"
        case -5038:
            return "Bad ID error"
        case -5039:
            return "Password same"
        case -5040:
            return "Password too short"
        case -5041:
            return "Password expired"
        case -5042:
            return "Inside shared error"
        case -5043:
            return "Inside trash error"
        case -5044:
            return "Password needed"
        case -5045:
            return "Password niceness error"
        case -5046:
            return "Directory not in trash"
        case -5047:
            return "Network slowed"
        case -5048:
            return "Server busy"
        case -5060:
            return "Can't mount more than one volume"
        case -5061:
            return "Already mounted"
        case -5062:
            return "Same node error"

        // AFP 3.0+ errors
        case -5063:
            return "Extended attribute not found"

        default:
            if code > 0 {
                return "AFP error: \(code)"
            }
            return "Unknown AFP error: \(code)"
        }
    }

    /// Map AFP error code to POSIX errno
    /// - Parameter afpCode: AFP result code
    /// - Returns: Corresponding POSIX errno value
    public static func toPOSIXErrno(_ afpCode: Int32) -> Int32 {
        switch afpCode {
        case 0:
            return 0  // No error

        case -5000:  // Access denied
            return EACCES

        case -5001:  // Authentication failed
            return EACCES

        case -5002:  // Bad UAM
            return EINVAL

        case -5003:  // Bad version number
            return EINVAL

        case -5004:  // Bitmap error
            return EINVAL

        case -5005:  // Cannot rename
            return EPERM

        case -5006:  // Directory not empty
            return ENOTEMPTY

        case -5007:  // Disk full
            return ENOSPC

        case -5008, -5009:  // EOF
            return 0  // EOF is not really an error

        case -5010:  // File busy
            return EBUSY

        case -5012:  // Item not found
            return ENOENT

        case -5013:  // Lock error
            return EDEADLK

        case -5014:  // Miscellaneous error
            return EIO

        case -5015:  // No more locks
            return ENOLCK

        case -5016:  // No server
            return ENOENT

        case -5017:  // Object exists
            return EEXIST

        case -5018:  // Object not found
            return ENOENT

        case -5019:  // Parameter error
            return EINVAL

        case -5020:  // Range not locked
            return ENOLCK

        case -5021:  // Range overlap
            return EDEADLK

        case -5022:  // Session closed
            return ENOTCONN

        case -5023:  // User not authenticated
            return EACCES

        case -5024:  // Call not supported
            return ENOTSUP

        case -5025:  // Object type error
            return EINVAL

        case -5026:  // Too many files open
            return EMFILE

        case -5027:  // Server going down
            return ESHUTDOWN

        case -5028:  // Cannot delete
            return EPERM

        case -5030:  // Volume locked
            return EROFS

        case -5031:  // Object locked
            return EPERM

        case -5035:  // Different volume
            return EXDEV

        case -5063:  // Extended attribute not found
            #if os(macOS)
            return 93  // ENOATTR on macOS
            #else
            return ENODATA
            #endif

        default:
            return EIO  // Generic I/O error for unknown codes
        }
    }

    /// Check if an error code indicates authentication is required
    public static func isAuthenticationRequired(_ code: Int32) -> Bool {
        switch code {
        case -5001, -5023:  // Auth failed, User not authenticated
            return true
        default:
            return false
        }
    }

    /// Check if an error code indicates the operation can be retried
    public static func isRetryable(_ code: Int32) -> Bool {
        switch code {
        case -5010,  // File busy
             -5014,  // Miscellaneous error
             -5047,  // Network slowed
             -5048:  // Server busy
            return true
        default:
            return false
        }
    }

    /// Check if an error code indicates the session is no longer valid
    public static func isSessionError(_ code: Int32) -> Bool {
        switch code {
        case -5016,  // No server
             -5022,  // Session closed
             -5027:  // Server going down
            return true
        default:
            return false
        }
    }
}

// MARK: - AFP Result Codes Enum

/// Common AFP result codes as an enum for pattern matching
public enum AFPResultCode: Int32 {
    case noErr = 0
    case accessDenied = -5000
    case authContinue = -5001
    case badUAM = -5002
    case badVersion = -5003
    case bitmapErr = -5004
    case cantRename = -5005
    case dirNotEmpty = -5006
    case diskFull = -5007
    case eofErr = -5008
    case fileBusy = -5010
    case flatVol = -5011
    case itemNotFound = -5012
    case lockErr = -5013
    case miscErr = -5014
    case noMoreLocks = -5015
    case noServer = -5016
    case objectExists = -5017
    case objectNotFound = -5018
    case paramErr = -5019
    case rangeNotLocked = -5020
    case rangeOverlap = -5021
    case sessClosed = -5022
    case userNotAuth = -5023
    case callNotSupported = -5024
    case objectTypeErr = -5025
    case tooManyFilesOpen = -5026
    case serverGoingDown = -5027
    case cantDelete = -5028
    case iconTypeErr = -5029
    case volLocked = -5030
    case objectLocked = -5031
    case containsSharedErr = -5032
    case idNotFound = -5033
    case idExists = -5034
    case diffVol = -5035
    case catalogChanged = -5036
    case sameObject = -5037
    case badIDErr = -5038
    case pwdSame = -5039
    case pwdTooShort = -5040
    case pwdExpired = -5041
    case insideShared = -5042
    case insideTrash = -5043
    case pwdNeeded = -5044
    case pwdNiceness = -5045
    case cantMountMoreVols = -5060
    case alreadyMounted = -5061
    case sameNode = -5062
    case noXAttr = -5063
}
