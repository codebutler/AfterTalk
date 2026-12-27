// DSICommand.swift
// AfterTalk
//
// DSI command codes for the Data Stream Interface protocol

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// DSI command codes
public enum DSICommand: UInt8, Sendable, CustomStringConvertible {
    case closeSession = 1
    case command = 2
    case getStatus = 3
    case openSession = 4
    case tickle = 5
    case write = 6
    case attention = 8

    public var description: String {
        switch self {
        case .closeSession: return "CloseSession"
        case .command: return "Command"
        case .getStatus: return "GetStatus"
        case .openSession: return "OpenSession"
        case .tickle: return "Tickle"
        case .write: return "Write"
        case .attention: return "Attention"
        }
    }
}
