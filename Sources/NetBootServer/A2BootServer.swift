// A2BootServer.swift
// NetBootServer
//
// AppleTalk NBP + ATP boot responder (`a2boot`) for diskless Apple IIgs and Apple IIe
// Workstation Card network booting, plus a shared AppleTalk datagram socket multiplexer
// so `A2BootServer` (socket 3) and paired `AFPServerCore` (socket 250, AFP 1.1/2.0 +
// ProDOS metadata + `HasConfigInfo`) share one AppleTalk node and underlying transport
// (EtherTalk, LToUDP, TashTalk LocalTalk serial, AURP, or macOS XPC helper).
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

// MARK: - Transport Factory (Shared Across CLI, MCP, and Coordinator)

/// Opens the appropriate `AppleTalkDatagramIO` transport for an AppleTalk interface specification
/// (`"en0"`, `"vmenet0"`, `"ltoudp[:group[:port]]"`, `"tashtalk:/dev/..."`, `"aurp:..."`).
public enum A2BootTransportFactory {
    /// Normalize an interface spec and construct the matching `AppleTalkDatagramIO` instance.
    public static func makeDatagramIO(for interface: String) -> (io: any AppleTalkDatagramIO, interfaceSpec: String) {
        let trimmed = interface.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()

        if TashTalkConstants.isTashTalkInterface(trimmed),
           let devPath = TashTalkConstants.parseSpec(trimmed) {
            let spec = TashTalkConstants.interfaceString(device: devPath)
            return (TashTalkService(devicePath: devPath), spec)
        }
        if lower == "ltoudp" || lower.hasPrefix(LToUDPConstants.interfacePrefix) {
            let parsed = lower == "ltoudp" ? nil : LToUDPConstants.parseSpec(trimmed)
            let group = parsed?.group ?? LToUDPConstants.defaultMulticastGroup
            let port = parsed?.port ?? LToUDPConstants.defaultPort
            let spec = LToUDPConstants.interfaceString(group: group, port: port)
            return (LToUDPService(group: group, port: port), spec)
        }
        if lower.hasPrefix(AURPConstants.interfacePrefix),
           let parsed = AURPConstants.parseSpec(trimmed) {
            let spec = AURPConstants.interfaceString(
                peerHost: parsed.peerHost,
                peerPort: parsed.peerPort,
                localPort: parsed.localPort
            )
            return (
                AURPTunnelService(
                    peerHost: parsed.peerHost,
                    peerPort: parsed.peerPort,
                    localPort: parsed.localPort
                ),
                spec
            )
        }

        #if os(macOS)
        let defaultIface = "en0"
        #else
        let defaultIface = "eth0"
        #endif
        let effective = trimmed.isEmpty ? defaultIface : trimmed
        return (LocalAppleTalkService(), effective)
    }
}

// MARK: - Shared AppleTalk Datagram Multiplexer (Single Node for a2boot + AFPServer)

