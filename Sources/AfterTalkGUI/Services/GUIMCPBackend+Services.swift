// GUIMCPBackend+Services.swift
// AfterTalkGUI
//
// Live GUI-mirrored background service lifecycle (`service_list`, `service_start`,
// `service_stop`). A `service_start` with settings goes to `StandaloneMCPBackend`, so the
// settings the user saved in the app stay as they are.
// The status is in `GUIMCPBackend+ServiceStatus.swift`, the actions in `GUIMCPBackend+ServiceActions.swift`.

import Foundation
import MCP
import AfterTalkDaemon
import AfterTalkMCP
import AppleTalkCore
import Shared

extension GUIMCPBackend {

    // MARK: - Canonical Service Mapping

    private static func canonicalGUIServiceID(for kind: String) -> String? {
        switch kind.lowercased() {
        case "afp_server", "file_sharing": return "gui:file_sharing"
        case "backup": return "gui:backup"
        case "print_server", "print", "lpr": return "gui:print_sharing"
        case "airprint_bridge", "airprint": return "gui:airprint_bridge"
        case "router": return "gui:router"
        case "macip": return "gui:macip"
        case "time_server": return "gui:time_server"
        case "chat": return "gui:chat"
        case "netboot": return "gui:netboot"
        case "retro_proxy": return "gui:retro_proxy"
        case "arap": return "gui:arap"
        case "packet_monitor": return "gui:packet_monitor"
        default: return nil
        }
    }

    private static func canonicalKind(for kind: String?) -> String? {
        guard let k = kind?.lowercased(), !k.isEmpty else { return nil }
        if k == "file_sharing" { return "afp_server" }
        if k == "lpr" || k == "print" { return "print_server" }
        if k == "airprint" { return "airprint_bridge" }
        return k
    }

    /// The services of the app, running or not.
    func appServices() async -> [(id: String, kind: String, running: Bool)] {
        await MainActor.run { [weak appState] in
            guard let appState else { return [] }
            return [
                ("gui:file_sharing", "afp_server", appState.fileSharingService.isRunning),
                ("gui:backup", "backup", appState.backupService.isSchedulerRunning),
                ("gui:print_sharing", "print_server", appState.printSharingService.isRunning),
                ("gui:airprint_bridge", "airprint_bridge", appState.printSharingService.isAirPrintRunning),
                ("gui:router", "router", appState.routerService.isRunning),
                ("gui:macip", "macip", appState.macIPGatewayService.isRunning),
                ("gui:time_server", "time_server", appState.timeServerService.isRunning),
                ("gui:chat", "chat", appState.chatRoomService.isRunning),
                ("gui:netboot", "netboot", appState.netBootService.isRunning),
                ("gui:retro_proxy", "retro_proxy", appState.retroProxyService.isAnyRunning),
                ("gui:arap", "arap", appState.arapService.isRunning),
                ("gui:packet_monitor", "packet_monitor", appState.packetMonitor.isCapturing),
            ]
        }
    }

    // MARK: - List Services

    func listServices(kind: String?) async -> Value {
        let filterKind = Self.canonicalKind(for: kind)
        let base = await standalone.listServices(kind: filterKind)
        let guiServices = await appServices().filter { filterKind == nil || $0.kind == filterKind }

        let guiValues: [Value] = guiServices.map { svc in
            .object([
                "service_id": .string(svc.id),
                "kind": .string(svc.kind),
                "managed_by": .string("gui"),
                "is_running": .bool(svc.running),
                "snapshot_uri": .string("aftertalk://services/\(svc.id)/snapshot"),
            ])
        }

        guard case .object(var dict) = base else { return base }
        var combined = dict["services"]?.arrayValue ?? []
        for svc in guiServices where svc.running {
            combined.append(.object([
                "service_id": .string(svc.id),
                "kind": .string(svc.kind),
                "managed_by": .string("gui"),
                "state": .string("running"),
                "snapshot_uri": .string("aftertalk://services/\(svc.id)/snapshot"),
            ]))
        }
        dict["count"] = .int(combined.count)
        dict["services"] = .array(combined)
        dict["gui_services"] = .array(guiValues)
        return .object(dict)
    }

    // MARK: - Start Service

