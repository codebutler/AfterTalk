// StandaloneMCPBackend+AFPSessions.swift
// AfterTalkMCP
//
// AFP session pool, live server message / Attention notices (#93), explicit UAM
// login, `FPChangePassword` (`0x24`, `afp_change_password`), and volume lifecycle
// (`afp_connect`, `afp_disconnect`, `afp_volumes`).

#if !os(WASI)
public import AfterTalkDaemon
import Foundation
public import MCP
import AppleTalkCore
import AFPProtocol
import AFPSession
import AfterTalkClient
import Shared
import Utilities

extension StandaloneMCPBackend {

    // MARK: - AFP Sessions & Notices

    private static func noticeSummary(_ notice: AFPServerNotice) -> (kind: String, message: String, isShutdown: Bool, shutdownMinutes: Int?) {
        switch notice.kind {
        case .loginMessage(let m):
            return ("login_message", m, false, nil)
        case .serverMessage(let m):
            return ("server_message", m, false, nil)
        case .shutdownWarning(let mins, let isUser, let m):
            let fallback = isUser
                ? "Server disconnecting in \(mins) minute(s)."
                : "Server shutting down in \(mins) minute(s)."
            return (isUser ? "user_disconnect_warning" : "shutdown_warning", m ?? fallback, true, Int(mins))
        case .shutdownCancelled(let isUser, let m):
            return (isUser ? "user_disconnect_cancelled" : "shutdown_cancelled", m ?? "Shutdown cancelled.", false, nil)
        case .serverCrash:
            return ("server_crash", "Server disconnected unexpectedly.", true, 0)
        case .serverNotification:
            return ("server_notification", "Server volume notification received (0x3001).", false, nil)
        case .attention(let code):
            return ("attention", "Attention 0x\(String(format: "%04x", code.rawValue))", false, nil)
        }
    }

    /// The minutes that the server last gave until it stops, or `nil` when it gave none or called it off
    /// (`SPAttention` codes `0x8…` to `0xB…`, with minutes `0xFFF` for "cancelled").
    static func minutesUntilShutdown(_ notices: [AFPServerNotice]) -> Int? {
        for notice in notices.reversed() {
            switch notice.kind {
            case .shutdownWarning(let minutes, _, _): return Int(minutes)
            case .serverCrash: return 0
            case .shutdownCancelled: return nil
            default: continue
            }
        }
        return nil
    }

    public func sessionsSnapshot() async -> Value {
        var list: [Value] = []
        for s in sessions.values.sorted(by: { $0.id < $1.id }) {
            let notices = await s.session.serverMessages
            let shutdownMins: Value = Self.minutesUntilShutdown(notices).map { .int($0) } ?? .null
            list.append(.object([
                "session_id": .string(s.id),
                "server_name": .string(s.serverName),
                "host": .string(s.hostDescription),
                "transport": .string(s.transportType),
                "read_only": .bool(s.isReadOnly),
                "open_volumes": .array(s.openVolumes.sorted().map { .string($0) }),
                "login_message": s.loginMessage.map { .string($0) } ?? .null,
                "notice_count": .int(notices.count),
                "shutdown_minutes": shutdownMins,
                "last_used": .string(ISO8601DateFormatter().string(from: s.lastUsed)),
            ]))
        }
        let remoteControl: [Value] = anaSessions.values.sorted { $0.id < $1.id }.map { s in
            .object([
                "ana_session_id": .string(s.id),
                "target": .string(s.target),
                "transport": .string(s.transportType),
                "chat_open": .bool(s.activeChat != nil),
                "last_used": .string(ISO8601DateFormatter().string(from: s.lastUsed)),
            ])
        }
        return .object([
            "count": .int(list.count),
            "sessions": .array(list),
            "ana_sessions": .array(remoteControl),
        ])
    }

    public func sessionMessagesSnapshot(sessionID: String) async throws -> Value {
        guard let managed = sessions[sessionID] else {
            throw AfterTalkMCPError.sessionNotFound(sessionID)
        }
        let notices = await managed.session.serverMessages
        let items: [Value] = notices.map { n in
            let s = Self.noticeSummary(n)
            return .object([
                "kind": .string(s.kind),
                "message": .string(s.message),
                "is_shutdown": .bool(s.isShutdown),
                "shutdown_minutes": s.shutdownMinutes.map { Value.int($0) } ?? .null,
                "received_at": .string(ISO8601DateFormatter().string(from: n.receivedAt)),
            ])
        }
        return .object([
            "session_id": .string(sessionID),
            "server_name": .string(managed.serverName),
            "login_message": managed.loginMessage.map { .string($0) } ?? .null,
            "notices": .array(items),
        ])
    }

