// A2BootServer.swift
// NetBootServer
//
// AppleTalk NBP + ATP boot responder (`a2boot`) for diskless Apple IIgs and Apple IIe
// Workstation Card network booting.
//
// Authoritative Specifications & Verified References:
// - *Inside AppleTalk, Second Edition* (1990), Chapter 7: Name Binding Protocol
//   (pp. 7-4–7-17; aliases & unique per-socket enumerators pp. 7-6, 7-9; NIS socket 2 p. 7-7;
//   `LkUp`/`LkUp-Reply`/`FwdReq` Figs. 7-1 & 7-2 pp. 7-14–7-17)
// - *Inside AppleTalk, Second Edition* (1990), Chapter 8: Zone Information Protocol
//   (p. 8-14 `GetNetInfo` local zone; p. 8-20 router-forwarded `FwdReq` reply routing)
// - *Inside AppleTalk, Second Edition* (1990), Chapter 9: AppleTalk Transaction Protocol
//   (pp. 9-3–9-28; ALO p. 9-5; XO RspCB caching & TRel release timer pp. 9-6–9-8, 9-15,
//   9-21–9-25; max 578B ATP data p. 9-9; Fig. 9-7 p. 9-14)
// - Netatalk `contrib/a2boot/a2boot.c` & Apple //e Workstation Card `NetBoot_LC.s`
//   (Michael Guidero): NBP types `"Apple //gs"`, `"Apple //e Boot"`, `"ProDOS16 Image"`,
//   ATP User Bytes `[kind, blkLo, blkHi, 0]` -> `[status(0=OK/1=EOF), 0, 0, 0]` + 512B block.

#if !os(WASI)

public import Foundation
public import AppleTalkCore
import Logging

private let a2BootLogger = Logger(label: "com.codebutler.aftertalk.a2boot")

// MARK: - a2boot AppleTalk Boot Responder Actor

