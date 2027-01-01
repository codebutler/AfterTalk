// AFPServerCore.swift
// AFPServer
//
// Main AFP server orchestrator that coordinates transport, sessions, and volumes.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import AppleTalkCore
import Logging
import AFPProtocol
import Utilities

/// A server session as the host sees it (`AFPServerCore.sessions()`).
public struct AFPServerSessionInfo: Sendable, Equatable {
    /// The server's own ID for the session: never reused while it runs.
    public var id: UInt32
    /// The ASP session ID (one byte, reused).
    public var aspSessionID: UInt8
    /// The workstation session socket (nil for TCP/DSI sessions).
    public var client: AppleTalkAddress?
    /// Human-readable client endpoint (AppleTalk `net.node.socket` or TCP `ip:port`).
    public var clientDescription: String
    /// Verified P2P peer ID (nil for local LAN sessions).
    public var peerID: String?
    /// Verified P2P peer display name (nil for local LAN sessions).
    public var peerDisplayName: String?
    /// The user logged in, "" before login.
    public var userName: String
    public var isLoggedIn: Bool
    public var isGuest: Bool
    public var openForks: Int
    /// Names of the volumes the session has open.
    public var openVolumes: [String]
    public var connectedSince: Date

    public init(
        id: UInt32, aspSessionID: UInt8, client: AppleTalkAddress?, clientDescription: String = "",
        peerID: String? = nil, peerDisplayName: String? = nil,
        userName: String = "", isLoggedIn: Bool = false,
        isGuest: Bool = false, openForks: Int = 0, openVolumes: [String] = [], connectedSince: Date
    ) {
        self.id = id
        self.aspSessionID = aspSessionID
        self.client = client
        self.clientDescription = clientDescription
        self.peerID = peerID
        self.peerDisplayName = peerDisplayName
        self.userName = userName
        self.isLoggedIn = isLoggedIn
        self.isGuest = isGuest
        self.openForks = openForks
        self.openVolumes = openVolumes
        self.connectedSince = connectedSince
    }
}

/// A server session starting or ending.
public enum AFPServerSessionEvent: Sendable, Equatable {
    case opened(AFPServerSessionInfo)
    case closed(id: UInt32, reason: AFPServerSessionEndReason)
}

/// Server-wide fork synchronization: the access and deny modes of every open fork
/// (`FPOpenFork`, p. 13-36) and the byte-range locks of `FPByteRangeLock` (`0x01`).
///
/// Implements the AFP byte-range locking model specified in *Inside AppleTalk, Second Edition*
/// (1990), Chapter 13, `FPByteRangeLock`, pp. 13-55 to 13-57:
/// - Lock ownership is scoped by `(sessionID, forkRef)` (`OForkRefNum`) — two opens of the same
///   fork act as independent owners even within the same session.
/// - Overlapping locks by the **same** `(sessionID, forkRef)` fail with `kFPRangeOverlap` (`-5021`).
/// - Overlapping locks by **another** `(sessionID, forkRef)` fail with `kFPLockErr` (`-5013`).
/// - Unlocking requires an exact `(start, length)` match held by that `(sessionID, forkRef)`
///   (partial unlocks are disallowed and return `kFPRangeNotLocked`, `-5020`).
/// - `FPCloseFork` and session teardown automatically release all locks held by the fork/session.
///
/// Required by Classic Mac OS 8.x/9 Finder when moving items to `Network Trash Folder`:
/// Finder opens `Network Trash Folder/Trash Can Usage Map` and probes byte offsets via
/// `FPByteRangeLock` (`0x01`) to claim a unique `Trash Can #N` slot; returning `-5024`
/// (`kFPCallNotSupported`) causes Mac OS 8.1 Finder to spin indefinitely.
final class AFPByteRangeLockTable: @unchecked Sendable {
    /// Canonical key identifying a single fork across all sessions on the server.
    struct ForkKey: Hashable, Sendable {
        let volumeID: UInt16
        let directoryID: UInt32
        let foldedPath: [UInt8]
        let isResourceFork: Bool

        /// Direct member-wise key.
        init(volumeID: UInt16, directoryID: UInt32, foldedPath: [UInt8], isResourceFork: Bool) {
            self.volumeID = volumeID
            self.directoryID = directoryID
            self.foldedPath = foldedPath
            self.isResourceFork = isResourceFork
        }

        /// Key for one fork of the file `item`, by its node ID so that it survives a rename or
        /// move while the fork is open and every session gets the same key whatever spelling of
        /// the name it used. (`directoryID` then holds the file's own ID and `foldedPath` is
        /// empty.) A volume that reports no node ID is keyed by parent directory and name.
        init(volumeID: UInt16, item: ServerFileInfo, isResourceFork: Bool, encoding: MacScriptEncoding) {
            self.init(
                volumeID: volumeID,
                directoryID: item.nodeID != 0 ? item.nodeID : item.parentDirectoryID,
                foldedPath: item.nodeID != 0 ? [] : encoding.foldKey(item.name),
                isResourceFork: isResourceFork
            )
        }
    }

    /// One successful `FPOpenFork`: who holds it, and the access and deny modes it contributes
    /// to the fork's cumulative modes (*Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-36).
    private struct OpenEntry: Sendable {
        let sessionID: UInt32
        let forkRef: UInt16
        /// Bit 0 read, bit 1 write (AccessMode bits 0-1, p. 13-117).
        let access: UInt16
        /// Bit 0 deny read, bit 1 deny write (AccessMode bits 4-5, p. 13-117).
        let deny: UInt16
    }

    /// A single locked byte range `[start, endInclusive]` held by one open fork reference.
    /// Uses closed-interval `endInclusive` with saturating addition so 64-bit `FPByteRangeLockExt`
    /// locks extending through `Int64.max` (`length == -1`) never overflow `Int64`.
    private struct LockEntry: Sendable {
        let sessionID: UInt32
        let forkRef: UInt16
        let start: Int64
        let length: Int64
        let endInclusive: Int64

        init(sessionID: UInt32, forkRef: UInt16, start: Int64, length: Int64) {
            self.sessionID = sessionID
            self.forkRef = forkRef
            self.start = start
            self.length = length
            let (end, overflow) = start.addingReportingOverflow(length - 1)
            self.endInclusive = overflow ? Int64.max : end
        }
    }

    /// Maximum total locks permitted server-wide before returning `kFPNoMoreLocks` (`-5015`).
    static let maxLocks = 4096

    /// Maximum byte-range locks a single session may hold, so no one session can exhaust the
    /// server-wide table and starve the others.
    static let maxLocksPerSession = 1024

    private let lock = PlatformLock()
    private var entriesByFork: [ForkKey: [LockEntry]] = [:]
    private var totalLocks = 0
    private var opensByFork: [ForkKey: [OpenEntry]] = [:]

    /// Record an open of `forkKey` with the AFP `accessMode`, unless it conflicts with an open
    /// already in place; returns `false` (`kFPDenyConflict`, `-5006`) on a conflict.
    ///
    /// *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-36 to 13-37, Table 13-1: the open succeeds only
    /// if the requested access is denied by no current open (cumulative deny mode) and the
    /// requested deny mode excludes no current access (cumulative access mode). Every open
    /// access path counts, the caller's own included (p. 13-118: the file's parameters come back
    /// with a conflict so the user can tell whether they are the one who has the fork open).
    func open(forkKey: ForkKey, sessionID: UInt32, forkRef: UInt16, accessMode: UInt16) -> Bool {
        let access = accessMode & 0x3
        let deny = (accessMode >> 4) & 0x3
        return lock.withLock {
            for entry in opensByFork[forkKey] ?? [] where access & entry.deny != 0 || deny & entry.access != 0 {
                return false
            }
            opensByFork[forkKey, default: []].append(
                OpenEntry(sessionID: sessionID, forkRef: forkRef, access: access, deny: deny)
            )
            return true
        }
    }

    /// Whether any session has either fork of `item` open (`kFPFileBusy`, `-5010`, from
    /// `FPDelete` p. 13-71 and a hard `FPCreateFile` p. 13-69: "open by any user").
    func isOpen(volumeID: UInt16, item: ServerFileInfo, encoding: MacScriptEncoding) -> Bool {
        lock.withLock {
            [false, true].contains { resource in
                opensByFork[ForkKey(volumeID: volumeID, item: item, isResourceFork: resource, encoding: encoding)] != nil
            }
        }
    }

    /// Forget the opens `matching` selects. The caller holds `lock`.
    private func removeOpens(matching: (OpenEntry) -> Bool) {
        for (key, entries) in opensByFork {
            let kept = entries.filter { !matching($0) }
            if kept.count != entries.count {
                opensByFork[key] = kept.isEmpty ? nil : kept
            }
        }
    }

    /// Attempt to acquire a byte-range lock `[start, start + length - 1]` on `forkKey`.
    ///
    /// Returns `.noError` on success, `.rangeOverlap` (`-5021`) if the same `(sessionID, forkRef)`
    /// already locks an overlapping byte, `.lockErr` (`-5013`) if another open fork holds an
    /// overlapping byte, or `.noMoreLocks` (`-5015`) if the table cap is reached.
    func acquire(
        forkKey: ForkKey,
        sessionID: UInt32,
        forkRef: UInt16,
        start: Int64,
        length: Int64
    ) -> AFPResultCode {
        lock.withLock {
            let (rawEnd, overflow) = start.addingReportingOverflow(length - 1)
            let endInclusive = overflow ? Int64.max : rawEnd
            let existing = entriesByFork[forkKey] ?? []
            for entry in existing {
                // Two closed intervals [a, b] and [c, d] overlap iff a <= d && c <= b.
                if start <= entry.endInclusive && entry.start <= endInclusive {
                    if entry.sessionID == sessionID && entry.forkRef == forkRef {
                        return .rangeOverlap
                    }
                    return .lockErr
                }
            }
            guard totalLocks < Self.maxLocks else {
                return .noMoreLocks
            }
            // Per-session cap: without it one logged-in or guest session can take every slot in the
            // server-wide table and make all other sessions fail with kFPNoMoreLocks. Counting this
            // session's current locks across all forks is cheap because the table is small (<= maxLocks).
            var sessionLocks = 0
            for entries in entriesByFork.values {
                for entry in entries where entry.sessionID == sessionID { sessionLocks += 1 }
            }
            guard sessionLocks < Self.maxLocksPerSession else {
                return .noMoreLocks
            }
            entriesByFork[forkKey, default: []].append(
                LockEntry(sessionID: sessionID, forkRef: forkRef, start: start, length: length)
            )
            totalLocks += 1
            return .noError
        }
    }

    /// Release an exact `[start, start + length)` lock previously acquired by `(sessionID, forkRef)`.
    ///
    /// Per *Inside AppleTalk, 2nd Ed.*, Ch. 13, p. 13-56, partial unlocks are not allowed; returns
    /// `.rangeNotLocked` (`-5020`) unless an exact `(start, length)` entry owned by `(sessionID, forkRef)`
    /// exists.
    func unlock(
        forkKey: ForkKey,
        sessionID: UInt32,
        forkRef: UInt16,
        start: Int64,
        length: Int64
    ) -> AFPResultCode {
        lock.withLock {
            guard var list = entriesByFork[forkKey],
                  let idx = list.firstIndex(where: {
                      $0.sessionID == sessionID && $0.forkRef == forkRef
                          && $0.start == start && $0.length == length
                  }) else {
                return .rangeNotLocked
            }
            list.remove(at: idx)
            totalLocks -= 1
            if list.isEmpty {
                entriesByFork.removeValue(forKey: forkKey)
            } else {
                entriesByFork[forkKey] = list
            }
            return .noError
        }
    }

    /// Release a specific open fork: its access and deny modes and all byte-range locks it
    /// holds (`FPCloseFork`, p. 13-56).
    func release(sessionID: UInt32, forkRef: UInt16) {
        lock.withLock {
            removeOpens { $0.sessionID == sessionID && $0.forkRef == forkRef }
            for key in Array(entriesByFork.keys) {
                guard var list = entriesByFork[key] else { continue }
                let before = list.count
                list.removeAll { $0.sessionID == sessionID && $0.forkRef == forkRef }
                totalLocks -= (before - list.count)
                if list.isEmpty {
                    entriesByFork.removeValue(forKey: key)
                } else {
                    entriesByFork[key] = list
                }
            }
        }
    }

    /// Release all opens and byte-range locks held by a closing/disconnected session.
    func release(sessionID: UInt32) {
        lock.withLock {
            removeOpens { $0.sessionID == sessionID }
            for key in Array(entriesByFork.keys) {
                guard var list = entriesByFork[key] else { continue }
                let before = list.count
                list.removeAll { $0.sessionID == sessionID }
                totalLocks -= (before - list.count)
                if list.isEmpty {
                    entriesByFork.removeValue(forKey: key)
                } else {
                    entriesByFork[key] = list
                }
            }
        }
    }

    /// Release all opens and byte-range locks on a removed/unshared volume across all sessions.
    func release(volumeID: UInt16) {
        lock.withLock {
            opensByFork = opensByFork.filter { $0.key.volumeID != volumeID }
            for key in Array(entriesByFork.keys) where key.volumeID == volumeID {
                if let list = entriesByFork.removeValue(forKey: key) {
                    totalLocks -= list.count
                }
            }
        }
    }

