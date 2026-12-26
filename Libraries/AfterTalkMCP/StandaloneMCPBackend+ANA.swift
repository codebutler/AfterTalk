// StandaloneMCPBackend+ANA.swift
// AfterTalkMCP
//
// Apple Network Assistant (ANA 3.6–4.0) & Apple Remote Desktop (ARD 1.0–1.2)
// `NetCommander` MCP backend implementation supporting both:
// - Native AppleTalk DDP on static socket `0x27` (39) with DDP protocol type `0xAF` (175)
//   and NBP `"MLS 2.0"` discovery (EtherTalk, LToUDP, AURP, TashTalk).
// - IPv4 UDP port `3283` (`0x0CD3`).
//
// Exposes workstation discovery (`ana_discover`), admin/status commands (`ana_command`),
// live remote PNG screen capture (`ana_screenshot`), and opcode `0x20` remote mouse &
// keyboard control (`ana_input`), with persistent session pooling and per-machine
// serialization via `MachineCoordinator`.

#if !os(WASI)
import Foundation
import MCP
import AppleTalkCore
import AppleNetworkAssistant
import Shared

extension StandaloneMCPBackend {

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
        let timeoutDur = Duration.milliseconds(max(300, Int((timeoutSeconds * 1000.0).rounded())))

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

        // AppleTalk DDP discovery via NBP `"MLS 2.0"` on static socket 0x27.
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

        // Explicit disconnect of a cached ANA session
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

        // Wake-on-LAN (`0x1388` over UDP 3283) does not authenticate a session
        if lowerAction == "wol" {
            let mac = p["mac"]?.stringValue ?? target ?? ""
            let parts = mac.split(whereSeparator: { $0 == ":" || $0 == "-" })
            let bytes = parts.compactMap { UInt8($0, radix: 16) }
            guard bytes.count == 6 else {
                throw AfterTalkMCPError.invalidArgument("Action 'wol' requires a 6-octet MAC address in 'target' or params.mac (e.g. '08:00:07:12:34:81').")
            }
            let bcast = p["broadcast"]?.stringValue ?? "255.255.255.255"
            let port = UInt16(p["port"]?.intValue ?? Int(transport?.port ?? ANAConstants.udpPort))
            try await ANAClient.sendWakeOnLAN(macAddress: bytes, broadcastHost: bcast, port: port)
            return .object([
                "action": .string("wol"),
                "mac": .string(mac),
                "broadcast": .string(bcast),
                "port": .int(Int(port)),
                "ok": .bool(true),
            ])
        }

