// AFPToSMBErrorMapper.swift
// SMBServer
//
// Maps AFP error codes to SMB NTStatus codes for AFP-to-SMB proxying

import AFPProtocol

/// Maps AFP errors to SMB NTStatus codes
public enum AFPToSMBErrorMapper {
    /// Map an AFP error to the corresponding SMB NTStatus code
    /// - Parameter error: The AFP error to map
    /// - Returns: The equivalent NTStatus code
    public static func map(_ error: AFPError) -> NTStatus {
        switch error {
        case .afpError(let code, _):
            guard let resultCode = AFPResultCode(rawValue: code) else {
                return .unsuccessful
            }
            switch resultCode {
            case .noError:
                return .success
            case .accessDenied, .userNotAuth, .authContinue:
                return .accessDenied
            case .objectNotFound, .itemNotFound, .idNotFound:
                return .objectNameNotFound
            case .dirNotFound:
                return .objectPathNotFound
            case .objectExists, .idExists:
                return .objectNameCollision
            case .dirNotEmpty:
                return .directoryNotEmpty
            case .diskFull:
                return .diskFull
            case .eofErr:
                return .endOfFile
            case .fileBusy, .denyConflict:
                return .sharingViolation
            case .lockErr, .rangeOverlap:
                return .fileLockConflict
            case .noMoreLocks:
                return .lockNotGranted
            case .rangeNotLocked:
                return .rangeNotLocked
            case .volLocked, .objectLocked:
                return .mediaWriteProtected
            case .objectTypeErr:
                return .objectTypeMismatch
            case .paramErr, .bitmapErr, .badIDErr:
                return .invalidParameter
            case .callNotSupported, .badUAM, .badVersNum:
                return .notSupported
            case .cantMove, .cantRename, .diffVolErr, .sameObjectErr:
                return .cannotDelete
            case .tooManyFilesOpen:
                return .quotaExceeded
            case .sessClsd, .serverGoingDown, .noServer:
                return .connectionDisconnected
            default:
                return .unsuccessful
            }
        case .notConnected, .connectionFailed:
            return .connectionDisconnected
        case .readOnlyMode:
            return .mediaWriteProtected
        case .authenticationFailed:
            return .logonFailure
        case .unsupportedVersion, .unsupportedUAM:
            return .notSupported
        case .protocolError:
            return .invalidNetworkResponse
        }
    }
}