    /// Return `true` if another `(sessionID, forkRef)` holds any byte-range lock on `forkKey`
    /// overlapping `[start, start + length - 1]` (used by `FPSetForkParms` truncation checks,
    /// *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-141 & Netatalk `FPSetForkParms:test62`).
    func hasConflictingLock(
        forkKey: ForkKey,
        sessionID: UInt32,
        forkRef: UInt16,
        start: Int64,
        length: Int64
    ) -> Bool {
        firstConflict(forkKey: forkKey, sessionID: sessionID, forkRef: forkRef, start: start, length: length) != nil
    }

    /// The first byte of `[start, start + length - 1]` locked by another `(sessionID, forkRef)`,
    /// or `nil`. `FPRead` returns the bytes before it with `kFPLockErr` (p. 13-124); `FPWrite`
    /// writes nothing if there is one (p. 13-145).
    func firstConflict(
        forkKey: ForkKey,
        sessionID: UInt32,
        forkRef: UInt16,
        start: Int64,
        length: Int64
    ) -> Int64? {
        guard length > 0 else { return nil }
        return lock.withLock {
            let (rawEnd, overflow) = start.addingReportingOverflow(length - 1)
            let endInclusive = overflow ? Int64.max : rawEnd
            var first: Int64?
            for entry in entriesByFork[forkKey] ?? [] {
                if entry.sessionID == sessionID && entry.forkRef == forkRef { continue }
                if start <= entry.endInclusive && entry.start <= endInclusive {
                    first = min(first ?? Int64.max, max(start, entry.start))
                }
            }
            return first
        }
    }
}

/// Public snapshot of a currently shared volume on ``AFPServerCore``.
public struct AFPServerVolumeSnapshot: Sendable, Equatable {
    /// Server-assigned AFP volume identifier (`VolumeID`, *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-10).
    public var volumeID: UInt16
    /// Current advertised AFP volume name (returned in `FPGetSrvrParms` and `FPGetVolParms`).
    public var name: String
    /// Current live read-only status (enforced as `kFPVolLocked` `-5031` on AFP 2.0+ writes).
    public var isReadOnly: Bool
    /// Current per-volume access rules (guest, volume password, P2P audience, overrides).
    public var access: AFPVolumeAccess
    /// Whether this volume is advertised as a native Apple Time Machine AFP target (`_adisk._tcp.`).
    public var isTimeMachineTarget: Bool
    /// Optional volume size cap in megabytes (1 MiB = 1,048,576 bytes).
    public var quotaMegabytes: UInt64?
    /// Whether this volume is backed by a read-only classic Mac disk image.
    public var isDiskImage: Bool
    /// Whether this volume bridges an upstream AFP-over-TCP (DSI) server.
    public var isRemoteAFP: Bool
    /// Non-secret upstream proxy metadata when ``isRemoteAFP`` is `true`.
    public var remoteAFPConfig: RemoteAFPProxyConfig?
    /// Per-volume legacy free/total space cap for vintage Macintosh clients (`Netatalk #3038`).
    public var legacyVolumeSizeCap: AFPLegacyVolumeSizeCap
    /// Whether Fix-a-Fork automatic HFS Type/Creator restoration is enabled on this volume.
    public var autoRestoreTypeCreator: Bool

    public init(
        volumeID: UInt16,
        name: String,
        isReadOnly: Bool,
        access: AFPVolumeAccess,
        isTimeMachineTarget: Bool = false,
        quotaMegabytes: UInt64? = nil,
        isDiskImage: Bool = false,
        isRemoteAFP: Bool = false,
        remoteAFPConfig: RemoteAFPProxyConfig? = nil,
        legacyVolumeSizeCap: AFPLegacyVolumeSizeCap = .none,
        autoRestoreTypeCreator: Bool = false
    ) {
        self.volumeID = volumeID
        self.name = name
        self.isReadOnly = isDiskImage ? true : isReadOnly
        self.access = access
        self.isTimeMachineTarget = (isDiskImage || isRemoteAFP) ? false : isTimeMachineTarget
        self.quotaMegabytes = (isDiskImage || isRemoteAFP) ? nil : quotaMegabytes
        self.isDiskImage = isDiskImage
        self.isRemoteAFP = isRemoteAFP
        self.remoteAFPConfig = isRemoteAFP ? remoteAFPConfig?.withoutSecrets() : nil
        self.legacyVolumeSizeCap = legacyVolumeSizeCap
        self.autoRestoreTypeCreator = (isDiskImage || isRemoteAFP) ? false : autoRestoreTypeCreator
    }
}

/// Server-wide state shared across ``AFPServerCore`` and every active ``AFPSessionHandler``:
/// the authoritative live volume registry (supporting live add/remove/update without restarting
/// the server), the server/login messages, whether the server is going down (blocking new logins
/// with `-5027`), server-wide byte-range locks (`FPByteRangeLock`), and the live user table
/// (updated when `FPChangePassword` succeeds).
final class AFPServerSharedState: @unchecked Sendable {
    /// Authoritative live volume record combining the backend volume actor with mutable
    /// advertised metadata (`name`, `isReadOnly`, `access`, `isTimeMachineTarget`, `quotaMegabytes`)
    /// so edits apply immediately across existing and future sessions.
    struct LiveVolumeEntry: Sendable {
        let volume: any AFPServerVolume
        var name: String
        var isReadOnly: Bool
        var access: AFPVolumeAccess
        var isTimeMachineTarget: Bool
        var quotaMegabytes: UInt64?
        var legacyVolumeSizeCap: AFPLegacyVolumeSizeCap
        var autoRestoreTypeCreator: Bool

        var volumeID: UInt16 { volume.volumeID }
        var isDiskImage: Bool { volume.isDiskImage }
        var isRemoteAFP: Bool { volume.isRemoteAFP }

        var snapshot: AFPServerVolumeSnapshot {
            AFPServerVolumeSnapshot(
                volumeID: volumeID,
                name: name,
                isReadOnly: isDiskImage ? true : isReadOnly,
                access: access,
                isTimeMachineTarget: (isDiskImage || isRemoteAFP) ? false : isTimeMachineTarget,
                quotaMegabytes: (isDiskImage || isRemoteAFP) ? nil : quotaMegabytes,
                isDiskImage: isDiskImage,
                isRemoteAFP: isRemoteAFP,
                remoteAFPConfig: volume.remoteAFPConfig,
                legacyVolumeSizeCap: legacyVolumeSizeCap,
                autoRestoreTypeCreator: (isDiskImage || isRemoteAFP) ? false : autoRestoreTypeCreator
            )
        }
    }

    /// Tracked ownership metadata for an AFP 3.1+ session token (`FPGetSessionToken` `0x40` /
    /// `FPDisconnectOldSession` `0x41`), enforcing same-user authorization before disconnecting.
    struct SessionTokenRecord: Sendable {
        let sessionID: UInt32
        let username: String
        let isGuest: Bool
    }

    private let lock = PlatformLock()
    private var message = ""
    private var loginGreeting = ""
    private var goingDown = false
    private var updatedUsers: [AFPServerUser]?
    private var liveVolumes: [LiveVolumeEntry] = []
    private var nextVolumeIDCursor: UInt16 = 1
    /// The names that clients before AFP 3.0 have been given for the volumes, by script.
    private var classicNameTables: [MacScriptEncoding: ClassicNameTable] = [:]
    private var desktops: [UInt16: InMemoryDesktopDatabase] = [:]
    /// Per-volume monotonic catalog modification counters incremented on structural/metadata
    /// AFP mutations so `FPCatSearch` / `FPCatSearchExt` detects stale `CatPosition` cursors
    /// across sessions and returns `kFPCatalogChanged` (`-5037`; *AFP Version 2.1* pp. 23, 28).
    private var catalogGenerations: [UInt16: UInt64] = [:]
    /// Counts the changes to what is in files. They change the sizes a search looks at, but not the
    /// listing of a folder.
    private var contentGenerations: [UInt16: UInt64] = [:]
    /// AFP 3.1+ session tokens (`FPGetSessionToken` `0x40` / `FPDisconnectOldSession` `0x41`):
    /// maps opaque 16-byte server token -> owning session + user identity.
    private var sessionTokens: [Data: SessionTokenRecord] = [:]
    /// Cached per-transport `FPGetSrvrInfo` payloads populated by ``AFPServerCore/start()``
    /// so in-session `FPGetSrvrInfo` (`0x0F`) commands return byte-identical replies to `GetStatus`.
    private var serverInfos: [AFPTransportKind: @Sendable (_ isP2P: Bool) -> Data] = [:]
    /// Callback wired by ``AFPServerCore`` so `FPDisconnectOldSession` (`0x41`) can terminate
    /// the prior session immediately after verifying same-user ownership.
    private var disconnectSessionHandler: (@Sendable (UInt32) async -> Void)?
    let byteRangeLocks = AFPByteRangeLockTable()
    let loginThrottle = LoginThrottle()
    let catalogs = AFPCatalogCache()

    init(
        users: [AFPServerUser]? = nil,
        volumes: [any AFPServerVolume] = [],
        volumeAccess: [UInt16: AFPVolumeAccess] = [:]
    ) {
        self.updatedUsers = users
        var maxID: UInt16 = 0
        for volume in volumes {
            let vid = volume.volumeID
            if vid > maxID { maxID = vid }
            let access = volumeAccess[vid] ?? AFPVolumeAccess()
            self.liveVolumes.append(
                LiveVolumeEntry(
                    volume: volume,
                    name: volume.name,
                    isReadOnly: volume.isReadOnly,
                    access: access,
                    isTimeMachineTarget: volume.isTimeMachineTarget,
                    quotaMegabytes: volume.quotaMegabytes,
                    legacyVolumeSizeCap: volume.legacyVolumeSizeCap,
                    autoRestoreTypeCreator: volume.autoRestoreTypeCreator
                )
            )
        }
        self.nextVolumeIDCursor = maxID == UInt16.max ? 1 : (maxID &+ 1)
        if self.nextVolumeIDCursor == 0 { self.nextVolumeIDCursor = 1 }
    }

    // MARK: - Live Volume Registry

    /// Allocate a fresh non-zero AFP `VolumeID` that does not collide with any active volume.
    ///
    /// Monotonically advances past recently removed IDs so a client holding a stale `VolumeID`
    /// from an unshared folder receives `kFPParamErr (-5019)` instead of aliasing a newly added
    /// share (*AFP Version 2.1* p. 30).
    func allocateVolumeID() -> UInt16 {
        lock.withLock {
            let activeIDs = Set(liveVolumes.map(\.volumeID))
            var candidate = nextVolumeIDCursor
            if candidate == 0 { candidate = 1 }
            for _ in 0..<Int(UInt16.max) {
                if candidate != 0 && !activeIDs.contains(candidate) {
                    nextVolumeIDCursor = candidate == UInt16.max ? 1 : candidate + 1
                    return candidate
                }
                candidate = candidate == UInt16.max ? 1 : candidate + 1
            }
            return candidate
        }
    }

    /// Return a point-in-time snapshot of all currently shared volumes in advertisement order.
    func allVolumes() -> [LiveVolumeEntry] {
        lock.withLock { liveVolumes }
    }

    /// Look up an active volume by its AFP `VolumeID`. Returns `nil` if the volume has been removed.
    func volume(id volumeID: UInt16) -> LiveVolumeEntry? {
        lock.withLock { liveVolumes.first { $0.volumeID == volumeID } }
    }

    /// Look up an active volume by name using authentic ASIP 6.2.0 MacRoman `FastRelString`
    /// (`s1[0x2904c]`; *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-121).
    ///
    /// Clients before AFP 3.0 open a volume by the name that FPGetSrvrParms gave them. Pass their
    /// `classicEncoding` to find volumes by ``classicName(of:encoding:)`` too.
    func volume(named name: String, classicEncoding: MacScriptEncoding? = nil) -> LiveVolumeEntry? {
        let volumes = allVolumes()
        if let entry = volumes.first(where: { MacRomanFastRelString.equal($0.name, name) }) {
            return entry
        }
        guard let classicEncoding else { return nil }
        let wanted = classicEncoding.encodeWithReplacement(name)
        let names = classicNames(of: volumes, encoding: classicEncoding)
        return zip(volumes, names).first { classicEncoding.foldBytes([UInt8]($1)) == classicEncoding.foldBytes([UInt8](wanted)) }?.0
    }

    /// The name of a volume as clients before AFP 3.0 see it, in the bytes of their script.
    ///
    /// A volume name has at most 27 characters there (*Inside AppleTalk, 2nd Ed.*, Ch. 13,
    /// "Volume names"), and only characters of the Mac's script. FPGetSrvrParms, FPOpenVol and
    /// FPGetVolParms must agree on it, or a volume that is listed cannot be mounted.
    func classicName(of entry: LiveVolumeEntry, encoding: MacScriptEncoding) -> Data {
        let volumes = allVolumes()
        guard let index = volumes.firstIndex(where: { $0.volumeID == entry.volumeID }) else {
            return encoding.encodeTruncated(entry.name, maxBytes: Self.maxClassicNameBytes)
        }
        return classicNames(of: volumes, encoding: encoding)[index]
    }

    private static let maxClassicNameBytes = 27

