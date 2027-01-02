// RemoteAFPProxyVolume.swift
// AFPServer
//
// AFP-over-AppleTalk (ASP) to AFP-over-TCP (DSI) proxy volume implementation
// (GitHub Issue #400). Bridges any upstream AFP-over-TCP/DSI server (such as
// Mac OS X 10.6+ Snow Leopard, Netatalk 3.x, or NAS boxes) directly into
// AfterTalk's AFP server with zero host OS mounting and lossless preservation
// of data forks, resource forks, 32-byte FinderInfo, timestamps, and node IDs.

#if os(WASI)
public import FoundationEssentials
import Utilities
#else
import Foundation
public import AFPProtocol
import Logging
public import Utilities
#endif

#if !os(WASI) // Upstream TCP/DSI networking via SwiftNIO is unavailable on WASI

// MARK: - Live Mutable Metadata Box

/// Thread-safe mutable metadata storage for ``RemoteAFPProxyVolume`` so live
/// ``AFPServerCore/updateVolume`` calls can rename or toggle read-only / legacy capacity
/// caps without restarting the server or dropping the upstream TCP/DSI session.
private final class RemoteAFPProxyMetadataBox: @unchecked Sendable {
    private let lock = PlatformLock()
    private var _name: String
    private var _isReadOnly: Bool
    private var _legacyVolumeSizeCap: AFPLegacyVolumeSizeCap

    init(
        name: String,
        isReadOnly: Bool,
        legacyVolumeSizeCap: AFPLegacyVolumeSizeCap = .none
    ) {
        self._name = name
        self._isReadOnly = isReadOnly
        self._legacyVolumeSizeCap = legacyVolumeSizeCap
    }

    var name: String {
        get { lock.withLock { _name } }
        set { lock.withLock { _name = newValue } }
    }

    var isReadOnly: Bool {
        get { lock.withLock { _isReadOnly } }
        set { lock.withLock { _isReadOnly = newValue } }
    }

    var legacyVolumeSizeCap: AFPLegacyVolumeSizeCap {
        get { lock.withLock { _legacyVolumeSizeCap } }
        set { lock.withLock { _legacyVolumeSizeCap = newValue } }
    }
}

// MARK: - Remote AFP-over-TCP Proxy Volume