    public func connectAFP(
        savedServer: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        volume: String?,
        readOnly: Bool?,
        openInGUI: Bool,
        uam: String?
    ) async throws -> Value {
        _ = openInGUI
        let (effectiveSpec, savedRecord) = try resolveAFPTargetSpec(savedServer: savedServer, transport: transport)
        try Self.requireStoredLogin(credentials, savedServer: savedRecord)
        let (netTransport, afpTransport) = try makeAFPTransport(effectiveSpec)

        let effectiveReadOnly = configuration.readOnly || (readOnly ?? false)
        let session = AFPSession(
            config: AFPSessionConfig(transport: netTransport, readOnly: effectiveReadOnly),
            transport: afpTransport
        )
        try await session.connect()

        do {
            try await savedRecord?.requireName(session.serverName)
            let explicitMethod = try uam.map { try Self.parseAFPLoginMethod($0) }
            let login = try Self.afpLogin(credentials, savedServer: savedRecord)
            if login.isGuest {
                try await session.loginGuest()
            } else if let explicitMethod {
                try await session.login(
                    method: explicitMethod, username: login.username ?? "", password: login.password ?? ""
                )
            } else {
                try await Self.explainingCleartextRefusal(repeatWith: Self.cleartextLoginOption) {
                    try await session.login(
                        username: login.username ?? "",
                        password: login.password ?? "",
                        allowCleartext: credentials?.allowCleartextPassword ?? false
                    )
                }
            }

            let serverName = await session.serverName
            let supportsChgPwd = await session.supportsChangePassword
            let loginMsg = try? await session.getServerMessage(type: .login)
            let volumes = try await session.listVolumes()

            var openVols: Set<String> = []
            var volumePassword: String?
            var volumeProblem: String?
            let targetVolume = volume ?? (volumes.count == 1 ? volumes[0].name : nil)
            if let volName = targetVolume {
                let volPass = credentials?.resolveVolumePassword(serverKey: savedRecord?.key, volumeName: volName)
                    ?? (savedRecord?.volumePassword.isEmpty == false ? savedRecord?.volumePassword : nil)
                do {
                    try await session.openVolume(volName, password: volPass)
                    openVols.insert(volName)
                    volumePassword = volPass
                } catch let error as AFPError where volume == nil {
                    // Nobody asked for this volume, and the login is good. `afp_volumes` can open it with its password.
                    volumeProblem = "The volume '\(volName)' is not open: \(error.localizedDescription) Open it with afp_volumes."
                }
            }

            let sid = "sess_\(nextSessionNumber)"
            nextSessionNumber += 1

            let bus = eventBus
            let noticeTask = Task {
                let stream = await session.serverEvents()
                for await notice in stream {
                    let s = Self.noticeSummary(notice)
                    await bus.notifyResourceUpdated("aftertalk://sessions", "aftertalk://sessions/\(sid)/messages")
                    let level = s.isShutdown ? "warning" : "notice"
                    await bus.notifyLog(
                        level: level,
                        logger: "afp.\(sid)",
                        message: "AFP server '\(serverName)': \(s.message)"
                    )
                }
            }

            let managed = ManagedAFPSession(
                id: sid,
                session: session,
                serverName: serverName,
                transport: effectiveSpec,
                hostDescription: effectiveSpec.host ?? savedRecord?.host ?? "",
                transportType: effectiveSpec.type ?? savedRecord?.transportType ?? "tcp",
                serverKey: savedRecord?.key,
                login: (login.username ?? "", login.password ?? "", login.isGuest, volumePassword),
                isReadOnly: effectiveReadOnly,
                lastUsed: Date(),
                openVolumes: openVols,
                loginMessage: loginMsg?.isEmpty == false ? loginMsg : nil,
                noticeTask: noticeTask
            )
            sessions[sid] = managed
            closeIdleSessionsLater()
            await eventBus.notifyResourceUpdated("aftertalk://sessions")

            return .object([
                "session_id": .string(sid),
                "server_name": .string(serverName),
                "read_only": .bool(effectiveReadOnly),
                "supports_change_password": .bool(supportsChgPwd),
                "login_message": managed.loginMessage.map { .string($0) } ?? .null,
                "opened_volume": openVols.first.map { .string($0) } ?? .null,
                "volume_problem": volumeProblem.map { .string($0) } ?? .null,
                "volumes": .array(volumes.map { .object(["name": .string($0.name), "has_password": .bool($0.hasPassword)]) }),
            ])
        } catch {
            await session.disconnect()
            throw error
        }
    }