    /// A volume in the table of shortened names: its full name, and a count for equal names. A share
    /// that is switched off and on again has a new volume ID, but should keep its shortened name.
    private struct ClassicNameOwner: Hashable {
        let name: String
        let occurrence: Int
    }

    /// The names given out so far in one script.
    private struct ClassicNameTable {
        var names: [ClassicNameOwner: Data] = [:]
        /// Who has a name, by its case-folded bytes.
        var owners: [[UInt8]: ClassicNameOwner] = [:]
    }

    /// One distinct name per volume. Names that fit keep their spelling, whatever the order of the
    /// volumes; a shortened name that is already taken ends in "#2", "#3" and so on.
    ///
    /// The name of a volume that is no longer shared is not given to another one: a Mac may still
    /// show the old list, and would open the wrong volume.
    private func classicNames(of volumes: [LiveVolumeEntry], encoding: MacScriptEncoding) -> [Data] {
        var occurrences: [String: Int] = [:]
        let owners = volumes.map { entry in
            occurrences[entry.name, default: 0] += 1
            return ClassicNameOwner(name: entry.name, occurrence: occurrences[entry.name, default: 1])
        }
        let shortened = volumes.map { encoding.encodeTruncated($0.name, maxBytes: Self.maxClassicNameBytes) }
        let fits = zip(volumes, shortened).map { encoding.encode($0.name) == $1 }
        return lock.withLock {
            var table = classicNameTables[encoding] ?? ClassicNameTable()
            defer { classicNameTables[encoding] = table }
            func key(_ name: Data) -> [UInt8] { encoding.foldBytes([UInt8](name)) }
            for index in volumes.indices where fits[index] {
                table.owners[key(shortened[index])] = owners[index]
            }
            return volumes.indices.map { index in
                if fits[index] { return shortened[index] }
                let owner = owners[index]
                if let name = table.names[owner], table.owners[key(name)] == owner { return name }
                var candidate = shortened[index]
                var number = 2
                while let other = table.owners[key(candidate)], other != owner {
                    let suffix = Data("#\(number)".utf8)
                    candidate = encoding.encodeTruncated(
                        volumes[index].name, maxBytes: Self.maxClassicNameBytes - suffix.count
                    ) + suffix
                    number += 1
                }
                table.names[owner] = candidate
                table.owners[key(candidate)] = owner
                return candidate
            }
        }
    }

    /// Add (or replace by `volumeID`) a live volume in the shared registry.
    @discardableResult
    func addVolume(_ volume: any AFPServerVolume, access: AFPVolumeAccess? = nil) -> UInt16 {
        lock.withLock {
            let vid = volume.volumeID
            let entry = LiveVolumeEntry(
                volume: volume,
                name: volume.name,
                isReadOnly: volume.isReadOnly,
                access: access ?? AFPVolumeAccess(),
                isTimeMachineTarget: volume.isTimeMachineTarget,
                quotaMegabytes: volume.quotaMegabytes,
                legacyVolumeSizeCap: volume.legacyVolumeSizeCap,
                autoRestoreTypeCreator: volume.autoRestoreTypeCreator
            )
            if let idx = liveVolumes.firstIndex(where: { $0.volumeID == vid }) {
                liveVolumes[idx] = entry
            } else {
                liveVolumes.append(entry)
            }
            if vid >= nextVolumeIDCursor {
                nextVolumeIDCursor = vid == UInt16.max ? 1 : vid + 1
            }
            return vid
        }
    }

    /// Remove a volume by `volumeID` from the live registry and purge its in-memory Desktop DB.
    /// Returns the removed entry if found, or `nil` if `volumeID` was not active.
    func removeVolume(volumeID: UInt16) -> LiveVolumeEntry? {
        lock.withLock {
            guard let idx = liveVolumes.firstIndex(where: { $0.volumeID == volumeID }) else {
                return nil
            }
            let removed = liveVolumes.remove(at: idx)
            desktops.removeValue(forKey: volumeID)
            // Counted on, not reset: the next volume with this ID is not the one a kept catalog is from.
            catalogGenerations[volumeID, default: 0] &+= 1
            return removed
        }
    }

    /// Update live volume metadata (`name`, `isReadOnly`, `access`, `isTimeMachineTarget`,
    /// and/or `quotaMegabytes`) for `volumeID` without dropping existing sessions.
    func updateVolume(
        volumeID: UInt16,
        name: String? = nil,
        isReadOnly: Bool? = nil,
        access: AFPVolumeAccess? = nil,
        isTimeMachineTarget: Bool? = nil,
        quotaMegabytes: UInt64?? = nil,
        legacyVolumeSizeCap: AFPLegacyVolumeSizeCap? = nil,
        autoRestoreTypeCreator: Bool? = nil
    ) -> LiveVolumeEntry? {
        let updated: LiveVolumeEntry? = lock.withLock {
            guard let idx = liveVolumes.firstIndex(where: { $0.volumeID == volumeID }) else {
                return nil
            }
            if let name { liveVolumes[idx].name = name }
            if let isReadOnly {
                liveVolumes[idx].isReadOnly = liveVolumes[idx].isDiskImage ? true : isReadOnly
            }
            if let access { liveVolumes[idx].access = access }
            if let isTimeMachineTarget {
                liveVolumes[idx].isTimeMachineTarget = (liveVolumes[idx].isDiskImage || liveVolumes[idx].isRemoteAFP) ? false : isTimeMachineTarget
            }
            if let quotaMegabytes {
                liveVolumes[idx].quotaMegabytes = (liveVolumes[idx].isDiskImage || liveVolumes[idx].isRemoteAFP)
                    ? nil
                    : ((quotaMegabytes ?? 0) > 0 ? quotaMegabytes : nil)
            }
            if let legacyVolumeSizeCap {
                liveVolumes[idx].legacyVolumeSizeCap = legacyVolumeSizeCap
            }
            if let autoRestoreTypeCreator {
                liveVolumes[idx].autoRestoreTypeCreator = (liveVolumes[idx].isDiskImage || liveVolumes[idx].isRemoteAFP) ? false : autoRestoreTypeCreator
            }
            return liveVolumes[idx]
        }
        // Propagate name & read-only updates to volumes supporting live metadata mutation
        // (LocalFilesystemVolume on native, WASIFSAccessVolume in WebAssembly) so toggling
        // read-only true -> false also clears the volume's internal write guard and attributes.
        updated?.volume.updateVolumeMetadata(name: name, isReadOnly: isReadOnly)
        if isTimeMachineTarget != nil || quotaMegabytes != nil {
            updated?.volume.updateTimeMachineMetadata(
                isTimeMachineTarget: isTimeMachineTarget,
                quotaMegabytes: quotaMegabytes
            )
        }
        if legacyVolumeSizeCap != nil || autoRestoreTypeCreator != nil {
            updated?.volume.updateQuirkGuardMetadata(
                legacyVolumeSizeCap: legacyVolumeSizeCap,
                autoRestoreTypeCreator: autoRestoreTypeCreator
            )
        }
        return updated
    }

    /// The server's in-memory Desktop database for a volume (one per volume
    /// for as long as the server runs, shared by every session).
    func fallbackDesktop(for volumeID: UInt16) -> InMemoryDesktopDatabase {
        lock.withLock {
            if let existing = desktops[volumeID] { return existing }
            let database = InMemoryDesktopDatabase()
            desktops[volumeID] = database
            return database
        }
    }

    /// Return the current monotonic catalog generation counter for `volumeID`.
    func catalogGeneration(for volumeID: UInt16) -> UInt64 {
        lock.withLock { catalogGenerations[volumeID] ?? 0 }
    }

    /// Increment the catalog generation counter for `volumeID` after any catalog-mutating AFP operation.
    func noteCatalogMutation(volumeID: UInt16) {
        lock.withLock {
            catalogGenerations[volumeID, default: 0] &+= 1
        }
    }

    /// The generation for `FPCatSearch`: it counts changes to files as well as to folders.
    func searchGeneration(for volumeID: UInt16) -> UInt64 {
        lock.withLock { (catalogGenerations[volumeID] ?? 0) &+ (contentGenerations[volumeID] ?? 0) }
    }

    /// Called after a fork of a file was written to, got another length or was closed.
    func noteContentChange(volumeID: UInt16) {
        lock.withLock { contentGenerations[volumeID, default: 0] &+= 1 }
    }

    /// Record an AFP 3.1+ session token issued by `FPGetSessionToken` (`0x40`).
    func registerSessionToken(_ token: Data, sessionID: UInt32, username: String, isGuest: Bool) {
        lock.withLock {
            // When the table is full, drop only the requesting session's own tokens rather than
            // wiping every session's tokens, so one session re-issuing tokens cannot evict others'.
            if sessionTokens.count >= 4096 {
                sessionTokens = sessionTokens.filter { $0.value.sessionID != sessionID }
            }
            sessionTokens[token] = SessionTokenRecord(sessionID: sessionID, username: username, isGuest: isGuest)
        }
    }

    /// Look up the owning record for an AFP 3.1+ session token without consuming it.
    func sessionTokenRecord(for token: Data) -> SessionTokenRecord? {
        lock.withLock { sessionTokens[token] }
    }

    /// Remove and return the owning record associated with an AFP 3.1+ session token (`FPDisconnectOldSession` `0x41`).
    @discardableResult
    func consumeSessionToken(_ token: Data) -> SessionTokenRecord? {
        lock.withLock { sessionTokens.removeValue(forKey: token) }
    }

    /// Purge any AFP 3.1+ session tokens belonging to a closing session.
    func removeSessionTokens(for sessionID: UInt32) {
        lock.withLock {
            sessionTokens = sessionTokens.filter { $0.value.sessionID != sessionID }
        }
    }

    /// Store what builds the `FPGetSrvrInfo` payload for in-session `0x0F` queries.
    func setServerInfo(on transport: AFPTransportKind, _ build: @escaping @Sendable (_ isP2P: Bool) -> Data) {
        lock.withLock { serverInfos[transport] = build }
    }

    /// The `FPGetSrvrInfo` payload matching a session's transport and P2P origin.
    func serverInfo(on transport: AFPTransportKind, isP2P: Bool) -> Data? {
        lock.withLock { serverInfos[transport] }?(isP2P)
    }

    /// Wire the server callback used by `FPDisconnectOldSession` (`0x41`) to drain and close an old session.
    func setDisconnectSessionHandler(_ handler: (@Sendable (UInt32) async -> Void)?) {
        lock.withLock { disconnectSessionHandler = handler }
    }

    /// Disconnect a prior session by its server session ID (invoked by `FPDisconnectOldSession`).
    func disconnectSession(id sessionID: UInt32) async {
        let handler = lock.withLock { disconnectSessionHandler }
        await handler?(sessionID)
    }

    var serverMessage: String {
        get { lock.withLock { message } }
        set { lock.withLock { message = newValue } }
    }

    var loginMessage: String {
        get { lock.withLock { loginGreeting } }
        set { lock.withLock { loginGreeting = newValue } }
    }

    var isGoingDown: Bool {
        get { lock.withLock { goingDown } }
        set { lock.withLock { goingDown = newValue } }
    }

    /// Return the live user list, falling back to `fallback` (`config.users`) when no
    /// in-memory password changes have occurred yet (preserving direct `AFPSessionHandler`
    /// construction with a default `AFPServerSharedState()`).
    func users(fallback: [AFPServerUser]) -> [AFPServerUser] {
        lock.withLock { updatedUsers ?? fallback }
    }

    /// Update a user's stored password bytes in memory and clear any expired/needs-change flags.
    func updateUserPassword(username: String, newPasswordBytes: [UInt8], fallbackUsers: [AFPServerUser]) {
        lock.withLock {
            var list = updatedUsers ?? fallbackUsers
            guard let index = list.firstIndex(where: { MacRomanFastRelString.equal($0.username, username) }) else {
                return
            }
            let existing = list[index]
            list[index] = AFPServerUser(
                username: existing.username,
                passwordBytes: newPasswordBytes,
                canChangePassword: existing.canChangePassword,
                passwordExpired: false,
                passwordNeedsChange: false
            )
            updatedUsers = list
        }
    }
}

/// AFP attention codes (*AFP Version 2.1* pp. 10–12, "New AFPUserBytes definitions")
/// and authentic AppleShare 4.0.2 / AppleShare IP 6.2.0 shutdown countdown helpers.
///
/// Verified directly from Apple's original binaries:
/// - **AppleShare 4.0.2** (`File Server Extension` `CODE 16 :: FUN_00000a12`): rounds remaining
///   seconds to nearest whole minute via `(seconds + 30) / 60`.
/// - **AppleShare IP 6.2.0** (`ServerControlTimer::TimerProc @ 10137064`, `UpdateTimer @ 10137270`,
///   `SendMessage @ 10137460`, `ShutOffTimer @ 10136cfc`):
///   - Cadence: hourly (`> 60m`) → every 10m (`60..10m`) → `5m` (blocks new logins `-5027`) →
///     `2m` → `1m` → `0m` (drain pause → close).
///   - Cancellation: **always sends `0x8FFF` or `0xAFFF` (bit 12 clear)** even when cancelling a
///     targeted `0x9xxx`/`0xBxxx` user disconnect.
public enum AFPAttention {
    public static let shutDown: UInt16 = 0x8000
    public static let serverCrash: UInt16 = 0x4000
    public static let serverMessage: UInt16 = 0x2000
    public static let disconnect: UInt16 = 0x1000
    public static let serverNotification: UInt16 = 0x3001
    public static let maxMinutes: UInt16 = 4094
    public static let cancel: UInt16 = 0x0FFF
    /// ASIP 6.2.0 (`ServerControlTimer::TimerProc @ 10137064`): at `<= 5` minutes remaining,
    /// the server blocks new logins with `kFPServerGoingDown (-5027)` while existing sessions drain.
    public static let loginBlockThresholdMinutes: UInt16 = 5

