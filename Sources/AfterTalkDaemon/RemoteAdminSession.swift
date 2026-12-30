// RemoteAdminSession.swift
// AfterTalkDaemon
//
// Server-side CBOR control-plane dispatcher (`RemoteAdminServer`) and typed
// async RPC client (`RemoteAdminClient`) running over any ordered/reliable
// binary channel (WebRTC `"admin"` DataChannel, in-memory link, local control
// socket, or Phase 4 HTTPS/WSS `/ws`).

#if !os(WASI)

public import Foundation
import Logging
public import AppleTalkP2P
import NIOCore
import NIOPosix

// MARK: - Abstract Binary Frame Channel

/// Ordered, reliable binary frame transport carrying Plane 1 (CBOR control)
/// and Plane 2 (multiplexed binary tunnel) frames.
public protocol AdminFrameTransport: Sendable {
    var incomingFrames: AsyncStream<Data> { get }
    func sendFrame(_ data: Data) async throws
    func close() async
}

/// Adapts any ``PeerChannelLink`` (such as `WebRTCDataChannelTransport` or
/// `InMemoryPeerChannelLink`) so its dedicated `"admin"` DataChannel acts as
/// an ``AdminFrameTransport`` without disturbing `"ddp"` or `"ctrl"`.
public struct PeerAdminChannelAdapter: AdminFrameTransport, Sendable {
    private let link: any PeerChannelLink

    public init(link: any PeerChannelLink) {
        self.link = link
    }

    public var incomingFrames: AsyncStream<Data> {
        link.incomingAdmin
    }

    public func sendFrame(_ data: Data) async throws {
        try await link.sendAdmin(data)
    }

    public func close() async {
        await link.close()
    }
}

// MARK: - Remote Host Directory Browser (Sandboxed to Allowed Roots)

/// Lists directories on the remote daemon host for the `Choose Folder on <Host>`
/// Platinum modal, enforcing `remoteManagement.allowedBrowseRoots` when configured.
public enum RemoteHostPathBrowser {

    /// Resolves effective allowed browse roots (configured roots, or home + `/` fallback).
    public static func effectiveAllowedRoots(for config: DaemonConfig) -> [String] {
        let configured = config.remoteManagement.allowedBrowseRoots
            .map { URL(fileURLWithPath: DaemonConfigStore.expandPath($0)).standardizedFileURL.path }
            .filter { !$0.isEmpty }
        if !configured.isEmpty {
            return Array(Set(configured)).sorted()
        }
        return [FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path]
    }

    /// Returns a ``RemoteHostDirectoryListing`` for `requestedPath` (or the first allowed root if `nil`).
    public static func browse(path requestedPath: String?, config: DaemonConfig) throws -> RemoteHostDirectoryListing {
        let allowedRoots = effectiveAllowedRoots(for: config)
        let rawTarget: String
        if let req = requestedPath?.trimmingCharacters(in: .whitespacesAndNewlines), !req.isEmpty {
            rawTarget = DaemonConfigStore.expandPath(req)
        } else {
            rawTarget = allowedRoots.first ?? FileManager.default.homeDirectoryForCurrentUser.path
        }

        let resolvedURL = URL(fileURLWithPath: rawTarget).resolvingSymlinksInPath().standardizedFileURL
        let resolvedPath = resolvedURL.path

        // Enforce allowed browse roots strictly when configured.
        let isAllowed = allowedRoots.contains { root in
            let rootNorm = URL(fileURLWithPath: root).resolvingSymlinksInPath().standardizedFileURL.path
            return resolvedPath == rootNorm || resolvedPath.hasPrefix(rootNorm.hasSuffix("/") ? rootNorm : rootNorm + "/")
        }
        if !isAllowed {
            throw DaemonError.unauthorized("Path '\(resolvedPath)' is outside the daemon's allowed browse roots.")
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolvedPath, isDirectory: &isDir), isDir.boolValue else {
            throw DaemonError.invalidArgument("Directory does not exist: \(resolvedPath)")
        }

        let fm = FileManager.default
        let urls = try fm.contentsOfDirectory(
            at: resolvedURL,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isReadableKey, .isWritableKey],
            options: [.skipsHiddenFiles]
        )

