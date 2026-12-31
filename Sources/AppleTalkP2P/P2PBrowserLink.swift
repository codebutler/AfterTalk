// P2PBrowserLink.swift
// AppleTalkP2P
//
// What the browser build exchanges with `scripts/wasm/demo/p2p-bridge.mjs`: peers, inbox messages,
// host hooks, and the link that carries one peer's datagrams.

#if os(WASI)
public import AppleTalkRouter
public import Foundation

/// Browser/WASI peer snapshot pushed from `scripts/wasm/demo/p2p-bridge.mjs`
/// (`NostrRelayPool` + `RTCPeerConnection` DataChannel + optional `BroadcastChannel`).
public struct WASIBrowserPeerInfo: Sendable, Equatable {
    public let peerID: String
    public let encryptionPublicKeyHex: String
    public let displayName: String
    public let zoneName: String
    public let transport: String
    public let relayed: Bool
    public let latencyMs: Int?
    public let txFrames: Int
    public let rxFrames: Int

    public init(
        peerID: String,
        encryptionPublicKeyHex: String = "",
        displayName: String,
        zoneName: String,
        transport: String,
        relayed: Bool = false,
        latencyMs: Int? = nil,
        txFrames: Int = 0,
        rxFrames: Int = 0
    ) {
        self.peerID = peerID.lowercased()
        self.encryptionPublicKeyHex = encryptionPublicKeyHex.lowercased()
        self.displayName = displayName
        self.zoneName = zoneName
        self.transport = transport
        self.relayed = relayed
        self.latencyMs = latencyMs
        self.txFrames = txFrames
        self.rxFrames = rxFrames
    }
}

/// Verified incoming Nostr Trust Inbox message delivered from `p2p-bridge.mjs` to WASI `P2PManager`.
public struct WASIIncomingInboxMessage: Sendable, Equatable {
    public let kind: String
    public let fromPeerID: String
    public let fromEncryptionPublicKeyHex: String
    public let displayName: String
    public let zoneName: String
    public let note: String
    public let inviteToken: String?
    /// The sender says it found this node in the public Directory.
    public let viaDirectory: Bool
    /// The version the peer is on, for `other_version` and `unsupported_version`.
    public let protocolVersion: Int
    /// For `other_version`: the message was pairwise encrypted, so it is from `fromPeerID`.
    public let isAuthenticated: Bool

    public init(
        kind: String,
        fromPeerID: String,
        fromEncryptionPublicKeyHex: String,
        displayName: String,
        zoneName: String,
        note: String = "",
        inviteToken: String? = nil,
        viaDirectory: Bool = false,
        protocolVersion: Int = P2PProtocol.version,
        isAuthenticated: Bool = false
    ) {
        self.protocolVersion = protocolVersion
        self.isAuthenticated = isAuthenticated
        self.viaDirectory = viaDirectory
        self.kind = kind
        self.fromPeerID = fromPeerID.lowercased()
        self.fromEncryptionPublicKeyHex = fromEncryptionPublicKeyHex.lowercased()
        self.displayName = displayName
        self.zoneName = zoneName
        self.note = note
        self.inviteToken = inviteToken
    }
}

/// The page installed no way to open `wasm0`.
struct P2PBrowserBridgeUnavailable: LocalizedError {
    var errorDescription: String? { "browser wasm0 router bridge is unavailable" }
}

/// Host bridge hooks installed by `WASIVNetBridge` on WASI so `P2PManager` drives
/// the real browser Nostr + WebRTC / `BroadcastChannel` P2P fabric and bridges `wasm0`
/// into `AppleTalkRouter` + `P2PRouterPort` with zero `#if os(WASI)` inside
/// `AfterTalkGUI/Services/P2PService.swift` (`docs/P2P_PROTOCOL.md` §4.3, §7.2).
public struct WASIP2PBridgeHooks: Sendable {
    public let onStart: @Sendable (String, String, String, String, [String], [String], [(peerID: String, encPubHex: String, displayName: String)]) -> Void
    public let onStop: @Sendable () -> Void
    public let onUpdateConfig: @Sendable (String, String, String, String, [String], [String]) -> Void
    public let onAcceptSignal: @Sendable (String) -> Void
    public let onActionJSON: @Sendable (String) -> Void
    /// Sends one raw Long-Header AppleTalk DDP datagram (`13...599` bytes) to `peerID`
    /// over its WebRTC `"ddp"` DataChannel or same-browser `BroadcastChannel` link.
    public let onSendDDP: @Sendable (String, Data) -> Void
    /// Sends one UTF-8 JSON `P2PControlMessage` payload to `peerID` over its reliable
    /// `"ctrl"` DataChannel or same-browser `BroadcastChannel` control stream.
    public let onSendControl: @Sendable (String, Data) -> Void
    /// Constructs an `AppleTalkRouter` bridging `wasm0` (`EtherTalkRouterPort` over a
    /// dedicated `QueuedFrameDevice` tap) for automatic safe `.softSeed` local LAN bridging.
    public let makeAutoBridgeRouter: (@Sendable (AppleTalkRouterConfig) async throws -> P2PAutoBridgeRouter)?

