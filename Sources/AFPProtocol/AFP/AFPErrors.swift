// AFPErrors.swift
// AfterTalkFS
//
// AFP protocol error codes and error handling

import AppleTalkCore
#if os(WASI)
public import FoundationEssentials
import WASILibc  // errno constants
#else
public import Foundation
#endif

/// AFP protocol errors
public enum AFPError: Error, LocalizedError {
    // Connection/protocol errors
    case notConnected
    case connectionFailed(underlying: any Error)
    case protocolError(String)
    case unsupportedVersion(String)
    case unsupportedUAM(String)
    case authenticationFailed(String)
    case readOnlyMode
    /// The server accepts passwords only unencrypted, and the caller has not allowed that.
    case cleartextPasswordRequired
    /// The name can't be sent to this server: AFP 2.x has only MacRoman characters.
    case nameNotSupported(String)

    // AFP result codes (from server)
    case afpError(code: Int32, payload: Data = Data())

    /// Create an AFPError from an AFP result code
    public init(code: Int32, payload: Data = Data()) {
        self = .afpError(code: code, payload: payload)
    }

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Not connected to AFP server"
        case .connectionFailed(let error):
            #if os(WASI) // FoundationEssentials has no localizedDescription
            return "Connection failed: \(error)"
            #else
            return "Connection failed: \(error.localizedDescription)"
            #endif
        case .protocolError(let message):
            return "Protocol error: \(message)"
        case .unsupportedVersion(let version):
            return "Unsupported AFP version: \(version)"
        case .unsupportedUAM(let uam):
            return "Unsupported authentication method: \(uam)"
        case .authenticationFailed(let message):
            return "Authentication failed: \(message)"
        case .cleartextPasswordRequired:
            return "This server accepts passwords only unencrypted, so anyone on the network could read yours. It was not sent."
        case .nameNotSupported(let name):
            return "This server can't store the name \"\(name)\". Rename the item and try again."
        case .readOnlyMode:
            return "Operation not permitted in read-only mode"
        case .afpError(let code, _):
            return "AFP error \(code): \(AFPResultCode(rawValue: code)?.description ?? "Unknown")"
        }
    }

    /// The AFP result code, if applicable
    public var resultCode: Int32? {
        if case .afpError(let code, _) = self {
            return code
        }
        return nil
    }

    /// The payload data from the error response, if any
    public var responsePayload: Data? {
        if case .afpError(_, let payload) = self {
            return payload
        }
        return nil
    }

    /// Check if this is an authContinue response (used for multi-stage auth)
    public var isAuthContinue: Bool {
        guard case .afpError(let code, _) = self else { return false }
        return code == AFPResultCode.authContinue.rawValue
    }

    /// Check if this is a "not found" type error
    public var isNotFound: Bool {
        guard case .afpError(let code, _) = self else { return false }
        return code == AFPResultCode.objectNotFound.rawValue ||
               code == AFPResultCode.itemNotFound.rawValue
    }

    /// Check if this is an access denied error
    public var isAccessDenied: Bool {
        guard case .afpError(let code, _) = self else { return false }
        return code == AFPResultCode.accessDenied.rawValue
    }

    /// Check if this is a "file exists" error
    public var isFileExists: Bool {
        guard case .afpError(let code, _) = self else { return false }
        return code == AFPResultCode.objectExists.rawValue
    }
}

/// AFP result codes, for the client and the server (*Inside AppleTalk, 2nd Ed.* Ch. 13, Appendix C;
/// *AFP 2.1*; names and numbers above -5040 from Apple's `MacErrors.h`).
public enum AFPResultCode: Int32, Sendable, CustomStringConvertible {
    // Success
    case noError = 0

    // General errors (-5000 to -5099)
    case accessDenied = -5000
    case authContinue = -5001
    case badUAM = -5002
    case badVersNum = -5003
    case bitmapErr = -5004
    case cantMove = -5005
    case denyConflict = -5006
    case dirNotEmpty = -5007
    case diskFull = -5008
    case eofErr = -5009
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
    case sessClsd = -5022
    case userNotAuth = -5023
    case callNotSupported = -5024
    case objectTypeErr = -5025
    case tooManyFilesOpen = -5026
    case serverGoingDown = -5027
    case cantRename = -5028
    case dirNotFound = -5029
    case iconTypeErr = -5030
    case volLocked = -5031
    case objectLocked = -5032
    case containsSharedErr = -5033
    case idNotFound = -5034
    case idExists = -5035
    case diffVolErr = -5036
    case catalogChanged = -5037
    case sameObjectErr = -5038
    case badIDErr = -5039
    case pwdSameErr = -5040
    case pwdTooShortErr = -5041
    case pwdExpiredErr = -5042
    case insideSharedErr = -5043
    case insideTrashErr = -5044
    case pwdNeedsChangeErr = -5045
    case pwdPolicyErr = -5046
    /// `afpAlreadyLoggedInErr` in Apple's `MacErrors.h`, `AFPERR_USRLOGIN` in Netatalk's `afp.h`: the
    /// password was right, but the server allows one login at a time.
    case alreadyLoggedInErr = -5047
    /// `afpCallNotAllowed` in `MacErrors.h`: the server refuses the call for now.
    case callNotAllowed = -5048

    // Codes of the AppleShare client itself (`MacErrors.h`), never sent by a server.
    /// `afpCantMountMoreSrvre`.
    case cantMountMoreServers = -5061
    /// `afpAlreadyMounted`.
    case alreadyMounted = -5062
    /// `afpSameNodeErr`.
    case sameNodeErr = -5063