        let entries: [RemoteHostDirectoryEntry] = urls.compactMap { url in
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isReadableKey, .isWritableKey])
            return RemoteHostDirectoryEntry(
                name: url.lastPathComponent,
                fullPath: url.path,
                isDirectory: vals?.isDirectory ?? false,
                sizeBytes: UInt64(max(0, vals?.fileSize ?? 0)),
                modifiedAt: vals?.contentModificationDate,
                isReadable: vals?.isReadable ?? true,
                isWritable: vals?.isWritable ?? false
            )
        }.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        let parentCandidate = resolvedURL.deletingLastPathComponent().path
        let parentAllowed = parentCandidate != resolvedPath && allowedRoots.contains { root in
            let rootNorm = URL(fileURLWithPath: root).resolvingSymlinksInPath().standardizedFileURL.path
            return parentCandidate == rootNorm || parentCandidate.hasPrefix(rootNorm.hasSuffix("/") ? rootNorm : rootNorm + "/")
        }

        return RemoteHostDirectoryListing(
            path: resolvedPath,
            parentPath: parentAllowed ? parentCandidate : nil,
            allowedRoots: allowedRoots,
            entries: entries
        )
    }
}

// MARK: - Daemon-Side CBOR Control-Plane Dispatcher

/// Dispatches incoming CBOR ``DaemonRequest`` envelopes against a ``DaemonSupervisor``
/// and persisted `daemon.json`, enforcing `AdminRole` (`admin` vs `read_only`) on every call.
public actor RemoteAdminDispatcher {
    private let supervisor: DaemonSupervisor
    private let daemonIdentity: NodeIdentity
    private let configURL: URL?
    private let pid: Int32
    private var configSnapshot: DaemonConfig
    private let logger = Logger(label: "com.codebutler.aftertalk.daemon.admin")

    public init(
        supervisor: DaemonSupervisor,
        daemonIdentity: NodeIdentity,
        config: DaemonConfig,
        configURL: URL? = nil,
        pid: Int32 = 0
    ) {
        self.supervisor = supervisor
        self.daemonIdentity = daemonIdentity
        self.configSnapshot = config
        self.configURL = configURL
        self.pid = pid
    }

    public func currentConfig() -> DaemonConfig {
        configSnapshot
    }

    /// Generates and persists a single-use `aftadmin1...` invite key on the daemon.
    public func createInvite(
        role: AdminRole,
        label: String,
        ttlSeconds: Int = AdminPairingAuthority.defaultInviteTTLSeconds
    ) throws -> AdminInviteCreated {
        let (_, pending, created) = try AdminPairingAuthority.generateInvite(
            daemonIdentity: daemonIdentity,
            hostName: configSnapshot.hostName,
            role: role,
            label: label,
            ttlSeconds: ttlSeconds
        )
        configSnapshot.remoteManagement.pendingInvites.append(pending)
        if let configURL {
            try DaemonConfigStore.save(configSnapshot, to: configURL)
        }
        return created
    }

    /// Reloads `remoteManagement` invites and authorized admin keys from `daemon.json`
    /// on disk so `aft daemon invite` and `aft daemon keys revoke` take effect immediately
    /// without restarting the running daemon process.
    private func syncRemoteManagementFromDisk() {
        guard let configURL,
              let onDisk = try? DaemonConfigStore.load(from: configURL) else { return }
        configSnapshot.remoteManagement.pendingInvites = onDisk.remoteManagement.pendingInvites
        configSnapshot.remoteManagement.authorizedAdmins = onDisk.remoteManagement.authorizedAdmins
        configSnapshot.remoteManagement.allowedBrowseRoots = onDisk.remoteManagement.allowedBrowseRoots
        configSnapshot.remoteManagement.allowMCPTunneling = onDisk.remoteManagement.allowMCPTunneling
    }

    /// Verifies and burns a single-use pairing request, persisting the newly authorized admin key.
    public func handlePairingRequest(_ request: AdminPairingRequest) throws -> AdminPairingResult {
        syncRemoteManagementFromDisk()
        let result = try AdminPairingAuthority.verifyAndConsumePairing(
            request: request,
            daemonIdentity: daemonIdentity,
            config: &configSnapshot
        )
        if let configURL {
            try DaemonConfigStore.save(configSnapshot, to: configURL)
        }
        return result
    }

    /// Authorizes a peer ID against `configSnapshot.remoteManagement.authorizedAdmins`.
    public func roleForPeer(_ peerID: String) -> AdminRole? {
        syncRemoteManagementFromDisk()
        return AdminPairingAuthority.roleForClient(peerID: peerID, in: configSnapshot)
    }

    /// Serves a single authenticated admin session loop over an ``AdminFrameTransport``.
    /// Binary tunnel frames (Plane 2, `0x02`) are forwarded to `onBinaryTunnelFrame` when supplied.
    public func serve(
        transport: any AdminFrameTransport,
        authenticatedRole: AdminRole,
        onBinaryTunnelFrame: (@Sendable (Data) async -> Void)? = nil
    ) async {
        for await frame in transport.incomingFrames {
            guard let kind = AdminWireFraming.peekKind(frame) else { continue }
            switch kind {
            case .cborControl:
                do {
                    let envelope = try AdminWireFraming.decodeControl(frame)
                    guard case .request(let reqID, let req) = envelope else { continue }
                    let response = await handle(request: req, role: authenticatedRole)
                    let replyFrame = try AdminWireFraming.encodeControl(.response(id: reqID, response: response))
                    try await transport.sendFrame(replyFrame)
                } catch {
                    logger.warning("Failed to process CBOR control frame: \(error.localizedDescription)")
                }
            case .binaryTunnel:
                await onBinaryTunnelFrame?(frame)
            }
        }
    }

    /// Executes one ``DaemonRequest`` with `role` enforcement and returns a ``DaemonResponse``.
    public func handle(request: DaemonRequest, role: AdminRole) async -> DaemonResponse {
        if request.requiresAdminRole && role != .admin {
            return .error(
                code: "forbidden",
                message: "This operation requires the 'admin' role (current session is 'read_only')."
            )
        }

        do {
            switch request {
            case .hello(_, _, _):
                let status = await supervisor.runtimeStatus(pid: pid, configPath: configURL?.path)
                return .helloAck(
                    hostName: configSnapshot.hostName,
                    hostID: configSnapshot.hostID,
                    role: role,
                    protocolVersion: AdminWireFraming.protocolVersion,
                    capabilities: status.capabilities
                )

            case .getStatus:
                let status = await supervisor.runtimeStatus(pid: pid, configPath: configURL?.path)
                return .status(status)

            case .getCapabilities:
                let status = await supervisor.runtimeStatus(pid: pid, configPath: configURL?.path)
                return .capabilities(status.capabilities)

            case .getConfig:
                // Never send pending invite hashes to read-only viewers.
                var safeConfig = configSnapshot
                if role != .admin {
                    safeConfig.remoteManagement.pendingInvites = []
                }
                return .config(safeConfig)

            case .listServices(let kind):
                let list = await supervisor.listServiceSummaries(kind: kind)
                return .services(list)

            case .startService(let kind, let cfg, let sid):
                let val = try await supervisor.startService(kind: kind, config: cfg, serviceID: sid)
                return .value(val)

            case .stopService(let sid, let grace, let msg):
                let val = try await supervisor.stopService(serviceID: sid, graceSeconds: grace, message: msg)
                return .value(val)

            case .restartService(let sid):
                let val = try await supervisor.restartService(serviceID: sid)
                return .value(val)

            case .serviceStatus(let sid):
                let val = try await supervisor.serviceStatus(serviceID: sid)
                return .value(val)

            case .serviceAction(let sid, let action, let params):
                let val = try await supervisor.serviceAction(serviceID: sid, action: action, params: params)
                return .value(val)

            case .browseHostPath(let path):
                let listing = try RemoteHostPathBrowser.browse(path: path, config: configSnapshot)
                return .hostDirectory(listing)

            case .listAuthorizedAdmins:
                return .authorizedAdmins(configSnapshot.remoteManagement.authorizedAdmins)

            case .createAdminInvite(let inviteRole, let label, let ttl):
                let created = try createInvite(role: inviteRole, label: label, ttlSeconds: ttl)
                return .adminInvite(created)

            case .revokeAuthorizedAdmin(let peerID):
                let before = configSnapshot.remoteManagement.authorizedAdmins.count
                configSnapshot.remoteManagement.authorizedAdmins.removeAll {
                    $0.peerID.caseInsensitiveCompare(peerID) == .orderedSame
                        || $0.fingerprint.caseInsensitiveCompare(peerID) == .orderedSame
                }
                guard configSnapshot.remoteManagement.authorizedAdmins.count != before else {
                    return .error(code: "not_found", message: "Authorized admin key '\(peerID)' not found.")
                }
                if let configURL {
                    try DaemonConfigStore.save(configSnapshot, to: configURL)
                }
                return .authorizedAdmins(configSnapshot.remoteManagement.authorizedAdmins)

            case .updateRemoteManagementConfig(let allowP2P, let allowMCP, let lanEnabled, let lanPort, let roots):
                if let allowP2P { configSnapshot.remoteManagement.allowP2P = allowP2P }
                if let allowMCP { configSnapshot.remoteManagement.allowMCPTunneling = allowMCP }
                if let lanEnabled { configSnapshot.remoteManagement.lanFallback.enabled = lanEnabled }
                if let lanPort { configSnapshot.remoteManagement.lanFallback.port = lanPort }
                if let roots { configSnapshot.remoteManagement.allowedBrowseRoots = roots }
                if let configURL {
                    try DaemonConfigStore.save(configSnapshot, to: configURL)
                }
                return .config(configSnapshot)

            case .ping(let nonce):
                return .pong(nonce: nonce, serverTime: Date())
            }
        } catch {
            return .error(code: "operation_failed", message: error.localizedDescription)
        }
    }
}

