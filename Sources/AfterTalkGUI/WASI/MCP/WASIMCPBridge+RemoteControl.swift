// WASIMCPBridge+RemoteControl.swift
// AfterTalkGUI
//
// `ana_*` and `ppc_*` tools: Apple Network Assistant and Program Linking.

#if os(WASI)

import Foundation
import AfterTalkClient
import AFPProtocol
import AFPSession
import AppleNetworkAssistant
import AppleScriptEngine
import AppleTalkCore
import PPCToolbox
import Shared
import Utilities

extension WASIMCPBridge {
    // MARK: - Apple Network Assistant Tools (`ana_*`)

    func handleANADiscover(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let zone = args["zone"]?.stringValue ?? "*"
        let timeoutSec = min(10.0, max(0.3, args["timeout_seconds"]?.doubleValue ?? 2.0))

        let node = WASIVirtualEnvironment.node
        _ = try await node.start()
        let endpoints = try await ANAClient.discoverClients(
            on: node,
            zone: zone,
            interface: "wasm0",
            timeout: .milliseconds(Int((timeoutSec * 1000.0).rounded())),
            interval: .milliseconds(350)
        )

        let items: [WASIJSONValue] = endpoints.map { ep in
            .object([
                "name": .string(ep.name),
                "nbp_type": .string(ep.nbpType),
                "zone": .string(ep.zone),
                "address": .string(ep.addressString),
                "interface": "wasm0",
            ])
        }
        return .successJSON(.object([
            "count": .int(endpoints.count),
            "workstations": .array(items),
        ]))
    }

    // MARK: - Program Linking / PPC Toolbox (`ppc_*`)

    func handlePPCListPorts(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let target = try reqString(args, "target")
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitProto = (args["protocol"]?.stringValue ?? "").lowercased()

        // Route `eppc://` URLs or explicit TCP/eppc targets over virtual TCP 3031 (`EPPCClient`),
        // and AppleTalk NBP / `net.node` targets over ADSP (`PPCClient.listPorts`).
        let isEPPC: Bool = {
            if explicitProto == "eppc" || explicitProto == "tcp" { return true }
            if trimmed.lowercased().hasPrefix("eppc://") { return true }
            let parts = trimmed.split(separator: ".")
            if parts.count == 4, parts.allSatisfy({ UInt8($0) != nil }) { return true }
            return false
        }()

        let transportLabel: String
        let hostLabel: String
        let ports: [PortInfoRec]

        if isEPPC {
            var hostPort = trimmed
            if hostPort.lowercased().hasPrefix("eppc://") {
                hostPort = String(hostPort.dropFirst("eppc://".count))
            }
            if let slash = hostPort.firstIndex(of: "/") {
                hostPort = String(hostPort[..<slash])
            }
            var host = hostPort
            var port: UInt16 = PPCConstants.defaultEPPCPort
            if let colon = hostPort.lastIndex(of: ":"),
               let parsedPort = UInt16(hostPort[hostPort.index(after: colon)...]) {
                host = String(hostPort[..<colon])
                port = parsedPort
            }
            transportLabel = "eppc://\(host):\(port)"
            hostLabel = host
            ports = try await PlatformBridge.listEPPCPorts(host: host, port: port)
        } else {
            let resolved = try await resolveAppleTalkTarget(trimmed, defaultType: PPCConstants.nbpType)
            let node = WASIVirtualEnvironment.node
            _ = try await node.start()
            transportLabel = "appletalk://\(resolved.address.network).\(resolved.address.node).\(resolved.address.socket)"
            hostLabel = resolved.name
            ports = try await PPCClient.listPorts(on: resolved.address, using: node)
        }

        let portsJSON: [WASIJSONValue] = ports.map { info in
            .object([
                "name": .string(info.port.name),
                "kind": .string(info.port.kind.summary),
                "auth_required": .bool(info.authRequired),
            ])
        }

        return .successJSON(.object([
            "target": .string(hostLabel),
            "transport": .string(transportLabel),
            "count": .int(ports.count),
            "ports": .array(portsJSON),
        ]))
    }

