// WebRTCDataChannelTransport.swift
// AppleTalkP2P
//
// Standard RFC-compliant WebRTC DataChannel transport backed by vendored
// `libdatachannel` (`libjuice` ICE/STUN/TURN + `CNIOBoringSSL` DTLS 1.2 +
// `usrsctp` SCTP + DCEP) via its pure-C API (`CLibDataChannel` / `rtc.h`).
//
// Protocol specifications implemented by the underlying WebRTC stack:
// - RFC 8866 / RFC 8841: SDP Offer/Answer for SCTP-over-DTLS DataChannels
// - RFC 8445 / RFC 5389 / RFC 5766: ICE connectivity checks, STUN & TURN relay
// - RFC 6347 / RFC 8827: DTLS 1.2 authenticated with SDP SHA-256 certificate fingerprint
// - RFC 4960 / RFC 8831 / RFC 8832: SCTP over DTLS + DataChannel Establishment Protocol (DCEP)
//
// Concurrency safety:
// - All `libdatachannel` C callbacks look up a strong `WebRTCCallbackBox` through a
//   lock-protected integer handle registry (`WebRTCCallbackRegistry`) rather than
//   dereferencing raw `void*` pointers, eliminating callback use-after-free races.
// - All `rtcDelete*` / blocking C API teardown calls execute on a dedicated serial
//   `DispatchQueue` so Swift's cooperative thread pool is never blocked.

#if !os(WASI)

public import Foundation
import Dispatch
import Logging
internal import CLibDataChannel
import Crypto
public import HybridCrypto
import Utilities

private let webrtcLogger = Logger(label: "com.codebutler.aftertalk.p2p.webrtc")

// MARK: - One-Time Global libdatachannel Logger Initialization

/// Passes the log of libdatachannel on to ours. Done once in a process.
private enum LibDataChannelGlobalInit {
    private static let initialized: Bool = {
        let level: rtcLogLevel = ProcessInfo.processInfo.environment["AFTERTALK_WEBRTC_DEBUG"] == "1"
            ? RTC_LOG_DEBUG
            : RTC_LOG_ERROR
        // Without a callback the library writes to standard output, which belongs to the program's own
        // answers, such as the messages of `aft mcp`.
        rtcInitLogger(level) { level, message in
            guard let message else { return }
            let text = unsafe String(cString: message)
            webrtcLogger.log(level: level.rawValue <= RTC_LOG_ERROR.rawValue ? .error : .debug, "\(text)")
        }
        return true
    }()

    static func ensureInitialized() {
        _ = initialized
    }
}

// MARK: - Inbound Limits

/// Counts the messages that a remote peer has sent and nobody has read yet, from the
/// libdatachannel callback up to the reader of the stream.
///
/// The peer decides how much it sends, and on the `"admin"` channel it has not authenticated at
/// first, so an unread queue without a limit would let it use up the memory.
private final class InboundBudget: Sendable {
    static let maxBytes = 8 * 1024 * 1024
    static let maxMessages = 4096

    private struct State {
        var bytes = 0
        var messages = 0
        var overflowed = false
    }

    private let state = Locked(State())

    /// What happens to a message.
    enum Outcome { case accepted, overflow, ignored }

    /// Counts a message. The first one over the limit reports `overflow`, and all later ones are
    /// ignored because the connection is then closing.
    func reserve(_ byteCount: Int) -> Outcome {
        state.withLock { state in
            if state.overflowed { return .ignored }
            guard state.messages < Self.maxMessages, state.bytes + byteCount <= Self.maxBytes else {
                state.overflowed = true
                return .overflow
            }
            state.messages += 1
            state.bytes += byteCount
            return .accepted
        }
    }

    func release(_ byteCount: Int) {
        state.withLock {
            $0.messages -= 1
            $0.bytes -= byteCount
        }
    }

    /// Releases part of a message that stays queued.
    func release(bytes byteCount: Int) {
        state.withLock { $0.bytes -= byteCount }
    }

    /// `base` with each message released as it is read.
    func releasing(_ base: AsyncStream<Data>) -> AsyncStream<Data> {
        AsyncStream(unfolding: {
            // All iterators of an `AsyncStream` read the same queue.
            var iterator = base.makeAsyncIterator()
            guard let message = await iterator.next() else { return nil }
            self.release(message.count)
            return message
        })
    }
}

// MARK: - Memory-Safe Handle Registry for C Callbacks

/// Reference-counted callback bridge stored in ``WebRTCCallbackRegistry`` keyed by
/// `libdatachannel` integer handles (`pc` / `dc`), preventing any raw pointer UAF.
private final class WebRTCCallbackBox: Sendable {
    /// Holds the transport without keeping it alive.
    private struct Owner {
        weak var transport: WebRTCDataChannelTransport?
    }

    private let owner: Locked<Owner>
    private let eventContinuation: AsyncStream<Event>.Continuation
    let budget: InboundBudget

    typealias Event = @Sendable (isolated WebRTCDataChannelTransport) async -> Void

    /// Delivers all callback events to the transport one after another in the order the
    /// callbacks ran. A `Task` per callback would not keep that order, and `"ctrl"` and
    /// `"admin"` are ordered channels whose messages carry no sequence number.
    init(owner: WebRTCDataChannelTransport, budget: InboundBudget) {
        self.owner = Locked(Owner(transport: owner))
        self.budget = budget
        let (events, continuation) = AsyncStream.makeStream(of: Event.self)
        self.eventContinuation = continuation
        Task { [weak owner] in
            for await event in events {
                guard let owner else { return }
                await event(owner)
            }
        }
    }

    func enqueue(_ event: @escaping Event) {
        eventContinuation.yield(event)
    }

    func detach() {
        owner.withLock { $0.transport = nil }
        eventContinuation.finish()
    }

    func transport() -> WebRTCDataChannelTransport? {
        owner.withLock { $0.transport }
    }
}

/// Finds the transport that a callback of libdatachannel, which knows only a number, is for.
private enum WebRTCCallbackRegistry {
    private static let boxesByHandle = Locked([Int32: WebRTCCallbackBox]())

    static func register(handle: Int32, box: WebRTCCallbackBox) {
        guard handle >= 0 else { return }
        boxesByHandle.withLock { $0[handle] = box }
    }

    static func unregister(handle: Int32) {
        guard handle >= 0 else { return }
        boxesByHandle.withLock { _ = $0.removeValue(forKey: handle) }
    }

    static func lookup(handle: Int32) -> WebRTCCallbackBox? {
        let box = boxesByHandle.withLock { $0[handle] }
        return box?.transport() == nil ? nil : box
    }
}

// MARK: - Dedicated Non-Cooperative Queue for libdatachannel Calls