// MARK: - Typed Async CBOR RPC Client

/// Async RPC client speaking Plane 1 CBOR control envelopes over an ``AdminFrameTransport``.
public actor RemoteAdminClient {
    private let transport: any AdminFrameTransport
    private var nextRequestID: UInt64 = 1
    private var pending: [UInt64: CheckedContinuation<DaemonResponse, any Error>] = [:]
    private var receiveTask: Task<Void, Never>?
    private var onEvent: (@Sendable (DaemonEvent) async -> Void)?
    private var onBinaryTunnelFrame: (@Sendable (Data) async -> Void)?
    private var isClosed = false

    public init(
        transport: any AdminFrameTransport,
        onEvent: (@Sendable (DaemonEvent) async -> Void)? = nil,
        onBinaryTunnelFrame: (@Sendable (Data) async -> Void)? = nil
    ) {
        self.transport = transport
        self.onEvent = onEvent
        self.onBinaryTunnelFrame = onBinaryTunnelFrame
    }

    public func setHandlers(
        onEvent: (@Sendable (DaemonEvent) async -> Void)? = nil,
        onBinaryTunnelFrame: (@Sendable (Data) async -> Void)? = nil
    ) {
        if let onEvent { self.onEvent = onEvent }
        if let onBinaryTunnelFrame { self.onBinaryTunnelFrame = onBinaryTunnelFrame }
    }

    /// Starts the background receive loop consuming incoming CBOR responses, events,
    /// and multiplexed binary tunnel frames from `transport`.
    public func start() {
        guard receiveTask == nil, !isClosed else { return }
        receiveTask = Task { [weak self] in
            guard let self else { return }
            await self.runReceiveLoop()
        }
    }

    private func runReceiveLoop() async {
        for await frame in transport.incomingFrames {
            guard let kind = AdminWireFraming.peekKind(frame) else { continue }
            switch kind {
            case .cborControl:
                guard let envelope = try? AdminWireFraming.decodeControl(frame) else { continue }
                switch envelope {
                case .response(let id, let resp):
                    if let cont = pending.removeValue(forKey: id) {
                        cont.resume(returning: resp)
                    }
                case .event(let ev):
                    await onEvent?(ev)
                case .request:
                    break
                }
            case .binaryTunnel:
                await onBinaryTunnelFrame?(frame)
            }
        }
        failAllPending(with: DaemonError.operationFailed("Remote daemon connection closed."))
    }

    /// Attaches a ``BinaryTunnelMultiplexer`` to this client's Plane 2 frames so
    /// callers can open `.mcp`, `.fileUpload`, `.fileDownload`, and protocol tunnels.
    public func makeBinaryTunnelMultiplexer(
        onOpenChannel: BinaryTunnelMultiplexer.OpenHandler? = nil
    ) -> BinaryTunnelMultiplexer {
        let mux = BinaryTunnelMultiplexer(
            isClient: true,
            sendRawFrame: { [weak self] frame in
                guard let self else { throw DaemonError.operationFailed("RemoteAdminClient deallocated.") }
                try await self.sendBinaryTunnelFrame(frame)
            },
            onOpenChannel: onOpenChannel
        )
        self.onBinaryTunnelFrame = { frame in
            await mux.handleIncomingFrame(frame)
        }
        return mux
    }

    /// Sends a raw Plane 2 binary tunnel frame directly onto the underlying transport.
    public func sendBinaryTunnelFrame(_ frame: Data) async throws {
        guard !isClosed else { throw DaemonError.operationFailed("Remote admin client is closed.") }
        try await transport.sendFrame(frame)
    }

    /// Sends a typed ``DaemonRequest`` and awaits the matching ``DaemonResponse``.
    public func call(_ request: DaemonRequest) async throws -> DaemonResponse {
        guard !isClosed else { throw DaemonError.operationFailed("Remote admin client is closed.") }
        if receiveTask == nil { start() }

        let reqID = nextRequestID
        nextRequestID += 1
        let frame = try AdminWireFraming.encodeControl(.request(id: reqID, request: request))

        return try await withCheckedThrowingContinuation { cont in
            pending[reqID] = cont
            Task {
                do {
                    try await transport.sendFrame(frame)
                } catch {
                    self.failRequest(id: reqID, error: error)
                }
            }
        }
    }

    private func failRequest(id: UInt64, error: any Error) {
        if let cont = pending.removeValue(forKey: id) {
            cont.resume(throwing: error)
        }
    }

    private func failAllPending(with error: any Error) {
        let all = pending
        pending.removeAll()
        for (_, cont) in all {
            cont.resume(throwing: error)
        }
    }

    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        receiveTask?.cancel()
        receiveTask = nil
        failAllPending(with: DaemonError.operationFailed("Remote admin client closed."))
        await transport.close()
    }
}

