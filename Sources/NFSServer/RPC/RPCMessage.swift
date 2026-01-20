// RPCMessage.swift
// NFSServer
//
// ONC RPC message types (RFC 5531)

import Foundation

// MARK: - RPC Constants

/// RPC message type
public enum RPCMessageType: UInt32 {
    case call = 0
    case reply = 1
}

/// RPC reply status
public enum RPCReplyStatus: UInt32 {
    case accepted = 0
    case denied = 1
}

/// RPC accept status (when reply is accepted)
public enum RPCAcceptStatus: UInt32 {
    case success = 0
    case programUnavailable = 1
    case programMismatch = 2
    case procedureUnavailable = 3
    case garbageArgs = 4
    case systemError = 5
}

/// RPC reject status (when reply is denied)
public enum RPCRejectStatus: UInt32 {
    case rpcMismatch = 0
    case authError = 1
}

/// RPC authentication flavor
public enum RPCAuthFlavor: UInt32, Sendable {
    case none = 0       // AUTH_NONE
    case sys = 1        // AUTH_SYS (formerly AUTH_UNIX)
    case short = 2      // AUTH_SHORT
    case des = 3        // AUTH_DES
}

/// RPC authentication error
public enum RPCAuthError: UInt32 {
    case ok = 0
    case badCredential = 1
    case rejectedCredential = 2
    case badVerifier = 3
    case rejectedVerifier = 4
    case tooWeak = 5
    case invalidResponse = 6
    case failed = 7
}

// MARK: - RPC Well-Known Programs

public enum RPCProgram: UInt32 {
    case portmap = 100000
    case nfs = 100003
    case mount = 100005
}

// MARK: - RPC Authentication

/// RPC credentials/verifier
public struct RPCAuth: Sendable {
    public let flavor: RPCAuthFlavor
    public let body: Data

    public init(flavor: RPCAuthFlavor = .none, body: Data = Data()) {
        self.flavor = flavor
        self.body = body
    }

    public static let none = RPCAuth(flavor: .none, body: Data())
}

/// AUTH_SYS (AUTH_UNIX) credentials
public struct AuthSysCredentials: Sendable {
    public let stamp: UInt32
    public let machineName: String
    public let uid: UInt32
    public let gid: UInt32
    public let gids: [UInt32]

    public init(stamp: UInt32 = 0, machineName: String = "", uid: UInt32 = 0, gid: UInt32 = 0, gids: [UInt32] = []) {
        self.stamp = stamp
        self.machineName = machineName
        self.uid = uid
        self.gid = gid
        self.gids = gids
    }

    public init(reader: inout XDRReader) throws {
        self.stamp = try reader.readUInt32()
        self.machineName = try reader.readString()
        self.uid = try reader.readUInt32()
        self.gid = try reader.readUInt32()
        let gidCount = try reader.readUInt32()
        var gids: [UInt32] = []
        for _ in 0..<min(gidCount, 16) {  // RFC limits to 16 gids
            gids.append(try reader.readUInt32())
        }
        self.gids = gids
    }
}

// MARK: - RPC Call Message

/// RPC call message header
public struct RPCCallMessage: Sendable {
    public let xid: UInt32
    public let rpcVersion: UInt32  // Always 2
    public let program: UInt32
    public let programVersion: UInt32
    public let procedure: UInt32
    public let credentials: RPCAuth
    public let verifier: RPCAuth
    public let body: Data  // Procedure-specific arguments

    public init(reader: inout XDRReader) throws {
        self.xid = try reader.readUInt32()
        let msgType = try reader.readUInt32()
        guard msgType == RPCMessageType.call.rawValue else {
            throw RPCError.invalidMessageType
        }
        self.rpcVersion = try reader.readUInt32()
        guard rpcVersion == 2 else {
            throw RPCError.unsupportedRPCVersion
        }
        self.program = try reader.readUInt32()
        self.programVersion = try reader.readUInt32()
        self.procedure = try reader.readUInt32()

        // Read credentials
        let credFlavor = try reader.readUInt32()
        let credBody = try reader.readOpaque()
        self.credentials = RPCAuth(
            flavor: RPCAuthFlavor(rawValue: credFlavor) ?? .none,
            body: credBody
        )

        // Read verifier
        let verifFlavor = try reader.readUInt32()
        let verifBody = try reader.readOpaque()
        self.verifier = RPCAuth(
            flavor: RPCAuthFlavor(rawValue: verifFlavor) ?? .none,
            body: verifBody
        )

        // Rest is procedure arguments
        self.body = reader.readRemaining()
    }

    /// Parse AUTH_SYS credentials if present
    public func authSysCredentials() -> AuthSysCredentials? {
        guard credentials.flavor == .sys, !credentials.body.isEmpty else {
            return nil
        }
        var reader = XDRReader(data: credentials.body)
        return try? AuthSysCredentials(reader: &reader)
    }
}