/// An ``AFPServerVolume`` backend that proxies every AFP volume, catalog, metadata, and
/// fork operation directly to an upstream AFP-over-TCP (DSI) server via ``AFPClient`` —
/// with **zero host OS mounting** and lossless preservation of data forks, resource forks,
/// 32-byte FinderInfo, timestamps, and node IDs.
///
/// Protocol translation & authoritative references:
/// - **Downstream (AppleTalk ASP / P2P / TCP)**: Served by ``AFPServerCore`` &
///   ``AFPSessionHandler`` using *Inside AppleTalk, Second Edition* (1990), Ch. 13 and
///   *AFP Version 2.1* (1992). Handles MacRoman ↔ UTF-8 filename conversion, CNID mangling
///   for >31-char names (`Netatalk #3574`), UAM downgrade, and legacy 2 GiB / 4 GiB space clamping.
/// - **Upstream (TCP/IP DSI port 548)**: Connected lazily via ``AFPClient`` over `DSITransport`
///   (*Apple Filing Protocol Reference*, AFP 3.0–3.2 / DSI; automatically negotiates the highest
///   mutual AFP version and strongest UAM: `DHX2` → `DHCAST128` → `2-Way Randnum` → `Randnum` →
///   `Cleartxt Passwrd` → `No User Authent`).
/// - **Recovery**: If the upstream TCP/DSI session drops (peer restart, idle timeout, transient
///   network reset), ``RemoteAFPProxyVolume`` transparently coalesces a reconnect, re-opens the
///   upstream volume, re-resolves tracked directory paths if CNIDs changed, and retries the
///   failed operation once without disrupting downstream Classic Mac mounts.
///
/// All networking runs asynchronously on SwiftNIO's event loops — never blocking Swift's
/// cooperative thread pool (`LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`).
public actor RemoteAFPProxyVolume: AFPServerVolume {
    private let logger = Logger(label: "com.codebutler.aftertalk.afpproxy")

    /// Upstream TCP/DSI connection and authentication configuration.
    public nonisolated let config: RemoteAFPProxyConfig
    private nonisolated let metadata: RemoteAFPProxyMetadataBox
    private nonisolated let clientFactory: @Sendable (RemoteAFPProxyConfig) -> AFPClient

    public nonisolated var name: String { metadata.name }
    public nonisolated let volumeID: UInt16
    public nonisolated var isReadOnly: Bool { metadata.isReadOnly }
    public nonisolated var isRemoteAFP: Bool { true }
    public nonisolated var remoteAFPConfig: RemoteAFPProxyConfig? { config.withoutSecrets() }
    public nonisolated var legacyVolumeSizeCap: AFPLegacyVolumeSizeCap { metadata.legacyVolumeSizeCap }
    public nonisolated let macEncoding: MacScriptEncoding
    public nonisolated let unicodeNormalization: AFPUnicodeNormalization

    // Managed upstream AFPClient session state
    private var upstreamClient: AFPClient?
    private var upstreamVolumeID: UInt16?
    /// Monotonic generation incremented on every fresh upstream connection so concurrent
    /// callers witnessing the same disconnect coalesce into a single reconnect.
    private var sessionGeneration: UInt64 = 0
    /// Coalesced in-flight connect/reconnect task to prevent concurrent login stampedes.
    private var connectTask: Task<(AFPClient, UInt16, UInt64), any Error>?

    /// Lightweight directory path tracker (`localDirID -> path components from root`) and
    /// `localDirID -> upstreamDirID` mapping.
    ///
    /// On the normal path `localDirID == upstreamDirID` (1:1 passthrough of upstream CNIDs).
    /// If an upstream server restarts and assigns new CNIDs after reconnect, known subdirectories
    /// can still be re-resolved from root (`2`) by walking their recorded path components, and an ID
    /// that the client already knows for another folder is replaced by one of our own (`localDirID(for:)`).
    private var localDirPath: [UInt32: [String]] = [2: []]
    /// What is left for `localDirPath` and `localToUpstreamDirID`. A hostile server could list new folders for
    /// ever, so a full table starts again (`forgetFolders()`).
    private var knownDirectories: AFPTreeLimit
    private let directoryLimit: AFPTreeLimit
    private var hasForgottenFolders = false
    private var localToUpstreamDirID: [UInt32: UInt32] = [2: 2]
    /// The reverse of `localToUpstreamDirID`, for this connection.
    private var upstreamToLocalDirID: [UInt32: UInt32] = [2: 2]
    /// The next directory ID of our own. Servers count up from 16 (*Inside AppleTalk, 2nd Ed.*, Ch. 13,
    /// p. 13-14: IDs 1 to 16 are reserved), so these stay clear of theirs. Classic Mac OS keeps
    /// directory IDs in a signed long, so they stay positive.
    private var nextOwnDirID = RemoteAFPProxyVolume.firstOwnDirID
    private static let firstOwnDirID: UInt32 = 0x3000_0000
    /// The real names of listed items that AFP 2.x clients get under a `#ID` name
    /// (``AFPLongNameMangler``), by the item's ID and with its folder's ID.
    private var realNames: [UInt32: (directoryID: UInt32, name: String)] = [:]
    /// When the server last answered, to notice a connection that was dropped while idle.
    private var lastUpstreamReply: ContinuousClock.Instant?

    /// Monotonic catalog modification stamp incremented on mutating operations for
    /// `FPCatSearch` / `FPCatSearchExt` (`kFPCatalogChanged`, `-5037`; *AFP Version 2.1* pp. 23, 28).
    private var catalogMutationCount: UInt64 = 0

    /// Create a bridged AFP-over-TCP volume targeting `config`.
    ///
    /// - Parameters:
    ///   - config: Upstream TCP/DSI host, port, remote volume name, and credentials.
    ///   - volumeID: Server-assigned downstream AFP `VolumeID`.
    ///   - forceReadOnly: When `true`, overrides `config.isReadOnly` to enforce read-only access.
    ///   - legacyVolumeSizeCap: Optional 2 GB / 4 GB legacy free-space cap for System 7 / Mac OS 8–9.
    ///   - macEncoding: Classic Mac script encoding for downstream AFP 1.1–2.x sessions.
    ///   - unicodeNormalization: Unicode canonical normalization policy.
    ///   - directoryLimit: How many folders of the server are remembered at once.
    ///   - clientFactory: Optional factory for injecting a custom ``AFPClient`` (defaults to `AFPClient(host:port:)`).
    public init(
        config: RemoteAFPProxyConfig,
        volumeID: UInt16,
        forceReadOnly: Bool = false,
        legacyVolumeSizeCap: AFPLegacyVolumeSizeCap = .none,
        macEncoding: MacScriptEncoding = .macRoman,
        unicodeNormalization: AFPUnicodeNormalization = .nfc,
        directoryLimit: AFPTreeLimit = AFPTreeLimit(),
        clientFactory: (@Sendable (RemoteAFPProxyConfig) -> AFPClient)? = nil
    ) {
        self.config = config
        self.volumeID = volumeID
        self.metadata = RemoteAFPProxyMetadataBox(
            name: config.effectiveDisplayName,
            isReadOnly: forceReadOnly || config.isReadOnly,
            legacyVolumeSizeCap: legacyVolumeSizeCap
        )
        self.macEncoding = macEncoding
        self.unicodeNormalization = unicodeNormalization
        knownDirectories = directoryLimit
        self.directoryLimit = directoryLimit
        self.clientFactory = clientFactory ?? { cfg in
            AFPClient(host: cfg.host, port: cfg.port)
        }
    }

    // MARK: - Live Metadata Updates

    public nonisolated func updateVolumeMetadata(name: String?, isReadOnly: Bool?) {
        if let name { metadata.name = name }
        if let isReadOnly { metadata.isReadOnly = isReadOnly }
    }

    public nonisolated func updateQuirkGuardMetadata(
        legacyVolumeSizeCap: AFPLegacyVolumeSizeCap?,
        autoRestoreTypeCreator: Bool?
    ) {
        _ = autoRestoreTypeCreator
        if let legacyVolumeSizeCap {
            metadata.legacyVolumeSizeCap = legacyVolumeSizeCap
        }
    }

    public func catalogModificationStamp() async -> UInt64 {
        catalogMutationCount
    }

    // MARK: - Upstream Session Management & Transparent Reconnect

    /// Close the upstream AFP volume and disconnect the underlying TCP/DSI session.
    ///
    /// Safe to call multiple times or during shutdown; errors on close are ignored.
    public func disconnect() async {
        connectEpoch &+= 1
        connectTask?.cancel()
        connectTask = nil
        let oldClient = upstreamClient
        let oldVolID = upstreamVolumeID
        upstreamClient = nil
        upstreamVolumeID = nil
        if let oldClient {
            if let oldVolID {
                try? await oldClient.closeVolume(oldVolID)
            }
            await oldClient.disconnect()
        }
    }

    private var connectEpoch: UInt64 = 0

    /// What each open fork's file is, by the ID its ``RemoteAFPForkHandle`` holds.
    private var openFiles: [UUID: RemoteFileIdentity] = [:]

    /// Return an active `(AFPClient, upstreamVolumeID, sessionGeneration)` tuple, establishing
    /// and authenticating the upstream TCP/DSI session lazily if not yet connected.
    private func ensureConnected() async throws -> (client: AFPClient, volumeID: UInt16, generation: UInt64) {
        if let client = upstreamClient, let volID = upstreamVolumeID {
            return (client, volID, sessionGeneration)
        }
        if let existingTask = connectTask {
            return try await existingTask.value
        }

        let cfg = self.config
        let factory = self.clientFactory
        let log = self.logger
        connectEpoch &+= 1
        let epoch = connectEpoch

        let task = Task<(AFPClient, UInt16, UInt64), any Error> {
            let client = factory(cfg)
            do {
                log.info("Connecting upstream AFP-over-TCP proxy to \(cfg.formattedURL(includeCredentials: false))")
                try await client.connect()
                if cfg.isGuest {
                    try await client.loginGuest()
                } else {
                    try await client.login(username: cfg.username, password: cfg.password ?? "", allowCleartext: cfg.allowCleartextPassword ?? false)
                }
                let volID = try await client.openVolume(name: cfg.remoteVolume, password: cfg.volumePassword)
                let version = await client.afpVersion
                log.info("Bridged upstream volume '\(cfg.remoteVolume)' (upstreamVolID=\(volID), negotiated=\(version.rawValue))")
                return try await self.commitConnectedSession(client: client, upstreamVolumeID: volID, epoch: epoch)
            } catch {
                await client.disconnect()
                throw error
            }
        }
        connectTask = task
        defer {
            if connectEpoch == epoch {
                connectTask = nil
            }
        }
        do {
            return try await task.value
        } catch {
            throw Self.mapUpstreamError(error)
        }
    }

    private func commitConnectedSession(
        client: AFPClient,
        upstreamVolumeID: UInt16,
        epoch: UInt64
    ) async throws -> (AFPClient, UInt16, UInt64) {
        guard connectEpoch == epoch, !Task.isCancelled else {
            try? await client.closeVolume(upstreamVolumeID)
            await client.disconnect()
            throw CancellationError()
        }
        self.upstreamClient = client
        self.upstreamVolumeID = upstreamVolumeID
        self.sessionGeneration &+= 1
        // Reset directory ID remapping baseline to root = 2; tracked subpaths re-resolve lazily if needed.
        self.localToUpstreamDirID = [2: 2]
        self.upstreamToLocalDirID = [2: 2]
        self.lastUpstreamReply = .now
        return (client, upstreamVolumeID, self.sessionGeneration)
    }

    /// Drop a broken upstream connection (only if `expectedGeneration` matches the current
    /// generation so concurrent callers don't tear down a freshly established replacement)
    /// and reconnect cleanly.
    fileprivate func reconnectAfterFailure(expectedGeneration: UInt64) async throws -> (client: AFPClient, volumeID: UInt16, generation: UInt64) {
        if sessionGeneration == expectedGeneration {
            logger.warning("Upstream TCP/DSI session dropped (gen \(expectedGeneration)); reconnecting to \(config.formattedURL(includeCredentials: false))")
            let deadClient = upstreamClient
            upstreamClient = nil
            upstreamVolumeID = nil
            if let deadClient {
                await deadClient.disconnect()
            }
        }
        return try await ensureConnected()
    }

    /// Whether an operation may be sent again when the connection dropped before its reply came.
    private enum RetryPolicy {
        case safeToRepeat
        /// Creating, deleting, renaming and moving. The server may have done it already, and a second
        /// try would report "already exists" or "not found". Same rule as the FUSE and Finder mounts.
        case mustNotRepeat
    }

    /// Execute an upstream AFP volume operation. When the TCP/DSI connection drops, reconnect, and
    /// repeat the operation once if `policy` allows it.
    private func withUpstream<T: Sendable>(
        _ policy: RetryPolicy = .safeToRepeat,
        _ operation: @Sendable (AFPClient, UInt16) async throws -> T
    ) async throws -> T {
        if policy == .mustNotRepeat, let last = lastUpstreamReply, last.duration(to: .now) > .seconds(5) {
            // Find out with a harmless question whether the connection was dropped while idle.
            _ = try await withUpstream { client, volID in try await client.getVolumeParams(volID) }
        }
        let initial = try await ensureConnected()
        do {
            let result = try await operation(initial.client, initial.volumeID)
            lastUpstreamReply = .now
            return result
        } catch {
            guard Self.isRecoverableTransportError(error) else {
                throw Self.mapUpstreamError(error)
            }
            let recovered = try await reconnectAfterFailure(expectedGeneration: initial.generation)
            // `notConnected` means that the request never left this computer.
            var wasNeverSent = false
            if case AFPError.notConnected = error { wasNeverSent = true }
            guard policy == .safeToRepeat || wasNeverSent else {
                throw AFPVolumeError(.miscErr, "the connection dropped during the change, so whether the server made it is unknown")
            }
            do {
                return try await operation(recovered.client, recovered.volumeID)
            } catch {
                throw Self.mapUpstreamError(error)
            }
        }
    }

    /// Resolve a downstream AFP `directoryID` to the current upstream `directoryID`.
    ///
    /// On the normal path `localToUpstreamDirID[directoryID]` hits in O(1) (or passes through
    /// `directoryID` directly). After an upstream server restart that changed CNIDs, walks
    /// `localDirPath[directoryID]` from root (`2`) to re-acquire the live upstream directory ID.
    fileprivate func resolveUpstreamDirID(
        _ localDirID: UInt32,
        client: AFPClient,
        upstreamVolID: UInt16
    ) async throws -> UInt32 {
        if localDirID == 2 { return 2 }
        if let mapped = localToUpstreamDirID[localDirID] {
            return mapped
        }
        // If we recorded path components for this directory before a reconnect, re-walk from root.
        if let components = localDirPath[localDirID], !components.isEmpty {
            var currentDirID: UInt32 = 2
            for segment in components {
                let info = try await client.getFileDirParams(
                    volumeID: upstreamVolID,
                    directoryID: currentDirID,
                    path: segment
                )
                guard info.isDirectory else {
                    throw AFPVolumeError.dirNotFound
                }
                currentDirID = info.nodeID
            }
            localToUpstreamDirID[localDirID] = currentDirID
            if upstreamToLocalDirID[currentDirID] == nil { upstreamToLocalDirID[currentDirID] = localDirID }
            return currentDirID
        }
        // One of ours means nothing to the server. The client gets kFPDirNotFound and lists the parent again.
        guard !refusesUnknownIDs, localDirID < Self.firstOwnDirID else { throw AFPVolumeError.dirNotFound }
        // Unknown prior mapping: pass the upstream CNID straight through.
        return localDirID
    }

    /// The ID that the client knows, or gets now, for the upstream directory `upstreamID`, named `name`
    /// inside `parentLocalDirID`. Also records its path, so that the ID outlives a server that numbers
    /// its folders anew.
    ///
    /// *Inside AppleTalk, 2nd Ed.*, Ch. 13 (p. 13-14): a directory ID names one directory for as long as
    /// the volume exists. After such a restart the server may give an ID the client holds to another
    /// folder; passing it on would let the client change the wrong one.
    private func localDirID(for upstreamID: UInt32, parentLocalDirID: UInt32, name: String) -> UInt32 {
        guard upstreamID >= 3, !name.isEmpty else { return upstreamID }
        let path = localDirPath[parentLocalDirID].map { $0 + [name] }
        let localID: UInt32
        if let known = upstreamToLocalDirID[upstreamID] {
            localID = known
        } else if sessionGeneration > 1, let path, let known = localDirPath.first(where: { $0.value == path })?.key {
            localID = known
        } else if refusesUnknownIDs || upstreamID >= Self.firstOwnDirID
                    || localDirPath[upstreamID] != nil || localToUpstreamDirID[upstreamID] != nil {
            localID = nextOwnDirID
            nextOwnDirID += 1
        } else {
            localID = upstreamID
        }
        remember(localID, for: upstreamID, path: path, in: parentLocalDirID)
        return localID
    }

    /// The ID that the client gets for a file. Files and folders share one set of IDs (*Inside AppleTalk,
    /// 2nd Ed.*, Ch. 13, p. 13-14), so when the client knows this number as a folder, the file gets one of
    /// our own for as long as this connection lasts.
    private func localFileID(for upstreamID: UInt32) -> UInt32 {
        if let known = upstreamToLocalDirID[upstreamID] { return known }
        guard localDirPath[upstreamID] != nil || localToUpstreamDirID[upstreamID] != nil else { return upstreamID }
        let localID = nextOwnDirID
        nextOwnDirID += 1
        remember(localID, for: upstreamID)
        return localID
    }

    /// How many items are remembered now.
    var rememberedItems: Int { max(localDirPath.count, localToUpstreamDirID.count) }

    /// Notes for this connection that the client knows `upstreamID` as `localID`, and the folder's `path` for the
    /// connections after it. A full table starts again with the folder `parentLocalDirID`, whose items are being
    /// listed.
    private func remember(_ localID: UInt32, for upstreamID: UInt32, path: [String]? = nil, in parentLocalDirID: UInt32 = 2) {
        if localDirPath[localID] == nil, path != nil || localToUpstreamDirID[localID] == nil {
            do {
                try knownDirectories.count(path)
            } catch {
                forgetFolders(except: parentLocalDirID)
                knownDirectories = directoryLimit
                // These few are kept whatever the limit is.
                if parentLocalDirID != 2 { try? knownDirectories.count(localDirPath[parentLocalDirID]) }
                try? knownDirectories.count(path)
            }
        }
        localToUpstreamDirID[localID] = upstreamID
        upstreamToLocalDirID[upstreamID] = localID
        if let path { localDirPath[localID] = path }
    }

    /// Forgets all folders but the root and `folder`. Listing a folder remembers what is in it again.
    private func forgetFolders(except folder: UInt32) {
        localDirPath = localDirPath.filter { $0.key == 2 || $0.key == folder }
        localToUpstreamDirID = localToUpstreamDirID.filter { $0.key == 2 || $0.key == folder }
        upstreamToLocalDirID = upstreamToLocalDirID.filter { $0.value == 2 || $0.value == folder }
        hasForgottenFolders = true
    }

    /// Whether a number that is not in the table can't be passed on to the server: the client may have it from an
    /// earlier connection, for a folder that is forgotten, and the server may have given it to another one since.
    /// From then on the client gets only IDs of our own, and has to list a folder again whose ID is unknown.
    private var refusesUnknownIDs: Bool { hasForgottenFolders && sessionGeneration > 1 }

    /// `item` as the client sees it, with our IDs for the item and its parent.
    private func converted(_ item: AFPFileInfo, requestedIn directoryID: UInt32) -> ServerFileInfo {
        var info = Self.convertFileInfo(item)
        if info.parentDirectoryID >= 2 {
            info.parentDirectoryID = upstreamToLocalDirID[info.parentDirectoryID] ?? info.parentDirectoryID
        }
        if info.isDirectory {
            let parent = info.parentDirectoryID >= 2 ? info.parentDirectoryID : directoryID
            info.nodeID = localDirID(for: info.nodeID, parentLocalDirID: parent, name: info.name)
        } else {
            info.nodeID = localFileID(for: info.nodeID)
        }
        if AFPLongNameMangler.mangledName(for: info.name, nodeID: info.nodeID, encoding: macEncoding) != info.name {
            let parent = info.parentDirectoryID >= 2 ? info.parentDirectoryID : directoryID
            // Forgotten names are found again by listing the folder (`realName(of:in:)`).
            if realNames.count >= AFPTreeLimit.maximumItems { realNames.removeAll() }
            realNames[info.nodeID] = (parent, info.name)
        }
        return info
    }

    /// The server's name for `name`, which may be the `#ID` form that an AFP 2.x client got for a
    /// name it can't show. Any other name is returned unchanged, also one that only looks like such a form:
    /// a file that has exactly this name comes first, as in ``LocalFilesystemVolume``.
    private func realName(of name: String, in directoryID: UInt32) async throws -> String {
        guard let nodeID = AFPLongNameMangler.mangledCNID(from: name, encoding: macEncoding) else { return name }
        if realNames[nodeID] == nil {
            // The client can know the name from before a restart. Listing the folder finds it again.
            _ = try await enumerate(directoryID: directoryID, path: "")
        }
        guard let known = realNames[nodeID], known.directoryID == directoryID,
              macEncoding.equal(
                AFPLongNameMangler.mangledName(for: known.name, nodeID: nodeID, encoding: macEncoding), name
              ) else { return name }
        do {
            let found = try await withUpstream { client, volID in
                let upDir = try await self.resolveUpstreamDirID(directoryID, client: client, upstreamVolID: volID)
                return try await client.getFileDirParams(volumeID: volID, directoryID: upDir, path: name)
            }
            // The server may resolve `#ID` names itself, and then reports the real name.
            if macEncoding.equal(found.name, name) { return name }
        } catch let error as AFPVolumeError where error.resultCode == AFPResultCode.objectNotFound.rawValue {}
        return known.name
    }

    // MARK: - AFPServerVolume Protocol Implementation

    /// Query live volume parameters from the upstream AFP-over-TCP server (`FPGetVolParms`, `0x11`;
    /// *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-102–13-103; *Apple Filing Protocol Reference* AFP 2.2+/3.x).
    public func getVolumeInfo() async throws -> VolumeInfo {
        let upstreamInfo = try await withUpstream { client, volID in
            try await client.getVolumeParams(volID)
        }
        var info = VolumeInfo()
        info.attributes = upstreamInfo.attributes.rawValue
        if isReadOnly {
            info.attributes |= AFPVolumeAttributes.readOnly
        }
        if let created = upstreamInfo.creationDate {
            info.creationDate = Self.afpTimestamp(from: created)
        }
        if let modified = upstreamInfo.modificationDate {
            info.modificationDate = Self.afpTimestamp(from: modified)
        }
        if let backedUp = upstreamInfo.backupDate {
            info.backupDate = Self.afpTimestamp(from: backedUp)
        }
        info.freeBytes = upstreamInfo.freeBytes
        info.totalBytes = upstreamInfo.totalBytes
        info.blockSize = upstreamInfo.blockSize > 0 ? upstreamInfo.blockSize : 4096
        return info
    }

    /// Enumerate directory offspring on the upstream server (`FPEnumerateExt2` / `FPEnumerateExt`
    /// on AFP 3.x, or `FPEnumerate` on AFP 2.x), preserving UTF-8 names, 32-byte FinderInfo,
    /// both fork lengths, timestamps, attributes, and node IDs.
    public func enumerate(directoryID: UInt32, path: String) async throws -> [ServerFileInfo] {
        let path = try await realName(of: path, in: directoryID)
        let rawItems = try await withUpstream { client, volID in
            let upDir = try await self.resolveUpstreamDirID(directoryID, client: client, upstreamVolID: volID)
            return try await client.enumerate(volumeID: volID, directoryID: upDir, path: path)
        }

        return rawItems.map { converted($0, requestedIn: directoryID) }
    }

    /// Retrieve file or directory parameters from the upstream server (`FPGetFileDirParms`, `0x22`;
    /// *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-83–13-88).
    public func getFileDirParams(directoryID: UInt32, path: String) async throws -> ServerFileInfo {
        let path = try await realName(of: path, in: directoryID)
        let item = try await withUpstream { client, volID in
            let upDir = try await self.resolveUpstreamDirID(directoryID, client: client, upstreamVolID: volID)
            return try await client.getFileDirParams(volumeID: volID, directoryID: upDir, path: path)
        }
        if directoryID == 2 && path.isEmpty {
            var converted = Self.convertFileInfo(item)
            // Expose the configured local display name for the volume root (DirID 2).
            converted.nodeID = 2
            converted.parentDirectoryID = 1
            converted.isDirectory = true
            converted.name = self.name
            return converted
        }
        return converted(item, requestedIn: directoryID)
    }

    /// Create an empty file on the upstream server (`FPCreateFile`, `0x07`;
    /// *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-69–13-70).
    public func createFile(directoryID: UInt32, name: String) async throws {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        try await withUpstream(.mustNotRepeat) { client, volID in
            let upDir = try await self.resolveUpstreamDirID(directoryID, client: client, upstreamVolID: volID)
            try await client.createFile(volumeID: volID, directoryID: upDir, name: name, hardCreate: false)
        }
        catalogMutationCount &+= 1
    }

    /// Create a directory on the upstream server (`FPCreateDir`, `0x06`;
    /// *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-67–13-68) and return its upstream directory ID.
    public func createDirectory(directoryID: UInt32, name: String) async throws -> UInt32 {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        let newDirID = try await withUpstream(.mustNotRepeat) { client, volID in
            let upDir = try await self.resolveUpstreamDirID(directoryID, client: client, upstreamVolID: volID)
            return try await client.createDirectory(volumeID: volID, directoryID: upDir, name: name)
        }
        catalogMutationCount &+= 1
        return localDirID(for: newDirID, parentLocalDirID: directoryID, name: name)
    }

    /// Delete a file or empty directory on the upstream server (`FPDelete`, `0x08`;
    /// *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-71–13-72).
    public func delete(directoryID: UInt32, path: String) async throws {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        let path = try await realName(of: path, in: directoryID)
        try await withUpstream(.mustNotRepeat) { client, volID in
            let upDir = try await self.resolveUpstreamDirID(directoryID, client: client, upstreamVolID: volID)
            try await client.delete(volumeID: volID, directoryID: upDir, path: path)
        }
        if path.isEmpty && directoryID >= 3 {
            localDirPath.removeValue(forKey: directoryID)
            if let upstreamID = localToUpstreamDirID.removeValue(forKey: directoryID) {
                upstreamToLocalDirID[upstreamID] = nil
            }
        }
        catalogMutationCount &+= 1
    }

    /// Rename a file or directory on the upstream server (`FPRename`, `0x1C`;
    /// *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-130–13-131).
    public func rename(directoryID: UInt32, oldPath: String, newName: String) async throws {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        let oldPath = try await realName(of: oldPath, in: directoryID)
        try await withUpstream(.mustNotRepeat) { client, volID in
            let upDir = try await self.resolveUpstreamDirID(directoryID, client: client, upstreamVolID: volID)
            try await client.rename(volumeID: volID, directoryID: upDir, oldPath: oldPath, newName: newName)
        }
        // Update tracked directory path entries if a cached subdirectory was renamed.
        if let parentComponents = localDirPath[directoryID] {
            let oldPrefix = parentComponents + [oldPath]
            let newPrefix = parentComponents + [newName]
            for (dirID, comps) in localDirPath where comps.starts(with: oldPrefix) {
                localDirPath[dirID] = newPrefix + comps.dropFirst(oldPrefix.count)
            }
        }
        catalogMutationCount &+= 1
    }

    /// Move and optionally rename a file or directory on the upstream server (`FPMoveAndRename`, `0x17`;
    /// *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-114–13-116).
    public func move(directoryID: UInt32, path: String, to destinationID: UInt32, newName: String?) async throws {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        let clientPath = path
        let path = try await realName(of: clientPath, in: directoryID)
        // Dragging an item to another folder sends its `#ID` name as the new name too.
        let newName = path != clientPath && newName.map({ macEncoding.equal($0, clientPath) }) == true ? nil : newName
        try await withUpstream(.mustNotRepeat) { client, volID in
            let srcDir = try await self.resolveUpstreamDirID(directoryID, client: client, upstreamVolID: volID)
            let dstDir = try await self.resolveUpstreamDirID(destinationID, client: client, upstreamVolID: volID)
            try await client.moveAndRename(
                volumeID: volID,
                sourceDirectoryID: srcDir,
                destDirectoryID: dstDir,
                sourcePath: path,
                destPath: "",
                newName: newName ?? ""
            )
        }
        // Update tracked directory path cache when moving a known subdirectory.
        if let srcParent = localDirPath[directoryID], let dstParent = localDirPath[destinationID] {
            let oldLeaf = path
            let newLeaf = (newName?.isEmpty == false) ? newName! : oldLeaf
            if !oldLeaf.isEmpty {
                let oldPrefix = srcParent + [oldLeaf]
                let newPrefix = dstParent + [newLeaf]
                for (dirID, comps) in localDirPath where comps.starts(with: oldPrefix) {
                    localDirPath[dirID] = newPrefix + comps.dropFirst(oldPrefix.count)
                }
            }
        }
        catalogMutationCount &+= 1
    }

    /// Forward settable metadata (`FinderInfo`, creation/modification/backup dates, and
    /// file/directory attributes) to the upstream server (`FPSetFileDirParms` `0x23`,
    /// `FPSetFileParms` `0x1E`, `FPSetDirParms` `0x1D`; *Inside AppleTalk, 2nd Ed.* Ch. 13
    /// pp. 13-132–13-139).
    public func setFileDirParams(directoryID: UInt32, path: String, params: SettableFileDirParams) async throws {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        let path = try await realName(of: path, in: directoryID)

        var newFinderInfo: FinderInfo? = (params.bitmap & SettableFileDirParams.finderInfoBit != 0 && params.finderInfo.count == 32)
            ? FinderInfo(data: params.finderInfo, isDirectory: false)
            : nil
        let creationDate: Date? = (params.bitmap & SettableFileDirParams.creationDateBit != 0)
            ? Self.date(fromAFPTimestamp: params.creationDate)
            : nil
        let modificationDate: Date? = (params.bitmap & SettableFileDirParams.modificationDateBit != 0)
            ? Self.date(fromAFPTimestamp: params.modificationDate)
            : nil
        let backupDate: Date? = (params.bitmap & SettableFileDirParams.backupDateBit != 0)
            ? Self.date(fromAFPTimestamp: params.backupDate)
            : nil
        // The upstream connection has no call for the ProDOS type of an Apple II, so it goes into the Finder info, as
        // *Inside AppleTalk* p. 13-19 says for a server that gets only one of the two. Reading it turns it back.
        if params.bitmap & SettableFileDirParams.proDOSInfoBit != 0, params.proDOSInfo.count == AFPProDOSInfo.wireLength {
            guard let proDOS = AFPProDOSInfo(wireData: params.proDOSInfo) else {
                throw AFPVolumeError(.paramErr, "invalid ProDOS info")
            }
            let target = try await withUpstream { client, volID in
                let upDir = try await self.resolveUpstreamDirID(directoryID, client: client, upstreamVolID: volID)
                return try await client.getFileDirParams(volumeID: volID, directoryID: upDir, path: path)
            }
            if target.isDirectory {
                // A folder's type is always $0F (p. 13-18).
                guard proDOS.fileType == AFPProDOSInfo.directoryFileType, proDOS.fileTypeHigh == 0 else {
                    throw AFPVolumeError.accessDenied
                }
            } else if newFinderInfo == nil {
                let current = target.finderInfo?.data ?? Data(count: 32)
                newFinderInfo = FinderInfo(data: proDOS.applyingToFinderInfo(current, keepingAuxType: true), isDirectory: false)
            }
        }
        let finderInfo = newFinderInfo
        let hasCommonParams = finderInfo != nil || creationDate != nil || modificationDate != nil || backupDate != nil
        let hasAttributes = (params.bitmap & SettableFileDirParams.attributesBit) != 0
        // A Mac copying a file sets its dates while the file is open. It is still the same file, so
        // the forks open on it have to expect the new date. Forks of a file that was replaced under
        // the same name and ID keep the old one.
        let before = creationDate != nil && !openFiles.isEmpty
            ? try? await identity(directoryID: directoryID, path: path) : nil

        try await withUpstream { client, volID in
            let upDir = try await self.resolveUpstreamDirID(directoryID, client: client, upstreamVolID: volID)
            if hasCommonParams {
                try await client.setFileDirParams(
                    volumeID: volID,
                    directoryID: upDir,
                    path: path,
                    finderInfo: finderInfo,
                    creationDate: creationDate,
                    modificationDate: modificationDate,
                    backupDate: backupDate
                )
            }
            if hasAttributes {
                let targetInfo = try await client.getFileDirParams(volumeID: volID, directoryID: upDir, path: path)
                let setFlag = (params.attributes & 0x8000) != 0
                let attrMask = AFPFileInfo.FileAttributes(rawValue: params.attributes & 0x7FFF)
                try await client.setAttributes(
                    volumeID: volID,
                    directoryID: upDir,
                    path: path,
                    isDirectory: targetInfo.isDirectory,
                    attributes: attrMask,
                    set: setFlag
                )
            }
        }
        catalogMutationCount &+= 1
        if let before, let after = try? await identity(directoryID: directoryID, path: path), after.nodeID == before.nodeID {
            for (fileID, file) in openFiles where file.matches(before) { openFiles[fileID] = after }
        }
    }

    /// Open a data or resource fork on the upstream server (`FPOpenFork`, `0x1A`;
    /// *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-117–13-120) and return a ``RemoteAFPForkHandle``.
    public func openFork(directoryID: UInt32, path: String, resourceFork: Bool, accessMode: UInt16) async throws -> any ForkHandle {
        let wantsWrite = (accessMode & 0x0002) != 0
        if isReadOnly && wantsWrite {
            throw AFPVolumeError.volLocked
        }
        let path = try await realName(of: path, in: directoryID)
        // Normalize access mode: strip write/deny-write bits on read-only volumes, and default to .read if 0.
        let effectiveRaw: UInt16
        if isReadOnly {
            let stripped = accessMode & ~UInt16(0x0002)
            effectiveRaw = stripped == 0 ? ForkAccessMode.read.rawValue : stripped
        } else {
            effectiveRaw = accessMode == 0 ? ForkAccessMode.read.rawValue : accessMode
        }
        let upstreamMode = ForkAccessMode(rawValue: effectiveRaw)
        let forkReadOnly = isReadOnly || !wantsWrite

        let opened: (forkRef: UInt16, generation: UInt64) = try await {
            let initial = try await ensureConnected()
            do {
                let upDir = try await resolveUpstreamDirID(directoryID, client: initial.client, upstreamVolID: initial.volumeID)
                let ref = try await initial.client.openFork(
                    volumeID: initial.volumeID,
                    directoryID: upDir,
                    path: path,
                    resourceFork: resourceFork,
                    accessMode: upstreamMode
                )
                return (ref, initial.generation)
            } catch {
                guard Self.isRecoverableTransportError(error) else {
                    throw Self.mapUpstreamError(error)
                }
                let recovered = try await reconnectAfterFailure(expectedGeneration: initial.generation)
                do {
                    let upDir = try await resolveUpstreamDirID(directoryID, client: recovered.client, upstreamVolID: recovered.volumeID)
                    let ref = try await recovered.client.openFork(
                        volumeID: recovered.volumeID,
                        directoryID: upDir,
                        path: path,
                        resourceFork: resourceFork,
                        accessMode: upstreamMode
                    )
                    return (ref, recovered.generation)
                } catch {
                    throw Self.mapUpstreamError(error)
                }
            }
        }()

        let file: RemoteFileIdentity
        do {
            file = try await identity(directoryID: directoryID, path: path)
        } catch {
            // Nobody else knows the reference, so nobody else can close the fork.
            if let client = upstreamClient, sessionGeneration == opened.generation {
                try? await client.closeFork(opened.forkRef)
            }
            throw error
        }
        let fileID = UUID()
        openFiles[fileID] = file

        return RemoteAFPForkHandle(
            proxy: self,
            fileID: fileID,
            upstreamForkRef: opened.forkRef,
            sessionGeneration: opened.generation,
            directoryID: directoryID,
            path: path,
            isResourceFork: resourceFork,
            accessMode: upstreamMode,
            isReadOnly: forkReadOnly
        )
    }

    /// Flush buffered volume writes/metadata upstream (`FPFlush`, `0x0A`;
    /// *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-77).
    public func flush() async throws {
        try await withUpstream { client, volID in
            try await client.flushVolume(volID)
        }
    }

    /// Durably sync directory metadata upstream (`FPSyncDir`, `0x4E`, AFP 3.2+ with `FPFlush` fallback).
    public func syncDirectory(directoryID: UInt32) async throws {
        try await withUpstream { client, volID in
            let upDir = try await self.resolveUpstreamDirID(directoryID, client: client, upstreamVolID: volID)
            try await client.syncDirectory(volumeID: volID, directoryID: upDir)
        }
    }

    // MARK: - Fork Reconnect Helpers (Internal to RemoteAFPForkHandle)

    /// Return the live `AFPClient` if `expectedGeneration` still matches the active upstream
    /// session, or reconnect and re-open the specified fork when the session has rolled over.
    func activeClientForFork(
        currentForkRef: UInt16,
        generation: UInt64,
        directoryID: UInt32,
        path: String,
        isResourceFork: Bool,
        accessMode: ForkAccessMode,
        fileID: UUID
    ) async throws -> (client: AFPClient, forkRef: UInt16, generation: UInt64) {
        if let client = upstreamClient, upstreamVolumeID != nil, sessionGeneration == generation {
            return (client, currentForkRef, generation)
        }
        let session = try await ensureConnected()
        let upDir = try await resolveUpstreamDirID(directoryID, client: session.client, upstreamVolID: session.volumeID)
        try await verify(fileID, client: session.client, volumeID: session.volumeID, directoryID: upDir, path: path)
        let newRef = try await session.client.openFork(
            volumeID: session.volumeID,
            directoryID: upDir,
            path: path,
            resourceFork: isResourceFork,
            accessMode: accessMode
        )
        return (session.client, newRef, session.generation)
    }

    /// The upstream file (directory ID, name) means now, to tell whether it is still the same one.
    fileprivate func identity(directoryID: UInt32, path: String) async throws -> RemoteFileIdentity {
        try await withUpstream { client, volID in
            let upDir = try await self.resolveUpstreamDirID(directoryID, client: client, upstreamVolID: volID)
            let info = try await client.getFileDirParams(volumeID: volID, directoryID: upDir, path: path)
            return RemoteFileIdentity(nodeID: info.nodeID, creationDate: info.creationDate)
        }
    }

    /// Refuse to go on with an open fork unless its name still means the file that was opened. If
    /// that is not certain, an I/O error is better than data in the wrong file.
    private func verify(
        _ fileID: UUID, client: AFPClient, volumeID: UInt16, directoryID: UInt32, path: String
    ) async throws {
        let info = try await client.getFileDirParams(volumeID: volumeID, directoryID: directoryID, path: path)
        let found = RemoteFileIdentity(nodeID: info.nodeID, creationDate: info.creationDate)
        guard let opened = openFiles[fileID], opened.matches(found) else {
            throw AFPVolumeError(.miscErr, "the remote file may have been replaced while disconnected")
        }
    }

    /// Force a reconnect after a fork I/O call encountered a dropped upstream TCP/DSI socket,
    /// re-opening the same fork on the new upstream session.
    func reopenForkAfterFailure(
        failedGeneration: UInt64,
        directoryID: UInt32,
        path: String,
        isResourceFork: Bool,
        accessMode: ForkAccessMode,
        fileID: UUID
    ) async throws -> (client: AFPClient, forkRef: UInt16, generation: UInt64) {
        let recovered = try await reconnectAfterFailure(expectedGeneration: failedGeneration)
        do {
            let upDir = try await resolveUpstreamDirID(directoryID, client: recovered.client, upstreamVolID: recovered.volumeID)
            try await verify(fileID, client: recovered.client, volumeID: recovered.volumeID, directoryID: upDir, path: path)
            let newRef = try await recovered.client.openFork(
                volumeID: recovered.volumeID,
                directoryID: upDir,
                path: path,
                resourceFork: isResourceFork,
                accessMode: accessMode
            )
            return (recovered.client, newRef, recovered.generation)
        } catch {
            throw Self.mapUpstreamError(error)
        }
    }

    /// Close an upstream fork reference if it still belongs to the active upstream session.
    func closeUpstreamFork(_ forkRef: UInt16, generation: UInt64, fileID: UUID) async throws {
        openFiles[fileID] = nil
        guard let client = upstreamClient, sessionGeneration == generation else {
            return
        }
        try await client.closeFork(forkRef)
    }

    // MARK: - Protocol Type & Error Conversion

    /// Convert an upstream ``AFPFileInfo`` into a server ``ServerFileInfo``, preserving
    /// 32-byte FinderInfo, dual fork lengths, timestamps, attributes, and node IDs losslessly.
    private static func convertFileInfo(_ item: AFPFileInfo) -> ServerFileInfo {
        var info = ServerFileInfo()
        info.nodeID = item.nodeID
        info.parentDirectoryID = item.parentDirectoryID
        info.isDirectory = item.isDirectory
        info.name = item.name
        info.attributes = item.attributes.rawValue
        if let created = item.creationDate {
            info.creationDate = afpTimestamp(from: created)
        }
        if let modified = item.modificationDate {
            info.modificationDate = afpTimestamp(from: modified)
        }
        if let backedUp = item.backupDate {
            info.backupDate = afpTimestamp(from: backedUp)
        }
        if let fi = item.finderInfo, fi.data.count == 32 {
            info.finderInfo = fi.data
        } else {
            info.finderInfo = Data(count: 32)
        }
        info.dataForkLength = item.dataForkLength
        info.resourceForkLength = item.resourceForkLength
        info.offspringCount = item.offspringCount
        return info
    }

    /// Map an upstream error into ``AFPVolumeError``, preserving exact AFP result codes
    /// (*Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-45–13-46) so downstream Classic Macs see
    /// authentic error semantics (`-5018`, `-5017`, `-5007`, `-5031`, `-5000`, `-5008`, etc.).
    static func mapUpstreamError(_ error: any Error) -> AFPVolumeError {
        if let volErr = error as? AFPVolumeError {
            return volErr
        }
        if let afpErr = error as? AFPError {
            switch afpErr {
            case .afpError(let code, _):
                return AFPVolumeError(resultCode: code)
            case .readOnlyMode:
                return AFPVolumeError.volLocked
            case .authenticationFailed(let msg):
                return AFPVolumeError(.userNotAuth, msg)
            case .nameNotSupported:
                return AFPVolumeError(.paramErr, afpErr.localizedDescription)
            default:
                return AFPVolumeError(.miscErr, afpErr.localizedDescription)
            }
        }
        return AFPVolumeError(.miscErr, "\(error)")
    }

    /// Returns `true` when `error` indicates a dropped or unreachable upstream TCP/DSI session
    /// that can be recovered by reconnecting and re-opening the volume, as opposed to an
    /// authoritative AFP protocol error returned by a healthy server.
    static func isRecoverableTransportError(_ error: any Error) -> Bool {
        if error is AFPVolumeError {
            return false
        }
        if let afpErr = error as? AFPError {
            switch afpErr {
            case .notConnected, .connectionFailed:
                return true
            case .afpError, .authenticationFailed, .unsupportedVersion, .nameNotSupported,
                 .unsupportedUAM, .protocolError, .readOnlyMode, .cleartextPasswordRequired:
                return false
            }
        }
        // Underlying NIO / POSIX socket errors (EOF, EPIPE, ECONNRESET, ioOnClosedChannel)
        return true
    }

    /// Convert a `Date` to an AFP timestamp (signed 32-bit seconds since 2000-01-01 00:00:00 UTC;
    /// *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-11).
    private static func afpTimestamp(from date: Date) -> UInt32 {
        let afpEpoch: TimeInterval = 946_684_800
        let delta = date.timeIntervalSince1970 - afpEpoch
        let clamped = max(TimeInterval(Int32.min), min(TimeInterval(Int32.max), delta))
        return UInt32(bitPattern: Int32(clamped))
    }

    /// Convert an AFP timestamp (seconds since 2000-01-01 00:00:00 UTC) back to `Date`.
    private static func date(fromAFPTimestamp timestamp: UInt32) -> Date {
        let afpEpoch: TimeInterval = 946_684_800
        return Date(timeIntervalSince1970: afpEpoch + TimeInterval(Int32(bitPattern: timestamp)))
    }
}

#endif // !os(WASI)