// MARK: - Local Length-Prefixed Admin Socket Server & Client (Real Subprocess / Loopback P2P Pairing & RPC)

/// Length-prefixed TCP/loopback admin transport used for direct local/LAN pairing
/// & real multi-process testing (4-byte big-endian length + frame bytes).
///
/// Handshake:
/// - Client sends frame 0: CBOR `AdminDirectHandshake` (either `.pair(AdminPairingRequest)`
///   or `.auth(clientPeerID:signature:nonce:)`).
/// - Server validates pairing (burning the single-use `aftadmin1...` key!) or mutual
///   Ed25519 signature against `authorizedAdmins`, replies with CBOR `AdminDirectHandshakeAck`,
///   and switches immediately into the identical Plane 1 CBOR + Plane 2 binary-tunnel loop.
public enum AdminDirectHandshake: Codable, Equatable, Sendable {
    case pair(AdminPairingRequest)
    case auth(clientPeerID: String, clientPublicKeyHex: String, nonce: Data, signature: Data)
}

public enum AdminDirectHandshakeAck: Codable, Equatable, Sendable {
    case accepted(
        hostName: String,
        hostID: String,
        daemonPeerID: String,
        role: AdminRole,
        pairingResult: AdminPairingResult?
    )
    case rejected(String)
}

