// AFPConnectionLoss.swift
// AFPProtocol
//
// Tells a lost server connection from an ordinary file error.

// Only the Linux and macOS mounts use this, and it needs NSError.
#if !os(WASI)
import Foundation

/// Transport/session loss error classifier shared by the Linux (`AFPFuse`) and macOS (`AfterTalkFS`) mounts.
///
/// Distinguishes transport-level failures (TCP/DSI closure, ASP/ATP timeout,
/// POSIX socket errors, and AFP session-termination codes) from normal AFP
/// filesystem result codes (*Inside AppleTalk, 2nd Ed.* Ch. 13, Table 13-1 /
/// Appendix B, pp. 13-96–13-102) such as `kFPEOFErr (-5009)`, `kFPObjectNotFound (-5018)`,
/// or `kFPAccessDenied (-5000)`, which must be mapped directly to Linux `errno`
/// without tearing down a healthy session.
public enum AFPConnectionLoss {
    /// Returns `true` when `error` represents a transport, socket, DSI, or ASP session loss
    /// that should trigger automatic reconnection rather than a normal AFP filesystem error.
    public static func isLoss(_ error: any Error) -> Bool {
        // 1. DSI-over-TCP framing/session errors (Apple Filing Protocol Reference, DSI Ch. 1).
        if let dsiError = error as? DSIError {
            switch dsiError {
            case .connectionClosed, .sessionClosed, .notConnected,
                 .connectionCancelled, .incompleteRead, .timeout:
                return true
            case .alreadyConnected, .invalidHeader, .unknownCommand:
                return false
            }
        }

        // 2. AppleTalk ATP transaction timeout after exhausting retries (Inside AppleTalk Ch. 9 & 11).
        //    A failed AARP binding means the same: the Mac's hardware address is not known any more.
        if error is ATPResponseTimeout || error is AppleTalkBindingError {
            return true
        }

        // 3. AFP-level errors: check explicitly BEFORE any string fallback so normal AFP
        //    result codes (especially `kFPEOFErr = -5009`, "End of file") are never mistaken
        //    for socket/transport EOF.
        if let afpError = error as? AFPError {
            switch afpError {
            case .notConnected, .connectionFailed:
                return true
            case .afpError(let code, _):
                // Only AFP result codes signifying session/server loss (Inside AppleTalk Ch. 13):
                // kFPSessClsd (-5022), kFPServerGoingDown (-5027), kFPNoServer (-5016).
                switch AFPResultCode(rawValue: code) {
                case .sessClsd, .serverGoingDown, .noServer:
                    return true
                default:
                    return false
                }
            case .protocolError(let message):
                // ASPClient throws AFPError.protocolError("ASP session not open") /
                // "ASP client not configured" when an ASP session closes underneath a request.
                let lower = message.lowercased()
                return lower.contains("asp session not open")
                    || lower.contains("asp client not configured")
                    || lower.contains("session closed")
                    || lower.contains("connection closed")
                    || lower.contains("not connected")
                    || lower.contains("broken pipe")
                    || lower.contains("connection reset")
            case .authenticationFailed, .cleartextPasswordRequired, .unsupportedVersion, .unsupportedUAM, .readOnlyMode, .nameNotSupported:
                return false
            }
        }

        // 4. POSIX / BSD socket disconnect errors (errno(3)).
        if let posixError = error as? POSIXError {
            return isLossCode(posixError.code)
        }

        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain,
           let posixCode = POSIXErrorCode(rawValue: Int32(nsError.code)) {
            return isLossCode(posixCode)
        }

        // 5. Fallback for SwiftNIO ChannelError / NIOConnectionError and lower-level I/O wrappers
        //    that don't conform to DSIError/AFPError/POSIXError directly.
        let desc = String(describing: error).lowercased()
        return desc.contains("channelerror")
            || desc.contains("ioonclosedchannel")
            || desc.contains("nioconnectionerror")
            || desc.contains("broken pipe")
            || desc.contains("connection reset")
            || desc.contains("connection closed")
            || desc.contains("session closed")
            || desc.contains("not connected")
            || desc.contains("timed out")
            || desc.contains("timeout")
            || desc.contains("end of file")
            || desc.contains("unexpected eof")
    }

    /// Classifies POSIX `errno(3)` codes that indicate a broken or unreachable transport socket.
    private static func isLossCode(_ code: POSIXErrorCode) -> Bool {
        switch code {
        case .ECONNRESET, .ECONNABORTED, .ENOTCONN, .EPIPE,
             .ENETDOWN, .ENETRESET, .ETIMEDOUT, .ESHUTDOWN,
             .ECONNREFUSED, .EHOSTUNREACH, .ENETUNREACH:
            return true
        default:
            return false
        }
    }
}
#endif