    /// The network that `spec` names, and a connection to the file server that is not open yet.
    private func makeAFPTransport(
        _ spec: TransportSpec, mode: RuntimeMode? = nil
    ) throws -> (network: Shared.NetworkTransport, transport: any AFPTransport) {
        let (network, address) = try spec.resolveNetworkTransport(
            defaultInterface: configuration.defaultInterface,
            defaultTransportType: configuration.defaultTransportType
        )
        let factory = try makeServiceFactory(
            mode: mode ?? (configuration.useXPC ? .xpc : .standalone),
            receiveInterface: configuration.defaultReceiveInterface
        )
        let transport = try factory.createTransport(
            transport: network, serverAddress: address, localNode: spec.localNode
        )
        return (network, transport)
    }

    /// Connects without a login, to see that the saved server still has its address.
    func checkSavedServer(_ savedServer: String?) async throws {
        guard let savedServer, !savedServer.isEmpty,
              case let (spec, saved?) = try resolveAFPTargetSpec(savedServer: savedServer, transport: nil),
              let kind = AppleTalkLinks.kind(typeName: saved.transportType) else { return }
        let name: String
        do { name = try await announcedName(of: spec) } catch {
            // The user may not be allowed to open Ethernet directly, and a program that was built locally may
            // not use the helper. So try both.
            guard !configuration.useXPC, kind is EtherTalkLink.Type else { throw error }
            name = try await announcedName(of: spec, mode: .xpc)
        }
        try saved.requireName(name)
    }

    private func announcedName(of spec: TransportSpec, mode: RuntimeMode? = nil) async throws -> String {
        let (network, transport) = try makeAFPTransport(spec, mode: mode)
        let session = AFPSession(config: AFPSessionConfig(transport: network, readOnly: true), transport: transport)
        try await session.connect()
        let name = await session.serverName
        await session.disconnect()
        return name
    }

    public func changeAFPPassword(
        savedServer: String?,
        transport: TransportSpec?,
        username: String,
        oldPasswordEnv: String?,
        newPasswordEnv: String?,
        uam: String?
    ) async throws -> Value {
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUser.isEmpty else {
            throw AfterTalkMCPError.invalidArgument("'username' is required for afp_change_password.")
        }
        let method = try uam.map { try Self.parseAFPLoginMethod($0) }
        guard method != .guest, method != .dhx2 else {
            throw AfterTalkMCPError.invalidArgument("A password cannot be changed with the AFP UAM '\(uam ?? "")'. Expected cleartext, randnum, 2-way-randnum, or dhcast128.")
        }
        let oldKey = oldPasswordEnv ?? "AFTERTALK_PASSWORD"
        let newKey = newPasswordEnv ?? "AFTERTALK_NEW_PASSWORD"
        let oldPassword = try MCPCredentialEnvironment.value(named: oldKey, argument: "old_password_env")
        let newPassword = try MCPCredentialEnvironment.value(named: newKey, argument: "new_password_env")

        let (effectiveSpec, savedRecord) = try resolveAFPTargetSpec(savedServer: savedServer, transport: transport)
        let (netTransport, afpTransport) = try makeAFPTransport(effectiveSpec)

        let session = AFPSession(
            config: AFPSessionConfig(transport: netTransport, readOnly: false),
            transport: afpTransport
        )
        try await session.connect()
        do {
            try await savedRecord?.requireName(session.serverName)
            // Login may either succeed normally or return `-5041/-5042/-5045` (restricted password-change state).
            do {
                try await Self.explainingCleartextRefusal(repeatWith: "uam 'cleartext'") {
                    try await session.login(
                        username: trimmedUser,
                        password: oldPassword,
                        allowCleartext: method == .cleartext
                    )
                }
            } catch {
                let needsChange = await session.requiresPasswordChange
                if !needsChange {
                    throw error
                }
            }
            let serverName = await session.serverName
            try await session.changePassword(
                username: trimmedUser,
                oldPassword: oldPassword,
                newPassword: newPassword,
                uam: method?.uamName
            )
            await session.disconnect()
            return .object([
                "server_name": .string(serverName),
                "username": .string(trimmedUser),
                "uam": uam.map { .string($0) } ?? .string("auto"),
                "changed": .bool(true),
            ])
        } catch {
            await session.disconnect()
            throw error
        }
    }

    public func disconnectAFP(sessionID: String) async throws -> Value {
        guard let managed = sessions.removeValue(forKey: sessionID) else {
            throw AfterTalkMCPError.sessionNotFound(sessionID)
        }
        managed.noticeTask?.cancel()
        await managed.session.disconnect()
        await eventBus.notifyResourceUpdated("aftertalk://sessions")
        return .object([
            "session_id": .string(sessionID),
            "disconnected": .bool(true),
        ])
    }