/// AppleTalk NBP + ATP diskless boot responder (`a2boot`) for Apple IIgs (ROM 01/03)
/// and Apple IIe Workstation Card / Mac LC //e Card clients.
///
/// Implements both ATP transaction modes per *Inside AppleTalk, Second Edition* Ch. 9:
/// - **At-Least-Once (ALO, `XO = 0`, p. 9-5)**: standard mode used by Apple //e Workstation Card
///   (`NetBoot_LC.s`: `ATP flags = $00`), answering every `TReq` with a 512-byte `TResp`
///   (`0x90`, `EOM = 1`, `seq = 0`).
/// - **Exactly-Once (XO, `XO = 1`, pp. 9-6–9-8, 9-15, 9-24–9-25)**: caches each `TResp` in an
///   in-memory `RspCB` table keyed by `(requesterAddress, TID)` for the client's `TRel` timer
///   (`30 s`–`8 min`), replays cached responses on duplicate `TReq` without double-counting,
///   and releases the entry upon `TRel` (`0xC0`).
public actor A2BootServer {
    /// Tracks an in-progress multi-block boot stage download for a single client so activity
    /// logging summarizes each stage cleanly rather than emitting hundreds of per-block rows.
    private struct ClientStageKey: Hashable {
        let clientAddress: String
        let kind: A2BootFileKind
    }

    private struct ClientStageProgress {
        var blocksServed: UInt32
        var bytesServed: UInt64
        var startedAt: Date
    }

    private static let maxRecentActivity = 50
    /// Most boot stages tracked at once. A client that stops mid-stage never ends its entry.
    private static let maxActiveStages = 256

    /// Server configuration provided at initialization.
    public let configuration: A2BootConfiguration
    private let link: AppleTalkServerLink
    private let interfaceName: String
    private let clock: @Sendable () -> Date
    private let onEvent: (@Sendable (A2BootServerEvent) async -> Void)?

    private var store: A2BootBlockStore
    private var socket: (any AppleTalkServerSocket)?

    private var readerTask: Task<Void, Never>?
    private var responder = ATPResponder()
    private var activeStages: [ClientStageKey: ClientStageProgress] = [:]

    private var nextActivityID: UInt64 = 1
    private var blocksServed: UInt64 = 0
    private var bytesServed: UInt64 = 0
    private var completedBoots: UInt64 = 0
    private var invalidRequests: UInt64 = 0
    private var recentActivity: [A2BootActivityRecord] = []

    /// Create an `a2boot` server on a node that is running already.
    public init(
        node: any AppleTalkSocketSource,
        configuration: A2BootConfiguration = A2BootConfiguration(),
        preloadedStore: A2BootBlockStore? = nil,
        clock: (@Sendable () -> Date)? = nil,
        onEvent: (@Sendable (A2BootServerEvent) async -> Void)? = nil
    ) {
        self.link = .shared(node)
        self.interfaceName = "node"
        self.configuration = configuration
        self.store = preloadedStore ?? A2BootBlockStore.load(
            fromDirectory: configuration.bootDirectory,
            proDOS16BootBlocksOverride: configuration.proDOS16BootBlocksPath,
            appleIIeBootBlocksOverride: configuration.appleIIeBootBlocksPath,
            proDOS16ImageOverride: configuration.proDOS16ImagePath
        )
        self.clock = clock ?? { Date() }
        self.onEvent = onEvent
    }

    /// Create an `a2boot` server on a transport that nothing else reads from, or on a bound socket.
    public init(
        io: any AppleTalkDatagramIO,
        interface: String,
        localAddress: AppleTalkAddress? = nil,
        ownsIO: Bool = true,
        configuration: A2BootConfiguration = A2BootConfiguration(),
        preloadedStore: A2BootBlockStore? = nil,
        clock: (@Sendable () -> Date)? = nil,
        onEvent: (@Sendable (A2BootServerEvent) async -> Void)? = nil
    ) {
        self.link = AppleTalkServerLink(io: io, interface: interface, address: localAddress, ownsIO: ownsIO)
        self.interfaceName = interface
        self.configuration = configuration
        self.store = preloadedStore ?? A2BootBlockStore.load(
            fromDirectory: configuration.bootDirectory,
            proDOS16BootBlocksOverride: configuration.proDOS16BootBlocksPath,
            appleIIeBootBlocksOverride: configuration.appleIIeBootBlocksPath,
            proDOS16ImageOverride: configuration.proDOS16ImagePath
        )
        self.clock = clock ?? { Date() }
        self.onEvent = onEvent
    }

    /// Bound AppleTalk internet socket address while running, or `nil` when stopped. It changes when
    /// the transport learns its network number from a router.
    public var listeningAddress: AppleTalkAddress? { socket?.boundAddress }

    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0

    /// Start the `a2boot` responder, bind its ATP socket (default socket `3`), register NBP
    /// entities (`"Apple //gs"`, `"Apple //e Boot"`, `"ProDOS16 Image"` for loaded files),
    /// and begin answering Apple II boot-block ATP requests.
    @discardableResult
    public func start() async throws -> AppleTalkAddress {
        if let socket { return socket.boundAddress }
        guard !isStarting else { throw CancellationError() }
        isStarting = true
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        defer {
            if lifecycleGeneration == gen {
                isStarting = false
            }
        }

        let socket = try await link.open(socket: configuration.socket ?? A2BootConstants.defaultSocket)
        guard lifecycleGeneration == gen else {
            // `stop()` came meanwhile and has closed what this server owns.
            await socket.close()
            throw CancellationError()
        }
        do {
            try registerNames(on: socket)
        } catch {
            await link.close(socket)
            throw error
        }
        self.socket = socket
        readerTask = Task { [weak self] in
            // Ends when the socket closes.
            while !Task.isCancelled, let datagram = try? await socket.readDDP() {
                await self?.handleIncomingDatagram(datagram)
            }
        }

        let bound = socket.boundAddress
        let types = store.registeredNBPTypes
        let boundStr = "\(bound.network).\(bound.node).\(bound.socket)"
        a2BootLogger.info(
            "A2BootServer '\(configuration.serverName)' listening on \(boundStr) advertising [\(types.joined(separator: ", "))]"
        )
        await onEvent?(.started(address: boundStr, interface: interfaceName, registeredTypes: types))
        return bound
    }

    /// Stop the `a2boot` responder, clear XO RspCB cache, and release the socket.
    public func stop() async {
        lifecycleGeneration &+= 1
        isStarting = false
        let open = socket
        socket = nil
        readerTask?.cancel()
        readerTask = nil
        responder.removeAll()
        activeStages.removeAll()
        await link.close(open)
        guard open != nil else { return }
        await onEvent?(.stopped)
    }

    /// Registers one name per loaded boot file (`"Apple //gs"`, `"Apple //e Boot"`, `"ProDOS16 Image"`),
    /// and removes those of files that are gone.
    private func registerNames(on socket: any AppleTalkServerSocket) throws {
        let object = NBPNameMatcher.fitted(configuration.serverName)
        try socket.replaceNBPNames(store.registeredNBPTypes.map {
            NBPName(object: object, type: $0, zone: configuration.zone)
        })
    }

    /// Reload Stage 0–2 boot files from disk and update the registered names.
    @discardableResult
    public func reloadBootFiles() -> [A2BootFileInfo] {
        let refreshed = A2BootBlockStore.load(
            fromDirectory: configuration.bootDirectory,
            proDOS16BootBlocksOverride: configuration.proDOS16BootBlocksPath,
            appleIIeBootBlocksOverride: configuration.appleIIeBootBlocksPath,
            proDOS16ImageOverride: configuration.proDOS16ImagePath
        )
        self.store = refreshed

        if let socket { try? registerNames(on: socket) }
        return refreshed.metadata
    }

    /// Return a live status snapshot of the `a2boot` responder.
    public func snapshot(afpRunning: Bool = false, afpConnectedClients: Int = 0) -> A2BootServerSnapshot {
        let boundStr = (socket?.boundAddress).map { "\($0.network).\($0.node).\($0.socket)" }
        return A2BootServerSnapshot(
            isRunning: socket != nil,
            serverName: configuration.serverName,
            zone: configuration.zone.isEmpty ? "*" : configuration.zone,
            interface: interfaceName,
            boundAddress: boundStr,
            registeredNBPTypes: store.registeredNBPTypes,
            bootFiles: store.metadata,
            blocksServed: blocksServed,
            bytesServed: bytesServed,
            completedBoots: completedBoots,
            invalidRequests: invalidRequests,
            afpRunning: afpRunning,
            afpConnectedClients: afpConnectedClients,
            recentActivity: recentActivity
        )
    }

    // MARK: - Receive Loop

    private func handleIncomingDatagram(_ datagram: AppleTalkDatagram) async {
        if socket != nil, datagram.protocolType == DDPConstants.protocolATP {
            await handleATPDatagram(datagram)
        }
    }

    // MARK: - ATP Transaction Handling (Inside AppleTalk Ch. 9)

    /// Handle an incoming ATP `TReq` or `TRel` packet for Apple II boot-block delivery.
    private func handleATPDatagram(_ datagram: AppleTalkDatagram) async {
        let transaction: ATPRequest
        switch responder.receive(datagram) {
        case .request(let new):
            transaction = new
        case .repeated(let old, packets: let packets):
            // Ch. 9 p. 9-24: answered from the kept reply, without doing the work again.
            await sendReply(packets, to: old)
            return
        case nil:
            return
        }
        let requester = transaction.requester
        let now = clock()

        let request = A2BootRequest(atp: transaction.packet)
        let response = store.handle(request: request)
        let clientAddrStr = "\(requester.network).\(requester.node).\(requester.socket)"

        switch response {
        case .block:
            blocksServed += 1
            bytesServed += UInt64(A2BootConstants.blockSize)
            if let kind = request.kind {
                let stageKey = ClientStageKey(clientAddress: clientAddrStr, kind: kind)
                var prog = activeStages[stageKey] ?? ClientStageProgress(blocksServed: 0, bytesServed: 0, startedAt: now)
                if activeStages[stageKey] == nil, activeStages.count >= Self.maxActiveStages,
                   let oldest = activeStages.min(by: { $0.value.startedAt < $1.value.startedAt }) {
                    activeStages.removeValue(forKey: oldest.key)
                }
                if request.blockNumber == 0 {
                    prog = ClientStageProgress(blocksServed: 1, bytesServed: UInt64(A2BootConstants.blockSize), startedAt: now)
                    activeStages[stageKey] = prog
                    let rec = A2BootActivityRecord(
                        id: nextActivityID,
                        timestamp: now,
                        clientAddress: clientAddrStr,
                        kind: kind,
                        stageLabel: kind.stageLabel,
                        blocksServed: 1,
                        bytesServed: UInt64(A2BootConstants.blockSize),
                        completed: false,
                        detail: "Started \(kind.displayName)"
                    )
                    nextActivityID += 1
                    recordActivity(rec)
                    await onEvent?(.stageActivity(rec))
                } else {
                    prog.blocksServed &+= 1
                    prog.bytesServed &+= UInt64(A2BootConstants.blockSize)
                    activeStages[stageKey] = prog
                }
            }

        case .eof(let partial):
            if !partial.isEmpty {
                blocksServed += 1
                bytesServed += UInt64(partial.count)
            }
            if let kind = request.kind {
                let stageKey = ClientStageKey(clientAddress: clientAddrStr, kind: kind)
                var prog = activeStages.removeValue(forKey: stageKey)
                    ?? ClientStageProgress(blocksServed: 0, bytesServed: 0, startedAt: now)
                if !partial.isEmpty {
                    prog.blocksServed &+= 1
                    prog.bytesServed &+= UInt64(partial.count)
                }
                let servedAny = prog.blocksServed > 0
                if servedAny {
                    completedBoots += 1
                }
                let detail = servedAny
                    ? "\(kind.displayName) (\(prog.blocksServed) blk, \(prog.bytesServed) B)"
                    : "EOF \(kind.displayName) (block \(request.blockNumber))"
                let rec = A2BootActivityRecord(
                    id: nextActivityID,
                    timestamp: now,
                    clientAddress: clientAddrStr,
                    kind: kind,
                    stageLabel: kind.stageLabel,
                    blocksServed: prog.blocksServed,
                    bytesServed: prog.bytesServed,
                    completed: servedAny,
                    detail: detail
                )
                nextActivityID += 1
                recordActivity(rec)
                a2BootLogger.info("a2boot \(clientAddrStr): \(detail)")
                await onEvent?(.stageActivity(rec))
            }

        case .badRequest:
            invalidRequests += 1
            let rec = A2BootActivityRecord(
                id: nextActivityID,
                timestamp: now,
                clientAddress: clientAddrStr,
                kind: nil,
                stageLabel: "Invalid (0x\(String(request.rawKindByte, radix: 16, uppercase: true)))",
                blocksServed: 0,
                bytesServed: 0,
                completed: false,
                detail: "Rejected unknown boot type 0x\(String(request.rawKindByte, radix: 16, uppercase: true))"
            )
            nextActivityID += 1
            recordActivity(rec)
            a2BootLogger.warning("a2boot invalid boot type 0x\(String(request.rawKindByte, radix: 16)) from \(clientAddrStr)")
            await onEvent?(.invalidRequest(rawKindByte: request.rawKindByte, clientAddress: clientAddrStr))
        }

        // Single-packet 512B ATP TResp with seq=0 and EOM=1 (Inside AppleTalk Ch. 9 pp. 9-10, 9-15;
        // Netatalk `a2boot.c`: `atp_sresiovcnt = 1`, `iov_len = 4 + 512`).
        let packet = response.encodeATPPacket(transactionID: transaction.packet.transactionID)
        await sendReply(responder.reply(to: transaction, packets: [packet]), to: transaction)
    }

    /// Send an answer to the socket that asked.
    private func sendReply(_ packets: [Data], to transaction: ATPRequest) async {
        guard let socket else { return }
        try? await socket.sendReply(
            packets,
            to: transaction.requester,
            from: socket.boundAddress.socket,
            protocolType: DDPConstants.protocolATP,
            replyingTo: transaction.linkSource
        )
    }

    private func recordActivity(_ record: A2BootActivityRecord) {
        recentActivity.insert(record, at: 0)
        if recentActivity.count > Self.maxRecentActivity {
            recentActivity.removeLast(recentActivity.count - Self.maxRecentActivity)
        }
    }
}

