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
    /// Tells the transport that the session has read a frame of this size.
    func frameConsumed(byteCount: Int)
    /// Tells the transport that the peer has authenticated.
    func sessionAuthenticated()
}

extension AdminFrameTransport {
    public func frameConsumed(byteCount: Int) {}
    public func sessionAuthenticated() {}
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

    /// Most bytes of names and paths in one listing. With the keys and other fields of each entry
    /// the reply stays below the 256 KiB that fit in one message on a WebRTC data channel.
    private static let maximumListingBytes = 200 * 1024
    /// Bytes an entry takes up besides its name and path (CBOR keys, flags, size and date).
    private static let entryOverhead = 110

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

        // Folders come first, so a folder chooser loses files before it loses folders.
        var listingBytes = 0
        let listed = entries.prefix { entry in
            listingBytes += entry.name.utf8.count + entry.fullPath.utf8.count + entryOverhead
            return listingBytes <= maximumListingBytes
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
            entries: Array(listed),
            omittedEntries: entries.count - listed.count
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
    /// Revision of the file contents in ``configSnapshot``. Older results that arrive late are
    /// ignored, so they cannot bring back a revoked key.
    private var configRevision: UInt64 = 0
    /// Authenticated sessions, so that revoking a key can end them.
    private var sessions: [UUID: LiveSession] = [:]
    private var pendingHandshakes = 0
    private var revocationWatchdog: Task<Void, Never>?
    private let revocationCheckInterval: Duration
    /// Nonces of accepted signed HTTP requests, with the time after which they may be forgotten.
    private var usedRequestNonces: [Data: Date] = [:]
    private let logger = Logger(label: "com.codebutler.aftertalk.daemon.admin")

    public init(
        supervisor: DaemonSupervisor,
        daemonIdentity: NodeIdentity,
        config: DaemonConfig,
        configURL: URL? = nil,
        pid: Int32 = 0,
        revocationCheckInterval: Duration = .seconds(5)
    ) {
        self.revocationCheckInterval = revocationCheckInterval
        self.supervisor = supervisor
        self.daemonIdentity = daemonIdentity
        self.configSnapshot = config
        self.configURL = configURL
        self.pid = pid
    }

    public func currentConfig() -> DaemonConfig {
        configSnapshot
    }

    // MARK: Live Sessions & Revocation

    /// One authenticated admin connection.
    private struct LiveSession {
        let publicKeyHex: String
        let role: AdminRole
        let close: @Sendable () async -> Void
    }

    /// Most connections that may be in the handshake at once.
    private static let maximumPendingHandshakes = 32
    /// Most authenticated sessions at once.
    private static let maximumSessions = 64

    /// Reserves a slot for a connection that has not authenticated yet.
    func beginHandshake() -> Bool {
        guard pendingHandshakes < Self.maximumPendingHandshakes else { return false }
        pendingHandshakes += 1
        return true
    }

    func endHandshake() {
        pendingHandshakes -= 1
    }

    /// Records an authenticated session. Returns `nil` when too many are open.
    ///
    /// - Parameter close: Closes the connection and with it every tunnel inside it.
    func registerSession(
        publicKeyHex: String,
        role: AdminRole,
        close: @escaping @Sendable () async -> Void
    ) -> UUID? {
        guard sessions.count < Self.maximumSessions else { return nil }
        let id = UUID()
        sessions[id] = LiveSession(publicKeyHex: publicKeyHex, role: role, close: close)
        startRevocationWatchdog()
        return id
    }

    func unregisterSession(_ id: UUID) {
        sessions.removeValue(forKey: id)
    }

    /// Whether the session may still act with the role that it authenticated with.
    func isSessionAuthorized(_ id: UUID) -> Bool {
        guard let session = sessions[id] else { return false }
        return currentRole(of: session.publicKeyHex) == session.role
    }

    /// Whether an unknown client could currently pair.
    func hasPendingInvite() async -> Bool {
        await syncRemoteManagementFromDisk()
        guard configSnapshot.remoteManagement.enabled else { return false }
        return configSnapshot.remoteManagement.pendingInvites.contains { !$0.isExpired(at: Date()) }
    }

    /// Ends every session whose key was revoked or given another role, and all of them once Remote
    /// Management is switched off.
    private func endUnauthorizedSessions() {
        for (id, session) in sessions where !isSessionAuthorized(id) {
            sessions.removeValue(forKey: id)
            logger.notice("Closing admin session of \(session.publicKeyHex.prefix(12)): its key was revoked, its role changed, or Remote Management was switched off.")
            Task {
                // Lets the reply to a client that revoked its own key go out first. The session
                // is already refused everything else.
                try? await Task.sleep(for: .milliseconds(250))
                await session.close()
            }
        }
    }

    /// Checks `daemon.json` while sessions are open, because `aft daemon keys revoke` runs in
    /// another process and only changes the file.
    private func startRevocationWatchdog() {
        guard revocationWatchdog == nil, configURL != nil else { return }
        let interval = revocationCheckInterval
        revocationWatchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, await self.checkForRevocations() else { return }
            }
        }
    }

    /// Returns `false` when no session is left to watch.
    private func checkForRevocations() async -> Bool {
        guard !sessions.isEmpty else {
            revocationWatchdog = nil
            return false
        }
        await syncRemoteManagementFromDisk()
        return true
    }

    // MARK: Signed HTTP Requests

    /// Records the nonce of a signed HTTP request. Returns `false` when it was used before.
    func consumeRequestNonce(_ nonce: Data, validUntil: Date) -> Bool {
        let now = Date()
        if usedRequestNonces.count >= 1024 {
            usedRequestNonces = usedRequestNonces.filter { $0.value > now }
        }
        // A full table means thousands of requests within the time window. Refusing is safer
        // than forgetting nonces that are still valid.
        guard usedRequestNonces.count < 16_384, usedRequestNonces[nonce] == nil else { return false }
        usedRequestNonces[nonce] = validUntil
        return true
    }

    // MARK: Configuration

    /// Generates and persists a single-use `aftadmin1...` invite key on the daemon.
    public func createInvite(
        role: AdminRole,
        label: String,
        ttlSeconds: Int = AdminPairingAuthority.defaultInviteTTLSeconds
    ) async throws -> AdminInviteCreated {
        let (_, pending, created) = try AdminPairingAuthority.generateInvite(
            daemonIdentity: daemonIdentity,
            hostName: configSnapshot.hostName,
            role: role,
            label: label,
            ttlSeconds: ttlSeconds
        )
        try await editConfig { $0.remoteManagement.pendingInvites.append(pending) }
        return created
    }

    /// Reloads `daemon.json` so that `aft daemon invite`, `aft daemon keys revoke` and manual
    /// edits take effect without restarting the daemon.
    ///
    /// When the file is missing or invalid the last good configuration stays in use.
    private func syncRemoteManagementFromDisk() async {
        guard let configURL,
              let latest = try? await DaemonConfigStore.loadLatest(from: configURL) else { return }
        adopt(latest.config, revision: latest.revision)
    }

    /// Takes over the parts of the file that may change while the daemon runs. Host name,
    /// interface and listener settings can come from command-line options, so they stay.
    private func adopt(_ onDisk: DaemonConfig, revision: UInt64) {
        guard revision > configRevision else { return }
        configRevision = revision
        configSnapshot.services = onDisk.services
        configSnapshot.remoteManagement.enabled = onDisk.remoteManagement.enabled
        configSnapshot.remoteManagement.pendingInvites = onDisk.remoteManagement.pendingInvites
        configSnapshot.remoteManagement.authorizedAdmins = onDisk.remoteManagement.authorizedAdmins
        configSnapshot.remoteManagement.allowedBrowseRoots = onDisk.remoteManagement.allowedBrowseRoots
        configSnapshot.remoteManagement.allowMCPTunneling = onDisk.remoteManagement.allowMCPTunneling
        endUnauthorizedSessions()
    }

    /// Changes the stored configuration, starting from what is in the file now and not from
    /// this process's copy, and then updates the copy.
    @discardableResult
    private func editConfig<T: Sendable>(
        _ edit: @escaping @Sendable (inout DaemonConfig) throws -> T
    ) async throws -> T {
        guard let configURL else {
            let value = try edit(&configSnapshot)
            endUnauthorizedSessions()
            return value
        }
        let result = try await DaemonConfigStore.update(at: configURL, ifMissing: configSnapshot, edit)
        adopt(result.config, revision: result.revision)
        return result.value
    }

    /// Verifies and burns a single-use pairing request, persisting the newly authorized admin key.
    ///
    /// - Parameter sessionTranscript: Transcript hash of the handshake that carried the request.
    public func handlePairingRequest(
        _ request: AdminPairingRequest,
        sessionTranscript: Data
    ) async throws -> AdminPairingResult {
        let identity = daemonIdentity
        var result = try await editConfig { config in
            try AdminPairingAuthority.verifyAndConsumePairing(
                request: request,
                daemonIdentity: identity,
                config: &config,
                sessionTranscript: sessionTranscript
            )
        }
        result.hostName = configSnapshot.hostName
        result.hostID = configSnapshot.hostID
        return result
    }

    /// Authorizes a peer ID against `configSnapshot.remoteManagement.authorizedAdmins`.
    ///
    /// Pass only a key that the peer has proved to hold.
    public func roleForPeer(_ peerID: String) async -> AdminRole? {
        await syncRemoteManagementFromDisk()
        return currentRole(of: peerID)
    }

    /// The role of a paired key, or nil for everyone while Remote Management is switched off.
    private func currentRole(of peerID: String) -> AdminRole? {
        guard configSnapshot.remoteManagement.enabled else { return nil }
        return AdminPairingAuthority.roleForClient(peerID: peerID, in: configSnapshot)
    }

    /// Checks that a client with `role` may read `rawPath` and returns the resolved location.
    /// See ``ChunkedFileTransfer/validateDownloadPath(_:config:configURL:role:)``.
    public func validateReadablePath(_ rawPath: String, role: AdminRole) throws -> URL {
        try ChunkedFileTransfer.validateDownloadPath(rawPath, config: configSnapshot, configURL: configURL, role: role)
    }

    /// Checks that an admin may write `rawPath` and returns the resolved location.
    /// See ``ChunkedFileTransfer/validatePath(_:config:configURL:)``.
    public func validateWritablePath(_ rawPath: String) throws -> URL {
        try ChunkedFileTransfer.validatePath(rawPath, config: configSnapshot, configURL: configURL)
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
                await syncRemoteManagementFromDisk()
                var safeConfig = configSnapshot.redactedForRemoteClients()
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
                await syncRemoteManagementFromDisk()
                return .authorizedAdmins(configSnapshot.remoteManagement.authorizedAdmins)

            case .createAdminInvite(let inviteRole, let label, let ttl):
                let created = try await createInvite(role: inviteRole, label: label, ttlSeconds: ttl)
                return .adminInvite(created)

            case .revokeAuthorizedAdmin(let peerID):
                let removed = try await editConfig { config in
                    let before = config.remoteManagement.authorizedAdmins.count
                    config.remoteManagement.authorizedAdmins.removeAll {
                        $0.peerID.caseInsensitiveCompare(peerID) == .orderedSame
                            || $0.fingerprint.caseInsensitiveCompare(peerID) == .orderedSame
                    }
                    return config.remoteManagement.authorizedAdmins.count != before
                }
                guard removed else {
                    return .error(code: "not_found", message: "Authorized admin key '\(peerID)' not found.")
                }
                return .authorizedAdmins(configSnapshot.remoteManagement.authorizedAdmins)

            case .updateRemoteManagementConfig(let allowP2P, let allowMCP, let lanEnabled, let lanPort, let roots):
                let apply: @Sendable (inout DaemonConfig) -> Void = { config in
                    if let allowP2P { config.remoteManagement.allowP2P = allowP2P }
                    if let allowMCP { config.remoteManagement.allowMCPTunneling = allowMCP }
                    if let lanEnabled { config.remoteManagement.lanFallback.enabled = lanEnabled }
                    if let lanPort { config.remoteManagement.lanFallback.port = lanPort }
                    if let roots { config.remoteManagement.allowedBrowseRoots = roots }
                }
                if configURL != nil {
                    try await editConfig { apply(&$0) }
                }
                apply(&configSnapshot)
                return .config(configSnapshot.redactedForRemoteClients())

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
    /// Set when the daemon has closed the connection. Nothing reads replies after that, so a
    /// later request would wait forever.
    private var connectionEnded = false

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
        connectionEnded = true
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
    ///
    /// Throws when no response arrives within `timeout`. A connection that is still up may have lost
    /// the request, and the caller would wait forever.
    public func call(_ request: DaemonRequest, timeout: Duration = .seconds(120)) async throws -> DaemonResponse {
        guard !isClosed else { throw DaemonError.operationFailed("Remote admin client is closed.") }
        guard !connectionEnded else { throw DaemonError.operationFailed("Remote daemon connection closed.") }
        if receiveTask == nil { start() }

        let reqID = nextRequestID
        nextRequestID += 1
        let frame = try AdminWireFraming.encodeControl(.request(id: reqID, request: request))

        let deadline = Task {
            try await Task.sleep(for: timeout)
            failRequest(id: reqID, error: DaemonError.operationFailed("The remote daemon did not answer in time."))
        }
        defer { deadline.cancel() }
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
/// Both sides first run the handshake in AdminHandshake.swift. This type is its frame 3: the
/// client's proof, either `.pair` (which burns the single-use `aftadmin1...` key) or `.auth`
/// with an already paired Ed25519 key. After the ``AdminDirectHandshakeAck`` the connection
/// carries the usual Plane 1 CBOR + Plane 2 binary-tunnel frames.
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
    private let connections = AdminConnectionTracker()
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
        let tracker = connections

        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(.backlog, value: 64)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                tracker.add(channel)
                let (stream, cont) = AsyncStream.makeStream(of: Data.self)
                let budget = AdminInboundBudget()
                let handler = LengthPrefixedFrameHandler(continuation: cont, budget: budget)
                return channel.pipeline.addHandler(handler).map {
                    let transport = NIOAdminFrameTransport(channel: channel, incomingFrames: stream, budget: budget)
                    tracker.run {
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
        await connections.shutDown(group)
        try? await group.shutdownGracefully()
    }

    /// Runs one admin connection: handshake, then control and tunnel frames until it closes.
    ///
    /// - Parameters:
    ///   - channelBinding: Name of the secure channel under `transport` (``AdminChannelBinding``).
    ///   - requiredClientKeyHex: When set, the only client key that may authenticate.
    ///   - handshakeTimeout: Time after which a connection that has not authenticated is closed.
    internal static func runAdminSession(
        transport: any AdminFrameTransport,
        dispatcher: RemoteAdminDispatcher,
        daemonIdentity: NodeIdentity,
        channelBinding: String = AdminChannelBinding.none,
        requiredClientKeyHex: String? = nil,
        handshakeTimeout: Duration = .seconds(15),
        onOpenTunnelChannel: TunnelOpenHandler?
    ) async {
        guard await dispatcher.beginHandshake() else {
            await transport.close()
            return
        }
        let watchdog = Task {
            try? await Task.sleep(for: handshakeTimeout)
            if !Task.isCancelled { await transport.close() }
        }

        var iterator = transport.incomingFrames.makeAsyncIterator()
        let client: AdminServerHandshake.AuthenticatedClient
        do {
            client = try await AdminServerHandshake.authenticate(
                frames: &iterator,
                transport: transport,
                dispatcher: dispatcher,
                daemonIdentity: daemonIdentity,
                channelBinding: channelBinding,
                requiredClientKeyHex: requiredClientKeyHex
            )
            watchdog.cancel()
            await dispatcher.endHandshake()
        } catch {
            watchdog.cancel()
            await dispatcher.endHandshake()
            let rejection = AdminDirectHandshakeAck.rejected(error.localizedDescription)
            if let frame = try? CBORCodableEncoder().encode(rejection) {
                try? await transport.sendFrame(frame)
            }
            await transport.close()
            return
        }

        // Registered before the acknowledgement, so there is no moment in which the client can
        // act but a revocation would miss it.
        let role = client.role
        guard let sessionID = await dispatcher.registerSession(
            publicKeyHex: client.publicKeyHex,
            role: role,
            close: { await transport.close() }
        ) else {
            let rejection = AdminDirectHandshakeAck.rejected("Too many admin sessions are open on this daemon.")
            if let frame = try? CBORCodableEncoder().encode(rejection) {
                try? await transport.sendFrame(frame)
            }
            await transport.close()
            return
        }
        transport.sessionAuthenticated()
        do {
            try await transport.sendFrame(try CBORCodableEncoder().encode(client.ack))
        } catch {
            await dispatcher.unregisterSession(sessionID)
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
                guard await dispatcher.isSessionAuthorized(sessionID) else {
                    return BinaryTunnelOpenAck(ok: false, error: "This admin key was revoked.")
                }
                switch req.kind {
                case .fileUpload:
                    return await ChunkedFileTransfer.acceptUpload(channel: channel, request: req, dispatcher: dispatcher, role: sessionRole)
                case .fileDownload:
                    return await ChunkedFileTransfer.acceptDownload(channel: channel, request: req, dispatcher: dispatcher, role: sessionRole)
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
            transport.frameConsumed(byteCount: frame.count)
            guard await dispatcher.isSessionAuthorized(sessionID) else { break }
            guard let kind = AdminWireFraming.peekKind(frame) else { continue }
            switch kind {
            case .cborControl:
                if let env = try? AdminWireFraming.decodeControl(frame),
                   case .request(let reqID, let req) = env {
                    let resp = await dispatcher.handle(request: req, role: role)
                    do {
                        try await transport.sendFrame(try AdminWireFraming.encodeControl(.response(id: reqID, response: resp)))
                    } catch {
                        // A data channel refuses messages over its limit. Without any answer the
                        // client would wait for one.
                        let failure = DaemonResponse.error(
                            code: "too_large", message: "The answer could not be sent: \(error.localizedDescription)"
                        )
                        if let out = try? AdminWireFraming.encodeControl(.response(id: reqID, response: failure)) {
                            try? await transport.sendFrame(out)
                        }
                    }
                }
            case .binaryTunnel:
                await mux.handleIncomingFrame(frame)
            }
        }
        await dispatcher.unregisterSession(sessionID)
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
        try await connect(
            host: host,
            port: port,
            clientIdentity: clientIdentity,
            daemonPublicKey: pairingKey.daemonPublicKeyBytes,
            credential: .pairingKey(pairingKey, clientLabel: clientLabel)
        )
    }

    public static func connectAuthenticated(
        host: String,
        port: UInt16,
        clientIdentity: NodeIdentity,
        daemonPeerID: String
    ) async throws -> (client: RemoteAdminClient, ack: AdminDirectHandshakeAck) {
        guard let daemonPublicKey = resolvePeerPubKey(daemonPeerID) else {
            throw DaemonError.invalidArgument("Invalid daemon peer ID '\(daemonPeerID)'.")
        }
        return try await connect(
            host: host,
            port: port,
            clientIdentity: clientIdentity,
            daemonPublicKey: daemonPublicKey,
            credential: .pairedIdentity
        )
    }

    private static func connect(
        host: String,
        port: UInt16,
        clientIdentity: NodeIdentity,
        daemonPublicKey: Data,
        credential: AdminClientHandshake.Credential
    ) async throws -> (client: RemoteAdminClient, ack: AdminDirectHandshakeAck) {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let (rawStream, cont) = AsyncStream.makeStream(of: Data.self)
        let bootstrap = ClientBootstrap(group: group)
            .channelInitializer { channel in
                channel.pipeline.addHandler(LengthPrefixedFrameHandler(continuation: cont, budget: nil))
            }
        let channel: any Channel
        do {
            channel = try await bootstrap.connect(host: host, port: Int(port)).get()
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }

        let transport = NIOAdminFrameTransport(channel: channel, incomingFrames: rawStream, ownedGroup: group)
        return try await AdminClientHandshake.establish(
            over: transport,
            clientIdentity: clientIdentity,
            daemonPublicKey: daemonPublicKey,
            credential: credential,
            isExpectedBinding: { $0 == AdminChannelBinding.none }
        )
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
    /// Set on the daemon side only: limits what an accepted connection can make it hold.
    private let budget: AdminInboundBudget?
    private var buffer = Data()

    init(continuation: AsyncStream<Data>.Continuation, budget: AdminInboundBudget?) {
        self.continuation = continuation
        self.budget = budget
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
            guard len <= min(16 * 1024 * 1024, budget?.currentLimit ?? .max) else {
                continuation.finish()
                context.close(promise: nil)
                return
            }
            guard buffer.count >= 4 + len else { break }
            let start = buffer.index(buffer.startIndex, offsetBy: 4)
            let end = buffer.index(start, offsetBy: len)
            let payload = Data(buffer[start..<end])
            buffer.removeFirst(4 + len)
            guard budget?.admit(payload.count) ?? true else {
                continuation.finish()
                context.close(promise: nil)
                return
            }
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
    private let budget: AdminInboundBudget?
    private let ownedGroup: MultiThreadedEventLoopGroup?

    init(
        channel: any Channel,
        incomingFrames: AsyncStream<Data>,
        budget: AdminInboundBudget? = nil,
        ownedGroup: MultiThreadedEventLoopGroup? = nil
    ) {
        self.budget = budget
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

    func frameConsumed(byteCount: Int) { budget?.release(byteCount) }
    func sessionAuthenticated() { budget?.sessionAuthenticated() }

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