    public func manageVolumes(
        sessionID: String,
        action: String,
        volume: String?,
        volumePasswordEnv: String?
    ) async throws -> Value {
        guard var managed = sessions[sessionID] else {
            throw AfterTalkMCPError.sessionNotFound(sessionID)
        }
        managed.lastUsed = Date()
        sessions[sessionID] = managed

        let session = managed.session

        return try await coordinator.withExclusiveAccess(for: sessionID) {
            switch action.lowercased() {
            case "list":
                let vols = try await session.listVolumes()
                return .object([
                    "session_id": .string(sessionID),
                    "volumes": .array(vols.map { .object(["name": .string($0.name), "has_password": .bool($0.hasPassword)]) }),
                ])

            case "open":
                guard let vol = volume, !vol.isEmpty else {
                    throw AfterTalkMCPError.invalidArgument("'volume' is required for action 'open'.")
                }
                let pwd = try volumePasswordEnv.map { try MCPCredentialEnvironment.value(named: $0, argument: "volume_password_env") }
                try await session.openVolume(vol, password: pwd)
                await self.markVolumeOpen(sessionID: sessionID, volume: vol, open: true)
                return .object(["session_id": .string(sessionID), "opened": .string(vol)])

            case "close":
                guard let vol = volume, !vol.isEmpty else {
                    throw AfterTalkMCPError.invalidArgument("'volume' is required for action 'close'.")
                }
                try await session.closeVolume(vol)
                await self.markVolumeOpen(sessionID: sessionID, volume: vol, open: false)
                return .object(["session_id": .string(sessionID), "closed": .string(vol)])

            case "stats":
                let info = try await session.getVolumeStats(volume)
                return .object([
                    "session_id": .string(sessionID),
                    "name": .string(info.name),
                    "volume_id": .int(Int(info.volumeID)),
                    "bytes_total": .int(Int(clamping: info.totalBytes)),
                    "bytes_free": .int(Int(clamping: info.freeBytes)),
                    "attributes": .int(Int(info.attributes.rawValue)),
                    "is_read_only": .bool(info.attributes.contains(.readOnly)),
                ])

            default:
                throw AfterTalkMCPError.invalidArgument("Unknown volume action '\(action)'.")
            }
        }
    }

    /// Runs `operation` with exclusive use of an AFP session and with `volume` as its current volume.
    ///
    /// The current volume is session-wide state, so it is selected while the session is held.
    /// Selecting it first would let a parallel call switch volumes before `operation` runs. Calls must
    /// not be nested: ``MachineCoordinator`` is not reentrant.
    func withAFPVolume<T: Sendable>(
        _ sessionID: String,
        volume: String?,
        operation: @Sendable (_ session: AFPSession, _ volumeName: String) async throws -> T
    ) async throws -> T {
        try await coordinator.withExclusiveAccess(for: sessionID) {
            let session = try await self.requireSession(sessionID, ensuringVolume: volume).session
            let volumeName = await session.volumeName ?? volume ?? ""
            return try await operation(session, volumeName)
        }
    }

    /// Host path for a caller-supplied `rawPath`, limited to `configuration.allowedLocalRoots` and never one
    /// of `configuration.privateLocalPaths`.
    nonisolated func resolveLocalPath(_ rawPath: String) throws -> String {
        try MCPLocalPathGuard.resolve(
            rawPath, allowedRoots: configuration.allowedLocalRoots, privatePaths: configuration.privateLocalPaths
        )
    }

    /// Like ``resolveLocalPath(_:)``, for a file that is read with its resource fork. On Linux that comes from
    /// the `._` file beside it, which could be a link to somewhere else.
    nonisolated func resolveLocalMacFile(_ rawPath: String) throws -> String {
        let path = try resolveLocalPath(rawPath)
        let url = URL(fileURLWithPath: path)
        _ = try resolveLocalPath(url.deletingLastPathComponent().appendingPathComponent("._" + url.lastPathComponent).path)
        return path
    }

    private func requireSession(_ sessionID: String, ensuringVolume volume: String?) async throws -> ManagedAFPSession {
        guard var managed = sessions[sessionID] else {
            throw AfterTalkMCPError.sessionNotFound(sessionID)
        }
        managed.lastUsed = Date()
        sessions[sessionID] = managed
        if let vol = volume, !vol.isEmpty {
            let current = await managed.session.volumeName
            if current != vol {
                // Opening it again would need its password, which is not kept.
                if await !managed.session.selectOpenVolume(vol) {
                    try await managed.session.openVolume(vol)
                }
                // Re-fetch after suspension so a concurrent disconnect or volume update is not clobbered.
                guard var fresh = sessions[sessionID] else {
                    throw AfterTalkMCPError.sessionNotFound(sessionID)
                }
                fresh.openVolumes.insert(vol)
                fresh.lastUsed = Date()
                sessions[sessionID] = fresh
                return fresh
            }
        }
        return sessions[sessionID] ?? managed
    }