    /// The code of a failed call, or `nil` when `rawValue` is no error that a server may send.
    public init?(serverError rawValue: Int32) {
        self.init(rawValue: rawValue)
        switch self {
        case .noError, .cantMountMoreServers, .alreadyMounted, .sameNodeErr: return nil
        default: break
        }
    }

    public var description: String {
        switch self {
        case .noError: return "No error"
        case .accessDenied: return "Access denied"
        case .authContinue: return "Authentication continuation required"
        case .badUAM: return "Invalid user authentication method"
        case .badVersNum: return "Unsupported AFP version"
        case .bitmapErr: return "Invalid bitmap"
        case .cantMove: return "Cannot move"
        case .denyConflict: return "Sharing mode conflict"
        case .dirNotEmpty: return "Directory not empty"
        case .diskFull: return "Disk full"
        case .eofErr: return "End of file"
        case .fileBusy: return "File busy"
        case .flatVol: return "Volume is flat (non-hierarchical)"
        case .itemNotFound: return "Item not found"
        case .lockErr: return "Lock error"
        case .miscErr: return "Miscellaneous error"
        case .noMoreLocks: return "No more locks available"
        case .noServer: return "No server"
        case .objectExists: return "Object already exists"
        case .objectNotFound: return "Object not found"
        case .paramErr: return "Parameter error"
        case .rangeNotLocked: return "Range not locked"
        case .rangeOverlap: return "Range overlap"
        case .sessClsd: return "Session closed"
        case .userNotAuth: return "User not authenticated"
        case .callNotSupported: return "Call not supported"
        case .objectTypeErr: return "Object type error"
        case .tooManyFilesOpen: return "Too many files open"
        case .serverGoingDown: return "Server going down"
        case .cantRename: return "Cannot rename"
        case .dirNotFound: return "Directory not found"
        case .iconTypeErr: return "Icon type error"
        case .volLocked: return "Volume locked"
        case .objectLocked: return "Object locked"
        case .containsSharedErr: return "Contains shared folder"
        case .idNotFound: return "ID not found"
        case .idExists: return "ID already exists"
        case .diffVolErr: return "Different volume"
        case .catalogChanged: return "Catalog changed"
        case .sameObjectErr: return "Same object"
        case .badIDErr: return "Invalid ID"
        case .pwdSameErr: return "Password same as old"
        case .pwdTooShortErr: return "Password too short"
        case .pwdExpiredErr: return "Password expired"
        case .insideSharedErr: return "Inside shared folder"
        case .insideTrashErr: return "Inside trash"
        case .pwdNeedsChangeErr: return "Password needs change"
        case .pwdPolicyErr: return "Password policy violation"
        case .alreadyMounted: return "Volume already mounted"
        case .alreadyLoggedInErr: return "Already logged in from another computer"
        case .callNotAllowed: return "Not allowed at the moment"
        case .cantMountMoreServers: return "Too many server connections"
        case .sameNodeErr: return "The server runs on this computer"
        }
    }
}

// MARK: - Error Conversion

extension AFPError {
    /// Convert to posix errno for FSKit
    public var posixError: Int32 {
        switch self {
        case .readOnlyMode:
            return EROFS
        case .notConnected:
            return ENOTCONN
        case .authenticationFailed, .cleartextPasswordRequired:
            return EACCES
        case .nameNotSupported:
            return EILSEQ
        case .unsupportedVersion, .unsupportedUAM:
            return ENOTSUP
        case .protocolError:
            return EIO
        case .connectionFailed:
            return ECONNRESET
        case .afpError(let code, _):
            return AFPResultCode.toPOSIXErrno(code)
        }
    }
}

extension AFPResultCode {
    /// Canonical AFP result code -> POSIX errno mapping (per Inside AppleTalk Ch. 13 & AFP 2.1/3.x specs)
    public static func toPOSIXErrno(_ code: Int32) -> Int32 {
        switch AFPResultCode(rawValue: code) {
        case .noError: return 0
        case .accessDenied, .authContinue, .alreadyLoggedInErr: return EACCES
        case .badUAM, .badVersNum, .bitmapErr, .paramErr, .badIDErr: return EINVAL
        case .objectNotFound, .itemNotFound, .dirNotFound, .idNotFound, .noServer: return ENOENT
        case .objectExists, .idExists, .alreadyMounted: return EEXIST
        case .dirNotEmpty: return ENOTEMPTY
        case .diskFull: return ENOSPC
        case .eofErr: return 0  // EOF is not an error
        case .fileBusy: return EBUSY
        case .lockErr, .rangeOverlap: return EDEADLK
        case .noMoreLocks, .rangeNotLocked: return ENOLCK
        case .volLocked, .objectLocked: return EROFS
        case .denyConflict: return EAGAIN
        case .cantMove, .cantRename, .diffVolErr: return EXDEV
        case .tooManyFilesOpen: return EMFILE
        case .sessClsd: return ENOTCONN
        case .userNotAuth, .callNotAllowed: return EPERM
        case .callNotSupported: return ENOTSUP
        #if os(WASI)
        case .objectTypeErr: return EIO
        case .serverGoingDown: return ECONNABORTED  // WASI has no ESHUTDOWN
        #else
        case .objectTypeErr: return PlatformFactory.objectTypeErrno
        case .serverGoingDown: return ESHUTDOWN
        #endif
        default: return EIO
        }
    }
}
