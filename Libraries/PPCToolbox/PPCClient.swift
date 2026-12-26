// PPCClient.swift
// PPCToolbox
//
// High-level async Program Linking / PPC Toolbox client over AppleTalk ADSP
// (`ADSPConnection` + NBP `"PPCToolBox"` discovery) and Mac OS 9 `eppc://`
// (TCP port 3031 over SwiftNIO on non-WASI platforms).
//
// Authoritative references:
// - *Inside Macintosh: Interapplication Communication* (1993), Chapter 11
//   ("Program-to-Program Communications Toolbox"): `IPCListPorts`, `PPCStart`,
//   `PPCWrite`, `PPCRead`, `PPCEnd`.
// - *Inside AppleTalk, Second Edition* (1990), Chapter 7 (NBP) & Chapter 12 (ADSP).
// - Apple `AEServer` (`'PPCT'` TCP port 3031 COBS-ZPE + PBKDF2-DES + HMAC-SHA1).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
import NIOCore
import NIOPosix
#endif
import AppleTalkCore
import Logging

private let ppcClientLogger = Logger(label: "com.codebutler.aftertalk.ppc.client")

// MARK: - Discovery & Auth Models

/// A Classic Mac OS host advertising Program Linking (`<MachineName>:PPCToolBox@<Zone>`)
/// discovered via NBP (*Inside Macintosh: IAC*, Ch. 11; *Inside AppleTalk*, Ch. 7).
public struct PPCHost: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { "\(name)@\(zone)|\(address.network).\(address.node).\(address.socket)" }
    /// Classic Mac computer name (NBP object).
    public let name: String
    /// AppleTalk zone name (`"*"` on routerless networks).
    public let zone: String
    /// DDP internet socket address (`network.node.socket`) of the host's `PPCToolBox` ADSP listener.
    public let address: AppleTalkAddress

    public init(name: String, zone: String = "*", address: AppleTalkAddress) {
        self.name = name
        self.zone = zone.isEmpty ? "*" : zone
        self.address = address
    }

    /// Initialize from a discovered NBP tuple.
    public init(tuple: NBPTuple, resolvedZone: String? = nil) {
        let z = (resolvedZone?.isEmpty == false && (tuple.zone.isEmpty || tuple.zone == "*"))
            ? resolvedZone!
            : (tuple.zone.isEmpty ? "*" : tuple.zone)
        self.init(
            name: tuple.object,
            zone: z,
            address: AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket)
        )
    }

    /// Dotted `net.node.socket` representation.
    public var addressString: String {
        "\(address.network).\(address.node).\(address.socket)"
    }
}

/// Authentication credentials for `PPCStart` (*Inside Macintosh: IAC*, Ch. 11 pp. 11-29–11-33).
public enum PPCAuth: Equatable, Sendable {
    /// Guest access (allowed only when the target port has `authRequired == false`).
    case guest
    /// Users & Groups registered user name and password (DES challenge-response).
    case registeredUser(username: String, password: String)

    /// Wire username placed into `'SREQ'` `userName` (`""` for Guest).
    public var wireUserName: String {
        switch self {
        case .guest: return ""
        case .registeredUser(let username, _): return username
        }
    }

    /// Password for challenge-response authentication, or `nil` for Guest.
    public var password: String? {
        switch self {
        case .guest: return nil
        case .registeredUser(_, let password): return password
        }
    }
}

/// Well-known remote control actions supported by built-in Classic Mac OS suites
/// (Required Suite `'aevt'`, Finder Suite `'fndr'`, Core Suite `'core'`).
public enum PPCRemoteAction: String, CaseIterable, Sendable {
    /// Finder Restart (`'fndr'` / `'rest'`).
    case restart = "restart"
    /// Finder Shut Down (`'fndr'` / `'shut'`).
    case shutDown = "shutdown"
    /// Finder Sleep (`'fndr'` / `'slep'`).
    case sleep = "sleep"
    /// Finder Empty Trash (`'fndr'` / `'empt'`).
    case emptyTrash = "empty-trash"
    /// Required Suite Open Application (`'aevt'` / `'oapp'`).
    case openApplication = "open"
    /// Required Suite Quit Application (`'aevt'` / `'quit'`).
    case quit = "quit"

