// TCPConnectFailure.swift
// AFPProtocol
//
// Why a TCP connection to a server could not be made, in words.

import Foundation
#if !os(WASI)
import NIOCore
import NIOPosix
#endif

/// Puts SwiftNIO's errors for a failed TCP connection into words. Their own description only says
/// "The operation could not be completed".
public enum TCPConnectFailure {
    /// Why no connection could be made, such as "Connection refused", or `nil` for any other error.
    public static func reason(of error: any Error) -> String? {
        #if os(WASI)
        return nil
        #else
        if let failure = error as? NIOConnectionError {
            // One error for each address of the host. Without any, its name has no address.
            guard let last = failure.connectionErrors.last else { return "The address of this server could not be found" }
            return reason(of: last.error) ?? last.error.localizedDescription
        }
        if let failure = error as? IOError {
            return unsafe String(cString: strerror(failure.errnoCode))
        }
        if case .connectTimeout = error as? ChannelError {
            return "The server did not answer"
        }
        return nil
        #endif
    }
}