/// SwiftNIO non-blocking length-prefixed framing server exposing ``RemoteAdminDispatcher``
/// and a per-session ``BinaryTunnelMultiplexer`` on a local TCP endpoint (never blocks
/// Swift's cooperative thread pool).
public actor LocalAdminControlServer {
    public typealias TunnelOpenHandler = @Sendable (BinaryTunnelChannel, BinaryTunnelOpenRequest, AdminRole) async -> BinaryTunnelOpenAck

    private let dispatcher: RemoteAdminDispatcher
    private let daemonIdentity: NodeIdentity
    private let bindHost: String
    private let requestedPort: UInt16
    private let group: MultiThreadedEventLoopGroup
    private var serverChannel: (any Channel)?
    public private(set) var boundPort: UInt16 = 0
    private var onOpenTunnelChannel: TunnelOpenHandler?

    public init(
        dispatcher: RemoteAdminDispatcher,
        daemonIdentity: NodeIdentity,
        bindHost: String = "127.0.0.1",
        port: UInt16 = 0,
        onOpenTunnelChannel: TunnelOpenHandler? = nil
    ) {
        self.dispatcher = dispatcher
        self.daemonIdentity = daemonIdentity
        self.bindHost = bindHost
        self.requestedPort = port
        self.group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        self.onOpenTunnelChannel = onOpenTunnelChannel
    }

    public func setTunnelOpenHandler(_ handler: TunnelOpenHandler?) {
        self.onOpenTunnelChannel = handler
    }

    public func start() async throws -> UInt16 {
        let disp = dispatcher
        let identity = daemonIdentity
        let openHandler = onOpenTunnelChannel

        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(.backlog, value: 64)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                let (stream, cont) = AsyncStream.makeStream(of: Data.self)
                let handler = LengthPrefixedFrameHandler(continuation: cont)
                return channel.pipeline.addHandler(handler).map {
                    let transport = NIOAdminFrameTransport(channel: channel, incomingFrames: stream)
                    Task {
                        await Self.runAdminSession(
                            transport: transport,
                            dispatcher: disp,
                            daemonIdentity: identity,
                            onOpenTunnelChannel: openHandler
                        )
                    }
                }
            }

        let ch = try await bootstrap.bind(host: bindHost, port: Int(requestedPort)).get()
        self.serverChannel = ch
        self.boundPort = UInt16(ch.localAddress?.port ?? Int(requestedPort))
        return self.boundPort
    }

    public func stop() async {
        if let ch = serverChannel {
            try? await ch.close().get()
            serverChannel = nil
        }
        try? await group.shutdownGracefully()
    }

    internal static func runAdminSession(
        transport: any AdminFrameTransport,
        dispatcher: RemoteAdminDispatcher,
        daemonIdentity: NodeIdentity,
        onOpenTunnelChannel: TunnelOpenHandler?
    ) async {
        var iterator = transport.incomingFrames.makeAsyncIterator()
        guard let firstFrame = await iterator.next() else {
            await transport.close()
            return
        }

        let role: AdminRole
        do {
            let handshake = try CBORCodableDecoder().decode(AdminDirectHandshake.self, from: firstFrame)
            let cfg = await dispatcher.currentConfig()
            switch handshake {
            case .pair(let req):
                let result = try await dispatcher.handlePairingRequest(req)
                role = result.role
                let ack = AdminDirectHandshakeAck.accepted(
                    hostName: result.hostName,
                    hostID: result.hostID,
                    daemonPeerID: result.daemonPeerID,
                    role: result.role,
                    pairingResult: result
                )
                try await transport.sendFrame(try CBORCodableEncoder().encode(ack))

            case .auth(let clientPeerID, let pubHex, let nonce, let sig):
                let roleByPeer = await dispatcher.roleForPeer(clientPeerID)
                let roleByHex = await dispatcher.roleForPeer(pubHex)
                guard let authorizedRole = roleByPeer ?? roleByHex else {
                    let rej = AdminDirectHandshakeAck.rejected("Client Ed25519 key is not authorized on this daemon.")
                    try? await transport.sendFrame(try CBORCodableEncoder().encode(rej))
                    await transport.close()
                    return
                }
                guard let pubBytes = decodeHex(pubHex), pubBytes.count == 32 else {
                    let rej = AdminDirectHandshakeAck.rejected("Invalid client public key.")
                    try? await transport.sendFrame(try CBORCodableEncoder().encode(rej))
                    await transport.close()
                    return
                }
                var transcript = Data("aftertalk-admin-auth-v1".utf8)
                transcript.append(pubBytes)
                transcript.append(daemonIdentity.signingPublicKey)
                transcript.append(nonce)
                guard NodeIdentity.verify(signature: sig, for: transcript, publicKey: pubBytes) else {
                    let rej = AdminDirectHandshakeAck.rejected("Ed25519 mutual auth signature failed.")
                    try? await transport.sendFrame(try CBORCodableEncoder().encode(rej))
                    await transport.close()
                    return
                }
                role = authorizedRole
                let ack = AdminDirectHandshakeAck.accepted(
                    hostName: cfg.hostName,
                    hostID: cfg.hostID,
                    daemonPeerID: daemonIdentity.peerCode,
                    role: authorizedRole,
                    pairingResult: nil
                )
                try await transport.sendFrame(try CBORCodableEncoder().encode(ack))
            }
        } catch {
            let rej = AdminDirectHandshakeAck.rejected(error.localizedDescription)
            try? await transport.sendFrame(try CBORCodableEncoder().encode(rej))
            await transport.close()
            return
        }

        // Per-session Plane 2 BinaryTunnelMultiplexer (handles file_upload, file_download, mcp, and protocol tunnels).
        let sessionRole = role
        let mux = BinaryTunnelMultiplexer(
            isClient: false,
            sendRawFrame: { frame in
                try await transport.sendFrame(frame)
            },
            onOpenChannel: { channel, req in
                let cfg = await dispatcher.currentConfig()
                switch req.kind {
                case .fileUpload:
                    return ChunkedFileTransfer.acceptUpload(channel: channel, request: req, config: cfg, role: sessionRole)
                case .fileDownload:
                    return ChunkedFileTransfer.acceptDownload(channel: channel, request: req, config: cfg)
                default:
                    if let custom = onOpenTunnelChannel {
                        return await custom(channel, req, sessionRole)
                    }
                    return BinaryTunnelOpenAck(ok: false, error: "Unsupported tunnel kind '\(req.kind.rawValue)'.")
                }
            }
        )

        // Dispatch subsequent CBOR control frames and Plane 2 binary tunnel frames.
        while let frame = await iterator.next() {
            guard let kind = AdminWireFraming.peekKind(frame) else { continue }
            switch kind {
            case .cborControl:
                if let env = try? AdminWireFraming.decodeControl(frame),
                   case .request(let reqID, let req) = env {
                    let resp = await dispatcher.handle(request: req, role: role)
                    if let out = try? AdminWireFraming.encodeControl(.response(id: reqID, response: resp)) {
                        try? await transport.sendFrame(out)
                    }
                }
            case .binaryTunnel:
                await mux.handleIncomingFrame(frame)
            }
        }
        await mux.closeAll()
        await transport.close()
    }
}