    public init(
        onStart: @escaping @Sendable (String, String, String, String, [String], [String], [(peerID: String, encPubHex: String, displayName: String)]) -> Void,
        onStop: @escaping @Sendable () -> Void,
        onUpdateConfig: @escaping @Sendable (String, String, String, String, [String], [String]) -> Void,
        onAcceptSignal: @escaping @Sendable (String) -> Void,
        onActionJSON: @escaping @Sendable (String) -> Void,
        onSendDDP: @escaping @Sendable (String, Data) -> Void = { _, _ in },
        onSendControl: @escaping @Sendable (String, Data) -> Void = { _, _ in },
        makeAutoBridgeRouter: (@Sendable (AppleTalkRouterConfig) async throws -> P2PAutoBridgeRouter)? = nil
    ) {
        self.onStart = onStart
        self.onStop = onStop
        self.onUpdateConfig = onUpdateConfig
        self.onAcceptSignal = onAcceptSignal
        self.onActionJSON = onActionJSON
        self.onSendDDP = onSendDDP
        self.onSendControl = onSendControl
        self.makeAutoBridgeRouter = makeAutoBridgeRouter
    }
}

/// `PeerChannelLink` implementation bridging one browser WebRTC DataChannel (`"ddp"` + `"ctrl"`)
/// or same-browser `BroadcastChannel` peer into WASI `PeerChannelLinkFanout`, `P2PRouterPort`,
/// and `P2PAppleTalkService` (`docs/P2P_PROTOCOL.md` §4.2, §4.3, §5, §6).
final class WASIBrowserPeerChannelLink: PeerChannelLink, @unchecked Sendable {
    let peerID: String
    private let lock = NSLock()
    private var _isRelayed: Bool
    private var _latencyMs: Int?
    private var _isClosed = false

    let incomingDDP: AsyncStream<Data>
    let incomingControl: AsyncStream<Data>
    private let ddpCont: AsyncStream<Data>.Continuation
    private let ctrlCont: AsyncStream<Data>.Continuation

    var isRelayed: Bool {
        lock.withLock { _isRelayed }
    }

    init(peerID: String, isRelayed: Bool, latencyMs: Int?) {
        self.peerID = peerID.lowercased()
        self._isRelayed = isRelayed
        self._latencyMs = latencyMs
        let (dStream, dCont) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(2048))
        let (cStream, cCont) = AsyncStream.makeStream(of: Data.self)
        self.incomingDDP = dStream
        self.ddpCont = dCont
        self.incomingControl = cStream
        self.ctrlCont = cCont
    }

    /// Updates live direct/relayed and RTT telemetry pushed from `p2p-bridge.mjs`.
    func updateTelemetry(isRelayed: Bool, latencyMs: Int?) {
        lock.withLock {
            _isRelayed = isRelayed
            _latencyMs = latencyMs
        }
    }

    /// Feeds an inbound raw Long-Header DDP packet from JS into `incomingDDP`.
    func deliverDDP(_ payload: Data) {
        let closed = lock.withLock { _isClosed }
        guard !closed else { return }
        ddpCont.yield(payload)
    }

    /// Feeds an inbound UTF-8 JSON `P2PControlMessage` from JS into `incomingControl`.
    func deliverControl(_ payload: Data) {
        let closed = lock.withLock { _isClosed }
        guard !closed else { return }
        ctrlCont.yield(payload)
    }

    func connectionState() async -> PeerConnectionState {
        lock.withLock {
            if _isClosed { return .offline }
            return _isRelayed ? .connectedRelayed(latencyMs: _latencyMs) : .connectedDirect(latencyMs: _latencyMs)
        }
    }

    func sendDDP(_ payload: Data) async throws {
        let closed = lock.withLock { _isClosed }
        guard !closed else { throw PeerTransportError.closed }
        P2PManager.browserHooks?.onSendDDP(peerID, payload)
    }

    func sendControl(_ payload: Data) async throws {
        let closed = lock.withLock { _isClosed }
        guard !closed else { throw PeerTransportError.closed }
        P2PManager.browserHooks?.onSendControl(peerID, payload)
    }

    func restartICE() async {}

    func close() async {
        let shouldFinish = lock.withLock { () -> Bool in
            if _isClosed { return false }
            _isClosed = true
            return true
        }
        guard shouldFinish else { return }
        ddpCont.finish()
        ctrlCont.finish()
    }
}
#endif
