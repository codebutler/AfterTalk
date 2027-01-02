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

    /// `ana_command` actions permitted even for read-only MCP clients. They can open sessions, with
    /// `ana_screenshot`, so they can also close those that such a client opened.
    public nonisolated static let readOnlyANACommands: Set<String> = [
        "status", "privileges", "inventory", "ping", "disconnect",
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

        let effectiveZone = zone ?? "*"
        return try await withClient(
            transport: transport,
            replySocket: ANAConstants.ddpSocket,
            setup: AppleTalkClientSetup(zones: effectiveZone == "*" ? .all : .own)
        ) { client in
            let endpoints = try await ANAClient.discoverClients(
                io: client.io,
                localAddress: client.address,
                replySocket: client.socket,
                router: client.router,
                zones: client.discovery.zones,
                targetZone: effectiveZone == "*" ? nil : effectiveZone,
                interface: client.interface,
                timeout: timeoutDur
            )
            let rows: [Value] = endpoints.map { ep in
                encodeANAEndpoint(ep, discovery: nil)
            }
            return .object([
                "transport": .string("ethertalk"),
                "interface": .string(client.interface),
                "zone": .string(effectiveZone),
                "count": .int(rows.count),
                "workstations": .array(rows),
            ])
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
            guard MCPStoredSecrets.areAllowed || anaSessions[sid]?.isFromReadOnlyClient != false else {
                throw AfterTalkMCPError.readOnlyMode("disconnect of a session that another client opened")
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
}
#endif