/// Connects a client to ``LocalAdminControlServer`` using either a single-use
/// `aftadmin1...` pairing key or a previously paired Ed25519 `NodeIdentity`.
public enum LocalAdminControlClientConnector {

    public static func connectAndPair(
        host: String,
        port: UInt16,
        clientIdentity: NodeIdentity,
        clientLabel: String,
        pairingKey: AdminPairingKey
    ) async throws -> (client: RemoteAdminClient, ack: AdminDirectHandshakeAck) {
        let req = try AdminPairingAuthority.makePairingRequest(
            clientIdentity: clientIdentity,
            clientLabel: clientLabel,
            pairingKey: pairingKey
        )
        return try await connect(host: host, port: port, handshake: .pair(req))
    }

    internal static func makeAuthHandshake(
        clientIdentity: NodeIdentity,
        daemonPeerID: String
    ) throws -> AdminDirectHandshake {
        guard let daemonPub = resolvePeerPubKey(daemonPeerID) else {
            throw DaemonError.invalidArgument("Invalid daemon peer ID '\(daemonPeerID)'.")
        }
        let nonce = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        var transcript = Data("aftertalk-admin-auth-v1".utf8)
        transcript.append(clientIdentity.signingPublicKey)
        transcript.append(daemonPub)
        transcript.append(nonce)
        let sig = try clientIdentity.sign(transcript)
        return AdminDirectHandshake.auth(
            clientPeerID: clientIdentity.peerCode,
            clientPublicKeyHex: clientIdentity.peerID,
            nonce: nonce,
            signature: sig
        )
    }