// MARK: - RPC Reply Builders

/// Build an RPC reply message
public struct RPCReplyBuilder {
    /// Build a successful reply
    public static func success(xid: UInt32, body: Data) -> Data {
        var writer = XDRWriter()
        writer.writeUInt32(xid)
        writer.writeUInt32(RPCMessageType.reply.rawValue)
        writer.writeUInt32(RPCReplyStatus.accepted.rawValue)
        // Verifier (AUTH_NONE)
        writer.writeUInt32(RPCAuthFlavor.none.rawValue)
        writer.writeOpaque(Data())
        writer.writeUInt32(RPCAcceptStatus.success.rawValue)
        writer.writeBytes(body)
        return writer.bytes
    }

    /// Build a "program unavailable" reply
    public static func programUnavailable(xid: UInt32) -> Data {
        var writer = XDRWriter()
        writer.writeUInt32(xid)
        writer.writeUInt32(RPCMessageType.reply.rawValue)
        writer.writeUInt32(RPCReplyStatus.accepted.rawValue)
        writer.writeUInt32(RPCAuthFlavor.none.rawValue)
        writer.writeOpaque(Data())
        writer.writeUInt32(RPCAcceptStatus.programUnavailable.rawValue)
        return writer.bytes
    }

    /// Build a "procedure unavailable" reply
    public static func procedureUnavailable(xid: UInt32) -> Data {
        var writer = XDRWriter()
        writer.writeUInt32(xid)
        writer.writeUInt32(RPCMessageType.reply.rawValue)
        writer.writeUInt32(RPCReplyStatus.accepted.rawValue)
        writer.writeUInt32(RPCAuthFlavor.none.rawValue)
        writer.writeOpaque(Data())
        writer.writeUInt32(RPCAcceptStatus.procedureUnavailable.rawValue)
        return writer.bytes
    }

    /// Build a "garbage arguments" reply
    public static func garbageArgs(xid: UInt32) -> Data {
        var writer = XDRWriter()
        writer.writeUInt32(xid)
        writer.writeUInt32(RPCMessageType.reply.rawValue)
        writer.writeUInt32(RPCReplyStatus.accepted.rawValue)
        writer.writeUInt32(RPCAuthFlavor.none.rawValue)
        writer.writeOpaque(Data())
        writer.writeUInt32(RPCAcceptStatus.garbageArgs.rawValue)
        return writer.bytes
    }

    /// Build a "system error" reply
    public static func systemError(xid: UInt32) -> Data {
        var writer = XDRWriter()
        writer.writeUInt32(xid)
        writer.writeUInt32(RPCMessageType.reply.rawValue)
        writer.writeUInt32(RPCReplyStatus.accepted.rawValue)
        writer.writeUInt32(RPCAuthFlavor.none.rawValue)
        writer.writeOpaque(Data())
        writer.writeUInt32(RPCAcceptStatus.systemError.rawValue)
        return writer.bytes
    }

    /// Build an authentication error reply
    public static func authError(xid: UInt32, error: RPCAuthError = .failed) -> Data {
        var writer = XDRWriter()
        writer.writeUInt32(xid)
        writer.writeUInt32(RPCMessageType.reply.rawValue)
        writer.writeUInt32(RPCReplyStatus.denied.rawValue)
        writer.writeUInt32(RPCRejectStatus.authError.rawValue)
        writer.writeUInt32(error.rawValue)
        return writer.bytes
    }

    /// Build an RPC version mismatch reply
    public static func rpcMismatch(xid: UInt32, low: UInt32 = 2, high: UInt32 = 2) -> Data {
        var writer = XDRWriter()
        writer.writeUInt32(xid)
        writer.writeUInt32(RPCMessageType.reply.rawValue)
        writer.writeUInt32(RPCReplyStatus.denied.rawValue)
        writer.writeUInt32(RPCRejectStatus.rpcMismatch.rawValue)
        writer.writeUInt32(low)
        writer.writeUInt32(high)
        return writer.bytes
    }

    /// Build a program version mismatch reply
    public static func programMismatch(xid: UInt32, low: UInt32, high: UInt32) -> Data {
        var writer = XDRWriter()
        writer.writeUInt32(xid)
        writer.writeUInt32(RPCMessageType.reply.rawValue)
        writer.writeUInt32(RPCReplyStatus.accepted.rawValue)
        writer.writeUInt32(RPCAuthFlavor.none.rawValue)
        writer.writeOpaque(Data())
        writer.writeUInt32(RPCAcceptStatus.programMismatch.rawValue)
        writer.writeUInt32(low)
        writer.writeUInt32(high)
        return writer.bytes
    }
}

// MARK: - RPC Errors

public enum RPCError: Error {
    case invalidMessageType
    case unsupportedRPCVersion
    case parseError(String)
}