    func handleANACommand(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let action = (try reqString(args, "action")).lowercased()
        let target = args["target"]?.stringValue
        let anaSessionID = args["ana_session_id"]?.stringValue
        let params = args["params"]?.objectValue ?? [:]
        let timeoutSec = min(15.0, max(1.0, args["timeout_seconds"]?.doubleValue ?? 4.0))

        if action == "disconnect" {
            guard let id = anaSessionID, let removed = anaSessions.removeValue(forKey: id) else {
                throw WASIMCPError.sessionNotFound(anaSessionID ?? "")
            }
            await removed.session.disconnect()
            return .successJSON(.object(["ana_session_id": .string(id), "disconnected": true]))
        }

        let (managed, isTemp) = try await acquireANASession(
            target: target,
            anaSessionID: anaSessionID,
            credentials: args["credentials"]?.objectValue,
            timeoutSeconds: timeoutSec,
            keepSession: anaSessionID != nil
        )
        defer {
            if isTemp {
                let s = managed.session
                Task { await s.disconnect() }
            }
        }

        switch action {
        case "status":
            let st = try await managed.session.pollStatus()
            return .successJSON(.object([
                "target": .string(managed.target),
                "computer_name": .string(st.computerName),
                "current_user": .string(st.currentUser),
                "frontmost_application": .string(st.frontmostApplication),
                "activity": .string(st.activity.description),
                "is_screen_locked": .bool(st.isScreenLocked),
                "os_version": .string(st.formattedOSVersion),
                "client_version": .string(st.formattedClientVersion),
            ]))

        case "privileges":
            let priv = try await managed.session.getPrivileges()
            return .successJSON(.object([
                "target": .string(managed.target),
                "raw_privileges": .int(Int(priv.rawValue)),
            ]))

        case "inventory":
            let inv = try await managed.session.fetchInventory()
            return .successJSON(.object([
                "target": .string(managed.target),
                "computer_name": .string(inv.computerName),
                "machine_model": .string(inv.machineModel),
                "cpu": .string(inv.cpuDescription),
                "ram_mb": .int(Int(inv.ramMegabytes)),
                "os_version": .string(inv.osVersion),
                "network_assistant_version": .string(inv.networkAssistantVersion),
                "appletalk_address": .string(inv.appleTalkAddress),
                "screen_width": .int(Int(inv.screenWidth)),
                "screen_height": .int(Int(inv.screenHeight)),
                "frontmost_application": .string(inv.frontmostApplication),
                "running_applications": .array(inv.runningApplications.map(WASIJSONValue.string)),
                "mounted_volumes": .array(inv.mountedVolumes.map(WASIJSONValue.string)),
            ]))

        case "ping":
            let rtt = try await managed.session.ping()
            return .successJSON(.object([
                "target": .string(managed.target),
                "rtt_ms": .double(AEPPingStatistics.milliseconds(from: rtt)),
            ]))

        case "message":
            let title = params["title"]?.stringValue ?? "Message from AfterTalk"
            let body = params["body"]?.stringValue ?? ""
            let code = try await managed.session.sendMessage(body, title: title)
            return .successJSON(.object(["target": .string(managed.target), "status": .string(code.description)]))

        case "lock":
            let msg = params["message"]?.stringValue ?? "Screen locked by Administrator."
            let code = try await managed.session.setScreenLocked(true, message: msg)
            return .successJSON(.object(["target": .string(managed.target), "locked": true, "status": .string(code.description)]))

        case "unlock":
            let code = try await managed.session.setScreenLocked(false)
            return .successJSON(.object(["target": .string(managed.target), "locked": false, "status": .string(code.description)]))

        case "launch":
            let app = params["app"]?.stringValue ?? params["name"]?.stringValue ?? ""
            guard !app.isEmpty else { throw WASIMCPError.invalidArgument("Provide params.app for action 'launch'.") }
            let code = try await managed.session.openApplication(
                app,
                path: params["path"]?.stringValue,
                useExactPath: params["exact_path"]?.boolValue ?? false
            )
            return .successJSON(.object(["target": .string(managed.target), "launched": .string(app), "status": .string(code.description)]))

        case "empty_trash":
            let code = try await managed.session.emptyTrash()
            return .successJSON(.object(["target": .string(managed.target), "status": .string(code.description)]))

        case "restart":
            let code = try await managed.session.restart(force: params["force"]?.boolValue ?? false)
            return .successJSON(.object(["target": .string(managed.target), "status": .string(code.description)]))

        case "shutdown":
            let code = try await managed.session.shutDown(force: params["force"]?.boolValue ?? false)
            return .successJSON(.object(["target": .string(managed.target), "status": .string(code.description)]))

        case "sleep":
            let code = try await managed.session.sleep()
            return .successJSON(.object(["target": .string(managed.target), "status": .string(code.description)]))

        default:
            throw WASIMCPError.invalidArgument("Unsupported ana_command action '\(action)'.")
        }
    }