        // Unauthenticated status beacon when no session ID is provided over UDP
        if lowerAction == "status" && (anaSessionID == nil || anaSessionID!.isEmpty) {
            let host = try requireANATarget(target: target, transport: transport)
            let timeoutDur = Duration.milliseconds(max(500, Int((timeoutSeconds * 1000.0).rounded())))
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

        let (managed, createdTemporary) = try await acquireANASession(
            target: target,
            anaSessionID: anaSessionID,
            transport: transport,
            credentials: credentials,
            timeoutSeconds: timeoutSeconds,
            keepSession: anaSessionID != nil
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
                    return .object([
                        "action": .string("inventory"),
                        "target": .string(managed.target),
                        "computer_name": .string(inv.computerName),
                        "user_name": .string(inv.currentUser),
                        "frontmost_application": .string(inv.frontmostApplication),
                        "os_version": .string(inv.osVersion),
                        "machine_model": .string(inv.machineModel),
                        "cpu_description": .string(inv.cpuDescription),
                        "ram_mb": .int(Int(inv.ramMegabytes)),
                        "screen_width": .int(Int(inv.screenWidth)),
                        "screen_height": .int(Int(inv.screenHeight)),
                        "color_depth": .int(Int(inv.colorDepthBits)),
                        "is_screen_locked": .bool(inv.isScreenLocked),
                        "agent_version": .string(inv.networkAssistantVersion),
                        "ip_address": .string(inv.ipAddress),
                        "appletalk_address": .string(inv.appleTalkAddress),
                        "running_applications": .array(inv.runningApplications.map { .string($0) }),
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
                    let title = p["title"]?.stringValue ?? "Administrator"
                    let status = try await managed.session.sendMessage(body, title: title)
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
                        throw AfterTalkMCPError.invalidArgument("Action 'launch' requires params.app (application or document name).")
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
            if createdTemporary {
                await managed.session.disconnect()
            }
            throw error
        }
    }

    // MARK: - ANA Live Remote Screen Capture (`ana_screenshot`)

    public func anaScreenshot(
        target: String?,
        anaSessionID: String?,
        controlMode: Bool,
        keepSession: Bool,
        refresh: Bool,
        useTileProtocol: Bool?,
        timeoutSeconds: Double,
        maxWidth: Int?,
        maxHeight: Int?,
        transport: TransportSpec?,
        credentials: CredentialRef?
    ) async throws -> (payload: Value, pngData: Data) {
        let shouldPersist = keepSession || controlMode || (anaSessionID != nil && !anaSessionID!.isEmpty)
        let (managed, createdTemporary) = try await acquireANASession(
            target: target,
            anaSessionID: anaSessionID,
            transport: transport,
            credentials: credentials,
            timeoutSeconds: timeoutSeconds,
            keepSession: shouldPersist
        )

        do {
            let machineKey = "ana:\(managed.target)"
            let timeoutDur = Duration.milliseconds(max(500, Int((timeoutSeconds * 1000.0).rounded())))
            let capture = try await coordinator.withExclusiveAccess(for: machineKey) {
                try await managed.session.captureScreenshot(
                    controlMode: controlMode ? .controlShared : .observe,
                    useTileProtocol: useTileProtocol,
                    timeout: timeoutDur,
                    maxWidth: maxWidth,
                    maxHeight: maxHeight,
                    keepObserving: shouldPersist,
                    requestRefresh: refresh
                )
            }
            if createdTemporary {
                await managed.session.disconnect()
            }

            let cursorX: Value = capture.cursorPosition.h == ANAConstants.hiddenCursorSentinel
                ? .null : .int(Int(capture.cursorPosition.h))
            let cursorY: Value = capture.cursorPosition.h == ANAConstants.hiddenCursorSentinel
                ? .null : .int(Int(capture.cursorPosition.v))

            let payload: Value = .object([
                "target": .string(managed.target),
                "transport": .string(managed.transportType),
                "ana_session_id": shouldPersist ? .string(managed.id) : .null,
                "control_mode": .bool(controlMode),
                "width": .int(capture.width),
                "height": .int(capture.height),
                "output_width": .int(capture.outputWidth),
                "output_height": .int(capture.outputHeight),
                "bit_depth": .int(Int(capture.bitDepth)),
                "frames_applied": .int(capture.framesApplied),
                "tiles_updated": .int(capture.tilesUpdated),
                "cursor_x": cursorX,
                "cursor_y": cursorY,
                "cursor_visible": .bool(capture.cursorVisible),
                "is_screen_locked": .bool(capture.isScreenLocked),
                "png_bytes": .int(capture.pngData.count),
            ])
            return (payload, capture.pngData)
        } catch {
            if createdTemporary {
                await managed.session.disconnect()
            }
            throw error
        }
    }

    // MARK: - ANA Remote Mouse & Keyboard Control (`ana_input`)

    public func anaInput(
        target: String?,
        anaSessionID: String?,
        action: String,
        x: Int?,
        y: Int?,
        toX: Int?,
        toY: Int?,
        steps: Int?,
        key: String?,
        text: String?,
        modifiers: [String]?,
        captureScreenshot: Bool,
        settleMilliseconds: Int?,
        keepSession: Bool,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> (payload: Value, pngData: Data?) {
        let lowerAction = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let mods = try ANAAdbKeyMapper.parseModifiers(modifiers ?? [])
        let shouldPersist = keepSession || (anaSessionID != nil && !anaSessionID!.isEmpty)

        let (managed, createdTemporary) = try await acquireANASession(
            target: target,
            anaSessionID: anaSessionID,
            transport: transport,
            credentials: credentials,
            timeoutSeconds: timeoutSeconds,
            keepSession: shouldPersist
        )

        do {
            let machineKey = "ana:\(managed.target)"
            let (summaryFields, pngData): ([String: Value], Data?) = try await coordinator.withExclusiveAccess(for: machineKey) {
                // Ensure remote workstation has entered opcode `0x23` control mode before sending `0x20` input.
                let isObs = await managed.session.isObserving
                let curMode = await managed.session.screenControlMode
                if !isObs || curMode == .observe {
                    if isObs {
                        try? await managed.session.stopObserving()
                    }
                    _ = try await managed.session.startObserving(controlMode: .controlShared, useTileProtocol: nil)
                }

                var details: [String: Value] = [
                    "action": .string(lowerAction),
                    "target": .string(managed.target),
                    "ana_session_id": shouldPersist ? .string(managed.id) : .null,
                    "input_encrypted": .bool(managed.session.isInputEncrypted),
                ]

                switch lowerAction {
                case "move":
                    let px = try self.requireCoord(x, name: "x")
                    let py = try self.requireCoord(y, name: "y")
                    try await managed.session.sendMove(x: px, y: py, modifiers: mods)
                    details["x"] = .int(Int(px))
                    details["y"] = .int(Int(py))

                case "click":
                    let px = try self.requireCoord(x, name: "x")
                    let py = try self.requireCoord(y, name: "y")
                    try await managed.session.sendClick(x: px, y: py, modifiers: mods)
                    details["x"] = .int(Int(px))
                    details["y"] = .int(Int(py))

                case "double_click":
                    let px = try self.requireCoord(x, name: "x")
                    let py = try self.requireCoord(y, name: "y")
                    try await managed.session.sendDoubleClick(x: px, y: py, modifiers: mods)
                    details["x"] = .int(Int(px))
                    details["y"] = .int(Int(py))

                case "mouse_down":
                    let px = try self.requireCoord(x, name: "x")
                    let py = try self.requireCoord(y, name: "y")
                    try await managed.session.sendMouseEvent(
                        ANAMouseEvent(x: px, y: py, action: .buttonDown, buttonMask: 1, modifiers: mods)
                    )
                    details["x"] = .int(Int(px))
                    details["y"] = .int(Int(py))

                case "mouse_up":
                    let px = try self.requireCoord(x, name: "x")
                    let py = try self.requireCoord(y, name: "y")
                    try await managed.session.sendMouseEvent(
                        ANAMouseEvent(x: px, y: py, action: .buttonUp, buttonMask: 0, modifiers: mods)
                    )
                    details["x"] = .int(Int(px))
                    details["y"] = .int(Int(py))

                case "drag":
                    let sx = try self.requireCoord(x, name: "x")
                    let sy = try self.requireCoord(y, name: "y")
                    let dx = try self.requireCoord(toX, name: "to_x")
                    let dy = try self.requireCoord(toY, name: "to_y")
                    try await managed.session.sendDrag(
                        fromX: sx, fromY: sy, toX: dx, toY: dy,
                        steps: steps ?? 8, modifiers: mods
                    )
                    details["x"] = .int(Int(sx))
                    details["y"] = .int(Int(sy))
                    details["to_x"] = .int(Int(dx))
                    details["to_y"] = .int(Int(dy))

                case "key":
                    guard let key, !key.isEmpty else {
                        throw AfterTalkMCPError.invalidArgument("Action 'key' requires 'key' (e.g. 'return', 'tab', 'escape', 'o').")
                    }
                    let loc = ANAQuickDrawPoint(
                        x: Int16(clamping: x ?? 0),
                        y: Int16(clamping: y ?? 0)
                    )
                    let resolved = try await managed.session.sendKeyCombo(key: key, modifiers: mods, location: loc)
                    details["key"] = .string(key)
                    details["adb_key_code"] = .int(Int(resolved.virtualKeyCode))
                    details["mac_roman_char"] = .int(Int(resolved.macRomanChar))

                case "type":
                    guard let text, !text.isEmpty else {
                        throw AfterTalkMCPError.invalidArgument("Action 'type' requires non-empty 'text'.")
                    }
                    let loc = ANAQuickDrawPoint(
                        x: Int16(clamping: x ?? 0),
                        y: Int16(clamping: y ?? 0)
                    )
                    let count = try await managed.session.typeText(text, location: loc)
                    details["characters_typed"] = .int(count)

                default:
                    throw AfterTalkMCPError.invalidArgument(
                        "Unknown ANA input action '\(action)'. Expected move, click, double_click, mouse_down, mouse_up, drag, key, or type."
                    )
                }

                var capturedPNG: Data? = nil
                if captureScreenshot {
                    let settleMs = max(50, min(5000, settleMilliseconds ?? 250))
                    try? await Task.sleep(for: .milliseconds(settleMs))
                    let shot = try await managed.session.captureScreenshot(
                        controlMode: .controlShared,
                        timeout: Duration.milliseconds(max(500, Int((timeoutSeconds * 1000.0).rounded()))),
                        keepObserving: shouldPersist,
                        requestRefresh: true
                    )
                    capturedPNG = shot.pngData
                    details["screenshot_width"] = .int(shot.width)
                    details["screenshot_height"] = .int(shot.height)
                    details["screenshot_png_bytes"] = .int(shot.pngData.count)
                }

                details["ok"] = .bool(true)
                return (details, capturedPNG)
            }

            if createdTemporary {
                await managed.session.disconnect()
            }
            return (.object(summaryFields), pngData)
        } catch {
            if createdTemporary {
                await managed.session.disconnect()
            }
            throw error
        }
    }

    // MARK: - ANA Session Lifecycle & Helpers

    func closeANASession(id: String) async -> Bool {
        guard let existing = anaSessions.removeValue(forKey: id) else {
            return false
        }
        await existing.session.disconnect()
        return true
    }

    func closeAllANASessions() async {
        let all = anaSessions
        anaSessions.removeAll()
        for entry in all.values {
            await entry.session.disconnect()
        }
    }

    private func acquireANASession(
        target: String?,
        anaSessionID: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double,
        keepSession: Bool
    ) async throws -> (managed: ManagedANASession, createdTemporary: Bool) {
        if let sid = anaSessionID, !sid.isEmpty {
            guard var existing = anaSessions[sid], await existing.session.connected else {
                anaSessions.removeValue(forKey: sid)
                throw AfterTalkMCPError.invalidArgument("ANA session '\(sid)' not found or closed. Pass 'target' to establish a new session.")
            }
            existing.lastUsed = Date()
            anaSessions[sid] = existing
            return (existing, false)
        }

        let host = try requireANATarget(target: target, transport: transport)
        let (username, resolvedPassword, _) = credentials?.resolve() ?? (nil, nil, true)
        let effectivePassword: String
        if let pw = resolvedPassword, !pw.isEmpty {
            effectivePassword = pw
        } else if let env = ProcessInfo.processInfo.environment["AFTERTALK_PASSWORD"], !env.isEmpty {
            effectivePassword = env
        } else {
            effectivePassword = ANAConstants.defaultClassicPassword
        }
        let effectiveUser = username ?? ""
        let timeoutDur = Duration.milliseconds(max(500, Int((timeoutSeconds * 1000.0).rounded())))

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
            return (managed, false)
        }
        return (managed, true)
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
        // Heuristic: IPv4 dotted quad or host:port -> UDP 3283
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

    private nonisolated func requireCoord(_ value: Int?, name: String) throws -> UInt16 {
        guard let value, value >= 0, value <= Int(UInt16.max) else {
            throw AfterTalkMCPError.invalidArgument("Coordinate '\(name)' must be an integer between 0 and 65535.")
        }
        return UInt16(value)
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
