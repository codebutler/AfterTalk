// StandaloneMCPBackend+ANA.swift
// AfterTalkMCP
//
// Apple Network Assistant (ANA 3.6–4.0) & Apple Remote Desktop (ARD 1.0–1.2)
// `NetCommander` discovery (`ana_discover`), admin/status commands (`ana_command`),
// and persistent session lifecycle pooling over AppleTalk DDP (`0x27`/`0xAF`) and UDP 3283.
//
// Screen capture (`ana_screenshot`) and input injection (`ana_input`) live in
// `StandaloneMCPBackend+ANAScreen.swift`.

#if !os(WASI)
public import AfterTalkDaemon
import Foundation
public import MCP
import AfterTalkClient
import AppleTalkCore
import AppleNetworkAssistant
import Shared

extension StandaloneMCPBackend {

    /// Read-only `ana_command` actions permitted even for read-only MCP clients.
    public nonisolated static let readOnlyANACommands: Set<String> = [
        "status", "privileges", "inventory", "ping",
    ]

    // MARK: - ANA Discovery (`ana_discover`)

    public func anaDiscover(
        transport: TransportSpec?,
        host: String?,
        port: UInt16?,
        zone: String?,
        timeoutSeconds: Double
    ) async throws -> Value {
        let lowerType = transport?.type?.lowercased()
        let effectivePort = port ?? transport?.port ?? ANAConstants.udpPort
        let timeoutDur = MCPArgument.duration(seconds: timeoutSeconds, minimumMilliseconds: 300)

        let useUDP: Bool = {
            if lowerType == "udp" || lowerType == "tcp" || lowerType == "ip" { return true }
            if let h = host, !h.isEmpty { return true }
            if let th = transport?.host, !th.isEmpty, (try? AddressParser.parseAddress(th)) == nil {
                return true
            }
            return false
        }()

        if useUDP {
            let targetHost = host ?? transport?.host ?? "255.255.255.255"
            let found = try await ANAClient.discoverUDPClients(
                targetHost: targetHost,
                port: effectivePort,
                immediate: true,
                timeout: timeoutDur
            )
            let rows: [Value] = found.map { item in
                encodeANAEndpoint(item.endpoint, discovery: item.discovery)
            }
            return .object([
                "transport": .string("udp"),
                "target": .string("\(targetHost):\(effectivePort)"),
                "count": .int(rows.count),
                "workstations": .array(rows),
            ])
        }

        let tx = try resolveAppleTalkTransport(transport)
        let opened = try await openDatagramIO(transport: tx, replySocket: ANAConstants.ddpSocket)
        do {
            let effectiveZone = zone ?? "*"
            let (localAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                interface: opened.interface,
                io: opened.io,
                replySocket: ANAConstants.ddpSocket,
                fetchZoneList: effectiveZone == "*",
                probeTimeout: .milliseconds(350)
            )
            let boundLocal = AppleTalkAddress(
                network: localAddr.network,
                node: localAddr.node,
                socket: ANAConstants.ddpSocket
            )
            let endpoints = try await ANAClient.discoverClients(
                io: opened.io,
                localAddress: boundLocal,
                replySocket: ANAConstants.ddpSocket,
                router: discovery.router,
                zones: discovery.zones,
                targetZone: effectiveZone == "*" ? nil : effectiveZone,
                interface: opened.interface,
                timeout: timeoutDur
            )
            await opened.io.close()
            let rows: [Value] = endpoints.map { ep in
                encodeANAEndpoint(ep, discovery: nil)
            }
            return .object([
                "transport": .string("ethertalk"),
                "interface": .string(opened.interface),
                "zone": .string(effectiveZone),
                "count": .int(rows.count),
                "workstations": .array(rows),
            ])
        } catch {
            await opened.io.close()
            throw error
        }
    }

    // MARK: - ANA Status, Inventory & Admin Commands (`ana_command`)