/// Runs synchronous `libdatachannel` setup/teardown calls off Swift's cooperative pool.
private let rtcOpsQueue = DispatchQueue(
    label: "com.codebutler.aftertalk.p2p.webrtc.ops",
    qos: .userInitiated
)

private func decodeCStringBuffer(_ buf: [CChar]) -> String {
    let prefix = buf.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:))
    return String(decoding: prefix, as: UTF8.self)
}

private func runOnRTCQueue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { cont in
        rtcOpsQueue.async {
            do {
                cont.resume(returning: try work())
            } catch {
                cont.resume(throwing: error)
            }
        }
    }
}

private func runOnRTCQueueNonThrowing<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { (cont: CheckedContinuation<T, Never>) in
        rtcOpsQueue.async {
            cont.resume(returning: work())
        }
    }
}

// MARK: - C Callback Trampolines (Never Dereference `userPtr`)

private func rtcOnStateChange(pc: Int32, state: rtcState, ptr: UnsafeMutableRawPointer?) {
    _ = ptr
    guard let box = WebRTCCallbackRegistry.lookup(handle: pc) else { return }
    box.enqueue { $0.handlePCStateChange(state) }
}

private func rtcOnIceStateChange(pc: Int32, state: rtcIceState, ptr: UnsafeMutableRawPointer?) {
    _ = ptr
    guard let box = WebRTCCallbackRegistry.lookup(handle: pc) else { return }
    box.enqueue { $0.handleICEStateChange(state) }
}

private func rtcOnGatheringStateChange(pc: Int32, state: rtcGatheringState, ptr: UnsafeMutableRawPointer?) {
    _ = ptr
    guard let box = WebRTCCallbackRegistry.lookup(handle: pc) else { return }
    box.enqueue { $0.handleGatheringStateChange(state) }
}

private func rtcOnLocalDescription(pc: Int32, sdp: UnsafePointer<CChar>?, type: UnsafePointer<CChar>?, ptr: UnsafeMutableRawPointer?) {
    _ = ptr
    guard let sdp, let type, let box = WebRTCCallbackRegistry.lookup(handle: pc) else { return }
    let sdpStr = String(cString: sdp)
    let typeStr = String(cString: type)
    box.enqueue { $0.handleLocalDescription(sdp: sdpStr, type: typeStr) }
}

private func rtcOnLocalCandidate(pc: Int32, cand: UnsafePointer<CChar>?, mid: UnsafePointer<CChar>?, ptr: UnsafeMutableRawPointer?) {
    _ = ptr
    guard let cand, let mid, let box = WebRTCCallbackRegistry.lookup(handle: pc) else { return }
    let candStr = String(cString: cand)
    let midStr = String(cString: mid)
    box.enqueue { $0.handleLocalCandidate(candidate: candStr, mid: midStr) }
}

/// Detaches all callbacks, closes, and deletes a `libdatachannel` DataChannel handle.
/// Must be called on `rtcOpsQueue` so blocking C teardown never touches Swift's cooperative pool.
private func detachAndDeleteDataChannel(_ dc: Int32) {
    guard dc >= 0 else { return }
    rtcSetOpenCallback(dc, nil)
    rtcSetClosedCallback(dc, nil)
    rtcSetErrorCallback(dc, nil)
    rtcSetMessageCallback(dc, nil)
    _ = rtcClose(dc)
    _ = rtcDeleteDataChannel(dc)
}

/// Detaches all callbacks, closes, and deletes a `libdatachannel` PeerConnection handle.
/// Must be called on `rtcOpsQueue`.
private func detachAndDeletePeerConnection(_ pc: Int32) {
    guard pc >= 0 else { return }
    rtcSetDataChannelCallback(pc, nil)
    rtcSetStateChangeCallback(pc, nil)
    rtcSetIceStateChangeCallback(pc, nil)
    rtcSetGatheringStateChangeCallback(pc, nil)
    rtcSetLocalDescriptionCallback(pc, nil)
    rtcSetLocalCandidateCallback(pc, nil)
    _ = rtcClosePeerConnection(pc)
    _ = rtcDeletePeerConnection(pc)
}

private func rtcOnDataChannel(pc: Int32, dc: Int32, ptr: UnsafeMutableRawPointer?) {
    _ = ptr
    guard let box = WebRTCCallbackRegistry.lookup(handle: pc) else {
        // Transport is already closing or closed — delete the incoming DataChannel
        // handle immediately so libdatachannel never retains a dangling handle at exit.
        rtcOpsQueue.async {
            detachAndDeleteDataChannel(dc)
        }
        return
    }
    // Read label synchronously on the libdatachannel callback thread while handle is valid.
    var labelBuf = [CChar](repeating: 0, count: 256)
    let len = rtcGetDataChannelLabel(dc, &labelBuf, Int32(labelBuf.count))
    let label = len > 0 ? decodeCStringBuffer(labelBuf) : ""
    box.enqueue { await $0.handleIncomingDataChannel(dc: dc, label: label) }
}

private func rtcOnDCOpen(dc: Int32, ptr: UnsafeMutableRawPointer?) {
    _ = ptr
    guard let box = WebRTCCallbackRegistry.lookup(handle: dc) else { return }
    box.enqueue { await $0.handleDataChannelOpen(dc: dc) }
}

private func rtcOnDCClosed(dc: Int32, ptr: UnsafeMutableRawPointer?) {
    _ = ptr
    guard let box = WebRTCCallbackRegistry.lookup(handle: dc) else { return }
    box.enqueue { $0.handleDataChannelClosed(dc: dc) }
}

private func rtcOnDCError(dc: Int32, error: UnsafePointer<CChar>?, ptr: UnsafeMutableRawPointer?) {
    _ = ptr
    let msg = error.map { String(cString: $0) } ?? "unknown error"
    guard let box = WebRTCCallbackRegistry.lookup(handle: dc) else { return }
    box.enqueue { $0.handleDataChannelError(dc: dc, message: msg) }
}

private func rtcOnDCMessage(dc: Int32, message: UnsafePointer<CChar>?, size: Int32, ptr: UnsafeMutableRawPointer?) {
    _ = ptr
    guard let message, let box = WebRTCCallbackRegistry.lookup(handle: dc) else { return }
    // A negative size means a null-terminated UTF-8 text message in libdatachannel's C API.
    let byteCount = size >= 0 ? Int(size) : strlen(message)
    switch box.budget.reserve(byteCount) {
    case .accepted: break
    case .ignored: return
    case .overflow:
        box.enqueue { await $0.closeAfterOverflow() }
        return
    }
    let data = Data(bytes: message, count: byteCount)
    box.enqueue { await $0.handleDataChannelMessage(dc: dc, data: data) }
}

