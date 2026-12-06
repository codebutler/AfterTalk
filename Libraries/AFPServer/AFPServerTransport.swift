// AFPServerTransport.swift
// AFPServer
//
// Protocol definitions for AFP server transports (ASP/EtherTalk and DSI/TCP)

import Foundation
import AppleTalkCore
import AFPProtocol

/// Canonical AFP result code unified with AFPProtocol's AFPResultCode
public typealias AFPServerResultCode = AFPResultCode

/// Authentication configuration for AFP server sessions
public struct AFPServerAuthConfig: Sendable {
    /// Whether "No User Authent" (guest) login is permitted
    public let allowGuest: Bool

    /// Optional username -> password map for "Cleartxt Passwrd" UAM
    public let users: [String: String]

    public init(allowGuest: Bool = true, users: [String: String] = [:]) {
        self.allowGuest = allowGuest
        self.users = users
    }

    /// Supported UAM strings to advertise in FPGetSrvrInfo
    public var advertisedUAMs: [String] {
        var uams: [String] = []
        if allowGuest {
            uams.append("No User Authent")
        }
        if !users.isEmpty {
            uams.append("Cleartxt Passwrd")
        }
        return uams
    }

    /// Verify Cleartxt Passwrd credentials using constant-time byte comparison
    public func verify(username: String, password: String) -> Bool {
        guard let expected = users[username] else { return false }
        let lhs = Array(password.utf8)
        let rhs = Array(expected.utf8)
        let maxLen = max(lhs.count, rhs.count)
        var diff: UInt8 = lhs.count == rhs.count ? 0 : 1
        for i in 0..<maxLen {
            let a: UInt8 = i < lhs.count ? lhs[i] : 0
            let b: UInt8 = i < rhs.count ? rhs[i] : 0
            diff |= a ^ b
        }
        return diff == 0
    }
}

/// An incoming AFP command from a client
public struct AFPIncomingCommand: Sendable {
    public let commandCode: UInt8
    public let payload: Data
    public let writeData: Data?  // For FPWrite commands, data sent with WriteContinue

    public init(commandCode: UInt8, payload: Data, writeData: Data? = nil) {
        self.commandCode = commandCode
        self.payload = payload
        self.writeData = writeData
    }
}

/// AFP server response to send back to client
public struct AFPServerResponse: Sendable {
    public let errorCode: Int32
    public let payload: Data

    public init(errorCode: Int32, payload: Data = Data()) {
        self.errorCode = errorCode
        self.payload = payload
    }

    /// Success response with payload
    public static func success(_ payload: Data = Data()) -> AFPServerResponse {
        AFPServerResponse(errorCode: 0, payload: payload)
    }

    /// Error response
    public static func error(_ code: Int32) -> AFPServerResponse {
        AFPServerResponse(errorCode: code, payload: Data())
    }
}

/// Protocol for a single client session from the transport's perspective
public protocol AFPServerSession: Sendable {
    /// Unique session ID assigned by the transport
    var sessionID: UInt8 { get }

    /// Description of the client (address, etc.)
    var clientDescription: String { get }

    /// Receive the next AFP command from the client
    /// Blocks until a command is received or the session is closed
    func receiveCommand() async throws -> AFPIncomingCommand

    /// Send an AFP response back to the client
    func sendResponse(_ response: AFPServerResponse) async throws

    /// For FPWrite: Request more data from client via WriteContinue
    /// Returns the data chunk sent by the client
    func requestWriteData(bufferSize: Int) async throws -> Data

    /// Send an attention/notification to the client (e.g., shutdown warning)
    func sendAttention(_ flags: UInt16) async throws

    /// Close this session
    func close() async
}

/// Protocol for AFP server transports (ASP/EtherTalk or DSI/TCP)
public protocol AFPServerTransport: Sendable {
    /// The server's name for display/NBP registration
    var serverName: String { get }

    /// Start listening for client connections
    func startListening() async throws

    /// Stop listening and close all active sessions
    func stopListening() async

    /// AsyncStream that yields new client sessions as they connect
    var incomingSessions: AsyncStream<any AFPServerSession> { get }

    /// Handle GetStatus request (doesn't require a session)
    /// Returns server info payload for the client
    func handleGetStatus() async throws -> Data
}
