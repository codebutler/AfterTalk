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
// - System 7.6.1 / Mac OS 8.1 `System` -> `lpch` ID `31` & `scod -16463` (`0x7090`).
// - Mac OS 9.2.2 `System` -> `nlib` ID `-20987` (`PPCToolbox` PEF):
//   `FUN_10006b54`/`6c20` symmetric `'PPCT'` handshake, `FUN_10008288` two-message
//   `'LPRT'`/`'LRSP'`, `FUN_10009044`/`9304` 12-byte `PPCWrite`/`PPCRead`,
//   `FUN_100073fc`/`28c8` direct `PPCEnd` close, `FUN_100029fc`/`2df0` mandatory
//   20-byte COBS-ZPE trailer, `FUN_1000c41c @ 0x1000c4a0` 16-byte-inner HMAC-SHA1.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
import NIOCore
import NIOPosix
#endif
public import AppleTalkCore
import Logging
import Utilities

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
    /// Finder Sleep (`'fndr'` / `'snoz'`, verified from System 7.6.1 Finder `'aete'`).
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

/// Runs one protocol phase bounded by `timeout`.
///
/// `PPCStart` and `IPCListPorts` (*Inside Macintosh: IAC*, Ch. 11 pp. 11-26 to 11-35) define no
/// wire-level timeout, so a peer that accepts the stream and then stays silent would otherwise
/// suspend the caller forever. When the deadline passes, `onTimeout` closes the stream (which also
/// releases a blocked read) and ``PPCError/timedOut`` is thrown.
///
/// A write that waits for the peer does not notice when its task is cancelled, so the stream is closed then too.
///
/// - Parameter closesWhenCancelled: Pass `false` if `operation` only reads, which ends by itself, and the stream can be
///   used again afterwards.
internal func withPPCDeadline<T: Sendable>(
    _ timeout: Duration,
    closesWhenCancelled: Bool = true,
    onTimeout: @escaping @Sendable () async -> Void,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withTaskCancellationHandler {
        try await runWithPPCDeadline(timeout, onTimeout: onTimeout, operation: operation)
    } onCancel: {
        if closesWhenCancelled { Task { await onTimeout() } }
    }
}

private func runWithPPCDeadline<T: Sendable>(
    _ timeout: Duration,
    onTimeout: @escaping @Sendable () async -> Void,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T?.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: timeout)
            return nil
        }
        defer { group.cancelAll() }
        guard let first = try await group.next(), let value = first else {
            // Report the timeout before the stream is closed, so the resulting `sessionClosed`
            // of the blocked read cannot win the race and hide the real cause.
            await onTimeout()
            throw PPCError.timedOut
        }
        return value
    }
}

