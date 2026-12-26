// AFPSessionHandler.swift
// AFPServer
//
// Handles a single AFP client session, dispatching commands to handlers.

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

/// Claimed once, from any task.
final class OnceGate: @unchecked Sendable {
    private let lock = ServerLock()
    private var claimed = false
    func claim() -> Bool { lock.withLock { defer { claimed = true }; return !claimed } }
}

/// Handles a single AFP session (one connected client)
public actor AFPSessionHandler {
    let logger = Logger(label: "com.codebutler.aftertalk.session")

    let session: any AFPServerSession
    let id: UInt32
    let config: AFPServerConfig
    private var serverName: String { config.serverName }
    let volumes: [AFPServerVolume]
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
    var openVolumes: [UInt16: AFPServerVolume] = [:]
    var openForks: [UInt16: OpenFork] = [:]
    var nextForkRef: UInt16 = 1

    struct OpenFork {
        let volume: AFPServerVolume
        let handle: ForkHandle
        let isResourceFork: Bool
        /// Opened with write access (AFP access mode bit 1).
        let canWrite: Bool
        /// Where the file is, for FPGetForkParms.
        var directoryID: UInt32 = 2
        var path: String = ""
    }

    /// A multi-stage login (Randnum, 2-Way Randnum, or DHCAST128) waiting for its `FPLoginCont`.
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
        let version: String
    }

    /// An in-progress 2-round-trip `DHCAST128` `FPChangePassword` (`0x24`) handshake
    /// (`AppleShare Client 3.8.8/3.9.4` `uamc -4096 :: FUN_00000ba2`).
    struct PendingPasswordChange {
        let id: UInt16
        let user: AFPServerUser
        var sessionKey: [UInt8]
        var serverNonce: [UInt8]

        mutating func zeroFill() {
            sessionKey.zeroFill()
            serverNonce.zeroFill()
        }
    }

    var pendingLogin: PendingLogin?
    var pendingPasswordChange: PendingPasswordChange?
    var loginFailures = 0
    var loginThrottle: AFPLoginThrottle { shared.loginThrottle }
    var nextLoginID: UInt16 = 1
    var userID: UInt32 = 0
    /// Open Desktop databases: DTRefNum → volume ID.
    var desktopRefs: [UInt16: UInt16] = [:]

    /// AFP access mode bit 1: the fork is opened for writing.
    static let writeAccess: UInt16 = 0x0002

    init(session: any AFPServerSession, id: UInt32, config: AFPServerConfig, volumes: [AFPServerVolume], shared: AFPServerSharedState) {
        self.session = session
        self.id = id
        self.config = config
        self.volumes = volumes
        self.shared = shared
    }

    /// A session handler outside a running server (tests, a single session).
    public init(session: any AFPServerSession, serverName: String, volumes: [AFPServerVolume]) {
        self.init(
            session: session, id: 0, config: AFPServerConfig(serverName: serverName, interface: "", localNode: 0),
            volumes: volumes, shared: AFPServerSharedState()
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

    /// What the host sees of this session.
    func snapshot() -> AFPServerSessionInfo {
        let origin = resolvedSessionOrigin
        return AFPServerSessionInfo(
            id: id, aspSessionID: session.sessionID, client: session.workstationAddress,
            clientDescription: origin.peerDisplayName ?? session.clientDescription,
            peerID: origin.peerID,
            peerDisplayName: origin.peerDisplayName,
            userName: isLoggedIn ? (username ?? origin.peerDisplayName ?? "") : "",
            isLoggedIn: isLoggedIn, isGuest: isLoggedIn && isGuest,
            openForks: openForks.count,
            openVolumes: openVolumes.sorted { $0.key < $1.key }.map(\.value.name),
            connectedSince: connectedSince
        )
    }

    /// Effective per-session access level for `volume` (honors P2P peer ACLs, local user ACLs, and guest rules).
    func effectiveAccess(for volume: AFPServerVolume) -> AFPShareAccessLevel {
        let origin = resolvedSessionOrigin
        if let dynamic = config.dynamicAccessResolver?(volume.volumeID, origin, username, isGuest) {
            return (dynamic == .readWrite && volume.isReadOnly) ? .readOnly : dynamic
        }
        return config.access(for: volume.volumeID).effectiveAccess(
            origin: origin,
            username: username,
            isGuest: isGuest,
            volumeReadOnly: volume.isReadOnly
        )
    }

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
        await session.beginDrain(reply: AFPServerResultCode.serverGoingDown.rawValue)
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

    /// Close every open fork exactly once, in fork reference order, each
    /// after the previous one's close completed. The forks are taken out of
    /// the table first, so nothing can close them again; a caller arriving
    /// while they close waits for the same closes, and forks opened since
    /// (by a command that finished late) are closed after them.
    private func closeForks() async {
        while true {
            if let (turn, task) = forkClosing {
                await task.value
                if forkClosing?.turn == turn { forkClosing = nil }
                continue
            }
            guard !openForks.isEmpty else {
                openVolumes.removeAll()
                return
            }
            let forks = openForks.sorted { $0.key < $1.key }.map(\.value)
            openForks.removeAll()
            openVolumes.removeAll()
            shared.byteRangeLocks.release(sessionID: id)
            forkClosingTurn += 1
            forkClosing = (forkClosingTurn, Task {
                for fork in forks { try? await fork.handle.close(reason: .cleanup) }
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
                return .error(AFPServerResultCode.paramErr.rawValue)
            }
            return await dispatch(code, command)
        }

        // Nothing but login runs before the session is authenticated.
        guard isLoggedIn || Self.preLoginCommands.contains(code) else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }
        return await dispatch(code, command)
    }

    /// Every AFP call this server implements, by command code.
    static let implementedCommands: Set<UInt8> = [
        0x01, 0x02, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0E, 0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17,
        0x18, 0x1A, 0x1B, 0x1C, 0x1D, 0x1E, 0x1F, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26,
        0x30, 0x31, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3A, 0xC0,
    ]

    private func dispatch(_ code: UInt8, _ command: AFPIncomingCommand) async -> AFPServerResponse {
        switch code {
        case 0x01:  // FPByteRangeLock
            return await handleByteRangeLock(command.payload)
        case 0x12:  // FPLogin
            return await handleLogin(command.payload)
        case 0x13:  // FPLoginCont
            return await handleLoginCont(command.payload)
        case 0x14:  // FPLogout
            return await handleLogout()
        case 0x10:  // FPGetSrvrParms
            return await handleGetServerParams()
        case 0x18:  // FPOpenVol
            return await handleOpenVol(command.payload)
        case 0x02:  // FPCloseVol
            return await handleCloseVol(command.payload)
        case 0x09:  // FPEnumerate
            return await handleEnumerate(command.payload)
        case 0x22:  // FPGetFileDirParms
            return await handleGetFileDirParams(command.payload)
        case 0x1A:  // FPOpenFork
            return await handleOpenFork(command.payload)
        case 0x04:  // FPCloseFork
            return await handleCloseFork(command.payload)
        case 0x1B:  // FPRead
            return await handleRead(command.payload)
        case 0x21:  // FPWrite
            return await handleWrite(command.payload, writeData: command.writeData)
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
        case 0x0E:  // FPGetForkParms
            return await handleGetForkParms(command.payload)
        case 0x25:  // FPGetUserInfo (37)
            return await handleGetUserInfo(command.payload)
        case 0x15:  // FPMapID
            return await handleMapID(command.payload)
        case 0x16:  // FPMapName
            return await handleMapName(command.payload)
        case 0x23, 0x1D, 0x1E:  // FPSetFileDirParms, FPSetDirParms, FPSetFileParms
            return await handleSetFileDirParms(command.payload)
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
            return .error(AFPServerResultCode.callNotSupported.rawValue)
        }
    }

    // MARK: - Session Commands

    private func handleLogout() async -> AFPServerResponse {
        logger.info("Logout")
        isLoggedIn = false
        awaitingPasswordChange = false
        isGuest = false
        username = nil
        pendingPasswordChange?.zeroFill()
        pendingPasswordChange = nil
        return .success()
    }

    private func handleGetServerParams() async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        var response = Data()

        // Server time (AFP epoch: Jan 1, 2000)
        let now = Date()
        let afpEpoch: TimeInterval = 946_684_800  // Jan 1, 2000 UTC
        let timestamp = UInt32(bitPattern: Int32(now.timeIntervalSince1970 - afpEpoch))
        response.append(contentsOf: timestamp.bigEndianBytes)

        // Volume count (one byte: at most 255 volumes are listed, filtered by per-peer/per-user visibility)
        let visibleVolumes = volumes.filter { volume in
            if case .localLAN = resolvedSessionOrigin {
                // Local LAN preserves classic AFP behavior: all volumes listed in FPGetSrvrParms
                // unless explicitly hidden via userOverrides.
                if !isGuest, let name = username,
                   config.access(for: volume.volumeID).userOverrides.first(where: { MacRomanFastRelString.equal($0.key, name) })?.value == .hidden {
                    return false
                }
                return true
            }
            return effectiveAccess(for: volume) != .hidden
        }
        let listed = visibleVolumes.prefix(Int(UInt8.max))
        response.append(UInt8(listed.count))

        // Volume list
        for volume in listed {
            // Bit 7: HasPassword.
            let flags: UInt8 = config.access(for: volume.volumeID).password == nil ? 0x00 : 0x80
            response.append(flags)

            // Volume name (Pascal string, MacRoman)
            let nameBytes = MacRomanCodec.encode(volume.name) ?? volume.name.data(using: .utf8) ?? Data()
            response.append(UInt8(min(nameBytes.count, 27)))
            response.append(nameBytes.prefix(27))
        }

        return .success(response)
    }

    // MARK: - Volume Commands

    private func handleOpenVol(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 5 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        do {
            var reader = AFPRequestReader(payload, at: 2)
            let bitmap = try reader.u16()
            let volumeName = try reader.string()
            reader.alignEven()
            // The volume password: 8 bytes, null-padded, when sent.
            let password = reader.remaining >= 8 ? try reader.take(8) : nil

            logger.debug("OpenVol: '\(volumeName)' bitmap=0x\(bitmap.hex(4))")

            // Find volume using authentic ASIP 6.2.0 MacRoman FastRelString (s1[0x2904c])
            guard let volume = volumes.first(where: { MacRomanFastRelString.equal($0.name, volumeName) }) else {
                return .error(AFPServerResultCode.objectNotFound.rawValue)
            }
            let access = config.access(for: volume.volumeID)
            if effectiveAccess(for: volume) == .hidden {
                return .error(AFPServerResultCode.accessDenied.rawValue)
            }
            if isGuest && !access.guestAllowed {
                if case .localLAN = resolvedSessionOrigin {
                    return .error(AFPServerResultCode.accessDenied.rawValue)
                }
            }
            if let required = access.password {
                guard let password, Self.constantTimeEqual(Self.paddedPassword(required), password) else {
                    return .error(AFPServerResultCode.accessDenied.rawValue)
                }
            }

            // Build the reply first: a volume whose parameters cannot be
            // read is not opened.
            let response = await buildVolumeParamsResponse(
                volume: volume,
                bitmap: bitmap,
                allowed: [.accessDenied],
                isOpenVol: true
            )
            if response.errorCode == 0 { openVolumes[volume.volumeID] = volume }
            return response
        } catch {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }
    }

    private func handleCloseVol(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 4 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let volumeID = UInt16(payload[2]) << 8 | UInt16(payload[3])
        openVolumes.removeValue(forKey: volumeID)
        desktopRefs = desktopRefs.filter { $0.value != volumeID }

        logger.debug("CloseVol: \(volumeID)")
        return .success()
    }

    private func handleGetVolParams(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 6 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let volumeID = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let bitmap = UInt16(payload[4]) << 8 | UInt16(payload[5])

        guard let volume = openVolumes[volumeID] else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        return await buildVolumeParamsResponse(volume: volume, bitmap: bitmap, allowed: [], isOpenVol: false)
    }

    /// Encode the reply block for `FPOpenVol` (`0x18`) and `FPGetVolParms` (`0x11`).
    ///
    /// Wire layout and bitmap rules verified against:
    /// - *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-102–13-103 (`FPGetVolParms`), pp. 13-121–13-122 (`FPOpenVol`)
    /// - *AFP Version 2.1* p. 8 (Volume Attributes bits 1..4)
    /// - `ASIP 6.2.0` (`AddVolParam__10AFPRequest @ 10078050`):
    ///   - Rejects `bitmap == 0` or reserved bits `0xF000` with `kFPBitmapErr (-5004)`.
    ///   - Rejects AFP 2.2-only bits (`0x0E00`: `ExtBytesFree`, `ExtBytesTotal`, `BlockSize`)
    ///     on sessions `< AFP2.2` with `kFPBitmapErr (-5004)`.
    ///   - Packs fixed fields in strict LSB-to-MSB bit order (`0x0001..0x0800`), reserving a
    ///     2-byte placeholder at bit 8 (`0x0100` `kFPVolNameBit`) and patching it AFTER bits
    ///     `0x0200`/`0x0400`/`0x0800` with the offset measured from byte 2 (start of parameters,
    ///     immediately after the echoed 2-byte bitmap).
    /// - `AppleShare Client 3.7.4` (`FSMT 1801 @ 0x0444..0x059c`, `EXFS -15072 @ 0x45f6..0x4758`)
    ///   and `3.8.8` (`FSMT 1801 @ 0x0526..0x06fa`):
    ///   - Opens with `FPOpenVol(bitmap = 0x01FF)` and immediately follows up on `AFP2.2` with
    ///     `FPGetVolParms(bitmap = 0x0600)` (64-bit `ExtBytesFree` + `ExtBytesTotal`) and, on
    ///     3.8.8+, `FPGetVolParms(bitmap = 0x0800)` (`BlockSize`).
    ///
    /// When the volume backend fails to report its parameters, the call fails (never fabricating
    /// zero sizes): with the backend's AFP result code when listed in `allowed` (`FPOpenVol`:
    /// `AccessDenied`, p. 13-121), otherwise `MiscErr` (p. 13-46).
    private func buildVolumeParamsResponse(
        volume: AFPServerVolume,
        bitmap: UInt16,
        allowed: Set<AFPServerResultCode>,
        isOpenVol: Bool
    ) async -> AFPServerResponse {
        // Bitmap validation per Inside AppleTalk pp. 13-102, 13-121 & ASIP 6.2.0 @ 10078050:
        // - Null bitmap or unsupported high bits (bits 12..15) -> kFPBitmapErr (-5004)
        // - FPOpenVol MUST request Volume ID (bit 5, 0x0020)
        // - Bits 9..11 (0x0E00: ExtBytesFree, ExtBytesTotal, BlockSize) require AFP 2.2+
        if bitmap == 0 || (bitmap & 0xF000) != 0 {
            return r(.bitmapErr)
        }
        if isOpenVol && (bitmap & 0x0020) == 0 {
            return r(.bitmapErr)
        }
        if !isAFP22 && (bitmap & 0x0E00) != 0 {
            return r(.bitmapErr)
        }

        var response = Data()

        // Echo input bitmap (bytes 0..1; all variable-length offsets are relative to byte 2)
        response.append(contentsOf: bitmap.bigEndianBytes)
        logger.debug("OpenVol/GetVolParms: bitmap=0x\(bitmap.hex(4))")

        // Get volume info
        let info: VolumeInfo
        do {
            info = try await volume.getVolumeInfo()
        } catch {
            logger.error("OpenVol/GetVolParms: volume info failed: \(error)")
            if let code = (error as? AFPVolumeError).flatMap({ AFPServerResultCode(rawValue: $0.resultCode) }), allowed.contains(code) {
                return r(code)
            }
            return r(.miscErr)
        }

        // Pack parameters in strict bitmap order (bits 0..11; Inside AppleTalk p. 13-47, ASIP 6.2.0 @ 10078050)
        let access = config.access(for: volume.volumeID)
        if bitmap & 0x0001 != 0 {  // Bit 0: Attributes (2B) — bit 0 ReadOnly, bit 1 HasVolumePassword
            var attributes = info.attributes & ~0x0003
            if isReadOnly(volume) || info.attributes & 0x0001 != 0 { attributes |= 0x0001 }
            if access.password != nil { attributes |= 0x0002 }
            response.append(contentsOf: attributes.bigEndianBytes)
        }
        if bitmap & 0x0002 != 0 {  // Bit 1: Signature (2B) — 0x0002 Fixed Directory ID (Macintosh HFS)
            response.append(contentsOf: UInt16(2).bigEndianBytes)
        }
        if bitmap & 0x0004 != 0 {  // Bit 2: Creation date (4B AFP timestamp)
            response.append(contentsOf: info.creationDate.bigEndianBytes)
        }
        if bitmap & 0x0008 != 0 {  // Bit 3: Modification date (4B AFP timestamp)
            response.append(contentsOf: info.modificationDate.bigEndianBytes)
        }
        if bitmap & 0x0010 != 0 {  // Bit 4: Backup date (4B; 0x80000000 = never backed up)
            response.append(contentsOf: UInt32(0x80000000).bigEndianBytes)
        }
        if bitmap & 0x0020 != 0 {  // Bit 5: Volume ID (2B)
            response.append(contentsOf: volume.volumeID.bigEndianBytes)
        }
        let sizes = Self.volumeSizes(free: info.freeBytes, total: info.totalBytes)
        if bitmap & 0x0040 != 0 {  // Bit 6: Bytes free (4B, clamped to Int32.max for Classic Mac safety)
            response.append(contentsOf: sizes.free.bigEndianBytes)
        }
        if bitmap & 0x0080 != 0 {  // Bit 7: Bytes total (4B, clamped to Int32.max for Classic Mac safety)
            response.append(contentsOf: sizes.total.bigEndianBytes)
        }

        // Bit 8 (0x0100): Volume Name offset (2B placeholder patched after bits 9..11 so
        // combined bitmaps like 0x0920 or 0x0FFF point past ExtBytesFree/ExtBytesTotal/BlockSize).
        let nameOffsetPos: Int?
        if bitmap & 0x0100 != 0 {
            nameOffsetPos = response.count
            response.append(contentsOf: UInt16(0).bigEndianBytes)
        } else {
            nameOffsetPos = nil
        }

        let extFree = info.freeBytes
        let extTotal = max(info.totalBytes, info.freeBytes)
        if bitmap & 0x0200 != 0 {  // Bit 9: Extended Bytes Free (8B BE UInt64, AFP 2.2+)
            response.append(contentsOf: extFree.bigEndianBytes)
        }
        if bitmap & 0x0400 != 0 {  // Bit 10: Extended Bytes Total (8B BE UInt64, AFP 2.2+)
            response.append(contentsOf: extTotal.bigEndianBytes)
        }
        if bitmap & 0x0800 != 0 {  // Bit 11: Block size (4B BE UInt32, AFP 2.2+)
            response.append(contentsOf: info.blockSize.bigEndianBytes)
        }

        // Patch Volume Name offset (relative to byte 2, after the 2-byte bitmap) and append Pascal string.
        if let offsetPos = nameOffsetPos {
            let nameOffset = UInt16(response.count - 2)
            response[offsetPos] = UInt8((nameOffset >> 8) & 0xFF)
            response[offsetPos + 1] = UInt8(nameOffset & 0xFF)
            let nameBytes = MacRomanCodec.encode(volume.name) ?? Data()
            response.append(UInt8(min(nameBytes.count, 27)))
            response.append(nameBytes.prefix(27))
        }

        logger.trace("OpenVol/GetVolParms response: \(response.count) bytes = \(response.hex(separator: " "))")
        return .success(response)
    }

    // MARK: - Directory Commands

    private func handleEnumerate(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 19 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        var reader = AFPRequestReader(payload, at: 2)
        let volumeID: UInt16, directoryID: UInt32, fileBitmap: UInt16, dirBitmap: UInt16
        let reqCount: UInt16, startIndex: UInt16, maxReply: UInt16, pathname: AFPPathname
        do {
            volumeID = try reader.u16()
            directoryID = try reader.u32()
            fileBitmap = try reader.u16()
            dirBitmap = try reader.u16()
            reqCount = try reader.u16()
            startIndex = try reader.u16()
            maxReply = try reader.u16()
            pathname = try reader.pathname()
        } catch {
            return failure(error, default: .paramErr)
        }

        logger.debug("Enumerate: vol=\(volumeID) dir=\(directoryID) start=\(startIndex) count=\(reqCount) fileBitmap=0x\(fileBitmap.hex(4)) dirBitmap=0x\(dirBitmap.hex(4))")

        guard let volume = openVolumes[volumeID] else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        do {
            let (directory, name) = try await resolve(volume, directoryID, pathname)
            let items = try await volume.enumerate(directoryID: directory, path: name)

            // Apply startIndex and count
            let startIdx = max(1, Int(startIndex)) - 1  // AFP uses 1-based indexing
            let endIdx = min(startIdx + Int(reqCount), items.count)

            if startIdx >= items.count {
                return .error(AFPServerResultCode.objectNotFound.rawValue)
            }

            let returnItems = startIdx < endIdx ? Array(items[startIdx..<endIdx]) : []

            // The reply holds whole structures only, up to MaxReplySize
            // (header included) and the ASP quantum.
            let limit = min(Int(maxReply == 0 ? UInt16.max : maxReply), kATPMaxTransactionPayload)
            var entries = Data()
            var count: UInt16 = 0
            for item in returnItems {
                let entryData = buildFileDirEntry(item: item, fileBitmap: fileBitmap, dirBitmap: dirBitmap)

                // Calculate entry length including length byte itself and any padding
                let entryWithLengthByte = entryData.count + 1
                let needsPad = (entryWithLengthByte % 2 != 0)
                let entryLen = needsPad ? entryWithLengthByte + 1 : entryWithLengthByte
                guard entryLen <= 255, 6 + entries.count + entryLen <= limit else { break }

                entries.append(UInt8(entryLen))
                entries.append(entryData)
                if needsPad {
                    entries.append(0)
                }
                count += 1
            }
            if count == 0 && !returnItems.isEmpty {
                // MaxReplySize cannot hold a single structure.
                return .error(AFPServerResultCode.paramErr.rawValue)
            }

            // Build response
            var response = Data()
            response.append(contentsOf: fileBitmap.bigEndianBytes)
            response.append(contentsOf: dirBitmap.bigEndianBytes)
            response.append(contentsOf: count.bigEndianBytes)
            response.append(entries)

            logger.debug("Enumerate response: \(count) items, \(response.count) bytes")
            logger.trace("Enumerate hex: \(response.hex(separator: " "))")
            return .success(response)

        } catch {
            logger.error("Enumerate FAILED: \(error)")
            return failure(error)
        }
    }

    private func handleGetFileDirParams(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 13 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        var reader = AFPRequestReader(payload, at: 2)
        let volumeID: UInt16, directoryID: UInt32, fileBitmap: UInt16, dirBitmap: UInt16, pathname: AFPPathname
        do {
            volumeID = try reader.u16()
            directoryID = try reader.u32()
            fileBitmap = try reader.u16()
            dirBitmap = try reader.u16()
            pathname = try reader.pathname()
        } catch {
            return failure(error, default: .paramErr)
        }

        logger.debug("GetFileDirParams: vol=\(volumeID) dir=\(directoryID) fileBitmap=0x\(fileBitmap.hex(4)) dirBitmap=0x\(dirBitmap.hex(4))")

        guard let volume = openVolumes[volumeID] else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        do {
            let item = try await lookUp(volume, directoryID, pathname)

            var response = Data()
            let actualFileBitmap = item.isDirectory ? UInt16(0) : fileBitmap
            let actualDirBitmap = item.isDirectory ? dirBitmap : UInt16(0)

            response.append(contentsOf: actualFileBitmap.bigEndianBytes)
            response.append(contentsOf: actualDirBitmap.bigEndianBytes)

            let entryData = buildFileDirEntry(
                item: item,
                fileBitmap: actualFileBitmap,
                dirBitmap: actualDirBitmap,
                includePadByte: true  // FPGetFileDirParams includes pad byte
            )
            response.append(entryData)

            logger.trace("GetFileDirParams response: \(response.count) bytes, isDir=\(item.isDirectory), hex=\(response.hex(separator: " "))")
            return .success(response)

        } catch {
            logger.error("GetFileDirParams FAILED: \(error)")
            if let afpError = error as? AFPVolumeError {
                return .error(afpError.resultCode)
            }
            return .error(AFPServerResultCode.objectNotFound.rawValue)
        }
    }

    // MARK: - Fork Commands

    private func handleOpenFork(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 13 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let flags = payload[1]
        var reader = AFPRequestReader(payload, at: 2)
        let volumeID: UInt16, requestDirectoryID: UInt32, bitmap: UInt16, accessMode: UInt16, pathname: AFPPathname
        do {
            volumeID = try reader.u16()
            requestDirectoryID = try reader.u32()
            bitmap = try reader.u16()
            accessMode = try reader.u16()
            pathname = try reader.pathname()
        } catch {
            return failure(error, default: .paramErr)
        }

        let isResourceFork = (flags & 0x80) != 0

        logger.debug("OpenFork: vol=\(volumeID) dir=\(requestDirectoryID) rsrc=\(isResourceFork) mode=0x\(accessMode.hex(4)) bitmap=0x\(bitmap.hex(4))")

        guard let volume = openVolumes[volumeID] else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }
        let wantsWrite = accessMode & Self.writeAccess != 0
        if wantsWrite && isReadOnly(volume) {
            return .error(AFPServerResultCode.volLocked.rawValue)
        }

        var openedRef: UInt16?
        do {
            let (directoryID, path) = try await resolve(volume, requestDirectoryID, pathname)
            guard !path.isEmpty else { return .error(AFPServerResultCode.objectTypeErr.rawValue) }
            let handle = try await volume.openFork(
                directoryID: directoryID,
                path: path,
                resourceFork: isResourceFork,
                accessMode: accessMode
            )

            let forkRef = allocateForkRef()
            openedRef = forkRef
            openForks[forkRef] = OpenFork(
                volume: volume, handle: handle, isResourceFork: isResourceFork, canWrite: wantsWrite,
                directoryID: directoryID, path: path
            )

            // Build response with file parameters in bitmap order
            var response = Data()
            response.append(contentsOf: bitmap.bigEndianBytes)
            response.append(contentsOf: forkRef.bigEndianBytes)

            // Get file info for requested parameters
            let fileInfo = try await volume.getFileDirParams(directoryID: directoryID, path: path)

            // File parameters in bitmap order (same as buildFileDirEntry)
            if bitmap & 0x0001 != 0 {  // Attributes
                response.append(contentsOf: fileInfo.attributes.bigEndianBytes)
            }
            if bitmap & 0x0002 != 0 {  // Parent DirID
                response.append(contentsOf: fileInfo.parentDirectoryID.bigEndianBytes)
            }
            if bitmap & 0x0004 != 0 {  // Creation date
                response.append(contentsOf: fileInfo.creationDate.bigEndianBytes)
            }
            if bitmap & 0x0008 != 0 {  // Modification date
                response.append(contentsOf: fileInfo.modificationDate.bigEndianBytes)
            }
            if bitmap & 0x0010 != 0 {  // Backup date
                response.append(contentsOf: UInt32(0x80000000).bigEndianBytes)  // Never
            }
            if bitmap & 0x0020 != 0 {  // FinderInfo (32 bytes)
                response.append(fileInfo.finderInfo)
            }

            // Track name offset positions for variable-length fields
            var longNameOffsetPos: Int? = nil
            var shortNameOffsetPos: Int? = nil
            let paramsStart = 4  // After bitmap (2) + forkRef (2)

            if bitmap & 0x0040 != 0 {  // Long name offset
                longNameOffsetPos = response.count
                response.append(contentsOf: UInt16(0).bigEndianBytes)  // Placeholder
            }
            if bitmap & 0x0080 != 0 {  // Short name offset
                shortNameOffsetPos = response.count
                response.append(contentsOf: UInt16(0).bigEndianBytes)  // Placeholder
            }
            if bitmap & 0x0100 != 0 {  // NodeID
                response.append(contentsOf: fileInfo.nodeID.bigEndianBytes)
            }

            // Fork length - use the actual fork length from the handle
            let forkLength = try await handle.getLength()
            if bitmap & 0x0200 != 0 {  // Data fork length
                if !isResourceFork {
                    let len = UInt32(clamping: forkLength)
                    logger.debug("OpenFork: returning data fork length=\(forkLength) as \(len)")
                    response.append(contentsOf: len.bigEndianBytes)
                } else {
                    // Opening resource fork but requesting data fork length - return data fork length from file info
                    let len = UInt32(clamping: fileInfo.dataForkLength)
                    response.append(contentsOf: len.bigEndianBytes)
                }
            }
            if bitmap & 0x0400 != 0 {  // Resource fork length
                if isResourceFork {
                    let len = UInt32(clamping: forkLength)
                    logger.debug("OpenFork: returning resource fork length=\(forkLength) as \(len)")
                    response.append(contentsOf: len.bigEndianBytes)
                } else {
                    // Opening data fork but requesting resource fork length - return resource fork length from file info
                    let len = UInt32(clamping: fileInfo.resourceForkLength)
                    response.append(contentsOf: len.bigEndianBytes)
                }
            }

            // Append variable-length names at end and update offsets
            let nameBytes = MacRomanCodec.encode(fileInfo.name) ?? fileInfo.name.data(using: .utf8) ?? Data()
            if let offsetPos = longNameOffsetPos {
                let namePosition = response.count - paramsStart  // Relative to start of parameters
                response[offsetPos] = UInt8((namePosition >> 8) & 0xFF)
                response[offsetPos + 1] = UInt8(namePosition & 0xFF)
                response.append(UInt8(min(nameBytes.count, 31)))
                response.append(nameBytes.prefix(31))
            }
            if let offsetPos = shortNameOffsetPos {
                let namePosition = response.count - paramsStart  // Relative to start of parameters
                response[offsetPos] = UInt8((namePosition >> 8) & 0xFF)
                response[offsetPos + 1] = UInt8(namePosition & 0xFF)
                response.append(UInt8(min(nameBytes.count, 12)))
                response.append(nameBytes.prefix(12))
            }

            let responseHex = response.hex(separator: " ")
            logger.trace("OpenFork: assigned ref=\(forkRef) response=\(responseHex)")
            return .success(response)

        } catch {
            logger.error("OpenFork failed: \(error)")
            // A fork opened before the failure is closed again: the client
            // never learnt its reference.
            if let ref = openedRef, let fork = openForks.removeValue(forKey: ref) {
                try? await fork.handle.close(reason: .cleanup)
            }
            return failure(error, default: .objectNotFound)
        }
    }

    private func handleCloseFork(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 4 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let forkRef = UInt16(payload[2]) << 8 | UInt16(payload[3])

        logger.debug("CloseFork: ref=\(forkRef)")

        guard let fork = openForks.removeValue(forKey: forkRef) else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }
        // Inside AppleTalk 2nd Ed., Ch. 13, p. 13-56: FPCloseFork automatically releases
        // all byte-range locks held by this OForkRefNum.
        shared.byteRangeLocks.release(sessionID: id, forkRef: forkRef)

        // The reference is gone either way; a close the volume refused is
        // the client's error to see (data may not have reached storage).
        do {
            try await fork.handle.close(reason: .client)
            return .success()
        } catch {
            logger.error("CloseFork failed: \(error)")
            return failure(error)
        }
    }

    private func handleGetForkParms(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 6 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let forkRef = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let bitmap = UInt16(payload[4]) << 8 | UInt16(payload[5])

        logger.debug("GetForkParms: ref=\(forkRef) bitmap=0x\(bitmap.hex(4))")

        guard let fork = openForks[forkRef] else {
            logger.error("GetForkParms: unknown fork ref \(forkRef)")
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        // The other fork's length cannot be asked of an open fork.
        if bitmap & (fork.isResourceFork ? 0x0200 : 0x0400) != 0 {
            return .error(AFPServerResultCode.bitmapErr.rawValue)
        }
        guard bitmap & ~Self.fileBitmapBits == 0 else { return .error(AFPServerResultCode.bitmapErr.rawValue) }
        let item0: ServerFileInfo, forkLength: Int64
        do {
            item0 = try await fork.volume.getFileDirParams(directoryID: fork.directoryID, path: fork.path)
            forkLength = try await fork.handle.getLength()
        } catch {
            return failure(error)
        }
        var item = item0
        if fork.isResourceFork { item.resourceForkLength = forkLength } else { item.dataForkLength = forkLength }
        var response = Data(bitmap.bigEndianBytes)
        response.append(fileParameters(item: item, bitmap: bitmap))

        let responseHex = response.hex(separator: " ")
        logger.trace("GetForkParms response: \(responseHex)")
        return .success(response)
    }

    private func handleSetForkParms(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 10 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let forkRef = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let bitmap = UInt16(payload[4]) << 8 | UInt16(payload[5])
        let forkLength = Int64(payload.readUInt32(at: 6))

        logger.debug("SetForkParms: ref=\(forkRef) bitmap=0x\(bitmap.hex(4)) length=\(forkLength)")

        guard let fork = openForks[forkRef] else {
            logger.error("SetForkParms: unknown fork ref \(forkRef)")
            return .error(AFPServerResultCode.paramErr.rawValue)
        }
        guard fork.canWrite else {
            return .error(AFPServerResultCode.accessDenied.rawValue)
        }

        // Validate bitmap - only the appropriate fork length bit is allowed
        // 0x0200 = Data Fork Length, 0x0400 = Resource Fork Length
        let expectedBit: UInt16 = fork.isResourceFork ? 0x0400 : 0x0200

        // Allow either the specific fork length bit, or both (some clients may set both)
        if bitmap != expectedBit && bitmap != 0x0200 && bitmap != 0x0400 && bitmap != 0x0600 {
            logger.error("SetForkParms: invalid bitmap 0x\(bitmap.hex(4)) for \(fork.isResourceFork ? "resource" : "data") fork")
            return .error(AFPServerResultCode.bitmapErr.rawValue)
        }

        do {
            try await fork.handle.setLength(forkLength)
            logger.debug("SetForkParms: successfully set fork length to \(forkLength)")
            return .success()
        } catch {
            logger.error("SetForkParms failed: \(error)")
            return failure(error)
        }
    }

    private func handleRead(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 12 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let forkRef = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let offset = Int64(Int32(bigEndian: payload.subdata(in: 4..<8).withUnsafeBytes { $0.load(as: Int32.self) }))
        let reqCount = Int32(bigEndian: payload.subdata(in: 8..<12).withUnsafeBytes { $0.load(as: Int32.self) })

        // ATP can send kATPMaxPacketsPerTransaction packets x kATPMaxPayloadSize bytes max
        let maxReadSize: Int32 = Int32(kATPMaxTransactionPayload)
        let actualCount = min(reqCount, maxReadSize)

        logger.debug("Read: ref=\(forkRef) offset=\(offset) count=\(reqCount) (limited to \(actualCount))")

        guard let fork = openForks[forkRef] else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        do {
            let data = try await fork.handle.read(offset: offset, length: actualCount)

            if data.isEmpty && reqCount > 0 {
                // Read at/past EOF with nothing to return
                return .error(AFPServerResultCode.eofErr.rawValue)
            }

            // Check if we hit EOF during this read (read less than requested)
            let forkLength = try await fork.handle.getLength()
            let newOffset = offset + Int64(data.count)
            if data.count < Int(actualCount) && newOffset >= forkLength {
                logger.debug("Read hit EOF: returned \(data.count) bytes, fork length=\(forkLength)")
                return AFPServerResponse(errorCode: AFPServerResultCode.eofErr.rawValue, payload: data)
            }

            return .success(data)

        } catch {
            logger.error("Read failed: \(error)")
            return failure(error)
        }
    }

    private func handleWrite(_ payload: Data, writeData: Data?) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 12 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let flag = payload[1]
        let forkRef = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let offset = Int64(Int32(bigEndian: payload.subdata(in: 4..<8).withUnsafeBytes { $0.load(as: Int32.self) }))

        logger.debug("Write: ref=\(forkRef) offset=\(offset) dataLen=\(writeData?.count ?? 0)")

        guard let fork = openForks[forkRef] else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        // A fork opened without write access (or on a read-only volume)
        // never reaches its volume's write path.
        guard fork.canWrite else {
            return .error(AFPServerResultCode.accessDenied.rawValue)
        }

        guard let data = writeData, !data.isEmpty else {
            // No data provided
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        do {
            let actualOffset = (flag & 0x80) != 0
                ? try await fork.handle.getLength()  // End-relative
                : offset

            let written = try await fork.handle.write(offset: actualOffset, data: data)

            // Response: last written offset (4 bytes)
            var response = Data()
            response.append(contentsOf: Int32(clamping: written).bigEndianBytes)

            return .success(response)

        } catch {
            logger.error("Write failed: \(error)")
            return failure(error)
        }
    }

    // MARK: - File Management Commands

    /// Volume ID, directory ID and pathname at offset 2, resolved on an
    /// open volume: the volume, the holding directory and the single name.
    private func target(_ payload: Data) async throws -> (AFPServerVolume, UInt32, String, AFPRequestReader) {
        var reader = AFPRequestReader(payload, at: 2)
        let volumeID = try reader.u16()
        let directoryID = try reader.u32()
        let pathname = try reader.pathname()
        guard let volume = openVolumes[volumeID] else { throw AFPVolumeError(.paramErr) }
        let (directory, name) = try await resolve(volume, directoryID, pathname)
        return (volume, directory, name, reader)
    }

    private func handleCreateFile(_ payload: Data) async -> AFPServerResponse {
        do {
            let (volume, directory, name, _) = try await target(payload)
            guard !name.isEmpty else { return .error(AFPServerResultCode.objectExists.rawValue) }
            guard !isReadOnly(volume) else { return .error(AFPServerResultCode.volLocked.rawValue) }
            logger.debug("CreateFile: vol=\(volume.volumeID) dir=\(directory)")
            try await volume.createFile(directoryID: directory, name: name)
            return .success()
        } catch {
            logger.error("CreateFile failed: \(error)")
            return failure(error, default: .miscErr)
        }
    }

    private func handleCreateDir(_ payload: Data) async -> AFPServerResponse {
        do {
            let (volume, directory, name, _) = try await target(payload)
            guard !name.isEmpty else { return .error(AFPServerResultCode.objectExists.rawValue) }
            guard !isReadOnly(volume) else { return .error(AFPServerResultCode.volLocked.rawValue) }
            logger.debug("CreateDir: vol=\(volume.volumeID) dir=\(directory)")
            let newDirID = try await volume.createDirectory(directoryID: directory, name: name)
            return .success(Data(newDirID.bigEndianBytes))
        } catch {
            logger.error("CreateDir failed: \(error)")
            return failure(error, default: .miscErr)
        }
    }

    private func handleDelete(_ payload: Data) async -> AFPServerResponse {
        do {
            let (volume, directory, name, _) = try await target(payload)
            // The volume root cannot be deleted.
            guard !(name.isEmpty && directory == 2) else { return .error(AFPServerResultCode.accessDenied.rawValue) }
            guard !isReadOnly(volume) else { return .error(AFPServerResultCode.volLocked.rawValue) }
            logger.debug("Delete: vol=\(volume.volumeID) dir=\(directory)")
            try await volume.delete(directoryID: directory, path: name)
            return .success()
        } catch {
            logger.error("Delete failed: \(error)")
            return failure(error, default: .miscErr)
        }
    }

    private func handleRename(_ payload: Data) async -> AFPServerResponse {
        do {
            var (volume, directory, name, reader) = try await target(payload)
            guard let newName = try reader.newName() else { return .error(AFPServerResultCode.paramErr.rawValue) }
            if name.isEmpty {
                // Renaming a directory named by its ID: its parent holds it.
                guard directory != 2 else { return .error(AFPServerResultCode.cantRename.rawValue) }
                let info = try await volume.getFileDirParams(directoryID: directory, path: "")
                directory = info.parentDirectoryID
                name = info.name
            }
            guard !isReadOnly(volume) else { return .error(AFPServerResultCode.volLocked.rawValue) }
            logger.debug("Rename: vol=\(volume.volumeID) dir=\(directory)")
            try await volume.rename(directoryID: directory, oldPath: name, newName: newName)
            return .success()
        } catch {
            logger.error("Rename failed: \(error)")
            return failure(error, default: .miscErr)
        }
    }

    // MARK: - Helpers

    func allocateForkRef() -> UInt16 {
        let ref = nextForkRef
        nextForkRef &+= 1
        if nextForkRef == 0 { nextForkRef = 1 }
        return ref
    }

    func buildFileDirEntry(item: ServerFileInfo, fileBitmap: UInt16, dirBitmap: UInt16, includePadByte: Bool = false) -> Data {
        var entry = Data()

        // First byte indicates if it's a directory (FileDirFlag)
        entry.append(item.isDirectory ? 0x80 : 0x00)
        // Pad byte only for FPGetFileDirParams, NOT for FPEnumerate
        if includePadByte {
            entry.append(0x00)
        }

        let bitmap = item.isDirectory ? dirBitmap : fileBitmap

        // Build parameters in bitmap order
        if bitmap & 0x0001 != 0 {  // Attributes
            entry.append(contentsOf: item.attributes.bigEndianBytes)
        }
        if bitmap & 0x0002 != 0 {  // Parent DirID
            entry.append(contentsOf: item.parentDirectoryID.bigEndianBytes)
        }
        if bitmap & 0x0004 != 0 {  // Creation date
            entry.append(contentsOf: item.creationDate.bigEndianBytes)
        }
        if bitmap & 0x0008 != 0 {  // Modification date
            entry.append(contentsOf: item.modificationDate.bigEndianBytes)
        }
        if bitmap & 0x0010 != 0 {  // Backup date
            entry.append(contentsOf: UInt32(0x80000000).bigEndianBytes)  // Never
        }
        if bitmap & 0x0020 != 0 {  // FinderInfo (32 bytes)
            entry.append(item.finderInfo)
        }

        // Store position for name offsets
        var longNameOffset: Int? = nil
        var shortNameOffset: Int? = nil

        if bitmap & 0x0040 != 0 {  // Long name offset
            longNameOffset = entry.count
            entry.append(contentsOf: UInt16(0).bigEndianBytes)  // Placeholder
        }
        if bitmap & 0x0080 != 0 {  // Short name offset
            shortNameOffset = entry.count
            entry.append(contentsOf: UInt16(0).bigEndianBytes)  // Placeholder
        }

        if bitmap & 0x0100 != 0 {  // NodeID
            entry.append(contentsOf: item.nodeID.bigEndianBytes)
        }

        if item.isDirectory {
            // Directory-specific parameters
            if bitmap & 0x0200 != 0 {  // Offspring count
                entry.append(contentsOf: item.offspringCount.bigEndianBytes)
            }
            if bitmap & 0x0400 != 0 {  // Owner ID (4 bytes)
                entry.append(contentsOf: UInt32(0).bigEndianBytes)
            }
            if bitmap & 0x0800 != 0 {  // Group ID (4 bytes)
                entry.append(contentsOf: UInt32(0).bigEndianBytes)
            }
            if bitmap & 0x1000 != 0 {  // Access Rights (4 bytes)
                let accessRights: UInt32 = 0x87_07_07_07
                entry.append(contentsOf: accessRights.bigEndianBytes)
            }
        } else {
            // File-specific parameters
            if bitmap & 0x0200 != 0 {  // Data fork length
                let dataLen = UInt32(clamping: item.dataForkLength)
                logger.trace("buildFileDirEntry: dataForkLength=\(item.dataForkLength) encoded as \(dataLen)")
                entry.append(contentsOf: dataLen.bigEndianBytes)
            }
            if bitmap & 0x0400 != 0 {  // Resource fork length
                entry.append(contentsOf: UInt32(clamping: item.resourceForkLength).bigEndianBytes)
            }
        }

        // Append names at end and update offsets
        let baseOffset = includePadByte ? 2 : 1
        let nameBytes = MacRomanCodec.encode(item.name) ?? item.name.data(using: .utf8) ?? Data()

        if let offsetPos = longNameOffset {
            let namePosition = entry.count  // Absolute position in entry
            let relativeOffset = UInt16(namePosition - baseOffset)
            logger.trace("buildFileDirEntry: longNameOffset pos=\(offsetPos), namePos=\(namePosition), relativeOffset=\(relativeOffset)")
            entry[offsetPos] = UInt8((relativeOffset >> 8) & 0xFF)
            entry[offsetPos + 1] = UInt8(relativeOffset & 0xFF)

            // Long name (Pascal string, up to 31 chars)
            entry.append(UInt8(min(nameBytes.count, 31)))
            entry.append(nameBytes.prefix(31))
        }

        if let offsetPos = shortNameOffset {
            let namePosition = entry.count  // Absolute position in entry
            let relativeOffset = UInt16(namePosition - baseOffset)
            entry[offsetPos] = UInt8((relativeOffset >> 8) & 0xFF)
            entry[offsetPos + 1] = UInt8(relativeOffset & 0xFF)

            // Short name (Pascal string, up to 12 chars - 8.3 format)
            entry.append(UInt8(min(nameBytes.count, 12)))
            entry.append(nameBytes.prefix(12))
        }

        logger.trace("buildFileDirEntry: name='\(item.name)' isDir=\(item.isDirectory) bitmap=0x\(bitmap.hex(4)) entry.count=\(entry.count) fullHex=\(entry.hex(separator: " "))")
        return entry
    }

    // MARK: - Flush and Sync

    /// FPFlush (Inside AppleTalk 13-77): flush any buffered writes or metadata
    /// for an open volume.
    private func handleFlush(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 4 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let volumeID = UInt16(payload[2]) << 8 | UInt16(payload[3])

        logger.debug("Flush: volID=\(volumeID)")

        guard let volume = openVolumes[volumeID] else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        do {
            try await volume.flush()
            return .success()
        } catch {
            logger.error("Flush failed: \(error)")
            return failure(error)
        }
    }

    /// FPFlushFork (Inside AppleTalk 13-78): flush data buffered by FPWrite.
    private func handleFlushFork(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 4 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }
        let forkRef = UInt16(payload[2]) << 8 | UInt16(payload[3])
        logger.debug("FlushFork: ref=\(forkRef)")
        guard let fork = openForks[forkRef] else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        do {
            try await fork.handle.flush()
            return .success()
        } catch {
            logger.error("FlushFork failed: \(error)")
            return failure(error)
        }
    }

    // MARK: - User Info and Server Messages

    /// FPSetFileDirParms, FPSetDirParms and FPSetFileParms share a layout:
    /// command, pad, volume ID, directory ID, bitmap, path type, pathname,
    /// a pad byte when needed to make the parameters start at an even
    /// offset, then the parameters in bitmap order.
    /// FPSetFileDirParms, FPSetDirParms and FPSetFileParms share a layout:
    /// command, pad, volume ID, directory ID, bitmap, path type, pathname,
    /// a pad byte when needed to make the parameters start at an even
    /// offset, then the parameters in bitmap order.
    private func handleSetFileDirParms(_ payload: Data) async -> AFPServerResponse {
        do {
            var reader = AFPRequestReader(payload, at: 2)
            let volumeID = try reader.u16()
            let directoryID = try reader.u32()
            let bitmap = try reader.u16()
            let pathname = try reader.pathname()
            reader.alignEven()
            let parameters = Data(try reader.take(reader.remaining))
            guard let volume = openVolumes[volumeID] else { return .error(AFPServerResultCode.paramErr.rawValue) }
            guard !isReadOnly(volume) else { return .error(AFPServerResultCode.volLocked.rawValue) }
            let (directory, name) = try await resolve(volume, directoryID, pathname)
            logger.debug("SetFileDirParms: volID=\(volumeID) dirID=\(directory) bitmap=0x\(bitmap.hex(4))")
            let params = try SettableFileDirParams(bitmap: bitmap, parameters: parameters)
            try await volume.setFileDirParams(directoryID: directory, path: name, params: params)
            return .success()
        } catch {
            logger.warning("SetFileDirParms failed: \(error)")
            return failure(error, default: .miscErr)
        }
    }

    /// Handles `FPByteRangeLock` (`0x01`; *Inside AppleTalk, 2nd Ed.*, Ch. 13, pp. 13-55 to 13-57).
    ///
    /// Wire request (12 bytes, big-endian):
    /// - Byte 0: `0x01` (`FPByteRangeLock`)
    /// - Byte 1: `Flags` — bit 7 (`0x80`) `Start/EndFlag` (`0` = from start, `1` = relative to EOF;
    ///   must be `0` when unlocking); bit 0 (`0x01`) `UnlockFlag` (`0` = lock, `1` = unlock).
    /// - Bytes 2..3: `OForkRefNum` (`UInt16`)
    /// - Bytes 4..7: `Offset` (`Int32`, may be negative when `Start/EndFlag == 1`)
    /// - Bytes 8..11: `Length` (`UInt32`; `0xFFFFFFFF` locks from resolved `Offset` through `0x7FFFFFFF`)
    ///
    /// Wire reply:
    /// - Lock success (`UnlockFlag == 0`): 4-byte big-endian `RangeStart` (`Int32`).
    /// - Unlock success (`UnlockFlag == 1`): 0-byte payload (`FPError == 0`).
    private func handleByteRangeLock(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 12 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let flags = payload[1]
        let startEndFromEOF = (flags & 0x80) != 0
        let isUnlock = (flags & 0x01) != 0
        let forkRef = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let rawOffset = UInt32(payload[4]) << 24 | UInt32(payload[5]) << 16
            | UInt32(payload[6]) << 8 | UInt32(payload[7])
        let offset = Int32(bitPattern: rawOffset)
        let rawLength = UInt32(payload[8]) << 24 | UInt32(payload[9]) << 16
            | UInt32(payload[10]) << 8 | UInt32(payload[11])

        guard let fork = openForks[forkRef] else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        // Inside AppleTalk 2nd Ed., p. 13-56: Start/EndFlag must be 0 when unlocking.
        if isUnlock && startEndFromEOF {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let baseOffset: Int64
        if startEndFromEOF {
            guard let eof = try? await fork.handle.getLength() else {
                return .error(AFPServerResultCode.miscErr.rawValue)
            }
            baseOffset = eof
        } else {
            baseOffset = 0
        }

        let resolvedStart = baseOffset + Int64(offset)
        let maxAFPOffset: Int64 = 0x7FFF_FFFF
        guard resolvedStart >= 0, resolvedStart <= maxAFPOffset else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        // Length 0xFFFFFFFF (-1) locks from resolvedStart through 0x7FFFFFFF (p. 13-55).
        // Other negative signed 32-bit lengths or 0-byte locks are invalid parameters.
        let resolvedLength: Int64
        if rawLength == 0xFFFF_FFFF {
            resolvedLength = (maxAFPOffset - resolvedStart) + 1
        } else {
            let signedLen = Int32(bitPattern: rawLength)
            guard signedLen > 0 else {
                return .error(AFPServerResultCode.paramErr.rawValue)
            }
            resolvedLength = Int64(signedLen)
        }

        let forkKey = AFPByteRangeLockTable.ForkKey(
            volumeID: fork.volume.volumeID,
            directoryID: fork.directoryID,
            foldedPath: MacRomanFastRelString.foldKey(fork.path),
            isResourceFork: fork.isResourceFork
        )

        if isUnlock {
            let rc = shared.byteRangeLocks.unlock(
                forkKey: forkKey,
                sessionID: id,
                forkRef: forkRef,
                start: resolvedStart,
                length: resolvedLength
            )
            return rc == .noError ? .success() : .error(rc.rawValue)
        } else {
            let rc = shared.byteRangeLocks.acquire(
                forkKey: forkKey,
                sessionID: id,
                forkRef: forkRef,
                start: resolvedStart,
                length: resolvedLength
            )
            guard rc == .noError else {
                return .error(rc.rawValue)
            }
            // Reply payload: 4-byte big-endian signed RangeStart (p. 13-57).
            let rangeStart = UInt32(bitPattern: Int32(resolvedStart))
            return .success(Data(rangeStart.bigEndianBytes))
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
        default: return "Unknown"
        }
    }
}