// MARK: - Own Encryption

/// Encrypts one channel's outgoing messages. Used only on `rtcOpsQueue`, right before each message is
/// sent, so that the order of the records is the order of sending.
private final class ChannelSealer: Sendable {
    private let sealer: Locked<RecordSealer>

    init(key: SymmetricKey) {
        sealer = Locked(RecordSealer(key: key))
    }

    func seal(_ message: Data) throws -> Data {
        try sealer.withLock { try $0.seal(message) }
    }
}

/// The keys of the `"ddp"` and `"ctrl"` channels (`docs/P2P_PROTOCOL.md` §4.4).
private struct ChannelSecurity {
    let ddpSealer: ChannelSealer
    let ctrlSealer: ChannelSealer
    var ddpOpener: RecordOpener
    var ctrlOpener: RecordOpener

    init(_ secrets: SessionSecrets, as side: SessionSecrets.Sender) {
        ddpSealer = ChannelSealer(key: secrets.key(channel: "ddp", sender: side))
        ctrlSealer = ChannelSealer(key: secrets.key(channel: "ctrl", sender: side))
        // Datagrams may be lost or overtake each other; control messages may not.
        ddpOpener = RecordOpener(key: secrets.key(channel: "ddp", sender: side.opposite), order: .window)
        ctrlOpener = RecordOpener(key: secrets.key(channel: "ctrl", sender: side.opposite), order: .strict)
    }
}

// MARK: - WebRTCDataChannelTransport