    public static func connectAuthenticated(
        host: String,
        port: UInt16,
        clientIdentity: NodeIdentity,
        daemonPeerID: String
    ) async throws -> (client: RemoteAdminClient, ack: AdminDirectHandshakeAck) {
        let hs = try makeAuthHandshake(clientIdentity: clientIdentity, daemonPeerID: daemonPeerID)
        return try await connect(host: host, port: port, handshake: hs)
    }

    private static func connect(
        host: String,
        port: UInt16,
        handshake: AdminDirectHandshake
    ) async throws -> (client: RemoteAdminClient, ack: AdminDirectHandshakeAck) {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let (rawStream, cont) = AsyncStream.makeStream(of: Data.self)
        let bootstrap = ClientBootstrap(group: group)
            .channelInitializer { channel in
                channel.pipeline.addHandler(LengthPrefixedFrameHandler(continuation: cont))
            }
        let channel: any Channel
        do {
            channel = try await bootstrap.connect(host: host, port: Int(port)).get()
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }

        let transport = NIOAdminFrameTransport(channel: channel, incomingFrames: rawStream, ownedGroup: group)
        try await transport.sendFrame(try CBORCodableEncoder().encode(handshake))

        var iter = rawStream.makeAsyncIterator()
        guard let ackBytes = await iter.next() else {
            await transport.close()
            throw DaemonError.operationFailed("Daemon closed connection before handshake acknowledgement.")
        }
        let ack = try CBORCodableDecoder().decode(AdminDirectHandshakeAck.self, from: ackBytes)
        if case .rejected(let reason) = ack {
            await transport.close()
            throw DaemonError.unauthorized(reason)
        }

        // Forward remaining frames from the iterator into a fresh stream for RemoteAdminClient.
        let (postStream, postCont) = AsyncStream.makeStream(of: Data.self)
        Task {
            var remaining = iter
            while let f = await remaining.next() {
                postCont.yield(f)
            }
            postCont.finish()
        }
        let postTransport = NIOAdminFrameTransport(channel: channel, incomingFrames: postStream, ownedGroup: group)
        let client = RemoteAdminClient(transport: postTransport)
        await client.start()
        return (client, ack)
    }