    /// Build the corresponding ``AppleEvent`` for this remote action.
    public func makeAppleEvent(returnID: UInt16 = 1) -> AppleEvent {
        switch self {
        case .restart: return .restart(returnID: returnID)
        case .shutDown: return .shutDown(returnID: returnID)
        case .sleep: return .sleep(returnID: returnID)
        case .emptyTrash: return .emptyTrash(returnID: returnID)
        case .openApplication: return .openApplication(returnID: returnID)
        case .quit: return .quitApplication(returnID: returnID)
        }
    }

    /// True if this action targets Classic Mac OS Finder (`'MACS'`).
    public var targetsFinder: Bool {
        switch self {
        case .restart, .shutDown, .sleep, .emptyTrash: return true
        case .openApplication, .quit: return false
        }
    }
}

// MARK: - ADSP Message Framing Helpers

/// Read one complete EOM-delimited message from an ``ADSPConnection`` (*Inside AppleTalk*,
/// Ch. 12 p. 12-9 "ADSP messages"). Returns `nil` on clean EOF.
internal func readADSPMessage(from connection: ADSPConnection) async throws -> Data? {
    var message = Data()
    while true {
        guard let chunk = try await connection.receive() else {
            return message.isEmpty ? nil : message
        }
        message.append(chunk.data)
        if chunk.eom {
            return message
        }
    }
}

// MARK: - Active PPC Session over ADSP

