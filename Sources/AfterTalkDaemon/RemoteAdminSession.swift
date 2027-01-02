// RemoteAdminSession.swift
// AfterTalkDaemon
//
// Server-side CBOR control-plane dispatcher (`RemoteAdminServer`) and typed
// async RPC client (`RemoteAdminClient`) running over any ordered/reliable
// binary channel (WebRTC `"admin"` DataChannel, in-memory link, local control
// socket, or Phase 4 HTTPS/WSS `/ws`).

#if !os(WASI)

public import Foundation
import HybridCrypto
import Logging
import Utilities
public import AppleTalkP2P
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix

// MARK: - Abstract Binary Frame Channel

/// Ordered, reliable binary frame transport carrying Plane 1 (CBOR control)
/// and Plane 2 (multiplexed binary tunnel) frames.
public protocol AdminFrameTransport: Sendable {
    var incomingFrames: AsyncStream<Data> { get }
    /// Largest frame that ``sendFrame(_:)`` accepts.
    var maximumFrameByteCount: Int { get }
    func sendFrame(_ data: Data) async throws
    func close() async
    /// Tells the transport that the session has read a frame of this size.
    func frameConsumed(byteCount: Int)
    /// Tells the transport that the peer has authenticated.
    func sessionAuthenticated()
    /// The IP address of the other side, or nil on the local socket and over P2P. An IPv6 address stands
    /// for its /64 network, because one computer can use all of that (RFC 4291 §2.5.4).
    var remoteAddress: String? { get }
}

extension AdminFrameTransport {
    /// Both sides refuse longer frames on sockets.
    public var maximumFrameByteCount: Int { 16 * 1024 * 1024 }
    public func frameConsumed(byteCount: Int) {}
    public func sessionAuthenticated() {}
    public var remoteAddress: String? { nil }
}

extension SocketAddress {
    /// See ``AdminFrameTransport/remoteAddress``.
    var adminClientAddress: String? {
        guard case .v6(let address) = self else { return ipAddress }
        let network = withUnsafeBytes(of: address.address.sin6_addr) { Array($0.prefix(8)) }
        // An IPv4 address on an IPv6 socket (`::ffff:a.b.c.d`, §2.5.5.2) and `::1` are not in such a network.
        guard network.contains(where: { $0 != 0 }) else { return ipAddress }
        return Data(network).map { String(format: "%02x", $0) }.joined()
    }
}

/// Shares the places for admin sessions among the keys, so that nobody can take them all.
enum AdminSessionLimit {
    /// Whether the key `peerID` may open one more session.
    ///
    /// One key gets a quarter of the places. Keys that are not for administrators get three quarters
    /// together, which leaves the rest to administrators.
    ///
    /// - Parameters:
    ///   - role: For a client that pairs, the role that its invite gives.
    ///   - open: The key and role of every open session.
    static func admits(
        peerID: String, role: AdminRole, open: [(peerID: String, role: AdminRole)], maximum: Int
    ) -> Bool {
        open.count < maximum
            && open.count(where: { $0.peerID == peerID }) < maximum / 4
            && (role == .admin || open.count(where: { $0.role != .admin }) < maximum * 3 / 4)
    }
}

/// The places for admin sessions that are taken. A place is taken while a pairing is written to
/// `daemon.json`, which is outside the dispatcher, so it has a lock.
final class AdminSessionPlaces: Sendable {
    private let taken = NIOLockedValueBox<[UUID: (peerID: String, role: AdminRole)]>([:])
    private let maximum: Int

    init(maximum: Int) { self.maximum = maximum }

    /// Returns false when ``AdminSessionLimit`` does not admit one more session.
    func take(_ id: UUID, peerID: String, role: AdminRole) -> Bool {
        taken.withLockedValue { taken in
            guard AdminSessionLimit.admits(peerID: peerID, role: role, open: Array(taken.values), maximum: maximum) else { return false }
            taken[id] = (peerID, role)
            return true
        }
    }

    func release(_ id: UUID) {
        taken.withLockedValue { _ = $0.removeValue(forKey: id) }
    }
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

    /// `max-message-size` (RFC 8841 section 6) that AfterTalk and browsers offer.
    public var maximumFrameByteCount: Int { 256 * 1024 }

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