    public func anaCommand(
        target: String?,
        action: String,
        anaSessionID: String?,
        params: [String: Value]?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value {
        let lowerAction = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let p = params ?? [:]

        if lowerAction == "disconnect" {
            guard let sid = anaSessionID, !sid.isEmpty else {
                throw AfterTalkMCPError.invalidArgument("'ana_session_id' is required for action 'disconnect'.")
            }
            let removed = await closeANASession(id: sid)
            return .object([
                "action": .string("disconnect"),
                "ana_session_id": .string(sid),
                "disconnected": .bool(removed),
            ])
        }

        if lowerAction == "wol" {
            let mac = p["mac"]?.stringValue ?? target ?? ""
            let parts = mac.split(whereSeparator: { $0 == ":" || $0 == "-" })
            let bytes = parts.compactMap { UInt8($0, radix: 16) }
            guard bytes.count == 6 else {
                throw AfterTalkMCPError.invalidArgument("Action 'wol' requires a 6-octet MAC address in 'target' or params.mac (e.g. '08:00:07:12:34:81').")
            }
            let bcast = p["broadcast"]?.stringValue ?? "255.255.255.255"
            let port = try MCPArgument.port(p["port"]?.intValue, name: "params.port", default: transport?.port ?? ANAConstants.udpPort)
            try await ANAClient.sendWakeOnLAN(macAddress: bytes, broadcastHost: bcast, port: port)
            return .object([
                "action": .string("wol"),
                "mac": .string(mac),
                "broadcast": .string(bcast),
                "port": .int(Int(port)),
                "ok": .bool(true),
            ])
        }

        if lowerAction == "status" && (anaSessionID == nil || anaSessionID!.isEmpty) {
            let host = try requireANATarget(target: target, transport: transport)
            let timeoutDur = MCPArgument.duration(seconds: timeoutSeconds, minimumMilliseconds: 500)
            if isANAUDP(target: host, transport: transport) {
                let (h, port) = parseANAHostPort(host, defaultPort: transport?.port ?? ANAConstants.udpPort)
                let status = try await ANAClient.pollStatusUDP(host: h, port: port, timeout: timeoutDur)
                return .object([
                    "action": .string("status"),
                    "target": .string("\(h):\(port)"),
                    "transport": .string("udp"),
                    "status": encodeANAStatus(status),
                ])
            }
        }

        let (managed, createdTemporary, isNew) = try await acquireANASession(
            target: target,
            anaSessionID: anaSessionID,
            transport: transport,
            credentials: credentials,
            timeoutSeconds: timeoutSeconds,
            keepSession: anaSessionID?.isEmpty == false
        )

        do {
            let machineKey = "ana:\(managed.target)"
            let result: Value = try await coordinator.withExclusiveAccess(for: machineKey) {
                switch lowerAction {
                case "status":
                    let status = try await managed.session.pollStatus()
                    return .object([
                        "action": .string("status"),
                        "target": .string(managed.target),
                        "auth_tier": .string("\(managed.session.authTier)"),
                        "status": self.encodeANAStatus(status),
                    ])

                case "privileges":
                    let privs = try await managed.session.getPrivileges()
                    return .object([
                        "action": .string("privileges"),
                        "target": .string(managed.target),
                        "raw_value": .int(Int(privs.rawValue)),
                        "enabled": .bool(privs.contains(.enabled)),
                        "can_observe_control_lock": .bool(privs.contains(.observeControlLock)),
                        "can_send_messages": .bool(privs.contains(.sendMessages)),
                        "can_power_control": .bool(privs.contains(.powerControl)),
                        "can_open_quit_logout": .bool(privs.contains(.openQuitLogout)),
                        "can_copy_install": .bool(privs.contains(.copyInstall)),
                        "can_delete_items": .bool(privs.contains(.deleteItems)),
                        "can_generate_reports": .bool(privs.contains(.generateReports)),
                        "can_change_settings": .bool(privs.contains(.changeSettings)),
                    ])

                case "inventory":
                    let inv = try await managed.session.fetchInventory()
                    let hwIcon = VintageHardwareIconCatalog.detectAutomaticHardwareIcon(
                        isDedicatedPrinter: false,
                        machineType: inv.machineModel,
                        displayName: inv.computerName
                    )
                    return .object([
                        "action": .string("inventory"),
                        "target": .string(managed.target),
                        "computer_name": .string(inv.computerName),
                        "user_name": .string(inv.currentUser),
                        "frontmost_application": .string(inv.frontmostApplication),
                        "os_version": .string(inv.osVersion),
                        "hardware_icon": hwIcon.map { .string($0.rawValue) } ?? .null,
                        "cpu_description": .string(inv.cpuDescription),
                        "ram_mb": .int(Int(inv.ramMegabytes)),
                        "screen_width": .int(Int(inv.screenWidth)),
                        "screen_height": .int(Int(inv.screenHeight)),
                        "color_depth": .int(Int(inv.colorDepthBits)),
                        "is_screen_locked": .bool(inv.isScreenLocked),
                        "agent_version": .string(inv.networkAssistantVersion),
                        "ip_address": .string(inv.ipAddress),
                        "appletalk_address": .string(inv.appleTalkAddress),
                        "mounted_volumes": .array(inv.mountedVolumes.map { .string($0) }),
                    ])

                case "ping":
                    let rtt = try await managed.session.ping()
                    let ms = Double(rtt.components.seconds) * 1000.0
                        + Double(rtt.components.attoseconds) / 1e15
                    return .object([
                        "action": .string("ping"),
                        "target": .string(managed.target),
                        "rtt_ms": .double((ms * 100.0).rounded() / 100.0),
                    ])

                case "message":
                    let body = p["body"]?.stringValue ?? p["message"]?.stringValue ?? p["text"]?.stringValue ?? ""
                    guard !body.isEmpty else {
                        throw AfterTalkMCPError.invalidArgument("Action 'message' requires params.body (or params.text).")
                    }
                    let status = try await managed.session.sendMessage(body)
                    return self.encodeANAStatusReply(action: lowerAction, target: managed.target, status: status)

                case "lock":
                    let msg = p["message"]?.stringValue ?? p["text"]?.stringValue ?? "Screen locked by Administrator."
                    let status = try await managed.session.setScreenLocked(true, message: msg)
                    return self.encodeANAStatusReply(action: lowerAction, target: managed.target, status: status)

                case "unlock":
                    let status = try await managed.session.setScreenLocked(false)
                    return self.encodeANAStatusReply(action: lowerAction, target: managed.target, status: status)

                case "launch":
                    let app = p["app"]?.stringValue ?? p["name"]?.stringValue ?? ""
                    guard !app.isEmpty else {
                        throw AfterTalkMCPError.invalidArgument("Action 'launch' requires params.app (application name).")
                    }
                    let path = p["path"]?.stringValue
                    let exact = p["exact_path"]?.boolValue ?? false
                    let status = try await managed.session.openApplication(app, path: path, useExactPath: exact)
                    return self.encodeANAStatusReply(action: lowerAction, target: managed.target, status: status)

                case "empty_trash":
                    let status = try await managed.session.emptyTrash()
                    return self.encodeANAStatusReply(action: lowerAction, target: managed.target, status: status)

                case "logout":
                    let status = try await managed.session.logoutUser()
                    return self.encodeANAStatusReply(action: lowerAction, target: managed.target, status: status)

                case "restart":
                    let force = p["force"]?.boolValue ?? false
                    let status = try await managed.session.restart(force: force)
                    return self.encodeANAStatusReply(action: lowerAction, target: managed.target, status: status)

                case "shutdown":
                    let force = p["force"]?.boolValue ?? false
                    let status = try await managed.session.shutDown(force: force)
                    return self.encodeANAStatusReply(action: lowerAction, target: managed.target, status: status)

                case "sleep":
                    let status = try await managed.session.sleep()
                    return self.encodeANAStatusReply(action: lowerAction, target: managed.target, status: status)

                case "wake":
                    let status = try await managed.session.wake()
                    return self.encodeANAStatusReply(action: lowerAction, target: managed.target, status: status)

                case "rename":
                    let newName = p["new_name"]?.stringValue ?? p["name"]?.stringValue ?? ""
                    guard !newName.isEmpty else {
                        throw AfterTalkMCPError.invalidArgument("Action 'rename' requires params.new_name.")
                    }
                    let status = try await managed.session.renameComputer(newName)
                    return self.encodeANAStatusReply(action: lowerAction, target: managed.target, status: status)

                default:
                    throw AfterTalkMCPError.invalidArgument(
                        "Unknown ANA action '\(action)'. Expected status, privileges, inventory, ping, message, lock, unlock, launch, empty_trash, logout, restart, shutdown, sleep, wake, rename, wol, or disconnect."
                    )
                }
            }
            if createdTemporary {
                await managed.session.disconnect()
            }
            return result
        } catch {
            if isNew {
                await endANASession(managed)
            }
            throw error
        }
    }

    // MARK: - ANA Session Lifecycle & Shared Helpers

    func closeANASession(id: String) async -> Bool {
        guard let existing = anaSessions.removeValue(forKey: id) else {
            return false
        }
        if let chat = existing.activeChat {
            await chat.close()
        }
        await existing.session.disconnect()
        return true
    }

    func closeAllANASessions() async {
        let all = anaSessions
        anaSessions.removeAll()
        for entry in all.values {
            if let chat = entry.activeChat {
                await chat.close()
            }
            await entry.session.disconnect()
        }
    }

    func acquireANASession(
        target: String?,
        anaSessionID: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double,
        keepSession: Bool
    ) async throws -> (managed: ManagedANASession, createdTemporary: Bool, isNew: Bool) {
        if let sid = anaSessionID, !sid.isEmpty {
            guard let existing = anaSessions[sid], await existing.session.connected else {
                anaSessions.removeValue(forKey: sid)
                throw AfterTalkMCPError.invalidArgument("ANA session '\(sid)' not found or closed. Pass 'target' to establish a new session.")
            }
            // Re-fetch after suspension so a concurrent chat mutation or close is not clobbered.
            guard var fresh = anaSessions[sid] else {
                throw AfterTalkMCPError.invalidArgument("ANA session '\(sid)' not found or closed. Pass 'target' to establish a new session.")
            }
            fresh.lastUsed = Date()
            anaSessions[sid] = fresh
            return (fresh, false, false)
        }

        let host = try requireANATarget(target: target, transport: transport)
        let (username, resolvedPassword, _) = credentials?.resolve() ?? (nil, nil, true)
        let effectivePassword: String
        if let pw = resolvedPassword, !pw.isEmpty {
            effectivePassword = pw
        } else if let pw = credentials?.passwordWithoutUsername(), !pw.isEmpty {
            // Classic ANA workstations have a password but no user name.
            effectivePassword = pw
        } else {
            effectivePassword = ANAConstants.defaultClassicPassword
        }
        let effectiveUser = username ?? ""
        let timeoutDur = MCPArgument.duration(seconds: timeoutSeconds, minimumMilliseconds: 500)

        let session: ANASession
        let transportLabel: String
        let targetLabel: String

        if isANAUDP(target: host, transport: transport) {
            let (h, port) = parseANAHostPort(host, defaultPort: transport?.port ?? ANAConstants.udpPort)
            session = try await ANAClient.connectUDP(
                host: h,
                port: port,
                username: effectiveUser,
                password: effectivePassword,
                requestTimeout: timeoutDur
            )
            transportLabel = "udp"
            targetLabel = "\(h):\(port)"
        } else {
            let tx = try resolveAppleTalkTransport(transport)
            let opened = try await openDatagramIO(transport: tx, replySocket: ANAConstants.ddpSocket)
            do {
                let (localAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                    interface: opened.interface,
                    io: opened.io,
                    replySocket: ANAConstants.ddpSocket,
                    fetchZoneList: false,
                    probeTimeout: .milliseconds(350)
                )
                let boundLocal = AppleTalkAddress(
                    network: localAddr.network,
                    node: localAddr.node,
                    socket: ANAConstants.ddpSocket
                )
                let endpoint: ANAClientEndpoint
                if let parsed = try? AddressParser.parseAddress(host) {
                    let sock = parsed.socket != 0 ? parsed.socket : ANAConstants.ddpSocket
                    endpoint = ANAClientEndpoint(
                        name: host,
                        nbpType: ANAConstants.primaryNBPType,
                        zone: "*",
                        address: AppleTalkAddress(network: parsed.network, node: parsed.node, socket: sock),
                        interface: opened.interface
                    )
                } else {
                    let found = try await ANAClient.discoverClients(
                        io: opened.io,
                        localAddress: boundLocal,
                        replySocket: ANAConstants.ddpSocket,
                        router: discovery.router,
                        zones: discovery.zones,
                        targetZone: nil,
                        interface: opened.interface,
                        timeout: timeoutDur
                    )
                    guard let match = found.first(where: { $0.name.caseInsensitiveCompare(host) == .orderedSame }) else {
                        throw AfterTalkMCPError.operationFailed("ANA workstation '\(host)' not found via NBP 'MLS 2.0'.")
                    }
                    endpoint = match
                }
                session = try await ANAClient.connect(
                    to: endpoint,
                    over: opened.io,
                    localAddress: boundLocal,
                    username: effectiveUser,
                    password: effectivePassword,
                    requestTimeout: timeoutDur,
                    closeIOOnTeardown: true
                )
                transportLabel = "ethertalk"
                targetLabel = endpoint.name
            } catch {
                await opened.io.close()
                throw error
            }
        }

        let sid: String
        if keepSession {
            sid = "ana_\(nextANASessionNumber)"
            nextANASessionNumber += 1
        } else {
            sid = "ana_ephemeral"
        }
        let managed = ManagedANASession(
            id: sid,
            session: session,
            target: targetLabel,
            transportType: transportLabel,
            lastUsed: Date()
        )
        if keepSession {
            anaSessions[sid] = managed
            return (managed, false, true)
        }
        return (managed, true, true)
    }

    /// Closes a session that the failing call had just opened. The caller never learned its ID, so
    /// nobody else could close it, and the Mac would stay under control.
    func endANASession(_ managed: ManagedANASession) async {
        anaSessions[managed.id] = nil
        await managed.session.disconnect()
    }

    private func requireANATarget(target: String?, transport: TransportSpec?) throws -> String {
        if let t = target?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            return t
        }
        if let h = transport?.host?.trimmingCharacters(in: .whitespacesAndNewlines), !h.isEmpty {
            return h
        }
        throw AfterTalkMCPError.invalidArgument("Provide 'target' (IPv4 host[:port], AppleTalk address, or NBP name) or an active 'ana_session_id'.")
    }