    /// Convert a remaining duration to AFP shutdown minutes using AppleShare 4.0.2's
    /// nearest-minute rounding (`(seconds + 30) / 60`, clamped to `0...4094`;
    /// `File Server Extension` `CODE 16 :: FUN_00000a12`).
    public static func shutdownMinutes(for grace: Duration) -> UInt16 {
        let seconds = max(0, grace.components.seconds)
        let rounded = (seconds + 30) / 60
        return UInt16(clamping: min(Int64(maxMinutes), rounded))
    }

    /// Encode a server shutdown attention code (`0x8000` or `0xA000` | `minutes`)
    /// using AppleShare 4.0.2 `(seconds + 30) / 60` rounding (`CODE 16 :: FUN_00000a12`).
    public static func shutdown(in grace: Duration, withMessage: Bool) -> UInt16 {
        shutdown(minutes: shutdownMinutes(for: grace), withMessage: withMessage)
    }

    /// Encode a server shutdown attention code (`0x8xxx` / `0xAxxx`) for an explicit minute count.
    public static func shutdown(minutes: UInt16, withMessage: Bool) -> UInt16 {
        let clamped = min(minutes, maxMinutes)
        return shutDown | (withMessage ? serverMessage : 0) | clamped
    }

    /// Encode a targeted user disconnect attention code (`0x9xxx` / `0xBxxx`;
    /// `ASIP 6.2.0 ServerControlTimer::SendMessage @ 10137460`, types `2`/`3`).
    public static func disconnect(minutes: UInt16, withMessage: Bool) -> UInt16 {
        let clamped = min(minutes, maxMinutes)
        return shutDown | disconnect | (withMessage ? serverMessage : 0) | clamped
    }

    /// Encode a shutdown or disconnect cancellation attention code (`0x8FFF` / `0xAFFF`).
    ///
    /// Verified from `ASIP 6.2.0` (`ShutOffTimer @ 10136cfc`, `SendMessage @ 10137460`):
    /// bit 12 (`0x1000`) is ALWAYS cleared on cancellation, even when cancelling a `0x9xxx`
    /// targeted user disconnect (clients use latched disconnect mode per `DRVR 41 @ 0x103e`).
    public static func cancelShutdown(withMessage: Bool = false) -> UInt16 {
        shutDown | (withMessage ? serverMessage : 0) | cancel
    }

    /// Compute the next announcement milestone in the authentic AppleShare IP 6.2.0 shutdown
    /// countdown cadence (`ServerControlTimer::TimerProc @ 10137064`, `UpdateTimer @ 10137270`):
    /// - `minutes >= 61` → previous multiple of 60 (e.g. `135 → 120 → 60`)
    /// - `11 <= minutes <= 60` → previous multiple of 10 (e.g. `60 → 50 → … → 10`)
    /// - `6 <= minutes <= 10` → `5`
    /// - `3 <= minutes <= 5` → `2`
    /// - `minutes == 2` → `1`
    /// - `minutes == 1` → `0`
    /// - `minutes == 0` → `nil` (final announcement already reached)
    public static func nextShutdownStep(from minutes: UInt16) -> UInt16? {
        guard minutes > 0 else { return nil }
        if minutes >= 61 {
            return ((minutes - 1) / 60) * 60
        }
        if minutes >= 11 {
            return ((minutes - 1) / 10) * 10
        }
        if minutes >= 6 {
            return 5
        }
        if minutes >= 3 {
            return 2
        }
        if minutes == 2 {
            return 1
        }
        return 0
    }

    /// Return the full sequence of minute milestones announced from `startingMinutes` down to `0`
    /// (inclusive) under the authentic ASIP 6.2.0 countdown cadence.
    public static func shutdownCadenceSchedule(startingMinutes: UInt16) -> [UInt16] {
        var current = min(startingMinutes, maxMinutes)
        var schedule = [current]
        while let next = nextShutdownStep(from: current) {
            schedule.append(next)
            current = next
        }
        return schedule
    }
}