/// Read one complete EOM-delimited message from an ``ADSPConnection`` (*Inside AppleTalk*,
/// Ch. 12 p. 12-9 "ADSP messages"). Returns `nil` on clean EOF.
///
/// ADSP places no limit on the length of a message, so the size is bounded locally by
/// ``PPCConstants/maxInboundMessageBytes``.
internal func readADSPMessage(from connection: ADSPConnection) async throws -> Data? {
    var message = Data()
    while true {
        guard let chunk = try await connection.receive() else {
            return message.isEmpty ? nil : message
        }
        guard message.count + chunk.data.count <= PPCConstants.maxInboundMessageBytes else {
            throw PPCError.protocolError("ADSP message exceeds \(PPCConstants.maxInboundMessageBytes) bytes")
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
/// Implements the authentic Classic Mac OS PPC Toolbox wire format verified in System 7.6.1/8.1
/// `lpch 31` (`FUN_00004700`/`495a`) and Mac OS 9.2.2 `nlib -20987` (`FUN_10009044`/`9304`):
/// - Each logical PPC message begins with a 12-byte header (`blockCreator`, `blockType`, `userData`)
///   on the first chunk only, with ADSP EOM delimiting message boundaries (`more == false`).
/// - Apple Events (`scod -16463 @ 0x7090`) use `blockCreator = eventClass`, `blockType = eventID`,
///   `userData = 0`, and payload = 36-byte ``HighLevelEventMsg`` + Classic wire `'aevt'` body.
/// - `PPCEnd` (`FUN_100073fc`) closes the ADSP connection directly with no `'PEND'` wire frame.
public actor PPCSession {
    /// Local session reference number allocated by the client (`nlib -20987` `FUN_1000a13c`;
    /// `'SAPT'` carries `BE32(0)` with no wire `sessionRefNum`).
    public nonisolated let sessionRefNum: UInt32
    /// Remote target port record connected to.
    public nonisolated let remotePort: PPCPortRec
    /// Underlying reliable ADSP connection.
    private let connection: ADSPConnection
    private var nextReturnID: UInt16 = 1
    /// Mirrors `session->atMessageStart` (`nlib -20987` `FUN_10009044`): `true` at session start
    /// and reset to `true` after any write with `more == false`.
    private var atMessageStart = true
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

    /// Write a single typed ``PPCMessageBlock`` (`PPCWrite`, *Inside Macintosh: IAC* Ch. 11 p. 11-36;
    /// System 7.6.1 `lpch 31` `FUN_00004700`; Mac OS 9.2.2 `nlib -20987` `FUN_10009044`).
    ///
    /// Prepends the 12-byte (`blockCreator`, `blockType`, `userData`) header ONLY when starting a
    /// new logical message (`atMessageStart == true`). Continuation writes while `more == true`
    /// transmit raw payload bytes without repeating the header. Sets ADSP `eom = !block.more`.
    ///
    /// A Mac that stops reading closes its ADSP receive window (*Inside AppleTalk*, Ch. 12, "Flow control"), and
    /// sending then waits for it. If nothing moves for `stallTimeout`, the session ends and
    /// ``PPCError/timedOut`` is thrown.
    public func writeBlock(_ block: PPCMessageBlock, stallTimeout: Duration = PPCConstants.phaseTimeout) async throws {
        guard !isEnded else { throw PPCError.sessionClosed }
        let payload = atMessageStart ? block.encode() : block.data
        let isFinal = !block.more

        // Small pieces, so that a slow link that still moves is not taken for a stalled one. The Mac only sees
        // where the message ends. Its own PPC Toolbox sends at most 0x7FFF bytes at once (`FUN_1000915c`).
        let maxChunk = 8 * ADSPConstants.maxDataPayloadSize
        var offset = payload.startIndex
        repeat {
            let end = min(payload.endIndex, offset + maxChunk)
            let chunk = Data(payload[offset..<end])
            let isLast = end == payload.endIndex
            try await withPPCDeadline(stallTimeout, onTimeout: { await self.end(abort: true) }) { [connection] in
                try await connection.send(chunk, eom: isLast && isFinal)
            }
            offset = end
        } while offset < payload.endIndex
        atMessageStart = isFinal
    }

    /// Read the next complete EOM-delimited ``PPCMessageBlock`` (`PPCRead`, *Inside Macintosh: IAC*
    /// Ch. 11 p. 11-38; System 7.6.1 `lpch 31` `FUN_0000495a`; Mac OS 9.2.2 `nlib -20987` `FUN_10009304`).
    ///
    /// Throws ``PPCError/sessionClosed`` when the remote peer closes the ADSP connection (`PPCEnd`).
    public func readBlock() async throws -> PPCMessageBlock {
        guard !isEnded else { throw PPCError.sessionClosed }
        guard let frame = try await readADSPMessage(from: connection) else {
            isEnded = true
            throw PPCError.sessionClosed
        }
        return try PPCMessageBlock.decode(frame, more: false)
    }

    /// Send an ``AppleEvent`` using Classic Mac OS `PostHighLevelEvent` wire framing
    /// (System 7.6.1 `scod -16463 @ 0x7090`, `PACK 8` `FUN_00004f3c`):
    /// - `PPCWrite` 12-byte header: `blockCreator = eventClass`, `blockType = eventID`, `userData = 0`
    /// - Payload: 36-byte ``HighLevelEventMsg`` (`userRefCon = returnID`) + Classic wire `'aevt'` body.
    ///
    /// When `expectReply` is `true`, automatically attaches `keyTimeoutAttr` (`'timo'`, `3600`
    /// ticks = 60 s) if neither `'timo'` nor `keyReplyRequestedAttr` (`'repq'`) is present.
    /// Verified in Mac OS 9.2.2 `PACK 8 AevtMgr` (`FUN_000047fe` lines 3186–3225 & `FUN_00005d40`):
    /// `AEProcessAppleEvent` checks the wire `'aevt'` attribute section for `'timo'` or `'repq'`
    /// and skips creating/sending any `'aevt'`/`'ansr'` reply when both are absent.
    ///
    /// Optionally awaits and decodes the remote `'aevt'`/`'ansr'` reply event (supporting both
    /// Classic wire `'aevt'` and Carbon/macOS `'dle2'` replies). If the reply contains a non-zero
    /// `'errn'` error parameter and `throwOnReplyError` is `true`, throws
    /// ``PPCError/appleEventError(code:message:)``.
    public func sendAppleEvent(
        _ event: AppleEvent,
        expectReply: Bool = true,
        throwOnReplyError: Bool = false,
        replyTimeout: Duration = .seconds(30)
    ) async throws -> AppleEvent? {
        let returnID = event.returnID == 0 ? allocateReturnID() : event.returnID
        var attributes = event.attributes
        // Mac OS 9.2.2 `PACK 8 AevtMgr` (`FUN_000047fe`, `FUN_00005d40`): `AEProcessAppleEvent`
        // suppresses `'aevt'`/`'ansr'` replies unless `'timo'` or `'repq'` is present before `';;;;'`.
        if expectReply,
           !attributes.contains(where: { $0.keyword == AEConstants.keyTimeoutAttr || $0.keyword == AEConstants.keyReplyRequestedAttr }) {
            attributes.append(AERecordField(keyword: AEConstants.keyTimeoutAttr, value: .int32(3600)))
        }
        let outgoing = AppleEvent(
            eventClass: event.eventClass,
            eventID: event.eventID,
            returnID: returnID,
            transactionID: event.transactionID,
            attributes: attributes,
            parameters: event.parameters
        )
        // Verified in System 7.6.1/8.1 PACK 8 FUN_00004440 @ 0x4618..0x4686 & FUN_000042e0:
        // AEProcessAppleEvent only sends an 'aevt'/'ansr' reply when the wire attribute section
        // contains 'timo' or 'repq'; postingOptions = 0x5000 (receiverIDisTargetID).
        let encodedEvent = try AEDescCodec.encodeClassicPPCAppleEvent(
            outgoing,
            expectReply: expectReply,
            postingOptions: PPCConstants.postingReceiverIDIsTargetID
        )
        // Verified in System 7.6.1 scod -16463 @ 0x70b4/0x70be/0x83f0:
        // blockCreator = eventClass, blockType = eventID, userData = 0.
        let block = PPCMessageBlock(
            blockCreator: outgoing.eventClass,
            blockType: outgoing.eventID,
            userData: 0,
            more: false,
            data: encodedEvent
        )
        try await writeBlock(block, stallTimeout: replyTimeout)

        guard expectReply else { return nil }

        // Skip any intermediate 'aevt'/'cans' (AEResetTimer, PACK 8 FUN_00005362) notifications
        // and events that are not our reply while awaiting the final 'aevt'/'ansr' reply event.
        var deadline = ContinuousClock.now + replyTimeout
        while true {
            let replyBlock = try await readBlockWithTimeout(max(.zero, deadline - .now))
            let replyEvent = try AEDescCodec.decodePPCAppleEventPayload(replyBlock.data)
            switch AppleEventReplyRole(of: replyEvent, awaiting: returnID) {
            case .resetsTimer:
                deadline = .now + replyTimeout
                continue
            case .unrelated:
                continue
            case .reply:
                break
            }
            if throwOnReplyError, let errn = replyEvent.errorNumber, errn != 0 {
                throw PPCError.appleEventError(code: errn, message: replyEvent.errorString)
            }
            return replyEvent
        }
    }

    /// Read the next reply block bounded by `timeout`, throwing ``PPCError/timedOut`` and closing
    /// the underlying ADSP stream if a Classic Mac target stalls (for example, while a modal dialog
    /// blocks `WaitNextEvent` -> `AEProcessAppleEvent`).
    private func readBlockWithTimeout(_ timeout: Duration) async throws -> PPCMessageBlock {
        try await withPPCDeadline(timeout, closesWhenCancelled: false, onTimeout: { await self.end() }) {
            try await self.readBlock()
        }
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

    /// Send Finder Suite Sleep (`'fndr'` / `'snoz'`).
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

    /// Terminate the PPC session (`PPCEnd`, *Inside Macintosh: IAC*, Ch. 11 p. 11-41).
    ///
    /// Verified in System 7.6.1 `lpch 31` & Mac OS 9.2.2 `nlib -20987` (`FUN_10007810` ->
    /// `FUN_100073fc` -> `FUN_100028c8`): `PPCEnd` closes the underlying ADSP connection
    /// directly with NO `'PEND'` wire message and NO ADSP attention packet.
    ///
    /// - Parameter abort: Whether to close without waiting for data that the Mac has not taken yet.
    public func end(abort: Bool = false) async {
        guard !isEnded else { return }
        isEnded = true
        await connection.close(abort: abort)
    }

    private func allocateReturnID() -> UInt16 {
        let id = nextReturnID
        nextReturnID = nextReturnID == UInt16.max ? 1 : nextReturnID &+ 1
        return id
    }
}

/// What an Apple Event that arrives while a reply is awaited means to the waiting request.
enum AppleEventReplyRole: Equatable {
    /// The `'aevt'`/`'ansr'` reply to the request.
    case reply
    /// `AEResetTimer` (`'aevt'`/`'cans'`, `PACK 8` `FUN_00005362`): the server is still working on it.
    case resetsTimer
    /// Any other event, for example one that the remote application sends on its own.
    case unrelated

    /// The replying Mac echoes the request's return ID in `HighLevelEventMsg.userRefCon`
    /// (`PACK 8 AevtMgr` line 3092, `docs/reverse-engineering/04-ppc-eppc.md`). A reply with return
    /// ID 0 carries none, so it cannot belong to another request.
    init(of event: AppleEvent, awaiting returnID: UInt16) {
        switch (event.eventClass, event.eventID) {
        case (AEConstants.classRequired, AEConstants.eventResetTimer):
            self = .resetsTimer
        case (AEConstants.classRequired, AEConstants.eventAnswer) where event.returnID == returnID || event.returnID == 0:
            self = .reply
        default:
            self = .unrelated
        }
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

    /// How to open a connection that looks for hosts with ``discoverHosts(zone:using:timeout:)`` or
    /// ``findHost(_:zone:using:timeout:)``.
    ///
    /// Without a zone, a host can be in any zone, so the lookup needs the names of all of them. Even one cable
    /// can have several (*Inside AppleTalk, 2nd Ed.*, Ch. 8).
    public static func clientSetup(host: String? = nil, zone: String) -> AppleTalkClientSetup {
        let isAddress = host.map { (try? AddressParser.parseAddress($0)) != nil } ?? false
        return AppleTalkClientSetup(zones: isAddress || !isAnyZone(zone) ? .own : .all)
    }

    private static func isAnyZone(_ zone: String) -> Bool { zone.isEmpty || zone == "*" }

    /// Looks for hosts with Program Linking, through the router if there is one.
    ///
    /// - Parameter zone: One zone, or `"*"` for all.
    public static func discoverHosts(
        zone: String = "*", using client: AppleTalkClient, timeout: Duration = .seconds(3)
    ) async throws -> [PPCHost] {
        try await discoverHosts(
            io: client.io,
            localAddress: client.address,
            replySocket: client.socket,
            router: client.router,
            zones: client.discovery.zones,
            zone: isAnyZone(zone) ? nil : zone,
            timeout: timeout
        )
    }

    /// The address of `host`, which is an address (`net.node.socket`) or a name to look up.
    ///
    /// - Parameter zone: One zone, or `"*"` for all. Of several hosts with one name, the one in this computer's
    ///   own zone is used.
    /// - Returns: `nil` when no host has that name.
    public static func findHost(
        _ host: String, zone: String = "*", using client: AppleTalkClient, timeout: Duration = .seconds(3)
    ) async throws -> AppleTalkAddress? {
        if let address = try? AddressParser.parseAddress(host) { return address }
        return try await AppleTalkZoneDiscovery.findHost(
            named: host,
            types: [PPCConstants.nbpType],
            io: client.io,
            localAddress: client.address,
            replySocket: client.socket,
            router: client.router,
            zones: client.discovery.zones,
            ownZone: client.discovery.myZone,
            targetZone: isAnyZone(zone) ? nil : zone,
            timeout: timeout
        )?.address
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
        return try await withCleanup({ await conn.close() }) {
            try await listPorts(
                over: conn,
                matchPort: matchPort,
                startIndex: startIndex,
                requestCount: requestCount
            )
        }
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
        return try await withCleanup({ await conn.close() }) {
            try await listPorts(
                over: conn,
                matchPort: matchPort,
                startIndex: startIndex,
                requestCount: requestCount
            )
        }
    }

    /// List linkable ports over an already-open ``ADSPConnection``.
    ///
    /// Implements the authentic Classic Mac OS two-message `IPCListPorts` exchange verified in
    /// System 7.6.1 `lpch 31` (`FUN_00003580`, `FUN_00003ab2`) and Mac OS 9.2.2 `nlib -20987`
    /// (`FUN_10007c7c`, `FUN_1000816c`, `FUN_10008200`, `FUN_10008288`):
    /// 1. Client sends 114-byte `'LPRT'` (`eom = true`).
    /// 2. Server replies with Message 1: concatenated 74-byte `PortInfoRec[]` entries (`eom = true`,
    ///    0 bytes if no ports match).
    /// 3. Server replies with Message 2: 6-byte `'LRSP'` + `UInt16 BE actualCount` (`eom = true`).
    ///
    /// Both replies must arrive within `phaseTimeout`; otherwise the connection is aborted and
    /// ``PPCError/timedOut`` is thrown.
    public static func listPorts(
        over connection: ADSPConnection,
        matchPort: PPCPortRec = .matchAll,
        startIndex: UInt16 = 0,
        requestCount: UInt16 = 64,
        phaseTimeout: Duration = PPCConstants.phaseTimeout
    ) async throws -> [PortInfoRec] {
        try await withPPCDeadline(phaseTimeout, onTimeout: { await connection.close(abort: true) }) {
            try await exchangeListPorts(
                over: connection,
                matchPort: matchPort,
                startIndex: startIndex,
                requestCount: requestCount
            )
        }
    }

    /// `'LPRT'` -> `PortInfoRec[]` -> `'LRSP'` exchange without a deadline
    /// (see ``listPorts(over:matchPort:startIndex:requestCount:phaseTimeout:)``).
    private static func exchangeListPorts(
        over connection: ADSPConnection,
        matchPort: PPCPortRec,
        startIndex: UInt16,
        requestCount: UInt16
    ) async throws -> [PortInfoRec] {
        let req = PPCControlMessage.listPorts(
            startIndex: startIndex,
            requestCount: requestCount,
            matchPort: matchPort,
            userName: ""
        )
        try await connection.send(req.encode(), eom: true)

        // Message 1: PortInfoRec[] (74 * N bytes, or 0 bytes when empty; eom = true).
        guard let portListBytes = try await readADSPMessage(from: connection) else {
            throw PPCError.sessionClosed
        }
        let ports = try PPCControlMessage.decodePortInfoList(portListBytes)

        // Message 2: mandatory 6-byte 'LRSP' + BE16 actualCount (nlib -20987 FUN_10008288).
        guard let trailerBytes = try await readADSPMessage(from: connection) else {
            throw PPCError.sessionClosed
        }
        let trailer = try PPCControlMessage.decode(trailerBytes)
        guard case .listPortsResponse(let actualCount) = trailer else {
            throw PPCError.protocolError("Expected 'LRSP' completion trailer after PortInfoRec[], got \(trailer)")
        }
        guard Int(actualCount) <= ports.count else {
            throw PPCError.protocolError(
                "'LRSP' declared actualCount=\(actualCount) exceeding received \(ports.count) PortInfoRec entries"
            )
        }
        return Array(ports.prefix(Int(actualCount)))
    }

    /// Selects the concrete ``PPCPortRec`` registered for `appName` from an `IPCListPorts` list.
    ///
    /// Authentic Classic Mac OS `PPCToolbox` (`lpch 31` `FUN_0000261e` on System 7.6.1/8.1;
    /// `nlib -20987` `FUN_10009ec4` on Mac OS 9.2.2) only recognizes the `"="` wildcard during
    /// `'LPRT'` (`IPCListPorts`); `'SREQ'` (`PPCStart`) requires an exact `PPCPortRec` match
    /// (`portKindSelector` plus `portCreator`/`portType` or `portTypeStr`), otherwise rejecting
    /// with `'SREJ' code 2` (`destPortErr = -906`).
    ///
    /// - Parameters:
    ///   - appName: Requested application/port name (e.g. `"Finder"`, `"SimpleText"`).
    ///   - ports: Live ``PortInfoRec`` entries returned by ``listPorts(on:using:startIndex:requestCount:matchPort:configuration:)``.
    /// - Returns: The matching live ``PPCPortRec`` if discovered; otherwise a Classic-compatible
    ///   fallback (`MACS`/`ep01` for `"Finder"`, or wildcard `.string("=")` for non-Classic servers).
    public static func matchPort(named appName: String, from ports: [PortInfoRec]) -> PPCPortRec {
        if let exact = ports.first(where: { $0.port.name == appName }) {
            return exact.port
        }
        let lower = appName.lowercased()
        if let insensitive = ports.first(where: { $0.port.name.lowercased() == lower }) {
            return insensitive.port
        }
        // Classic Mac OS Finder always registers creator 'MACS' + type 'ep01' (or 'MACSep01').
        if lower == "finder" {
            return PPCPortRec(name: "Finder", kind: .creatorAndType(creator: "MACS", type: "ep01"))
        }
        return PPCPortRec(name: appName, kind: .string("="))
    }

    /// Resolves an application name to its concrete registered ``PPCPortRec`` via `IPCListPorts`
    /// (`'LPRT'`/`'LRSP'`) before issuing `'SREQ'` (`PPCStart`).
    ///
    /// Mirrors Classic Mac OS `PPCBrowser` so callers specifying only an application name (CLI,
    /// GUI custom events, MCP) send the exact `portKindSelector` and creator/type expected by
    /// System 7.5.5–9.2.2 `PPCToolbox` (`lpch 31` / `nlib -20987`).
    public static func resolveTargetPort(
        named appName: String,
        on destination: AppleTalkAddress,
        over io: any AppleTalkDatagramIO,
        localSocket: UInt8 = 0x9A,
        configuration: ADSPConfiguration = .standard
    ) async -> PPCPortRec {
        let ports = (try? await listPorts(
            on: destination,
            over: io,
            localSocket: localSocket,
            configuration: configuration
        )) ?? []
        return matchPort(named: appName, from: ports)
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

    /// Match a user-supplied application name against a remote host's `IPCListPorts` table and
    /// return the exact server-advertised ``PPCPortRec``.
    ///
    /// Classic Mac OS `PPCStart` (`'SREQ'`, `nlib -20987` `FUN_10008518`/`FUN_100087ec`,
    /// `docs/reverse-engineering/04-ppc-eppc.md` §2.4) performs exact port matching on
    /// `(name, portKindSelector, union)` and rejects wildcard `portTypeStr = "="` with
    /// `'SREJ'` code `2` (`destPortErr = -906`). Real Mac OS 9.2.2 registers High-Level Event
    /// ports with `portKindSelector = 2` (`ppcByString`) and `"<creator>ep01"` (e.g. `"MACSep01"`
    /// for `Finder`), so callers MUST resolve the exact ``PPCPortRec`` via `'LPRT'` first.
    ///
    /// - Parameters:
    ///   - appName: Application port name (e.g. `"Finder"` or `"SimpleText"`).
    ///   - ports: Entries returned by ``listPorts(on:using:matchPort:startIndex:requestCount:configuration:)``
    ///     or ``EPPCClient/listPorts(matchPort:startIndex:requestCount:)``.
    /// - Returns: The exact server-advertised ``PPCPortRec`` (exact-case match preferred,
    ///   falling back to case-insensitive match), or `nil` if no matching port is registered.
    public static func matchPort(named appName: String, in ports: [PortInfoRec]) -> PPCPortRec? {
        if let exact = ports.first(where: { $0.port.name == appName }) {
            return exact.port
        }
        let targetLower = appName.lowercased()
        return ports.first(where: { $0.port.name.lowercased() == targetLower })?.port
    }

    /// Resolve a linkable application's exact ``PPCPortRec`` on a Classic Mac host via
    /// `IPCListPorts` (`'LPRT'`) over an arbitrary ``AppleTalkDatagramIO``.
    ///
    /// Per `nlib -20987` `FUN_10008200` / `FUN_100073fc` (`04-ppc-eppc.md` §2.3), Classic Mac OS
    /// closes the ADSP stream immediately after transmitting the `'LRSP'` trailer, so port
    /// resolution runs on its own short-lived ADSP connection prior to `PPCStart` (`'SREQ'`).
    ///
    /// - Throws: ``PPCError/sessionRejected(code:)`` with ``PPCSessionRejectCode/destPortNotFound``
    ///   (`-906`) if `appName` is not advertised by the remote host.
    public static func resolvePort(
        named appName: String,
        at destination: AppleTalkAddress,
        over io: any AppleTalkDatagramIO,
        localSocket: UInt8 = 0x9A,
        configuration: ADSPConfiguration = .standard
    ) async throws -> PPCPortRec {
        let ports = try await listPorts(
            on: destination,
            over: io,
            localSocket: localSocket,
            configuration: configuration
        )
        // Prefer exact advertised PPCPortRec (e.g. name="Finder", kind=.string("MACSep01"))
        // because Mac OS 9.2.2 rejects wildcard "=" in 'SREQ' with destPortErr (-906).
        guard let resolved = matchPort(named: appName, in: ports) else {
            throw PPCError.sessionRejected(code: PPCSessionRejectCode.destPortNotFound.rawValue)
        }
        return resolved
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
    ///
    /// The whole handshake must finish within `phaseTimeout`; otherwise the connection is aborted
    /// and ``PPCError/timedOut`` is thrown.
    public static func startSession(
        over connection: ADSPConnection,
        targetPort: PPCPortRec,
        auth: PPCAuth = .guest,
        sourcePort: PPCPortRec = PPCPortRec(name: "AfterTalk", kind: .creatorAndType(creator: "AFTK", type: "ep01")),
        sourceLocation: LocationNameRec = LocationNameRec(object: "AfterTalk"),
        phaseTimeout: Duration = PPCConstants.phaseTimeout
    ) async throws -> PPCSession {
        try await withPPCDeadline(phaseTimeout, onTimeout: { await connection.close(abort: true) }) {
            try await performSessionStart(
                over: connection,
                targetPort: targetPort,
                auth: auth,
                sourcePort: sourcePort,
                sourceLocation: sourceLocation
            )
        }
    }

    /// `PPCStart` handshake without a deadline
    /// (see ``startSession(over:targetPort:auth:sourcePort:sourceLocation:phaseTimeout:)``).
    private static func performSessionStart(
        over connection: ADSPConnection,
        targetPort: PPCPortRec,
        auth: PPCAuth,
        sourcePort: PPCPortRec,
        sourceLocation: LocationNameRec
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
        case .sessionAccept:
            let localRef = allocateLocalSessionRefNum()
            ppcClientLogger.debug("PPC session accepted directly (guest), localRef=\(localRef)")
            return PPCSession(connection: connection, sessionRefNum: localRef, remotePort: targetPort)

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
            case .sessionAccept:
                let localRef = allocateLocalSessionRefNum()
                ppcClientLogger.debug("PPC session accepted after DES auth, localRef=\(localRef)")
                return PPCSession(connection: connection, sessionRefNum: localRef, remotePort: targetPort)
            case .sessionReject(let code):
                throw PPCError.sessionRejected(code: code)
            case .userReject(let rejectInfo):
                throw PPCError.userRejected(rejectInfo: rejectInfo)
            default:
                throw PPCError.protocolError("Unexpected reply after 'ARSP': \(finalReply)")
            }

        case .sessionReject(let code):
            throw PPCError.sessionRejected(code: code)

        case .userReject(let rejectInfo):
            throw PPCError.userRejected(rejectInfo: rejectInfo)

        default:
            throw PPCError.protocolError("Unexpected reply after 'SREQ': \(firstReply)")
        }
    }

    /// Allocate a local `PPCSessRefNum` (`nlib -20987` `FUN_1000a13c`), since `'SAPT'` carries
    /// `BE32(0)` with no wire session reference number.
    private static func allocateLocalSessionRefNum() -> UInt32 {
        var rng = SystemRandomNumberGenerator()
        return UInt32.random(in: 1...UInt32.max, using: &rng)
    }
}

// MARK: - Mac OS 9 EPPC Byte Stream & Client (TCP Port 3031)

/// Bidirectional raw TCP byte stream carrying Mac OS 9 `eppc://` (TCP port 3031) frames.
///
/// Implemented on native macOS/Linux via SwiftNIO (`NIOPosix`) and on browser WebAssembly via
/// `WASIVNetTCPConnection`, allowing ``EPPCClient`` to share one verified `'PPCT'` / COBS-ZPE /
/// PBKDF2-DES / chained-HMAC-SHA1 protocol implementation across all platforms
/// (`docs/reverse-engineering/04-ppc-eppc.md` §2).
public protocol EPPCByteStream: Sendable {
    /// Write raw bytes to the remote `eppc://` TCP stream.
    func write(_ data: Data) async throws
    /// Read the next chunk of raw bytes from the remote `eppc://` TCP stream, or `nil` on EOF.
    func read() async throws -> Data?
    /// Close the underlying TCP stream and release its resources.
    func close() async
}

#if !os(WASI)

/// Outcome of checking ``EPPCInboundQueue`` under its lock. Declared at file scope
/// to avoid Swift 6.2 IRGen crashes on local enums inside continuation closures.
private enum EPPCQueuePopResult {
    case chunk(Data)
    case finished((any Error)?)
    case cancelled
    case parked(UInt64)
}

/// Strictly FIFO, lock-synchronized inbound byte queue bridging synchronous SwiftNIO
/// `ChannelInboundHandler` callbacks (`channelRead`, `channelInactive`, `errorCaught`)
/// to async ``EPPCClient`` and ``EPPCResponder`` reads.
///
/// Synchronous lock-guarded `push(_:)` and `finish(throwing:)` preserve exact TCP stream
/// ordering on the NIO `EventLoop` thread: when a Mac OS 9.2.2 `eppc://` responder (or
/// ``EPPCResponder``) sends `'LRSP'`, `'SREJ'`, or `'UREJ'` and immediately closes the
/// TCP connection (`nlib -20987` `FUN_10008200`), `channelInactive` can never overtake
/// `channelRead` and drop buffered reply bytes.
internal final class EPPCInboundQueue: Sendable {
    private struct State {
        var chunks: [Data] = []
        /// Total bytes held in `chunks`, bounded by ``PPCConstants/maxInboundMessageBytes``.
        var bufferedBytes = 0
        var isFinished = false
        var terminalError: (any Error)?
        var waiter: (id: UInt64, continuation: CheckedContinuation<Data?, any Error>)?
        var nextWaiterID: UInt64 = 0
        var cancelledWaiterID: UInt64?

        /// Removes and returns the oldest chunk. There must be one.
        mutating func popFirstChunk() -> Data {
            let chunk = chunks.removeFirst()
            bufferedBytes -= chunk.count
            return chunk
        }
    }

    private let state = Locked(State())

    /// Enqueue inbound TCP bytes synchronously in exact NIO `channelRead` order.
    ///
    /// A peer that sends faster than the client reads cannot grow the queue without limit: past
    /// ``PPCConstants/maxInboundMessageBytes`` the queue fails with ``PPCError/protocolError(_:)``.
    func push(_ data: Data) {
        let pending: CheckedContinuation<Data?, any Error>? = state.withLock { state in
            guard !state.isFinished else { return nil }
            if let existing = state.waiter {
                state.waiter = nil
                return existing.continuation
            }
            guard state.bufferedBytes + data.count <= PPCConstants.maxInboundMessageBytes else {
                state.isFinished = true
                state.terminalError = PPCError.protocolError(
                    "EPPC inbound buffer exceeds \(PPCConstants.maxInboundMessageBytes) bytes"
                )
                return nil
            }
            state.chunks.append(data)
            state.bufferedBytes += data.count
            return nil
        }
        pending?.resume(returning: data)
    }

    /// Mark EOF or transport error synchronously in exact NIO `channelInactive` / `errorCaught`
    /// order. Any chunks already enqueued before `finish` remain buffered and are drained by
    /// ``next()`` before EOF is reported.
    func finish(throwing error: (any Error)? = nil) {
        let pending: CheckedContinuation<Data?, any Error>? = state.withLock { state in
            guard !state.isFinished else { return nil }
            state.isFinished = true
            state.terminalError = error
            guard let existing = state.waiter else { return nil }
            state.waiter = nil
            return existing.continuation
        }
        guard let pending else { return }
        if let error {
            pending.resume(throwing: error)
        } else {
            pending.resume(returning: nil)
        }
    }

    /// Pop the next inbound chunk in FIFO order, returning `nil` only after all queued bytes
    /// have been consumed and the channel has closed cleanly.
    func next() async throws -> Data? {
        let fast: EPPCQueuePopResult = state.withLock { state in
            if !state.chunks.isEmpty {
                return .chunk(state.popFirstChunk())
            }
            if state.isFinished {
                return .finished(state.terminalError)
            }
            if Task.isCancelled {
                return .cancelled
            }
            state.nextWaiterID &+= 1
            return .parked(state.nextWaiterID)
        }
        let waiterID: UInt64
        switch fast {
        case .chunk(let data):
            return data
        case .finished(let error):
            if let error { throw error }
            return nil
        case .cancelled:
            throw CancellationError()
        case .parked(let id):
            waiterID = id
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data?, any Error>) in
                let outcome: EPPCQueuePopResult = state.withLock { state in
                    if !state.chunks.isEmpty {
                        return .chunk(state.popFirstChunk())
                    }
                    if state.isFinished {
                        return .finished(state.terminalError)
                    }
                    if state.cancelledWaiterID == waiterID || Task.isCancelled {
                        state.cancelledWaiterID = nil
                        return .cancelled
                    }
                    state.waiter = (id: waiterID, continuation: cont)
                    return .parked(waiterID)
                }
                switch outcome {
                case .parked:
                    break
                case .chunk(let data):
                    cont.resume(returning: data)
                case .finished(let error):
                    if let error {
                        cont.resume(throwing: error)
                    } else {
                        cont.resume(returning: nil)
                    }
                case .cancelled:
                    cont.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let pending: CheckedContinuation<Data?, any Error>? = state.withLock { state in
                if let existing = state.waiter, existing.id == waiterID {
                    state.waiter = nil
                    return existing.continuation
                }
                state.cancelledWaiterID = waiterID
                return nil
            }
            pending?.resume(throwing: CancellationError())
        }
    }
}

/// Simple NIO channel handler forwarding inbound bytes synchronously into an ``EPPCInboundQueue``
/// so `channelRead`, `channelInactive`, and `errorCaught` preserve exact EventLoop FIFO ordering.
internal final class EPPCByteCollectorHandler: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer

    private let queue: EPPCInboundQueue

    init(queue: EPPCInboundQueue) {
        self.queue = queue
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        if let bytes = buffer.readBytes(length: buffer.readableBytes), !bytes.isEmpty {
            queue.push(Data(bytes))
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        queue.finish()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        queue.finish(throwing: error)
        context.close(promise: nil)
    }
}

/// SwiftNIO-backed ``EPPCByteStream`` connecting to a Mac OS 9 `eppc://` host over TCP port 3031
/// without blocking Swift's cooperative thread pool.
internal final class NIOEPPCByteStream: EPPCByteStream, Sendable {
    private let channel: any Channel
    private let inboundQueue: EPPCInboundQueue
    private let isClosed = Locked(false)

    private init(
        channel: any Channel,
        queue: EPPCInboundQueue
    ) {
        self.channel = channel
        self.inboundQueue = queue
    }

    static func connect(
        host: String,
        port: UInt16 = PPCConstants.defaultEPPCPort
    ) async throws -> NIOEPPCByteStream {
        let group = NIOSingletons.posixEventLoopGroup
        let queue = EPPCInboundQueue()
        let bootstrap = ClientBootstrap(group: group)
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .channelInitializer { channel in
                channel.pipeline.addHandler(EPPCByteCollectorHandler(queue: queue))
            }
        let channel = try await bootstrap.connect(host: host, port: Int(port)).get()
        return NIOEPPCByteStream(channel: channel, queue: queue)
    }

    func write(_ data: Data) async throws {
        var buf = channel.allocator.buffer(capacity: data.count)
        buf.writeBytes(data)
        try await channel.writeAndFlush(buf).get()
    }

    func read() async throws -> Data? {
        try await inboundQueue.next()
    }

    func close() async {
        let shouldClose = isClosed.withLock { isClosed in
            guard !isClosed else { return false }
            isClosed = true
            return true
        }
        guard shouldClose else { return }
        inboundQueue.finish()
        if channel.isActive {
            try? await channel.close().get()
        }
    }
}

#endif // !os(WASI)

/// Mac OS 9.2.2 `eppc://` (TCP port 3031) client implementing the authentic `'PPCT'` v0 protocol
/// verified against Mac OS 9.2.2 `System` -> `nlib -20987 PPCToolbox`:
/// - Symmetric 12-byte `'PPCT'` version handshake (`'PPCT' + BE32(0) + BE32(0)`, `FUN_10006b54`).
/// - COBS-ZPE `0x00`-delimited framing (`FUN_1000bf9c`/`c10c`) with a **mandatory 20-byte trailer
///   on every frame** (20 zero bytes before `'SAPT'`, chained Mac OS 9 16-byte-inner HMAC-SHA1
///   after `'SAPT'`, `FUN_100029fc`/`2df0`).
/// - Two-message `'LPRT'` -> `PortInfoRec[]` -> `'LRSP'` port listing (`FUN_10008d70`/`8288`).
/// - `'SREQ'` (with `ppcXTIAddrLocation`) + Mac OS 9 16-byte-inner PBKDF2/DES `'ACNT'`/`'ARSP'`
///   authentication (`FUN_1000236c`, `FUN_1000c41c @ 0x1000c4a0`).
/// - 12-byte `PPCWrite`/`PPCRead` block headers + 36-byte `HighLevelEventMsg` + Classic wire `'aevt'`.
public actor EPPCClient {
    private let stream: any EPPCByteStream
    private var frameReader = EPPCFrameReader()
    private var sessionKey: Data?
    private var sendChainMAC = Data(repeating: 0, count: PPCConstants.eppcTrailerLength)
    private var recvChainMAC = Data(repeating: 0, count: PPCConstants.eppcTrailerLength)
    private var nextReturnID: UInt16 = 1
    private var isClosed = false

    private init(stream: any EPPCByteStream) {
        self.stream = stream
    }

    /// Connect over a caller-supplied ``EPPCByteStream`` (native NIO TCP, browser WASI virtual TCP,
    /// or deterministic loopback test stream) and perform the symmetric 12-byte `'PPCT'` v0 handshake
    /// (`nlib -20987` `FUN_10006c20` / `FUN_10006b54`).
    ///
    /// The handshake must finish within `phaseTimeout`; otherwise the stream is closed and
    /// ``PPCError/timedOut`` is thrown.
    public static func connect(
        stream: any EPPCByteStream,
        phaseTimeout: Duration = PPCConstants.phaseTimeout
    ) async throws -> EPPCClient {
        let client = EPPCClient(stream: stream)
        do {
            try await withPPCDeadline(phaseTimeout, onTimeout: { await client.close() }) {
                try await client.performHandshake()
            }
            return client
        } catch {
            await client.close()
            throw error
        }
    }

    /// Resolve a linkable application's exact ``PPCPortRec`` via a dedicated `IPCListPorts` (`'LPRT'`)
    /// stream opened by `streamFactory`.
    ///
    /// Per `nlib -20987` `FUN_10008200` / `FUN_100073fc` (`docs/reverse-engineering/04-ppc-eppc.md`
    /// §2.3 & §2.4), Mac OS 9.2.2 closes TCP 3031 immediately after sending `'LRSP'`, AND `'SREQ'`
    /// rejects wildcard `portTypeStr = "="` with `'SREJ'` code `2` (`destPortErr = -906`).
    public static func resolvePort(
        named appName: String,
        streamFactory: @Sendable () async throws -> any EPPCByteStream
    ) async throws -> PPCPortRec {
        let stream = try await streamFactory()
        let client = try await connect(stream: stream)
        let ports: [PortInfoRec]
        do {
            ports = try await client.listPorts()
        } catch {
            await client.close()
            throw error
        }
        await client.close()
        guard let resolved = PPCClient.matchPort(named: appName, in: ports) else {
            throw PPCError.sessionRejected(code: PPCSessionRejectCode.destPortNotFound.rawValue)
        }
        return resolved
    }

    #if !os(WASI)
    /// Open a native SwiftNIO ``EPPCByteStream`` to `host:port`.
    public static func openStream(
        host: String,
        port: UInt16 = PPCConstants.defaultEPPCPort
    ) async throws -> any EPPCByteStream {
        try await NIOEPPCByteStream.connect(host: host, port: port)
    }

    /// Connect to a Mac OS 9 `eppc://` host on TCP port 3031 (default) and perform the symmetric
    /// 12-byte `'PPCT'` v0 handshake (`nlib -20987` `FUN_10006c20` / `FUN_10006b54`).
    public static func connect(
        host: String,
        port: UInt16 = PPCConstants.defaultEPPCPort
    ) async throws -> EPPCClient {
        let stream = try await NIOEPPCByteStream.connect(host: host, port: port)
        return try await connect(stream: stream)
    }
    #endif

    /// List linkable applications on the remote Mac OS 9 `eppc://` host (`'LPRT'`).
    ///
    /// Performs the authentic two-message exchange (`nlib -20987` `FUN_10008d70`/`8e80`/`8288`),
    /// where every frame carries the mandatory 20-byte zero pre-auth COBS trailer:
    /// 1. Client -> Server: `'LPRT'` (114 B + 20 B zeros)
    /// 2. Server -> Client: `PortInfoRec[]` (`74*N` B + 20 B zeros)
    /// 3. Server -> Client: `'LRSP'` + `BE16 actualCount` (6 B + 20 B zeros)
    ///
    /// Both replies must arrive within `phaseTimeout`; otherwise the stream is closed and
    /// ``PPCError/timedOut`` is thrown.
    public func listPorts(
        matchPort: PPCPortRec = .matchAll,
        startIndex: UInt16 = 0,
        requestCount: UInt16 = 64,
        phaseTimeout: Duration = PPCConstants.phaseTimeout
    ) async throws -> [PortInfoRec] {
        try await withPPCDeadline(phaseTimeout, onTimeout: { await self.close() }) {
            try await self.exchangeListPorts(
                matchPort: matchPort,
                startIndex: startIndex,
                requestCount: requestCount
            )
        }
    }

    /// `'LPRT'` -> `PortInfoRec[]` -> `'LRSP'` exchange without a deadline
    /// (see ``listPorts(matchPort:startIndex:requestCount:phaseTimeout:)``).
    private func exchangeListPorts(
        matchPort: PPCPortRec,
        startIndex: UInt16,
        requestCount: UInt16
    ) async throws -> [PortInfoRec] {
        let req = PPCControlMessage.listPorts(
            startIndex: startIndex,
            requestCount: requestCount,
            matchPort: matchPort,
            userName: ""
        )
        try await sendCOBSFrame(req.encode(), authenticated: false)

        // Message 1: PortInfoRec[] (Mac OS 9.2.2 appends 20 zero trailer bytes -> len % 74 == 20;
        // Mac OS X AEServer omits the trailer while fUseHMAC == 0 -> len % 74 == 0).
        let portListBytes = try await receiveCOBSFrame(authenticated: false, isPortInfoList: true)
        let ports = try PPCControlMessage.decodePortInfoList(portListBytes)

        // Message 2: mandatory 6-byte 'LRSP' + BE16 actualCount.
        let trailerBytes = try await receiveCOBSFrame(authenticated: false)
        let trailer = try PPCControlMessage.decode(trailerBytes)
        guard case .listPortsResponse(let actualCount) = trailer else {
            throw PPCError.protocolError("Expected 'LRSP' completion trailer after PortInfoRec[], got \(trailer)")
        }
        guard Int(actualCount) <= ports.count else {
            throw PPCError.protocolError(
                "'LRSP' declared actualCount=\(actualCount) exceeding received \(ports.count) PortInfoRec entries"
            )
        }
        return Array(ports.prefix(Int(actualCount)))
    }

    /// Resolves `appName` to its concrete registered ``PPCPortRec`` over this `eppc://` link
    /// via `IPCListPorts` (`'LPRT'`/`'LRSP'`) before issuing `'SREQ'` (`PPCStart`).
    public func resolveTargetPort(named appName: String) async -> PPCPortRec {
        let ports = (try? await listPorts()) ?? []
        return PPCClient.matchPort(named: appName, from: ports)
    }

    #if !os(WASI)
    /// Resolve a linkable application's exact ``PPCPortRec`` on a Mac OS 9 `eppc://` host via a
    /// dedicated `IPCListPorts` (`'LPRT'`) TCP connection.
    ///
    /// Per `nlib -20987` `FUN_10008200` / `FUN_100073fc` (`docs/reverse-engineering/04-ppc-eppc.md`
    /// §2.3 & §2.4), Mac OS 9.2.2 closes the TCP 3031 connection immediately after sending `'LRSP'`,
    /// AND `'SREQ'` rejects wildcard `portTypeStr = "="` with `'SREJ'` code `2` (`destPortErr = -906`).
    /// Resolving on a dedicated short-lived TCP connection ensures the subsequent `startSession`
    /// connection passes the exact server-advertised ``PPCPortRec`` (e.g. `kind = .string("MACSep01")`).
    ///
    /// - Throws: ``PPCError/sessionRejected(code:)`` with ``PPCSessionRejectCode/destPortNotFound``
    ///   (`-906`) if `appName` is not advertised by the remote host.
    public static func resolvePort(
        named appName: String,
        host: String,
        port: UInt16 = PPCConstants.defaultEPPCPort
    ) async throws -> PPCPortRec {
        try await resolvePort(named: appName) {
            try await NIOEPPCByteStream.connect(host: host, port: port)
        }
    }
    #endif
    /// Start an authenticated Mac OS 9.2.2 `eppc://` v0 session to `targetPort` using
    /// Mac OS 9 PBKDF2-HMAC-SHA1 (16-byte inner digest quirk) + DES.
    ///
    /// Note: Mac OS 9.2.2 unconditionally rejects Guest sessions over TCP 3031 with `'SREJ'`
    /// code `6` (`guestNotAllowedErr = -932`, `nlib -20987` `FUN_100087ec @ 0x100088c8`).
    ///
    /// The whole handshake must finish within `phaseTimeout`; otherwise the stream is closed and
    /// ``PPCError/timedOut`` is thrown.
    public func startSession(
        targetPort: PPCPortRec,
        auth: PPCAuth,
        sourcePort: PPCPortRec = PPCPortRec(name: "AfterTalk", kind: .creatorAndType(creator: "AFTK", type: "ep01")),
        sourceLocation: LocationNameRec = .xtiIPv4(127, 0, 0, 1),
        phaseTimeout: Duration = PPCConstants.phaseTimeout
    ) async throws {
        try await withPPCDeadline(phaseTimeout, onTimeout: { await self.close() }) {
            try await self.performSessionStart(
                targetPort: targetPort,
                auth: auth,
                sourcePort: sourcePort,
                sourceLocation: sourceLocation
            )
        }
    }

    /// `PPCStart` handshake without a deadline
    /// (see ``startSession(targetPort:auth:sourcePort:sourceLocation:phaseTimeout:)``).
    private func performSessionStart(
        targetPort: PPCPortRec,
        auth: PPCAuth,
        sourcePort: PPCPortRec,
        sourceLocation: LocationNameRec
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

            // 'SAPT' itself still carries 20 zero trailer bytes; chained HMAC activates immediately
            // AFTER 'SAPT' is received (`nlib -20987` `FUN_10007f14 @ 0x10008024`).
            let finalData = try await receiveCOBSFrame(authenticated: false)
            let finalMsg = try PPCControlMessage.decode(finalData)
            switch finalMsg {
            case .sessionAccept:
                self.sessionKey = derivedKey
                self.sendChainMAC = Data(repeating: 0, count: PPCConstants.eppcTrailerLength)
                self.recvChainMAC = Data(repeating: 0, count: PPCConstants.eppcTrailerLength)
            case .sessionReject(let code):
                throw PPCError.sessionRejected(code: code)
            case .userReject(let rejectInfo):
                throw PPCError.userRejected(rejectInfo: rejectInfo)
            default:
                throw PPCError.protocolError("Unexpected EPPC reply after 'ARSP': \(finalMsg)")
            }
        case .sessionReject(let code):
            throw PPCError.sessionRejected(code: code)
        case .userReject(let rejectInfo):
            throw PPCError.userRejected(rejectInfo: rejectInfo)
        default:
            throw PPCError.protocolError("Unexpected EPPC reply after 'SREQ': \(firstMsg)")
        }
    }

    /// Write a single 12-byte-header ``PPCMessageBlock`` over the `eppc://` COBS-ZPE session.
    ///
    /// If the Mac takes no data for `stallTimeout`, the connection is closed and ``PPCError/timedOut`` is thrown.
    public func writeBlock(_ block: PPCMessageBlock, stallTimeout: Duration = PPCConstants.phaseTimeout) async throws {
        guard !isClosed else { throw PPCError.sessionClosed }
        try await sendCOBSFrame(block.encode(), authenticated: sessionKey != nil, stallTimeout: stallTimeout)
    }

    /// Read the next 12-byte-header ``PPCMessageBlock`` from the `eppc://` COBS-ZPE session.
    public func readBlock() async throws -> PPCMessageBlock {
        guard !isClosed else { throw PPCError.sessionClosed }
        let frame = try await receiveCOBSFrame(authenticated: sessionKey != nil)
        return try PPCMessageBlock.decode(frame, more: false)
    }

    /// Send an ``AppleEvent`` over an established Mac OS 9.2.2 `eppc://` v0 session using the
    /// authentic Classic PPC wire format (`12-byte PPCWrite header [eventClass, eventID, 0]` +
    /// `36-byte HighLevelEventMsg` + Classic wire `'aevt'` body + chained 20-byte Mac OS 9 MAC)
    /// and optionally decode the reply.
    ///
    /// When `expectReply` is `true`, attaches `keyTimeoutAttr` (`'timo'`, `3600` ticks = 60 s)
    /// if neither `'timo'` nor `'repq'` is present (`PACK 8 AevtMgr` `FUN_000047fe` / `FUN_00005d40`).
    public func sendAppleEvent(
        _ event: AppleEvent,
        expectReply: Bool = true,
        throwOnReplyError: Bool = false,
        replyTimeout: Duration = .seconds(30)
    ) async throws -> AppleEvent? {
        let returnID = event.returnID == 0 ? allocateReturnID() : event.returnID
        var attributes = event.attributes
        // Mac OS 9.2.2 `PACK 8 AevtMgr` (`FUN_000047fe`, `FUN_00005d40`): `AEProcessAppleEvent`
        // suppresses `'aevt'`/`'ansr'` replies unless `'timo'` or `'repq'` is present before `';;;;'`.
        if expectReply,
           !attributes.contains(where: { $0.keyword == AEConstants.keyTimeoutAttr || $0.keyword == AEConstants.keyReplyRequestedAttr }) {
            attributes.append(AERecordField(keyword: AEConstants.keyTimeoutAttr, value: .int32(3600)))
        }
        let outgoing = AppleEvent(
            eventClass: event.eventClass,
            eventID: event.eventID,
            returnID: returnID,
            transactionID: event.transactionID,
            attributes: attributes,
            parameters: event.parameters
        )
        // Verified in Mac OS 9.2.2 PACK 8 AevtMgr FUN_000047fe @ 0x4a9a..0x4b30 & FUN_00005d40:
        // include 'inte'/'nevi' + 'timo' when expecting a reply and postingOptions = 0x5000.
        let payload = try AEDescCodec.encodeClassicPPCAppleEvent(
            outgoing,
            expectReply: expectReply,
            postingOptions: PPCConstants.postingReceiverIDIsTargetID
        )
        let block = PPCMessageBlock(
            blockCreator: outgoing.eventClass,
            blockType: outgoing.eventID,
            userData: 0,
            more: false,
            data: payload
        )
        try await writeBlock(block, stallTimeout: replyTimeout)

        guard expectReply else { return nil }
        var deadline = ContinuousClock.now + replyTimeout
        while true {
            let replyBlock = try await readBlockWithTimeout(max(.zero, deadline - .now))
            let replyEvent = try AEDescCodec.decodePPCAppleEventPayload(replyBlock.data)
            switch AppleEventReplyRole(of: replyEvent, awaiting: returnID) {
            case .resetsTimer:
                deadline = .now + replyTimeout
                continue
            case .unrelated:
                continue
            case .reply:
                break
            }
            if throwOnReplyError, let errn = replyEvent.errorNumber, errn != 0 {
                throw PPCError.appleEventError(code: errn, message: replyEvent.errorString)
            }
            return replyEvent
        }
    }

    /// Read the next `eppc://` reply block bounded by `timeout`, closing the TCP connection and
    /// throwing ``PPCError/timedOut`` if the remote Classic Mac does not reply in time.
    private func readBlockWithTimeout(_ timeout: Duration) async throws -> PPCMessageBlock {
        try await withPPCDeadline(timeout, closesWhenCancelled: false, onTimeout: { await self.close() }) {
            try await self.readBlock()
        }
    }

    /// Close the TCP connection directly (`PPCEnd` / `OTCloseProvider`, `nlib -20987` `FUN_10002864`).
    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        await stream.close()
    }

    private func allocateReturnID() -> UInt16 {
        let id = nextReturnID
        nextReturnID = nextReturnID == UInt16.max ? 1 : nextReturnID &+ 1
        return id
    }

    // MARK: - Internal Wire Framing

    /// Symmetric 12-byte `'PPCT'` handshake (`nlib -20987` `FUN_10006c20` / `FUN_10006b54`):
    /// both client and server transmit `'PPCT' + BE32(0) + BE32(0)` and verify range overlap
    /// `peerMin <= myMax && myMin <= peerMax`.
    private func performHandshake() async throws {
        let local = EPPCHandshake.macOS9
        try await writeRaw(local.encode())
        let replyBytes = try await readExact(EPPCHandshake.wireSize)
        let peer = try EPPCHandshake.decode(replyBytes)
        guard local.negotiate(with: peer) != nil else {
            throw PPCError.protocolError(
                "Incompatible EPPC version range from peer (min=\(peer.minVersion), max=\(peer.maxVersion); local=0..0)"
            )
        }
    }

    /// COBS-ZPE frame transmission (`nlib -20987` `FUN_100029fc @ 0x10002ac8`):
    /// ALWAYS appends a 20-byte trailer before the `0x00` delimiter — 20 zero bytes prior to
    /// `'SAPT'`, or the chained 20-byte Mac OS 9 HMAC-SHA1 after `'SAPT'`.
    private func sendCOBSFrame(
        _ payload: Data, authenticated: Bool, stallTimeout: Duration = PPCConstants.phaseTimeout
    ) async throws {
        var wireBody = payload
        if authenticated, let key = sessionKey {
            let mac = PPCCrypto.eppcV0ChainedMAC(sessionKey: key, message: payload, previousDigest: sendChainMAC)
            sendChainMAC = mac
            wireBody.append(mac)
        } else {
            wireBody.append(contentsOf: repeatElement(UInt8(0), count: PPCConstants.eppcTrailerLength))
        }
        // In pieces, each with the whole time, so that a large event over a slow link is not cut off.
        var rest = COBSZPE.encodeFrame(wireBody)
        while !rest.isEmpty {
            let piece = Data(rest.prefix(16 * 1024))
            rest = rest.dropFirst(piece.count)
            try await withPPCDeadline(stallTimeout, onTimeout: { await self.close() }) { [stream] in
                try await stream.write(piece)
            }
        }
    }

    /// COBS-ZPE frame reception:
    /// - When `authenticated == true` (post-`'SAPT'`): ALWAYS requires and verifies the 20-byte
    ///   chained Mac OS 9 HMAC-SHA1 (`nlib -20987` `FUN_10002df0 @ 0x10002e90..0x10002fc0`,
    ///   identical in Mac OS X `AE.framework/Versions/A/Support/AEServer` once `fUseHMAC == 1`),
    ///   throwing ``PPCError/integrityCheckFailed`` (`networkErr = -925`) on truncation or mismatch.
    /// - When `authenticated == false` (pre-`'SAPT'`): accepts BOTH Mac OS 9.2.2 (`nlib -20987`
    ///   `FUN_100029fc @ 0x10002ac8`, which appends a 20-byte all-zero trailer to every frame) AND
    ///   Mac OS X `AEServer` (`0x100002272`: `fUseHMAC` at `+0x10c9` is `0` prior to `'SAPT'`, so
    ///   no 20-byte trailer is appended to `PortInfoRec[]`, `'LRSP'`, `'ACNT'`, or `'SAPT'`).
    private func receiveCOBSFrame(authenticated: Bool, isPortInfoList: Bool = false) async throws -> Data {
        let rawEncoded = try await readUntilZeroDelimiter()
        let decoded = try COBSZPE.decode(rawEncoded)
        if authenticated {
            guard decoded.count >= PPCConstants.eppcTrailerLength else {
                throw PPCError.integrityCheckFailed
            }
            let bodyCount = decoded.count - PPCConstants.eppcTrailerLength
            let body = Data(decoded.prefix(bodyCount))
            let trailer = Data(decoded.suffix(PPCConstants.eppcTrailerLength))

            if let key = sessionKey {
                let expectedMAC = PPCCrypto.eppcV0ChainedMAC(sessionKey: key, message: body, previousDigest: recvChainMAC)
                guard constantTimeEqual(trailer, expectedMAC) else {
                    throw PPCError.integrityCheckFailed
                }
                recvChainMAC = trailer
            }
            return body
        }

        // Unauthenticated (pre-'SAPT') framing: distinguish Mac OS 9.2.2 (+20 zero trailer) from
        // Mac OS X AEServer (0-byte trailer).
        if isPortInfoList {
            // PortInfoRec is 74 bytes and 74 does not divide 20, so the two formats are unambiguous
            // even when the final PortInfoRec ends with 20 zero-padded bytes.
            if decoded.count % PortInfoRec.wireSize == 0 {
                return decoded
            }
            if decoded.count >= PPCConstants.eppcTrailerLength,
               (decoded.count - PPCConstants.eppcTrailerLength) % PortInfoRec.wireSize == 0,
               decoded.suffix(PPCConstants.eppcTrailerLength).allSatisfy({ $0 == 0 }) {
                return Data(decoded.prefix(decoded.count - PPCConstants.eppcTrailerLength))
            }
            return decoded
        }

        // Pre-'SAPT' control replies ('LRSP' 6B, 'SAPT'/'SREJ'/'UREJ' 8B, 'ACNT' 12B) are all
        // strictly shorter than 20 bytes without a trailer; strip the 20-byte zero trailer when present.
        if decoded.count >= PPCConstants.eppcTrailerLength,
           decoded.suffix(PPCConstants.eppcTrailerLength).allSatisfy({ $0 == 0 }) {
            return Data(decoded.prefix(decoded.count - PPCConstants.eppcTrailerLength))
        }
        return decoded
    }

    private func writeRaw(_ data: Data) async throws {
        try await stream.write(data)
    }

    private func nextInboundChunk() async throws -> Data? {
        try await stream.read()
    }

    private func readExact(_ count: Int) async throws -> Data {
        while true {
            if let bytes = frameReader.takeExact(count) { return bytes }
            guard let chunk = try await nextInboundChunk() else {
                throw PPCError.sessionClosed
            }
            try frameReader.append(chunk)
        }
    }

    private func readUntilZeroDelimiter() async throws -> Data {
        while true {
            if let frame = frameReader.takeFrame() { return frame }
            guard let chunk = try await nextInboundChunk() else {
                throw PPCError.sessionClosed
            }
            try frameReader.append(chunk)
        }
    }
}

/// Reassembly buffer for the `eppc://` byte stream, shared by ``EPPCClient`` and ``EPPCResponder``:
/// the fixed-size `'PPCT'` handshake followed by `0x00`-delimited COBS-ZPE frames
/// (`docs/reverse-engineering/04-ppc-eppc.md` §2; `nlib -20987` `FUN_1000bf9c`/`c10c`).
///
/// The wire format has no length field, so the buffer is bounded by
/// ``PPCConstants/maxInboundMessageBytes``, and bytes already searched for the delimiter are not
/// searched again (otherwise a slow trickle costs quadratic time).
internal struct EPPCFrameReader {
    private var buffer = Data()
    /// Number of leading bytes in `buffer` known to contain no `0x00` delimiter.
    private var scannedCount = 0

    /// Appends received bytes, throwing ``PPCError/protocolError(_:)`` past the size limit.
    mutating func append(_ chunk: Data) throws {
        guard buffer.count + chunk.count <= PPCConstants.maxInboundMessageBytes else {
            throw PPCError.protocolError("EPPC frame exceeds \(PPCConstants.maxInboundMessageBytes) bytes")
        }
        buffer.append(chunk)
    }

    /// Removes and returns exactly `count` bytes, or `nil` if fewer are buffered.
    mutating func takeExact(_ count: Int) -> Data? {
        guard buffer.count >= count else { return nil }
        let result = Data(buffer.prefix(count))
        buffer = Data(buffer.dropFirst(count))
        scannedCount = 0
        return result
    }

    /// Removes and returns the next frame without its `0x00` delimiter, or `nil` if incomplete.
    mutating func takeFrame() -> Data? {
        let searchStart = buffer.startIndex + scannedCount
        guard let zeroIndex = buffer[searchStart...].firstIndex(of: 0x00) else {
            scannedCount = buffer.count
            return nil
        }
        let frame = Data(buffer[buffer.startIndex..<zeroIndex])
        buffer = Data(buffer[(zeroIndex + 1)...])
        scannedCount = 0
        return frame
    }
}
