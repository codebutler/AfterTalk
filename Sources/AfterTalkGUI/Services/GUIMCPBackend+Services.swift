// GUIMCPBackend+Services.swift
// AfterTalkGUI
//
// Live GUI-mirrored background service lifecycle (`service_list`, `service_start`,
// `service_stop`). A `service_start` with settings goes to `StandaloneMCPBackend`, so the
// settings the user saved in the app stay as they are.
// What differs between the services is in `MCP/AppServices`.

import Foundation
import MCP
import AfterTalkDaemon
import AfterTalkMCP
import AppleTalkCore
import Shared

extension GUIMCPBackend {

    // MARK: - The App's Services

    /// The services of the app, running or not.
    @MainActor
    private var services: [any MCPService] {
        guard let appState else { return [] }
        return appState.mcpServices + [appState.packetMonitor]
    }

    @MainActor
    private func service(ofKind kind: String) -> (any MCPService)? {
        let kind = kind.lowercased()
        return services.first { $0.mcpKind == kind || $0.otherMCPKinds.contains(kind) }
    }

    /// The service of the app with this ID, which can be one that a caller chose.
    @MainActor
    private func service(withID id: String) -> (any MCPService)? {
        guard let guiID = resolveGUIServiceID(id) else { return nil }
        return services.first { $0.mcpID == guiID }
    }

    // MARK: - List Services

    func listServices(kind: String?) async -> Value {
        let filterKind: String? = if let kind, !kind.isEmpty {
            await service(ofKind: kind)?.mcpKind ?? kind.lowercased()
        } else {
            nil
        }
        let base = await standalone.listServices(kind: filterKind)
        let guiServices = await MainActor.run {
            services.filter { filterKind == nil || $0.mcpKind == filterKind }
                .map { (id: $0.mcpID, kind: $0.mcpKind, running: $0.isRunning) }
        }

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
        guard let appState, let service = await service(ofKind: lowerKind) else {
            return try await standalone.startService(kind: kind, config: config, serviceID: serviceID)
        }

        let guiID = await service.mcpID
        let monitor = service as? AppleTalkPacketMonitorService
        let cfg = config ?? [:]
        // The app saves the settings of its services when they start, so an agent's settings never go
        // there: they would replace the user's shared folders, accounts and ports for good. A service
        // with settings of its own runs beside the app's. The packet monitor has nothing to save.
        let hasOwnSettings = !cfg.isEmpty || lowerKind == "lpr"
        if hasOwnSettings && monitor == nil {
            return try await startSeparateService(kind: kind, config: config, serviceID: serviceID)
        }

        // The app's service must not take over the ID of one that runs beside it, which could then not be stopped.
        if let serviceID, (try? await standalone.serviceStatus(serviceID: serviceID)) != nil {
            throw AfterTalkMCPError.invalidArgument("The service ID '\(serviceID)' is in use. Choose another ID.")
        }

        // A network that the app's monitor can't show gets a separate one.
        var monitorTransport: AppleTalkToolTransportSpec?
        if monitor != nil {
            guard let transport = try await packetMonitorTransport(cfg) else {
                return try await startSeparateService(kind: kind, config: config, serviceID: serviceID)
            }
            monitorTransport = transport
        }

        if await service.isOnForMCP {
            if cfg.isEmpty {
                let effectiveID = registerAlias(serviceID, for: guiID)
                return try await serviceStatus(serviceID: effectiveID)
            }
            return try await startSeparateService(kind: kind, config: config, serviceID: serviceID)
        }

        try await MainActor.run { [monitorTransport] in
            if let monitor {
                if let protos = cfg["protocols"]?.arrayValue?.compactMap(\.stringValue) { try monitor.showOnly(protos) }
                if let monitorTransport { monitor.start(transport: monitorTransport) }
            } else {
                service.startForMCP(in: appState)
            }
        }

        // Wait briefly for asynchronous service startup to complete or surface an error
        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline {
            let state = await MainActor.run {
                (starting: service.isStartingForMCP, running: service.isRunning, error: service.errorMessage)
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
            return AppleTalkToolTransportSpec(
                interface: interface, useXPC: appState.shouldUseHelper(forInterface: interface)
            )
        case .ltoUDP(let group, let port):
            return .ltoUDP(group: group, port: port)
        case .aurp(let peerHost, let peerPort, let localPort):
            return .aurp(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
        case .tashTalk(let device):
            return .tashTalk(device: device)
        case .tcp:
            return nil
        }
    }

    // MARK: - Stop Service

    func stopService(serviceID: String, graceSeconds: Int?, message: String?) async throws -> Value {
        if let service = await service(withID: serviceID) {
            let guiID = await service.mcpID
            // False for a file server whose countdown was called off: it goes on.
            let isStopped = await service.stopForMCP(graceSeconds: graceSeconds, message: message)
            if isStopped { clearAliases(for: guiID) }
            await eventBus.notifyResourceUpdated("aftertalk://services", "aftertalk://gui/state/services")
            return .object([
                "service_id": .string(serviceID),
                "gui_service_id": .string(guiID),
                "managed_by": .string("gui"),
                "stopped": .bool(isStopped),
            ])
        }
        return try await standalone.stopService(serviceID: serviceID, graceSeconds: graceSeconds, message: message)
    }

    // MARK: - Status and Actions

    /// The daemon's encoders write the status, so a service has the same one whether the app or the daemon runs it.
    func serviceStatus(serviceID: String) async throws -> Value {
        guard let service = await service(withID: serviceID) else {
            return try await standalone.serviceStatus(serviceID: serviceID)
        }
        let running = await service.isRunning
        var fields = await service.mcpStatus()?.toMCPValue().objectValue ?? [:]
        fields["service_id"] = .string(serviceID)
        fields["gui_service_id"] = .string(await service.mcpID)
        fields["kind"] = .string(await service.mcpKind)
        fields["managed_by"] = .string("gui")
        fields["is_running"] = .bool(running)
        return .object(fields)
    }

    func serviceAction(serviceID: String, action: String, params: [String: Value]?) async throws -> Value {
        guard let guiID = resolveGUIServiceID(serviceID), appState != nil else {
            return try await standalone.serviceAction(serviceID: serviceID, action: action, params: params)
        }
        if let service = await service(withID: serviceID) {
            let call = MCPServiceCall(
                backend: self, serviceID: serviceID, kind: await service.mcpKind, action: action.lowercased(),
                params: params ?? [:]
            )
            if let answer = try await service.performMCPAction(call) { return answer }
        }
        throw AfterTalkMCPError.invalidArgument("Unsupported action '\(action)' for GUI service '\(guiID)'.")
    }
}