    func startService(kind: String, config: [String: Value]?, serviceID: String?) async throws -> Value {
        let lowerKind = kind.lowercased()
        guard let guiID = Self.canonicalGUIServiceID(for: lowerKind),
              let appState else {
            return try await standalone.startService(kind: kind, config: config, serviceID: serviceID)
        }

        let cfg = config ?? [:]
        // The app saves the settings of its services when they start, so an agent's settings never go
        // there: they would replace the user's shared folders, accounts and ports for good. A service
        // with settings of its own runs beside the app's. The packet monitor has nothing to save.
        let hasOwnSettings = !cfg.isEmpty || lowerKind == "lpr"
        if hasOwnSettings && guiID != "gui:packet_monitor" {
            return try await startSeparateService(kind: kind, config: config, serviceID: serviceID)
        }

        // The app's service must not take over the ID of one that runs beside it, which could then not be stopped.
        if let serviceID, (try? await standalone.serviceStatus(serviceID: serviceID)) != nil {
            throw AfterTalkMCPError.invalidArgument("The service ID '\(serviceID)' is in use. Choose another ID.")
        }

        // A network that the app's monitor can't show gets a separate one.
        var monitorTransport: AppleTalkToolTransportSpec?
        if guiID == "gui:packet_monitor" {
            guard let transport = try await packetMonitorTransport(cfg) else {
                return try await startSeparateService(kind: kind, config: config, serviceID: serviceID)
            }
            monitorTransport = transport
        }

        let alreadyRunning = guiID == "gui:retro_proxy"
            ? await appState.retroProxyService.isHTTPRunning
            : await appServices().contains { $0.id == guiID && $0.running }

        if alreadyRunning {
            if cfg.isEmpty {
                let effectiveID = registerAlias(serviceID, for: guiID)
                return try await serviceStatus(serviceID: effectiveID)
            }
            return try await startSeparateService(kind: kind, config: config, serviceID: serviceID)
        }

        await MainActor.run { [monitorTransport] in
            switch guiID {
            case "gui:file_sharing":
                let svc = appState.fileSharingService
                let iface = svc.selectedInterface.isEmpty ? appState.links.defaultInterface : svc.selectedInterface
                svc.start(
                    availableInterfaces: appState.links.interfaces,
                    useXPC: appState.shouldUseHelper(forInterface: iface)
                )

            case "gui:retro_proxy":
                let svc = appState.retroProxyService
                if !svc.isHTTPRunning && !svc.isHTTPStarting {
                    svc.startHTTPProxy()
                }

            case "gui:print_sharing":
                let svc = appState.printSharingService
                let iface = svc.selectedInterface.isEmpty ? appState.links.defaultInterface : svc.selectedInterface
                svc.start(
                    availableInterfaces: appState.links.interfaces,
                    useXPC: appState.shouldUseHelper(forInterface: iface)
                )

            case "gui:airprint_bridge":
                let svc = appState.printSharingService
                let iface = svc.airPrintInterface.isEmpty ? appState.links.defaultInterface : svc.airPrintInterface
                svc.startAirPrintBridge(
                    availableInterfaces: appState.printSharingInterfaces,
                    useXPC: appState.shouldUseHelper(forInterface: iface)
                )

            case "gui:time_server":
                let svc = appState.timeServerService
                let iface = svc.selectedInterface.isEmpty ? appState.links.defaultInterface : svc.selectedInterface
                svc.start(
                    availableInterfaces: appState.links.interfaces,
                    useXPC: appState.shouldUseHelper(forInterface: iface)
                )

            case "gui:chat":
                appState.startChatRoom()

            case "gui:arap":
                let svc = appState.arapService
                svc.start(attachedRouter: appState.routerService.activeRouter)

            case "gui:netboot":
                let svc = appState.netBootService
                let a2Iface = svc.apple2Interface.isEmpty ? appState.links.defaultInterface : svc.apple2Interface
                svc.start(
                    availableInterfaces: appState.printSharingInterfaces,
                    useXPC: appState.shouldUseHelper(forInterface: a2Iface)
                )

            case "gui:router":
                let svc = appState.routerService
                svc.ensureDefaultPorts(defaultInterface: appState.links.defaultInterface)
                svc.start()

            case "gui:macip":
                let svc = appState.macIPGatewayService
                let iface = svc.selectedInterface.isEmpty ? appState.links.defaultInterface : svc.selectedInterface
                svc.start(
                    availableInterfaces: appState.links.interfaces,
                    useXPC: appState.shouldUseHelper(forInterface: iface)
                )

            case "gui:packet_monitor":
                if let protos = cfg["protocols"]?.arrayValue?.compactMap(\.stringValue) {
                    Self.applyPacketMonitorFilters(protos, to: appState.packetMonitor)
                }
                if let monitorTransport { appState.packetMonitor.start(transport: monitorTransport) }

            case "gui:backup":
                appState.backupService.startScheduler()

            default:
                break
            }
        }

        // Wait briefly for asynchronous service startup to complete or surface an error
        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline {
            let state = await MainActor.run { () -> (starting: Bool, running: Bool, error: String) in
                switch guiID {
                case "gui:file_sharing":
                    let s = appState.fileSharingService
                    return (s.isStarting, s.isRunning, s.errorMessage)
                case "gui:retro_proxy":
                    let s = appState.retroProxyService
                    let err = !s.httpErrorMessage.isEmpty ? s.httpErrorMessage : s.tlsErrorMessage
                    return (s.isHTTPStarting || s.isTLSStarting, s.isAnyRunning, err)
                case "gui:print_sharing":
                    let s = appState.printSharingService
                    return (s.isStarting, s.isRunning, s.errorMessage)
                case "gui:airprint_bridge":
                    let s = appState.printSharingService
                    return (s.isAirPrintStarting, s.isAirPrintRunning, s.airPrintErrorMessage)
                case "gui:time_server":
                    let s = appState.timeServerService
                    return (s.isStarting, s.isRunning, s.errorMessage)
                case "gui:chat":
                    let s = appState.chatRoomService
                    return (s.isStarting, s.isRunning, s.errorMessage)
                case "gui:arap":
                    let s = appState.arapService
                    return (s.isStarting, s.isRunning, s.errorMessage)
                case "gui:netboot":
                    let s = appState.netBootService
                    return (s.isStarting, s.isRunning, s.errorMessage)
                case "gui:router":
                    let s = appState.routerService
                    return (s.isStarting, s.isRunning, s.errorMessage)
                case "gui:macip":
                    let s = appState.macIPGatewayService
                    return (s.isStarting, s.isRunning, s.errorMessage)
                case "gui:packet_monitor":
                    let s = appState.packetMonitor
                    return (false, s.isCapturing, s.errorMessage)
                case "gui:backup":
                    let s = appState.backupService
                    return (false, s.isSchedulerRunning, s.errorMessage)
                default:
                    return (false, false, "")
                }
            }
            if !state.starting {
                if !state.running && !state.error.isEmpty {
                    throw AfterTalkMCPError.operationFailed(state.error)
                }
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }

        let effectiveID = registerAlias(serviceID, for: guiID)
        await eventBus.notifyResourceUpdated(
            "aftertalk://services",
            "aftertalk://services/\(effectiveID)/snapshot",
            "aftertalk://gui/state/services"
        )
        return try await serviceStatus(serviceID: effectiveID)
    }

    /// Starts a service that runs beside the app's own.
    private func startSeparateService(kind: String, config: [String: Value]?, serviceID: String?) async throws -> Value {
        // Status and stop requests with such an ID go to the app's service.
        if let serviceID, resolveGUIServiceID(serviceID) != nil {
            throw AfterTalkMCPError.invalidArgument(
                "The service ID '\(serviceID)' belongs to a service of the app. Choose another ID."
            )
        }
        return try await standalone.startService(kind: kind, config: config, serviceID: serviceID)
    }

    /// The network that `config` names for the packet monitor, with the app's own interface as the default.
    ///
    /// - Returns: `nil` when only a separate service can capture on it.
    @MainActor
    func packetMonitorTransport(_ config: [String: Value]) throws -> AppleTalkToolTransportSpec? {
        guard let appState else { return nil }
        var spec = try TransportSpec.decodeChecked(from: config["transport"].map(DaemonValue.fromMCPValue)) ?? TransportSpec()
        if spec.interface == nil { spec.interface = config["interface"]?.stringValue }
        let usual = appState.links.defaultInterface.isEmpty
            ? appState.links.interfaces.first : appState.links.defaultInterface
        switch try spec.resolveNetworkTransport(
            defaultInterface: usual ?? NetworkInterfaces.defaultEthernetInterface()
        ).transport {
        case .etherTalk(let interface):
            return .etherTalk(interface: interface, useXPC: appState.shouldUseHelper(forInterface: interface))
        case .ltoUDP(let group, let port):
            return .ltoUDP(group: group, port: port)
        case .aurp(let peerHost, let peerPort, let localPort):
            return .aurp(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
        case .tashTalk, .tcp:
            return nil
        }
    }

    // MARK: - Stop Service

    func stopService(serviceID: String, graceSeconds: Int?, message: String?) async throws -> Value {
        if let guiID = resolveGUIServiceID(serviceID), let appState {
            let handled: Bool
            switch guiID {
            case "gui:file_sharing":
                await appState.fileSharingService.stopAndWait(graceSeconds: graceSeconds, message: message)
                handled = true
            case "gui:retro_proxy":
                await appState.retroProxyService.stopAllAndWait()
                handled = true
            default:
                handled = await MainActor.run { () -> Bool in
                    switch guiID {
                    case "gui:print_sharing": appState.printSharingService.stop(); return true
                    case "gui:airprint_bridge": appState.printSharingService.stopAirPrintBridge(); return true
                    case "gui:router": appState.routerService.stop(); return true
                    case "gui:macip": appState.macIPGatewayService.stop(); return true
                    case "gui:time_server": appState.timeServerService.stop(); return true
                    case "gui:chat": appState.chatRoomService.stop(); return true
                    case "gui:netboot": appState.netBootService.stop(); return true
                    case "gui:arap": appState.arapService.stop(); return true
                    case "gui:packet_monitor": appState.packetMonitor.stop(); return true
                    case "gui:backup": appState.backupService.stopScheduler(); return true
                    default: return false
                    }
                }
            }
            if handled {
                clearAliases(for: guiID)
                await eventBus.notifyResourceUpdated("aftertalk://services", "aftertalk://gui/state/services")
                return .object([
                    "service_id": .string(serviceID),
                    "gui_service_id": .string(guiID),
                    "managed_by": .string("gui"),
                    "stopped": .bool(true),
                ])
            }
        }
        return try await standalone.stopService(serviceID: serviceID, graceSeconds: graceSeconds, message: message)
    }
}