/// Main AFP server actor
public actor AFPServerCore {
    private let logger = Logger(label: "com.codebutler.aftertalk.afpserver")

    public let config: AFPServerConfig
    /// The networks to serve, each on a listener of its own.
    private let networks: AppleTalkNetworks?
    private var networkService: AppleTalkNetworkService<NetworkListener>?
    private struct NetworkListener {
        let id: UUID
        let socket: any AppleTalkServerSocket
    }
    /// The listener on the link of `ioFactory`.
    private let aspTransport: ASPServer?
    /// AppleTalk listeners added while the server runs (``addListener(on:)``).
    private var addedListeners: [UUID: ASPServer] = [:]
    private var aspListeners: [ASPServer] { (aspTransport.map { [$0] } ?? []) + addedListeners.values }
    #if !os(WASI)
    private let dsiTransport: DSIServer?
    private var slpAgent: SLPServiceAgent?
    #endif
    #if os(macOS)
    private var bonjourAdvertiser: DSIBonjourAdvertiser?
    #elseif os(Linux)
    private var avahiAdvertiser: LinuxAvahiAdvertiser?
    #endif
    private let serverSignature: Data
    private let advertisedMACAddress: String

    private struct Running {
        let handler: AFPSessionHandler
        let task: Task<Void, Never>
        /// The AppleTalk listener that the session came in on. Nil for DSI.
        let listener: ASPServer?
    }
    private var sessionHandlers: [UInt32: Running] = [:]
    private var nextSessionID: UInt32 = 0
    private var observer: (@Sendable (AFPServerSessionEvent) -> Void)?
    private let shared: AFPServerSharedState

    private var isRunning = false
    private var stopping = false
    private var inGraceCountdown = false
    private var shutdownCancelled = false
    private var stopped = false
    /// False after a `stop(grace:)` that `cancelShutdown(message:)` ended.
    public var isStopped: Bool { stopped }
    /// Whether new logins are refused because the server stops in a few minutes.
    var isGoingDown: Bool { shared.isGoingDown }
    private var graceWaiter: CheckedContinuation<Void, Never>?
    private var graceCut = false
    /// Callers of ``stop(grace:message:)``. They go on when the server has stopped, or when
    /// ``cancelShutdown(message:)`` ends the countdown.
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []
    /// Callers of ``run()``. They go on only when the server has really stopped.
    private var endWaiters: [CheckedContinuation<Void, Never>] = []
    private var readyWaiters: [CheckedContinuation<Void, Never>] = []
    private var transportsStarted = false
    /// ``addListener(on:)`` works.
    private var acceptsListeners = false
    /// The last ``start()`` threw.
    private var startFailed = false
    /// Active per-session targeted disconnect countdowns (session ID → wake continuations + cancelled flag).
    private var disconnectWaiters: [UInt32: [CheckedContinuation<Bool, Never>]] = [:]
    private var disconnectCancelled: Set<UInt32> = []

    /// - Parameters:
    ///   - networks: The AppleTalk networks to serve on, if `config.enableAppleTalk` is set.
    ///   - ioFactory: Without `networks`, the one link that the AppleTalk server runs on. Nil opens
    ///     `config.interface` with the platform's raw Ethernet device (NIO).
    public init(
        config: AFPServerConfig,
        volumes: [any AFPServerVolume],
        networks: AppleTalkNetworks? = nil,
        ioFactory: (@Sendable () throws -> any AppleTalkDatagramIO)? = nil
    ) async throws {
        self.config = config
        self.serverSignature = Self.makeServerSignature(name: config.serverName)
        #if !os(WASI)
        self.advertisedMACAddress = AFPTimeMachineAdvertisement.resolveHostMACAddress(
            preferredInterface: config.interface.isEmpty ? nil : config.interface,
            serverName: config.serverName,
            serverSignature: self.serverSignature
        )
        #else
        self.advertisedMACAddress = AFPTimeMachineAdvertisement.deterministicStableMAC(
            serverName: config.serverName,
            serverSignature: self.serverSignature
        )
        #endif
        self.shared = AFPServerSharedState(
            users: config.users,
            volumes: volumes,
            volumeAccess: config.volumeAccess
        )
        self.shared.loginMessage = config.loginMessage

        self.networks = config.enableAppleTalk ? networks : nil
        if config.enableAppleTalk, networks == nil {
            self.aspTransport = try await ASPServer(
                name: config.serverName,
                interface: config.interface,
                localNode: config.localNode,
                network: config.network,
                timing: config.sessionTiming,
                ioFactory: ioFactory
            )
        } else {
            self.aspTransport = nil
        }

        #if !os(WASI)
        if config.enableTCP {
            self.dsiTransport = DSIServer(
                name: config.serverName,
                host: config.tcpHost,
                port: config.tcpPort,
                timing: config.sessionTiming
            )
        } else {
            self.dsiTransport = nil
        }
        #endif

        logger.info("AFPServer '\(config.serverName)' initialized (AppleTalk=\(config.enableAppleTalk), TCP=\(config.enableTCP))")
    }

    /// The bound TCP/DSI listening port, once `start()` has bound the listener.
    public var boundTCPPort: UInt16? {
        get async {
            #if !os(WASI)
            guard let dsiTransport else { return nil }
            let p = await dsiTransport.boundPort
            return p > 0 ? p : nil
            #else
            return nil
            #endif
        }
    }

    #if !os(WASI)
    /// The active SLP Service Agent (if `enableTCP && enableSLP` succeeded in starting).
    /// Additional services such as LPR (`service:lpr://`) may register on this agent.
    public var activeSLPAgent: SLPServiceAgent? {
        slpAgent
    }

    /// True if the SLP Service Agent is actively bound and responding on UDP.
    public var isSLPActive: Bool {
        get async {
            guard let slpAgent else { return false }
            return await slpAgent.isRunning
        }
    }
    #endif

    /// Wait until all configured transports have bound and begun listening.
    ///
    /// - Returns: `false` when the server is not listening, because it could not start or has stopped. The
    ///   task that called ``start()`` gets the reason.
    @discardableResult
    public func waitUntilListening() async -> Bool {
        if !transportsStarted, !stopped, !startFailed {
            await withCheckedContinuation { readyWaiters.append($0) }
        }
        return transportsStarted && !stopped
    }

    /// Allocate a fresh non-colliding AFP `VolumeID` for a new volume to be added live.
    public func allocateVolumeID() -> UInt16 {
        shared.allocateVolumeID()
    }

    /// Return snapshots of all currently advertised volumes in order.
    public func activeVolumes() -> [AFPServerVolumeSnapshot] {
        shared.allVolumes().map(\.snapshot)
    }

    /// Return the `_adisk._tcp.` TXT records currently computed for this server's writable
    /// Time Machine target volumes (empty when no volume is a writable Time Machine target).
    public func timeMachineTXTRecords() -> [(key: String, value: String)] {
        AFPTimeMachineAdvertisement.txtRecords(
            macAddress: advertisedMACAddress,
            volumes: currentTimeMachineTargets(),
            fallbackServerName: config.serverName,
            fallbackSignature: serverSignature
        )
    }

    private func currentTimeMachineTargets() -> [AFPTimeMachineVolumeTarget] {
        shared.allVolumes()
            .filter { $0.isTimeMachineTarget && !$0.isReadOnly }
            .map { AFPTimeMachineVolumeTarget(volumeName: $0.name, supportsUUIDs: false) }
    }

    private func refreshTimeMachineAdvertisement() {
        #if os(macOS)
        bonjourAdvertiser?.updateTimeMachineVolumes(
            currentTimeMachineTargets(),
            macAddress: advertisedMACAddress
        )
        #elseif os(Linux)
        avahiAdvertiser?.updateTimeMachineVolumes(
            currentTimeMachineTargets(),
            macAddress: advertisedMACAddress
        )
        #endif
    }

    /// Add a volume to the live server registry. Newly added volumes appear immediately in
    /// `FPGetSrvrParms` and become mountable via `FPOpenVol` for both existing and new sessions.
    ///
    /// - Parameters:
    ///   - volume: Backend volume implementation to advertise.
    ///   - access: Optional per-volume access policy; defaults to `config.access(for: volume.volumeID)`.
    /// - Returns: The registered `volumeID`.
    @discardableResult
    public func addVolume(_ volume: any AFPServerVolume, access: AFPVolumeAccess? = nil) async -> UInt16 {
        let effectiveAccess = access ?? config.access(for: volume.volumeID)
        // `start()` does this for the volumes it finds.
        if isRunning, !stopping, let directory = config.volumeStateDirectory {
            // A new object for a volume already served (its settings changed) takes over its store.
            if let old = shared.volume(id: volume.volumeID)?.volume, (old as AnyObject) !== (volume as AnyObject) {
                await old.closeStateStore()
            }
            await volume.openStateStore(in: directory)
        }
        let vid = shared.addVolume(volume, access: effectiveAccess)
        refreshTimeMachineAdvertisement()
        logger.info("Live added AFP volume '\(volume.name)' (id=\(vid), readOnly=\(volume.isReadOnly), timeMachine=\(volume.isTimeMachineTarget))")
        return vid
    }

    /// Remove a volume from the live server registry while the server is running.
    ///
    /// Immediately stops advertising the volume in `FPGetSrvrParms`, rejects new `FPOpenVol`
    /// requests with `kFPParamErr (-5019)` (*Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-121),
    /// releases all byte-range locks on the volume, and cleanly closes/invalidates open forks,
    /// Desktop DB references, and `openVolumes` entries referencing `volumeID` across all active
    /// sessions without affecting other mounted volumes.
    ///
    /// - Parameter volumeID: The `VolumeID` to unshare.
    /// - Returns: `true` if a volume with `volumeID` existed and was removed.
    @discardableResult
    public func removeVolume(volumeID: UInt16) async -> Bool {
        guard let removed = shared.removeVolume(volumeID: volumeID) else {
            return false
        }
        shared.byteRangeLocks.release(volumeID: volumeID)
        refreshTimeMachineAdvertisement()
        let activeHandlers = Array(sessionHandlers.values.map(\.handler))
        await withTaskGroup(of: Void.self) { group in
            for handler in activeHandlers {
                group.addTask {
                    await handler.invalidateVolume(volumeID)
                }
            }
        }
        #if !os(WASI)
        if let proxy = removed.volume as? RemoteAFPProxyVolume {
            await proxy.disconnect()
        }
        #endif
        await removed.volume.closeStateStore()
        logger.info("Live removed AFP volume '\(removed.name)' (id=\(volumeID)) across \(activeHandlers.count) session(s)")
        return true
    }

    /// Update a live volume's advertised name, read-only flag, access rules, Time Machine
    /// target flag, and/or volume quota without dropping active sessions.
    ///
    /// Active sessions immediately observe the updated read-only policy on subsequent write
    /// commands (`kFPVolLocked -5031`, *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-65–13-145),
    /// updated quota caps in `FPGetVolParms`/`FPWrite`, and updated `_adisk._tcp.` TXT records.
    ///
    /// - Returns: `true` if `volumeID` was found and updated.
    @discardableResult
    public func updateVolume(
        volumeID: UInt16,
        name: String? = nil,
        isReadOnly: Bool? = nil,
        access: AFPVolumeAccess? = nil,
        isTimeMachineTarget: Bool? = nil,
        quotaMegabytes: UInt64?? = nil,
        legacyVolumeSizeCap: AFPLegacyVolumeSizeCap? = nil,
        autoRestoreTypeCreator: Bool? = nil
    ) -> Bool {
        guard let updated = shared.updateVolume(
            volumeID: volumeID,
            name: name,
            isReadOnly: isReadOnly,
            access: access,
            isTimeMachineTarget: isTimeMachineTarget,
            quotaMegabytes: quotaMegabytes,
            legacyVolumeSizeCap: legacyVolumeSizeCap,
            autoRestoreTypeCreator: autoRestoreTypeCreator
        ) else {
            return false
        }
        refreshTimeMachineAdvertisement()
        logger.info("Live updated AFP volume id=\(volumeID) -> name='\(updated.name)', readOnly=\(updated.isReadOnly), timeMachine=\(updated.isTimeMachineTarget)")
        return true
    }

    /// Called for every session opened (ASP OpenSess) and closed. Set it
    /// before `start()`.
    public func setSessionObserver(_ observer: (@Sendable (AFPServerSessionEvent) -> Void)?) {
        self.observer = observer
    }

    /// The open sessions, in the order they opened.
    public func sessions() async -> [AFPServerSessionInfo] {
        var result: [AFPServerSessionInfo] = []
        for (_, running) in sessionHandlers.sorted(by: { $0.key < $1.key }) {
            result.append(await running.handler.snapshot())
        }
        return result
    }

    /// The server message clients read with FPGetSrvrMsg (type 1).
    public var serverMessage: String { shared.serverMessage }

    /// The login greeting clients read with FPGetSrvrMsg (type 0).
    public var loginMessage: String { shared.loginMessage }

    /// Update the login greeting returned by `FPGetSrvrMsg(type: .login)`.
    public func setLoginMessage(_ message: String) {
        shared.loginMessage = message
    }

    /// Set the server message and tell every logged-in client one is
    /// available (attention code: Server Message `0x2000`). An empty message clears
    /// it and sends nothing. Returns how many logged-in sessions acknowledged.
    @discardableResult
    public func sendServerMessage(_ message: String) async -> Int {
        shared.serverMessage = message
        guard !message.isEmpty else { return 0 }
        return await sendAttentionToLoggedIn(AFPAttention.serverMessage)
    }

    /// Cancel an in-progress graceful server shutdown countdown, restoring login acceptance
    /// (`isGoingDown = false`) and sending `0x8FFF` (or `0xAFFF` when `message` is non-empty;
    /// bit 12 ALWAYS clear per `ASIP 6.2.0 ShutOffTimer @ 10136cfc`) to every logged-in session.
    ///
    /// Returns the number of sessions that acknowledged the cancellation, or `0` if no grace
    /// countdown is currently active.
    @discardableResult
    public func cancelShutdown(message: String? = nil) async -> Int {
        guard stopping, inGraceCountdown, !stopped else { return 0 }
        shutdownCancelled = true
        inGraceCountdown = false
        stopping = false
        graceCut = false
        shared.isGoingDown = false
        if let message, !message.isEmpty {
            shared.serverMessage = message
        }
        graceWaiter?.resume()
        graceWaiter = nil
        let hasMessage = !(message ?? "").isEmpty
        let code = AFPAttention.cancelShutdown(withMessage: hasMessage)
        logger.info("Server shutdown cancelled; sending attention 0x\(code.hex(4))")
        return await sendAttentionToLoggedIn(code)
    }

    /// Gracefully disconnect a single user session (`id` from `sessions()`), sending authentic
    /// `0x9xxx` / `0xBxxx` targeted user disconnect attentions (`ASIP 6.2.0 @ 10137460`, types 2/3)
    /// along the ASIP 6.2.0 cadence down to `0m` before draining and closing only that session.
    ///
    /// Unlike `stop(grace:)`, this does NOT block new logins server-wide. Can be cancelled while
    /// counting down via `cancelDisconnect(sessionID:message:)`.
    /// Returns `true` if the session was disconnected, `false` if not found or cancelled.
    @discardableResult
    public func disconnectSession(
        id: UInt32,
        grace: Duration = .zero,
        message: String? = nil,
        replyTimeout: Duration = .seconds(10)
    ) async -> Bool {
        guard let running = sessionHandlers[id] else { return false }
        let hasMessage = !(message ?? "").isEmpty
        if let message, !message.isEmpty {
            shared.serverMessage = message
        }
        disconnectCancelled.remove(id)

        if grace > .zero {
            let initialMinutes = AFPAttention.shutdownMinutes(for: grace)
            let deadline = ContinuousClock.now + grace
            if initialMinutes == 0 {
                let code = AFPAttention.disconnect(minutes: 0, withMessage: hasMessage)
                try? await running.handler.session.sendAttention(code)
                let cancelled = await waitForSessionDisconnect(id: id, duration: grace)
                if cancelled { return false }
            } else {
                var currentMinutes = initialMinutes
                while true {
                    let code = AFPAttention.disconnect(minutes: currentMinutes, withMessage: hasMessage)
                    try? await running.handler.session.sendAttention(code)
                    guard let nextMinutes = AFPAttention.nextShutdownStep(from: currentMinutes) else { break }
                    let targetInstant = deadline - .seconds(Int64(nextMinutes) * 60)
                    let sleepDuration = max(.zero, targetInstant - ContinuousClock.now)
                    let cancelled = await waitForSessionDisconnect(id: id, duration: sleepDuration)
                    if cancelled { return false }
                    currentMinutes = nextMinutes
                }
            }
        } else {
            let code = AFPAttention.disconnect(minutes: 0, withMessage: hasMessage)
            try? await running.handler.session.sendAttention(code)
        }

        if disconnectCancelled.remove(id) != nil {
            return false
        }
        guard let stillRunning = sessionHandlers[id] else { return false }
        await stillRunning.handler.drain(replyTimeout: replyTimeout)
        sessionEnded(id, reason: await stillRunning.handler.session.closeReason())
        return true
    }

    /// Cancel an active targeted user disconnect countdown for session `sessionID` and notify
    /// the client with `0x8FFF` / `0xAFFF` (bit 12 ALWAYS clear per `ASIP 6.2.0 ShutOffTimer @ 10136cfc`).
    @discardableResult
    public func cancelDisconnect(sessionID: UInt32, message: String? = nil) async -> Bool {
        guard let running = sessionHandlers[sessionID] else { return false }
        disconnectCancelled.insert(sessionID)
        if let waiters = disconnectWaiters.removeValue(forKey: sessionID) {
            for waiter in waiters {
                waiter.resume(returning: true)
            }
        }
        let hasMessage = !(message ?? "").isEmpty
        if let message, !message.isEmpty {
            shared.serverMessage = message
        }
        let code = AFPAttention.cancelShutdown(withMessage: hasMessage)
        try? await running.handler.session.sendAttention(code)
        return true
    }

    private func waitForSessionDisconnect(id: UInt32, duration: Duration) async -> Bool {
        guard duration > .zero else { return disconnectCancelled.contains(id) }
        if disconnectCancelled.contains(id) { return true }
        let sleeper = Task { [weak self] in
            try? await Task.sleep(for: duration)
            await self?.finishSessionDisconnectWait(id: id)
        }
        let cancelled = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            if disconnectCancelled.contains(id) {
                cont.resume(returning: true)
            } else {
                disconnectWaiters[id, default: []].append(cont)
            }
        }
        sleeper.cancel()
        return cancelled
    }

    private func finishSessionDisconnectWait(id: UInt32) {
        if let waiters = disconnectWaiters.removeValue(forKey: id) {
            let cancelled = disconnectCancelled.contains(id)
            for waiter in waiters {
                waiter.resume(returning: cancelled)
            }
        }
    }

    /// Send an attention code to every currently logged-in session (ignoring pre-login sessions).
    private func sendAttentionToLoggedIn(_ code: UInt16) async -> Int {
        var loggedInASP: [ASPSessionTarget] = []
        var loggedInDSI = Set<UInt8>()
        for running in sessionHandlers.values {
            let snap = await running.handler.snapshot()
            guard snap.isLoggedIn else { continue }
            if let listener = running.listener {
                loggedInASP.append((listener, snap.aspSessionID))
            } else {
                loggedInDSI.insert(snap.aspSessionID)
            }
        }
        return await sendAttentionToSessions(code, asp: loggedInASP, dsiIDs: loggedInDSI)
    }

    /// Session IDs are unique only within one listener.
    private typealias ASPSessionTarget = (listener: ASPServer, sessionID: UInt8)

    private func sendAttentionToAll(_ code: UInt16) async -> Int {
        var targets: [ASPSessionTarget] = []
        var dsiIDs = Set<UInt8>()
        for listener in aspListeners {
            targets += await listener.sessionIDs.map { (listener, $0) }
        }
        #if !os(WASI)
        if let dsiTransport {
            dsiIDs = Set(await dsiTransport.sessionIDs)
        }
        #endif
        return await sendAttentionToSessions(code, asp: targets, dsiIDs: dsiIDs)
    }

    private func sendAttentionToSessions(_ code: UInt16, asp: [ASPSessionTarget], dsiIDs: Set<UInt8>) async -> Int {
        var acknowledged = 0
        if !asp.isEmpty {
            acknowledged += await withTaskGroup(of: Bool.self) { group in
                for (listener, id) in asp { group.addTask { await listener.sendAttention(sessionID: id, code: code) } }
                var count = 0
                for await ok in group where ok { count += 1 }
                return count
            }
        }
        #if !os(WASI)
        if let dsiTransport, !dsiIDs.isEmpty {
            acknowledged += await withTaskGroup(of: Bool.self) { group in
                for id in dsiIDs { group.addTask { await dsiTransport.sendAttention(sessionID: id, code: code) } }
                var count = 0
                for await ok in group where ok { count += 1 }
                return count
            }
        }
        #endif
        return acknowledged
    }

    /// Start the AFP server on all configured transports (AppleTalk/ASP, TCP/DSI, or both).
    ///
    /// Returns when the server has stopped. Throws when a transport cannot start; nothing is left
    /// open then, and ``waitUntilListening()`` returns `false`.
    public func start() async throws {
        guard !isRunning, !stopping else { return }
        isRunning = true
        startFailed = false
        do {
            try await run()
        } catch {
            isRunning = false
            transportsStarted = false
            startFailed = true
            await closeStateStores()
            resumeReadyWaiters()
            throw error
        }
    }

    private func resumeReadyWaiters() {
        for waiter in readyWaiters { waiter.resume() }
        readyWaiters.removeAll()
    }

    private func run() async throws {

        logger.info("AFP Server '\(config.serverName)' starting...")

        // Before anyone can connect: a client must not see an ID that loading would replace.
        if let directory = config.volumeStateDirectory {
            for entry in shared.allVolumes() { await entry.volume.openStateStore(in: directory) }
            if stopping || stopped {
                await closeStateStores()
                isRunning = false
                return
            }
        }

        // Start TCP/DSI listener first so ephemeral port 0 resolves before building FPGetSrvrInfo
        var resolvedTCPPort: UInt16?
        #if !os(WASI)
        if let dsiTransport {
            try await dsiTransport.startListening()
            resolvedTCPPort = await dsiTransport.boundPort
        }
        #endif

        if stopping || stopped {
            #if !os(WASI)
            await dsiTransport?.stopListening()
            #endif
            isRunning = false
            return
        }

        // Built for each request, because it has this computer's addresses, and these can change while the server runs.
        let dsiInfo: @Sendable () -> Data = { [weak self, resolvedTCPPort] in
            self?.buildServerInfo(
                forTCP: true,
                tcpPort: resolvedTCPPort,
                origin: .localLAN,
                transportKind: .tcp
            ) ?? Data()
        }
        shared.setServerInfo(on: .tcp) { _ in dsiInfo() }
        shared.setDisconnectSessionHandler { [weak self] oldSessionID in
            await self?.disconnectSession(id: oldSessionID, grace: .zero, replyTimeout: .seconds(2))
        }

        if let aspTransport {
            await prepare(aspTransport, tcpPort: resolvedTCPPort)
            if stopping || stopped {
                #if !os(WASI)
                await dsiTransport?.stopListening()
                #endif
                isRunning = false
                return
            }
            do {
                try await aspTransport.startListening()
            } catch {
                #if !os(WASI)
                await dsiTransport?.stopListening()
                #endif
                throw error
            }
        }

        if let networks {
            acceptsListeners = true
            let service = AppleTalkNetworkService(on: networks) { [weak self] network in
                guard let self else { throw CancellationError() }
                return try await self.serve(on: network)
            } stop: { [weak self] in
                await self?.removeListener($0.id)
            }
            networkService = service
            do {
                try await service.start()
            } catch where !stopping && !stopped {
                acceptsListeners = false
                networkService = nil
                #if !os(WASI)
                await dsiTransport?.stopListening()
                #endif
                throw error
            } catch {}
        }

        if stopping || stopped {
            await aspTransport?.stopListening()
            #if !os(WASI)
            await dsiTransport?.stopListening()
            #endif
            isRunning = false
            return
        }

        #if !os(WASI)
        if let dsiTransport {
            await dsiTransport.setServerInfo(dsiInfo)
        }
        #endif

        #if os(macOS)
        if config.enableTCP && config.enableBonjour, !stopping, !stopped, let port = resolvedTCPPort, port > 0 {
            let adv = DSIBonjourAdvertiser()
            adv.start(
                name: config.serverName,
                port: port,
                timeMachineVolumes: currentTimeMachineTargets(),
                macAddress: advertisedMACAddress
            )
            self.bonjourAdvertiser = adv
        }
        #elseif os(Linux)
        if config.enableTCP && config.enableBonjour, !stopping, !stopped, let port = resolvedTCPPort, port > 0 {
            let adv = LinuxAvahiAdvertiser()
            adv.start(
                name: config.serverName,
                port: port,
                timeMachineVolumes: currentTimeMachineTargets(),
                macAddress: advertisedMACAddress
            )
            self.avahiAdvertiser = adv
        }
        #endif

        #if !os(WASI)
        // Start SLPv1 (RFC 2165, 224.0.1.22:427) + SLPv2 (RFC 2608, 239.255.255.253:427) Service Agent
        // alongside Bonjour so Mac OS 8.5–9 Network Browser & Mac OS X 10.0–10.1 discover this DSI server.
        // Uses `startGracefully()` so an unprivileged or busy UDP port 427 never aborts TCP/DSI serving.
        if config.enableTCP && config.enableSLP, !stopping, !stopped, let port = resolvedTCPPort, port > 0 {
            // Without fixed addresses, the agent uses those that this computer has when it is asked.
            let agent = SLPServiceAgent(port: config.slpPort, localAddresses: config.advertisedTCPAddresses)
            let name = config.serverName
            // Registers `service:afpovertcp://` plus legacy `afp://` alias for Mac OS 8.5–9 / Netatalk UAs.
            await agent.registerOnEveryAddress { .afpOverTCP(name: name, host: $0, port: port) }
            if stopping || stopped {
                // Shutdown began while awaiting registration; do not start the Service Agent.
            } else if await agent.startGracefully() {
                if stopping || stopped {
                    // Shutdown raced with `startGracefully()`; stop immediately so the socket is not leaked.
                    await agent.stop()
                } else {
                    self.slpAgent = agent
                }
            }
        }
        #endif

        transportsStarted = true
        acceptsListeners = true
        resumeReadyWaiters()

        logger.info("AFP Server '\(config.serverName)' ready - listening for connections")

        // Process incoming sessions concurrently from every active transport
        var streams: [(sessions: AsyncStream<any AFPServerSession>, listener: ASPServer?)] = []
        if let aspTransport {
            streams.append((aspTransport.incomingSessions, aspTransport))
        }
        #if !os(WASI)
        if let dsiTransport {
            streams.append((dsiTransport.incomingSessions, nil))
        }
        #endif

        await withTaskGroup(of: Void.self) { group in
            for stream in streams {
                group.addTask {
                    for await session in stream.sessions {
                        await self.acceptSession(session, on: stream.listener)
                    }
                }
            }
        }

        // Without a stream of its own the server runs on added listeners until it is stopped. Otherwise the
        // listeners end before `stop()` has saved the volumes' state. A program that exits when this method
        // returns must not cut that short.
        if streams.isEmpty || stopping, !stopped {
            await withCheckedContinuation { endWaiters.append($0) }
        }
    }

    /// Gives a listener its status replies and registers the server's name on it.
    private func prepare(_ listener: ASPServer, tcpPort: UInt16?) async {
        // Which login methods are offered can depend on the kind of network.
        let kind = listener.transportKind
        let build: @Sendable (_ isP2P: Bool) -> Data = { [weak self] isP2P in
            self?.buildServerInfo(
                forTCP: false, tcpPort: tcpPort, origin: isP2P ? .p2pTrusted(peerID: "", displayName: "") : .localLAN,
                transportKind: kind
            ) ?? Data()
        }
        shared.setServerInfo(on: kind, build)
        // Advertise "No User Authent" (Guest) in ASPGetStatus/FPGetSrvrInfo to verified
        // P2P peer networks even when LAN allowGuest == false, while continuing to omit
        // Guest for local LAN requesters. Built for each request: this computer's addresses can change.
        let originResolver = config.sessionOriginResolver
        if let originResolver {
            await listener.setPeerChecks(origin: originResolver, arrivedOverLink: config.peerLinkVerifier)
        }
        await listener.setServerInfoProvider { requester in
            build(originResolver?(requester).isVerifiedP2PPeer ?? false)
        }
        await listener.registerNBP(object: config.serverName, type: "AFPServer", zone: "*")
    }

    /// Serves the volumes on one more AppleTalk socket, next to the transports in ``config``, for example
    /// on the links to peers. Clients there find the server by NBP as an `AFPServer` (*Inside AppleTalk,
    /// 2nd Ed.*, Ch. 7 & Ch. 13 p. 13-9).
    ///
    /// The server must be listening. It closes `socket` when it stops, when the listener is removed, or
    /// when this method throws.
    /// - Returns: The ID for ``removeListener(_:)``. The listener also goes when its socket is closed.
    public func addListener(on socket: any AppleTalkServerSocket) async throws -> UUID {
        let address = socket.boundAddress
        let listener: ASPServer
        do {
            listener = try await ASPServer(
                name: config.serverName, interface: "", localNode: address.node, network: address.network,
                timing: config.sessionTiming, ioFactory: { socket }
            )
        } catch {
            await socket.close()
            throw error
        }
        await prepare(listener, tcpPort: await boundListenerPort())
        guard acceptsListeners, !stopping, !stopped else {
            await listener.stopListening()
            throw CancellationError()
        }
        let id = UUID()
        addedListeners[id] = listener
        do {
            try await listener.startListening()
        } catch {
            await removeListener(id)
            throw error
        }
        Task {
            for await session in listener.incomingSessions { await self.acceptSession(session, on: listener) }
            await self.removeListener(id)
        }
        return id
    }

    /// The AppleTalk networks that the server is on.
    public func servedNetworks() async -> [AppleTalkServedNetwork] {
        await networkService?.places.map { AppleTalkServedNetwork($0, address: $0.server?.socket.boundAddress) } ?? []
    }

    /// Serves one of ``networks``, on socket 250 if that is free there.
    private func serve(on network: AppleTalkNetwork) async throws -> NetworkListener {
        let socket: any AppleTalkServerSocket
        do {
            socket = try await network.bindSocket(ASPServer.defaultSocket)
        } catch AppleTalkNodeError.socketInUse {
            socket = try await network.bindSocket(nil)
        }
        return NetworkListener(id: try await addListener(on: socket), socket: socket)
    }

    /// Ends the listener's sessions, each after the reply it still owes (``AFPSessionHandler/drain(replyTimeout:)``,
    /// *Inside AppleTalk, 2nd Ed.*, Ch. 11 p. 11-36), and closes its socket. Other listeners carry on.
    public func removeListener(_ id: UUID) async {
        guard let listener = addedListeners.removeValue(forKey: id) else { return }
        await listener.stopAcceptingSessions()
        await endSessions(replyTimeout: .seconds(1)) { $0.listener === listener }
        await listener.stopListening()
    }

    private func boundListenerPort() async -> UInt16? {
        #if os(WASI)
        nil
        #else
        await boundTCPPort
        #endif
    }

    /// Expose the pre-built DSI `FPGetSrvrInfo` payload for external TCP/DSI transports
    /// (such as the browser virtual TCP/IP listener on `10.0.2.1:548`) and accept sessions from them.
    public func dsiServerInfo(tcpPort: UInt16? = nil) -> Data {
        buildServerInfo(forTCP: true, tcpPort: tcpPort ?? config.tcpPort, origin: .localLAN)
    }

    /// Accept an inbound `AFPServerSession` from an external transport (e.g. a virtual TCP/DSI listener).
    public func acceptExternalSession(_ session: any AFPServerSession) async {
        await acceptSession(session, on: nil)
    }

    /// - Parameter listener: The AppleTalk listener that the session came in on. Nil for DSI.
    private func acceptSession(_ session: any AFPServerSession, on listener: ASPServer?) async {
        nextSessionID = nextSessionID == UInt32.max ? 1 : nextSessionID + 1
        let id = nextSessionID
        let handler = AFPSessionHandler(
            session: session, id: id, config: config, shared: shared
        )
        let opened = await handler.snapshot()
        let task = Task {
            await handler.run()
            await handler.waitForDrain()
            let reason = await session.closeReason()
            self.sessionEnded(id, reason: reason)
        }
        sessionHandlers[id] = Running(handler: handler, task: task, listener: listener)
        observer?(.opened(opened))
    }

    /// Immediately terminate all active AFP sessions belonging to a revoked/blocked P2P peer.
    public func disconnectPeer(peerID: String) async {
        var matching: [Running] = []
        for entry in sessionHandlers.values {
            let snap = await entry.handler.snapshot()
            if snap.peerID == peerID {
                matching.append(entry)
            }
        }
        for entry in matching {
            await entry.handler.drain(replyTimeout: .seconds(1))
        }
    }

    /// Stop the server. With a grace period, runs the authentic AppleShare IP 6.2.0
    /// `ServerControlTimer` countdown cadence (`10137064`): hourly (`> 60m`) → every 10m
    /// (`60..10m`) → `5m` (blocks new logins with `-5027 kFPServerGoingDown`) → `2m` → `1m` →
    /// `0m` (final attention → drain → `CloseSess`). May be cancelled during the grace countdown
    /// via `cancelShutdown(message:)`, which sends `0x8FFF`/`0xAFFF` and returns cleanly without
    /// stopping the server.
    ///
    /// Then every session is ended in the order ASP needs (`AFPSessionHandler.drain`; Inside
    /// AppleTalk 11-36): new commands are answered `ServerGoingDown`; the command in progress
    /// finishes and sends its reply; open forks close in order; only then `CloseSess`.
    /// A second `stop()` call during the grace period cuts the countdown short at once; every
    /// call returns once the server has stopped (or shutdown was cancelled).
    public func stop(grace: Duration = .zero, message: String? = nil, replyTimeout: Duration = .seconds(10)) async {
        if stopped { return }
        if stopping {
            graceCut = true
            graceWaiter?.resume()
            graceWaiter = nil
            await withCheckedContinuation { stopWaiters.append($0) }
            return
        }
        stopping = true
        shutdownCancelled = false
        graceCut = false

        if isRunning {
            let hasMessage = !(message ?? "").isEmpty
            if let message, !message.isEmpty { shared.serverMessage = message }

            if grace > .zero {
                inGraceCountdown = true
                let initialMinutes = AFPAttention.shutdownMinutes(for: grace)
                let deadline = ContinuousClock.now + grace

                if initialMinutes == 0 {
                    // Sub-30s grace (rounds to 0m): block new logins immediately and send 0m warning
                    shared.isGoingDown = true
                    let code = AFPAttention.shutdown(minutes: 0, withMessage: hasMessage)
                    let attentions = Task { await self.sendAttentionToAll(code) }
                    await waitForGraceStep(grace)
                    _ = attentions
                } else {
                    var currentMinutes = initialMinutes
                    while !shutdownCancelled && !graceCut && !stopped {
                        // ASIP 6.2.0 @ 10137064: block new logins once <= 5 minutes remain
                        if currentMinutes <= AFPAttention.loginBlockThresholdMinutes {
                            shared.isGoingDown = true
                        }
                        let code = AFPAttention.shutdown(minutes: currentMinutes, withMessage: hasMessage)
                        let attentions = Task { await self.sendAttentionToAll(code) }

                        guard let nextMinutes = AFPAttention.nextShutdownStep(from: currentMinutes) else {
                            // Final 0m step reached: brief drain pause (ASIP 3 * 15 ticks) before closing
                            _ = attentions
                            if !graceCut && !shutdownCancelled {
                                await waitForGraceStep(.milliseconds(50))
                            }
                            break
                        }

                        let targetInstant = deadline - .seconds(Int64(nextMinutes) * 60)
                        let sleepDuration = max(.zero, targetInstant - ContinuousClock.now)
                        await waitForGraceStep(sleepDuration)
                        _ = attentions
                        currentMinutes = nextMinutes
                    }
                }
                inGraceCountdown = false

                // If cancelShutdown() aborted this countdown, leave the server running cleanly.
                if shutdownCancelled {
                    shutdownCancelled = false
                    for waiter in stopWaiters { waiter.resume() }
                    stopWaiters.removeAll()
                    return
                }
            }
            // Without a grace period no attention is sent: it could only
            // race the replies the sessions still owe (a workstation that
            // took "shutting down now" as the end of the session would drop
            // them). CloseSess follows those replies instead.
        }
        shared.isGoingDown = true

        #if os(macOS)
        bonjourAdvertiser?.stop()
        bonjourAdvertiser = nil
        #elseif os(Linux)
        if let advertiser = avahiAdvertiser {
            avahiAdvertiser = nil
            await advertiser.stop()
        }
        #endif

        #if !os(WASI)
        if let agent = slpAgent {
            slpAgent = nil
            await agent.stop()
        }
        #endif

        for listener in aspListeners { await listener.stopAcceptingSessions() }
        #if !os(WASI)
        await dsiTransport?.stopAcceptingSessions()
        #endif

        await endSessions(replyTimeout: replyTimeout) { _ in true }
        // Sessions that opened while the stop began.
        for listener in aspListeners {
            await listener.closeAllSessions(reason: .serverStopped)
            await listener.stopListening()
        }
        addedListeners.removeAll()
        await networkService?.stop()
        networkService = nil
        #if !os(WASI)
        await dsiTransport?.closeAllSessions(reason: .serverStopped)
        await dsiTransport?.stopListening()
        for entry in shared.allVolumes() {
            if let proxy = entry.volume as? RemoteAFPProxyVolume {
                await proxy.disconnect()
            }
        }
        #endif
        await closeStateStores()

        isRunning = false
        stopped = true
        resumeReadyWaiters()
        for waiter in stopWaiters + endWaiters { waiter.resume() }
        stopWaiters.removeAll()
        endWaiters.removeAll()
        logger.info("AFPServer stopped")
    }

    /// Has every volume save its state, for at most ten seconds each way out: a volume stuck in a
    /// host file system call (a dead network mount) must not keep the server from stopping.
    private func closeStateStores() async {
        guard config.volumeStateDirectory != nil else { return }
        let volumes = shared.allVolumes().map(\.volume)
        let gate = OnceGate()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let limit = Task {
                try? await Task.sleep(for: .seconds(10))
                if gate.claim() { done.resume() }
            }
            Task {
                for volume in volumes { await volume.closeStateStore() }
                limit.cancel()
                if gate.claim() { done.resume() }
            }
        }
    }

    private func waitForGraceStep(_ duration: Duration) async {
        guard duration > .zero, !stopped, !graceCut, !shutdownCancelled else { return }
        let sleeper = Task { [weak self] in
            try? await Task.sleep(for: duration)
            await self?.endGrace()
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if stopped || graceCut || shutdownCancelled {
                continuation.resume()
            } else {
                graceWaiter = continuation
            }
        }
        sleeper.cancel()
    }

    private func endGrace() {
        graceWaiter?.resume()
        graceWaiter = nil
    }

    /// Ends the chosen sessions, each after the reply it still owes (``AFPSessionHandler/drain(replyTimeout:)``,
    /// *Inside AppleTalk, 2nd Ed.*, Ch. 11 p. 11-36). When this returns they are gone from ``sessions()``, even if a
    /// command that the volume never answered is still pending inside one: its own run loop ends later.
    private func endSessions(replyTimeout: Duration, where isChosen: (Running) -> Bool) async {
        let ending = sessionHandlers.filter { isChosen($0.value) }.sorted { $0.key < $1.key }
        await withTaskGroup(of: Void.self) { group in
            for (_, session) in ending {
                group.addTask { await session.handler.drain(replyTimeout: replyTimeout) }
            }
        }
        for (id, session) in ending {
            sessionEnded(id, reason: await session.handler.session.closeReason())
        }
    }

    /// Reported once per session (``endSessions(replyTimeout:where:)`` reports a drained session itself;
    /// its run loop ending later reports nothing).
    private func sessionEnded(_ id: UInt32, reason: AFPServerSessionEndReason) {
        guard sessionHandlers.removeValue(forKey: id) != nil else { return }
        logger.debug("Session \(id) removed (\(reason))")
        observer?(.closed(id: id, reason: reason))
    }

    // MARK: - Server Info Building

    /// The `FPGetSrvrInfo` Flags word:
    /// - Sets `supportsChangePassword` (`0x0002`) iff backed by a mutable `userStore` or `passwordChangeHandler`.
    /// - Sets `supportsServerSignature | supportsTCP` (`0x0030`) iff `config.enableTCP` is enabled;
    ///   when `enableTCP == false` (`includeTCPMeta == false`), explicitly clears both bits so the
    ///   server never advertises `supportsServerSignature` without writing the 16-byte signature
    ///   (verified against `ASIP 6.2.0 SetupGetStatus @ 1006ff9c`).
    nonisolated var advertisedFlags: UInt16 {
        var flags = config.serverFlags
        if config.supportsPasswordChange {
            flags |= AFPServerFlags.supportsChangePassword
        } else {
            flags &= ~AFPServerFlags.supportsChangePassword
        }
        if config.enableTCP {
            flags |= AFPServerFlags.supportsServerSignature | AFPServerFlags.supportsTCP
        } else {
            flags &= ~(AFPServerFlags.supportsServerSignature | AFPServerFlags.supportsTCP)
        }
        return flags
    }

    /// Clean-room 256-byte Classic Mac `ICN#` volume icon (128-byte 32×32 1-bit icon bitmap
    /// followed by 128-byte 32×32 1-bit mask) advertised in `FPGetSrvrInfo` (*Inside AppleTalk,
    /// 2nd Ed.* Ch. 13 p. 13-97).
    ///
    /// **Why this MUST be present and non-zero (`volumeIconOffset >= 0x2a`):**
    /// Verified by decompiling `AppleShare Client 3.7.4` (Mac OS 8.1) and `3.8.8` (Mac OS 8.6/9):
    /// - `PACK -4096` (`0x00000db8`): reads `volumeIconOffset` at offset `6` of `FPGetSrvrInfo`.
    ///   If `0`, stores `NULL` (`0x00000000`) in `(0x24, A4)`.
    /// - `PACK -4096` (`0x000039c0`): loads `A2 = *(A4 + 0x24)` before calling `FSMT 1801`
    ///   selector `0x17` (`0x0388`, `MountVolume`).
    /// - `FSMT 1801` (`3.7.4 @ 0x00000516..0x0000054c`; `3.8.8 @ 0x00000600..0x0000062a` & `0x000006a6`):
    ///   after `FPOpenVol(0x01FF)` succeeds, when negotiated AFP version >= 4 (`"AFP2.2"`),
    ///   Apple's 68k code has a register typo `lea (-0x2a, A2), A1` (intended `A6`, stack frame)
    ///   followed immediately by `move.w #0x1100, (A1)+` to build `FPGetVolParms(0x0600)`.
    ///   When `volumeIconOffset == 0`, `A2 == 0x00000000`, so `A1 == 0xFFFFFFD6`, causing an
    ///   immediate **68040 Bus Error (Error Type 1)** in Chooser!
    /// - Authentic Apple servers (`ASIP 6.2.0` `SetupGetStatus__9AFPServerFP6FPName @ 1006ff9c`)
    ///   always write a 256-byte `ICN#` immediately after the UAM list (`volumeIconOffset >= 0x2a`),
    ///   so `(-0x2a, A2)` lands safely inside the already-parsed `FPGetSrvrInfo` RAM buffer.
    static let defaultVolumeIcon: Data = {
        // Original 32×32 1-bit networked server volume icon (128B bitmap + 128B mask):
        // rounded desktop server enclosure with front bay slot, status LED, and network bus stem.
        let iconRows: [UInt32] = [
            0x0000_0000, 0x0000_0000, 0x0000_0000, 0x0000_0000,
            0x0FFF_FFF0, 0x1000_0008, 0x2000_0004, 0x2000_0004,
            0x2000_0004, 0x2000_0004, 0x2000_0004, 0x2000_0004,
            0x2000_0004, 0x2000_0004, 0x2000_0004, 0x2000_0004,
            0x27FF_FFE4, 0x2400_0024, 0x247F_FE24, 0x2400_0024,
            0x27FF_FFE4, 0x2000_0004, 0x2000_0304, 0x2000_0304,
            0x1FFF_FFF8, 0x0001_8000, 0x0001_8000, 0x0007_E000,
            0xFFFF_FFFF, 0xFFFF_FFFF, 0x0007_E000, 0x0000_0000,
        ]
        let maskRows: [UInt32] = [
            0x0000_0000, 0x0000_0000, 0x0000_0000, 0x0000_0000,
            0x0FFF_FFF0, 0x1FFF_FFF8, 0x3FFF_FFFC, 0x3FFF_FFFC,
            0x3FFF_FFFC, 0x3FFF_FFFC, 0x3FFF_FFFC, 0x3FFF_FFFC,
            0x3FFF_FFFC, 0x3FFF_FFFC, 0x3FFF_FFFC, 0x3FFF_FFFC,
            0x3FFF_FFFC, 0x3FFF_FFFC, 0x3FFF_FFFC, 0x3FFF_FFFC,
            0x3FFF_FFFC, 0x3FFF_FFFC, 0x3FFF_FFFC, 0x3FFF_FFFC,
            0x1FFF_FFF8, 0x0001_8000, 0x0001_8000, 0x0007_E000,
            0xFFFF_FFFF, 0xFFFF_FFFF, 0x0007_E000, 0x0000_0000,
        ]
        var bytes = Data(capacity: 256)
        for row in iconRows { bytes.append(contentsOf: row.bigEndianBytes) }
        for row in maskRows { bytes.append(contentsOf: row.bigEndianBytes) }
        return bytes
    }()

    /// Minimum safe `volumeIconOffset` in `FPGetSrvrInfo` (`0x2a` = 42 bytes) so AppleShare
    /// 3.7.4/3.8.8 `FSMT 1801`'s `lea (-0x2a, A2), A1` register typo always stays inside the
    /// client's writable `FPGetSrvrInfo` buffer rather than underflowing before offset 0.
    static let minimumSafeVolumeIconOffset: Int = 0x2A

    /// Build the `FPGetSrvrInfo` payload for `ASPGetStatus` / `DSIGetStatus`.
    ///
    /// Wire layout matches *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-95–13-97, *AFP Version 2.1*
    /// p. 7, *AFP 2.2*, *Apple Filing Protocol Reference* (AFP 3.0–3.2 `FPGetSrvrInfo`), and
    /// `ASIP 6.2.0` (`SetupGetStatus__9AFPServerFP6FPName @ 1006ff9c`):
    /// - Fixed 10-byte header (`machineTypeOffset`, `versionsOffset`, `uamOffset`,
    ///   `volumeIconOffset`, `flags`) + Pascal `serverName` + even pad + positional optional
    ///   offset slots:
    ///   - AFP 2.2 TCP (`forTCP == false` with `enableTCP`, or AFP 2.x-only TCP): 2 slots
    ///     (`signatureOffset`, `networkAddressesOffset`).
    ///   - AFP 3.0+ TCP (`forTCP == true` with AFP 3.x versions): 4 slots (`signatureOffset`,
    ///     `networkAddressesOffset`, `directoryNamesOffset = 0`, `utf8ServerNameOffset`) and
    ///     `AFPServerFlags.supportsUTF8ServerName` (`0x0200`) set in `flags`.
    /// - **Per-transport version gating (Apple AFP 3.x spec):**
    ///   - Over **DSI/TCP** (`forTCP == true`): advertises `"AFP3.2"`, `"AFP3.1"`, `"AFPX03"`
    ///     alongside `"AFP2.2"`, `"AFPVersion 2.1"`, `"AFPVersion 2.0"`, `"AFPVersion 1.1"`
    ///     when using default `config.supportedVersions` (or preserves caller's custom list verbatim).
    ///   - Over **ASP/AppleTalk** (`forTCP == false`): strictly filters out AFP 3.x strings so
    ///     Classic AppleTalk Macs never see `AFPX03`/`AFP3.1`/`AFP3.2`, while still including
    ///     `"AFP2.2"` when `config.enableTCP` is enabled for AppleTalk-to-TCP auto-upgrade.
    /// - Variable sections in authentic ASIP 6.2.0 order:
    ///   `machineType` → `afpVersions` → `uams` → `volumeIcon` (256B `ICN#`, always non-zero
    ///   and `>= 0x2a`) → `serverSignature` (16B, TCP) → `networkAddresses` (tags `0x01`/`0x02`, TCP)
    ///   → `utf8ServerName` (`UInt16 BE len + UTF-8`, AFP 3.x TCP only).
    /// - Parameter origin: Session origin used to select advertised UAMs via
    ///   ``AFPServerConfig/advertisedUAMs(for:)`` (verified P2P peers always see `"No User Authent"`
    ///   even when local LAN `allowGuest == false`). They never see the TCP address, and are told the
    ///   same as by a server without TCP.
    nonisolated func buildServerInfo(
        forTCP: Bool,
        tcpPort: UInt16?,
        origin: AFPSessionOrigin = .localLAN,
        transportKind: AFPTransportKind? = nil
    ) -> Data {
        var data = Data()

        let headerSize = 10
        // The TCP address belongs to this computer's own network. A peer cannot reach it, or reaches
        // another computer that has the same private address on the peer's network.
        let includeTCPMeta = config.enableTCP && !origin.isVerifiedP2PPeer
        let effectiveTransport = transportKind ?? (forTCP ? .tcp : .etherTalk)

        // Server name (Pascal string in configured Mac script encoding, max 31 bytes)
        let serverNameBytes = config.macEncoding.encodeTruncated(config.serverName, maxBytes: 31)
        let serverNamePascal = Data([UInt8(serverNameBytes.count)]) + serverNameBytes

        // Machine type (Pascal string)
        let machineTypeBytes = config.macEncoding.encodeTruncated(config.machineType, maxBytes: 31)
        let machineTypePascal = Data([UInt8(machineTypeBytes.count)]) + machineTypeBytes

        // AFP versions: per-transport gating.
        // - DSI/TCP (forTCP == true): when default supportedVersions are in effect, prepend
        //   AFP3.2 / AFP3.1 / AFPX03 / AFP2.2; if caller passed a custom version list (e.g.
        //   AFP 3.x-only or AFP 2.2-only for NetBoot/tests), respect it verbatim.
        // - ASP/AppleTalk (forTCP == false): strictly strip any AFP 3.x strings (Apple AFP spec
        //   forbids AFP 3.x over ASP), and include "AFP2.2" when TCP is enabled.
        var versions: [String]
        if forTCP {
            if config.supportedVersions == AFPServerConfig.Defaults.supportedVersions {
                versions = ["AFP3.2", "AFP3.1", "AFPX03", "AFP2.2"] + config.supportedVersions
            } else {
                versions = config.supportedVersions
            }
        } else {
            versions = config.supportedVersions.filter {
                !(AFPServerProtocolVersion(wireString: $0)?.isAFP3 ?? false)
            }
            if versions.isEmpty {
                versions = AFPServerConfig.Defaults.supportedVersions
            }
            if includeTCPMeta && !versions.contains("AFP2.2") {
                versions.insert("AFP2.2", at: 0)
            }
        }

        var versionsData = Data([UInt8(versions.count)])
        for ver in versions {
            let verBytes = MacRomanCodec.encode(ver) ?? Data()
            versionsData.append(UInt8(min(verBytes.count, 31)))
            versionsData.append(verBytes.prefix(31))
        }

        // Per-transport & per-origin UAM list (Netatalk #3280; verified P2P peers always see
        // "No User Authent" even when local LAN allowGuest == false).
        let uams = config.advertisedUAMs(for: origin, transport: effectiveTransport)
        var uamData = Data([UInt8(uams.count)])
        for uam in uams {
            let uamBytes = MacRomanCodec.encode(uam) ?? Data()
            uamData.append(UInt8(min(uamBytes.count, 31)))
            uamData.append(uamBytes.prefix(31))
        }

        // AFP 3.0+ UTF-8 server name is advertised exclusively on DSI/TCP when AFP 3.x versions are listed.
        let includeUTF8ServerName = includeTCPMeta && forTCP
            && versions.contains(where: { AFPServerProtocolVersion(wireString: $0)?.isAFP3 == true })
        let nameEnd = headerSize + serverNamePascal.count
        let padBytes = (includeTCPMeta && nameEnd % 2 != 0) ? 1 : 0
        // Positional optional offset slots after serverName + evenPad (AFP 2.2 = 2 slots, AFP 3.0+ UTF8ServerName = 4 slots):
        //   slot 0: signatureOffset
        //   slot 1: networkAddressesOffset
        //   slot 2: directoryNamesOffset (0 when supportsOpenDirectory is unset)
        //   slot 3: utf8ServerNameOffset
        let optionalOffsetsSize: Int = includeUTF8ServerName ? 8 : (includeTCPMeta ? 4 : 0)

        var wireFlags = advertisedFlags
        if !includeTCPMeta {
            wireFlags &= ~(AFPServerFlags.supportsServerSignature | AFPServerFlags.supportsTCP)
        }
        if includeUTF8ServerName {
            wireFlags |= AFPServerFlags.supportsUTF8ServerName
        } else {
            wireFlags &= ~AFPServerFlags.supportsUTF8ServerName
        }

        let machineTypeOffset = UInt16(nameEnd + padBytes + optionalOffsetsSize)
        let versionsOffset = machineTypeOffset + UInt16(machineTypePascal.count)
        let uamOffset = versionsOffset + UInt16(versionsData.count)
        // Always include the 256-byte ICN# volume icon immediately after the UAM list
        // (matching ASIP 6.2.0 SetupGetStatus @ 1006ff9c) and guarantee offset >= 0x2a so
        // AppleShare 3.7.4/3.8.8 FSMT 1801's `lea (-0x2a, A2), A1` bug never underflows or
        // dereferences NULL (0xFFFFFFD6).
        let uamEnd = Int(uamOffset) + uamData.count
        let iconPadBytes = max(0, Self.minimumSafeVolumeIconOffset - uamEnd)
        let volumeIconOffset = UInt16(uamEnd + iconPadBytes)

        let signatureOffset: UInt16 = includeTCPMeta ? (volumeIconOffset + UInt16(Self.defaultVolumeIcon.count)) : 0
        let networkAddressesOffset: UInt16 = includeTCPMeta ? (signatureOffset + 16) : 0

        // Build network addresses block when TCP is enabled
        var netAddrBlock = Data()
        if includeTCPMeta {
            let port = tcpPort ?? config.tcpPort
            var ipStrings = config.advertisedTCPAddresses
            #if !os(WASI)
            if ipStrings.isEmpty {
                ipStrings = DSINetworkAddressHelper.localIPv4Addresses()
            }
            let octetsList = ipStrings.compactMap { DSINetworkAddressHelper.parseIPv4Octets($0) }
            #else
            let octetsList: [[UInt8]] = ipStrings.compactMap { ip in
                let trimmed = ip.trimmingPrefix(while: \.isWhitespace)
                let clean = trimmed.reversed().trimmingPrefix(while: \.isWhitespace).reversed()
                let parts = String(clean).split(separator: ".", omittingEmptySubsequences: false)
                guard parts.count == 4 else { return nil }
                let bytes = parts.compactMap { UInt8($0) }
                return bytes.count == 4 ? bytes : nil
            }
            #endif

            // AppleShare 3.7.4 ASP single-packet GetStatus framing guard (*Inside AppleTalk* Ch. 9 p. 9-4,
            // Ch. 11 p. 11-28, `docs/reverse-engineering/06-afp-appleshare.md` §5.5):
            // Keep ASP FPGetSrvrInfo <= kATPMaxPayloadSize (578 bytes) so single-packet ATP GetStatus
            // replies never fragment or truncate on AppleShare 3.7.4 while preserving the 256B ICN#.
            let entryBytes = port == 548 ? 6 : 8
            let maxEntries: Int
            if !forTCP {
                let remaining = max(1, kATPMaxPayloadSize - Int(networkAddressesOffset))
                maxEntries = min(8, max(0, (remaining - 1) / entryBytes))
            } else {
                maxEntries = 8
            }

            let capped = Array(octetsList.prefix(maxEntries))
            netAddrBlock.append(UInt8(capped.count))
            for octets in capped {
                if port == 548 {
                    // AFP 2.2 Tag 0x01: 4-byte IPv4 address (default port 548)
                    netAddrBlock.append(0x06) // length = 2 + 4
                    netAddrBlock.append(0x01) // tag = IPv4
                    netAddrBlock.append(contentsOf: octets)
                } else {
                    // AFP 2.2 Tag 0x02: 4-byte IPv4 address + 2-byte port
                    netAddrBlock.append(0x08) // length = 2 + 6
                    netAddrBlock.append(0x02) // tag = IPv4 + port
                    netAddrBlock.append(contentsOf: octets)
                    netAddrBlock.append(contentsOf: port.bigEndianBytes)
                }
            }
        }

        // AFP 3.0+ UTF-8 server name block: UInt16 BE byte length + UTF-8 bytes (no encoding hint).
        var utf8ServerNameBlock = Data()
        let utf8ServerNameOffset: UInt16
        if includeUTF8ServerName {
            let utf8Bytes = Array(config.serverName.utf8.prefix(Int(UInt16.max)))
            utf8ServerNameBlock.append(contentsOf: UInt16(utf8Bytes.count).bigEndianBytes)
            utf8ServerNameBlock.append(contentsOf: utf8Bytes)
            utf8ServerNameOffset = networkAddressesOffset + UInt16(netAddrBlock.count)
        } else {
            utf8ServerNameOffset = 0
        }

        // Fixed header (10 bytes)
        data.append(contentsOf: machineTypeOffset.bigEndianBytes)
        data.append(contentsOf: versionsOffset.bigEndianBytes)
        data.append(contentsOf: uamOffset.bigEndianBytes)
        data.append(contentsOf: volumeIconOffset.bigEndianBytes)
        data.append(contentsOf: wireFlags.bigEndianBytes)

        // Server name
        data.append(serverNamePascal)
        if padBytes > 0 {
            data.append(0x00)
        }

        // Optional offsets (AFP 2.2 / AFP 3.0+)
        if includeTCPMeta {
            data.append(contentsOf: signatureOffset.bigEndianBytes)
            data.append(contentsOf: networkAddressesOffset.bigEndianBytes)
            if includeUTF8ServerName {
                data.append(contentsOf: UInt16(0).bigEndianBytes) // directoryNamesOffset (unused)
                data.append(contentsOf: utf8ServerNameOffset.bigEndianBytes)
            }
        }

        // Variable sections (exact ASIP 6.2.0 order: machineType -> versions -> uams -> icon -> sig -> netAddrs -> utf8Name)
        data.append(machineTypePascal)
        data.append(versionsData)
        data.append(uamData)
        if iconPadBytes > 0 {
            data.append(Data(count: iconPadBytes))
        }
        data.append(Self.defaultVolumeIcon)

        if includeTCPMeta {
            data.append(serverSignature)
            data.append(netAddrBlock)
            if includeUTF8ServerName {
                data.append(utf8ServerNameBlock)
            }
        }

        return data
    }

    private static func makeServerSignature(name: String) -> Data {
        // Deterministic 16-byte signature derived from server name
        var sig = [UInt8](repeating: 0, count: 16)
        let prefix = Array("AFT2".utf8)
        for i in 0..<prefix.count { sig[i] = prefix[i] }
        let nameBytes = Array(name.utf8)
        for (idx, b) in nameBytes.enumerated() {
            sig[4 + (idx % 12)] ^= b &+ UInt8(truncatingIfNeeded: idx &* 31)
        }
        return Data(sig)
    }
}

// MARK: - Byte Order Helpers

extension UInt16 {
    var bigEndianBytes: [UInt8] {
        [UInt8((self >> 8) & 0xFF), UInt8(self & 0xFF)]
    }
}

extension UInt32 {
    var bigEndianBytes: [UInt8] {
        [
            UInt8((self >> 24) & 0xFF),
            UInt8((self >> 16) & 0xFF),
            UInt8((self >> 8) & 0xFF),
            UInt8(self & 0xFF)
        ]
    }
}

extension Int32 {
    var bigEndianBytes: [UInt8] {
        UInt32(bitPattern: self).bigEndianBytes
    }
}

extension Int64 {
    var bigEndianBytes: [UInt8] {
        UInt64(bitPattern: self).bigEndianBytes
    }
}

extension UInt64 {
    var bigEndianBytes: [UInt8] {
        [
            UInt8((self >> 56) & 0xFF),
            UInt8((self >> 48) & 0xFF),
            UInt8((self >> 40) & 0xFF),
            UInt8((self >> 32) & 0xFF),
            UInt8((self >> 24) & 0xFF),
            UInt8((self >> 16) & 0xFF),
            UInt8((self >> 8) & 0xFF),
            UInt8(self & 0xFF)
        ]
    }
}