// MARK: - Lightweight a2boot ATP Client (Loopback Verification & Diagnostics)

/// Errors thrown by ``A2BootClient``.
public enum A2BootClientError: Error, LocalizedError, Equatable, Sendable {
    case timeout
    case malformedResponse
    case maxBlocksExceeded(UInt16)

    public var errorDescription: String? {
        switch self {
        case .timeout:
            return "Timed out waiting for an a2boot ATP response."
        case .malformedResponse:
            return "Received a malformed a2boot ATP response."
        case .maxBlocksExceeded(let limit):
            return "a2boot download exceeded safety limit of \(limit) blocks without receiving EOF."
        }
    }
}

/// Lightweight Apple II `a2boot` ATP client mirroring the Apple //e Workstation Card (`NetBoot_LC.s`)
/// and Apple IIgs ROM Stage 0–2 boot block fetcher for loopback testing and diagnostics.
public enum A2BootClient {
    /// Fetch a single 512-byte boot block from `server` over ATP (`TReq` -> `TResp`, optional `TRel` for XO).
    public static func fetchBlock(
        io: any AppleTalkDatagramIO,
        localSocket: UInt8,
        server: AppleTalkAddress,
        kind: A2BootFileKind,
        blockNumber: UInt16,
        transactionID: UInt16,
        exactlyOnce: Bool = false,
        timeout: Duration = .seconds(2)
    ) async throws -> (isEOF: Bool, data: Data, header: ATPHeader) {
        let req = A2BootRequest(kind: kind, blockNumber: blockNumber)
        let pkt = req.encodeATPPacket(transactionID: transactionID, exactlyOnce: exactlyOnce, bitmap: 0x01)
        let answer: ATPHeader
        do {
            answer = try await io.atpRequest(pkt, to: server, from: localSocket, timeout: timeout)
        } catch ATPRequesterError.timeout {
            throw A2BootClientError.timeout
        }
        return (A2BootResponse.isEOF(answer), answer.payload, answer)
    }