    private func isANAUDP(target: String, transport: TransportSpec?) -> Bool {
        if let t = transport?.type?.lowercased() {
            if t == "udp" || t == "tcp" || t == "ip" { return true }
            if t == "ethertalk" || t == "appletalk" || t == "ltoudp" || t == "aurp" || t == "tashtalk" { return false }
        }
        if let iface = transport?.interface, !iface.isEmpty { return false }
        if (try? AddressParser.parseAddress(target)) != nil { return false }
        let hostPart = target.split(separator: ":", maxSplits: 1).first.map(String.init) ?? target
        if hostPart == "localhost" || hostPart.contains(".") {
            return true
        }
        return false
    }

    private func parseANAHostPort(_ raw: String, defaultPort: UInt16) -> (host: String, port: UInt16) {
        let parts = raw.split(separator: ":", maxSplits: 1)
        if parts.count == 2, let p = UInt16(parts[1]) {
            return (String(parts[0]), p)
        }
        return (raw, defaultPort)
    }

    private nonisolated func encodeANAEndpoint(_ ep: ANAClientEndpoint, discovery: ANADiscoveryReply?) -> Value {
        let transportStr: String
        let addrStr: String
        switch ep.transportAddress {
        case .udp(let host, let port):
            transportStr = "udp"
            addrStr = "\(host):\(port)"
        case .appleTalk(let at):
            transportStr = "ethertalk"
            addrStr = "\(at.network).\(at.node).\(at.socket)"
        }
        var dict: [String: Value] = [
            "name": .string(ep.name),
            "transport": .string(transportStr),
            "address": .string(addrStr),
            "zone": .string(ep.zone),
            "nbp_type": .string(ep.nbpType),
        ]
        if let discovery {
            dict["computer_name"] = .string(discovery.computerName)
            dict["ip_address"] = .string(discovery.ipString)
            dict["subnet_mask"] = .string(ANANetAddress.formatIPv4(discovery.subnetMask))
            dict["version_tag"] = .int(Int(discovery.versionTag))
        }
        return .object(dict)
    }

