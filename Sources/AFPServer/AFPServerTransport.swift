// AFPServerTransport.swift
// AFPServer
//
// Protocol definitions for AFP server transports (ASP/EtherTalk and DSI/TCP)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import AppleTalkCore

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

/// Verified transport origin of an inbound AFP session, enabling password-free
/// per-peer share ACLs and peer attribution in Activity monitors.
public enum AFPSessionOrigin: Sendable, Equatable {
    case localLAN
    case p2pTrusted(peerID: String, displayName: String)
    case p2pPublicGuest(peerID: String, displayName: String)

    public var peerID: String? {
        switch self {
        case .localLAN: return nil
        case .p2pTrusted(let id, _), .p2pPublicGuest(let id, _): return id
        }
    }

    public var peerDisplayName: String? {
        switch self {
        case .localLAN: return nil
        case .p2pTrusted(_, let name), .p2pPublicGuest(_, let name): return name
        }
    }

    /// `true` when this session originates from a cryptographically verified P2P peer
    /// (authenticated via Ed25519 identity + DTLS transport).
    ///
    /// Verified P2P peers are always permitted password-free Guest (`"No User Authent"`)
    /// login in `FPGetSrvrInfo` / `FPLogin` even when local LAN `allowGuest == false`,
    /// so locking down LAN / TCP port 548 with a username/password never locks out
    /// P2P peers or forces double authentication.
    public var isVerifiedP2PPeer: Bool {
        switch self {
        case .localLAN: return false
        case .p2pTrusted, .p2pPublicGuest: return true
        }
    }
}

/// Protocol for a single client session from the transport's perspective
public protocol AFPServerSession: Sendable {
    /// Unique session ID assigned by the transport
    var sessionID: UInt8 { get }

    /// Description of the client (address, etc.)
    var clientDescription: String { get }

    /// Verified transport origin (local LAN vs P2P Trusted Peer vs P2P Public Guest).
    var sessionOrigin: AFPSessionOrigin { get }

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

    /// Close this session from the server end (ASP: CloseSess to the
    /// workstation). Called after the session's last reply went out.
    func close() async

    /// The server is stopping: hand no further command to `receiveCommand`
    /// (an idle one throws); answer each command still queued, and every one
    /// that arrives until `close`, with `reply`. The command in progress
    /// still gets its own reply.
    func beginDrain(reply: Int32) async

    /// The workstation's session socket, when the transport has one.
    var workstationAddress: AppleTalkAddress? { get }

    /// Stable per-client endpoint key used for server-wide login throttling (`AFPLoginThrottle`).
    /// For AppleTalk/ASP sessions this identifies `(network, node)`; for TCP/DSI sessions this
    /// identifies the client's IP address (without ephemeral source port) so distinct TCP clients
    /// never collide in a shared bucket.
    var clientThrottleKey: String { get }

    /// Why the session ended (meaningful once `receiveCommand` has thrown).
    func closeReason() async -> AFPServerSessionEndReason

    /// Whether this session's underlying transport permits AFP 3.0+ (`AFPX03` / `AFP3.1` / `AFP3.2`).
    /// Per Apple's AFP 3.x specification, AFP 3.x runs exclusively over TCP/DSI (`true`) and is
    /// disallowed over Classic AppleTalk/ASP (`false`).
    var supportsAFP3: Bool { get }

    /// Underlying wire transport class (`.localTalk`, `.etherTalk`, or `.tcp`), used by
    /// ``AFPTransportUAMPolicy`` to enforce per-transport UAM rules (`Netatalk #3280`).
    var transportKind: AFPTransportKind { get }

    /// The AFP login state changed: a transport may drop sessions that never log in.
    func noteLogin(_ loggedIn: Bool) async

    /// Maximum single-reply payload size (in bytes) supported by this session's transport
    /// (`kATPMaxTransactionPayload` = 4,624 bytes for ASP/ATP; `131_072` bytes for DSI/TCP).
    var maxReplyQuantum: Int { get }

    /// Notify the underlying transport that this session entered or exited AFP 3.2 `FPZzzzz` (`0x7A`)
    /// sleep mode so idle maintenance timeouts do not drop sleeping clients before `duration` elapses.
    func setSleepMode(duration: Duration?) async
}

extension AFPServerSession {
    public func noteLogin(_ loggedIn: Bool) async {}

    public func beginDrain(reply: Int32) async {}
    public var workstationAddress: AppleTalkAddress? { nil }
    public var clientThrottleKey: String {
        if let address = workstationAddress {
            return "at:\(address.network).\(address.node)"
        }
        return "client:\(clientDescription)"
    }
    public var sessionOrigin: AFPSessionOrigin { .localLAN }
    public func closeReason() async -> AFPServerSessionEndReason { .clientClosed }
    public var supportsAFP3: Bool { true }
    public var transportKind: AFPTransportKind {
        (supportsAFP3 && workstationAddress == nil) ? .tcp : .etherTalk
    }
    public var maxReplyQuantum: Int { kATPMaxTransactionPayload }
    public func setSleepMode(duration: Duration?) async {}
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

/// Common AFP result codes used by server responses
public enum AFPServerResultCode: Int32, Sendable {
    case noError = 0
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
    case sessClosed = -5022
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
    case diskQuotaExceeded = -5047
}
