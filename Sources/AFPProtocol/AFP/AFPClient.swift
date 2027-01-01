// AFPClient.swift
// AfterTalkFS
//
// High-level AFP client for Classic Mac OS (AFP 2.1/2.2)
// Designed for connecting to System 7/8/9 Personal File Sharing

import BinaryParsing
#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import Utilities
import Logging
import Shared
public import AppleTalkCore

/// AFP client for connecting to vintage Mac file servers
public actor AFPClient {
    private let logger = Logger(label: "com.codebutler.aftertalk.afp")

    private let transport: any AFPTransport
    private let transportKind: TransportKind
    private var isLoggedIn = false
    /// True when the server returned `-5041` (`pwdTooShortErr`), `-5042` (`pwdExpiredErr`), or
    /// `-5045` (`pwdNeedsChangeErr`) on login, establishing the AFP 2.1 p. 9 restricted session
    /// where only `FPChangePassword` (`0x24`) and `FPLogout` (`0x14`) are accepted.
    public private(set) var requiresPasswordChange = false
    private var negotiatedVersion: AFPVersion = .afp22
    private var negotiatedVersionString: String = "AFP2.2"  // Exact string server advertised
    public private(set) var serverInfo: AFPServerInfo?

    /// Read-only mode: when true, write operations throw AFPError.readOnlyMode
    public private(set) var readOnly: Bool = false

    /// History of server messages and attention notices received on this session (most recent last).
    public private(set) var serverMessages: [AFPServerNotice] = []
    /// Currently active server shutdown or crash notice, if any.
    public private(set) var activeShutdown: AFPShutdownState?
    /// Mirrors AppleShare Client 3.8.8 `DRVR 41` `flags & 0x40` (dead-server guard @ `0x0cde`):
    /// set on immediate `0`-minute shutdown (`(code & 0x8000) && (code & 0x0FFF) == 0`) so the
    /// client skips issuing `FPGetSrvrMsg` against a server that has already stopped serving.
    private var isServerDead = false
    /// Mirrors AppleShare Client 3.8.8 `DRVR 41` `flags & 0x10` (latched disconnect state @ `0x103e`):
    /// ASIP 6.2.0 (`ShutOffTimer @ 10136cfc`) always sends `0x8FFF`/`0xAFFF` (bit 12 clear) even when
    /// cancelling a targeted `0x9xxx`/`0xBxxx` user disconnect; the client uses this latched flag.
    private var latchedDisconnectMode = false
    private var eventContinuations: [UUID: AsyncStream<AFPServerNotice>.Continuation] = [:]
    private var attentionWired = false
    private let attentionRelay = AttentionStreamRelay()
    private var attentionWorkerTask: Task<Void, Never>?
    private static let maxStoredMessages = 50

    // Volume tracking
    private var openVolumes: [UInt16: AFPVolumeInfo] = [:]

    /// The server's clock, once it has been read in this session.
    private var serverClock: AFPServerClock?

    // Fork tracking
    private var openForks: [UInt16: OpenForkInfo] = [:]

    // Reentrancy guard for reconnect
    private var reconnectTask: Task<Void, any Error>?

    struct OpenForkInfo {
        let volumeID: UInt16
        let directoryID: UInt32
        let name: String
        let isResourceFork: Bool
        let accessMode: ForkAccessMode
    }

    private enum TransportKind {
        case dsi
        case appleTalk
        case unknown
    }

    // MARK: - Initialization

    #if !os(WASI)
    public init(host: String, port: UInt16 = 548) {
        self.transport = DSITransport(host: host, port: port)
        self.transportKind = .dsi
    }

    /// Initialize with a Unix domain socket path (for app group proxy communication)
    public init(unixSocketPath: String) {
        self.transport = DSITransport(unixSocketPath: unixSocketPath)
        self.transportKind = .dsi
    }
    #endif

    public init(appleTalkInterface: String, serverSLS: AppleTalkAddress, localNode: UInt8 = 1, ioFactory: @escaping @Sendable () throws -> any AppleTalkDatagramIO) {
        self.transport = AppleTalkTransport(interface: appleTalkInterface, serverSLS: serverSLS, localNode: localNode, ioFactory: ioFactory)
        self.transportKind = .appleTalk
    }

    public init(transport: any AFPTransport) {
        self.transport = transport
        if transport is AppleTalkTransport {
            self.transportKind = .appleTalk
        } else if transport is DSITransport {
            self.transportKind = .dsi
        } else {
            self.transportKind = .unknown
        }
    }

    // MARK: - Connection

    /// Connect to the AFP server
    public func connect() async throws {
        logger.info("Connecting to AFP server...")
        activeShutdown = nil
        requiresPasswordChange = false
        isServerDead = false
        latchedDisconnectMode = false

        // Start a single serial FIFO worker for asynchronous ASP/DSI attention packets so
        // concurrent FPGetSrvrMsg fetches never complete out of order or overwrite newer
        // shutdown/cancellation state.
        startAttentionWorkerIfNeeded()

        // Wire transport attention notifications once before connecting so no early
        // ASP/DSI attention packet can be missed (and reconnects do not duplicate handlers).
        if !attentionWired {
            attentionWired = true
            let relay = attentionRelay
            await transport.onAttention { rawCode in
                relay.yield(rawCode)
            }
        }

        // Step 1: Establish connection and get server info
        try await transport.connect()

        do {
            // Step 2: Get server info (DSI/TCP servers may close connection after GetStatus)
            let statusData = try await transport.getServerStatus()
            serverInfo = try AFPServerInfo(data: statusData)

            if let info = serverInfo {
                logger.info("Connected to '\(info.serverName)' (\(info.machineType))")
                logger.debug("Supported versions: \(info.afpVersions)")
                logger.debug("Supported UAMs: \(info.uamList)")

                // Negotiate version using pure logic from AFPVersionNegotiator
                guard let version = AFPVersionNegotiator.selectVersion(serverVersions: info.afpVersions) else {
                    throw AFPError.unsupportedVersion("Server versions \(info.afpVersions) not supported (need AFP 2.0-3.4)")
                }
                negotiatedVersion = version
                negotiatedVersionString = AFPVersionNegotiator.versionString(for: version, from: info.afpVersions)
                logger.info("Negotiated version \(negotiatedVersionString)")
            }

            // Step 3: Open session
            // Classic Mac OS DSI/TCP servers (including Mac OS 9) close the TCP connection after GetStatus,
            // so reconnect only for DSI/TCP or XPC transports (AppleTalk/ASP is sessionless until openSession).
            if transportKind != .appleTalk {
                await transport.disconnect()
                try await transport.connect()
            }
            try await transport.openSession()
        } catch {
            // Clean up transport resources on any connection/setup failure
            await transport.disconnect()
            throw error
        }
    }

    /// Disconnect from the server
    public func disconnect() async {
        await disconnectInternal(keepEventStreams: false)
    }

    private func disconnectInternal(keepEventStreams: Bool) async {
        logger.info("Disconnecting from AFP server...")

        // Clear local state immediately - don't try to send close commands
        // as the connection may be in a bad state
        openForks.removeAll()
        openVolumes.removeAll()
        serverClock = nil
        isLoggedIn = false
        requiresPasswordChange = false
        isServerDead = false
        latchedDisconnectMode = false
        if !keepEventStreams {
            attentionRelay.finish()
            attentionWorkerTask?.cancel()
            attentionWorkerTask = nil

            let continuations = eventContinuations.values
            eventContinuations.removeAll()
            for continuation in continuations {
                continuation.finish()
            }
        }

        // DSI disconnect will send close session packet (fire-and-forget)
        await transport.disconnect()
    }

    /// Whether the last `login` allowed an unencrypted password; `reconnect` follows it.
    private var cleartextAllowed = false
    /// Whether the last login sent the password with `Cleartxt Passwrd`, which the caller had to allow.
    public private(set) var sentPasswordUnencrypted = false

    /// Reconnect to server with provided credentials (coalesced against concurrent reconnects)
    /// Caller must re-open volumes and forks after reconnection
    public func reconnect(username: String, password: String, isGuest: Bool = false) async throws {
        if let existingTask = reconnectTask {
            return try await existingTask.value
        }

        let task = Task<Void, any Error> {
            logger.info("AFPClient.reconnect: starting")
            await self.disconnectInternal(keepEventStreams: true)
            try await self.connect()
            if isGuest {
                try await self.loginGuest()
            } else {
                try await self.login(username: username, password: password, allowCleartext: self.cleartextAllowed)
            }
            logger.info("AFPClient.reconnect: complete")
        }
        reconnectTask = task
        defer { reconnectTask = nil }
        try await task.value
    }

    /// Set read-only mode (blocks write operations)
    public func setReadOnly(_ value: Bool) {
        readOnly = value
        if value {
            logger.info("Read-only mode enabled")
        }
    }

    // MARK: - Server Info

    /// Get server information
    public var serverName: String {
        return serverInfo?.serverName ?? "Unknown"
    }

    public var machineType: String {
        return serverInfo?.machineType ?? "Unknown"
    }

    public var supportedUAMs: [String] {
        return serverInfo?.uamList ?? []
    }

    /// The negotiated AFP protocol version selected from `FPGetSrvrInfo` (`AFPVersionNegotiator`).
    public var afpVersion: AFPVersion {
        negotiatedVersion
    }

    /// True if the server negotiated AFP 2.1+ and advertised `SupportsServerMessages`
    /// (`FPGetSrvrInfo` Flags word bit 3 = `0x0008`, per *AFP Version 2.1* p. 7 & *Inside AppleTalk* Ch. 13 p. 13-96).
    public var supportsServerMessages: Bool {
        negotiatedVersion >= .afp21 && (serverInfo?.serverFlags.contains(.supportsServerMessages) ?? false)
    }

    /// True if the server negotiated AFP 2.0+ and advertised `SupportsChgPwd`
    /// (`FPGetSrvrInfo` Flags word bit 1 = `0x0002`, per *Inside AppleTalk* Ch. 13 p. 13-95 & `ASIP 6.2.0 @ 1006ff9c`).
    public var supportsChangePassword: Bool {
        negotiatedVersion >= .afp20 && (serverInfo?.serverFlags.contains(.supportsChangeablePasswords) ?? false)
    }

    // MARK: - Server Messages & Attention Events

    private func startAttentionWorkerIfNeeded() {
        guard attentionWorkerTask == nil else { return }
        // The newest codes say what is going on now; a server can send them faster than messages can be fetched.
        let (stream, continuation) = AsyncStream<UInt16>.makeStream(bufferingPolicy: .bufferingNewest(64))
        attentionRelay.replace(continuation)
        attentionWorkerTask = Task { [weak self] in
            for await rawCode in stream {
                guard !Task.isCancelled else { break }
                await self?.handleAttention(rawCode: rawCode)
            }
        }
    }

    deinit {
        attentionRelay.finish()
        attentionWorkerTask?.cancel()
    }

    /// Subscribe to a live stream of decoded `AFPServerNotice` events (post-login greetings,
    /// live server broadcast messages, shutdown countdowns, cancellations, and crash notices).
    public func serverEvents() -> AsyncStream<AFPServerNotice> {
        let id = UUID()
        return AsyncStream { continuation in
            self.eventContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeEventContinuation(id) }
            }
        }
    }

    private func removeEventContinuation(_ id: UUID) {
        eventContinuations.removeValue(forKey: id)
    }

    /// Fetch the login greeting (`type: .login`, `0`) or current server/shutdown message
    /// (`type: .server`, `1`) using `FPGetSrvrMsg` (command `0x26`).
    ///
    /// Spec: *AFP Version 2.1* pp. 13–14 (requires logged-in session, else `afpUserNotAuth = -5023`)
    /// and *AFP Reference* (AFP 3.0+ `kUTF8SrvrMsg` bitmap bit 1 = `0x0002`).
    /// On AFP 3.0+, requests UTF-8 (`bitmap = 0x0003`) first and gracefully falls back to MacRoman
    /// (`bitmap = 0x0001`) if the server replies with `afpBitmapError` (`-5004`).
    public func getServerMessage(type: AFPServerMessageType) async throws -> String {
        guard isLoggedIn else {
            throw AFPError.notConnected
        }
        if negotiatedVersion >= .afp30 {
            do {
                // AFP 3.0+ supports kUTF8SrvrMsg (0x0002) combined with kSrvrMsg (0x0001) = 0x0003
                let cmd = AFPCommandBuilder.getServerMessage(type: type, bitmap: [.message, .utf8Message])
                let response = try await transport.sendAFPCommand(cmd)
                return try AFPCommandBuilder.parseServerMessage(data: response).message
            } catch AFPError.afpError(let code, _) where code == AFPResultCode.bitmapErr.rawValue {
                // Some AFP 3.x servers reject bit 1 with kFPBitmapErr (-5004); retry MacRoman (0x0001)
                logger.debug("Server rejected UTF-8 FPGetSrvrMsg bitmap; falling back to MacRoman")
            }
        }
        // AFP 2.1/2.2 (or fallback): strictly send bitmap 0x0001 (bit 1 triggers -5004 on AFP 2.x)
        let cmd = AFPCommandBuilder.getServerMessage(type: type, bitmap: [.message])
        let response = try await transport.sendAFPCommand(cmd)
        return try AFPCommandBuilder.parseServerMessage(data: response).message
    }

    /// Stdlib-only whitespace/newline trim so WASI (`FoundationEssentials`, no `CharacterSet`) compiles cleanly.
    private static func trimWhitespaceAndNewlines(_ s: String) -> String {
        let scalars = s.unicodeScalars
        guard let start = scalars.firstIndex(where: { !$0.properties.isWhitespace }) else { return "" }
        var end = scalars.endIndex
        while end > start {
            let prev = scalars.index(before: end)
            if !scalars[prev].properties.isWhitespace { break }
            end = prev
        }
        return String(scalars[start..<end])
    }

    /// Automatically retrieve `kLoginMessage` (`type: .login` = `0`) immediately after login when
    /// the server negotiated AFP 2.1+ and advertised `SupportsServerMessages` (`0x0008`).
    ///
    /// Per *AFP Version 2.1* p. 14, an empty string or unsupported-call error (`-5024`) means no
    /// greeting is displayed; errors are swallowed so authentication never fails.
    private func fetchLoginMessageIfSupported() async {
        guard supportsServerMessages else { return }
        do {
            let text = try await getServerMessage(type: .login)
            let trimmed = Self.trimWhitespaceAndNewlines(text)
            guard !trimmed.isEmpty else { return }
            let notice = AFPServerNotice(kind: .loginMessage(trimmed), receivedAt: Date(), attentionCode: nil)
            recordNotice(notice)
        } catch {
            logger.debug("FPGetSrvrMsg(login) unavailable or empty: \(error)")
        }
    }

    /// Decode and dispatch an asynchronous 16-bit `AFPUserBytes` attention code received over
    /// ASP `SPAttention` (`SPFunction = 8`) or `DSIAttention` (command `8`).
    ///
    /// Spec: *AFP Version 2.1* pp. 10–12 ("New AFPUserBytes definitions") and verified against
    /// AppleShare Client 3.8.8 (`DRVR 41 :: FUN_00000cde`, `FUN_0000103e`, `FUN_0000282e`) &
    /// AppleShare IP 6.2.0 (`ServerControlTimer @ 10136cfc`/`10137460`):
    /// - `0x3001` (`kSupportsSrvrNotify`, `DRVR 41 @ 0x0cde` → `FUN_0000282e`): AFP 2.2+ Server
    ///   Notification (volume/directory change cache invalidation); MUST NOT trigger `FPGetSrvrMsg`.
    /// - `(code & 0x8000) && (code & 0x0FFF) == 0` (`DRVR 41` 3.8.8 @ `0x0cde`): immediate shutdown
    ///   latches `isServerDead = true` (`flags |= 0x40`) and skips `FPGetSrvrMsg` even if `0x2000` is set.
    /// - Bit 13 (`0x2000`): fetch `FPGetSrvrMsg(type: .server)` immediately unless `isServerDead`.
    /// - Bit 14 (`0x4000`): server crash / immediate disconnect with minimal flushing.
    /// - Bit 15 (`0x8000`): server shutdown (or targeted user disconnect if bit 12 `0x1000` is also set),
    ///   with low 12 bits (`0x0FFF`) carrying minutes `0...4094` or `0x0FFF` to cancel.
    ///   Cancellation uses `latchedDisconnectMode` (`DRVR 41 @ 0x103e`) because ASIP 6.2.0 always
    ///   clears bit 12 (`0x8FFF`/`0xAFFF`) when cancelling either shutdown or disconnect.
    internal func handleAttention(rawCode: UInt16) async {
        let code = AFPAttentionCode(rawValue: rawCode)
        let now = Date()

        // AppleShare Client 3.8.8 DRVR 41 @ 0x0cde -> FUN_0000282e:
        // Recognize 0x3001 (upper nibble 0x3, bit 0 set) as AFP 2.2+ Server Notification
        // before testing bit 13 (0x2000) so it never triggers a spurious FPGetSrvrMsg.
        if code.isServerNotification {
            recordNotice(AFPServerNotice(kind: .serverNotification, receivedAt: now, attentionCode: code))
            return
        }

        // AppleShare Client 3.8.8 DRVR 41 @ 0x0cde dead-server guard (3.8.8 fix over 3.7.4):
        // Immediate 0-minute shutdown/disconnect (0x8000/0x9000/0xA000/0xB000) sets flags |= 0x40
        // and skips issuing FPGetSrvrMsg to prevent deadlocking against a halted server.
        let isImmediateShutdown = code.isShutdown && code.rawMinutes == 0
        if isImmediateShutdown {
            isServerDead = true
        }

        // AFP 2.1 pp. 11–12: Whenever bit 13 (0x2000) is set on a logged-in, live session,
        // immediately query FPGetSrvrMsg with MessageType = 1 (server).
        var fetchedMessage: String?
        if code.hasServerMessage && isLoggedIn && !isServerDead {
            do {
                let msg = try await getServerMessage(type: .server)
                let trimmed = Self.trimWhitespaceAndNewlines(msg)
                if !trimmed.isEmpty {
                    fetchedMessage = trimmed
                }
            } catch {
                logger.debug("FPGetSrvrMsg(server) failed after attention 0x\(String(rawCode, radix: 16)): \(error)")
            }
        }

        // Dispatch in priority order: ServerCrash (0x4000) -> ShutDown/Cancel (0x8000) -> ServerMessage (0x2000)
        if code.isServerCrash {
            isServerDead = true
            latchedDisconnectMode = false
            activeShutdown = AFPShutdownState(
                minutesRemaining: 0,
                isUserDisconnect: code.isDisconnect,
                isServerCrash: true,
                message: fetchedMessage,
                receivedAt: now
            )
            recordNotice(AFPServerNotice(kind: .serverCrash, receivedAt: now, attentionCode: code))
        } else if code.isShutdown {
            if code.isShutdownCancelled {
                // Low 12 bits == 0x0FFF (4095) cancels any previously announced shutdown/disconnect.
                // ASIP 6.2.0 (ShutOffTimer @ 10136cfc) sends 0x8FFF/0xAFFF (bit 12 clear) even for
                // targeted 0x9xxx user disconnects; DRVR 41 @ 0x103e uses prior latched bit 0x10.
                let wasUserDisconnect = code.isDisconnect || latchedDisconnectMode
                latchedDisconnectMode = false
                activeShutdown = nil
                recordNotice(AFPServerNotice(
                    kind: .shutdownCancelled(isUserDisconnect: wasUserDisconnect, message: fetchedMessage),
                    receivedAt: now,
                    attentionCode: code
                ))
            } else {
                // Low 12 bits == 0...4094 minutes until shutdown (or user disconnect when bit 12 = 0x1000 set)
                let minutes = code.shutdownMinutes ?? 0
                latchedDisconnectMode = code.isDisconnect
                activeShutdown = AFPShutdownState(
                    minutesRemaining: minutes,
                    isUserDisconnect: code.isDisconnect,
                    isServerCrash: false,
                    message: fetchedMessage,
                    receivedAt: now
                )
                recordNotice(AFPServerNotice(
                    kind: .shutdownWarning(minutes: minutes, isUserDisconnect: code.isDisconnect, message: fetchedMessage),
                    receivedAt: now,
                    attentionCode: code
                ))
            }
        } else if code.hasServerMessage {
            // Standalone 0x2000 broadcast: emit only when FPGetSrvrMsg returned non-empty text
            if let text = fetchedMessage {
                recordNotice(AFPServerNotice(kind: .serverMessage(text), receivedAt: now, attentionCode: code))
            }
        } else if rawCode != 0 {
            // Non-zero attention code outside standard AFP 2.1 combinations (0x0000 is illegal in ASP)
            recordNotice(AFPServerNotice(kind: .attention(code), receivedAt: now, attentionCode: code))
        }
    }

    private func recordNotice(_ notice: AFPServerNotice) {
        serverMessages.append(notice)
        if serverMessages.count > Self.maxStoredMessages {
            serverMessages.removeFirst(serverMessages.count - Self.maxStoredMessages)
        }
        for continuation in eventContinuations.values {
            continuation.yield(notice)
        }
    }

    // MARK: - Authentication

    /// Check if server supports a UAM (uses pure logic from AFPVersionNegotiator)
    private func supportsUAM(_ uamName: String) -> Bool {
        let uams = serverInfo?.uamList ?? []
        return AFPVersionNegotiator.supportsUAM(uamName, serverUAMs: uams)
    }

    /// Get the actual UAM name from server that matches (uses pure logic from AFPVersionNegotiator)
    private func getMatchingUAM(_ uamName: String) -> String? {
        let uams = serverInfo?.uamList ?? []
        return AFPVersionNegotiator.findUAM(uamName, in: uams)
    }

    /// Login as guest (No User Authent)
    public func loginGuest() async throws {
        let uams = serverInfo?.uamList ?? []

        guard supportsUAM("No User Authent") else {
            throw AFPError.unsupportedUAM("Guest login not supported. Server UAMs: \(uams)")
        }

        let loginCmd = AFPCommandBuilder.loginGuest(afpVersion: negotiatedVersionString)
        _ = try await transport.sendAFPCommand(loginCmd)

        isLoggedIn = true
        logger.info("Logged in as guest")
        await fetchLoginMessageIfSupported()
    }

    /// Login with username and password.
    /// Always prefers Diffie-Hellman (DHX2 -> DHCAST128) and challenge-response UAMs
    /// (2-Way Randnum -> Randnum) over cleartext across all transports.
    ///
    /// Cleartext is refused with `AFPError.cleartextPasswordRequired` unless `allowCleartext` is
    /// set: the server's list of UAMs is not authenticated, so anyone posing as the server could
    /// otherwise ask for the password in the clear. The choice also holds for `reconnect`.
    ///
    /// If the server replies with `kFPPwdTooShortErr (-5041)`, `kFPPwdExpiredErr (-5042)`, or
    /// `kFPPwdNeedsChangeErr (-5045)` (AFP 2.1 p. 9; AppleShare 3.8.8 `PACK -4096 @ 0x0c62`),
    /// sets `requiresPasswordChange = true` before rethrowing so the caller can immediately
    /// invoke `changePassword(username:oldPassword:newPassword:)` on the established session.
    public func login(username: String, password: String, allowCleartext: Bool = false) async throws {
        let uams = serverInfo?.uamList ?? []
        cleartextAllowed = allowCleartext
        sentPasswordUnencrypted = false

        do {
            if let uamName = getMatchingUAM("DHX2") {
                try await loginDHX2(username: username, password: password, uamName: uamName)
                await fetchLoginMessageIfSupported()
                return
            }
            if let uamName = getMatchingUAM("DHCAST128") {
                try await loginDHCAST128(username: username, password: password, uamName: uamName)
                await fetchLoginMessageIfSupported()
                return
            }
            if let uamName = getMatchingUAM("2-Way Randnum exchange") {
                try await loginTwoWayRandNum(username: username, password: password, uamName: uamName)
                await fetchLoginMessageIfSupported()
                return
            }
            if let uamName = getMatchingUAM("Randnum Exchange") {
                try await loginRandNum(username: username, password: password, uamName: uamName)
                await fetchLoginMessageIfSupported()
                return
            }
            if let uamName = getMatchingUAM("Cleartxt Passwrd") {
                guard allowCleartext else { throw AFPError.cleartextPasswordRequired }
                try await loginCleartext(username: username, password: password, uamName: uamName)
                await fetchLoginMessageIfSupported()
                return
            }
        } catch let error as AFPError {
            if let code = error.resultCode, Self.passwordChangeLoginCodes.contains(code) {
                requiresPasswordChange = true
            }
            throw error
        }

        throw AFPError.unsupportedUAM("No supported authentication method. Server UAMs: \(uams)")
    }

    /// AFP login result codes that establish a restricted password-change session
    /// (AFP 2.1 p. 9; AppleShare 3.8.8 `PACK -4096 :: FUN_00000c62`).
    private static let passwordChangeLoginCodes: Set<Int32> = [
        AFPResultCode.pwdTooShortErr.rawValue,
        AFPResultCode.pwdExpiredErr.rawValue,
        AFPResultCode.pwdNeedsChangeErr.rawValue,
    ]

    /// Change the current user's password via `FPChangePassword` (`0x24` / `36`).
    ///
    /// Verified against *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-58–13-59, *AFP Version 2.1* pp. 4–5 & 9,
    /// `AppleShare Client 3.8.8/3.9.4` (`AppleShareClientAPI @ 100009b0`, `PACK -4096 @ 0x403f`,
    /// `ascd 43 @ 0x2c45`, `uamc -4096 :: FUN_00000ba2`), and `ASIP 5.0.3/6.2.0/6.3.3`
    /// (`1006d158`/`1007a9e8`/`1007d014`):
    /// - **`DHCAST128`**: 2-round-trip `0x24` (`RT1: ID=0 || Ma[16]`; `RT2: ID || CAST128-CBC(K, "LWallace", (nonce+1)[16] || newPwd[64] || oldPwd[64])` — **`newPwd` FIRST!**).
    /// - **`Randnum Exchange`**: 1-round-trip `0x24` (`DES_ECB(unshifted(newPwd), oldPwd) || DES_ECB(unshifted(oldPwd), newPwd)`).
    /// - **`2-Way Randnum exchange`**: **NEVER sent on wire** (ASIP rejects with `-5002`); automatically falls back to `"Randnum Exchange"` with unshifted DES keys.
    /// - **`Cleartxt Passwrd`**: 1-round-trip `0x24` (`oldPwd[8] || newPwd[8]`).
    ///
    /// `uam` is one of AFP's names, or a short one that ``AFPLoginMethod/init(name:)`` knows. Without it, cleartext is used only if the last login allowed it; otherwise this
    /// throws `AFPError.cleartextPasswordRequired`.
    ///
    /// Calling this after a forced password-change login (`-5041`/`-5042`/`-5045`) upgrades the
    /// session to fully authenticated (`isLoggedIn = true`, `requiresPasswordChange = false`) upon success.
    public func changePassword(
        username: String,
        oldPassword: String,
        newPassword: String,
        uam: String? = nil
    ) async throws {
        guard isLoggedIn || requiresPasswordChange else {
            throw AFPError.notConnected
        }

        // Resolve UAM: explicit caller choice (falling back 2-Way -> Randnum) or automatic preference order
        let selectedUAM: String
        if let uam {
            let requested = AFPLoginMethod(name: uam)?.uamName ?? uam
            if MacRomanFastRelString.equal(requested, "2-Way Randnum exchange") {
                // Classic Mac OS clients MUST fall back to "Randnum Exchange" (PACK -4096 @ 0x403f)
                selectedUAM = getMatchingUAM("Randnum Exchange") ?? "Randnum Exchange"
            } else {
                selectedUAM = getMatchingUAM(requested) ?? requested
            }
        } else if let dhx = getMatchingUAM("DHCAST128") {
            selectedUAM = dhx
        } else if let randnum = getMatchingUAM("Randnum Exchange") {
            selectedUAM = randnum
        } else if getMatchingUAM("2-Way Randnum exchange") != nil {
            // Server advertises 2-Way Randnum: fall back to "Randnum Exchange" per AFP 2.1 p. 4 & PACK -4096 @ 0x403f
            selectedUAM = "Randnum Exchange"
        } else if let clear = getMatchingUAM("Cleartxt Passwrd") {
            // Same rule as `login`: the server's UAM list is not authenticated.
            guard cleartextAllowed else { throw AFPError.cleartextPasswordRequired }
            selectedUAM = clear
        } else {
            throw AFPError.unsupportedUAM("No supported FPChangePassword UAM. Server UAMs: \(serverInfo?.uamList ?? [])")
        }

        if MacRomanFastRelString.equal(selectedUAM, "DHCAST128") {
            try await changePasswordDHCAST128(
                username: username,
                oldPassword: oldPassword,
                newPassword: newPassword,
                uamName: selectedUAM
            )
        } else if MacRomanFastRelString.equal(selectedUAM, "Randnum Exchange") {
            let cmd = try AFPCommandBuilder.changePasswordRandNum(
                uamName: selectedUAM,
                username: username,
                oldPassword: oldPassword,
                newPassword: newPassword
            )
            _ = try await transport.sendAFPCommand(cmd)
        } else if MacRomanFastRelString.equal(selectedUAM, "Cleartxt Passwrd") {
            let cmd = AFPCommandBuilder.changePasswordCleartext(
                uamName: selectedUAM,
                username: username,
                oldPassword: oldPassword,
                newPassword: newPassword
            )
            _ = try await transport.sendAFPCommand(cmd)
        } else {
            throw AFPError.unsupportedUAM("Unsupported FPChangePassword UAM '\(selectedUAM)'")
        }

        // AFP 2.1 p. 9: once password change succeeds in a restricted session, full commands unlock.
        if requiresPasswordChange {
            requiresPasswordChange = false
            isLoggedIn = true
            await fetchLoginMessageIfSupported()
        }
        logger.info("Changed password for '\(username)' using '\(selectedUAM)'")
    }

    /// Execute the 2-round-trip `DHCAST128` `FPChangePassword` (`0x24`) exchange
    /// (`AppleShare Client 3.8.8/3.9.4` `uamc -4096 :: FUN_00000ba2`).
    private func changePasswordDHCAST128(
        username: String,
        oldPassword: String,
        newPassword: String,
        uamName: String
    ) async throws {
        var session = DHCAST128Auth.createSession()
        defer { session.zeroFill() }

        // Round-Trip 1: FPChangePassword (0x24) with UserAuthInfo = ID(0x0000) || Ma[16]
        let rt1Cmd = AFPCommandBuilder.changePasswordDHCAST128Stage1(
            uamName: uamName,
            username: username,
            ma: session.ma
        )
        let rt1Payload: Data
        do {
            _ = try await transport.sendAFPCommand(rt1Cmd)
            throw AFPError.authenticationFailed("DHCAST128 FPChangePassword RT 1 succeeded without kFPAuthContinue")
        } catch let error as AFPError {
            if error.isAuthContinue, let payload = error.responsePayload {
                rt1Payload = payload
            } else {
                throw error
            }
        }

        // Parse exact 50-byte reply and verify decrypted bytes 16..31 == 0x00*16 (uamc -4096 @ 0x0f58)
        let reply = try DHCAST128Auth.parseStage1Reply(rt1Payload)
        let useUTF8 = negotiatedVersion >= .afp30
        var oldBytes = DHXConstants.encodePasswordBytes(oldPassword, useUTF8: useUTF8)
        var newBytes = DHXConstants.encodePasswordBytes(newPassword, useUTF8: useUTF8)
        defer {
            oldBytes.zeroFill()
            newBytes.zeroFill()
        }

        let encrypted = try DHCAST128Auth.encryptChangePasswordStage2(
            reply: reply,
            oldPasswordBytes: oldBytes,
            newPasswordBytes: newBytes,
            session: session
        )

        // Round-Trip 2: FPChangePassword (0x24) with UserAuthInfo = ID || ciphertext[144]
        let rt2Cmd = AFPCommandBuilder.changePasswordDHCAST128Stage2(
            uamName: uamName,
            username: username,
            contID: reply.id,
            encryptedPayload: encrypted
        )
        _ = try await transport.sendAFPCommand(rt2Cmd)
    }

    /// Login with DHX2 (Diffie-Hellman Exchange 2 with CAST-128-CBC and MD5 key derivation)
    private func loginDHX2(username: String, password: String, uamName: String) async throws {
        logger.debug("Attempting DHX2 login for '\(username)' with UAM '\(uamName)'")

        let useExtended = negotiatedVersion >= .afp30

        // Stage 1: Send username -> receive ID, g, len, p, Mb via kFPAuthContinue
        let stage1Cmd = AFPCommandBuilder.loginDHX2Stage1(
            afpVersion: negotiatedVersionString,
            uamName: uamName,
            username: username,
            useExtended: useExtended
        )

        let stage1Payload: Data
        do {
            _ = try await transport.sendAFPCommand(stage1Cmd)
            throw AFPError.authenticationFailed("DHX2 server answered stage 1 without authContinue")
        } catch let error as AFPError {
            if error.isAuthContinue, let payload = error.responsePayload {
                stage1Payload = payload
            } else {
                throw error
            }
        }

        let challenge = try DHX2Auth.parseStage1Reply(stage1Payload)
        var session = try DHX2Auth.createSession(from: challenge)
        defer { session.zeroFill() }

        // Stage 2: Send ID, Ma, CAST-128-CBC(K, C2SIV, clientNonce) -> receive ID2, encrypted (clientNonce+1 || serverNonce)
        let encryptedClientNonce = try DHX2Auth.encryptClientNonce(for: session)
        let stage2Cmd = AFPCommandBuilder.loginDHX2Stage2(
            contID: session.id,
            ma: session.ma,
            encryptedClientNonce: encryptedClientNonce
        )

        let stage2Payload: Data
        do {
            _ = try await transport.sendAFPCommand(stage2Cmd)
            throw AFPError.authenticationFailed("DHX2 server answered stage 2 without authContinue")
        } catch let error as AFPError {
            if error.isAuthContinue, let payload = error.responsePayload {
                stage2Payload = payload
            } else {
                throw error
            }
        }

        let (id2, serverNonce) = try DHX2Auth.processStage2Reply(stage2Payload, session: session)

        // Stage 3: Send ID2, CAST-128-CBC(K, C2SIV, serverNonce+1 || password[256])
        var passwordBytes = DHXConstants.encodePasswordBytes(password, useUTF8: useExtended)
        defer { passwordBytes.zeroFill() }

        let encryptedCredentials = try DHX2Auth.encryptCredentials(
            serverNonce: serverNonce,
            passwordBytes: passwordBytes,
            session: session
        )
        let stage3Cmd = AFPCommandBuilder.loginDHX2Stage3(
            contID: id2,
            encryptedCredentials: encryptedCredentials
        )

        _ = try await transport.sendAFPCommand(stage3Cmd)

        isLoggedIn = true
        logger.info("Logged in as '\(username)' (DHX2)")
    }

    /// Login with DHCAST128 (Diffie-Hellman Exchange with 128-bit prime and CAST-128-CBC)
    private func loginDHCAST128(username: String, password: String, uamName: String) async throws {
        logger.debug("Attempting DHCAST128 login for '\(username)' with UAM '\(uamName)'")

        let useExtended = negotiatedVersion >= .afp30
        var session = DHCAST128Auth.createSession()
        defer { session.zeroFill() }

        // Stage 1: Send username + 16-byte Ma -> receive ID, Mb, encrypted (serverNonce || serverSig)
        let stage1Cmd = AFPCommandBuilder.loginDHCAST128Stage1(
            afpVersion: negotiatedVersionString,
            uamName: uamName,
            username: username,
            ma: session.ma,
            useExtended: useExtended
        )

        let stage1Payload: Data
        do {
            _ = try await transport.sendAFPCommand(stage1Cmd)
            throw AFPError.authenticationFailed("DHCAST128 server answered stage 1 without authContinue")
        } catch let error as AFPError {
            if error.isAuthContinue, let payload = error.responsePayload {
                stage1Payload = payload
            } else {
                throw error
            }
        }

        let reply = try DHCAST128Auth.parseStage1Reply(stage1Payload)

        // Stage 2: Send ID, CAST-128-CBC(K, C2SIV, serverNonce+1 || password[64])
        var passwordBytes = DHXConstants.encodePasswordBytes(password, useUTF8: useExtended)
        defer { passwordBytes.zeroFill() }

        let encryptedCredentials = try DHCAST128Auth.encryptStage2Credentials(
            reply: reply,
            passwordBytes: passwordBytes,
            session: session
        )
        let stage2Cmd = AFPCommandBuilder.loginDHCAST128Stage2(
            contID: reply.id,
            encryptedCredentials: encryptedCredentials
        )

        _ = try await transport.sendAFPCommand(stage2Cmd)

        isLoggedIn = true
        logger.info("Logged in as '\(username)' (DHCAST128)")
    }

    /// Login with cleartext password (fallback for servers that only support cleartext)
    private func loginCleartext(username: String, password: String, uamName: String) async throws {
        logger.debug("Attempting cleartext login for '\(username)' with UAM '\(uamName)'")

        let cmd = AFPCommandBuilder.loginCleartext(
            afpVersion: negotiatedVersionString,
            uamName: uamName,
            username: username,
            password: password
        )

        // Also when the server then asks for a new password, which continues this login.
        sentPasswordUnencrypted = true
        _ = try await transport.sendAFPCommand(cmd)

        isLoggedIn = true
        logger.info("Logged in as '\(username)' (cleartext)")
    }

    /// Login with Randnum Exchange (challenge-response)
    private func loginRandNum(username: String, password: String, uamName: String) async throws {
        logger.debug("Attempting Randnum Exchange login for '\(username)' with UAM '\(uamName)'")

        // Stage 1: Send username, get challenge
        let stage1Cmd = AFPCommandBuilder.loginRandNumStage1(
            afpVersion: negotiatedVersionString,
            uamName: uamName,
            username: username
        )

        let challengeData: Data
        do {
            // Some servers return success with challenge in payload
            challengeData = try await transport.sendAFPCommand(stage1Cmd)
        } catch let error as AFPError {
            if error.isAuthContinue, let payload = error.responsePayload, payload.count >= 10 {
                // Expected - authContinue with challenge in payload
                challengeData = payload
            } else {
                throw error
            }
        }

        // The authContinue response format is: ID (2 bytes) + Random challenge (8 bytes)
        guard challengeData.count >= 10 else {
            throw AFPError.protocolError("Invalid Randnum challenge (got \(challengeData.count) bytes, need 10)")
        }

        // The 2-byte ID (echoed in FPLoginCont) and the 8-byte challenge
        let base = challengeData.startIndex
        let contID = UInt16(challengeData[base]) << 8 | UInt16(challengeData[base + 1])
        let challenge = Data(challengeData[(base + 2)..<(base + 10)])

        // Stage 2: Encrypt challenge with password and echo back server's contID
        let encryptedResponse = try RandNumAuth.encryptChallenge(
            challenge: challenge,
            password: password
        )

        let stage2Cmd = AFPCommandBuilder.loginRandNumStage2(encryptedChallenge: encryptedResponse, contID: contID)
        _ = try await transport.sendAFPCommand(stage2Cmd)

        isLoggedIn = true
        logger.info("Logged in as '\(username)' (Randnum Exchange)")
    }

    /// Login with 2-Way Randnum Exchange (mutual authentication)
    private func loginTwoWayRandNum(username: String, password: String, uamName: String) async throws {
        logger.debug("Attempting 2-Way Randnum Exchange login for '\(username)' with UAM '\(uamName)'")

        // Create session with our random challenge
        let session = RandNumAuth.TwoWaySession()

        // Stage 1: Send username, get server's challenge
        let stage1Cmd = AFPCommandBuilder.loginTwoWayRandNumStage1(
            afpVersion: negotiatedVersionString,
            uamName: uamName,
            username: username
        )

        let challengeData: Data
        do {
            challengeData = try await transport.sendAFPCommand(stage1Cmd)
        } catch let error as AFPError {
            if error.isAuthContinue, let payload = error.responsePayload, payload.count >= 10 {
                challengeData = payload
            } else {
                throw error
            }
        }

        // Response format: ID (2 bytes) + Server challenge (8 bytes)
        guard challengeData.count >= 10 else {
            throw AFPError.protocolError("Invalid 2-Way Randnum challenge (got \(challengeData.count) bytes, need 10)")
        }

        let base = challengeData.startIndex
        let contID = UInt16(challengeData[base]) << 8 | UInt16(challengeData[base + 1])
        let serverChallenge = Data(challengeData[(base + 2)..<(base + 10)])

        // Stage 2: Encrypt server's challenge + send our challenge
        // 2-Way Randnum uses shifted key (each byte << 1) per AFP 2.1 spec
        let encryptedServerChallenge = try RandNumAuth.encryptChallenge(
            challenge: serverChallenge,
            password: password,
            shiftKey: true
        )

        let stage2Cmd = AFPCommandBuilder.loginTwoWayRandNumStage2(
            encryptedServerChallenge: encryptedServerChallenge,
            clientChallenge: session.clientChallenge,
            contID: contID
        )

        let serverResponse: Data
        do {
            serverResponse = try await transport.sendAFPCommand(stage2Cmd)
        } catch let error as AFPError {
            if error.isAuthContinue, let payload = error.responsePayload {
                serverResponse = payload
            } else {
                throw error
            }
        }

        // Verify server's response (server should have encrypted our challenge)
        guard serverResponse.count >= 8 else {
            throw AFPError.protocolError("Invalid 2-Way Randnum server response (got \(serverResponse.count) bytes, need 8)")
        }

        let encryptedClientChallenge = Data(serverResponse.prefix(8))
        let verified = try RandNumAuth.verifyTwoWayResponse(
            serverResponse: encryptedClientChallenge,
            password: password,
            session: session
        )

        guard verified else {
            throw AFPError.authenticationFailed("Server failed mutual authentication")
        }

        isLoggedIn = true
        logger.info("Logged in as '\(username)' (2-Way Randnum Exchange)")
    }

    // MARK: - Raw commands

    /// Send one AFP command block and return the reply; a non-zero result
    /// code throws `AFPError.afpError` with the reply's payload.
    public func command(_ block: [UInt8]) async throws -> [UInt8] {
        [UInt8](try await transport.sendAFPCommand(Data(block)))
    }

    /// Send FPWrite's command block and its data (ASP WriteContinue).
    public func writeCommand(_ block: [UInt8], data: [UInt8]) async throws -> [UInt8] {
        guard !readOnly else { throw AFPError.readOnlyMode }
        return [UInt8](try await transport.sendAFPWrite(Data(block), writeData: Data(data)))
    }

    /// Log in with `method`, sending `user` and `password` verbatim (raw
    /// bytes, at most 8 of password). The UAM is spelled as the server
    /// advertised it when it did; otherwise the AFP 2.1 name is sent and the
    /// server's answer (BadUAM) comes back. A failed login leaves the
    /// session open and not logged in. Nothing here logs the password or
    /// anything derived from it; key material is zeroed after use.
    public func login(method: AFPLoginMethod, user: [UInt8], password: [UInt8]) async throws {
        // Naming cleartext is the permission that `reconnect` and `changePassword` look for.
        cleartextAllowed = method == .cleartext
        let uam = getMatchingUAM(method.uamName) ?? method.uamName
        let version = negotiatedVersionString
        switch method {
        case .guest:
            _ = try await command(AFPWire.login(version: version, uam: uam, user: nil, password: nil))
        case .cleartext:
            var block = AFPWire.login(version: version, uam: uam, user: user, password: password)
            defer { block.zeroFill() }
            _ = try await command(block)
        case .randnum, .twoWayRandnum:
            let twoWay = method == .twoWayRandnum
            let challenge: (id: UInt16, random: [UInt8])
            do {
                _ = try await command(AFPWire.login(version: version, uam: uam, user: user, password: nil))
                // Success without a challenge is not this UAM.
                throw AFPError.authenticationFailed("the server answered FPLogin without a challenge")
            } catch AFPError.afpError(let code, let payload) where code == AFPResultCode.authContinue.rawValue {
                challenge = try AFPWire.parseChallenge([UInt8](payload))
            }
            var key = AFPWire.desKey(password, shift: twoWay)
            var keyData = Data(key)
            defer {
                key.zeroFill()
                keyData.resetBytes(in: 0..<keyData.count)
            }
            let answer = [UInt8](try DESEncryptor.encrypt(Data(challenge.random), key: keyData))
            var clientRandom: [UInt8]? = nil
            if twoWay {
                var rng = SystemRandomNumberGenerator()
                clientRandom = (0..<8).map { _ in rng.next() }
            }
            let reply = try await command(AFPWire.loginCont(id: challenge.id, answer: answer, clientRandom: clientRandom))
            if let clientRandom {
                // 2-Way: the server proves it knows the password too.
                let expected = [UInt8](try DESEncryptor.encrypt(Data(clientRandom), key: keyData))
                guard reply.count >= 8, Array(reply.prefix(8)) == expected else {
                    // The server considers us logged in: undo that.
                    _ = try? await command(AFPWire.logout())
                    throw AFPError.authenticationFailed("the server did not prove it knows the password")
                }
            }
        case .dhcast128:
            var session = DHCAST128Auth.createSession()
            defer { session.zeroFill() }
            let stage1Block = negotiatedVersion >= .afp30
                ? AFPWire.loginExt(version: version, uam: uam, userUTF8: user, userAuthInfo: session.ma)
                : AFPWire.loginDHX(version: version, uam: uam, user: user, trailingAuthInfo: session.ma)
            let stage1Payload: Data
            do {
                _ = try await command(stage1Block)
                throw AFPError.authenticationFailed("the server answered DHCAST128 FPLogin without authContinue")
            } catch AFPError.afpError(let code, let payload) where code == AFPResultCode.authContinue.rawValue {
                stage1Payload = payload
            }
            let reply = try DHCAST128Auth.parseStage1Reply(stage1Payload)
            let encrypted = try DHCAST128Auth.encryptStage2Credentials(reply: reply, passwordBytes: password, session: session)
            _ = try await command(AFPWire.loginCont(id: reply.id, payload: encrypted))
        case .dhx2:
            let stage1Block = negotiatedVersion >= .afp30
                ? AFPWire.loginExt(version: version, uam: uam, userUTF8: user)
                : AFPWire.loginDHX(version: version, uam: uam, user: user)
            let stage1Payload: Data
            do {
                _ = try await command(stage1Block)
                throw AFPError.authenticationFailed("the server answered DHX2 FPLogin without authContinue")
            } catch AFPError.afpError(let code, let payload) where code == AFPResultCode.authContinue.rawValue {
                stage1Payload = payload
            }
            let challenge = try DHX2Auth.parseStage1Reply(stage1Payload)
            var session = try DHX2Auth.createSession(from: challenge)
            defer { session.zeroFill() }
            let encryptedClientNonce = try DHX2Auth.encryptClientNonce(for: session)
            let stage2Payload: Data
            do {
                _ = try await command(AFPWire.loginCont(id: session.id, payload: session.ma + encryptedClientNonce))
                throw AFPError.authenticationFailed("the server answered DHX2 stage 2 without authContinue")
            } catch AFPError.afpError(let code, let payload) where code == AFPResultCode.authContinue.rawValue {
                stage2Payload = payload
            }
            let (id2, serverNonce) = try DHX2Auth.processStage2Reply(stage2Payload, session: session)
            let encryptedCredentials = try DHX2Auth.encryptCredentials(
                serverNonce: serverNonce,
                passwordBytes: password,
                session: session
            )
            _ = try await command(AFPWire.loginCont(id: id2, payload: encryptedCredentials))
        }
        isLoggedIn = true
        logger.info("Logged in (\(method.uamName))")
        await fetchLoginMessageIfSupported()
    }

    // MARK: - Volume Operations

    /// Pathname wire type selected for the negotiated AFP version (`kFPUTF8Name` on AFP 3.0+,
    /// `kFPLongName` on AFP 1.1–2.x; *Apple Filing Protocol Reference*, "Pathname").
    private var preferredPathnameType: PathnameType {
        negotiatedVersion >= .afp30 ? .utf8Name : .longName
    }

    /// File parameter bitmap selected for `FPEnumerate*` / `FPGetFileDirParms` based on the
    /// negotiated AFP version (requesting UTF-8 names and 64-bit fork lengths on AFP 3.0+,
    /// plus FinderInfo and BackupDate on all versions).
    private var preferredFileBitmap: FileBitmap {
        if negotiatedVersion >= .afp30 {
            return [
                .attributes, .parentDirID, .creationDate, .modificationDate,
                .backupDate, .finderInfo, .nodeID,
                .extDataForkLength, .utf8Name, .extResourceForkLength,
            ]
        }
        return [
            .attributes, .parentDirID, .creationDate, .modificationDate,
            .backupDate, .finderInfo, .longName, .nodeID,
            .dataForkLength, .resourceForkLength,
        ]
    }

    /// Directory parameter bitmap selected for `FPEnumerate*` / `FPGetFileDirParms` based on
    /// the negotiated AFP version.
    private var preferredDirectoryBitmap: FileBitmap {
        if negotiatedVersion >= .afp30 {
            return [
                .attributes, .parentDirID, .creationDate, .modificationDate,
                .backupDate, .finderInfo, .nodeID, .offspringCount, .utf8Name,
            ]
        }
        return [
            .attributes, .parentDirID, .creationDate, .modificationDate,
            .backupDate, .finderInfo, .longName, .nodeID, .offspringCount,
        ]
    }

    /// Get list of available volumes
    public func getVolumes() async throws -> [(name: String, hasPassword: Bool)] {
        guard isLoggedIn else {
            throw AFPError.notConnected
        }

        let asked = Date()
        let cmd = AFPCommandBuilder.getServerParams()
        let response = try await transport.sendAFPCommand(cmd)
        let answered = Date()

        let result = try AFPCommandBuilder.parseServerParams(data: response, useUTF8: negotiatedVersion >= .afp30)
        #if !os(WASI)
        // The browser build knows no time zone but UTC, so it shows dates as the Mac's clock counts them.
        // One reading counts for the whole session: a file's date must not change while it is open.
        if serverClock == nil {
            serverClock = AFPServerClock(
                serverTime: result.serverTime, now: asked.addingTimeInterval(answered.timeIntervalSince(asked) / 2),
                machineType: machineType
            )
        }
        #endif
        return result.volumes
    }

    /// Open a volume by name
    public func openVolume(name: String, password: String? = nil) async throws -> UInt16 {
        guard isLoggedIn else {
            throw AFPError.notConnected
        }

        #if !os(WASI)
        // Listing the volumes reads the server's clock too. Without it, dates count as UTC.
        if serverClock == nil {
            do {
                _ = try await getVolumes()
            } catch {
                logger.debug("Could not read the server's clock: \(error)")
            }
        }
        #endif

        logger.info("Opening volume '\(name)'")

        // Use minimal bitmap for better compatibility with older servers
        let bitmap: VolumeBitmap = [.volumeID, .attributes, .name]
        let useUTF8 = negotiatedVersion >= .afp30
        logger.debug("Opening volume '\(name)' with password: \(password != nil)")

        let cmd = AFPCommandBuilder.openVolume(
            name: name,
            bitmap: bitmap,
            password: password,
            useUTF8: useUTF8
        )
        let response = try await transport.sendAFPCommand(cmd)

        let volumeInfo = try AFPCommandBuilder.parseOpenVolume(
            data: response,
            bitmap: bitmap,
            useUTF8: useUTF8
        )

        openVolumes[volumeInfo.volumeID] = volumeInfo

        logger.info("Opened volume '\(name)' (ID: \(volumeInfo.volumeID))")
        return volumeInfo.volumeID
    }

    /// Close an open volume
    public func closeVolume(_ volumeID: UInt16) async throws {
        guard openVolumes[volumeID] != nil else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }

        let cmd = AFPCommandBuilder.closeVolume(volumeID: volumeID)
        _ = try await transport.sendAFPCommand(cmd)

        openVolumes.removeValue(forKey: volumeID)
        logger.info("Closed volume \(volumeID)")
    }

    /// Get cached volume information
    public func getVolumeInfo(_ volumeID: UInt16) -> AFPVolumeInfo? {
        return openVolumes[volumeID]
    }

    /// Get fresh volume parameters from server (includes free/total bytes and AFP 2.2+ 64-bit sizes)
    public func getVolumeParams(_ volumeID: UInt16) async throws -> AFPVolumeInfo {
        guard openVolumes[volumeID] != nil else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }

        // Only request .extBytesFree/.extBytesTotal/.blockSize on AFP 2.2+ (AFP 2.0/2.1 servers reject bits 9..11 with kFPBitmapErr)
        var bitmap: VolumeBitmap = [
            .volumeID, .attributes,
            .creationDate, .modificationDate, .backupDate
        ]
        if negotiatedVersion >= .afp22 {
            bitmap.insert(.extBytesFree)
            bitmap.insert(.extBytesTotal)
            bitmap.insert(.blockSize)
        } else {
            bitmap.insert(.bytesFree)
            bitmap.insert(.bytesTotal)
        }

        let cmd = AFPCommandBuilder.getVolumeParams(volumeID: volumeID, bitmap: bitmap)
        let response = try await transport.sendAFPCommand(cmd)

        var info = try AFPCommandBuilder.parseOpenVolume(
            data: response, bitmap: bitmap, useUTF8: negotiatedVersion >= .afp30)
        info.creationDate = info.creationDate.map(date(fromServer:))
        info.modificationDate = info.modificationDate.map(date(fromServer:))
        info.backupDate = info.backupDate.map(date(fromServer:))
        return info
    }

    /// Flush buffered writes and metadata for an open volume (`FPFlush`, `0x0A`;
    /// *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-77).
    public func flushVolume(_ volumeID: UInt16) async throws {
        let cmd = AFPCommandBuilder.flush(volumeID: volumeID)
        _ = try await transport.sendAFPCommand(cmd)
    }

    /// Durably commit directory metadata to stable storage (`FPSyncDir`, `0x4E`, AFP 3.2+;
    /// *Apple Filing Protocol Reference*). Gracefully falls back to `FPFlush` when the server
    /// negotiated `< AFP 3.2` or returns `kFPCallNotSupported (-5024)`.
    public func syncDirectory(volumeID: UInt16, directoryID: UInt32) async throws {
        if negotiatedVersion >= .afp32 {
            let cmd = AFPCommandBuilder.syncDir(volumeID: volumeID, directoryID: directoryID)
            do {
                _ = try await transport.sendAFPCommand(cmd)
                return
            } catch AFPError.afpError(let code, _) where code == AFPResultCode.callNotSupported.rawValue {
                // Fall back to FPFlush on AFP 3.2 servers that do not implement FPSyncDir.
            }
        }
        try await flushVolume(volumeID)
    }

    // MARK: - Directory Operations

    /// Enumerate directory contents (handles pagination automatically).
    ///
    /// Uses `FPEnumerateExt2` (`0x44`) on AFP 3.1+, `FPEnumerateExt` (`0x42`) on AFP 3.0, and
    /// classic `FPEnumerate` (`0x09`) on AFP 1.1–2.2 so UTF-8 names (>31 chars, Unicode) and
    /// 64-bit fork lengths round-trip losslessly against modern Mac OS X / Netatalk servers.
    public func enumerate(
        volumeID: UInt16,
        directoryID: UInt32,
        path: String = "",
        startIndex: UInt16 = 1
    ) async throws -> [AFPFileInfo] {
        let fileBitmap = preferredFileBitmap
        let dirBitmap = preferredDirectoryBitmap
        let pathType = preferredPathnameType
        let reqCount: UInt16 = 100
        var allItems: [AFPFileInfo] = []
        // Counts the names too: they can have 64 KB each in AFP 3.
        var limit = AFPTreeLimit()

        if negotiatedVersion >= .afp31 {
            // AFP 3.1+: FPEnumerateExt2 with 32-bit StartIndex and 2-byte StructSize entries.
            // The index is 32 bits wide, so only `limit` stops a server that never ends the list.
            var currentIndex = Int32(startIndex)
            while true {
                let cmd = try AFPCommandBuilder.enumerateExt2(
                    volumeID: volumeID,
                    directoryID: directoryID,
                    fileBitmap: fileBitmap,
                    directoryBitmap: dirBitmap,
                    reqCount: reqCount,
                    startIndex: currentIndex,
                    maxReplySize: 65_536,
                    path: path,
                    pathType: pathType
                )
                do {
                    let response = try await transport.sendAFPCommand(cmd)
                    var items = try parseEnumerateExtResponse(response)
                    if items.isEmpty { break }
                    for i in items.indices where items[i].parentDirectoryID == 0 {
                        items[i].parentDirectoryID = directoryID
                    }
                    try limit.count(listed: items)
                    allItems.append(contentsOf: items)
                    let (nextIndex, overflow) = currentIndex.addingReportingOverflow(Int32(items.count))
                    if overflow { break }
                    currentIndex = nextIndex
                } catch let error as AFPError {
                    if case .afpError(let code, _) = error,
                       code == AFPResultCode.objectNotFound.rawValue {
                        break
                    }
                    throw error
                }
            }
            return allItems
        }

        if negotiatedVersion >= .afp30 {
            // AFP 3.0: FPEnumerateExt with 16-bit StartIndex and 2-byte StructSize entries.
            var currentIndex = startIndex
            while allItems.count < Int(UInt16.max) {
                let cmd = try AFPCommandBuilder.enumerateExt(
                    volumeID: volumeID,
                    directoryID: directoryID,
                    fileBitmap: fileBitmap,
                    directoryBitmap: dirBitmap,
                    reqCount: reqCount,
                    startIndex: currentIndex,
                    maxReplySize: AFPConstants.enumerateMaxReplySize,
                    path: path,
                    pathType: pathType
                )
                do {
                    let response = try await transport.sendAFPCommand(cmd)
                    var items = try parseEnumerateExtResponse(response)
                    if items.isEmpty { break }
                    for i in items.indices where items[i].parentDirectoryID == 0 {
                        items[i].parentDirectoryID = directoryID
                    }
                    try limit.count(listed: items)
                    allItems.append(contentsOf: items)
                    guard let count16 = UInt16(exactly: items.count) else { break }
                    let (nextIndex, overflow) = currentIndex.addingReportingOverflow(count16)
                    if overflow { break }
                    currentIndex = nextIndex
                } catch let error as AFPError {
                    if case .afpError(let code, _) = error,
                       code == AFPResultCode.objectNotFound.rawValue {
                        break
                    }
                    throw error
                }
            }
            return allItems
        }

        // AFP 1.1–2.2: Classic FPEnumerate with 1-byte entry length.
        var currentIndex = startIndex

        // Over AppleTalk/ASP, cap MaxReplySize to the ASP reply quantum (4624 B = 8 × 578 B,
        // Inside AppleTalk, 2nd Ed., Ch. 11 p. 11-11 & Ch. 13 pp. 13-73–13-74) for strict
        // AFP 2.0/2.1 ASP servers (e.g., Apple A/UX 3.1.1 / AppleShare 3.x afpd).
        let maxReplySize: UInt16 = transportKind == .appleTalk
            ? AFPConstants.aspEnumerateMaxReplySize
            : AFPConstants.enumerateMaxReplySize
        while allItems.count < Int(UInt16.max) {
            let cmd = try AFPCommandBuilder.enumerate(
                volumeID: volumeID,
                directoryID: directoryID,
                fileBitmap: fileBitmap,
                directoryBitmap: dirBitmap,
                reqCount: reqCount,
                startIndex: currentIndex,
                maxReplySize: maxReplySize,
                path: path,
                pathType: pathType
            )

            do {
                let response = try await transport.sendAFPCommand(cmd)
                var items = try parseEnumerateResponse(response, fileBitmap: fileBitmap, dirBitmap: dirBitmap)

                // No more items - we're done
                if items.isEmpty {
                    break
                }

                // Set the parent directory ID for each item if server omitted it
                for i in items.indices where items[i].parentDirectoryID == 0 {
                    items[i].parentDirectoryID = directoryID
                }

                try limit.count(listed: items)
                allItems.append(contentsOf: items)

                // Guard against UInt16 wrap-around in huge directories
                guard let count16 = UInt16(exactly: items.count) else {
                    break
                }
                let (nextIndex, overflow) = currentIndex.addingReportingOverflow(count16)
                if overflow {
                    break
                }
                currentIndex = nextIndex
            } catch let error as AFPError {
                // Only objectNotFound (-5018) signals end-of-enumeration; propagate all real errors
                if case .afpError(let code, _) = error,
                   code == AFPResultCode.objectNotFound.rawValue {
                    logger.debug("enumerate: objectNotFound at index \(currentIndex), done")
                    break
                }
                throw error
            }
        }

        return allItems
    }

    /// Get file or directory parameters
    public func getFileDirParams(
        volumeID: UInt16,
        directoryID: UInt32,
        path: String
    ) async throws -> AFPFileInfo {
        let fileBitmap = preferredFileBitmap
        let dirBitmap = preferredDirectoryBitmap
        let cmd = try AFPCommandBuilder.getFileDirParams(
            volumeID: volumeID,
            directoryID: directoryID,
            fileBitmap: fileBitmap,
            directoryBitmap: dirBitmap,
            path: path,
            pathType: preferredPathnameType
        )

        let response = try await transport.sendAFPCommand(cmd)
        return try parseFileDirParams(response, fileBitmap: fileBitmap, dirBitmap: dirBitmap)
    }

    /// Set file or directory parameters (e.g., FinderInfo, timestamps)
    /// At least one parameter must be provided.
    public func setFileDirParams(
        volumeID: UInt16,
        directoryID: UInt32,
        path: String,
        finderInfo: FinderInfo? = nil,
        creationDate: Date? = nil,
        modificationDate: Date? = nil,
        backupDate: Date? = nil
    ) async throws {
        guard !readOnly else { throw AFPError.readOnlyMode }

        // Build bitmap from provided parameters
        var bitmap: FileBitmap = []
        if finderInfo != nil { bitmap.insert(.finderInfo) }
        if creationDate != nil { bitmap.insert(.creationDate) }
        if modificationDate != nil { bitmap.insert(.modificationDate) }
        if backupDate != nil { bitmap.insert(.backupDate) }

        guard !bitmap.isEmpty else {
            logger.warning("setFileDirParams called with no parameters for '\(path)'")
            return
        }

        let cmd = try AFPCommandBuilder.setFileDirParams(
            volumeID: volumeID,
            directoryID: directoryID,
            path: path,
            bitmap: bitmap,
            creationDate: creationDate.map(serverDate(from:)),
            modificationDate: modificationDate.map(serverDate(from:)),
            backupDate: backupDate.map(serverDate(from:)),
            finderInfo: finderInfo?.data,
            pathType: preferredPathnameType
        )

        _ = try await transport.sendAFPCommand(cmd)
        logger.debug("Set parameters (bitmap=\(bitmap.rawValue)) for '\(path)'")
    }

    /// Set or clear file/directory attribute bits (e.g. writeInhibit/Locked, invisible)
    /// using FPSetFileParms (for files) or FPSetDirParms (for directories).
    public func setAttributes(
        volumeID: UInt16,
        directoryID: UInt32,
        path: String,
        isDirectory: Bool,
        attributes: AFPFileInfo.FileAttributes,
        set: Bool
    ) async throws {
        guard !readOnly else { throw AFPError.readOnlyMode }

        let cmd = try AFPCommandBuilder.setAttributes(
            volumeID: volumeID,
            directoryID: directoryID,
            path: path,
            isDirectory: isDirectory,
            attributes: attributes,
            set: set,
            pathType: preferredPathnameType
        )

        _ = try await transport.sendAFPCommand(cmd)
        logger.debug("\(set ? "Set" : "Cleared") attributes (0x\(String(attributes.rawValue, radix: 16))) for '\(path)'")
    }

    /// Create a directory
    public func createDirectory(
        volumeID: UInt16,
        directoryID: UInt32,
        name: String
    ) async throws -> UInt32 {
        guard !readOnly else { throw AFPError.readOnlyMode }

        let cmd = try AFPCommandBuilder.createDirectory(
            volumeID: volumeID,
            directoryID: directoryID,
            name: name,
            pathType: preferredPathnameType
        )

        let response = try await transport.sendAFPCommand(cmd)

        // Response is just the new directory ID
        guard response.count >= 4 else {
            throw AFPError.protocolError("Invalid CreateDir response")
        }
        return response.readUInt32(at: 0)
    }

    // MARK: - File Operations

    /// Create a new file
    /// The largest block of write data this connection will carry in one
    /// request, decided by the transport and the server it is talking to.
    public var maximumWriteSize: Int {
        get async { await transport.maximumWriteSize }
    }

    public func createFile(
        volumeID: UInt16,
        directoryID: UInt32,
        name: String,
        hardCreate: Bool = false
    ) async throws {
        guard !readOnly else { throw AFPError.readOnlyMode }

        let cmd = try AFPCommandBuilder.createFile(
            volumeID: volumeID,
            directoryID: directoryID,
            name: name,
            softCreate: !hardCreate,
            pathType: preferredPathnameType
        )

        _ = try await transport.sendAFPCommand(cmd)
        logger.debug("Created file '\(name)' (hardCreate=\(hardCreate))")
    }

    /// Delete a file or empty directory
    public func delete(
        volumeID: UInt16,
        directoryID: UInt32,
        path: String
    ) async throws {
        guard !readOnly else { throw AFPError.readOnlyMode }

        let cmd = try AFPCommandBuilder.delete(
            volumeID: volumeID,
            directoryID: directoryID,
            path: path,
            pathType: preferredPathnameType
        )

        _ = try await transport.sendAFPCommand(cmd)
        logger.debug("Deleted '\(path)'")
    }

    /// Rename a file or directory
    public func rename(
        volumeID: UInt16,
        directoryID: UInt32,
        oldPath: String,
        newName: String
    ) async throws {
        guard !readOnly else { throw AFPError.readOnlyMode }

        let cmd = try AFPCommandBuilder.rename(
            volumeID: volumeID,
            directoryID: directoryID,
            oldPath: oldPath,
            newName: newName,
            pathType: preferredPathnameType
        )

        _ = try await transport.sendAFPCommand(cmd)
        logger.debug("Renamed '\(oldPath)' to '\(newName)'")
    }

    /// Move and/or rename a file or directory atomically on the server (FPMoveAndRename)
    public func moveAndRename(
        volumeID: UInt16,
        sourceDirectoryID: UInt32,
        destDirectoryID: UInt32,
        sourcePath: String,
        destPath: String = "",
        newName: String
    ) async throws {
        guard !readOnly else { throw AFPError.readOnlyMode }

        let cmd = try AFPCommandBuilder.moveAndRename(
            volumeID: volumeID,
            sourceDirectoryID: sourceDirectoryID,
            destDirectoryID: destDirectoryID,
            sourcePath: sourcePath,
            destPath: destPath,
            newName: newName,
            pathType: preferredPathnameType
        )

        _ = try await transport.sendAFPCommand(cmd)
        logger.debug("Moved '\(sourcePath)' (dir \(sourceDirectoryID)) -> '\(newName)' (dir \(destDirectoryID))")
    }

    // MARK: - Fork Operations

    /// Open a fork for reading/writing. When the calling task is cancelled meanwhile, the fork is closed
    /// again and this throws `CancellationError`.
    public func openFork(
        volumeID: UInt16,
        directoryID: UInt32,
        path: String,
        resourceFork: Bool = false,
        accessMode: ForkAccessMode = .readOnly
    ) async throws -> UInt16 {
        // Block write access in read-only mode
        if readOnly && accessMode != .readOnly && accessMode != .read {
            throw AFPError.readOnlyMode
        }

        let cmd = try AFPCommandBuilder.openFork(
            volumeID: volumeID,
            directoryID: directoryID,
            path: path,
            resourceFork: resourceFork,
            accessMode: accessMode,
            pathType: preferredPathnameType
        )

        try Task.checkCancellation()
        // In a task of its own: once the request is out, only the reply names the fork to close.
        let response = try await Task { [transport] in try await transport.sendAFPCommand(cmd) }.value
        let result = try AFPCommandBuilder.parseOpenFork(data: response)
        if Task.isCancelled {
            try? await closeFork(result.forkRefNum)
            throw CancellationError()
        }

        openForks[result.forkRefNum] = OpenForkInfo(
            volumeID: volumeID,
            directoryID: directoryID,
            name: path,
            isResourceFork: resourceFork,
            accessMode: accessMode
        )

        logger.debug(
            "Opened \(resourceFork ? "resource" : "data") fork of '\(path)' (ref: \(result.forkRefNum))"
        )
        return result.forkRefNum
    }

    /// Close an open fork (`FPCloseFork`, *Inside AppleTalk, 2nd Ed.*, Ch. 13).
    ///
    /// Sent even when the calling task is cancelled: callers close forks while they clean up, and a
    /// fork that stays open keeps the file busy (`kFPFileBusy`, -5010) until the session ends.
    public func closeFork(_ forkRefNum: UInt16) async throws {
        let cmd = AFPCommandBuilder.closeFork(forkRefNum: forkRefNum)
        _ = try await Task { [transport] in try await transport.sendAFPCommand(cmd) }.value

        openForks.removeValue(forKey: forkRefNum)
        logger.debug("Closed fork \(forkRefNum)")
    }

    /// Query the current byte length of an open fork via `FPGetForkParms` (`0x0E`;
    /// *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-89; *Apple Filing Protocol Reference* AFP 3.0+).
    public func getForkLength(_ forkRefNum: UInt16, resourceFork: Bool? = nil) async throws -> Int64 {
        let isResourceFork = resourceFork ?? openForks[forkRefNum]?.isResourceFork ?? false
        let bitmap: FileBitmap
        if negotiatedVersion >= .afp30 {
            bitmap = isResourceFork ? .extResourceForkLength : .extDataForkLength
        } else {
            bitmap = isResourceFork ? .resourceForkLength : .dataForkLength
        }
        let cmd = AFPCommandBuilder.getForkParams(forkRefNum: forkRefNum, bitmap: bitmap)
        let response = try await transport.sendAFPCommand(cmd)
        return try AFPCommandBuilder.parseGetForkLength(data: response)
    }

    /// Read data from an open fork using 64-bit `FPReadExt` (`0x3C`) on AFP 3.0+ or
    /// 32-bit `FPRead` (`0x1B`) on AFP 1.1–2.2, automatically chunking large reads.
    public func readExt(forkRefNum: UInt16, offset: Int64, length: Int32) async throws -> Data {
        guard offset >= 0 else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }
        guard length > 0 else { return Data() }

        guard negotiatedVersion >= .afp30 else {
            guard let offset32 = Int32(exactly: offset) else {
                throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
            }
            return try await read(forkRefNum: forkRefNum, offset: offset32, length: length)
        }

        var result = Data()
        var currentOffset = offset
        // Offsets are signed 64-bit numbers, so no fork goes further. The offset can come from a client
        // of a bridged volume.
        let (end, overflow) = offset.addingReportingOverflow(Int64(length))
        let endOffset = overflow ? Int64.max : end

        while currentOffset < endOffset {
            let remaining = endOffset - currentOffset
            let cmd = AFPCommandBuilder.readExt(
                forkRefNum: forkRefNum,
                offset: currentOffset,
                length: remaining
            )

            let chunk: Data
            do {
                chunk = try await transport.sendAFPCommand(cmd)
            } catch AFPError.afpError(let code, let payload) {
                if code == AFPResultCode.eofErr.rawValue {
                    result.append(payload.prefix(Int(remaining)))
                    break
                }
                throw AFPError.afpError(code: code, payload: payload)
            }

            if chunk.isEmpty {
                break
            }

            let taken = chunk.prefix(Int(remaining))
            result.append(taken)
            currentOffset += Int64(taken.count)
        }

        return result
    }

    /// Write data to an open fork using 64-bit `FPWriteExt` (`0x3D`) on AFP 3.0+ or
    /// 32-bit `FPWrite` (`0x21`) on AFP 1.1–2.2, chunking writes to `maximumWriteSize`.
    public func writeExt(forkRefNum: UInt16, offset: Int64, data: Data) async throws -> Int64 {
        guard !readOnly else { throw AFPError.readOnlyMode }
        guard offset >= 0 else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }
        guard !data.isEmpty else { return offset }
        guard !offset.addingReportingOverflow(Int64(data.count)).overflow else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }

        let maxChunk = max(1, await transport.maximumWriteSize)
        var currentOffset = offset
        var cursor = data.startIndex

        while cursor < data.endIndex {
            let end = data.index(cursor, offsetBy: min(maxChunk, data.distance(from: cursor, to: data.endIndex)))
            let slice = Data(data[cursor..<end])

            if negotiatedVersion >= .afp30 {
                let cmd = AFPCommandBuilder.writeExt(
                    forkRefNum: forkRefNum,
                    offset: currentOffset,
                    length: Int64(slice.count)
                )
                let response = try await transport.sendAFPWrite(cmd, writeData: slice)
                if response.count >= 8 {
                    let hi = UInt64(response.readUInt32(at: 0)) << 32
                    let lo = UInt64(response.readUInt32(at: 4))
                    let lastWritten = Int64(bitPattern: hi | lo)
                    // LastWritten is the byte after the last one written. A server that took
                    // less than it was sent gets the rest again; one that took nothing, or
                    // claims more than it was sent, has failed.
                    // Compared first: the value is the server's, and subtracting from it could overflow.
                    guard lastWritten > currentOffset, lastWritten - currentOffset <= Int64(slice.count) else {
                        throw AFPError.afpError(code: AFPResultCode.miscErr.rawValue)
                    }
                    currentOffset = lastWritten
                } else {
                    currentOffset += Int64(slice.count)
                }
            } else {
                guard let off32 = Int32(exactly: currentOffset) else {
                    throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
                }
                let lastWritten = try await write(forkRefNum: forkRefNum, offset: off32, data: slice)
                let written = Int64(lastWritten) - currentOffset
                guard written > 0, written <= Int64(slice.count) else {
                    throw AFPError.afpError(code: AFPResultCode.miscErr.rawValue)
                }
                currentOffset += written
            }
            cursor = data.index(data.startIndex, offsetBy: Int(currentOffset - offset))
        }

        return currentOffset
    }

    /// Read data from an open fork
    /// Automatically chunks large reads that exceed transport limits (e.g., ATP's ~4600 byte limit)
    public func read(forkRefNum: UInt16, offset: Int32, length: Int32) async throws -> Data {
        guard offset >= 0 else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }
        guard length > 0 else { return Data() }

        var result = Data()
        var currentOffset = Int64(offset)
        // A range past Int32.max is cut there (AFP 2.x offsets are 32-bit).
        let endOffset = min(Int64(Int32.max), Int64(offset) + Int64(length))

        while currentOffset < endOffset {
            let remaining = Int32(min(Int64(Int32.max), endOffset - currentOffset))
            let cmd = AFPCommandBuilder.read(
                forkRefNum: forkRefNum,
                offset: Int32(currentOffset),
                length: remaining
            )

            let chunk: Data
            do {
                chunk = try await transport.sendAFPCommand(cmd)
            } catch AFPError.afpError(let code, let payload) {
                // AFP error -5009 (afpEofError) means EOF reached but payload contains valid data
                if code == -5009 {
                    result.append(payload.prefix(Int(remaining)))
                    break  // EOF reached, we're done
                }
                throw AFPError.afpError(code: code, payload: payload)
            }

            if chunk.isEmpty {
                break  // No more data
            }

            // Never more than was asked for, so the offset cannot overflow.
            let taken = chunk.prefix(Int(remaining))
            result.append(taken)
            currentOffset += Int64(taken.count)
        }

        return result
    }

    /// Write data to an open fork
    public func write(forkRefNum: UInt16, offset: Int32, data: Data) async throws -> Int32 {
        guard !readOnly else { throw AFPError.readOnlyMode }
        guard offset >= 0 else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }
        guard !data.isEmpty else { return offset }
        guard let writeLen = Int32(exactly: data.count),
              Int64(offset) + Int64(writeLen) <= Int64(Int32.max) else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }

        let cmd = AFPCommandBuilder.write(
            forkRefNum: forkRefNum,
            offset: offset,
            length: writeLen
        )

        // Use DSI write command which sends command + data
        let response = try await transport.sendAFPWrite(cmd, writeData: data)

        // Response contains the last written offset
        guard response.count >= 4 else {
            return offset + writeLen
        }
        return Int32(bitPattern: response.readUInt32(at: 0))
    }

    /// Flush fork to disk
    public func flushFork(_ forkRefNum: UInt16) async throws {
        let cmd = AFPCommandBuilder.flushFork(forkRefNum: forkRefNum)
        _ = try await transport.sendAFPCommand(cmd)
    }

    /// Durably commit an open fork to stable storage (`FPSyncFork`, `0x4F`, AFP 3.2+;
    /// *Apple Filing Protocol Reference*). Gracefully falls back to `FPFlushFork` when the
    /// server negotiated `< AFP 3.2` or returns `kFPCallNotSupported (-5024)`.
    public func syncFork(_ forkRefNum: UInt16) async throws {
        if negotiatedVersion >= .afp32 {
            let cmd = AFPCommandBuilder.syncFork(forkRefNum: forkRefNum)
            do {
                _ = try await transport.sendAFPCommand(cmd)
                return
            } catch AFPError.afpError(let code, _) where code == AFPResultCode.callNotSupported.rawValue {
                // Fall back to FPFlushFork on AFP 3.2 servers that do not implement FPSyncFork.
            }
        }
        try await flushFork(forkRefNum)
    }

    /// Set fork parameters (e.g., fork length for truncation).
    /// Automatically selects the resource fork bitmap (0x0400/0x4000) when `forkRefNum` was opened as a resource fork.
    public func setForkParams(_ forkRefNum: UInt16, length: Int64, resourceFork: Bool? = nil) async throws {
        guard !readOnly else { throw AFPError.readOnlyMode }
        guard length >= 0 else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }
        let isResourceFork = resourceFork ?? openForks[forkRefNum]?.isResourceFork ?? false
        let cmd = AFPCommandBuilder.setForkParams(
            forkRefNum: forkRefNum,
            dataForkLength: length,
            resourceFork: isResourceFork
        )
        _ = try await transport.sendAFPCommand(cmd)
    }

    // MARK: - Desktop Database Operations

    /// Open a volume's desktop database
    /// Returns a DTRefNum for use with getIcon, getIconInfo, and closeDT
    public func openDT(volumeID: UInt16) async throws -> UInt16 {
        let cmd = AFPCommandBuilder.openDT(volumeID: volumeID)
        let response = try await transport.sendAFPCommand(cmd)
        let dtRefNum = try AFPCommandBuilder.parseOpenDT(data: response)
        logger.debug("Opened desktop database for volume \(volumeID), dtRefNum=\(dtRefNum)")
        return dtRefNum
    }

    /// Close a desktop database
    public func closeDT(dtRefNum: UInt16) async throws {
        let cmd = AFPCommandBuilder.closeDT(dtRefNum: dtRefNum)
        _ = try await transport.sendAFPCommand(cmd)
        logger.debug("Closed desktop database \(dtRefNum)")
    }

    /// Get icon data by creator/type/iconType from the desktop database
    /// - Parameters:
    ///   - dtRefNum: Desktop database reference from openDT
    ///   - creator: File creator code (e.g., 'ttxt' for SimpleText)
    ///   - fileType: File type code (e.g., 'TEXT')
    ///   - iconType: Icon type (1=ICN#, 2=icl4, 3=icl8, 4=ics#, 5=ics4, 6=ics8)
    /// - Returns: Raw icon bitmap data, or nil if icon not found
    public func getIcon(
        dtRefNum: UInt16,
        creator: Utilities.FourCharCode,
        fileType: Utilities.FourCharCode,
        iconType: UInt8
    ) async throws -> Data? {
        // Determine expected size based on icon type
        let expectedSize: UInt16
        switch iconType {
        case 1: expectedSize = 256   // ICN# (32x32 1-bit + mask)
        case 2: expectedSize = 512   // icl4 (32x32 4-bit)
        case 3: expectedSize = 1024  // icl8 (32x32 8-bit)
        case 4: expectedSize = 64    // ics# (16x16 1-bit + mask)
        case 5: expectedSize = 128   // ics4 (16x16 4-bit)
        case 6: expectedSize = 256   // ics8 (16x16 8-bit)
        default: expectedSize = 1024 // Default to largest
        }

        let cmd = AFPCommandBuilder.getIcon(
            dtRefNum: dtRefNum,
            creator: creator,
            fileType: fileType,
            iconType: iconType,
            length: expectedSize
        )

        do {
            let response = try await transport.sendAFPCommand(cmd)
            let iconData = try AFPCommandBuilder.parseGetIcon(data: response)
            logger.debug("Got \(iconData.count) bytes of icon data for \(creator.stringValue)/\(fileType.stringValue) type \(iconType)")
            return iconData
        } catch AFPError.afpError(let code, _) {
            // ItemNotFound (-5012) means no icon registered for this type/creator
            if code == AFPResultCode.itemNotFound.rawValue {
                return nil
            }
            throw AFPError.afpError(code: code)
        }
    }

    /// Enumerate icons registered for a creator in the desktop database
    /// - Parameters:
    ///   - dtRefNum: Desktop database reference from openDT
    ///   - creator: Creator code to enumerate icons for
    /// - Returns: Array of icon info for all types registered for this creator
    public func getIconInfos(dtRefNum: UInt16, creator: Utilities.FourCharCode) async throws -> [AFPCommandBuilder.IconInfo] {
        var infos: [AFPCommandBuilder.IconInfo] = []
        var index: UInt16 = 1

        while true {
            let cmd = AFPCommandBuilder.getIconInfo(
                dtRefNum: dtRefNum,
                creator: creator,
                iconIndex: index
            )

            do {
                let response = try await transport.sendAFPCommand(cmd)
                let info = try AFPCommandBuilder.parseGetIconInfo(data: response)
                infos.append(info)
                guard index < UInt16.max else { break }
                index += 1
            } catch AFPError.afpError(let code, _) {
                // ItemNotFound means we've enumerated all icons
                if code == AFPResultCode.itemNotFound.rawValue {
                    break
                }
                throw AFPError.afpError(code: code)
            }
        }

        logger.debug("Found \(infos.count) icon registrations for creator \(creator.stringValue)")
        return infos
    }

    /// Add or replace an icon bitmap in the desktop database (`FPAddIcon`, `0xC0`).
    ///
    /// Spec: *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-53–13-54; verified against
    /// `ASIP 6.2.0 AddIcon @ 10079a28` (`1 <= bitmap.count <= 1024`).
    public func addIcon(
        dtRefNum: UInt16,
        creator: Utilities.FourCharCode,
        fileType: Utilities.FourCharCode,
        iconType: UInt8,
        iconTag: UInt32,
        bitmap: Data
    ) async throws {
        guard !readOnly else { throw AFPError.readOnlyMode }
        guard !bitmap.isEmpty else {
            throw AFPError.afpError(code: AFPResultCode.iconTypeErr.rawValue)
        }
        guard bitmap.count <= 1024 else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }
        let cmd = AFPCommandBuilder.addIcon(
            dtRefNum: dtRefNum,
            creator: creator,
            fileType: fileType,
            iconType: iconType,
            iconTag: iconTag,
            bitmapSize: UInt16(bitmap.count)
        )
        _ = try await transport.sendAFPWrite(cmd, writeData: bitmap)
    }

    /// Register an application mapping in the desktop database (`FPAddAPPL`, `0x35`).
    ///
    /// Spec: *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-51–13-52.
    public func addAPPL(
        dtRefNum: UInt16,
        directoryID: UInt32,
        creator: Utilities.FourCharCode,
        applTag: UInt32 = 0,
        path: String
    ) async throws {
        guard !readOnly else { throw AFPError.readOnlyMode }
        let cmd = try AFPCommandBuilder.addAPPL(
            dtRefNum: dtRefNum,
            directoryID: directoryID,
            creator: creator,
            applTag: applTag,
            path: path
        )
        _ = try await transport.sendAFPCommand(cmd)
    }

    /// Remove an application mapping from the desktop database (`FPRemoveAPPL`, `0x36`).
    ///
    /// Spec: *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-128–13-129.
    public func removeAPPL(
        dtRefNum: UInt16,
        directoryID: UInt32,
        creator: Utilities.FourCharCode,
        path: String
    ) async throws {
        guard !readOnly else { throw AFPError.readOnlyMode }
        let cmd = try AFPCommandBuilder.removeAPPL(
            dtRefNum: dtRefNum,
            directoryID: directoryID,
            creator: creator,
            path: path
        )
        _ = try await transport.sendAFPCommand(cmd)
    }

    /// Retrieve an application mapping from the desktop database (`FPGetAPPL`, `0x37`).
    ///
    /// Spec: *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-79–13-80; `ASIP 6.2.0 GetAPPL @ 1007d6fc`.
    /// Pass `index: 0` for the first/most-recent APPL mapping, or `1...N` to enumerate.
    /// Returns `nil` when `kFPItemNotFound (-5012)` indicates no mapping exists at `index`.
    public func getAPPL(
        dtRefNum: UInt16,
        creator: Utilities.FourCharCode,
        index: UInt16 = 0
    ) async throws -> (tag: UInt32, file: AFPFileInfo)? {
        let bitmap: FileBitmap = .classicFile
        let cmd = AFPCommandBuilder.getAPPL(
            dtRefNum: dtRefNum,
            creator: creator,
            applIndex: index,
            bitmap: bitmap
        )
        do {
            let response = try await transport.sendAFPCommand(cmd)
            guard response.count >= 6 else {
                throw AFPError.protocolError("Invalid FPGetAPPL reply (\(response.count) bytes, need at least 6)")
            }
            let returnedBitmap = FileBitmap(rawValue: response.readUInt16(at: 0))
            let tag = response.readUInt32(at: 2)
            // Construct a synthetic file-entry buffer prefixed with FileDirFlag = 0x00 so parseFileInfo
            // reuses the canonical AFP file-parameter decoder with offsets relative to offset 6.
            var entryBuf = Data([0x00])
            entryBuf.append(response.dropFirst(6))
            let info = try entryBuf.withParserSpan { span in
                try parseFileInfo(
                    input: &span,
                    bitmap: returnedBitmap,
                    isDirectory: false,
                    hasPadByte: false,
                    baseOffset: 0
                )
            }
            return (tag: tag, file: info)
        } catch AFPError.afpError(let code, _) where code == AFPResultCode.itemNotFound.rawValue {
            return nil
        }
    }

    /// Store a Finder comment in the desktop database (`FPAddComment`, `0x38`, max 199 bytes MacRoman).
    ///
    /// Spec: *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-52–13-53; `ASIP 6.2.0 AddComment @ 100792b8`.
    public func addComment(
        dtRefNum: UInt16,
        directoryID: UInt32,
        path: String,
        comment: String
    ) async throws {
        guard !readOnly else { throw AFPError.readOnlyMode }
        let cmd = try AFPCommandBuilder.addComment(
            dtRefNum: dtRefNum,
            directoryID: directoryID,
            path: path,
            comment: comment
        )
        _ = try await transport.sendAFPCommand(cmd)
    }

    /// Remove a Finder comment from the desktop database (`FPRemoveComment`, `0x39`).
    ///
    /// Spec: *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-129–13-130.
    public func removeComment(
        dtRefNum: UInt16,
        directoryID: UInt32,
        path: String
    ) async throws {
        guard !readOnly else { throw AFPError.readOnlyMode }
        let cmd = try AFPCommandBuilder.removeComment(
            dtRefNum: dtRefNum,
            directoryID: directoryID,
            path: path
        )
        _ = try await transport.sendAFPCommand(cmd)
    }

    /// Retrieve a Finder comment from the desktop database (`FPGetComment`, `0x3A`).
    ///
    /// Spec: *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-81–13-82; `ASIP 6.2.0 GetComment @ 1007dce4`.
    /// Returns `nil` when `kFPItemNotFound (-5012)` indicates no comment is stored.
    public func getComment(
        dtRefNum: UInt16,
        directoryID: UInt32,
        path: String
    ) async throws -> String? {
        let cmd = try AFPCommandBuilder.getComment(
            dtRefNum: dtRefNum,
            directoryID: directoryID,
            path: path
        )
        do {
            let response = try await transport.sendAFPCommand(cmd)
            guard !response.isEmpty else { return "" }
            let length = Int(response[response.startIndex])
            guard response.count >= 1 + length else {
                throw AFPError.protocolError("Truncated FPGetComment reply (expected \(length) bytes)")
            }
            let commentBytes = response[(response.startIndex + 1)..<(response.startIndex + 1 + length)]
            return MacRomanCodec.decode(Data(commentBytes)) ?? String(decoding: commentBytes, as: UTF8.self)
        } catch AFPError.afpError(let code, _) where code == AFPResultCode.itemNotFound.rawValue {
            return nil
        }
    }

    // MARK: - Dates

    private func date(fromServer date: Date) -> Date {
        serverClock?.date(fromServer: date) ?? date
    }

    private func serverDate(from date: Date) -> Date {
        serverClock?.serverDate(from: date) ?? date
    }

    // MARK: - Response Parsing

    /// Parse `FPEnumerateExt` (`0x42`) / `FPEnumerateExt2` (`0x44`) reply blocks
    /// (*Apple Filing Protocol Reference*, AFP 3.0+): 2-byte big-endian `StructSize` per entry
    /// followed by `FileDirFlag(1) | Pad(1) | Parameters...`.
    private func parseEnumerateExtResponse(_ data: Data) throws -> [AFPFileInfo] {
        return try data.withParserSpan { input in
            let returnedFileBitmap = FileBitmap(rawValue: try UInt16(parsingBigEndian: &input))
            let returnedDirBitmap = FileBitmap(rawValue: try UInt16(parsingBigEndian: &input))
            let actualCount = try UInt16(parsingBigEndian: &input)

            var items: [AFPFileInfo] = []
            items.reserveCapacity(Int(actualCount))

            for _ in 0..<actualCount {
                guard input.count >= 4 else { break }
                let entryStartPos = input.startPosition
                let structSize = Int(try UInt16(parsingBigEndian: &input))
                guard structSize >= 4 else {
                    throw AFPError.protocolError("Invalid FPEnumerateExt struct size: \(structSize)")
                }
                let bodyLen = structSize - 2
                guard input.count >= bodyLen else { break }

                let entryBytes = try Data(parsing: &input, byteCount: bodyLen)
                let info = try entryBytes.withParserSpan { entrySpan -> AFPFileInfo in
                    guard let firstByte = entryBytes.first else {
                        throw AFPError.protocolError("Empty FPEnumerateExt entry")
                    }
                    let isDirectory = (firstByte & 0x80) != 0
                    let bitmap = isDirectory ? returnedDirBitmap : returnedFileBitmap
                    return try parseFileInfo(
                        input: &entrySpan,
                        bitmap: bitmap,
                        isDirectory: isDirectory,
                        hasPadByte: true,
                        baseOffset: 0
                    )
                }
                items.append(info)

                let nextPos = entryStartPos + structSize
                if input.startPosition != nextPos {
                    input = try input.seeking(toAbsoluteOffset: nextPos)
                }
            }
            return items
        }
    }

    private func parseEnumerateResponse(
        _ data: Data,
        fileBitmap: FileBitmap,
        dirBitmap: FileBitmap
    ) throws -> [AFPFileInfo] {
        return try data.withParserSpan { input in
            let returnedFileBitmap = FileBitmap(rawValue: try UInt16(parsingBigEndian: &input))
            let returnedDirBitmap = FileBitmap(rawValue: try UInt16(parsingBigEndian: &input))
            let actualCount = try UInt16(parsingBigEndian: &input)

            var items: [AFPFileInfo] = []

            for _ in 0..<actualCount {
                // Check if we have enough data for another entry
                // Server may return fewer entries than count due to MaxReplySize
                guard input.count >= 2 else { break }

                // Each entry starts with length byte (length includes the length byte itself, minimum 2)
                let entryLengthPos = input.startPosition
                let entryLength = Int(try UInt8(parsing: &input))
                guard entryLength >= 2 else {
                    throw AFPError.protocolError("Invalid FPEnumerate entry length: \(entryLength)")
                }

                // Verify we have enough data for this entry
                let entryBodyLength = entryLength - 1
                guard input.count >= entryBodyLength else { break }

                // Bound entry parsing strictly to this entry's slice so out-of-bounds name offsets cannot escape
                let entryBytes = try Data(parsing: &input, byteCount: entryBodyLength)
                let info = try entryBytes.withParserSpan { entrySpan -> AFPFileInfo in
                    guard let firstByte = entryBytes.first else {
                        throw AFPError.protocolError("Empty FPEnumerate entry")
                    }
                    let isDirectory = (firstByte & 0x80) != 0
                    let bitmap = isDirectory ? returnedDirBitmap : returnedFileBitmap
                    return try parseFileInfo(
                        input: &entrySpan,
                        bitmap: bitmap,
                        isDirectory: isDirectory,
                        hasPadByte: false,
                        baseOffset: 0
                    )
                }
                items.append(info)

                // Ensure parser is aligned to next entry boundary
                let nextEntryPos = entryLengthPos + entryLength
                if input.startPosition != nextEntryPos {
                    input = try input.seeking(toAbsoluteOffset: nextEntryPos)
                }
            }

            return items
        }
    }

    private func parseFileDirParams(
        _ data: Data,
        fileBitmap: FileBitmap,
        dirBitmap: FileBitmap
    ) throws -> AFPFileInfo {
        return try data.withParserSpan { input in
            let returnedFileBitmap = FileBitmap(rawValue: try UInt16(parsingBigEndian: &input))
            let returnedDirBitmap = FileBitmap(rawValue: try UInt16(parsingBigEndian: &input))

            // Check if directory (high bit of padding byte after bitmaps)
            let byte = try UInt8(parsing: &input)
            let isDirectory = (byte & 0x80) != 0

            // Go back to after bitmaps
            var paramsSpan = try input.seeking(toAbsoluteOffset: 4)

            let bitmap = isDirectory ? returnedDirBitmap : returnedFileBitmap
            return try parseFileInfo(
                input: &paramsSpan,
                bitmap: bitmap,
                isDirectory: isDirectory,
                hasPadByte: true,
                baseOffset: 4
            )
        }
    }

    private func parseFileInfo(
        input: inout ParserSpan,
        bitmap: FileBitmap,
        isDirectory: Bool,
        hasPadByte: Bool,
        baseOffset: Int
    ) throws -> AFPFileInfo {
        var info = AFPFileInfo()
        info.isDirectory = isDirectory

        // Skip FileDirFlag byte (contains isDirectory flag in high bit)
        _ = try UInt8(parsing: &input)
        // Skip pad byte for word alignment (FPGetFileDirParams has this, FPEnumerate doesn't)
        if hasPadByte {
            _ = try UInt8(parsing: &input)
        }

        // Record position after flags - this is where fixed params start
        // Name offsets are relative to this position
        let fixedParamsStart = input.startPosition

        // AFP parameters are returned in strict bit order (0-15)
        // Fixed-size fields come first, variable-length offsets point to data at end

        // Bit 0: Attributes (UInt16)
        if bitmap.contains(.attributes) {
            info.attributes = AFPFileInfo.FileAttributes(rawValue: try UInt16(parsingBigEndian: &input))
        }

        // Bit 1: Parent DirID (UInt32)
        if bitmap.contains(.parentDirID) {
            info.parentDirectoryID = try UInt32(parsingBigEndian: &input)
        }

        // Bit 2: Create Date (UInt32)
        if bitmap.contains(.creationDate) {
            info.creationDate = date(fromServer: try Date(parsingAFPTimestamp: &input))
        }

        // Bit 3: Mod Date (UInt32)
        if bitmap.contains(.modificationDate) {
            let modified = try Date(parsingAFPTimestamp: &input)
            info.serverModificationDate = modified
            info.modificationDate = date(fromServer: modified)
        }

        // Bit 4: Backup Date (UInt32)
        if bitmap.contains(.backupDate) {
            info.backupDate = date(fromServer: try Date(parsingAFPTimestamp: &input))
        }

        // Bit 5: Finder Info (32 bytes)
        if bitmap.contains(.finderInfo) {
            let finderData = try Data(parsing: &input, byteCount: 32)
            info.finderInfo = FinderInfo(data: finderData, isDirectory: isDirectory)
        }

        // Bit 6: Long Name - 2-byte offset to variable-length name
        var longNameOffset: UInt16 = 0
        if bitmap.contains(.longName) {
            longNameOffset = try UInt16(parsingBigEndian: &input)
        }

        // Bit 7: Short Name - 2-byte offset to variable-length name
        var shortNameOffset: UInt16 = 0
        if bitmap.contains(.shortName) {
            shortNameOffset = try UInt16(parsingBigEndian: &input)
        }

        // Bit 8: Node ID (UInt32)
        if bitmap.contains(.nodeID) {
            info.nodeID = try UInt32(parsingBigEndian: &input)
        }

        // Bit 9: Data Fork Length (file, UInt32) or Offspring Count (dir, UInt16)
        if isDirectory {
            if bitmap.contains(.offspringCount) {
                info.offspringCount = try UInt16(parsingBigEndian: &input)
            }
            if bitmap.contains(.ownerID) {
                _ = try UInt32(parsingBigEndian: &input)
            }
            if bitmap.contains(.groupID) {
                _ = try UInt32(parsingBigEndian: &input)
            }
            if bitmap.contains(.accessRights) {
                _ = try UInt32(parsingBigEndian: &input)
            }
        } else {
            if bitmap.contains(.dataForkLength) {
                info.dataForkLength = Int64(try UInt32(parsingBigEndian: &input))
            }
            // Bit 10: Resource Fork Length (file only, UInt32)
            if bitmap.contains(.resourceForkLength) {
                info.resourceForkLength = Int64(try UInt32(parsingBigEndian: &input))
            }
            // Bit 11 (AFP 3.0+): Extended 64-bit Data Fork Length
            if bitmap.contains(.extDataForkLength) {
                info.dataForkLength = Int64(clamping: try UInt64(parsingBigEndian: &input))
            }
            // Bit 12 (AFP 3.0+): Launch Limit (UInt16)
            if bitmap.contains(.launchLimit) {
                _ = try UInt16(parsingBigEndian: &input)
            }
        }

        // Bit 13 (0x2000): On AFP 3.0+, 6-byte UTF8Name slot (2B BE offset + 4B zero pad);
        // on AFP 2.x, 6-byte ProDOS Info (Apple Filing Protocol Reference, "File/Directory Parameters").
        var utf8NameOffset: UInt16 = 0
        if bitmap.contains(.utf8Name) {
            if negotiatedVersion >= .afp30 {
                utf8NameOffset = try UInt16(parsingBigEndian: &input)
                _ = try Data(parsing: &input, byteCount: 4)
            } else {
                _ = try Data(parsing: &input, byteCount: 6)
            }
        }

        // Bit 14 (0x4000, AFP 3.0+ files only): Extended 64-bit Resource Fork Length
        if !isDirectory && bitmap.contains(.extResourceForkLength) {
            info.resourceForkLength = Int64(clamping: try UInt64(parsingBigEndian: &input))
        }

        // Bit 15 (0x8000, AFP 3.0+): 16-byte UNIX Privileges (UID, GID, Permissions, UA_Permissions)
        if negotiatedVersion >= .afp30 && bitmap.contains(.unixPrivileges) {
            let uid = try UInt32(parsingBigEndian: &input)
            let gid = try UInt32(parsingBigEndian: &input)
            let permissions = try UInt32(parsingBigEndian: &input)
            let accessRights = try UInt32(parsingBigEndian: &input)
            info.unixPermissions = AFPFileInfo.UnixPermissions(
                uid: uid,
                gid: gid,
                permissions: permissions,
                accessRights: accessRights
            )
        }

        // Read variable-length name data using the offset (relative to fixedParamsStart).
        // Prefer AFP 3.0+ UTF8Name when present (preserves full >31-char & Unicode names),
        // normalizing NFD wire bytes to NFC.
        if utf8NameOffset > 0 {
            var nameSpan = try input.seeking(toAbsoluteOffset: fixedParamsStart + Int(utf8NameOffset))
            _ = try UInt32(parsingBigEndian: &nameSpan) // 4-byte TextEncodingHint
            let nameLen = Int(try UInt16(parsingBigEndian: &nameSpan))
            let rawUTF8 = try Data(parsing: &nameSpan, byteCount: nameLen)
            info.name = UnicodeCanonicalNormalizer.toNFC(String(decoding: rawUTF8, as: UTF8.self))
        } else if longNameOffset > 0 {
            var nameSpan = try input.seeking(toAbsoluteOffset: fixedParamsStart + Int(longNameOffset))
            info.name = try String(parsingMacRomanPascal: &nameSpan)
        } else if shortNameOffset > 0 {
            var nameSpan = try input.seeking(toAbsoluteOffset: fixedParamsStart + Int(shortNameOffset))
            info.name = try String(parsingMacRomanPascal: &nameSpan)
        }

        return info
    }
}

/// Thread-safe, WASI-compatible relay forwarding synchronous transport `onAttention`
/// callbacks into the active FIFO `AsyncStream<UInt16>.Continuation`.
private final class AttentionStreamRelay: @unchecked Sendable {
    #if !os(WASI)
    private let lock = NSLock()
    #endif
    private var continuation: AsyncStream<UInt16>.Continuation?

    private func withLock<T>(_ body: () -> T) -> T {
        #if os(WASI)
        return body()
        #else
        lock.lock()
        defer { lock.unlock() }
        return body()
        #endif
    }

    func replace(_ newContinuation: AsyncStream<UInt16>.Continuation) {
        let old = withLock { () -> AsyncStream<UInt16>.Continuation? in
            let previous = continuation
            continuation = newContinuation
            return previous
        }
        old?.finish()
    }

    func yield(_ code: UInt16) {
        let active = withLock { continuation }
        active?.yield(code)
    }

    func finish() {
        let old = withLock { () -> AsyncStream<UInt16>.Continuation? in
            let previous = continuation
            continuation = nil
            return previous
        }
        old?.finish()
    }
}