/// An open, authenticated Program Linking session over an ``ADSPConnection``
/// (*Inside Macintosh: IAC*, Ch. 11: `PPCWrite`, `PPCRead`, `PPCEnd`).
///
/// Provides low-level typed block transfer (`writeBlock`/`readBlock`), high-level
/// Apple Event request/reply (`sendAppleEvent`), dynamic `GetAETE` scripting dictionary
/// inspection (`fetchDictionary`), and built-in Required/Core/Finder convenience methods.
public actor PPCSession {
    /// Session reference number assigned by the remote host in `'SAPT'`.
    public nonisolated let sessionRefNum: UInt32
    /// Remote target port record connected to.
    public nonisolated let remotePort: PPCPortRec
    /// Underlying reliable ADSP connection.
    private let connection: ADSPConnection
    private var nextReturnID: UInt16 = 1
    private var isEnded = false

    internal init(
        connection: ADSPConnection,
        sessionRefNum: UInt32,
        remotePort: PPCPortRec
    ) {
        self.connection = connection
        self.sessionRefNum = sessionRefNum
        self.remotePort = remotePort
    }

    /// Write a single typed ``PPCMessageBlock`` (`PPCWrite`, *Inside Macintosh: IAC* Ch. 11 p. 11-36).
    public func writeBlock(_ block: PPCMessageBlock) async throws {
        guard !isEnded else { throw PPCError.sessionClosed }
        try await connection.send(block.encode(), eom: true)
    }

    /// Read the next typed ``PPCMessageBlock`` (`PPCRead`, *Inside Macintosh: IAC* Ch. 11 p. 11-38).
    /// Handles a graceful `'PEND'` control frame by closing the session and throwing ``PPCError/sessionClosed``.
    public func readBlock() async throws -> PPCMessageBlock {
        guard !isEnded else { throw PPCError.sessionClosed }
        guard let frame = try await readADSPMessage(from: connection) else {
            isEnded = true
            throw PPCError.sessionClosed
        }
        if frame.count >= 4, let op = AEFourCC(data: Data(frame.prefix(4))), op == PPCConstants.opcodeSessionEnd {
            isEnded = true
            await connection.close()
            throw PPCError.sessionClosed
        }
        return try PPCMessageBlock.decode(frame)
    }

    /// Send an ``AppleEvent`` as a `PPCWrite` block (`blockCreator = 'aevt'`, `blockType = 'aevt'`),
    /// optionally awaiting and decoding the remote `'aevt'`/`'ansr'` reply event.
    ///
    /// If the reply contains a non-zero `'errn'` error parameter and `throwOnReplyError` is `true`,
    /// throws ``PPCError/appleEventError(code:message:)``.
    public func sendAppleEvent(
        _ event: AppleEvent,
        expectReply: Bool = true,
        throwOnReplyError: Bool = false
    ) async throws -> AppleEvent? {
        let returnID = event.returnID == 0 ? allocateReturnID() : event.returnID
        let outgoing = AppleEvent(
            eventClass: event.eventClass,
            eventID: event.eventID,
            returnID: returnID,
            transactionID: event.transactionID,
            attributes: event.attributes,
            parameters: event.parameters
        )
        let encodedEvent = try AEDescCodec.encodeFlattened(.appleEvent(outgoing))
        let block = PPCMessageBlock(
            blockCreator: PPCConstants.appleEventBlockCreator,
            blockType: PPCConstants.appleEventBlockType,
            userData: UInt32(returnID),
            more: false,
            data: encodedEvent
        )
        try await writeBlock(block)

        guard expectReply else { return nil }

        // Reassemble multi-block replies when `block.more == true` (*Inside Macintosh: IAC* Ch. 11).
        var assembled = Data()
        while true {
            let replyBlock = try await readBlock()
            assembled.append(replyBlock.data)
            if !replyBlock.more {
                break
            }
        }
        let replyEvent = try AEDescCodec.decodeAppleEvent(assembled)
        if throwOnReplyError, let errn = replyEvent.errorNumber, errn != 0 {
            throw PPCError.appleEventError(code: errn, message: replyEvent.errorString)
        }
        return replyEvent
    }

    /// Query the connected application's live scripting dictionary via `GetAETE` (`'ascr'` / `'gdte'`,
    /// *Inside Macintosh: IAC*, Ch. 8; `ASRegistry.h`).
    public func fetchDictionary(languageCode: Int16 = 0) async throws -> [AETEDictionary] {
        let request = AppleEvent.getAETE(languageCode: languageCode, returnID: allocateReturnID())
        guard let reply = try await sendAppleEvent(request, expectReply: true, throwOnReplyError: true) else {
            return []
        }
        return try AETEDecoder.decodeFromReply(reply)
    }

    // MARK: - Built-in Suite Convenience Actions

    /// Send Required Suite Open Application (`'aevt'` / `'oapp'`).
    public func openApplication() async throws -> AppleEvent? {
        try await sendAppleEvent(.openApplication(returnID: allocateReturnID()), expectReply: true, throwOnReplyError: true)
    }

    /// Send Required Suite Open Documents (`'aevt'` / `'odoc'`).
    public func openDocuments(_ items: [AEDesc]) async throws -> AppleEvent? {
        try await sendAppleEvent(.openDocuments(items, returnID: allocateReturnID()), expectReply: true, throwOnReplyError: true)
    }

    /// Send Required Suite Quit Application (`'aevt'` / `'quit'`).
    public func quit(saving: AEFourCC? = nil) async throws -> AppleEvent? {
        try await sendAppleEvent(.quitApplication(saving: saving, returnID: allocateReturnID()), expectReply: true, throwOnReplyError: true)
    }

    /// Send Finder Suite Restart (`'fndr'` / `'rest'`).
    public func restart() async throws -> AppleEvent? {
        try await sendAppleEvent(.restart(returnID: allocateReturnID()), expectReply: true, throwOnReplyError: true)
    }

    /// Send Finder Suite Shut Down (`'fndr'` / `'shut'`).
    public func shutDown() async throws -> AppleEvent? {
        try await sendAppleEvent(.shutDown(returnID: allocateReturnID()), expectReply: true, throwOnReplyError: true)
    }

    /// Send Finder Suite Sleep (`'fndr'` / `'slep'`).
    public func sleep() async throws -> AppleEvent? {
        try await sendAppleEvent(.sleep(returnID: allocateReturnID()), expectReply: true, throwOnReplyError: true)
    }

    /// Send Finder Suite Empty Trash (`'fndr'` / `'empt'`).
    public func emptyTrash() async throws -> AppleEvent? {
        try await sendAppleEvent(.emptyTrash(returnID: allocateReturnID()), expectReply: true, throwOnReplyError: true)
    }

    /// Send Core Suite Get Data (`'core'` / `'getd'`) for an object specifier.
    public func getData(of object: AEObjectSpecifier, requestedType: AEFourCC? = nil) async throws -> AEDesc? {
        let reply = try await sendAppleEvent(
            .getData(of: object, requestedType: requestedType, returnID: allocateReturnID()),
            expectReply: true,
            throwOnReplyError: true
        )
        return reply?.directObject
    }

    /// Gracefully terminate the PPC session (`PPCEnd`, *Inside Macintosh: IAC*, Ch. 11 p. 11-41).
    public func end() async {
        guard !isEnded else { return }
        isEnded = true
        let endMsg = PPCControlMessage.sessionEnd(sessionRefNum: sessionRefNum).encode()
        try? await connection.send(endMsg, eom: true)
        try? await connection.flush()
        await connection.close()
    }

    private func allocateReturnID() -> UInt16 {
        let id = nextReturnID
        nextReturnID = nextReturnID == UInt16.max ? 1 : nextReturnID &+ 1
        return id
    }
}

