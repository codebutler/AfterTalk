// DSIError.swift
// AfterTalk
//
// Error types for DSI protocol

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// DSI protocol errors
public enum DSIError: Error, LocalizedError, Equatable {
    case notConnected
    case alreadyConnected
    case connectionCancelled
    case connectionClosed
    case sessionClosed
    case invalidHeader
    case unknownCommand(UInt8)
    case incompleteRead
    case timeout

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Not connected to server"
        case .alreadyConnected:
            return "Already connected"
        case .connectionCancelled:
            return "Connection was cancelled"
        case .connectionClosed:
            return "Connection closed by server"
        case .sessionClosed:
            return "DSI session closed by server"
        case .invalidHeader:
            return "Invalid DSI header"
        case .unknownCommand(let cmd):
            return "Unknown DSI command: \(cmd)"
        case .incompleteRead:
            return "Incomplete data read from server"
        case .timeout:
            return "Request timed out"
        }
    }
}
