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
            switch code {
            case AFPResultCode.accessDenied.rawValue:
                return .accessDenied
            case AFPResultCode.objectNotFound.rawValue,
                 AFPResultCode.paramErr.rawValue:
                return .objectNameNotFound
            case AFPResultCode.objectExists.rawValue:
                return .objectNameCollision
            case AFPResultCode.volLocked.rawValue:
                return .accessDenied
            case AFPResultCode.dirNotEmpty.rawValue:
                return .directoryNotEmpty
            default:
                return .accessDenied
            }
        case .notConnected:
            return .accessDenied
        case .readOnlyMode:
            return .accessDenied
        default:
            return .accessDenied
        }
    }
}