    private func markVolumeOpen(sessionID: String, volume: String, open: Bool) async {
        guard var m = sessions[sessionID] else { return }
        if open { m.openVolumes.insert(volume) } else { m.openVolumes.remove(volume) }
        sessions[sessionID] = m
        await eventBus.notifyResourceUpdated("aftertalk://sessions")
    }

    /// A saved server's password belongs to its own address, so the caller cannot also give a transport.
    func resolveAFPTargetSpec(savedServer: String?, transport: TransportSpec?) throws -> (TransportSpec, SavedServer?) {
        try Self.requireOneAFPTarget(savedServer: savedServer, transport: transport)
        let savedRecord: SavedServer?
        if let name = savedServer, !name.isEmpty {
            let all = loadSavedServersSafe()
            savedRecord = all.first { $0.name.caseInsensitiveCompare(name) == .orderedSame || $0.key == name }
            guard savedRecord != nil else {
                throw AfterTalkMCPError.invalidArgument("Saved server '\(name)' not found.")
            }
        } else {
            savedRecord = nil
        }

        if let t = transport {
            return (t, savedRecord)
        } else if let s = savedRecord {
            return (Self.transportSpec(of: s), s)
        } else {
            throw AfterTalkMCPError.invalidArgument("Provide either 'saved_server' or 'transport'.")
        }
    }

    /// Where a saved server is.
    static func transportSpec(of saved: SavedServer) -> TransportSpec {
        return TransportSpec(
            type: saved.transportType, host: saved.host,
            port: saved.transportType == NetworkTransport.tcpTypeName ? saved.port : nil, interface: saved.interface)
    }

    /// Refuses a call that needs the login of a saved server but may not use stored passwords.
    static func requireStoredLogin(_ credentials: CredentialRef?, savedServer: SavedServer?) throws {
        if credentials?.usesOwnLogin != true, let savedServer, !savedServer.isGuest, !savedServer.username.isEmpty {
            try MCPStoredSecrets.require(for: "saved server '\(savedServer.name)'")
        }
    }

    /// The login for a server: that of `credentials`, else that of the saved server, else as a guest.
    static func afpLogin(
        _ credentials: CredentialRef?, savedServer: SavedServer?
    ) throws -> (username: String?, password: String?, isGuest: Bool) {
        let savedUsername = savedServer.flatMap { $0.isGuest || $0.username.isEmpty ? nil : $0.username }
        guard let credentials else { return (savedUsername, savedServer?.password, savedUsername == nil) }
        // A saved server that signs in as a guest has no user name to miss.
        if savedServer?.isGuest != true || credentials.mode?.lowercased() != "saved" {
            try credentials.requireUsername(savedUsername: savedUsername)
        }
        return credentials.resolve(serverKey: savedServer?.key, savedUsername: savedUsername)
    }

    static func requireOneAFPTarget(savedServer: String?, transport: TransportSpec?) throws {
        if transport != nil, let savedServer, !savedServer.isEmpty {
            throw AfterTalkMCPError.invalidArgument("Provide either 'saved_server' or 'transport', not both.")
        }
    }

    private static let cleartextLoginOption = "uam 'cleartext' or credentials.allow_cleartext_password"

    /// Runs an AFP login. When the server accepts only unencrypted passwords, the error also names the
    /// `option` that sends one anyway. Nothing is retried automatically.
    private static func explainingCleartextRefusal(
        repeatWith option: String,
        _ login: () async throws -> Void
    ) async throws {
        do {
            try await login()
        } catch AFPError.cleartextPasswordRequired {
            throw AfterTalkMCPError.accessDenied(
                "\(AFPError.cleartextPasswordRequired.localizedDescription) To send it anyway, repeat the call with \(option)."
            )
        }
    }

    private static func parseAFPLoginMethod(_ raw: String) throws -> AFPLoginMethod {
        guard let method = AFPLoginMethod(name: raw) else {
            throw AfterTalkMCPError.invalidArgument("Unknown AFP UAM '\(raw)'. Expected guest, cleartext, randnum, 2-way-randnum, dhcast128, or dhx2.")
        }
        return method
    }
}
#endif
