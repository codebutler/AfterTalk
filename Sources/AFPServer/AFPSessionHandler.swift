// AFPSessionHandler.swift
// AFPServer
//
// Handles a single AFP client session: actor state, lifecycle/drain,
// pathname resolution, and command dispatch.

import BinaryParsing
#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AppleTalkCore
import Logging
import AFPProtocol
import Utilities

/// Answers the AFP commands of one connected client.
public actor AFPSessionHandler {
    let logger = Logger(label: "com.codebutler.aftertalk.session")

    let session: any AFPServerSession
    let id: UInt32
    let config: AFPServerConfig
    private var serverName: String { config.serverName }
    let shared: AFPServerSharedState
    let connectedSince = Date()

    // Stopping (`drain`): the command in progress and whether its reply has
    // been claimed (by `run`, or by the drain's timeout: exactly one reply
    // per command), and who waits for it to go out.
    private var replyPending = false
    private var replyClaimed = false
    private var replyWaiters: [CheckedContinuation<Void, Never>] = []
    private var draining = false
    private var drained = false
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []
    /// The forks being closed (their table already emptied), and its turn.
    private var forkClosing: (turn: Int, task: Task<Void, Never>)?
    private var forkClosingTurn = 0

    // Session state
    var isLoggedIn = false
    /// AFP 2.1 p. 9 restricted session state: entered when login returns `-5041` (`pwdTooShortErr`),
    /// `-5042` (`pwdExpiredErr`), or `-5045` (`pwdNeedsChangeErr`). Only `FPChangePassword` (`0x24`)
    /// and `FPLogout` (`0x14`) are permitted until the password is changed; all other commands return `-5019`.
    var awaitingPasswordChange = false
    var isGuest = false
    var username: String?
    var negotiatedVersion: String = "AFPVersion 2.1"
    /// Structured AFP protocol version negotiated during `FPLogin` (`AFPVersion 1.1`..`AFP2.3`).
    var protocolVersion: AFPServerProtocolVersion = .afp21
    /// AFP `VolumeID`s currently opened by this session (`FPOpenVol`).
    /// Always resolved against `shared.volume(id:)` so live volume removals and metadata
    /// updates take effect immediately without stale snapshots.
    var openVolumes: Set<UInt16> = []
    /// The `ExtBytesFree` last sent together with `ExtBytesTotal`, by volume (see
    /// ``steadyFreeSpace(of:free:sendsTotal:)``).
    var shownFreeSpace: [UInt16: UInt64] = [:]
    var openForks: [UInt16: OpenFork] = [:]
    /// The folder listing an `FPEnumerate` sequence is paging through (see ``listing(_:directoryID:path:continuing:)``).
    var enumeration: (volumeID: UInt16, directoryID: UInt32, path: String, generation: UInt64, taken: ContinuousClock.Instant, items: [ServerFileInfo])?
    var nextForkRef: UInt16 = 1

    /// A fork that the client has open.
    struct OpenFork {
        let volumeID: UInt16
        let volume: any AFPServerVolume
        let handle: any ForkHandle
        let isResourceFork: Bool
        /// Opened with read access (AFP access mode bit 0, `0x0001`).
        /// Required by `FPGetForkParms` on AFP 1.1 (*Inside AppleTalk* p. 13-89).
        let canRead: Bool
        /// Opened with write access (AFP access mode bit 1, `0x0002`).
        let canWrite: Bool
        /// Which file it is, whatever its name has become since, and where it was. For FPGetForkParms.
        var nodeID: UInt32 = 0
        var directoryID: UInt32 = 2
        var path: String = ""
        /// This fork in the server-wide open and lock table.
        let syncKey: AFPByteRangeLockTable.ForkKey
    }

    /// Most forks one session may have open (`kFPTooManyFilesOpen` beyond it): each holds a file
    /// descriptor, which every other session needs too.
    static let maxOpenForks = 512

    /// A multi-stage login (Randnum, 2-Way Randnum, DHCAST128, or DHX2) waiting for `FPLoginCont`.
    struct PendingLogin {
        let id: UInt16
        /// Nil for an unknown user: it fails at FPLoginCont like a wrong password.
        let user: AFPServerUser?
        let uam: AFPServerUAM
        var challenge: [UInt8]
        /// Raw 16-byte DHCAST128 session key `K = Ma^Rb mod p` (non-empty only for `.dhcast128`).
        var dhcastKey: [UInt8] = []
        /// 16-byte DHCAST128 server nonce (non-empty only for `.dhcast128`).
        var dhcastNonce: [UInt8] = []
        /// DHX2 stage (`1` = awaiting Stage 2 `Ma + encClientNonce`; `2` = awaiting Stage 3 credentials).
        var dhx2Stage: Int = 0
        var dhx2Stage1: DHX2Auth.ServerStage1Session? = nil
        var dhx2Stage2: DHX2Auth.ServerStage2Session? = nil
        let version: String

        mutating func zeroFill() {
            for index in challenge.indices { challenge[index] = 0 }
            dhcastKey.zeroFill()
            dhcastNonce.zeroFill()
            dhx2Stage1?.zeroFill()
            dhx2Stage1 = nil
            dhx2Stage2?.zeroFill()
            dhx2Stage2 = nil
        }
    }

    /// An in-progress multi-round-trip `DHCAST128` (2-RT) or `DHX2` (3-RT) `FPChangePassword` (`0x24`) handshake.
    struct PendingPasswordChange {
        let id: UInt16
        let uam: AFPServerUAM
        let user: AFPServerUser
        var sessionKey: [UInt8] = []
        var serverNonce: [UInt8] = []
        var dhx2Stage: Int = 0
        var dhx2Stage1: DHX2Auth.ServerStage1Session? = nil
        var dhx2Stage2: DHX2Auth.ServerStage2Session? = nil

        mutating func zeroFill() {
            sessionKey.zeroFill()
            serverNonce.zeroFill()
            dhx2Stage1?.zeroFill()
            dhx2Stage1 = nil
            dhx2Stage2?.zeroFill()
            dhx2Stage2 = nil
        }
    }

    var pendingLogin: PendingLogin?
    var pendingPasswordChange: PendingPasswordChange?
    /// Opaque 16-byte AFP 3.1+ session token issued by `FPGetSessionToken` (`0x40`).
    var sessionToken: Data?
    var loginFailures = 0
    var loginThrottle: LoginThrottle { shared.loginThrottle }
    var nextLoginID: UInt16 = 1
    var userID: UInt32 = 0
    /// Open Desktop databases: DTRefNum → volume ID.
    var desktopRefs: [UInt16: UInt16] = [:]

    /// AFP access mode bit 0: the fork is opened for reading.
    static let readAccess: UInt16 = 0x0001

    /// AFP access mode bit 1: the fork is opened for writing.
    static let writeAccess: UInt16 = 0x0002

    /// AFP access mode bit 5: others may not open the fork for writing (p. 13-117).
    static let denyWrite: UInt16 = 0x0020

    init(session: any AFPServerSession, id: UInt32, config: AFPServerConfig, shared: AFPServerSharedState) {
        self.session = session
        self.id = id
        self.config = config
        self.shared = shared
    }

    /// Convenience initializer for unit tests that supply a static volume array alongside `shared`.
    init(session: any AFPServerSession, id: UInt32, config: AFPServerConfig, volumes: [any AFPServerVolume], shared: AFPServerSharedState) {
        if !volumes.isEmpty && shared.allVolumes().isEmpty {
            for volume in volumes {
                _ = shared.addVolume(volume, access: config.access(for: volume.volumeID))
            }
        }
        self.init(session: session, id: id, config: config, shared: shared)
    }

    /// A session handler outside a running server (tests, a single session).
    /// `volumeAccess` as in ``AFPServerConfig/volumeAccess``: guests may only read a volume not listed.
    public init(
        session: any AFPServerSession, serverName: String, volumes: [any AFPServerVolume],
        volumeAccess: [UInt16: AFPVolumeAccess] = [:]
    ) {
        let cfg = AFPServerConfig(serverName: serverName, interface: "", localNode: 0, volumeAccess: volumeAccess)
        self.init(
            session: session,
            id: 0,
            config: cfg,
            shared: AFPServerSharedState(users: cfg.users, volumes: volumes, volumeAccess: cfg.volumeAccess)
        )
    }

    /// Resolved origin for this session (explicit transport origin or dynamic P2P network lookup).
    var resolvedSessionOrigin: AFPSessionOrigin {
        let explicit = session.sessionOrigin
        if explicit != .localLAN { return explicit }
        if let resolver = config.sessionOriginResolver {
            return resolver(session.workstationAddress)
        }
        return .localLAN
    }

    /// The origin that decides how the client may log in. Only a session that came over the peer's link gets a
    /// peer's login without a password.
    var loginOrigin: AFPSessionOrigin {
        session.isOriginVerified ? resolvedSessionOrigin : .localLAN
    }

    /// What the host sees of this session.
    func snapshot() -> AFPServerSessionInfo {
        let origin = resolvedSessionOrigin
        let activeOpenVolNames = openVolumes
            .sorted()
            .compactMap { shared.volume(id: $0)?.name }
        return AFPServerSessionInfo(
            id: id, aspSessionID: session.sessionID, client: session.workstationAddress,
            clientDescription: origin.peerDisplayName ?? session.clientDescription,
            peerID: origin.peerID,
            peerDisplayName: origin.peerDisplayName,
            userName: isLoggedIn ? (username ?? origin.peerDisplayName ?? "") : "",
            isLoggedIn: isLoggedIn, isGuest: isLoggedIn && isGuest,
            openForks: openForks.count,
            openVolumes: activeOpenVolNames,
            connectedSince: connectedSince
        )
    }

    /// Cleanly invalidate a volume removed live from the server: removes it from `openVolumes`,
    /// purges its `desktopRefs`, releases all byte-range locks held by forks on that volume, and
    /// closes every open fork referencing `volumeID` (`reason: .cleanup`).
    ///
    /// Subsequent client commands referencing the stale `VolumeID`, `DTRefNum`, or `OForkRefNum`
    /// return `kFPParamErr (-5019)` per *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-47, 13-55–13-145,
    /// while all other mounted volumes on this session remain untouched.
    func invalidateVolume(_ volumeID: UInt16) async {
        openVolumes.remove(volumeID)
        desktopRefs = desktopRefs.filter { $0.value != volumeID }
        let staleForkRefs = openForks
            .filter { $0.value.volumeID == volumeID }
            .sorted { $0.key < $1.key }
        for (ref, _) in staleForkRefs { openForks.removeValue(forKey: ref) }
        for (ref, fork) in staleForkRefs { try? await close(fork, ref, reason: .cleanup) }
    }

    /// Closes a fork that is no longer in ``openForks``, and ends its locks and its access and deny modes
    /// (*Inside AppleTalk, 2nd Ed.*, p. 13-56).
    func close(_ fork: OpenFork, _ forkRef: UInt16, reason: ForkCloseReason) async throws {
        await endLocks(of: fork, forkRef)
        defer { shared.byteRangeLocks.release(sessionID: id, forkRef: forkRef) }
        try await fork.handle.close(reason: reason)
    }

    /// Whoever gets a lock next must read what was written under it, so collected writes go first. The locks don't wait
    /// for the close itself, which a volume may never answer, unless it has to try a failed write again.
    private func endLocks(of fork: OpenFork, _ forkRef: UInt16) async {
        do { try await fork.handle.writePending() } catch { return }
        shared.byteRangeLocks.release(sessionID: id, forkRef: forkRef)
    }

    /// Resolve an open `VolumeID` against both this session's `openVolumes` set and the live
    /// shared volume registry. Returns `nil` if never opened, already closed, or live-removed.
    func openVolumeEntry(_ volumeID: UInt16) -> AFPServerSharedState.LiveVolumeEntry? {
        guard openVolumes.contains(volumeID) else { return nil }
        guard let entry = shared.volume(id: volumeID) else {
            openVolumes.remove(volumeID)
            desktopRefs = desktopRefs.filter { $0.value != volumeID }
            return nil
        }
        // Access is checked on every use, so revoking it takes effect on volumes already open.
        guard effectiveAccess(for: entry) != .hidden else { return nil }
        return entry
    }

    /// Resolve an open fork reference (`OForkRefNum`) and verify its parent volume is still live.
    /// If the volume was live-removed before `invalidateVolume` ran on this actor, removes and
    /// closes the stale fork immediately and returns `nil` (caller returns `kFPParamErr -5019`).
    func openForkEntry(_ forkRef: UInt16) async -> (OpenFork, AFPServerSharedState.LiveVolumeEntry)? {
        guard let fork = openForks[forkRef] else { return nil }
        guard let entry = shared.volume(id: fork.volumeID) else {
            openForks.removeValue(forKey: forkRef)
            try? await close(fork, forkRef, reason: .cleanup)
            return nil
        }
        guard effectiveAccess(for: entry) != .hidden else {
            await invalidateVolume(fork.volumeID)
            return nil
        }
        return (fork, entry)
    }

    // MARK: - Session Lifecycle

    /// Main session loop
    public func run() async {
        logger.info("Session \(session.sessionID) started from \(session.clientDescription)")

        do {
            while true {
                let command = try await session.receiveCommand()
                if draining {
                    // A transport that keeps delivering after the stop began.
                    try await session.sendResponse(r(.serverGoingDown))
                    continue
                }
                replyPending = true
                replyClaimed = false
                let response = await handleCommand(command)
                logger.debug("Response: error=\(response.errorCode) payload=\(response.payload.count) bytes")
                // The drain's timeout may have answered it already.
                if !replyClaimed {
                    replyClaimed = true
                    do {
                        try await session.sendResponse(response)
                    } catch {
                        replySent()
                        throw error
                    }
                }
                replySent()
            }
        } catch {
            logger.info("Session \(session.sessionID) ended: \(error)")
        }
        replySent()
        await closeForks()
    }

    /// The command in progress has its reply out (or there is none).
    private func replySent() {
        replyPending = false
        let waiters = replyWaiters
        replyWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    /// Handle the commands already queued, one at a time, without ending
    /// the session (tests drive a handler step by step with this).
    func runPending() async {
        while let command = try? await session.receiveCommand() {
            let response = await handleCommand(command)
            try? await session.sendResponse(response)
        }
    }

    /// Close the session as a stopping server does (`drain`).
    public func close() async {
        await drain()
    }

    /// End the session from the server end, in the order ASP needs (Inside
    /// AppleTalk 11-36: a workstation cancels everything pending on a
    /// session the moment CloseSess arrives, so a reply sent after it is
    /// lost): accept no further command (each is answered ServerGoingDown);
    /// let the command in progress finish and send its own reply; close the
    /// open forks (awaiting the volume); only then CloseSess. A volume that
    /// never answers holds the in-progress command at most `replyTimeout`
    /// (it is then answered ServerGoingDown: the server is stopping and its
    /// outcome cannot be reported) and the fork closes at most another
    /// `replyTimeout`. Concurrent calls wait for the first.
    public func drain(replyTimeout: Duration = .seconds(10)) async {
        if draining {
            if !drained { await withCheckedContinuation { drainWaiters.append($0) } }
            return
        }
        draining = true
        await session.beginDrain(reply: AFPResultCode.serverGoingDown.rawValue)
        if replyPending {
            let timer = Task { [weak self] in
                try? await Task.sleep(for: replyTimeout)
                await self?.answerInFlightNow()
            }
            if replyPending { await withCheckedContinuation { replyWaiters.append($0) } }
            timer.cancel()
        }
        await bounded(replyTimeout) { await self.closeForks() }
        await session.close()
        drained = true
        let waiters = drainWaiters
        drainWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    /// Returns once a drain that has begun has finished (at once when none
    /// has): a run loop that ended because the server is stopping is not
    /// over until its CloseSess went out.
    func waitForDrain() async {
        if draining && !drained { await withCheckedContinuation { drainWaiters.append($0) } }
    }

    /// The drain's timeout: the command in progress has had its time; answer
    /// it now (once) and let the drain go on. Its late completion sends
    /// nothing.
    private func answerInFlightNow() async {
        guard replyPending, !replyClaimed else { return }
        replyClaimed = true
        logger.info("Session \(session.sessionID): the command in progress did not finish in time; answered ServerGoingDown")
        try? await session.sendResponse(r(.serverGoingDown))
        replySent()
    }

    /// Run `body`, waiting for it at most `limit` (it is left to finish on
    /// its own after that: a volume call cannot be taken back).
    private func bounded(_ limit: Duration, _ body: @escaping @Sendable () async -> Void) async {
        let once = OnceGate()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Task {
                await body()
                if once.claim() { continuation.resume() }
            }
            Task {
                try? await Task.sleep(for: limit)
                if once.claim() { continuation.resume() }
            }
        }
    }

    /// Close every open fork exactly once, those of one volume in fork reference
    /// order, each after the previous one's close completed. The forks are taken out of
    /// the table first, so nothing can close them again; a caller arriving
    /// while they close waits for the same closes, and forks opened since
    /// (by a command that finished late) are closed after them.
    ///
    /// The session's token (`FPGetSessionToken`) ends here too, also when no fork is open.
    func closeForks() async {
        shared.removeSessionTokens(for: id)
        sessionToken = nil
        enumeration = nil
        while true {
            if let (turn, task) = forkClosing {
                await task.value
                if forkClosing?.turn == turn { forkClosing = nil }
                continue
            }
            guard !openForks.isEmpty else {
                openVolumes.removeAll()
                shared.byteRangeLocks.release(sessionID: id)
                return
            }
            let forks = openForks.sorted { $0.key < $1.key }
            openForks.removeAll()
            openVolumes.removeAll()
            forkClosingTurn += 1
            forkClosing = (forkClosingTurn, Task {
                // Each volume by itself, so that one that doesn't answer holds up no other. On one volume in turn: the
                // browser stores a whole file for each write, so two at once could undo each other.
                await withTaskGroup { group in
                    for forks in Dictionary(grouping: forks, by: \.value.volumeID).values {
                        group.addTask {
                            for (ref, fork) in forks { await self.endLocks(of: fork, ref) }
                            for (ref, fork) in forks { try? await self.close(fork, ref, reason: .cleanup) }
                        }
                    }
                }
            })
        }
    }

    // MARK: - Command Dispatch

    private func handleCommand(_ command: AFPIncomingCommand) async -> AFPServerResponse {
        let code = command.commandCode

        logger.debug("AFP command 0x\(code.hex(2)) (\(afpCommandName(code))) payload=\(command.payload.count) bytes")

        // AFP 2.1 p. 9: while in restricted password-change state (-5041/-5042/-5045),
        // only FPChangePassword (0x24) and FPLogout (0x14) are allowed; any other command returns ParamErr (-5019).
        if awaitingPasswordChange {
            guard code == 0x24 || code == 0x14 else {
                return .error(AFPResultCode.paramErr.rawValue)
            }
            return await dispatch(code, command)
        }

        // Nothing but login runs before the session is authenticated.
        guard isLoggedIn || Self.preLoginCommands.contains(code) else {
            return .error(AFPResultCode.userNotAuth.rawValue)
        }
        return await dispatch(code, command)
    }

    /// Every AFP call this server implements, by command code.
    static let implementedCommands: Set<UInt8> = [
        0x01, 0x02, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0E, 0x0F, 0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17,
        0x18, 0x1A, 0x1B, 0x1C, 0x1D, 0x1E, 0x1F, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x2B,
        0x30, 0x31, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3A,
        0x3B, 0x3C, 0x3D, 0x3F, 0x40, 0x41, 0x42, 0x43, 0x44, 0x4E, 0x4F, 0x7A,
        0xC0,
    ]

    private func dispatch(_ code: UInt8, _ command: AFPIncomingCommand) async -> AFPServerResponse {
        switch code {
        case 0x01:  // FPByteRangeLock
            return await handleByteRangeLock(command.payload)
        case 0x12:  // FPLogin
            return await handleLogin(command.payload)
        case 0x13:  // FPLoginCont
            return await handleLoginCont(command.payload)
        case 0x3F:  // FPLoginExt (AFP 3.0+)
            return await handleLoginExt(command.payload)
        case 0x14:  // FPLogout
            return await handleLogout()
        case 0x40:  // FPGetSessionToken (AFP 3.0+)
            return await handleGetSessionToken(command.payload)
        case 0x41:  // FPDisconnectOldSession (AFP 3.0+)
            return await handleDisconnectOldSession(command.payload)
        case 0x0F:  // FPGetSrvrInfo (in-session status query, Inside AppleTalk p. 13-95)
            return await handleGetServerInfo()
        case 0x10:  // FPGetSrvrParms
            return await handleGetServerParams()
        case 0x18:  // FPOpenVol
            return await handleOpenVol(command.payload)
        case 0x02:  // FPCloseVol
            return await handleCloseVol(command.payload)
        case 0x09:  // FPEnumerate
            return await handleEnumerate(command.payload)
        case 0x42:  // FPEnumerateExt (AFP 3.0+)
            return await handleEnumerateExt(command.payload, isExt2: false)
        case 0x44:  // FPEnumerateExt2 (AFP 3.1+)
            return await handleEnumerateExt(command.payload, isExt2: true)
        case 0x2B:  // FPCatSearch (AFP 2.1+)
            return await handleCatSearch(command.payload, isExtended: false)
        case 0x43:  // FPCatSearchExt (AFP 3.0+)
            return await handleCatSearch(command.payload, isExtended: true)
        case 0x22:  // FPGetFileDirParms
            return await handleGetFileDirParams(command.payload)
        case 0x1A:  // FPOpenFork
            return await handleOpenFork(command.payload)
        case 0x04:  // FPCloseFork
            return await handleCloseFork(command.payload)
        case 0x1B:  // FPRead
            return await handleRead(command.payload)
        case 0x3C:  // FPReadExt (AFP 3.0+)
            return await handleReadExt(command.payload)
        case 0x21:  // FPWrite
            return await handleWrite(command.payload, writeData: command.writeData)
        case 0x3D:  // FPWriteExt (AFP 3.0+)
            return await handleWriteExt(command.payload, writeData: command.writeData)
        case 0x3B:  // FPByteRangeLockExt (AFP 3.0+)
            return await handleByteRangeLockExt(command.payload)
        case 0x07:  // FPCreateFile
            return await handleCreateFile(command.payload)
        case 0x06:  // FPCreateDir
            return await handleCreateDir(command.payload)
        case 0x08:  // FPDelete
            return await handleDelete(command.payload)
        case 0x1C:  // FPRename
            return await handleRename(command.payload)
        case 0x11:  // FPGetVolParms
            return await handleGetVolParams(command.payload)
        case 0x20:  // FPSetVolParms
            return await handleSetVolParms(command.payload)
        case 0x0A:  // FPFlush
            return await handleFlush(command.payload)
        case 0x0B:  // FPFlushFork
            return await handleFlushFork(command.payload)
        case 0x4E:  // FPSyncDir (AFP 3.2+)
            return await handleSyncDir(command.payload)
        case 0x4F:  // FPSyncFork (AFP 3.2+)
            return await handleSyncFork(command.payload)
        case 0x7A:  // FPZzzzz (AFP 3.2+)
            return await handleZzzzz(command.payload)
        case 0x0E:  // FPGetForkParms
            return await handleGetForkParms(command.payload)
        case 0x25:  // FPGetUserInfo (37)
            return await handleGetUserInfo(command.payload)
        case 0x15:  // FPMapID
            return await handleMapID(command.payload)
        case 0x16:  // FPMapName
            return await handleMapName(command.payload)
        case 0x23, 0x1D, 0x1E:  // FPSetFileDirParms, FPSetDirParms, FPSetFileParms
            return await handleSetFileDirParms(command.payload, commandCode: code)
        case 0x24:  // FPChangePassword (36)
            return await handleChangePassword(command.payload)
        case 0x26:  // FPGetSrvrMsg (38)
            return await handleGetServerMessage(command.payload)
        case 0x1F:  // FPSetForkParms
            return await handleSetForkParms(command.payload)
        case 0x17:  // FPMoveAndRename
            return await handleMoveAndRename(command.payload)
        case 0x05:  // FPCopyFile
            return await handleCopyFile(command.payload)
        case 0x30:  // FPOpenDT
            return await handleOpenDT(command.payload)
        case 0x31:  // FPCloseDT
            return await handleCloseDT(command.payload)
        case 0x33:  // FPGetIcon
            return await handleGetIcon(command.payload)
        case 0x34:  // FPGetIconInfo
            return await handleGetIconInfo(command.payload)
        case 0xC0:  // FPAddIcon (an ASP Write)
            return await handleAddIcon(command.payload, writeData: command.writeData)
        case 0x35:  // FPAddAPPL
            return await handleAddAPPL(command.payload)
        case 0x36:  // FPRemoveAPPL
            return await handleRemoveAPPL(command.payload)
        case 0x37:  // FPGetAPPL
            return await handleGetAPPL(command.payload)
        case 0x38:  // FPAddComment
            return await handleAddComment(command.payload)
        case 0x39:  // FPRemoveComment
            return await handleRemoveComment(command.payload)
        case 0x3A:  // FPGetComment
            return await handleGetComment(command.payload)
        default:
            logger.warning("Unsupported AFP command: 0x\(code.hex(2))")
            return .error(AFPResultCode.callNotSupported.rawValue)
        }
    }

    private func afpCommandName(_ code: UInt8) -> String {
        switch code {
        case 0x01: return "ByteRangeLock"
        case 0x02: return "CloseVol"
        case 0x04: return "CloseFork"
        case 0x06: return "CreateDir"
        case 0x07: return "CreateFile"
        case 0x08: return "Delete"
        case 0x09: return "Enumerate"
        case 0x0A: return "Flush"
        case 0x0B: return "FlushFork"
        case 0x0E: return "GetForkParms"
        case 0x0F: return "GetSrvrInfo"
        case 0x10: return "GetSrvrParms"
        case 0x11: return "GetVolParms"
        case 0x12: return "Login"
        case 0x14: return "Logout"
        case 0x18: return "OpenVol"
        case 0x1A: return "OpenFork"
        case 0x1B: return "Read"
        case 0x1C: return "Rename"
        case 0x1F: return "SetForkParms"
        case 0x21: return "Write"
        case 0x22: return "GetFileDirParms"
        case 0x23: return "SetFileDirParms"
        case 0x24: return "ChangePassword"
        case 0x1D: return "SetDirParms"
        case 0x1E: return "SetFileParms"
        case 0x25: return "GetUserInfo"
        case 0x26: return "GetSrvrMsg"
        case 0x2B: return "CatSearch"
        case 0x3B: return "ByteRangeLockExt"
        case 0x3C: return "ReadExt"
        case 0x3D: return "WriteExt"
        case 0x3F: return "LoginExt"
        case 0x40: return "GetSessionToken"
        case 0x41: return "DisconnectOldSession"
        case 0x42: return "EnumerateExt"
        case 0x43: return "CatSearchExt"
        case 0x44: return "EnumerateExt2"
        case 0x4E: return "SyncDir"
        case 0x4F: return "SyncFork"
        case 0x7A: return "Zzzzz"
        case 0xC0: return "AddIcon"
        default: return "Unknown"
        }
    }

    // MARK: - Shared Session & Pathname Helpers

    /// Whether the negotiated session speaks AFP 1.1 (`"AFPVersion 1.1"`).
    var isAFP11: Bool { protocolVersion == .afp11 }

    /// Whether the negotiated session speaks AFP 2.0 or later.
    var isAFP20OrLater: Bool { protocolVersion >= .afp20 }

    /// Whether the negotiated session speaks AFP 2.1 or later.
    var isAFP21: Bool { protocolVersion >= .afp21 }

    /// Whether the negotiated session speaks AFP 2.2+ (`"AFP2.2"` / `"AFP2.3"` / AFP 3.x), enabling
    /// 64-bit volume space bits (`0x0200`/`0x0400`) and allocation block size (`0x0800`)
    /// per `ASIP 6.2.0` (`AddVolParam__10AFPRequest @ 10078050`).
    var isAFP22: Bool { protocolVersion >= .afp22 }

    /// Whether the negotiated session speaks AFP 3.0+ (`"AFPX03"`, `"AFP3.1"`, `"AFP3.2"`).
    var isAFP3: Bool { protocolVersion.isAFP3 }

    /// Whether the negotiated session speaks AFP 3.1+ (`"AFP3.1"`, `"AFP3.2"`).
    var isAFP31: Bool { protocolVersion >= .afp31 }

    /// Result code for mutations targeting a read-only volume:
    /// `kFPAccessDenied (-5000)` on AFP 1.1 (before `-5031` existed) and
    /// `kFPVolLocked (-5031)` on AFP 2.0+ (*Inside AppleTalk, 2nd Ed.* Ch. 13, Appendix C p. C-16).
    var readOnlyVolumeError: AFPResultCode {
        isAFP11 ? .accessDenied : .volLocked
    }

    func r(_ code: AFPResultCode) -> AFPServerResponse { .error(code.rawValue) }

    /// The client's result for a failed call: a volume's AFP result code
    /// as it is, but never a number that is not one (an embedder's status,
    /// success, a positive value): that becomes MiscErr, which every AFP
    /// call may return (Inside AppleTalk 13-46).
    ///
    /// On AFP 1.1 sessions, AFP 2.0-introduced lock codes (`kFPVolLocked -5031`
    /// and `kFPObjectLocked -5032`) are downgraded to `kFPAccessDenied (-5000)`
    /// per *Inside AppleTalk, 2nd Ed.* Ch. 13 Appendix C p. C-16.
    func failure(_ error: any Error, default code: AFPResultCode = .miscErr) -> AFPServerResponse {
        if let volumeError = error as? AFPVolumeError {
            guard let valid = AFPResultCode(serverError: volumeError.resultCode) else { return r(.miscErr) }
            if isAFP11 && (valid == .volLocked || valid == .objectLocked) {
                return r(.accessDenied)
            }
            return r(valid)
        }
        return r(code)
    }

    /// A reference number not in use by an open fork; 0 is invalid (*Inside AppleTalk*
    /// p. 13-23). `nil` when the session has `maxOpenForks` open.
    func allocateForkRef() -> UInt16? {
        guard openForks.count < Self.maxOpenForks else { return nil }
        while true {
            let ref = nextForkRef
            nextForkRef = nextForkRef == UInt16.max ? 1 : nextForkRef + 1
            if openForks[ref] == nil { return ref }
        }
    }

    /// Resolve (directory ID, pathname) to the directory that holds the
    /// object and the object's single name ("" for the directory itself),
    /// walking each element and each ascent by directory ID. Ascending past
    /// the volume root is refused. Volumes only ever see one validated
    /// name, never a composed path.
    func resolve(_ entry: AFPServerSharedState.LiveVolumeEntry, _ directoryID: UInt32, _ pathname: AFPPathname) async throws -> (directoryID: UInt32, name: String) {
        let volume = entry.volume
        var directory = directoryID
        var steps = pathname.steps[...]
        // Directory ID 1 is the root's parent: its one child is the volume
        // (matched with authentic ASIP 6.2.0 MacRoman FastRelString, s1[0x2904c]).
        if directory == 1 {
            guard case .name(let first)? = steps.first, config.macEncoding.equal(first, entry.name) else {
                throw AFPVolumeError(.paramErr, "bad pathname")
            }
            directory = 2
            steps = steps.dropFirst()
        }
        var name = ""
        for (index, step) in zip(steps.indices, steps) {
            if !name.isEmpty {
                let info = try await volume.getFileDirParams(directoryID: directory, path: name)
                guard info.isDirectory else { throw AFPVolumeError(.objectNotFound) }
                directory = info.nodeID
                name = ""
            }
            switch step {
            case .up:
                guard directory != 2 else { throw AFPVolumeError(.paramErr, "ascends past the volume root") }
                directory = try await volume.getFileDirParams(directoryID: directory, path: "").parentDirectoryID
            case .name(let element):
                name = element
            }
            _ = index
        }
        return (directory, name)
    }

    /// The object (directory ID, pathname) names, as its own parameters.
    func lookUp(_ entry: AFPServerSharedState.LiveVolumeEntry, _ directoryID: UInt32, _ pathname: AFPPathname) async throws -> ServerFileInfo {
        let (directory, name) = try await resolve(entry, directoryID, pathname)
        return try await entry.volume.getFileDirParams(directoryID: directory, path: name)
    }

    /// Volume ID, directory ID and pathname at offset 2, resolved on an
    /// open volume: the live volume entry, the holding directory and the single name.
    func target(_ payload: Data) async throws -> (AFPServerSharedState.LiveVolumeEntry, UInt32, String, AFPRequestReader) {
        var reader = AFPRequestReader(payload, at: 2)
        let volumeID = try reader.u16()
        let directoryID = try reader.u32()
        let pathname = try reader.pathname(
            allowUTF8: isAFP3,
            encoding: config.macEncoding,
            normalization: config.unicodeNormalization
        )
        guard let entry = openVolumeEntry(volumeID) else { throw AFPVolumeError(.paramErr) }
        let (directory, name) = try await resolve(entry, directoryID, pathname)
        return (entry, directory, name, reader)
    }
}