    /// Whether the configuration names folders that every admin key may see.
    public static func hasConfiguredRoots(_ config: DaemonConfig) -> Bool {
        config.remoteManagement.allowedBrowseRoots.contains {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Resolves effective allowed browse roots (configured roots, or else the home folder).
    public static func effectiveAllowedRoots(for config: DaemonConfig) -> [String] {
        let configured = config.remoteManagement.allowedBrowseRoots
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { URL(fileURLWithPath: DaemonConfigStore.expandPath($0)).standardizedFileURL.path }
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
    ///
    /// The daemon's own files (``DaemonPrivateFiles``) are left out, and their folders cannot be listed.
    public static func browse(
        path requestedPath: String?, config: DaemonConfig, configURL: URL? = nil, keyFiles: [URL] = []
    ) throws -> RemoteHostDirectoryListing {
        let allowedRoots = effectiveAllowedRoots(for: config)
        let privatePaths = DaemonPrivateFiles.paths(config: config, configURL: configURL, keyFiles: keyFiles)
        func isPrivate(_ path: String) -> Bool { privatePaths.contains { DaemonPrivateFiles.isPath(path, in: $0) } }
        let rawTarget: String
        if let req = requestedPath?.trimmingCharacters(in: .whitespacesAndNewlines), !req.isEmpty {
            rawTarget = DaemonConfigStore.expandPath(req)
        } else {
            rawTarget = allowedRoots.first { !isPrivate(URL(fileURLWithPath: $0).resolvingExistingSymlinks.path) }
                ?? allowedRoots.first ?? FileManager.default.homeDirectoryForCurrentUser.path
        }

        let resolvedURL = URL(fileURLWithPath: rawTarget).resolvingExistingSymlinks
        let resolvedPath = resolvedURL.path

        // Enforce allowed browse roots strictly when configured.
        let resolvedRoots = allowedRoots.map { URL(fileURLWithPath: $0).resolvingExistingSymlinks.path }
        guard resolvedRoots.contains(where: { DaemonPrivateFiles.isPath(resolvedPath, inAllowedFolder: $0) }) else {
            throw DaemonError.unauthorized("Path '\(resolvedPath)' is outside the daemon's allowed browse roots.")
        }
        guard !isPrivate(resolvedPath) else {
            throw DaemonError.unauthorized("Path '\(resolvedPath)' belongs to the daemon's own configuration and keys.")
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
            let target = url.resolvingExistingSymlinks.path
            guard !isPrivate(target) else { return nil }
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
        let parentAllowed = parentCandidate != resolvedPath
            && resolvedRoots.contains { DaemonPrivateFiles.isPath(parentCandidate, inAllowedFolder: $0) }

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
    private let keyFiles: [URL]
    private let pid: Int32
    private var configSnapshot: DaemonConfig
    /// Revision of the file contents in ``configSnapshot``. Older results that arrive late are
    /// ignored, so they cannot bring back a revoked key.
    private var configRevision: UInt64 = 0
    /// Authenticated sessions, so that revoking a key can end them.
    private var sessions: [UUID: LiveSession] = [:]
    /// One for each of ``sessions``, and for each client that has paired and whose session is not registered yet.
    private let places = AdminSessionPlaces(maximum: maximumSessions)
    private var pendingHandshakes: [PendingHandshake] = []
    private var revocationWatchdog: Task<Void, Never>?
    private let revocationCheckInterval: Duration
    private let logger = Logger(label: "com.codebutler.aftertalk.daemon.admin")

    /// - Parameter keyFiles: Where `daemonIdentity` and other keys are stored, if not beside `configURL`. Clients may
    ///   not transfer it.
    public init(
        supervisor: DaemonSupervisor,
        daemonIdentity: NodeIdentity,
        config: DaemonConfig,
        configURL: URL? = nil,
        keyFiles: [URL] = [],
        pid: Int32 = 0,
        revocationCheckInterval: Duration = .seconds(5)
    ) {
        self.revocationCheckInterval = revocationCheckInterval
        self.supervisor = supervisor
        self.daemonIdentity = daemonIdentity
        self.configSnapshot = config
        self.configURL = configURL
        self.keyFiles = keyFiles
        self.pid = pid
    }

    public func currentConfig() -> DaemonConfig {
        configSnapshot
    }

    // MARK: Live Sessions & Revocation

    /// One authenticated admin connection.
    private struct LiveSession {
        let peerID: String
        let role: AdminRole
        let close: @Sendable () async -> Void
    }

    /// Where a connection that has not authenticated yet comes from. Each kind has its own places, so that
    /// connections over the network cannot keep out those over P2P, or over the local socket.
    enum HandshakeOrigin: Hashable {
        /// The control socket of this computer.
        case local
        /// An IP address.
        case network(String)
        case p2p
    }

    /// A connection whose client has not proved yet who it is.
    private struct PendingHandshake {
        let id: UUID
        let origin: HandshakeOrigin
        let close: @Sendable () async -> Void

        var isFromNetwork: Bool {
            if case .network = origin { true } else { false }
        }
    }

    /// Most connections of one kind that may be in the handshake at once.
    private static let maximumPendingHandshakes = 32
    /// Most of them from one network address.
    private static let maximumPendingHandshakesPerAddress = 8
    /// Most authenticated sessions at once.
    private static let maximumSessions = 64
    static let tooManySessions = "Too many admin sessions are open on this daemon."

    /// Makes a place for a connection that has not authenticated yet. When all are taken, the oldest
    /// connection of the address that holds the most is closed: a client that means to sign in needs a
    /// moment, and one that only holds its place must not keep others out.
    ///
    /// - Returns: What to pass to ``endHandshake(_:)``.
    func beginHandshake(from origin: HandshakeOrigin, close: @escaping @Sendable () async -> Void) -> UUID {
        let new = PendingHandshake(id: UUID(), origin: origin, close: close)
        // Oldest first.
        let sameKind = pendingHandshakes.filter { $0.isFromNetwork == new.isFromNetwork && (new.isFromNetwork || $0.origin == origin) }
        let sameOrigin = sameKind.filter { $0.origin == origin }
        let surplus: PendingHandshake?
        if new.isFromNetwork, sameOrigin.count >= Self.maximumPendingHandshakesPerAddress {
            surplus = sameOrigin.first
        } else if sameKind.count >= Self.maximumPendingHandshakes {
            let counts = Dictionary(grouping: sameKind, by: \.origin).mapValues(\.count)
            let most = counts.values.max()
            surplus = sameKind.first { counts[$0.origin] == most }
        } else {
            surplus = nil
        }
        if let surplus {
            endHandshake(surplus.id)
            Task { await surplus.close() }
        }
        pendingHandshakes.append(new)
        return new.id
    }

    func endHandshake(_ id: UUID) {
        pendingHandshakes.removeAll { $0.id == id }
    }

    /// Records an authenticated session. Returns `nil` when too many are open.
    ///
    /// - Parameters:
    ///   - place: The place that ``handlePairing(clientID:clientLabel:pairingProof:transcriptHash:)`` took for
    ///     a client that paired in this handshake. Its invite is used up, so it is not refused here.
    ///   - close: Closes the connection and with it every tunnel inside it.
    func registerSession(
        peerID: String,
        role: AdminRole,
        place: UUID?,
        close: @escaping @Sendable () async -> Void
    ) -> UUID? {
        let id = place ?? UUID()
        guard place != nil || places.take(id, peerID: peerID, role: role) else { return nil }
        sessions[id] = LiveSession(peerID: peerID, role: role, close: close)
        startRevocationWatchdog()
        Task { await recordVisit(of: peerID) }
        return id
    }

    /// Saves when a paired key was last used (``AuthorizedAdminKey/lastSeenAt``). A client that
    /// reconnects all the time does not rewrite `daemon.json` each time.
    func recordVisit(of peerID: String, at now: Date = Date()) async {
        guard let known = AdminPairingAuthority.indexOfClient(peerID: peerID, in: configSnapshot) else { return }
        if let seen = configSnapshot.remoteManagement.authorizedAdmins[known].lastSeenAt,
           abs(now.timeIntervalSince(seen)) < 300 { return }
        do {
            try await editConfig { config in
                // It may have been revoked meanwhile.
                guard let index = AdminPairingAuthority.indexOfClient(peerID: peerID, in: config) else { return }
                config.remoteManagement.authorizedAdmins[index].lastSeenAt = now
            }
        } catch {
            logger.warning("Could not save when \(peerID.prefix(12)) was last seen: \(error.localizedDescription)")
        }
    }

    func unregisterSession(_ id: UUID) {
        sessions.removeValue(forKey: id)
        places.release(id)
    }

    /// Whether the session may still act with the role that it authenticated with.
    func isSessionAuthorized(_ id: UUID) -> Bool {
        guard let session = sessions[id] else { return false }
        return currentRole(of: session.peerID) == session.role
    }

    /// The role of the open invite that `proof` shows the client to have, or nil if there is none.
    func roleOfInvite(_ proof: Data, clientID: Data, daemonID: Data, sdp: String) async -> AdminRole? {
        await syncRemoteManagementFromDisk()
        return AdminPairingAuthority.roleOfInvite(
            proof, clientID: clientID, daemonID: daemonID, sdp: sdp, in: configSnapshot
        )
    }

    /// Whether Remote Management is on, may use the relays, and a computer has the right to manage this one
    /// or an open invite to it.
    /// - Parameter ignoringAllowP2P: The owner named relays on the command line, which goes before `allow_p2p`.
    func needsRelays(ignoringAllowP2P: Bool) async -> Bool {
        await syncRemoteManagementFromDisk()
        let settings = configSnapshot.remoteManagement
        return settings.enabled && (settings.allowP2P || ignoringAllowP2P)
            && (!settings.authorizedAdmins.isEmpty || settings.pendingInvites.contains { !$0.isExpired() })
    }

    /// Ends every session whose key was revoked or given another role, and all of them once Remote
    /// Management is switched off.
    private func endUnauthorizedSessions() {
        for (id, session) in sessions where !isSessionAuthorized(id) {
            sessions.removeValue(forKey: id)
            places.release(id)
            logger.notice("Closing admin session of \(session.peerID.prefix(12)): its key was revoked, its role changed, or Remote Management was switched off.")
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
        configSnapshot.remoteManagement.allowP2P = onDisk.remoteManagement.allowP2P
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

    /// Verifies and burns a single-use invite and stores the client that proved to have it.
    ///
    /// Keeps the invite and refuses when there is no place for the client's session.
    ///
    /// - Parameter transcriptHash: Transcript hash of the handshake that carried the proof.
    /// - Returns: The place taken is for ``registerSession(peerID:role:place:close:)``.
    func handlePairing(
        clientID: Data, clientLabel: String, pairingProof: Data, transcriptHash: Data
    ) async throws -> (result: AdminPairingResult, place: UUID) {
        let identity = daemonIdentity
        let place = UUID()
        var hasPaired = false
        defer { if !hasPaired { places.release(place) } }
        var result = try await editConfig { [places] config in
            var changed = config
            let result = try AdminPairingAuthority.verifyAndConsumePairing(
                clientID: clientID, clientLabel: clientLabel, pairingProof: pairingProof,
                transcriptHash: transcriptHash, daemonIdentity: identity, config: &changed
            )
            // Only now, so that nobody without an invite can hold a place.
            guard places.take(place, peerID: clientID.p2pHexString, role: result.role) else {
                throw DaemonError.unauthorized(Self.tooManySessions)
            }
            config = changed
            return result
        }
        hasPaired = true
        result.hostName = configSnapshot.hostName
        result.hostID = configSnapshot.hostID
        return (result, place)
    }

    /// Authorizes a peer ID against `configSnapshot.remoteManagement.authorizedAdmins`.
    ///
    /// Pass only the ID of a peer that has proved to hold its keys.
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
    /// See ``ChunkedFileTransfer/validateDownloadPath(_:config:configURL:keyFiles:role:)``.
    public func validateReadablePath(_ rawPath: String, role: AdminRole) throws -> URL {
        try ChunkedFileTransfer.validateDownloadPath(
            rawPath, config: configSnapshot, configURL: configURL, keyFiles: keyFiles, role: role
        )
    }

    /// Checks that an admin may write `rawPath` and returns the resolved location.
    /// See ``ChunkedFileTransfer/validatePath(_:config:configURL:keyFiles:)``.
    public func validateWritablePath(_ rawPath: String) throws -> URL {
        try ChunkedFileTransfer.validatePath(
            rawPath, config: configSnapshot, configURL: configURL, keyFiles: keyFiles
        )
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
                let val = try await supervisor.startService(
                    kind: kind, config: cfg, serviceID: sid, secrets: .remoteClient
                )
                return .value(val)

            case .startConfiguredService(let sid):
                let val = try await supervisor.startConfiguredService(serviceID: sid)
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
                let val = try await supervisor.serviceAction(
                    serviceID: sid, action: action, params: params, secrets: .remoteClient
                )
                return .value(val)

            case .browseHostPath(let path):
                return try browseHostPath(path, role: role)

            case .listAuthorizedAdmins:
                await syncRemoteManagementFromDisk()
                return .authorizedAdmins(configSnapshot.remoteManagement.authorizedAdmins)

            case .createAdminInvite(let inviteRole, let label, let ttl):
                let created = try await createInvite(role: inviteRole, label: label, ttlSeconds: ttl)
                return .adminInvite(created)

            case .revokeAuthorizedAdmin(let peerID):
                return try await revokeAuthorizedAdmin(peerID)

            case .updateRemoteManagementConfig(let allowP2P, let allowMCP, let lanEnabled, let lanPort, let roots):
                return try await updateRemoteManagement { config in
                    if let allowP2P { config.allowP2P = allowP2P }
                    if let allowMCP { config.allowMCPTunneling = allowMCP }
                    if let lanEnabled { config.lanFallback.enabled = lanEnabled }
                    if let lanPort { config.lanFallback.port = lanPort }
                    if let roots { config.allowedBrowseRoots = roots }
                }

            case .ping(let nonce):
                return .pong(nonce: nonce, serverTime: Date())
            }
        } catch {
            return .error(code: "operation_failed", message: error.localizedDescription)
        }
    }

    private func browseHostPath(_ path: String?, role: AdminRole) throws -> DaemonResponse {
        // As for downloads (`ChunkedFileTransfer.validateDownloadPath`).
        guard role == .admin || RemoteHostPathBrowser.hasConfiguredRoots(configSnapshot) else {
            return .error(
                code: "unauthorized",
                message: "Browsing folders requires the 'admin' role unless 'allowed_browse_roots' is set in the daemon configuration."
            )
        }
        let listing = try RemoteHostPathBrowser.browse(
            path: path, config: configSnapshot, configURL: configURL, keyFiles: keyFiles
        )
        return .hostDirectory(listing)
    }

    private func revokeAuthorizedAdmin(_ peerID: String) async throws -> DaemonResponse {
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
    }

    /// Changes the settings of remote management, in the configuration file too if there is one.
    private func updateRemoteManagement(
        _ change: @escaping @Sendable (inout DaemonRemoteManagementConfig) -> Void
    ) async throws -> DaemonResponse {
        if configURL != nil {
            try await editConfig { change(&$0.remoteManagement) }
        }
        change(&configSnapshot.remoteManagement)
        return .config(configSnapshot.redactedForRemoteClients())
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
    /// The tunnels over this connection, see `makeBinaryTunnelMultiplexer(onOpenChannel:)`.
    private var tunnels: BinaryTunnelMultiplexer?
    /// Set when the daemon has closed the connection. Nothing reads replies after that, so a
    /// later request would wait forever.
    private var connectionEnded = false
    /// Callers of `waitUntilConnectionEnds()`.
    private var endWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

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
        resumeEndWaiters()
        failAllPending(with: DaemonError.operationFailed("Remote daemon connection closed."))
        await tunnels?.closeAll(reason: "Remote daemon connection closed.")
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
        tunnels = mux
        if connectionEnded || isClosed {
            Task { await mux.closeAll(reason: "Remote daemon connection closed.") }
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
        guard frame.count <= AdminWireFraming.maximumRequestByteCount else {
            throw DaemonError.invalidArgument("The request is too large (\(frame.count) bytes).")
        }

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

    /// Returns once the connection has ended, from either side, or when the calling task is cancelled.
    public func waitUntilConnectionEnds() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if connectionEnded || isClosed || Task.isCancelled {
                    continuation.resume()
                } else {
                    endWaiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.resumeEndWaiter(id) }
        }
    }

    private func resumeEndWaiter(_ id: UUID) {
        endWaiters.removeValue(forKey: id)?.resume()
    }

    private func resumeEndWaiters() {
        let waiters = endWaiters.values
        endWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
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
        resumeEndWaiters()
        failAllPending(with: DaemonError.operationFailed("Remote admin client closed."))
        await tunnels?.closeAll(reason: "Remote admin client closed.")
        await transport.close()
    }
}

// MARK: - Local Length-Prefixed Admin Socket Server & Client (Real Subprocess / Loopback P2P Pairing & RPC)

/// SwiftNIO non-blocking length-prefixed framing server exposing ``RemoteAdminDispatcher``
/// and a per-session ``BinaryTunnelMultiplexer`` on a local TCP endpoint (never blocks
/// Swift's cooperative thread pool).
///
/// Each frame has a 4-byte big-endian length before it. After the handshake in AdminHandshake.swift
/// the connection carries encrypted Plane 1 CBOR and Plane 2 binary-tunnel frames.
public actor LocalAdminControlServer {
    public typealias TunnelOpenHandler = @Sendable (BinaryTunnelChannel, BinaryTunnelOpenRequest, AdminRole) async -> BinaryTunnelOpenAck

    private let dispatcher: RemoteAdminDispatcher
    private let daemonIdentity: NodeIdentity
    private let bindHost: String
    private let requestedPort: UInt16
    private let group: MultiThreadedEventLoopGroup
    private var isStopped = false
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

    public func start() async throws -> UInt16 {
        let disp = dispatcher
        let identity = daemonIdentity
        let openHandler = onOpenTunnelChannel
        let tracker = connections

        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(.backlog, value: 64)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .detectingLostPeers()
            .childChannelInitializer { channel in
                tracker.add(channel)
                let (stream, cont) = AsyncStream.makeStream(of: Data.self)
                let budget = AdminInboundBudget { tracker.authenticated(channel) }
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

    /// Stops the server for good. Does nothing the second time.
    public func stop() async {
        guard !isStopped else { return }
        isStopped = true
        if let ch = serverChannel {
            try? await ch.close().get()
            serverChannel = nil
        }
        await connections.shutDown(group)
        try? await group.shutdownGracefully()
    }

    /// Most requests of one connection that are worked on at once.
    private static let maximumConcurrentRequests = 32

    private static func answer(
        _ request: DaemonRequest,
        id: UInt64,
        role: AdminRole,
        dispatcher: RemoteAdminDispatcher,
        sender: AdminRecordSender
    ) async {
        let response = await dispatcher.handle(request: request, role: role)
        do {
            try await sender.send(try AdminWireFraming.encodeControl(.response(id: id, response: response)))
        } catch {
            // A data channel refuses messages over its limit. Without any answer the client would
            // wait for one.
            let failure = DaemonResponse.error(
                code: "too_large", message: "The answer could not be sent: \(error.localizedDescription)"
            )
            if let out = try? AdminWireFraming.encodeControl(.response(id: id, response: failure)) {
                try? await sender.send(out)
            }
        }
    }

    /// Lets the other side log in, and closes the connection when that takes longer than `timeout`.
    ///
    /// - Returns: `nil` when the login failed.
    private static func authenticateInTime(
        frames iterator: inout AsyncStream<Data>.AsyncIterator,
        transport: any AdminFrameTransport,
        dispatcher: RemoteAdminDispatcher,
        daemonIdentity: NodeIdentity,
        requiredClientID: String?,
        timeout: Duration
    ) async -> AdminServerHandshake.AuthenticatedClient? {
        let origin: RemoteAdminDispatcher.HandshakeOrigin = if requiredClientID != nil {
            .p2p
        } else if let address = transport.remoteAddress {
            .network(address)
        } else {
            .local
        }
        let handshakeID = await dispatcher.beginHandshake(from: origin) { await transport.close() }
        let watchdog = Task {
            try? await Task.sleep(for: timeout)
            if !Task.isCancelled { await transport.close() }
        }
        let client = try? await AdminServerHandshake.authenticate(
            frames: &iterator,
            transport: transport,
            dispatcher: dispatcher,
            daemonIdentity: daemonIdentity,
            requiredClientID: requiredClientID
        )
        watchdog.cancel()
        await dispatcher.endHandshake(handshakeID)
        return client
    }

    /// Makes the tunnels of one session: file transfers, AI assistants and network protocols.
    private static func tunnelMultiplexer(
        sender: AdminRecordSender,
        sessionID: UUID,
        role: AdminRole,
        dispatcher: RemoteAdminDispatcher,
        onOpenTunnelChannel: TunnelOpenHandler?
    ) -> BinaryTunnelMultiplexer {
        BinaryTunnelMultiplexer(
            isClient: false,
            sendRawFrame: { frame in
                try await sender.send(frame)
            },
            onOpenChannel: { channel, req in
                guard await dispatcher.isSessionAuthorized(sessionID) else {
                    return BinaryTunnelOpenAck(ok: false, error: "This admin key was revoked.")
                }
                switch req.kind {
                case .fileUpload:
                    return await ChunkedFileTransfer.acceptUpload(channel: channel, request: req, dispatcher: dispatcher, role: role)
                case .fileDownload:
                    return await ChunkedFileTransfer.acceptDownload(channel: channel, request: req, dispatcher: dispatcher, role: role)
                default:
                    if let custom = onOpenTunnelChannel {
                        return await custom(channel, req, role)
                    }
                    return BinaryTunnelOpenAck(ok: false, error: "Unsupported tunnel kind '\(req.kind.rawValue)'.")
                }
            }
        )
    }

    /// Runs one admin connection: handshake, then control and tunnel frames until it closes.
    ///
    /// - Parameters:
    ///   - requiredClientID: When set, the only peer ID that may authenticate.
    ///   - handshakeTimeout: Time after which a connection that has not authenticated is closed.
    internal static func runAdminSession(
        transport: any AdminFrameTransport,
        dispatcher: RemoteAdminDispatcher,
        daemonIdentity: NodeIdentity,
        requiredClientID: String? = nil,
        handshakeTimeout: Duration = .seconds(15),
        onOpenTunnelChannel: TunnelOpenHandler?
    ) async {
        var iterator = transport.incomingFrames.makeAsyncIterator()
        guard var client = await authenticateInTime(
            frames: &iterator,
            transport: transport,
            dispatcher: dispatcher,
            daemonIdentity: daemonIdentity,
            requiredClientID: requiredClientID,
            timeout: handshakeTimeout
        ) else {
            await transport.close()
            return
        }

        // Registered before the acknowledgement, so there is no moment in which the client can
        // act but a revocation would miss it.
        let role = client.role
        let sender = client.sender
        guard let sessionID = await dispatcher.registerSession(
            peerID: client.peerID,
            role: role,
            place: client.place,
            close: { await transport.close() }
        ) else {
            let rejection = AdminHandshakeAck.rejected(RemoteAdminDispatcher.tooManySessions)
            if let frame = try? CBORCodableEncoder().encode(rejection) {
                try? await sender.send(frame)
            }
            await transport.close()
            return
        }
        transport.sessionAuthenticated()
        do {
            try await sender.send(CBORCodableEncoder().encode(client.ack))
        } catch {
            await dispatcher.unregisterSession(sessionID)
            await transport.close()
            return
        }

        let mux = tunnelMultiplexer(
            sender: sender, sessionID: sessionID, role: role, dispatcher: dispatcher, onOpenTunnelChannel: onOpenTunnelChannel
        )

        // Dispatch subsequent CBOR control frames and Plane 2 binary tunnel frames. A request can take
        // long, such as a backup, and must not hold up its own `cancel`, other requests or the
        // tunnels, so each has its own task.
        await withTaskGroup(of: Void.self) { requests in
            var unfinished = 0
            receiving: while let record = await iterator.next() {
                transport.frameConsumed(byteCount: record.count)
                // An altered, missing or repeated record ends the session.
                guard let frame = try? client.opener.open(record) else { break }
                guard await dispatcher.isSessionAuthorized(sessionID) else { break }
                guard let kind = AdminWireFraming.peekKind(frame) else { continue }
                switch kind {
                case .cborControl:
                    guard frame.count <= AdminWireFraming.maximumRequestByteCount else { break receiving }
                    guard let envelope = try? AdminWireFraming.decodeControl(frame),
                          case .request(let id, let request) = envelope else { continue }
                    if unfinished >= maximumConcurrentRequests {
                        await requests.next()
                        unfinished -= 1
                        // The key may have been revoked while the request waited.
                        guard await dispatcher.isSessionAuthorized(sessionID) else { break receiving }
                    }
                    unfinished += 1
                    requests.addTask {
                        await answer(request, id: id, role: role, dispatcher: dispatcher, sender: sender)
                    }
                case .binaryTunnel:
                    await mux.handleIncomingFrame(frame)
                }
            }
            await dispatcher.unregisterSession(sessionID)
            await mux.closeAll()
            await transport.close()
            // A request that still runs, such as a backup, ends by itself.
        }
    }
}

/// Connects a client to ``LocalAdminControlServer`` using either a single-use
/// `aftadmin1...` pairing key or a previously paired `NodeIdentity`.
public enum LocalAdminControlClientConnector {

    public static func connectAndPair(
        host: String,
        port: UInt16,
        clientIdentity: NodeIdentity,
        clientLabel: String,
        pairingKey: AdminPairingKey
    ) async throws -> (client: RemoteAdminClient, ack: AdminHandshakeAck) {
        try await connect(
            host: host,
            port: port,
            clientIdentity: clientIdentity,
            daemonID: pairingKey.daemonID,
            credential: .pairingKey(pairingKey, clientLabel: clientLabel)
        )
    }

    public static func connectAuthenticated(
        host: String,
        port: UInt16,
        clientIdentity: NodeIdentity,
        daemonPeerID: String
    ) async throws -> (client: RemoteAdminClient, ack: AdminHandshakeAck) {
        let daemonID = try resolveDaemonID(daemonPeerID)
        return try await connect(
            host: host,
            port: port,
            clientIdentity: clientIdentity,
            daemonID: daemonID,
            credential: .pairedIdentity
        )
    }

    private static func connect(
        host: String,
        port: UInt16,
        clientIdentity: NodeIdentity,
        daemonID: Data,
        credential: AdminClientHandshake.Credential
    ) async throws -> (client: RemoteAdminClient, ack: AdminHandshakeAck) {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let (rawStream, cont) = AsyncStream.makeStream(of: Data.self)
        let bootstrap = ClientBootstrap(group: group)
            .detectingLostPeers()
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
            daemonID: daemonID,
            credential: credential
        )
    }

    /// The 32-byte ID in a daemon's peer code (`aft1...`) or hex peer ID.
    static func resolveDaemonID(_ peerID: String) throws -> Data {
        guard let reference = try? NodeIdentity.parsePeerReference(peerID),
              let id = Data(p2pHexString: reference.peerID) else {
            throw DaemonError.invalidArgument("Invalid daemon peer ID '\(peerID)'.")
        }
        return id
    }
}

// MARK: - SwiftNIO 4-Byte Length-Prefixed Frame Handler

/// Cuts what arrives into frames, each with its length in four bytes in front.
///
/// `@unchecked`: SwiftNIO calls a handler only on its connection's event loop, which keeps its variables safe.
private final class LengthPrefixedFrameHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let continuation: AsyncStream<Data>.Continuation
    /// Set on the daemon side only: limits what an accepted connection can make it hold.
    private let budget: AdminInboundBudget?
    private var buffer = ByteBuffer()

    init(continuation: AsyncStream<Data>.Continuation, budget: AdminInboundBudget?) {
        self.continuation = continuation
        self.budget = budget
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buf = unwrapInboundIn(data)
        buffer.writeBuffer(&buf)
        while let length = buffer.getInteger(at: buffer.readerIndex, as: UInt32.self) {
            let len = Int(length)
            guard len <= min(16 * 1024 * 1024, budget?.currentLimit ?? .max) else {
                continuation.finish()
                context.close(promise: nil)
                return
            }
            guard buffer.readableBytes >= 4 + len else { break }
            buffer.moveReaderIndex(forwardBy: 4)
            let payload = Data(buffer.readBytes(length: len) ?? [])
            guard budget?.admit(payload.count) ?? true else {
                continuation.finish()
                context.close(promise: nil)
                return
            }
            continuation.yield(payload)
        }
        // Gives back the memory of the frames that were passed on.
        if buffer.readableBytes == 0 {
            buffer = ByteBuffer()
        } else {
            buffer.discardReadBytes()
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

/// Sends and receives the frames of remote management over a plain TCP connection.
final class NIOAdminFrameTransport: AdminFrameTransport, Sendable {
    var remoteAddress: String? { channel.remoteAddress?.adminClientAddress }
    private let channel: any Channel
    let incomingFrames: AsyncStream<Data>
    private let budget: AdminInboundBudget?
    private let ownedGroup: MultiThreadedEventLoopGroup?
    private let closing = OneTimeTask()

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
        await closing.run { [channel, ownedGroup] in
            try? await channel.close().get()
            if let ownedGroup {
                try? await ownedGroup.shutdownGracefully()
            }
        }
    }
}

#endif