    /// Download an entire Apple II boot stage file (`ProDOS16 Boot Blocks`, `Apple //e Boot Blocks`,
    /// or `ProDOS16 Image`) starting at block 0 until the server returns `statusEOF` (`0x01`),
    /// matching `NetBoot_LC.s` `ATPBoot`.
    public static func fetchFile(
        io: any AppleTalkDatagramIO,
        localSocket: UInt8,
        server: AppleTalkAddress,
        kind: A2BootFileKind,
        exactlyOnce: Bool = false,
        maxBlocks: UInt16 = 2048,
        timeout: Duration = .seconds(2)
    ) async throws -> (data: Data, blocksReceived: UInt16) {
        var assembled = Data()
        var block: UInt16 = 0
        var tid: UInt16 = 1

        while block < maxBlocks {
            let reply = try await fetchBlock(
                io: io,
                localSocket: localSocket,
                server: server,
                kind: kind,
                blockNumber: block,
                transactionID: tid,
                exactlyOnce: exactlyOnce,
                timeout: timeout
            )
            tid &+= 1
            if reply.isEOF {
                return (assembled, block)
            }
            assembled.append(reply.data)
            block &+= 1
        }
        throw A2BootClientError.maxBlocksExceeded(maxBlocks)
    }
}
#endif