    func handleANAScreenshot(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let target = args["target"]?.stringValue
        let anaSessionID = args["ana_session_id"]?.stringValue
        let controlMode = args["control_mode"]?.boolValue ?? false
        let keepSession = (args["keep_session"]?.boolValue ?? false) || controlMode || (anaSessionID != nil)
        let refresh = args["refresh"]?.boolValue ?? false
        let useTileProtocol = args["use_tile_protocol"]?.boolValue
        let timeoutSec = min(15.0, max(1.0, args["timeout_seconds"]?.doubleValue ?? 5.0))
        let maxWidth = args["max_width"]?.intValue
        let maxHeight = args["max_height"]?.intValue

        // If the GUI already has an active Remote Screen window observing this exact machine
        // and caller only wants a read-only snapshot, return its live composited framebuffer directly.
        if !controlMode && anaSessionID == nil,
           let target,
           let openWin = boundAppState?.anaService.remoteWindows.first(where: {
               $0.isOpen && ($0.computerName.caseInsensitiveCompare(target) == .orderedSame || $0.addressString == target)
           }),
           let fb = openWin.framebuffer,
           let png = fb.toPNG()
        {
            let payload: WASIJSONValue = .object([
                "target": .string(openWin.computerName),
                "source": "gui_remote_window",
                "width": .int(fb.width),
                "height": .int(fb.height),
                "output_width": .int(fb.width),
                "output_height": .int(fb.height),
                "bit_depth": .int(Int(fb.bitDepth)),
                "is_screen_locked": .bool(fb.isScreenLocked),
                "png_bytes": .int(png.count),
            ])
            return .successJSON(payload, extraContent: [.imagePNG(png)])
        }

        let (managed, isTemp) = try await acquireANASession(
            target: target,
            anaSessionID: anaSessionID,
            credentials: args["credentials"]?.objectValue,
            timeoutSeconds: timeoutSec,
            keepSession: keepSession
        )

        do {
            let capture = try await managed.session.captureScreenshot(
                controlMode: controlMode ? .controlShared : .observe,
                useTileProtocol: useTileProtocol,
                timeout: .milliseconds(Int((timeoutSec * 1000.0).rounded())),
                maxWidth: maxWidth,
                maxHeight: maxHeight,
                keepObserving: keepSession,
                requestRefresh: refresh
            )
            if isTemp {
                await managed.session.disconnect()
            }
            let payload: WASIJSONValue = .object([
                "target": .string(managed.target),
                "ana_session_id": keepSession ? .string(managed.id) : .null,
                "control_mode": .bool(controlMode),
                "width": .int(capture.width),
                "height": .int(capture.height),
                "output_width": .int(capture.outputWidth),
                "output_height": .int(capture.outputHeight),
                "bit_depth": .int(Int(capture.bitDepth)),
                "frames_applied": .int(capture.framesApplied),
                "tiles_updated": .int(capture.tilesUpdated),
                "is_screen_locked": .bool(capture.isScreenLocked),
                "png_bytes": .int(capture.pngData.count),
            ])
            return .successJSON(payload, extraContent: [.imagePNG(capture.pngData)])
        } catch {
            if isTemp {
                await managed.session.disconnect()
            }
            throw error
        }
    }