    private nonisolated func encodeANAStatus(_ st: ANAWorkstationStatus) -> Value {
        .object([
            "computer_name": .string(st.computerName),
            "user_name": .string(st.currentUser),
            "frontmost_application": .string(st.frontmostApplication),
            "zone_name": .string(st.zoneName),
            "activity": .string("\(st.activity)"),
            "is_busy": .bool(st.isBusy),
            "attention_requested": .bool(st.attentionRequested),
            "status_flags": .int(Int(st.statusFlags)),
            "idle_ticks": .int(Int(st.idleTicks)),
            "privileges_raw": .int(Int(st.privileges.rawValue)),
        ])
    }

    private nonisolated func encodeANAStatusReply(action: String, target: String, status: ANAStatusCode) -> Value {
        .object([
            "action": .string(action),
            "target": .string(target),
            "status": .string("\(status)"),
            "ok": .bool(status == .ok),
        ])
    }

    // MARK: - Real-Time Two-Way Text Chat (`ana_chat`, opcodes `0x0035` / `0x0036`)

    public func anaChat(
        action: String,
        target: String?,
        anaSessionID: String?,
        message: String?,
        adminName: String?,
        sinceSequence: UInt64?,
        waitSeconds: Double?,
        disconnectSession: Bool,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value {
        let lowerAction = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let effectiveAdmin = {
            let trimmed = adminName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? "AfterTalk" : trimmed
        }()
        let cursor = sinceSequence ?? 0
        let waitDurationSecs = max(0.0, min(waitSeconds ?? 0.0, 30.0))

        switch lowerAction {
        case "start":
            let (managed, _, isNew) = try await acquireANASession(
                target: target,
                anaSessionID: anaSessionID,
                transport: transport,
                credentials: credentials,
                timeoutSeconds: timeoutSeconds,
                keepSession: true
            )
            do {
                let chat: ANAChatSession
                if let existing = anaSessions[managed.id]?.activeChat, await existing.state == .active {
                    chat = existing
                } else {
                    chat = try await managed.session.startTextChat(adminName: effectiveAdmin)
                    anaSessions[managed.id]?.activeChat = chat
                }
                var sentMessages: [ANAChatMessage] = []
                if let initial = message, !initial.isEmpty {
                    sentMessages = try await chat.sendMessage(initial)
                }
                if waitDurationSecs > 0 {
                    await waitForRemoteChatActivity(chat: chat, sinceSequence: cursor, maxSeconds: waitDurationSecs)
                }
                return await encodeANAChatSnapshot(
                    action: lowerAction,
                    managed: managed,
                    chat: chat,
                    sinceSequence: cursor,
                    sent: sentMessages
                )
            } catch {
                if isNew {
                    await endANASession(managed)
                }
                throw error
            }

        case "send":
            guard let msgText = message, !msgText.isEmpty else {
                throw AfterTalkMCPError.invalidArgument("Action 'send' requires a non-empty 'message'.")
            }
            let (managed, _, isNew) = try await acquireANASession(
                target: target,
                anaSessionID: anaSessionID,
                transport: transport,
                credentials: credentials,
                timeoutSeconds: timeoutSeconds,
                keepSession: true
            )
            do {
                let chat: ANAChatSession
                if let existing = anaSessions[managed.id]?.activeChat, await existing.state == .active {
                    chat = existing
                } else {
                    chat = try await managed.session.startTextChat(adminName: effectiveAdmin)
                    anaSessions[managed.id]?.activeChat = chat
                }
                let baselineSeq = await chat.messages.last?.sequence ?? cursor
                let sentMessages = try await chat.sendMessage(msgText)
                if waitDurationSecs > 0 {
                    let afterSentSeq = sentMessages.last?.sequence ?? baselineSeq
                    await waitForRemoteChatActivity(chat: chat, sinceSequence: afterSentSeq, maxSeconds: waitDurationSecs)
                }
                return await encodeANAChatSnapshot(
                    action: lowerAction,
                    managed: managed,
                    chat: chat,
                    sinceSequence: cursor,
                    sent: sentMessages
                )
            } catch {
                if isNew {
                    await endANASession(managed)
                }
                throw error
            }

        case "read":
            guard let sid = anaSessionID, !sid.isEmpty,
                  let managed = anaSessions[sid],
                  let chat = managed.activeChat else {
                throw AfterTalkMCPError.invalidArgument("No active Text Chat for ana_session_id '\(anaSessionID ?? "")'. Call ana_chat with action='start' first.")
            }
            if waitDurationSecs > 0 {
                await waitForRemoteChatActivity(chat: chat, sinceSequence: cursor, maxSeconds: waitDurationSecs)
            }
            return await encodeANAChatSnapshot(
                action: lowerAction,
                managed: managed,
                chat: chat,
                sinceSequence: cursor,
                sent: nil
            )

        case "close":
            guard let sid = anaSessionID, !sid.isEmpty,
                  let managed = anaSessions[sid] else {
                return .object([
                    "ok": .bool(true),
                    "action": .string("close"),
                    "closed": .bool(false),
                    "ana_session_id": .string(anaSessionID ?? ""),
                ])
            }
            let chat = managed.activeChat
            if let chat {
                await chat.close()
                anaSessions[sid]?.activeChat = nil
            }
            let snapshot: Value
            if let chat {
                snapshot = await encodeANAChatSnapshot(
                    action: lowerAction,
                    managed: managed,
                    chat: chat,
                    sinceSequence: cursor,
                    sent: nil
                )
            } else {
                snapshot = .object([
                    "ok": .bool(true),
                    "action": .string("close"),
                    "ana_session_id": .string(sid),
                    "target": .string(managed.target),
                    "state": .string(ANAChatState.closed.rawValue),
                ])
            }
            if disconnectSession {
                _ = await closeANASession(id: sid)
            }
            return snapshot

        default:
            throw AfterTalkMCPError.invalidArgument("Unknown ana_chat action '\(action)'. Expected start, send, read, or close.")
        }
    }

    private func waitForRemoteChatActivity(
        chat: ANAChatSession,
        sinceSequence: UInt64,
        maxSeconds: Double
    ) async {
        let deadline = ContinuousClock.now.advanced(by: MCPArgument.duration(seconds: maxSeconds, minimumMilliseconds: 50))
        let initialDraft = await chat.peerLiveText
        while ContinuousClock.now < deadline {
            let state = await chat.state
            let msgs = await chat.messages
            let hasNewRemote = msgs.contains { $0.sequence > sinceSequence && $0.sender == .remote }
            if hasNewRemote || state != .active {
                return
            }
            let draft = await chat.peerLiveText
            if !draft.isEmpty && draft != initialDraft {
                try? await Task.sleep(for: .milliseconds(150))
                if await chat.messages.contains(where: { $0.sequence > sinceSequence && $0.sender == .remote }) {
                    return
                }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func encodeANAChatSnapshot(
        action: String,
        managed: ManagedANASession,
        chat: ANAChatSession,
        sinceSequence: UInt64,
        sent: [ANAChatMessage]?
    ) async -> Value {
        let state = await chat.state
        let allMessages = await chat.messages
        let filtered = allMessages.filter { $0.sequence > sinceSequence }
        let peerDraft = await chat.peerLiveText
        let localLine = await chat.localLiveText
        let closeReason = await chat.closeReason
        let rxKeepalives = await chat.receivedKeepaliveCount
        let txKeepalives = await chat.sentKeepaliveCount

        let iso = ISO8601DateFormatter()
        let encodedMessages: [Value] = filtered.map { msg in
            .object([
                "sequence": .int(Int(msg.sequence)),
                "sender": .string(msg.sender.rawValue),
                "text": .string(msg.text),
                "timestamp": .string(iso.string(from: msg.timestamp)),
            ])
        }

        var obj: [String: Value] = [
            "ok": .bool(true),
            "action": .string(action),
            "ana_session_id": .string(managed.id),
            "target": .string(managed.target),
            "transport": .string(managed.transportType),
            "workstation_name": .string(chat.workstationName),
            "admin_name": .string(chat.adminName),
            "state": .string(state.rawValue),
            "peer_typing": .string(peerDraft),
            "local_live_line": .string(localLine),
            "messages": .array(encodedMessages),
            "message_count": .int(encodedMessages.count),
            "total_message_count": .int(allMessages.count),
            "last_sequence": .int(Int(allMessages.last?.sequence ?? 0)),
            "received_keepalives": .int(rxKeepalives),
            "sent_keepalives": .int(txKeepalives),
        ]
        if let closeReason {
            obj["close_reason"] = .string(closeReason.rawValue)
        }
        if let sent {
            obj["sent"] = .array(sent.map { .string($0.text) })
        }
        return .object(obj)
    }
}
#endif
import AFPSession