/// Standard WebRTC DataChannel transport conforming to ``PeerChannelLink`` for both
/// Native ↔ Native and Native ↔ Browser (`/demo/`) P2P AppleTalk tunnels.
///
/// Opens standard WebRTC DataChannels over ICE + DTLS 1.2 + SCTP/DCEP:
/// - `"ddp"` (unordered, `maxRetransmits: 0`, binary) for AppleTalk DDP datagrams
/// - `"ctrl"` (ordered, reliable, binary) for P2P route sync & control messages
/// - `"admin"` (ordered, reliable, binary, optional/on-demand) for remote daemon CBOR
///   control plane and multiplexed binary protocol tunnels (Issue #409)
public actor WebRTCDataChannelTransport: PeerChannelLink {
    /// Standard DataChannel label for unordered AppleTalk DDP datagrams.
    public static let ddpChannelLabel = "ddp"
    /// Largest DDP datagram: a 13-byte long header and 586 bytes of data (*Inside AppleTalk,
    /// 2nd Ed.*, Ch. 4, "DDP packet format").
    static let maxDatagramBytes = 599

    /// The longest message on any channel, with the encryption (`docs/P2P_PROTOCOL.md` §4.1).
    static let maxMessageBytes = 262_144

    /// The most unsent data on `"ddp"`, which then loses datagrams, and on `"admin"`, which then waits.
    static let maxUnsentBytes = 1_048_576
    /// The most unsent data on `"ctrl"`. The connection ends when there is more.
    static let maxUnsentControlBytes = 8 * 1_048_576
    /// Standard DataChannel label for ordered reliable P2P control messages.
    public static let ctrlChannelLabel = "ctrl"
    /// Standard DataChannel label for ordered reliable remote daemon admin & tunnels.
    public static let adminChannelLabel = "admin"

    /// Default public STUN servers used when STUN discovery is enabled.
    public static let defaultSTUNURLs: [String] = [
        "stun:stun.l.google.com:19302",
        "stun:stun.cloudflare.com:3478",
    ]

    public nonisolated let peerID: String
    public nonisolated let isRelayed: Bool

    private let localPeerID: String
    private let sessionNonce: String
    private let turnConfig: TURNServerConfig?
    private let enableSTUN: Bool
    private let bindAddress: String?
    private let onTrickleCandidate: (@Sendable (String, String) -> Void)?

    private var callbackBox: WebRTCCallbackBox?
    private var pc: Int32 = -1
    private var ddpDC: Int32 = -1
    private var ctrlDC: Int32 = -1
    private var adminDC: Int32 = -1
    private let inboundBudget = InboundBudget()

    private var ddpOpen = false
    private var ctrlOpen = false
    private var adminOpen = false
    private var isOpeningAdmin = false
    private var pcState: rtcState = RTC_NEW
    private var gatheringComplete = false
    private var lastLocalDescriptionSDP: String?
    /// Whether the path that ICE chose goes through a TURN server. Nil until that is known.
    private var detectedRelayedPath: Bool?
    private var state: PeerConnectionState = .connecting
    private var isClosed = false
    /// Nil until the peers have agreed on keys. Until then `"ddp"` and `"ctrl"` carry nothing.
    private var security: ChannelSecurity?

    private var pendingOutgoingDDP: [Data] = []
    private var pendingOutgoingCtrl: [Data] = []
    private var pendingOutgoingAdmin: [Data] = []
    private var gatherWaiters: [(id: UUID, cont: CheckedContinuation<Void, Never>)] = []
    private var pendingGatherWaiterIDs: Set<UUID> = []
    private var cancelledGatherWaiterIDs: Set<UUID> = []
    private var localDescWaiters: [CheckedContinuation<String?, Never>] = []

    public nonisolated let incomingDDP: AsyncStream<Data>
    private let ddpContinuation: AsyncStream<Data>.Continuation
    public nonisolated let incomingControl: AsyncStream<Data>
    private let ctrlContinuation: AsyncStream<Data>.Continuation
    public nonisolated let incomingAdmin: AsyncStream<Data>
    private let adminContinuation: AsyncStream<Data>.Continuation

    /// Creates a new WebRTC DataChannel transport bound to a remote peer and session nonce.
    ///
    /// - Parameters:
    ///   - localPeerID: Canonical lowercase hex peer ID of the local node.
    ///   - remotePeerID: Canonical lowercase hex peer ID of the remote peer.
    ///   - sessionNonce: Unique signaling session nonce matching the pairwise offer/answer.
    ///   - turnConfig: Optional RFC 5766 TURN server configuration (and optional relay-only flag).
    ///   - enableSTUN: When `true` (default), includes public STUN servers for `srflx` gathering.
    ///     Set to `false` in offline localhost unit tests so ICE gathering completes instantaneously.
    ///   - bindAddress: Optional local IP address passed to `libjuice` (`rtcConfiguration.bindAddress`),
    ///     such as `"127.0.0.1"` for strict loopback testing under host firewalls. Falls back to the
    ///     `AFTERTALK_WEBRTC_BIND_ADDRESS` environment variable when `nil`.
    ///   - onTrickleCandidate: Optional callback invoked when a trickle ICE candidate is gathered.
    public init(
        localPeerID: String,
        remotePeerID: String,
        sessionNonce: String,
        turnConfig: TURNServerConfig? = nil,
        enableSTUN: Bool = true,
        bindAddress: String? = nil,
        onTrickleCandidate: (@Sendable (String, String) -> Void)? = nil
    ) {
        LibDataChannelGlobalInit.ensureInitialized()
        self.localPeerID = localPeerID.lowercased()
        self.peerID = remotePeerID.lowercased()
        self.sessionNonce = sessionNonce
        self.turnConfig = turnConfig
        self.enableSTUN = enableSTUN
        let envBind = ProcessInfo.processInfo.environment["AFTERTALK_WEBRTC_BIND_ADDRESS"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.bindAddress = bindAddress ?? (envBind?.isEmpty == false ? envBind : nil)
        self.isRelayed = turnConfig?.relayOnly == true
        self.onTrickleCandidate = onTrickleCandidate

        // DDP is best effort: with a reader that falls behind, the oldest datagrams are lost.
        let (ddpStream, ddpCont) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(2048))
        self.incomingDDP = ddpStream
        self.ddpContinuation = ddpCont
        let (ctrlStream, ctrlCont) = AsyncStream.makeStream(of: Data.self)
        self.incomingControl = inboundBudget.releasing(ctrlStream)
        self.ctrlContinuation = ctrlCont
        let (adminStream, adminCont) = AsyncStream.makeStream(of: Data.self)
        self.incomingAdmin = inboundBudget.releasing(adminStream)
        self.adminContinuation = adminCont
    }

    // MARK: - PeerConnection Setup & Vanilla ICE SDP Offer / Answer

    private var pcCreationTask: Task<Int32, any Error>?

    /// `turn:` URL in the form libdatachannel parses. It percent-decodes user name and password,
    /// so everything but unreserved characters (RFC 3986 §2.3) is encoded here; a plain "@", ":"
    /// or "/" in a password would end the field early.
    static func turnURL(for turn: TURNServerConfig) -> String {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        func encoded(_ field: String) -> String {
            field.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
        }
        var host = turn.host.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.hasPrefix("["), host.hasSuffix("]") {
            // Its pattern for URLs ends the host at the first colon, also between brackets (`parse_url` in
            // libdatachannel's configuration.cpp), but it decodes the host.
            // In a URL the `%` before the name of an interface is written `%25` (RFC 6874).
            host = encoded(host.dropFirst().dropLast().replacingOccurrences(of: "%25", with: "%"))
        }
        guard !turn.username.isEmpty else { return "turn:\(host):\(turn.port)" }
        return "turn:\(encoded(turn.username)):\(encoded(turn.password))@\(host):\(turn.port)"
    }

    /// Ensures the underlying `libdatachannel` `PeerConnection` is created and wired.
    private func ensurePeerConnection() async throws -> Int32 {
        if pc >= 0 { return pc }
        guard !isClosed else { throw PeerTransportError.closed }
        if let existing = pcCreationTask {
            return try await existing.value
        }

        var iceURLs: [String] = []
        if enableSTUN && turnConfig?.relayOnly != true {
            iceURLs.append(contentsOf: Self.defaultSTUNURLs)
        }
        if let turn = turnConfig, turn.isConfigured {
            iceURLs.append(Self.turnURL(for: turn))
        }
        let relayOnly = (turnConfig?.relayOnly == true)
        let box = WebRTCCallbackBox(owner: self, budget: inboundBudget)
        self.callbackBox = box

        let urlsCopy = iceURLs
        let bindCopy = bindAddress
        let task = Task<Int32, any Error> {
            try await runOnRTCQueue {
                let cStrings: [UnsafeMutablePointer<CChar>?] = urlsCopy.map { strdup($0) }
                let bindCStr: UnsafeMutablePointer<CChar>? = bindCopy.flatMap { strdup($0) }
                defer {
                    for ptr in cStrings where ptr != nil { free(ptr) }
                    if let bindCStr { free(bindCStr) }
                }
                var constPtrs: [UnsafePointer<CChar>?] = cStrings.map { UnsafePointer($0) }

                return constPtrs.withUnsafeMutableBufferPointer { buf -> Int32 in
                    var cfg = rtcConfiguration()
                    if !buf.isEmpty {
                        cfg.iceServers = buf.baseAddress
                        cfg.iceServersCount = Int32(buf.count)
                    }
                    if let bindCStr {
                        cfg.bindAddress = UnsafePointer(bindCStr)
                    }
                    cfg.certificateType = RTC_CERTIFICATE_ECDSA
                    cfg.iceTransportPolicy = relayOnly ? RTC_TRANSPORT_POLICY_RELAY : RTC_TRANSPORT_POLICY_ALL
                    cfg.enableIceTcp = false
                    cfg.enableIceUdpMux = false
                    cfg.disableAutoNegotiation = true
                    cfg.maxMessageSize = Int32(Self.maxMessageBytes)

                    let handle = rtcCreatePeerConnection(&cfg)
                    guard handle >= 0 else { return handle }

                    // Register BEFORE installing callbacks so no early event is missed.
                    WebRTCCallbackRegistry.register(handle: handle, box: box)
                    rtcSetStateChangeCallback(handle, rtcOnStateChange)
                    rtcSetIceStateChangeCallback(handle, rtcOnIceStateChange)
                    rtcSetGatheringStateChangeCallback(handle, rtcOnGatheringStateChange)
                    rtcSetLocalDescriptionCallback(handle, rtcOnLocalDescription)
                    rtcSetLocalCandidateCallback(handle, rtcOnLocalCandidate)
                    rtcSetDataChannelCallback(handle, rtcOnDataChannel)
                    return handle
                }
            }
        }
        pcCreationTask = task
        defer { pcCreationTask = nil }

        let createdPC = try await task.value

        guard createdPC >= 0 else {
            box.detach()
            if self.callbackBox === box { self.callbackBox = nil }
            throw PeerTransportError.stunFailed("rtcCreatePeerConnection failed (\(createdPC))")
        }
        guard !isClosed else {
            box.detach()
            WebRTCCallbackRegistry.unregister(handle: createdPC)
            try? await runOnRTCQueue {
                detachAndDeletePeerConnection(createdPC)
            }
            throw PeerTransportError.closed
        }
        self.pc = createdPC
        return createdPC
    }

    /// Creates the `"ddp"` (unordered) and `"ctrl"` (ordered) WebRTC DataChannels
    /// (plus an optional ordered/reliable `"admin"` channel when `includeAdminChannel` is `true`),
    /// generates a local SDP offer, waits for ICE candidate gathering to finish (or
    /// `gatherTimeoutMs`), and returns the complete SDP offer string ready to send over Nostr.
    public func createOfferSDP(gatherTimeoutMs: Int = 2500, includeAdminChannel: Bool = false) async throws -> String {
        let handle = try await ensurePeerConnection()
        guard let box = callbackBox else { throw PeerTransportError.closed }

        gatheringComplete = false
        lastLocalDescriptionSDP = nil

        let (ddpHandle, ctrlHandle, adminHandle): (Int32, Int32, Int32) = try await runOnRTCQueue {
            var ddpInit = rtcDataChannelInit()
            ddpInit.reliability.unordered = true
            ddpInit.reliability.unreliable = true
            ddpInit.reliability.maxRetransmits = 0
            let ddp = Self.ddpChannelLabel.withCString { cLabel in
                rtcCreateDataChannelEx(handle, cLabel, &ddpInit)
            }
            guard ddp >= 0 else {
                throw PeerTransportError.stunFailed("rtcCreateDataChannelEx(ddp) failed (\(ddp))")
            }
            WebRTCCallbackRegistry.register(handle: ddp, box: box)
            rtcSetOpenCallback(ddp, rtcOnDCOpen)
            rtcSetClosedCallback(ddp, rtcOnDCClosed)
            rtcSetErrorCallback(ddp, rtcOnDCError)
            rtcSetMessageCallback(ddp, rtcOnDCMessage)

            var ctrlInit = rtcDataChannelInit()
            ctrlInit.reliability.unordered = false
            ctrlInit.reliability.unreliable = false
            let ctrl = Self.ctrlChannelLabel.withCString { cLabel in
                rtcCreateDataChannelEx(handle, cLabel, &ctrlInit)
            }
            guard ctrl >= 0 else {
                WebRTCCallbackRegistry.unregister(handle: ddp)
                _ = rtcDeleteDataChannel(ddp)
                throw PeerTransportError.stunFailed("rtcCreateDataChannelEx(ctrl) failed (\(ctrl))")
            }
            WebRTCCallbackRegistry.register(handle: ctrl, box: box)
            rtcSetOpenCallback(ctrl, rtcOnDCOpen)
            rtcSetClosedCallback(ctrl, rtcOnDCClosed)
            rtcSetErrorCallback(ctrl, rtcOnDCError)
            rtcSetMessageCallback(ctrl, rtcOnDCMessage)

            var admin: Int32 = -1
            if includeAdminChannel {
                var adminInit = rtcDataChannelInit()
                adminInit.reliability.unordered = false
                adminInit.reliability.unreliable = false
                admin = Self.adminChannelLabel.withCString { cLabel in
                    rtcCreateDataChannelEx(handle, cLabel, &adminInit)
                }
                guard admin >= 0 else {
                    WebRTCCallbackRegistry.unregister(handle: ddp)
                    WebRTCCallbackRegistry.unregister(handle: ctrl)
                    _ = rtcDeleteDataChannel(ddp)
                    _ = rtcDeleteDataChannel(ctrl)
                    throw PeerTransportError.stunFailed("rtcCreateDataChannelEx(admin) failed (\(admin))")
                }
                WebRTCCallbackRegistry.register(handle: admin, box: box)
                rtcSetOpenCallback(admin, rtcOnDCOpen)
                rtcSetClosedCallback(admin, rtcOnDCClosed)
                rtcSetErrorCallback(admin, rtcOnDCError)
                rtcSetMessageCallback(admin, rtcOnDCMessage)
            }

            let res = "offer".withCString { rtcSetLocalDescription(handle, $0) }
            guard res == RTC_ERR_SUCCESS else {
                throw PeerTransportError.stunFailed("rtcSetLocalDescription(offer) failed (\(res))")
            }
            return (ddp, ctrl, admin)
        }

        guard !isClosed else {
            WebRTCCallbackRegistry.unregister(handle: ddpHandle)
            WebRTCCallbackRegistry.unregister(handle: ctrlHandle)
            if adminHandle >= 0 {
                WebRTCCallbackRegistry.unregister(handle: adminHandle)
            }
            try? await runOnRTCQueue {
                detachAndDeleteDataChannel(ddpHandle)
                detachAndDeleteDataChannel(ctrlHandle)
                if adminHandle >= 0 {
                    detachAndDeleteDataChannel(adminHandle)
                }
            }
            throw PeerTransportError.closed
        }

        self.ddpDC = ddpHandle
        self.ctrlDC = ctrlHandle
        if adminHandle >= 0 {
            self.adminDC = adminHandle
        }

        await waitForGatheringComplete(timeoutMs: gatherTimeoutMs)
        return try await fetchCurrentLocalDescription(handle: handle)
    }

    /// Opens the ordered/reliable `"admin"` DataChannel dynamically over an already-connected
    /// WebRTC PeerConnection via SCTP/DCEP (RFC 8832) without disturbing `"ddp"` or `"ctrl"`.
    public func openAdminChannel() async throws {
        guard !isClosed, pc >= 0, let box = callbackBox else { throw PeerTransportError.closed }
        if adminDC >= 0 || isOpeningAdmin { return }
        isOpeningAdmin = true
        defer { isOpeningAdmin = false }
        let handle = pc
        let dcHandle: Int32 = try await runOnRTCQueue {
            var adminInit = rtcDataChannelInit()
            adminInit.reliability.unordered = false
            adminInit.reliability.unreliable = false
            let dc = Self.adminChannelLabel.withCString { cLabel in
                rtcCreateDataChannelEx(handle, cLabel, &adminInit)
            }
            guard dc >= 0 else {
                throw PeerTransportError.stunFailed("rtcCreateDataChannelEx(admin) failed (\(dc))")
            }
            return dc
        }
        guard !isClosed else {
            await runOnRTCQueueNonThrowing {
                detachAndDeleteDataChannel(dcHandle)
            }
            throw PeerTransportError.closed
        }
        // Callbacks only now: an "open" event for a handle not stored yet would be ignored, and
        // everything sent on the channel would wait forever.
        self.adminDC = dcHandle
        WebRTCCallbackRegistry.register(handle: dcHandle, box: box)
        let alreadyOpen: Bool = await runOnRTCQueueNonThrowing {
            rtcSetOpenCallback(dcHandle, rtcOnDCOpen)
            rtcSetClosedCallback(dcHandle, rtcOnDCClosed)
            rtcSetErrorCallback(dcHandle, rtcOnDCError)
            rtcSetMessageCallback(dcHandle, rtcOnDCMessage)
            return rtcIsOpen(dcHandle)
        }
        if alreadyOpen {
            await handleDataChannelOpen(dc: dcHandle)
        }
    }

    /// Returns `true` when the `"admin"` DataChannel is open and ready for CBOR/tunnel frames.
    public func isAdminChannelOpen() -> Bool {
        adminOpen && adminDC >= 0 && !isClosed
    }

    /// Applies a remote peer's SDP offer, generates a local SDP answer, waits for ICE
    /// candidate gathering (or `gatherTimeoutMs`), and returns the complete SDP answer string.
    public func acceptOfferAndCreateAnswerSDP(_ remoteOfferSDP: String, gatherTimeoutMs: Int = 2500) async throws -> String {
        let handle = try await ensurePeerConnection()
        gatheringComplete = false
        lastLocalDescriptionSDP = nil

        let remoteOfferSDP = checkedCandidates(of: remoteOfferSDP)
        try await runOnRTCQueue {
            let setRemote = remoteOfferSDP.withCString { cSdp in
                "offer".withCString { cType in
                    rtcSetRemoteDescription(handle, cSdp, cType)
                }
            }
            guard setRemote == RTC_ERR_SUCCESS else {
                throw PeerTransportError.invalidPacket
            }
            let setLocal = "answer".withCString { rtcSetLocalDescription(handle, $0) }
            guard setLocal == RTC_ERR_SUCCESS else {
                throw PeerTransportError.stunFailed("rtcSetLocalDescription(answer) failed (\(setLocal))")
            }
        }

        await waitForGatheringComplete(timeoutMs: gatherTimeoutMs)
        return try await fetchCurrentLocalDescription(handle: handle)
    }

    private func checkedCandidates(of sdp: String) -> String {
        RemoteCandidates.checked(sdp, allowsLocalNames: turnConfig?.relayOnly != true)
    }

    /// Applies a remote peer's SDP answer to complete an outbound offer.
    public func applyAnswerSDP(_ remoteAnswerSDP: String) async throws {
        guard pc >= 0, !isClosed else { throw PeerTransportError.closed }
        let handle = pc
        let remoteAnswerSDP = checkedCandidates(of: remoteAnswerSDP)
        try await runOnRTCQueue {
            let res = remoteAnswerSDP.withCString { cSdp in
                "answer".withCString { cType in
                    rtcSetRemoteDescription(handle, cSdp, cType)
                }
            }
            guard res == RTC_ERR_SUCCESS else {
                throw PeerTransportError.invalidPacket
            }
        }
    }

    /// Encrypts the `"ddp"` and `"ctrl"` channels with the secrets that offer and answer agreed on
    /// (`docs/P2P_PROTOCOL.md` §4.4), inside the DTLS of WebRTC, whose key exchange is classical.
    ///
    /// Call it once, before the connection can be up. The `"admin"` channel has its own encryption.
    public func secure(with secrets: SessionSecrets, as side: SessionSecrets.Sender) {
        guard security == nil else { return }
        security = ChannelSecurity(secrets, as: side)
    }

    // MARK: - PeerChannelLink Conformance

    public func connectionState() async -> PeerConnectionState {
        state
    }

    public func sendDDP(_ payload: Data) async throws {
        guard !isClosed else { throw PeerTransportError.closed }
        guard ddpOpen, ddpDC >= 0 else {
            // Buffer a small burst of initial frames while DTLS/SCTP is finishing.
            if pendingOutgoingDDP.count < 32 {
                pendingOutgoingDDP.append(payload)
                return
            }
            throw PeerTransportError.handshakeTimeout
        }
        // Best effort, as on any network: what the peer does not take is lost, not kept.
        try await sendBinary(payload, on: ddpDC, sealer: securedChannels().ddpSealer, maxUnsent: Self.maxUnsentBytes)
    }

    public func sendControl(_ payload: Data) async throws {
        guard !isClosed else { throw PeerTransportError.closed }
        guard ctrlOpen, ctrlDC >= 0 else {
            if pendingOutgoingCtrl.count < 64 {
                pendingOutgoingCtrl.append(payload)
                return
            }
            throw PeerTransportError.handshakeTimeout
        }
        guard try await sendBinary(
            payload, on: ctrlDC, sealer: securedChannels().ctrlSealer, maxUnsent: Self.maxUnsentControlBytes
        ) else {
            // Nothing may be missing on this channel, and the peer has stopped reading.
            webrtcLogger.warning("WebRTC peer \(peerID.prefix(12)) does not read its control messages; closing the connection")
            await close()
            throw PeerTransportError.closed
        }
    }

    public func sendAdmin(_ payload: Data) async throws {
        guard !isClosed else { throw PeerTransportError.closed }
        if adminDC < 0 && pc >= 0 {
            try await openAdminChannel()
        }
        guard adminOpen, adminDC >= 0 else {
            if pendingOutgoingAdmin.count < 128 {
                pendingOutgoingAdmin.append(payload)
                return
            }
            throw PeerTransportError.handshakeTimeout
        }
        // The sender waits for a slow reader. One that is gone ends the connection, and so this loop.
        while try await !sendBinary(payload, on: adminDC, maxUnsent: Self.maxUnsentBytes) {
            try await Task.sleep(for: .milliseconds(20))
            guard !isClosed, adminOpen else { throw PeerTransportError.closed }
        }
    }

    /// Nothing to do here: ICE keeps checking the selected path (RFC 7675) and reports a dead one
    /// as failed, and `P2PManager` then replaces the whole connection with a new offer.
    public func restartICE() async {}

    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        state = .offline
        ddpOpen = false
        ctrlOpen = false
        adminOpen = false
        pendingOutgoingDDP.removeAll()
        pendingOutgoingCtrl.removeAll()
        pendingOutgoingAdmin.removeAll()

        let waiters = gatherWaiters
        gatherWaiters.removeAll()
        pendingGatherWaiterIDs.removeAll()
        cancelledGatherWaiterIDs.removeAll()
        for w in waiters { w.cont.resume() }

        let descWaiters = localDescWaiters
        localDescWaiters.removeAll()
        for w in descWaiters { w.resume(returning: nil) }

        let pcHandle = pc
        let ddpHandle = ddpDC
        let ctrlHandle = ctrlDC
        let adminHandle = adminDC
        let box = callbackBox
        pc = -1
        ddpDC = -1
        ctrlDC = -1
        adminDC = -1
        callbackBox = nil

        box?.detach()
        if ddpHandle >= 0 { WebRTCCallbackRegistry.unregister(handle: ddpHandle) }
        if ctrlHandle >= 0 { WebRTCCallbackRegistry.unregister(handle: ctrlHandle) }
        if adminHandle >= 0 { WebRTCCallbackRegistry.unregister(handle: adminHandle) }
        if pcHandle >= 0 { WebRTCCallbackRegistry.unregister(handle: pcHandle) }

        await runOnRTCQueueNonThrowing {
            // Detach the PeerConnection's onDataChannel callback first so libdatachannel
            // cannot hand us any new IncomingDataChannel handles mid-teardown.
            if pcHandle >= 0 {
                rtcSetDataChannelCallback(pcHandle, nil)
                rtcSetStateChangeCallback(pcHandle, nil)
                rtcSetIceStateChangeCallback(pcHandle, nil)
                rtcSetGatheringStateChangeCallback(pcHandle, nil)
                rtcSetLocalDescriptionCallback(pcHandle, nil)
                rtcSetLocalCandidateCallback(pcHandle, nil)
            }
            detachAndDeleteDataChannel(ddpHandle)
            detachAndDeleteDataChannel(ctrlHandle)
            detachAndDeleteDataChannel(adminHandle)
            if pcHandle >= 0 {
                _ = rtcClosePeerConnection(pcHandle)
                _ = rtcDeletePeerConnection(pcHandle)
            }
        }

        ddpContinuation.finish()
        ctrlContinuation.finish()
        adminContinuation.finish()
    }

    // MARK: - Internal C Callback Handlers

    fileprivate func handlePCStateChange(_ newState: rtcState) {
        guard !isClosed else { return }
        pcState = newState
        webrtcLogger.debug("WebRTC PC state=\(newState.rawValue) for peer \(peerID.prefix(12))")
        switch newState {
        case RTC_CONNECTED:
            refreshSelectedPairRelayStatus()
            updateEffectiveConnectionState()
        case RTC_CONNECTING, RTC_NEW:
            if !state.isConnected { state = .connecting }
        case RTC_FAILED:
            if turnConfig?.isConfigured != true {
                state = .natBlockedTurnNeeded
            } else {
                state = .offline
            }
            adminOpen = false
            adminContinuation.finish()
        case RTC_DISCONNECTED, RTC_CLOSED:
            state = .offline
            if newState == RTC_CLOSED {
                adminOpen = false
                adminContinuation.finish()
            }
        default:
            break
        }
    }

    fileprivate func handleICEStateChange(_ iceState: rtcIceState) {
        guard !isClosed else { return }
        if iceState == RTC_ICE_CONNECTED || iceState == RTC_ICE_COMPLETED {
            refreshSelectedPairRelayStatus()
            updateEffectiveConnectionState()
        } else if iceState == RTC_ICE_FAILED {
            if turnConfig?.isConfigured != true {
                state = .natBlockedTurnNeeded
            }
        }
    }

    fileprivate func handleGatheringStateChange(_ gatheringState: rtcGatheringState) {
        guard !isClosed else { return }
        if gatheringState == RTC_GATHERING_COMPLETE {
            gatheringComplete = true
            let waiters = gatherWaiters
            gatherWaiters.removeAll()
            pendingGatherWaiterIDs.removeAll()
            cancelledGatherWaiterIDs.removeAll()
            for w in waiters { w.cont.resume() }
        }
    }

    fileprivate func handleLocalDescription(sdp: String, type: String) {
        guard !isClosed else { return }
        _ = type
        lastLocalDescriptionSDP = sdp
        let waiters = localDescWaiters
        localDescWaiters.removeAll()
        for w in waiters { w.resume(returning: sdp) }
    }

    fileprivate func handleLocalCandidate(candidate: String, mid: String) {
        guard !isClosed else { return }
        onTrickleCandidate?(candidate, mid)
    }

    fileprivate func handleIncomingDataChannel(dc: Int32, label: String) async {
        guard !isClosed, let box = callbackBox else {
            await runOnRTCQueueNonThrowing { detachAndDeleteDataChannel(dc) }
            return
        }
        let lower = label.lowercased()
        let isDDP = (lower == Self.ddpChannelLabel)
        let isCtrl = (lower == Self.ctrlChannelLabel)
        let isAdmin = (lower == Self.adminChannelLabel)

        if isDDP && ddpDC < 0 {
            ddpDC = dc
        } else if isCtrl && ctrlDC < 0 {
            ctrlDC = dc
        } else if isAdmin && adminDC < 0 {
            adminDC = dc
        } else {
            // Unknown or repeated label.
            await runOnRTCQueueNonThrowing { detachAndDeleteDataChannel(dc) }
            return
        }

        WebRTCCallbackRegistry.register(handle: dc, box: box)
        let alreadyOpen: Bool = await runOnRTCQueueNonThrowing {
            rtcSetOpenCallback(dc, rtcOnDCOpen)
            rtcSetClosedCallback(dc, rtcOnDCClosed)
            rtcSetErrorCallback(dc, rtcOnDCError)
            rtcSetMessageCallback(dc, rtcOnDCMessage)
            return rtcIsOpen(dc)
        }
        if alreadyOpen {
            await handleDataChannelOpen(dc: dc)
        }
    }

    fileprivate func handleDataChannelOpen(dc: Int32) async {
        guard !isClosed else { return }
        webrtcLogger.debug("WebRTC DataChannel open dc=\(dc) (ddp=\(ddpDC), ctrl=\(ctrlDC)) for peer \(peerID.prefix(12))")
        if dc == ddpDC {
            ddpOpen = true
            let queued = pendingOutgoingDDP
            pendingOutgoingDDP.removeAll()
            for pkt in queued {
                _ = try? await sendBinary(pkt, on: dc, sealer: securedChannels().ddpSealer)
            }
        } else if dc == ctrlDC {
            // The channel counts as open only once the queue is empty, so that a message sent
            // meanwhile joins the queue instead of overtaking it.
            while !pendingOutgoingCtrl.isEmpty {
                _ = try? await sendBinary(pendingOutgoingCtrl.removeFirst(), on: dc, sealer: securedChannels().ctrlSealer)
            }
            ctrlOpen = !isClosed && dc == ctrlDC
        } else if dc == adminDC {
            while !pendingOutgoingAdmin.isEmpty {
                _ = try? await sendBinary(pendingOutgoingAdmin.removeFirst(), on: dc)
            }
            adminOpen = !isClosed && dc == adminDC
        }
        refreshSelectedPairRelayStatus()
        updateEffectiveConnectionState()
    }

    fileprivate func handleDataChannelClosed(dc: Int32) {
        guard !isClosed else { return }
        if dc == ddpDC { ddpOpen = false }
        if dc == ctrlDC { ctrlOpen = false }
        if dc == adminDC {
            adminOpen = false
            adminContinuation.finish()
        }
        if !ddpOpen && !ctrlOpen && !adminOpen {
            state = .offline
        }
    }

    fileprivate func handleDataChannelError(dc: Int32, message: String) {
        webrtcLogger.warning("WebRTC DataChannel \(dc) error for peer \(peerID.prefix(12)): \(message)")
    }

    fileprivate func handleDataChannelMessage(dc: Int32, data: Data) async {
        guard !isClosed else { return }
        if dc == ctrlDC {
            guard let message = try? security?.ctrlOpener.open(data) else {
                // The channel is reliable and in order, so this is no accident.
                webrtcLogger.warning("Closing the connection to peer \(peerID.prefix(12)): a control message was altered")
                await close()
                return
            }
            // Reading the stream releases only the bytes of the message.
            inboundBudget.release(bytes: data.count - message.count)
            ctrlContinuation.yield(message)
        } else if dc == adminDC {
            adminContinuation.yield(data)
        } else {
            // The `"ddp"` stream drops its oldest datagrams instead of waiting for its reader.
            inboundBudget.release(data.count)
            if dc == ddpDC, data.count <= Self.maxDatagramBytes + SecureRecord.overhead,
               let datagram = try? security?.ddpOpener.open(data) {
                ddpContinuation.yield(datagram)
            }
        }
    }

    fileprivate func closeAfterOverflow() async {
        webrtcLogger.warning("WebRTC peer \(peerID.prefix(12)) sent more unread data than allowed; closing the connection")
        await close()
    }

    // MARK: - Helpers

    /// The bytes on `"ddp"` that the peer has not taken yet.
    var unsentDatagramBytes: Int { Int(rtcGetBufferedAmount(ddpDC)) }

    private func securedChannels() throws -> ChannelSecurity {
        guard let security else { throw PeerTransportError.closed }
        return security
    }

    /// - Parameter maxUnsent: The most bytes that may wait on the channel because the peer's receive window
    ///   (RFC 9260 §6.1) or the line is full. libdatachannel keeps them in memory without a limit.
    /// - Returns: false if more than that wait already. The message is then neither sealed nor sent.
    /// - Throws: ``PeerTransportError/invalidPacket`` for a message that is too long. It must not be sealed first: the
    ///   other side closes the connection when a record is missing (`docs/P2P_PROTOCOL.md` §4.4).
    @discardableResult
    private func sendBinary(
        _ message: Data, on dc: Int32, sealer: ChannelSealer? = nil, maxUnsent: Int = .max
    ) async throws -> Bool {
        guard message.count + (sealer == nil ? 0 : SecureRecord.overhead) <= Self.maxMessageBytes else {
            throw PeerTransportError.invalidPacket
        }
        // Checked in the same step as the send, so that messages keep their order.
        let err: Int32? = try await runOnRTCQueue {
            guard Int(rtcGetBufferedAmount(dc)) <= maxUnsent else { return nil }
            let payload = try sealer?.seal(message) ?? message
            let count = payload.count
            if count == 0 {
                var zero: CChar = 0
                return rtcSendMessage(dc, &zero, 0)
            }
            return payload.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: CChar.self).baseAddress else {
                    return Int32(RTC_ERR_INVALID)
                }
                return rtcSendMessage(dc, base, Int32(count))
            }
        }
        guard let err else { return false }
        guard err == RTC_ERR_SUCCESS else {
            throw PeerTransportError.closed
        }
        return true
    }

    private func updateEffectiveConnectionState() {
        guard !isClosed else { return }
        // Connected once the primary DDP channel is open and the kind of path is known, which the user is told.
        if ddpOpen, let detectedRelayedPath {
            let relayed = isRelayed || detectedRelayedPath
            state = relayed ? .connectedRelayed(latencyMs: nil) : .connectedDirect(latencyMs: nil)
        }
    }

    private func refreshSelectedPairRelayStatus() {
        let handle = pc
        guard handle >= 0 else { return }
        Task {
            let relayed: Bool = await runOnRTCQueueNonThrowing {
                var localBuf = [CChar](repeating: 0, count: 512)
                var remoteBuf = [CChar](repeating: 0, count: 512)
                let rc = rtcGetSelectedCandidatePair(
                    handle,
                    &localBuf, Int32(localBuf.count),
                    &remoteBuf, Int32(remoteBuf.count)
                )
                guard rc >= 0 else { return false }
                let localStr = decodeCStringBuffer(localBuf)
                let remoteStr = decodeCStringBuffer(remoteBuf)
                return localStr.contains("typ relay") || remoteStr.contains("typ relay")
            }
            self.applySelectedPairRelayStatus(relayed)
        }
    }

    private func applySelectedPairRelayStatus(_ relayed: Bool) {
        detectedRelayedPath = relayed
        updateEffectiveConnectionState()
    }

    private func waitForGatheringComplete(timeoutMs: Int) async {
        if gatheringComplete || isClosed || Task.isCancelled { return }
        let waiterID = UUID()
        pendingGatherWaiterIDs.insert(waiterID)
        let timeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(max(100, timeoutMs)))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.resumeGatherWaiter(id: waiterID)
        }
        defer {
            timeoutTask.cancel()
            pendingGatherWaiterIDs.remove(waiterID)
            cancelledGatherWaiterIDs.remove(waiterID)
        }

        // Wait directly on this actor with cooperative cancellation so `timeoutMs`
        // is strictly honored instead of hanging a task group on an uncancellable continuation.
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                pendingGatherWaiterIDs.remove(waiterID)
                if gatheringComplete || isClosed || cancelledGatherWaiterIDs.remove(waiterID) != nil {
                    cont.resume()
                } else {
                    gatherWaiters.append((id: waiterID, cont: cont))
                }
            }
        } onCancel: {
            timeoutTask.cancel()
            Task { await self.resumeGatherWaiter(id: waiterID) }
        }
    }

    private func resumeGatherWaiter(id: UUID) {
        if let idx = gatherWaiters.firstIndex(where: { $0.id == id }) {
            let entry = gatherWaiters.remove(at: idx)
            entry.cont.resume()
        } else if pendingGatherWaiterIDs.contains(id) && !gatheringComplete && !isClosed {
            cancelledGatherWaiterIDs.insert(id)
        }
    }

    private func fetchCurrentLocalDescription(handle: Int32) async throws -> String {
        let sdp: String? = await runOnRTCQueueNonThrowing {
            let needed = rtcGetLocalDescription(handle, nil, 0)
            guard needed > 0 else { return nil }
            var buf = [CChar](repeating: 0, count: Int(needed) + 1)
            let written = rtcGetLocalDescription(handle, &buf, Int32(buf.count))
            guard written > 0 else { return nil }
            return decodeCStringBuffer(buf)
        }
        if let sdp, !sdp.isEmpty {
            return sdp
        }
        if let cached = lastLocalDescriptionSDP, !cached.isEmpty {
            return cached
        }
        throw PeerTransportError.stunFailed("Local WebRTC SDP description unavailable")
    }
}

#endif