// MARK: - PPCClient (ADSP + NBP)

/// High-level Program Linking / PPC Toolbox client built on AfterTalk's native NBP and ADSP layers
/// (*Inside Macintosh: IAC*, Ch. 11; *Inside AppleTalk*, Ch. 7 & Ch. 12).
public enum PPCClient {
    /// Discover Classic Mac hosts advertising Program Linking (`=:PPCToolBox@<zone>`) on an ``AppleTalkNode``.
    public static func discoverHosts(
        using node: AppleTalkNode,
        namePattern: String = "=",
        zone: String = "*",
        timeout: Duration = .seconds(3),
        interval: Duration = .milliseconds(500)
    ) async throws -> [PPCHost] {
        let tuples = try await node.lookup(
            object: namePattern,
            type: PPCConstants.nbpType,
            zone: zone,
            timeout: timeout,
            interval: interval
        )
        var seen = Set<String>()
        var hosts: [PPCHost] = []
        for tuple in tuples {
            let host = PPCHost(tuple: tuple, resolvedZone: zone == "*" ? nil : zone)
            if seen.insert(host.id).inserted {
                hosts.append(host)
            }
        }
        return hosts.sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    /// Discover Classic Mac hosts advertising Program Linking over a raw ``AppleTalkDatagramIO``
    /// (supporting multi-zone lookups when a router is present via ``AppleTalkZoneDiscovery``).
    public static func discoverHosts(
        io: any AppleTalkDatagramIO,
        localAddress: AppleTalkAddress,
        replySocket: UInt8 = 0x29,
        router: AppleTalkRouterInfo? = nil,
        zones: [String] = [],
        zone: String? = nil,
        timeout: Duration = .seconds(3)
    ) async throws -> [PPCHost] {
        let entities = try await AppleTalkZoneDiscovery.nbpLookupAcrossZones(
            io: io,
            localAddress: localAddress,
            replySocket: replySocket,
            router: router,
            zones: zones,
            object: "=",
            type: PPCConstants.nbpType,
            targetZone: zone,
            timeout: timeout
        )
        return entities
            .map { PPCHost(name: $0.object, zone: $0.zone, address: $0.address) }
            .sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    /// List running linkable applications on a remote `PPCToolBox` host (`IPCListPorts` / `'LPRT'`,
    /// *Inside Macintosh: IAC*, Ch. 11 pp. 11-26–11-28).
    public static func listPorts(
        on destination: AppleTalkAddress,
        using node: AppleTalkNode,
        matchPort: PPCPortRec = .matchAll,
        startIndex: UInt16 = 0,
        requestCount: UInt16 = 64,
        configuration: ADSPConfiguration = .standard
    ) async throws -> [PortInfoRec] {
        let conn = try await ADSPConnection.connect(
            to: destination,
            using: node,
            configuration: configuration
        )
        defer {
            Task { await conn.close() }
        }
        return try await listPorts(
            over: conn,
            matchPort: matchPort,
            startIndex: startIndex,
            requestCount: requestCount
        )
    }

    /// List running linkable applications on a remote `PPCToolBox` host over an arbitrary
    /// ``AppleTalkDatagramIO`` (such as `LocalAppleTalkService`, `LToUDPService`, `TashTalkService`,
    /// `AURPTunnelService`, or `XPCDDPDatagramIO`).
    public static func listPorts(
        on destination: AppleTalkAddress,
        over io: any AppleTalkDatagramIO,
        localSocket: UInt8 = 0x9A,
        matchPort: PPCPortRec = .matchAll,
        startIndex: UInt16 = 0,
        requestCount: UInt16 = 64,
        configuration: ADSPConfiguration = .standard
    ) async throws -> [PortInfoRec] {
        let conn = try await ADSPConnection.connect(
            to: destination,
            over: io,
            localSocket: localSocket,
            configuration: configuration,
            closeIOOnTeardown: false
        )
        defer {
            Task { await conn.close() }
        }
        return try await listPorts(
            over: conn,
            matchPort: matchPort,
            startIndex: startIndex,
            requestCount: requestCount
        )
    }

    /// List linkable ports over an already-open ``ADSPConnection``.
    public static func listPorts(
        over connection: ADSPConnection,
        matchPort: PPCPortRec = .matchAll,
        startIndex: UInt16 = 0,
        requestCount: UInt16 = 64
    ) async throws -> [PortInfoRec] {
        let req = PPCControlMessage.listPorts(
            startIndex: startIndex,
            requestCount: requestCount,
            matchPort: matchPort,
            userName: ""
        )
        try await connection.send(req.encode(), eom: true)
        guard let response = try await readADSPMessage(from: connection) else {
            throw PPCError.sessionClosed
        }
        return try PPCControlMessage.decodePortInfoList(response)
    }

    /// Open an authenticated PPC session (`PPCStart`) to `targetPort` on `destination`
    /// (*Inside Macintosh: IAC*, Ch. 11 pp. 11-29–11-35).
    ///
    /// Performs the `'SREQ'` -> optional `'ACNT'`/`'ARSP'` DES challenge-response -> `'SAPT'`
    /// handshake over a fresh ``ADSPConnection``.
    public static func connect(
        to destination: AppleTalkAddress,
        port targetPort: PPCPortRec,
        auth: PPCAuth = .guest,
        sourcePort: PPCPortRec = PPCPortRec(name: "AfterTalk", kind: .creatorAndType(creator: "AFTK", type: "ep01")),
        sourceLocation: LocationNameRec = LocationNameRec(object: "AfterTalk"),
        using node: AppleTalkNode,
        configuration: ADSPConfiguration = .standard
    ) async throws -> PPCSession {
        let conn = try await ADSPConnection.connect(
            to: destination,
            using: node,
            configuration: configuration
        )
        do {
            return try await startSession(
                over: conn,
                targetPort: targetPort,
                auth: auth,
                sourcePort: sourcePort,
                sourceLocation: sourceLocation
            )
        } catch {
            await conn.close(abort: true)
            throw error
        }
    }

    /// Open an authenticated PPC session (`PPCStart`) over an arbitrary ``AppleTalkDatagramIO``.
    public static func connect(
        to destination: AppleTalkAddress,
        port targetPort: PPCPortRec,
        auth: PPCAuth = .guest,
        sourcePort: PPCPortRec = PPCPortRec(name: "AfterTalk", kind: .creatorAndType(creator: "AFTK", type: "ep01")),
        sourceLocation: LocationNameRec = LocationNameRec(object: "AfterTalk"),
        over io: any AppleTalkDatagramIO,
        localSocket: UInt8 = 0x9B,
        configuration: ADSPConfiguration = .standard
    ) async throws -> PPCSession {
        let conn = try await ADSPConnection.connect(
            to: destination,
            over: io,
            localSocket: localSocket,
            configuration: configuration,
            closeIOOnTeardown: false
        )
        do {
            return try await startSession(
                over: conn,
                targetPort: targetPort,
                auth: auth,
                sourcePort: sourcePort,
                sourceLocation: sourceLocation
            )
        } catch {
            await conn.close(abort: true)
            throw error
        }
    }

    /// Perform the `'SREQ'` / `'ACNT'` / `'ARSP'` / `'SAPT'` session start handshake over an
    /// already-open ``ADSPConnection``.
    public static func startSession(
        over connection: ADSPConnection,
        targetPort: PPCPortRec,
        auth: PPCAuth = .guest,
        sourcePort: PPCPortRec = PPCPortRec(name: "AfterTalk", kind: .creatorAndType(creator: "AFTK", type: "ep01")),
        sourceLocation: LocationNameRec = LocationNameRec(object: "AfterTalk")
    ) async throws -> PPCSession {
        let startReq = PPCControlMessage.sessionStart(
            userData: 0,
            sourcePort: sourcePort,
            destinationPort: targetPort,
            sourceLocation: sourceLocation,
            userName: auth.wireUserName
        )
        try await connection.send(startReq.encode(), eom: true)

        guard let firstReplyData = try await readADSPMessage(from: connection) else {
            throw PPCError.sessionClosed
        }
        let firstReply = try PPCControlMessage.decode(firstReplyData)

        switch firstReply {
        case .sessionAccept(let refNum):
            ppcClientLogger.debug("PPC session accepted directly (guest), refNum=\(refNum)")
            return PPCSession(connection: connection, sessionRefNum: refNum, remotePort: targetPort)

        case .authContinue(let challenge):
            guard let password = auth.password else {
                throw PPCError.authenticationRequired
            }
            let encrypted = try PPCCrypto.classicDESResponse(challenge: challenge, password: password)
            let authResp = PPCControlMessage.authResponse(encryptedChallenge: encrypted)
            try await connection.send(authResp.encode(), eom: true)

            guard let finalReplyData = try await readADSPMessage(from: connection) else {
                throw PPCError.sessionClosed
            }
            let finalReply = try PPCControlMessage.decode(finalReplyData)
            switch finalReply {
            case .sessionAccept(let refNum):
                ppcClientLogger.debug("PPC session accepted after DES auth, refNum=\(refNum)")
                return PPCSession(connection: connection, sessionRefNum: refNum, remotePort: targetPort)
            case .sessionReject(let code):
                throw PPCError.sessionRejected(code: code)
            case .userReject(let code):
                throw PPCError.authenticationRejected(code: code)
            default:
                throw PPCError.protocolError("Unexpected reply after 'ARSP': \(finalReply)")
            }

        case .sessionReject(let code):
            throw PPCError.sessionRejected(code: code)

        case .userReject(let code):
            throw PPCError.authenticationRejected(code: code)

        default:
            throw PPCError.protocolError("Unexpected reply after 'SREQ': \(firstReply)")
        }
    }
}

// MARK: - Mac OS 9 EPPC Client (TCP Port 3031, Non-WASI)

#if !os(WASI)

/// Concurrency-safe actor queue bridging SwiftNIO `ChannelInboundHandler` byte deliveries
/// to `EPPCClient` async reads without non-Sendable iterator isolation issues.
private actor EPPCInboundQueue {
    private var chunks: [Data] = []
    private var isFinished = false
    private var terminalError: Error?
    private var waiter: CheckedContinuation<Data?, Error>?

    func push(_ data: Data) {
        guard !isFinished else { return }
        if let w = waiter {
            waiter = nil
            w.resume(returning: data)
        } else {
            chunks.append(data)
        }
    }

    func finish(throwing error: Error? = nil) {
        guard !isFinished else { return }
        isFinished = true
        terminalError = error
        if let w = waiter {
            waiter = nil
            if let error {
                w.resume(throwing: error)
            } else {
                w.resume(returning: nil)
            }
        }
    }

    func next() async throws -> Data? {
        if !chunks.isEmpty {
            return chunks.removeFirst()
        }
        if isFinished {
            if let error = terminalError { throw error }
            return nil
        }
        return try await withCheckedThrowingContinuation { cont in
            if !chunks.isEmpty {
                cont.resume(returning: chunks.removeFirst())
            } else if isFinished {
                if let error = terminalError {
                    cont.resume(throwing: error)
                } else {
                    cont.resume(returning: nil)
                }
            } else {
                waiter = cont
            }
        }
    }
}

/// Simple NIO channel handler forwarding inbound bytes into an ``EPPCInboundQueue``.
private final class EPPCByteCollectorHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let queue: EPPCInboundQueue

    init(queue: EPPCInboundQueue) {
        self.queue = queue
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        if let bytes = buffer.readBytes(length: buffer.readableBytes), !bytes.isEmpty {
            let chunk = Data(bytes)
            let queue = self.queue
            Task { await queue.push(chunk) }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        let queue = self.queue
        Task { await queue.finish() }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        let queue = self.queue
        Task { await queue.finish(throwing: error) }
        context.close(promise: nil)
    }
}

/// Mac OS 9 `eppc://` (TCP port 3031) client implementing the verified `'PPCT'` v0 protocol
/// (12-byte handshake, COBS-ZPE `0x00`-delimited framing, `'LPRT'` port listing, `'SREQ'` +
/// PBKDF2-HMAC-SHA1/DES `'ACNT'`/`'ARSP'` authentication, chained 20-byte HMAC-SHA1 trailers,
/// and `'dle2'` flattened Apple Event exchange).
public actor EPPCClient {
    private let group: MultiThreadedEventLoopGroup
    private let channel: any Channel
    private let inboundQueue: EPPCInboundQueue
    private var readBuffer = Data()
    private var sessionKey: Data?
    private var sendChainMAC = Data(repeating: 0, count: 20)
    private var recvChainMAC = Data(repeating: 0, count: 20)
    private var isClosed = false

    private init(
        group: MultiThreadedEventLoopGroup,
        channel: any Channel,
        queue: EPPCInboundQueue
    ) {
        self.group = group
        self.channel = channel
        self.inboundQueue = queue
    }

    /// Connect to a Mac OS 9 `eppc://` host on TCP port 3031 (default) and negotiate `'PPCT'` v0.
    public static func connect(
        host: String,
        port: UInt16 = PPCConstants.defaultEPPCPort
    ) async throws -> EPPCClient {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let queue = EPPCInboundQueue()

        do {
            let bootstrap = ClientBootstrap(group: group)
                .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .channelInitializer { channel in
                    channel.pipeline.addHandler(EPPCByteCollectorHandler(queue: queue))
                }
            let channel = try await bootstrap.connect(host: host, port: Int(port)).get()
            let client = EPPCClient(group: group, channel: channel, queue: queue)
            try await client.performHandshake()
            return client
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }

    /// List linkable applications on the remote `eppc://` host (`'LPRT'`).
    public func listPorts(
        matchPort: PPCPortRec = .matchAll,
        startIndex: UInt16 = 0,
        requestCount: UInt16 = 64
    ) async throws -> [PortInfoRec] {
        let req = PPCControlMessage.listPorts(
            startIndex: startIndex,
            requestCount: requestCount,
            matchPort: matchPort,
            userName: ""
        )
        try await sendCOBSFrame(req.encode(), authenticated: false)
        let reply = try await receiveCOBSFrame(authenticated: false)
        return try PPCControlMessage.decodePortInfoList(reply)
    }

    /// Start an authenticated `eppc://` v0 session to `targetPort` using PBKDF2-HMAC-SHA1 + DES.
    public func startSession(
        targetPort: PPCPortRec,
        auth: PPCAuth,
        sourcePort: PPCPortRec = PPCPortRec(name: "AfterTalk", kind: .creatorAndType(creator: "AFTK", type: "ep01")),
        sourceLocation: LocationNameRec = LocationNameRec(object: "AfterTalk")
    ) async throws {
        let req = PPCControlMessage.sessionStart(
            userData: 0,
            sourcePort: sourcePort,
            destinationPort: targetPort,
            sourceLocation: sourceLocation,
            userName: auth.wireUserName
        )
        try await sendCOBSFrame(req.encode(), authenticated: false)
        let firstData = try await receiveCOBSFrame(authenticated: false)
        let firstMsg = try PPCControlMessage.decode(firstData)

        switch firstMsg {
        case .sessionAccept:
            return
        case .authContinue(let challenge):
            guard let password = auth.password else {
                throw PPCError.authenticationRequired
            }
            let (encrypted, derivedKey) = try PPCCrypto.eppcV0Auth(challenge: challenge, password: password)
            let resp = PPCControlMessage.authResponse(encryptedChallenge: encrypted)
            try await sendCOBSFrame(resp.encode(), authenticated: false)

            let finalData = try await receiveCOBSFrame(authenticated: false)
            let finalMsg = try PPCControlMessage.decode(finalData)
            switch finalMsg {
            case .sessionAccept:
                // Activate chained 20-byte HMAC-SHA1 integrity trailers for post-'SAPT' traffic.
                self.sessionKey = derivedKey
                self.sendChainMAC = Data(repeating: 0, count: 20)
                self.recvChainMAC = Data(repeating: 0, count: 20)
            case .sessionReject(let code):
                throw PPCError.sessionRejected(code: code)
            case .userReject(let code):
                throw PPCError.authenticationRejected(code: code)
            default:
                throw PPCError.protocolError("Unexpected EPPC reply after 'ARSP': \(finalMsg)")
            }
        case .sessionReject(let code):
            throw PPCError.sessionRejected(code: code)
        case .userReject(let code):
            throw PPCError.authenticationRejected(code: code)
        default:
            throw PPCError.protocolError("Unexpected EPPC reply after 'SREQ': \(firstMsg)")
        }
    }

    /// Send an ``AppleEvent`` over an established `eppc://` v0 session and decode the reply.
    public func sendAppleEvent(_ event: AppleEvent, expectReply: Bool = true) async throws -> AppleEvent? {
        let payload = try AEDescCodec.encodeFlattened(.appleEvent(event))
        try await sendCOBSFrame(payload, authenticated: sessionKey != nil)
        guard expectReply else { return nil }
        let replyBytes = try await receiveCOBSFrame(authenticated: sessionKey != nil)
        return try AEDescCodec.decodeAppleEvent(replyBytes)
    }

    /// Close the TCP connection and event loop group.
    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        try? await channel.close().get()
        try? await group.shutdownGracefully()
    }

    // MARK: - Internal Wire Framing

    private func performHandshake() async throws {
        let offer = EPPCHandshake.clientOffer(
            minVersion: PPCConstants.eppcVersion0,
            maxVersion: PPCConstants.eppcVersion0
        ).encode()
        try await writeRaw(offer)
        let replyBytes = try await readExact(EPPCHandshake.wireSize)
        let reply = try EPPCHandshake.decode(replyBytes)
        guard reply.secondValue != EPPCHandshake.versionError else {
            throw PPCError.protocolError("Remote EPPC server rejected protocol version 0")
        }
    }

    private func sendCOBSFrame(_ payload: Data, authenticated: Bool) async throws {
        var wireBody = payload
        if authenticated, let key = sessionKey {
            let mac = PPCCrypto.eppcV0ChainedMAC(sessionKey: key, message: payload, previousDigest: sendChainMAC)
            sendChainMAC = mac
            wireBody.append(mac)
        }
        try await writeRaw(COBSZPE.encodeFrame(wireBody))
    }

    private func receiveCOBSFrame(authenticated: Bool) async throws -> Data {
        let rawEncoded = try await readUntilZeroDelimiter()
        let decoded = try COBSZPE.decode(rawEncoded)
        if authenticated, let key = sessionKey {
            guard decoded.count >= 20 else {
                throw PPCError.integrityCheckFailed
            }
            let bodyCount = decoded.count - 20
            let body = Data(decoded.prefix(bodyCount))
            let receivedMAC = Data(decoded.suffix(20))
            let expectedMAC = PPCCrypto.eppcV0ChainedMAC(sessionKey: key, message: body, previousDigest: recvChainMAC)
            guard PPCCrypto.constantTimeEqual(receivedMAC, expectedMAC) else {
                throw PPCError.integrityCheckFailed
            }
            recvChainMAC = receivedMAC
            return body
        }
        return decoded
    }

    private func writeRaw(_ data: Data) async throws {
        var buf = channel.allocator.buffer(capacity: data.count)
        buf.writeBytes(data)
        try await channel.writeAndFlush(buf).get()
    }

    private func nextInboundChunk() async throws -> Data? {
        try await inboundQueue.next()
    }

    private func readExact(_ count: Int) async throws -> Data {
        while readBuffer.count < count {
            guard let chunk = try await nextInboundChunk() else {
                throw PPCError.sessionClosed
            }
            readBuffer.append(chunk)
        }
        let result = Data(readBuffer.prefix(count))
        readBuffer.removeFirst(count)
        return result
    }

    private func readUntilZeroDelimiter() async throws -> Data {
        while true {
            if let zeroIdx = readBuffer.firstIndex(of: 0x00) {
                let frame = Data(readBuffer[..<zeroIdx])
                readBuffer.removeSubrange(readBuffer.startIndex...zeroIdx)
                return frame
            }
            guard let chunk = try await nextInboundChunk() else {
                throw PPCError.sessionClosed
            }
            readBuffer.append(chunk)
        }
    }
}
#endif
