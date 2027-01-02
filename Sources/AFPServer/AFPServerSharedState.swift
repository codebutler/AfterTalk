// AFPServerSharedState.swift
// AFPServer
//
// State that the server and all its sessions share: volumes, users, messages and tokens.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AFPProtocol
import Utilities

/// Server-wide state shared across ``AFPServerCore`` and every active ``AFPSessionHandler``:
/// the authoritative live volume registry (supporting live add/remove/update without restarting
/// the server), the server/login messages, whether the server is going down (blocking new logins
/// with `-5027`), server-wide byte-range locks (`FPByteRangeLock`), and the live user table
/// (updated when `FPChangePassword` succeeds).
final class AFPServerSharedState: Sendable {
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

    private struct State {
        var message = ""
        var loginGreeting = ""
        var goingDown = false
        var updatedUsers: [AFPServerUser]?
        var liveVolumes: [LiveVolumeEntry] = []
        var nextVolumeIDCursor: UInt16 = 1
        /// The names that clients before AFP 3.0 have been given for the volumes, by script.
        var classicNameTables: [MacScriptEncoding: ClassicNameTable] = [:]
        var desktops: [UInt16: InMemoryDesktopDatabase] = [:]
        /// Per-volume monotonic catalog modification counters incremented on structural/metadata
        /// AFP mutations so `FPCatSearch` / `FPCatSearchExt` detects stale `CatPosition` cursors
        /// across sessions and returns `kFPCatalogChanged` (`-5037`; *AFP Version 2.1* pp. 23, 28).
        var catalogGenerations: [UInt16: UInt64] = [:]
        /// Counts the changes to what is in files. They change the sizes a search looks at, but not the
        /// listing of a folder.
        var contentGenerations: [UInt16: UInt64] = [:]
        /// AFP 3.1+ session tokens (`FPGetSessionToken` `0x40` / `FPDisconnectOldSession` `0x41`):
        /// maps opaque 16-byte server token -> owning session + user identity.
        var sessionTokens: [Data: SessionTokenRecord] = [:]
        /// Cached per-transport `FPGetSrvrInfo` payloads populated by ``AFPServerCore/start()``
        /// so in-session `FPGetSrvrInfo` (`0x0F`) commands return byte-identical replies to `GetStatus`.
        var serverInfos: [AFPTransportKind: @Sendable (_ isP2P: Bool) -> Data] = [:]
        /// Callback wired by ``AFPServerCore`` so `FPDisconnectOldSession` (`0x41`) can terminate
        /// the prior session immediately after verifying same-user ownership.
        var disconnectSessionHandler: (@Sendable (UInt32) async -> Void)?
    }

    private let state: Locked<State>
    let byteRangeLocks = AFPByteRangeLockTable()
    let loginThrottle = LoginThrottle()
    let catalogs = AFPCatalogCache()