    func handleANAInput(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let action = (try reqString(args, "action")).lowercased()
        let target = args["target"]?.stringValue
        let anaSessionID = args["ana_session_id"]?.stringValue
        let keepSession = args["keep_session"]?.boolValue ?? true
        let captureScreenshot = args["capture_screenshot"]?.boolValue ?? false
        let settleMs = max(0, min(5000, args["settle_ms"]?.intValue ?? 250))
        let timeoutSec = min(15.0, max(1.0, args["timeout_seconds"]?.doubleValue ?? 5.0))
        let mods = try ANAAdbKeyMapper.parseModifiers(args["modifiers"]?.arrayValue?.compactMap(\.stringValue) ?? [])

        let (managed, isTemp) = try await acquireANASession(
            target: target,
            anaSessionID: anaSessionID,
            credentials: args["credentials"]?.objectValue,
            timeoutSeconds: timeoutSec,
            keepSession: keepSession
        )

        do {
            let observing = await managed.session.isObserving
            let currentMode = await managed.session.screenControlMode
            if !observing || currentMode == .observe {
                _ = try await managed.session.startObserving(controlMode: .controlShared)
            }

            switch action {
            case "move":
                let x = UInt16(clamping: try reqInt(args, "x"))
                let y = UInt16(clamping: try reqInt(args, "y"))
                try await managed.session.sendMove(x: x, y: y, modifiers: mods)
            case "click":
                let x = UInt16(clamping: try reqInt(args, "x"))
                let y = UInt16(clamping: try reqInt(args, "y"))
                try await managed.session.sendClick(x: x, y: y, modifiers: mods)
            case "double_click":
                let x = UInt16(clamping: try reqInt(args, "x"))
                let y = UInt16(clamping: try reqInt(args, "y"))
                try await managed.session.sendDoubleClick(x: x, y: y, modifiers: mods)
            case "drag":
                let x = UInt16(clamping: try reqInt(args, "x"))
                let y = UInt16(clamping: try reqInt(args, "y"))
                let toX = UInt16(clamping: try reqInt(args, "to_x"))
                let toY = UInt16(clamping: try reqInt(args, "to_y"))
                let steps = args["steps"]?.intValue ?? 8
                try await managed.session.sendDrag(fromX: x, fromY: y, toX: toX, toY: toY, steps: steps, modifiers: mods)
            case "key":
                let key = try reqString(args, "key")
                _ = try await managed.session.sendKeyCombo(key: key, modifiers: mods)
            case "type":
                let text = try reqString(args, "text")
                _ = try await managed.session.typeText(text)
            default:
                throw WASIMCPError.invalidArgument("Unsupported ana_input action '\(action)'.")
            }

            var extra: [WASIMCPContentBlock] = []
            var payloadObj: [String: WASIJSONValue] = [
                "target": .string(managed.target),
                "ana_session_id": keepSession ? .string(managed.id) : .null,
                "action": .string(action),
                "ok": true,
            ]

            if captureScreenshot {
                if settleMs > 0 {
                    try? await Task.sleep(for: .milliseconds(settleMs))
                }
                let capture = try await managed.session.captureScreenshot(
                    controlMode: .controlShared,
                    timeout: .milliseconds(Int((timeoutSec * 1000.0).rounded())),
                    maxWidth: args["max_width"]?.intValue,
                    maxHeight: args["max_height"]?.intValue,
                    keepObserving: keepSession,
                    requestRefresh: true
                )
                payloadObj["width"] = .int(capture.width)
                payloadObj["height"] = .int(capture.height)
                payloadObj["png_bytes"] = .int(capture.pngData.count)
                extra.append(.imagePNG(capture.pngData))
            }

            if isTemp {
                await managed.session.disconnect()
            }
            return .successJSON(.object(payloadObj), extraContent: extra)
        } catch {
            if isTemp {
                await managed.session.disconnect()
            }
            throw error
        }
    }
}

#endif