    internal static func resolvePeerPubKey(_ peerID: String) -> Data? {
        if let ref = try? NodeIdentity.parsePeerReference(peerID) {
            return ref.signingPublicKey
        }
        if let decoded = Bech32.decode(peerID), decoded.hrp == "aft", decoded.data.count >= 32 {
            return Data(decoded.data.prefix(32))
        }
        return decodeHex(peerID).flatMap { $0.count == 32 ? $0 : nil }
    }
}

// MARK: - SwiftNIO 4-Byte Length-Prefixed Frame Handler

private final class LengthPrefixedFrameHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let continuation: AsyncStream<Data>.Continuation
    private var buffer = Data()

    init(continuation: AsyncStream<Data>.Continuation) {
        self.continuation = continuation
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buf = unwrapInboundIn(data)
        if let bytes = buf.readBytes(length: buf.readableBytes) {
            buffer.append(contentsOf: bytes)
        }
        while buffer.count >= 4 {
            let s = buffer.startIndex
            let b0: UInt32 = UInt32(buffer[s]) << 24
            let b1: UInt32 = UInt32(buffer[s + 1]) << 16
            let b2: UInt32 = UInt32(buffer[s + 2]) << 8
            let b3: UInt32 = UInt32(buffer[s + 3])
            let len = Int(b0 | b1 | b2 | b3)
            guard len <= 16 * 1024 * 1024 else {
                context.close(promise: nil)
                return
            }
            guard buffer.count >= 4 + len else { break }
            let start = buffer.index(buffer.startIndex, offsetBy: 4)
            let end = buffer.index(start, offsetBy: len)
            let payload = Data(buffer[start..<end])
            buffer.removeFirst(4 + len)
            continuation.yield(payload)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        continuation.finish()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        continuation.finish()
        context.close(promise: nil)
    }
}

private final class NIOAdminFrameTransport: AdminFrameTransport, @unchecked Sendable {
    private let channel: any Channel
    let incomingFrames: AsyncStream<Data>
    private let ownedGroup: MultiThreadedEventLoopGroup?

    init(
        channel: any Channel,
        incomingFrames: AsyncStream<Data>,
        ownedGroup: MultiThreadedEventLoopGroup? = nil
    ) {
        self.channel = channel
        self.incomingFrames = incomingFrames
        self.ownedGroup = ownedGroup
    }

    func sendFrame(_ data: Data) async throws {
        var buf = channel.allocator.buffer(capacity: 4 + data.count)
        buf.writeInteger(UInt32(data.count), endianness: .big)
        buf.writeBytes(data)
        try await channel.writeAndFlush(buf).get()
    }

    func close() async {
        try? await channel.close().get()
        if let ownedGroup {
            try? await ownedGroup.shutdownGracefully()
        }
    }
}

private func decodeHex(_ hex: String) -> Data? {
    let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
    guard clean.count % 2 == 0, !clean.isEmpty else { return nil }
    var out = Data()
    out.reserveCapacity(clean.count / 2)
    var idx = clean.startIndex
    while idx < clean.endIndex {
        let next = clean.index(idx, offsetBy: 2)
        guard let b = UInt8(clean[idx..<next], radix: 16) else { return nil }
        out.append(b)
        idx = next
    }
    return out
}

#endif