    init(
        users: [AFPServerUser]? = nil,
        volumes: [any AFPServerVolume] = [],
        volumeAccess: [UInt16: AFPVolumeAccess] = [:]
    ) {
        var state = State()
        state.updatedUsers = users
        var maxID: UInt16 = 0
        for volume in volumes {
            let vid = volume.volumeID
            if vid > maxID { maxID = vid }
            let access = volumeAccess[vid] ?? AFPVolumeAccess()
            state.liveVolumes.append(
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
        state.nextVolumeIDCursor = maxID == UInt16.max ? 1 : (maxID &+ 1)
        if state.nextVolumeIDCursor == 0 { state.nextVolumeIDCursor = 1 }
        self.state = Locked(state)
    }

    // MARK: - Live Volume Registry

    /// Allocate a fresh non-zero AFP `VolumeID` that does not collide with any active volume.
    ///
    /// Monotonically advances past recently removed IDs so a client holding a stale `VolumeID`
    /// from an unshared folder receives `kFPParamErr (-5019)` instead of aliasing a newly added
    /// share (*AFP Version 2.1* p. 30).
    func allocateVolumeID() -> UInt16 {
        state.withLock { state in
            let activeIDs = Set(state.liveVolumes.map(\.volumeID))
            var candidate = state.nextVolumeIDCursor
            if candidate == 0 { candidate = 1 }
            for _ in 0..<Int(UInt16.max) {
                if candidate != 0 && !activeIDs.contains(candidate) {
                    state.nextVolumeIDCursor = candidate == UInt16.max ? 1 : candidate + 1
                    return candidate
                }
                candidate = candidate == UInt16.max ? 1 : candidate + 1
            }
            return candidate
        }
    }

    /// Return a point-in-time snapshot of all currently shared volumes in advertisement order.
    func allVolumes() -> [LiveVolumeEntry] {
        state.withLock { $0.liveVolumes }
    }

    /// Look up an active volume by its AFP `VolumeID`. Returns `nil` if the volume has been removed.
    func volume(id volumeID: UInt16) -> LiveVolumeEntry? {
        state.withLock { state in state.liveVolumes.first { $0.volumeID == volumeID } }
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
        return state.withLock { state in
            var table = state.classicNameTables[encoding] ?? ClassicNameTable()
            defer { state.classicNameTables[encoding] = table }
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
        state.withLock { state in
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
            if let idx = state.liveVolumes.firstIndex(where: { $0.volumeID == vid }) {
                state.liveVolumes[idx] = entry
            } else {
                state.liveVolumes.append(entry)
            }
            if vid >= state.nextVolumeIDCursor {
                state.nextVolumeIDCursor = vid == UInt16.max ? 1 : vid + 1
            }
            return vid
        }
    }

    /// Remove a volume by `volumeID` from the live registry and purge its in-memory Desktop DB.
    /// Returns the removed entry if found, or `nil` if `volumeID` was not active.
    func removeVolume(volumeID: UInt16) -> LiveVolumeEntry? {
        state.withLock { state in
            guard let idx = state.liveVolumes.firstIndex(where: { $0.volumeID == volumeID }) else {
                return nil
            }
            let removed = state.liveVolumes.remove(at: idx)
            state.desktops.removeValue(forKey: volumeID)
            // Counted on, not reset: the next volume with this ID is not the one a kept catalog is from.
            state.catalogGenerations[volumeID, default: 0] &+= 1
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
        let updated: LiveVolumeEntry? = state.withLock { state in
            guard let idx = state.liveVolumes.firstIndex(where: { $0.volumeID == volumeID }) else {
                return nil
            }
            if let name { state.liveVolumes[idx].name = name }
            if let isReadOnly {
                state.liveVolumes[idx].isReadOnly = state.liveVolumes[idx].isDiskImage ? true : isReadOnly
            }
            if let access { state.liveVolumes[idx].access = access }
            if let isTimeMachineTarget {
                state.liveVolumes[idx].isTimeMachineTarget = (state.liveVolumes[idx].isDiskImage || state.liveVolumes[idx].isRemoteAFP) ? false : isTimeMachineTarget
            }
            if let quotaMegabytes {
                state.liveVolumes[idx].quotaMegabytes = (state.liveVolumes[idx].isDiskImage || state.liveVolumes[idx].isRemoteAFP)
                    ? nil
                    : ((quotaMegabytes ?? 0) > 0 ? quotaMegabytes : nil)
            }
            if let legacyVolumeSizeCap {
                state.liveVolumes[idx].legacyVolumeSizeCap = legacyVolumeSizeCap
            }
            if let autoRestoreTypeCreator {
                state.liveVolumes[idx].autoRestoreTypeCreator = (state.liveVolumes[idx].isDiskImage || state.liveVolumes[idx].isRemoteAFP) ? false : autoRestoreTypeCreator
            }
            return state.liveVolumes[idx]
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
        state.withLock { state in
            if let existing = state.desktops[volumeID] { return existing }
            let database = InMemoryDesktopDatabase()
            state.desktops[volumeID] = database
            return database
        }
    }

    /// Return the current monotonic catalog generation counter for `volumeID`.
    func catalogGeneration(for volumeID: UInt16) -> UInt64 {
        state.withLock { $0.catalogGenerations[volumeID] ?? 0 }
    }

    /// Increment the catalog generation counter for `volumeID` after any catalog-mutating AFP operation.
    func noteCatalogMutation(volumeID: UInt16) {
        state.withLock { state in
            state.catalogGenerations[volumeID, default: 0] &+= 1
        }
    }

    /// The generation for `FPCatSearch`: it counts changes to files as well as to folders.
    func searchGeneration(for volumeID: UInt16) -> UInt64 {
        state.withLock { ($0.catalogGenerations[volumeID] ?? 0) &+ ($0.contentGenerations[volumeID] ?? 0) }
    }

    /// Called after a fork of a file was written to, got another length or was closed.
    func noteContentChange(volumeID: UInt16) {
        state.withLock { $0.contentGenerations[volumeID, default: 0] &+= 1 }
    }

    /// Record an AFP 3.1+ session token issued by `FPGetSessionToken` (`0x40`).
    func registerSessionToken(_ token: Data, sessionID: UInt32, username: String, isGuest: Bool) {
        state.withLock { state in
            // When the table is full, drop only the requesting session's own tokens rather than
            // wiping every session's tokens, so one session re-issuing tokens cannot evict others'.
            if state.sessionTokens.count >= 4096 {
                state.sessionTokens = state.sessionTokens.filter { $0.value.sessionID != sessionID }
            }
            state.sessionTokens[token] = SessionTokenRecord(sessionID: sessionID, username: username, isGuest: isGuest)
        }
    }

    /// Look up the owning record for an AFP 3.1+ session token without consuming it.
    func sessionTokenRecord(for token: Data) -> SessionTokenRecord? {
        state.withLock { $0.sessionTokens[token] }
    }

    /// Remove and return the owning record associated with an AFP 3.1+ session token (`FPDisconnectOldSession` `0x41`).
    @discardableResult
    func consumeSessionToken(_ token: Data) -> SessionTokenRecord? {
        state.withLock { $0.sessionTokens.removeValue(forKey: token) }
    }

    /// Purge any AFP 3.1+ session tokens belonging to a closing session.
    func removeSessionTokens(for sessionID: UInt32) {
        state.withLock { state in
            state.sessionTokens = state.sessionTokens.filter { $0.value.sessionID != sessionID }
        }
    }

    /// Store what builds the `FPGetSrvrInfo` payload for in-session `0x0F` queries.
    func setServerInfo(on transport: AFPTransportKind, _ build: @escaping @Sendable (_ isP2P: Bool) -> Data) {
        state.withLock { $0.serverInfos[transport] = build }
    }

    /// The `FPGetSrvrInfo` payload matching a session's transport and P2P origin.
    func serverInfo(on transport: AFPTransportKind, isP2P: Bool) -> Data? {
        state.withLock { $0.serverInfos[transport] }?(isP2P)
    }

    /// Wire the server callback used by `FPDisconnectOldSession` (`0x41`) to drain and close an old session.
    func setDisconnectSessionHandler(_ handler: (@Sendable (UInt32) async -> Void)?) {
        state.withLock { $0.disconnectSessionHandler = handler }
    }

    /// Disconnect a prior session by its server session ID (invoked by `FPDisconnectOldSession`).
    func disconnectSession(id sessionID: UInt32) async {
        let handler = state.withLock { $0.disconnectSessionHandler }
        await handler?(sessionID)
    }

    var serverMessage: String {
        get { state.withLock { $0.message } }
        set { state.withLock { $0.message = newValue } }
    }

    var loginMessage: String {
        get { state.withLock { $0.loginGreeting } }
        set { state.withLock { $0.loginGreeting = newValue } }
    }

    var isGoingDown: Bool {
        get { state.withLock { $0.goingDown } }
        set { state.withLock { $0.goingDown = newValue } }
    }

    /// Return the live user list, falling back to `fallback` (`config.users`) when no
    /// in-memory password changes have occurred yet (preserving direct `AFPSessionHandler`
    /// construction with a default `AFPServerSharedState()`).
    func users(fallback: [AFPServerUser]) -> [AFPServerUser] {
        state.withLock { $0.updatedUsers ?? fallback }
    }

    /// Update a user's stored password bytes in memory and clear any expired/needs-change flags.
    func updateUserPassword(username: String, newPasswordBytes: [UInt8], fallbackUsers: [AFPServerUser]) {
        state.withLock { state in
            var list = state.updatedUsers ?? fallbackUsers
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
            state.updatedUsers = list
        }
    }
}