/// Multiplexes multiple AppleTalk DDP sockets and a unified NBP Names Information Socket
/// (NIS, socket 2) over a single underlying `AppleTalkDatagramIO` transport.
///
/// Essential for LocalTalk serial (`TashTalkService`) and single-node Apple II NetBoot setups
/// where both `A2BootServer` (DDP socket 3, advertising `"Apple //gs"`, `"Apple //e Boot"`,
/// `"ProDOS16 Image"`) and `AFPServerCore` (DDP socket 250, advertising `"AFPServer"`) MUST
/// share one AppleTalk node address and one hardware/multicast handle.
///
/// Spec citations:
/// - *Inside AppleTalk, 2nd Ed.* Ch. 4 (DDP socket demultiplexing p. 4-5)
/// - *Inside AppleTalk, 2nd Ed.* Ch. 7 (NIS socket 2 p. 7-7, aliases & unique per-socket
///   enumerators pp. 7-6, 7-9, `LkUp`/`FwdReq`/`LkUp-Reply` Figs. 7-1 & 7-2 pp. 7-14–7-17)
/// - *Inside AppleTalk, 2nd Ed.* Ch. 8 (`GetNetInfo` local zone p. 8-14, `FwdReq` reply routing p. 8-20)
public actor AppleTalkDatagramMultiplexer {
    /// Registered NBP entity entry bound to a specific child DDP socket.
    fileprivate struct RegisteredEntity: Equatable {
        let socket: UInt8
        let enumerator: UInt8
        let object: String
        let type: String
        let zone: String
    }

    /// Thread-safe synchronous NBP registry accessible from child socket `registerNBPName`.
    fileprivate final class NameRegistry: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [RegisteredEntity] = []

        func register(socket: UInt8, object: String, type: String, zone: String) {
            lock.lock()
            defer { lock.unlock() }
            if entries.contains(where: {
                $0.socket == socket
                    && $0.object.caseInsensitiveCompare(object) == .orderedSame
                    && $0.type.caseInsensitiveCompare(type) == .orderedSame
                    && $0.zone.caseInsensitiveCompare(zone) == .orderedSame
            }) {
                return
            }
            // Assign the lowest unused per-socket enumerator (0...255, Inside AppleTalk Ch. 7 p. 7-9).
            let usedEnums = Set(entries.filter { $0.socket == socket }.map(\.enumerator))
            var nextEnum: UInt8 = 0
            while usedEnums.contains(nextEnum) && nextEnum < UInt8.max {
                nextEnum += 1
            }
            entries.append(RegisteredEntity(
                socket: socket,
                enumerator: nextEnum,
                object: object,
                type: type,
                zone: zone
            ))
        }

        func replaceAll(forSocket socket: UInt8, names: [(object: String, type: String, zone: String)]) {
            lock.lock()
            defer { lock.unlock() }
            entries.removeAll { $0.socket == socket }
            for (idx, item) in names.enumerated() {
                entries.append(RegisteredEntity(
                    socket: socket,
                    enumerator: UInt8(idx & 0xFF),
                    object: item.object,
                    type: item.type,
                    zone: item.zone
                ))
            }
        }

        func removeAll(forSocket socket: UInt8) {
            lock.lock()
            defer { lock.unlock() }
            entries.removeAll { $0.socket == socket }
        }

        func snapshot() -> [RegisteredEntity] {
            lock.lock()
            defer { lock.unlock() }
            return entries
        }
    }

    /// Virtual child socket conforming to `AppleTalkBoundSocketIO`, `AppleTalkSelfAddressingIO`,
    /// and `AppleTalkNameRegistering`, compatible with both `A2BootServer` and `ASPServer`/`AFPServerCore`.
    public final class ChildSocket: AppleTalkBoundSocketIO, AppleTalkSelfAddressingIO, AppleTalkNameRegistering, @unchecked Sendable {
        public let boundAddress: AppleTalkAddress
        public let isNonExtendedLocalTalk: Bool

        private let parent: AppleTalkDatagramMultiplexer
        private let registry: NameRegistry
        private let mailbox = DatagramMailbox()

        /// Non-blocking bounded FIFO mailbox for incoming DDP datagrams on this child socket.
        private actor DatagramMailbox {
            private let capacity = 256
            private var buffer: [AppleTalkDatagram] = []
            private var waiters: [CheckedContinuation<AppleTalkDatagram?, Never>] = []
            private var closed = false

            func push(_ datagram: AppleTalkDatagram) {
                guard !closed else { return }
                if !waiters.isEmpty {
                    let waiter = waiters.removeFirst()
                    waiter.resume(returning: datagram)
                    return
                }
                if buffer.count >= capacity {
                    buffer.removeFirst()
                }
                buffer.append(datagram)
            }

            func pop() async -> AppleTalkDatagram? {
                if !buffer.isEmpty {
                    return buffer.removeFirst()
                }
                guard !closed else { return nil }
                return await withCheckedContinuation { cont in
                    if !buffer.isEmpty {
                        cont.resume(returning: buffer.removeFirst())
                    } else if closed {
                        cont.resume(returning: nil)
                    } else {
                        waiters.append(cont)
                    }
                }
            }

            func finish() {
                closed = true
                let pending = waiters
                waiters.removeAll()
                for w in pending {
                    w.resume(returning: nil)
                }
            }
        }

        fileprivate init(
            parent: AppleTalkDatagramMultiplexer,
            registry: NameRegistry,
            address: AppleTalkAddress,
            isNonExtendedLocalTalk: Bool
        ) {
            self.parent = parent
            self.registry = registry
            self.boundAddress = address
            self.isNonExtendedLocalTalk = isNonExtendedLocalTalk
        }

        fileprivate func enqueue(_ datagram: AppleTalkDatagram) async {
            await mailbox.push(datagram)
        }

        fileprivate func finishStream() async {
            await mailbox.finish()
        }

        public func open(interface: String, promiscuous: Bool) async throws {
            // Underlying transport is already opened and addressed by the parent multiplexer.
            _ = (interface, promiscuous)
        }

        public func setLocalAddress(network: UInt16, node: UInt8) async throws {
            // Node address is owned by the parent multiplexer.
            _ = (network, node)
        }

        public func acquiredLocalAddress() async -> AppleTalkAddress? {
            boundAddress
        }

        public func sendDDP(
            destination: AppleTalkAddress,
            sourceSocket: UInt8,
            protocolType: UInt8,
            payload: Data
        ) async throws {
            let effectiveSrc = sourceSocket == 0 ? boundAddress.socket : sourceSocket
            try await parent.sendFromChild(
                destination: destination,
                sourceSocket: effectiveSrc,
                protocolType: protocolType,
                payload: payload
            )
        }

        public func sendDDPBatch(
            destination: AppleTalkAddress,
            sourceSocket: UInt8,
            protocolType: UInt8,
            payloads: [Data]
        ) async throws {
            let effectiveSrc = sourceSocket == 0 ? boundAddress.socket : sourceSocket
            try await parent.sendBatchFromChild(
                destination: destination,
                sourceSocket: effectiveSrc,
                protocolType: protocolType,
                payloads: payloads
            )
        }

        public func sendDDP(
            destination: AppleTalkAddress,
            sourceSocket: UInt8,
            protocolType: UInt8,
            payload: Data,
            replyingTo mac: [UInt8]
        ) async throws {
            let effectiveSrc = sourceSocket == 0 ? boundAddress.socket : sourceSocket
            try await parent.sendFromChild(
                destination: destination,
                sourceSocket: effectiveSrc,
                protocolType: protocolType,
                payload: payload,
                replyingTo: mac
            )
        }

        public func readDDP() async throws -> AppleTalkDatagram? {
            guard let datagram = await mailbox.pop() else {
                throw AppleTalkIOError.deviceClosed
            }
            return datagram
        }

        public func close() async {
            await mailbox.finish()
            registry.removeAll(forSocket: boundAddress.socket)
            await parent.detachSocket(boundAddress.socket)
        }

        public func registerNBPName(object: String, type: String, zone: String) throws {
            let fittedObj = NBPNameMatcher.fitted(object)
            let fittedType = NBPNameMatcher.fitted(type)
            let fittedZone = NBPNameMatcher.fitted(zone.isEmpty ? "*" : zone)
            guard !fittedObj.isEmpty, !fittedType.isEmpty, !fittedZone.isEmpty else {
                throw AppleTalkNodeError.invalidName
            }
            registry.register(socket: boundAddress.socket, object: fittedObj, type: fittedType, zone: fittedZone)
        }

        /// Replace all NBP registrations owned by this socket (used when `a2boot` reloads boot files).
        public func replaceNBPNames(_ names: [(object: String, type: String, zone: String)]) {
            let fitted = names.map {
                (
                    object: NBPNameMatcher.fitted($0.object),
                    type: NBPNameMatcher.fitted($0.type),
                    zone: NBPNameMatcher.fitted($0.zone.isEmpty ? "*" : $0.zone)
                )
            }
            registry.replaceAll(forSocket: boundAddress.socket, names: fitted)
        }
    }

    private let io: any AppleTalkDatagramIO
    private let interface: String
    private let ownsIO: Bool
    private let preferredAddress: AppleTalkAddress?
    private let registry = NameRegistry()

    private var nodeAddress: AppleTalkAddress?
    private var learnedLocalZone: String?
    private var sockets: [UInt8: ChildSocket] = [:]
    private var pumpTask: Task<Void, Never>?
    private var isRunning = false

    public init(
        io: any AppleTalkDatagramIO,
        interface: String,
        preferredAddress: AppleTalkAddress? = nil,
        ownsIO: Bool = true
    ) {
        self.io = io
        self.interface = interface
        self.preferredAddress = preferredAddress
        self.ownsIO = ownsIO
    }

    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0

    /// Start the underlying AppleTalk transport, acquire a node address once, and begin
    /// routing incoming DDP datagrams and answering NBP NIS lookups on socket 2.
    @discardableResult
    public func start() async throws -> AppleTalkAddress {
        if let existing = nodeAddress, isRunning {
            return existing
        }
        guard !isStarting else { throw AppleTalkNodeError.closed }
        isStarting = true
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        defer {
            if lifecycleGeneration == gen {
                isStarting = false
            }
        }

        if ownsIO {
            try await io.open(interface: interface, promiscuous: true)
        }
        guard lifecycleGeneration == gen else {
            if ownsIO { await io.close() }
            throw CancellationError()
        }

        let acquired: AppleTalkAddress
        if let preferred = preferredAddress {
            try await io.setLocalAddress(network: preferred.network, node: preferred.node)
            acquired = preferred
        } else if let selfAddr = io as? any AppleTalkSelfAddressingIO,
                  let resolved = await selfAddr.acquiredLocalAddress() {
            acquired = resolved
        } else {
            let (addr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                interface: interface,
                io: io,
                replySocket: 0x21,
                fetchZoneList: false,
                probeTimeout: .milliseconds(350)
            )
            acquired = addr
            self.learnedLocalZone = discovery.myZone
        }
        guard lifecycleGeneration == gen else {
            if ownsIO { await io.close() }
            throw CancellationError()
        }

        self.nodeAddress = acquired
        self.isRunning = true
        self.pumpTask = Task { [weak self] in
            guard let self else { return }
            await self.runPump()
        }
        return acquired
    }

    /// Open a virtual bound DDP socket on this shared AppleTalk node.
    public func openSocket(_ socketNumber: UInt8) throws -> ChildSocket {
        guard let base = nodeAddress, isRunning else {
            throw AppleTalkNodeError.closed
        }
        guard socketNumber != 0, socketNumber != 255, socketNumber != NBPConstants.nisSocket else {
            throw AppleTalkNodeError.invalidSocket(socketNumber)
        }
        guard sockets[socketNumber] == nil else {
            throw AppleTalkNodeError.socketInUse(socketNumber)
        }
        let child = ChildSocket(
            parent: self,
            registry: registry,
            address: AppleTalkAddress(network: base.network, node: base.node, socket: socketNumber),
            isNonExtendedLocalTalk: io.isNonExtendedLocalTalk
        )
        sockets[socketNumber] = child
        return child
    }

    /// Stop the receive pump, detach all child sockets, and close the underlying transport if owned.
    public func stop() async {
        lifecycleGeneration &+= 1
        isStarting = false
        isRunning = false
        pumpTask?.cancel()
        pumpTask = nil
        let attached = Array(sockets.values)
        sockets.removeAll()
        for child in attached {
            registry.removeAll(forSocket: child.boundAddress.socket)
            await child.finishStream()
        }
        if ownsIO {
            await io.close()
        }
        nodeAddress = nil
    }

    fileprivate func detachSocket(_ socketNumber: UInt8) {
        sockets.removeValue(forKey: socketNumber)
    }

    fileprivate func sendFromChild(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data,
        replyingTo mac: [UInt8]? = nil
    ) async throws {
        if let mac, let local = io as? LocalAppleTalkService {
            try await local.sendDDP(
                destination: destination,
                sourceSocket: sourceSocket,
                protocolType: protocolType,
                payload: payload,
                replyingTo: mac
            )
        } else {
            try await io.sendDDP(
                destination: destination,
                sourceSocket: sourceSocket,
                protocolType: protocolType,
                payload: payload
            )
        }
    }

    fileprivate func sendBatchFromChild(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payloads: [Data]
    ) async throws {
        try await io.sendDDPBatch(
            destination: destination,
            sourceSocket: sourceSocket,
            protocolType: protocolType,
            payloads: payloads
        )
    }

    private func runPump() async {
        while !Task.isCancelled && isRunning {
            do {
                if let datagram = try await io.readDDP() {
                    await dispatch(datagram)
                } else {
                    try await Task.sleep(for: .milliseconds(5))
                }
            } catch is CancellationError {
                break
            } catch AppleTalkIOError.deviceClosed {
                break
            } catch {
                if isRunning {
                    a2BootLogger.debug("AppleTalkDatagramMultiplexer read error: \(error)")
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
        }
    }

    private func dispatch(_ datagram: AppleTalkDatagram) async {
        guard let addr = nodeAddress else { return }

        // Accept unicast to our node, cable broadcast (0xFF), and Phase 2 zone-multicast
        // NBP LkUp datagrams addressed to node 0x00 on NIS socket 2 (Inside AppleTalk Ch. 7 & 8).
        let isNBPLookupForLocalNet = datagram.destinationNode == 0x00
            && (datagram.destinationNet == addr.network || datagram.destinationNet == 0)
            && datagram.protocolType == DDPConstants.protocolNBP
            && datagram.destinationSocket == NBPConstants.nisSocket
        let isForUs = datagram.destinationNode == addr.node
            || datagram.destinationNode == 0xFF
            || isNBPLookupForLocalNet
        guard isForUs else { return }

        // Drop looped-back echoes of our own transmitted packets.
        let isOwnEcho = datagram.sourceNode == addr.node
            && (datagram.sourceNet == addr.network || datagram.sourceNet == 0)
        if isOwnEcho { return }

        // Answer NBP lookups centrally on NIS socket 2 for all attached sockets.
        if datagram.protocolType == DDPConstants.protocolNBP
            && datagram.destinationSocket == NBPConstants.nisSocket {
            await handleNBPRequest(datagram, nodeAddress: addr)
            return
        }

        // Route all other datagrams to the bound child socket.
        if let child = sockets[datagram.destinationSocket] {
            await child.enqueue(datagram)
        }
    }

    /// Answer NBP `LkUp` (`0x02`) and router-forwarded `FwdReq` (`0x04`) queries matching any
    /// entity registered on any attached socket (*Inside AppleTalk, 2nd Ed.* Ch. 7 pp. 7-9–7-17).
    private func handleNBPRequest(_ datagram: AppleTalkDatagram, nodeAddress: AppleTalkAddress) async {
        var payload = datagram.payload
        guard let firstByte = payload.first else { return }
        let nbpFunc = (firstByte >> 4) & 0x0F
        guard nbpFunc == NBPConstants.lookup || nbpFunc == NBPConstants.fwdReq else { return }

        let isForwarded = (nbpFunc == NBPConstants.fwdReq)
        if isForwarded {
            var normalized = Data(payload)
            normalized[0] = (NBPConstants.lookup << 4) | (normalized[0] & 0x0F)
            payload = normalized
        }
        guard let (id, req) = NBPParser.parseLookupRequest(payload) else { return }

        let registered = registry.snapshot()
        var matchedTuples: [NBPTuple] = []

        for entry in registered {
            let zoneMatches: Bool
            if io.isNonExtendedLocalTalk || (isForwarded && (entry.zone.isEmpty || entry.zone == "*")) {
                zoneMatches = true
            } else {
                zoneMatches = AppleTalkNameCodec.matchesNBPZone(
                    pattern: req.zone,
                    entityZone: entry.zone,
                    localZone: learnedLocalZone
                )
            }
            guard zoneMatches else { continue }
            guard AppleTalkNameCodec.matchesNBPField(pattern: req.type, value: entry.type),
                  AppleTalkNameCodec.matchesNBPField(pattern: req.object, value: entry.object) else {
                continue
            }
            // Inside AppleTalk Ch. 7 p. 7-17: LkUp-Reply tuples carry "*" in the zone field
            // and unique per-socket enumerators (p. 7-9).
            matchedTuples.append(NBPTuple(
                network: nodeAddress.network,
                node: nodeAddress.node,
                socket: entry.socket,
                enumerator: entry.enumerator,
                object: entry.object,
                type: entry.type,
                zone: "*"
            ))
            if matchedTuples.count == 15 {
                // Inside AppleTalk Ch. 7 p. 7-15: max 15 tuples per LkUp-Reply packet (4-bit count).
                break
            }
        }

        guard !matchedTuples.isEmpty else { return }
        let reply = NBPBuilder.lookupReplyPacket(id: id, tuples: matchedTuples)

        // Reply to the internet address embedded in the NBP request tuple (Ch. 8 p. 8-20).
        let requester: AppleTalkAddress
        if req.node != 0 || req.socket != 0 {
            requester = AppleTalkAddress(network: req.network, node: req.node, socket: req.socket)
        } else {
            requester = AppleTalkAddress(
                network: datagram.sourceNet,
                node: datagram.sourceNode,
                socket: datagram.sourceSocket
            )
        }

        let isDirectLocal = (requester.network == datagram.sourceNet || requester.network == 0)
            && requester.node == datagram.sourceNode
        if let local = io as? LocalAppleTalkService,
           isDirectLocal,
           let mac = datagram.linkSource {
            try? await local.sendDDP(
                destination: requester,
                sourceSocket: NBPConstants.nisSocket,
                protocolType: DDPConstants.protocolNBP,
                payload: reply,
                replyingTo: mac
            )
        } else {
            try? await io.sendDDP(
                destination: requester,
                sourceSocket: NBPConstants.nisSocket,
                protocolType: DDPConstants.protocolNBP,
                payload: reply
            )
        }
    }
}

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
    private enum Mode {
        case node(AppleTalkNode)
        case standalone(io: any AppleTalkDatagramIO, interface: String, preferredAddress: AppleTalkAddress?, ownsIO: Bool)
    }

    /// ATP RspCB cache key (*Inside AppleTalk*, Ch. 9 p. 9-24).
    private struct XOKey: Hashable {
        let requester: AppleTalkAddress
        let transactionID: UInt16
    }

    /// Cached ATP XO response buffer with release-timer state.
    private struct CachedXOReply {
        let payload: Data
        var lastActivityAt: Date
        let releaseTimeout: TimeInterval
    }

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
    /// Most `RspCB` entries kept for exactly-once replies.
    private static let maxCachedReplies = 256
    /// Most boot stages tracked at once. A client that stops mid-stage never ends its entry.
    private static let maxActiveStages = 256

    /// Server configuration provided at initialization.
    public let configuration: A2BootConfiguration
    private let mode: Mode
    private let clock: @Sendable () -> Date
    private let onEvent: (@Sendable (A2BootServerEvent) async -> Void)?

    private var store: A2BootBlockStore
    private var serverIO: (any AppleTalkDatagramIO)?
    private var serverAddress: AppleTalkAddress?
    private var interfaceName: String = ""
    private var learnedLocalZone: String?
    private var isStandaloneRawMode = false
    private var isRunning = false

    private var readerTask: Task<Void, Never>?
    private var xoCache: [XOKey: CachedXOReply] = [:]
    private var activeStages: [ClientStageKey: ClientStageProgress] = [:]

    private var nextActivityID: UInt64 = 1
    private var blocksServed: UInt64 = 0
    private var bytesServed: UInt64 = 0
    private var completedBoots: UInt64 = 0
    private var invalidRequests: UInt64 = 0
    private var recentActivity: [A2BootActivityRecord] = []

    /// Create an `a2boot` server running on a shared ``AppleTalkNode`` (which handles address
    /// acquisition, NBP NIS registration on socket 2, and socket multiplexing).
    public init(
        node: AppleTalkNode,
        configuration: A2BootConfiguration = A2BootConfiguration(),
        preloadedStore: A2BootBlockStore? = nil,
        clock: (@Sendable () -> Date)? = nil,
        onEvent: (@Sendable (A2BootServerEvent) async -> Void)? = nil
    ) {
        self.mode = .node(node)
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

    /// Create an `a2boot` server running over any `AppleTalkDatagramIO` (including a standalone
    /// `LocalAppleTalkService`/`LToUDPService`/`TashTalkService`, or a bound child socket from
    /// ``AppleTalkDatagramMultiplexer``).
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
        self.mode = .standalone(io: io, interface: interface, preferredAddress: localAddress, ownsIO: ownsIO)
        self.configuration = configuration
        self.interfaceName = interface
        self.store = preloadedStore ?? A2BootBlockStore.load(
            fromDirectory: configuration.bootDirectory,
            proDOS16BootBlocksOverride: configuration.proDOS16BootBlocksPath,
            appleIIeBootBlocksOverride: configuration.appleIIeBootBlocksPath,
            proDOS16ImageOverride: configuration.proDOS16ImagePath
        )
        self.clock = clock ?? { Date() }
        self.onEvent = onEvent
    }

    /// Bound AppleTalk internet socket address while running, or `nil` when stopped.
    public var listeningAddress: AppleTalkAddress? { serverAddress }

    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0

    /// Start the `a2boot` responder, bind its ATP socket (default socket `3`), register NBP
    /// entities (`"Apple //gs"`, `"Apple //e Boot"`, `"ProDOS16 Image"` for loaded files),
    /// and begin answering Apple II boot-block ATP requests.
    @discardableResult
    public func start() async throws -> AppleTalkAddress {
        guard !isRunning else {
            return serverAddress ?? AppleTalkAddress(
                network: 0,
                node: 0,
                socket: configuration.socket ?? A2BootConstants.defaultSocket
            )
        }
        guard !isStarting else { throw CancellationError() }
        isStarting = true
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        defer {
            if lifecycleGeneration == gen {
                isStarting = false
            }
        }

        let primaryName = NBPNameMatcher.fitted(configuration.serverName)
        let nbpZone = configuration.zone.isEmpty ? "*" : configuration.zone
        let typesToRegister = store.registeredNBPTypes

        switch mode {
        case .node(let node):
            isStandaloneRawMode = false
            let socket = try await node.openSocket(configuration.socket ?? A2BootConstants.defaultSocket)
            guard lifecycleGeneration == gen else {
                await socket.close()
                throw CancellationError()
            }
            for nbpType in typesToRegister {
                try socket.registerNBPName(object: primaryName, type: nbpType, zone: nbpZone)
            }
            self.serverIO = socket
            self.serverAddress = socket.address
            self.interfaceName = "node"

        case .standalone(let io, let interface, let preferredAddress, let ownsIO):
            self.interfaceName = interface
            if let bound = io as? any AppleTalkBoundSocketIO {
                // Attached to a multiplexed child socket: NIS is handled centrally by the multiplexer.
                isStandaloneRawMode = false
                if let registrar = io as? any AppleTalkNameRegistering {
                    for nbpType in typesToRegister {
                        try registrar.registerNBPName(object: primaryName, type: nbpType, zone: nbpZone)
                    }
                }
                self.serverIO = io
                self.serverAddress = bound.boundAddress
            } else {
                isStandaloneRawMode = true
                let bindSocket = configuration.socket ?? A2BootConstants.defaultSocket
                if ownsIO {
                    try await io.open(interface: interface, promiscuous: true)
                }
                guard lifecycleGeneration == gen else {
                    if ownsIO { await io.close() }
                    throw CancellationError()
                }
                let acquired: AppleTalkAddress
                if let preferred = preferredAddress {
                    try await io.setLocalAddress(network: preferred.network, node: preferred.node)
                    acquired = preferred
                } else if let selfAddr = io as? any AppleTalkSelfAddressingIO,
                          let resolved = await selfAddr.acquiredLocalAddress() {
                    acquired = resolved
                } else {
                    let (addr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                        interface: interface,
                        io: io,
                        replySocket: bindSocket,
                        fetchZoneList: false,
                        probeTimeout: .milliseconds(350)
                    )
                    acquired = addr
                    self.learnedLocalZone = discovery.myZone
                }
                guard lifecycleGeneration == gen else {
                    if ownsIO { await io.close() }
                    throw CancellationError()
                }
                self.serverIO = io
                self.serverAddress = AppleTalkAddress(
                    network: acquired.network,
                    node: acquired.node,
                    socket: bindSocket
                )
            }
        }

        isRunning = true
        readerTask = Task { [weak self] in
            guard let self else { return }
            await self.runReadLoop()
        }

        let bound = serverAddress!
        let boundStr = "\(bound.network).\(bound.node).\(bound.socket)"
        a2BootLogger.info(
            "A2BootServer '\(primaryName)' listening on \(boundStr) advertising [\(typesToRegister.joined(separator: ", "))]"
        )
        await onEvent?(.started(address: boundStr, interface: interfaceName, registeredTypes: typesToRegister))
        return bound
    }

    /// Stop the `a2boot` responder, clear XO RspCB cache, and release the socket.
    public func stop() async {
        lifecycleGeneration &+= 1
        isStarting = false
        guard isRunning || serverIO != nil else { return }
        isRunning = false

        readerTask?.cancel()
        readerTask = nil
        xoCache.removeAll()
        activeStages.removeAll()

        switch mode {
        case .node:
            await serverIO?.close()
        case .standalone(_, _, _, let ownsIO):
            if ownsIO {
                await serverIO?.close()
            }
        }

        serverIO = nil
        serverAddress = nil
        await onEvent?(.stopped)
    }

    /// Reload Stage 0–2 boot files from disk and update live NBP registrations if supported.
    @discardableResult
    public func reloadBootFiles() -> [A2BootFileInfo] {
        let refreshed = A2BootBlockStore.load(
            fromDirectory: configuration.bootDirectory,
            proDOS16BootBlocksOverride: configuration.proDOS16BootBlocksPath,
            appleIIeBootBlocksOverride: configuration.appleIIeBootBlocksPath,
            proDOS16ImageOverride: configuration.proDOS16ImagePath
        )
        self.store = refreshed

        let primaryName = NBPNameMatcher.fitted(configuration.serverName)
        let nbpZone = configuration.zone.isEmpty ? "*" : configuration.zone
        if let muxChild = serverIO as? AppleTalkDatagramMultiplexer.ChildSocket {
            muxChild.replaceNBPNames(refreshed.registeredNBPTypes.map { (primaryName, $0, nbpZone) })
        } else if let registrar = serverIO as? any AppleTalkNameRegistering {
            for nbpType in refreshed.registeredNBPTypes {
                try? registrar.registerNBPName(object: primaryName, type: nbpType, zone: nbpZone)
            }
        }
        return refreshed.metadata
    }

    /// Return a live status snapshot of the `a2boot` responder.
    public func snapshot(afpRunning: Bool = false, afpConnectedClients: Int = 0) -> A2BootServerSnapshot {
        let boundStr = serverAddress.map { "\($0.network).\($0.node).\($0.socket)" }
        return A2BootServerSnapshot(
            isRunning: isRunning,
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

    private func runReadLoop() async {
        guard let io = serverIO else { return }
        while !Task.isCancelled && isRunning {
            do {
                if let datagram = try await io.readDDP() {
                    await handleIncomingDatagram(datagram)
                } else {
                    try await Task.sleep(for: .milliseconds(5))
                }
            } catch is CancellationError {
                break
            } catch AppleTalkIOError.deviceClosed {
                break
            } catch {
                if isRunning {
                    a2BootLogger.debug("A2BootServer read error: \(error)")
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
        }
    }

    private func handleIncomingDatagram(_ datagram: AppleTalkDatagram) async {
        guard let srvAddr = serverAddress else { return }

        if isStandaloneRawMode {
            let isNBPLookupForLocalNet = datagram.destinationNode == 0x00
                && (datagram.destinationNet == srvAddr.network || datagram.destinationNet == 0)
                && datagram.protocolType == DDPConstants.protocolNBP
                && datagram.destinationSocket == NBPConstants.nisSocket
            let isForUs = datagram.destinationNode == srvAddr.node
                || datagram.destinationNode == 0xFF
                || isNBPLookupForLocalNet
            guard isForUs else { return }

            let isOwnEcho = datagram.sourceNode == srvAddr.node
                && (datagram.sourceNet == srvAddr.network || datagram.sourceNet == 0)
            if isOwnEcho { return }

            if datagram.protocolType == DDPConstants.protocolNBP
                && datagram.destinationSocket == NBPConstants.nisSocket {
                await handleStandaloneNBPRequest(datagram, serverAddress: srvAddr)
                return
            }

            guard datagram.destinationSocket == srvAddr.socket else { return }
        }

        if datagram.protocolType == DDPConstants.protocolATP {
            await handleATPDatagram(datagram)
        }
    }

    // MARK: - Standalone NBP NIS Responder

    /// Answer NBP `LkUp` (`0x02`) and router-forwarded `FwdReq` (`0x04`) queries matching
    /// any loaded Apple II boot service (`"Apple //gs"`, `"Apple //e Boot"`, `"ProDOS16 Image"`).
    private func handleStandaloneNBPRequest(_ datagram: AppleTalkDatagram, serverAddress: AppleTalkAddress) async {
        var payload = datagram.payload
        guard let firstByte = payload.first else { return }
        let nbpFunc = (firstByte >> 4) & 0x0F
        guard nbpFunc == NBPConstants.lookup || nbpFunc == NBPConstants.fwdReq else { return }

        let isForwarded = (nbpFunc == NBPConstants.fwdReq)
        if isForwarded {
            var normalized = Data(payload)
            normalized[0] = (NBPConstants.lookup << 4) | (normalized[0] & 0x0F)
            payload = normalized
        }
        guard let (id, req) = NBPParser.parseLookupRequest(payload) else { return }

        let zoneMatches: Bool
        if (serverIO?.isNonExtendedLocalTalk ?? false) || (isForwarded && (configuration.zone.isEmpty || configuration.zone == "*")) {
            zoneMatches = true
        } else {
            zoneMatches = AppleTalkNameCodec.matchesNBPZone(
                pattern: req.zone,
                entityZone: configuration.zone,
                localZone: learnedLocalZone
            )
        }
        guard zoneMatches else { return }

        let primaryName = NBPNameMatcher.fitted(configuration.serverName)
        guard AppleTalkNameCodec.matchesNBPField(pattern: req.object, value: primaryName) else {
            return
        }

        var matchedTuples: [NBPTuple] = []
        for (idx, nbpType) in store.registeredNBPTypes.enumerated() {
            guard AppleTalkNameCodec.matchesNBPField(pattern: req.type, value: nbpType) else {
                continue
            }
            matchedTuples.append(NBPTuple(
                network: serverAddress.network,
                node: serverAddress.node,
                socket: serverAddress.socket,
                enumerator: UInt8(idx & 0xFF),
                object: primaryName,
                type: nbpType,
                zone: "*"
            ))
        }
        guard !matchedTuples.isEmpty else { return }

        let reply = NBPBuilder.lookupReplyPacket(id: id, tuples: matchedTuples)
        let requester: AppleTalkAddress
        if req.node != 0 || req.socket != 0 {
            requester = AppleTalkAddress(network: req.network, node: req.node, socket: req.socket)
        } else {
            requester = AppleTalkAddress(
                network: datagram.sourceNet,
                node: datagram.sourceNode,
                socket: datagram.sourceSocket
            )
        }

        let isDirectLocal = (requester.network == datagram.sourceNet || requester.network == 0)
            && requester.node == datagram.sourceNode
        if let local = serverIO as? LocalAppleTalkService,
           isDirectLocal,
           let mac = datagram.linkSource {
            try? await local.sendDDP(
                destination: requester,
                sourceSocket: NBPConstants.nisSocket,
                protocolType: DDPConstants.protocolNBP,
                payload: reply,
                replyingTo: mac
            )
        } else {
            try? await serverIO?.sendDDP(
                destination: requester,
                sourceSocket: NBPConstants.nisSocket,
                protocolType: DDPConstants.protocolNBP,
                payload: reply
            )
        }
    }

    // MARK: - ATP Transaction Handling (Inside AppleTalk Ch. 9)

    /// Handle an incoming ATP `TReq` or `TRel` packet for Apple II boot-block delivery.
    private func handleATPDatagram(_ datagram: AppleTalkDatagram) async {
        guard let atp = A2BootATPHeader.parse(datagram.payload) else { return }
        let requester = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        // Inside AppleTalk Ch. 9 pp. 9-6, 9-25: TRel frees the matching XO RspCB entry.
        if atp.isRelease {
            xoCache.removeValue(forKey: XOKey(requester: requester, transactionID: atp.transactionID))
            return
        }

        guard atp.isRequest else { return }

        let now = clock()
        if !xoCache.isEmpty {
            xoCache = xoCache.filter { now.timeIntervalSince($0.value.lastActivityAt) < $0.value.releaseTimeout }
        }

        // Inside AppleTalk Ch. 9 pp. 9-6–9-7, 9-24–9-25: replay cached XO TResp on duplicate TReq.
        let xoKey = XOKey(requester: requester, transactionID: atp.transactionID)
        if atp.isXO, var cached = xoCache[xoKey] {
            cached.lastActivityAt = now
            xoCache[xoKey] = cached
            await sendReply(cached.payload, to: requester, replyingTo: datagram.linkSource)
            return
        }

        let request = A2BootRequest(userBytes: atp.userBytes)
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
        let replyPayload = response.encodeATPPacket(transactionID: atp.transactionID, sequence: 0, endOfMessage: true)
        if atp.isXO {
            // Requester addresses are unauthenticated, so bound the RspCBs that lost or missing
            // TRels leave behind. Losing one is harmless: every request here is read-only.
            if xoCache.count >= Self.maxCachedReplies,
               let oldest = xoCache.min(by: { $0.value.lastActivityAt < $1.value.lastActivityAt }) {
                xoCache.removeValue(forKey: oldest.key)
            }
            xoCache[xoKey] = CachedXOReply(
                payload: replyPayload,
                lastActivityAt: now,
                releaseTimeout: atp.trelTimeoutSeconds
            )
        }
        await sendReply(replyPayload, to: requester, replyingTo: datagram.linkSource)
    }

    private func sendReply(_ payload: Data, to requester: AppleTalkAddress, replyingTo mac: [UInt8]?) async {
        guard let io = serverIO, let srvAddr = serverAddress else { return }
        if let local = io as? LocalAppleTalkService, let mac {
            try? await local.sendDDP(
                destination: requester,
                sourceSocket: srvAddr.socket,
                protocolType: DDPConstants.protocolATP,
                payload: payload,
                replyingTo: mac
            )
        } else if let muxChild = io as? AppleTalkDatagramMultiplexer.ChildSocket, let mac {
            try? await muxChild.sendDDP(
                destination: requester,
                sourceSocket: srvAddr.socket,
                protocolType: DDPConstants.protocolATP,
                payload: payload,
                replyingTo: mac
            )
        } else {
            try? await io.sendDDP(
                destination: requester,
                sourceSocket: srvAddr.socket,
                protocolType: DDPConstants.protocolATP,
                payload: payload
            )
        }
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
    ) async throws -> (isEOF: Bool, data: Data, header: A2BootATPHeader) {
        let req = A2BootRequest(kind: kind, blockNumber: blockNumber)
        let pkt = req.encodeATPPacket(transactionID: transactionID, exactlyOnce: exactlyOnce, bitmap: 0x01)
        try await io.sendDDP(
            destination: server,
            sourceSocket: localSocket,
            protocolType: DDPConstants.protocolATP,
            payload: pkt
        )

        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let dgm = try await io.readDDP(),
               dgm.protocolType == DDPConstants.protocolATP,
               (dgm.destinationSocket == 0 || dgm.destinationSocket == localSocket),
               (server.network == 0 || dgm.sourceNet == 0 || dgm.sourceNet == server.network),
               dgm.sourceNode == server.node,
               dgm.sourceSocket == server.socket,
               let parsed = A2BootResponse.parse(atpPacket: dgm.payload),
               parsed.header.transactionID == transactionID {
                if exactlyOnce {
                    // Send ATP TRel (0xC0) to immediately release server RspCB (Inside AppleTalk Ch. 9 p. 9-6).
                    let trel = A2BootATPHeader(
                        controlInfo: A2BootATPHeader.funcTRel,
                        bitmapOrSeq: 0,
                        transactionID: transactionID,
                        userBytes: (0, 0, 0, 0),
                        data: Data()
                    ).encode()
                    try? await io.sendDDP(
                        destination: server,
                        sourceSocket: localSocket,
                        protocolType: DDPConstants.protocolATP,
                        payload: trel
                    )
                }
                return (parsed.isEOF, parsed.payload, parsed.header)
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        throw A2BootClientError.timeout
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
