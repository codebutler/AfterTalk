// AFPErrorMapper.swift
// AfterTalk
//
// Pure error mapping functions for AFP protocol
// Maps AFP error codes to descriptions and POSIX errno values

#if os(WASI)
import FoundationEssentials
import WASILibc  // errno constants
#else
import Foundation
#endif

/// AFP error mapping utilities — delegates to canonical AFPResultCode in AFPErrors.swift
public enum AFPErrorMapper {

    /// Describe an AFP error code
    /// - Parameter code: AFP result code
    /// - Returns: Human-readable description
    public static func describe(code: Int32) -> String {
        if let known = AFPResultCode(rawValue: code) {
            return known.description
        }
        if code > 0 {
            return "AFP error: \(code)"
        }
        return "Unknown AFP error: \(code)"
    }

    /// Map AFP error code to POSIX errno (per Inside AppleTalk Ch. 13 & AFP 2.1/3.x specs)
    /// - Parameter afpCode: AFP result code
    /// - Returns: Corresponding POSIX errno value
    public static func toPOSIXErrno(_ afpCode: Int32) -> Int32 {
        return AFPResultCode.toPOSIXErrno(afpCode)
    }

    /// Check if an error code indicates authentication is required
    public static func isAuthenticationRequired(_ code: Int32) -> Bool {
        switch AFPResultCode(rawValue: code) {
        case .authContinue, .userNotAuth:
            return true
        default:
            return false
        }
    }

    /// Check if an error code indicates the operation can be retried
    public static func isRetryable(_ code: Int32) -> Bool {
        switch AFPResultCode(rawValue: code) {
        case .fileBusy, .denyConflict, .miscErr:
            return true
        default:
            return false
        }
    }

    /// Check if an error code indicates the session is no longer valid
    public static func isSessionError(_ code: Int32) -> Bool {
        switch AFPResultCode(rawValue: code) {
        case .noServer, .sessClsd, .serverGoingDown:
            return true
        default:
            return false
        }
    }
}

// Note: AFPResultCode enum is defined in AFPErrors.swift
