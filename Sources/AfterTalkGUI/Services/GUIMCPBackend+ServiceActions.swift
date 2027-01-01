// GUIMCPBackend+ServiceActions.swift
// AfterTalkGUI
//
// `service_action` for the services of the app. The answers have the same keys as the daemon's.

import AFPServer
import AfterTalkClient
import AfterTalkDaemon
import AfterTalkMCP
import AirPrintBridge
import AppleTalkCore
import ClassicMacArchives
import Foundation
import MCP
import NetBootServer
import RetroProxy

extension GUIMCPBackend {
    func serviceAction(serviceID: String, action: String, params: [String: Value]?) async throws -> Value {
        guard let guiID = resolveGUIServiceID(serviceID), let appState else {
            return try await standalone.serviceAction(serviceID: serviceID, action: action, params: params)
        }
        let name = action.lowercased()
        let params = params ?? [:]
        let answer: DaemonValue?
        switch guiID {
        case "gui:file_sharing":
            answer = try await perform(name, params, on: appState.fileSharingService, id: serviceID)
        case "gui:chat":
            answer = try await performOnChat(name, params, id: serviceID, in: appState)
        case "gui:print_sharing" where name == "list_jobs":
            let jobs = await appState.printSharingService.classicPrintJobs
            answer = ["service_id": .string(serviceID), "jobs": DaemonValue.fromEncodable(jobs)]
        case "gui:airprint_bridge":
            answer = await perform(name, onAirPrintOf: appState.printSharingService, id: serviceID)
        case "gui:packet_monitor":
            answer = try await perform(name, params, on: appState.packetMonitor, id: serviceID)
        case "gui:router" where name == "broadcast_rtmp":
            await appState.routerService.broadcastRTMPNow()
            answer = ["service_id": .string(serviceID), "action": "broadcast_rtmp", "ok": true]
        case "gui:arap" where name == "disconnect_client":
            let clientID = try Self.text("client_id", in: params, for: name)
            let message = params["message"]?.stringValue ?? "Disconnected by administrator."
            let disconnected = await appState.arapService.disconnectClient(id: clientID, message: message)
            answer = [
                "service_id": .string(serviceID), "client_id": .string(clientID), "disconnected": .bool(disconnected),
            ]
        // These need no running service, so they are the same everywhere.
        case "gui:arap" where name == "list_serial_ports":
            return try await standalone.serviceAction(serviceID: "arap", action: name, params: params)
        case "gui:retro_proxy" where name == "list_presets":
            return try await standalone.serviceAction(serviceID: "retro_proxy", action: name, params: params)
        case "gui:retro_proxy" where name == "update_config":
            try await updateConfig(of: appState.retroProxyService, params)
            return try await serviceStatus(serviceID: serviceID)
        case "gui:retro_proxy":
            answer = await perform(name, params, on: appState.retroProxyService, id: serviceID)
        case "gui:netboot" where name == "list_images":
            return try await listNetBootImages(params, of: appState.netBootService, id: serviceID)
        case "gui:netboot" where name == "reload_images":
            let images = await appState.netBootService.reloadImages()
            let bootFiles = await appState.netBootService.apple2BootFiles
            answer = .object(Self.encode(images: images, bootFiles: bootFiles, id: serviceID))
        case "gui:backup" where name == "refresh":
            await appState.backupService.manager.refreshSnapshots()
            return try await serviceStatus(serviceID: serviceID)
        // The backups in a folder, whichever job made them.
        case "gui:backup" where name == "list_snapshots" && params["job_id"] == nil && params["id"] == nil
            && params["destination"] != nil:
            let found = try await standalone.serviceAction(serviceID: "backup", action: name, params: params)
            var fields = found.objectValue ?? [:]
            fields["service_id"] = .string(serviceID)
            return .object(fields)
        case "gui:backup":
            answer = try await perform(name, params, on: appState.backupService, id: serviceID)
        default:
            answer = nil
        }
        guard let answer else {
            throw AfterTalkMCPError.invalidArgument("Unsupported action '\(action)' for GUI service '\(guiID)'.")
        }
        return answer.toMCPValue()
    }

    private static func text(_ field: String, in params: [String: Value], for action: String) throws -> String {
        guard let text = params[field]?.stringValue, !text.isEmpty else {
            throw AfterTalkMCPError.invalidArgument("'\(field)' is required for \(action).")
        }
        return text
    }

    // MARK: - Chat room

    private func performOnChat(
        _ action: String, _ params: [String: Value], id: String, in appState: AppState
    ) async throws -> DaemonValue? {
        guard let server = await appState.chatRoomService.server else {
            throw AfterTalkMCPError.invalidArgument("The chat room is not open.")
        }
        let nickname = await appState.chatRoomService.nickname
        let answer = try await ChatRoomActions.perform(
            action, params.mapValues(DaemonValue.fromMCPValue), on: server,
            visitor: ChatRoomService.isUsable(nickname: nickname) ? nickname : nil
        )
        return answer.map { .object($0.merging(["service_id": .string(id)]) { _, new in new }) }
    }

    // MARK: - File sharing

    private func perform(
        _ action: String, _ params: [String: Value], on service: FileSharingService, id: String
    ) async throws -> DaemonValue? {
        var answer: [String: DaemonValue] = ["service_id": .string(id)]
        let message = params["message"]?.stringValue
        switch action {
        case "list_volumes":
            let volumes = await service.activeVolumeSnapshots().map(DaemonServiceSnapshots.encodeVolume)
            answer["count"] = .int(volumes.count)
            answer["volumes"] = .array(volumes)
            return .object(answer)
        case "add_volume":
            return try await addVolume(params, to: service, id: id)
        case "remove_volume":
            let volume = try await volume(in: params, for: action, of: service)
            answer["volume_id"] = volume.id.map { .int(Int($0)) }
            let removed = if let found = volume.found {
                await service.removeVolumeLive(volumeID: found.volumeID)
            } else {
                false
            }
            answer["removed"] = .bool(removed)
            answer["ok"] = .bool(removed)
        case "update_volume":
            let audience = params["p2p_audience"]?.stringValue.flatMap(AFPP2PAudience.init(rawValue:))
            let quota: UInt64?? = params.keys.contains("quota_mb")
                ? .some(try MCPServiceConfigParser.quotaMegabytes(params["quota_mb"])) : nil
            let cap = try MCPServiceConfigParser.legacyVolumeCap(params["legacy_volume_cap"])
            let volume = try await volume(in: params, for: action, of: service)
            let updated = if let found = volume.found {
                await service.updateVolumeLive(
                    volumeID: found.volumeID,
                    newName: params["new_name"]?.stringValue,
                    isReadOnly: params["read_only"]?.boolValue,
                    p2pAudience: audience,
                    isTimeMachineTarget: params["time_machine"]?.boolValue,
                    quotaMegabytes: quota,
                    legacyVolumeSizeCap: cap,
                    autoRestoreTypeCreator: params["fix_a_fork"]?.boolValue,
                    guestReadOnly: params["guest_write"]?.boolValue.map { !$0 }
                )
            } else {
                false
            }
            answer["volume_id"] = volume.found.map { .int(Int($0.volumeID)) }
            answer["updated"] = .bool(updated)
            answer["ok"] = .bool(updated)
        case "broadcast_message":
            let message = try Self.text("message", in: params, for: action)
            _ = await service.broadcastMessage(message)
            answer["broadcast"] = .string(message)
            answer["ok"] = true
        case "disconnect_peer":
            let peerID = try Self.text("peer_id", in: params, for: action)
            await service.disconnectPeer(peerID: peerID)
            answer["disconnected_peer"] = .string(peerID)
            answer["ok"] = true
        case "disconnect_session":
            guard let number = params["session_id"]?.intValue else {
                throw AfterTalkMCPError.invalidArgument("'session_id' (integer) is required for disconnect_session.")
            }
            guard let sessionID = UInt32(exactly: number) else {
                throw AfterTalkMCPError.invalidArgument("'session_id' must be from 0 to \(UInt32.max).")
            }
            let ok = await service.disconnectSession(
                id: sessionID, graceSeconds: params["grace_seconds"]?.intValue, message: message
            )
            answer["disconnected_session_id"] = .int(number)
            answer["ok"] = .bool(ok)
        case "cancel_shutdown":
            _ = await service.cancelShutdown(message: message)
            answer["action"] = "cancel_shutdown"
            answer["ok"] = true
        case "set_login_message":
            await service.setLoginMessage(message ?? "")
            answer["login_message"] = .string(message ?? "")
            answer["ok"] = true
        default:
            return nil
        }
        return .object(answer)
    }

    private func addVolume(
        _ params: [String: Value], to service: FileSharingService, id: String
    ) async throws -> DaemonValue {
        let audience = params["p2p_audience"]?.stringValue.flatMap(AFPP2PAudience.init(rawValue:)) ?? .localLANOnly
        let settings = try MCPServiceConfigParser.parseVolume(params)
        let added: (volume: SharedVolumeConfig, volumeID: UInt16?)
        if let remote = settings.remoteAFPConfig {
            added = await service.addProxyVolumeLive(
                config: remote,
                password: remote.password,
                p2pAudience: audience,
                guestReadOnly: settings.guestReadOnly,
                legacyVolumeSizeCap: settings.legacyVolumeSizeCap
            )
        } else if let volume = await service.addVolumeLive(
            name: settings.name,
            path: settings.path,
            kind: settings.kind,
            isReadOnly: settings.isReadOnly,
            p2pAudience: audience,
            isTimeMachineTarget: settings.isTimeMachineTarget,
            quotaMegabytes: settings.quotaMegabytes,
            legacyVolumeSizeCap: settings.legacyVolumeSizeCap,
            autoRestoreTypeCreator: settings.autoRestoreTypeCreator,
            guestReadOnly: settings.guestReadOnly
        ) {
            added = volume
        } else {
            throw AfterTalkMCPError.invalidArgument(
                "Could not add volume (missing/invalid path or duplicate): \(settings.path)"
            )
        }
        return DaemonServiceSnapshots.encodeAddedVolume(
            named: added.volume.name,
            volumeID: added.volumeID,
            isReadOnly: added.volume.isReadOnly,
            containerFormat: added.volume.isDiskImage
                ? try? AFPVolumeFactory.probeDiskImage(at: added.volume.path).containerFormat.rawValue : nil,
            settings: added.volume,
            serviceID: id
        )
    }

    /// The volume that the parameters name by `volume_id` or `name`, as far as there is one.
    private func volume(
        in params: [String: Value], for action: String, of service: FileSharingService
    ) async throws -> (id: UInt16?, found: AFPServerVolumeSnapshot?) {
        let volumes = await service.activeVolumeSnapshots()
        if let id = params["volume_id"]?.intValue.flatMap(UInt16.init(exactly:)), id > 0 {
            return (id, volumes.first { $0.volumeID == id })
        }
        guard let name = params["name"]?.stringValue, !name.isEmpty else {
            throw AfterTalkMCPError.invalidArgument("'volume_id' or 'name' is required for \(action).")
        }
        let found = volumes.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        return (found?.volumeID, found)
    }

    // MARK: - AirPrint

    private func perform(
        _ action: String, onAirPrintOf service: PrintSharingService, id: String
    ) async -> DaemonValue? {
        let bridge = await service.airPrintBridge
        let snapshot = if let bridge { await bridge.snapshot() } else { await service.stoppedAirPrintSnapshot }
        let key: String
        let items: [[String: DaemonValue]]
        switch action {
        case "list_printers":
            key = "printers"
            items = snapshot.printers.map { DaemonServiceSnapshots.encodeAirPrintPrinter($0, of: snapshot) }
        case "list_jobs":
            key = "jobs"
            items = snapshot.recentJobs.map(DaemonServiceSnapshots.encodeAirPrintJob)
        default:
            return nil
        }
        return .object(["service_id": .string(id), "count": .int(items.count), key: .array(items.map { .object($0) })])
    }

    // MARK: - Packet monitor

    private func perform(
        _ action: String, _ params: [String: Value], on monitor: AppleTalkPacketMonitorService, id: String
    ) async throws -> DaemonValue? {
        var answer: [String: DaemonValue] = ["service_id": .string(id)]
        switch action {
        case "clear":
            await monitor.clear()
            answer["action"] = "clear"
            answer["ok"] = true
        case "select_packet":
            var packetID: UInt64?
            if let value = params["packet_id"], !value.isNull {
                guard let number = value.intValue, let exact = UInt64(exactly: number) else {
                    throw AfterTalkMCPError.invalidArgument("'packet_id' must be a whole number from 0.")
                }
                packetID = exact
            }
            await MainActor.run { [packetID] in monitor.selectedPacketID = packetID }
            answer["selected_packet_id"] = packetID.map { .int(Int($0)) } ?? .null
        case "set_filters":
            let protocols = params["protocols"]?.arrayValue?.compactMap(\.stringValue)
            let filter = await MainActor.run {
                Self.applyPacketMonitorFilters(protocols, to: monitor)
                return monitor.bufferSnapshot.activeProtocolFilter
            }
            answer["action"] = "set_filters"
            answer["active_filters"] = .array(filter.map(\.displayLabel).sorted().map { .string($0) })
            answer["ok"] = true
        default:
            return nil
        }
        await eventBus.notifyResourceUpdated("aftertalk://packets")
        return .object(answer)
    }

    @MainActor
    static func applyPacketMonitorFilters(_ protocols: [String]?, to pm: AppleTalkPacketMonitorService) {
        let parsed = AppleTalkPacketProtocol.parseFilterList((protocols ?? []).joined(separator: ",")).protocols
        // No protocol, or none that it knows, means all of them.
        func shows(_ kinds: AppleTalkPacketProtocol...) -> Bool {
            parsed.isEmpty || kinds.contains(where: parsed.contains)
        }
        pm.filterAARP = shows(.aarp)
        pm.filterRTMP = shows(.rtmp)
        pm.filterZIP = shows(.zip)
        pm.filterNBP = shows(.nbp)
        pm.filterASP = shows(.asp, .atp)
        pm.filterPAP = shows(.pap)
        pm.filterAEP = shows(.aep)
        pm.filterADSP = shows(.adsp)
        pm.filterDDP = shows(.ddp)
    }

    // MARK: - Retro Proxy

    private func perform(
        _ action: String, _ params: [String: Value], on service: RetroProxyService, id: String
    ) async -> DaemonValue? {
        switch action {
        case "clear_log":
            await service.clearLog()
            return ["service_id": .string(id), "action": "clear_log", "ok": true]
        case "get_logs":
            let limit = min(200, max(1, params["limit"]?.intValue ?? 50))
            let entries = await service.logBufferSnapshot(limit: limit).map(DaemonServiceSnapshots.encodeRetroLogEntry)
            return ["service_id": .string(id), "count": .int(entries.count), "logs": .array(entries)]
        default:
            return nil
        }
    }

    private func updateConfig(of service: RetroProxyService, _ params: [String: Value]) async throws {
        let parsed = try MCPServiceConfigParser.parseRetroProxy(params).httpConfig
        let hasMode = params["mode"] != nil || params["transform_mode"] != nil
        try await service.updateLiveHTTPConfiguration(
            mode: hasMode ? parsed.transformMode : nil,
            upgradeHTTPToHTTPS: params["upgrade_http_to_https"]?.boolValue,
            transcodeModernImages: params["transcode_modern_images"]?.boolValue,
            maxImageWidth: params["max_image_width"]?.intValue,
            waybackDate: params["wayback_date"] != nil ? parsed.waybackDate : nil,
            allowInsecureUpstreamTLS: params["allow_insecure_upstream_tls"]?.boolValue,
            maxBodyBytes: params["max_body_bytes"]?.intValue,
            connectTimeoutSeconds: params["connect_timeout_seconds"]?.intValue,
            waybackBaseURL: params["wayback_base_url"] != nil ? parsed.waybackBaseURL : nil
        )
    }

    // MARK: - NetBoot

    private func listNetBootImages(
        _ params: [String: Value], of service: NetBootSharingService, id: String
    ) async throws -> Value {
        let namesFolder = ["images_dir", "clients_dir", "boot_dir"].contains { params[$0] != nil }
        guard !namesFolder, let coordinator = await service.activeCoordinator else {
            // Other folders than the server's, or no server: the app's folders where none are named.
            var folders: [String: Value] = await MainActor.run {
                [
                    "images_dir": .string(service.resolvedImagesDirectoryURL.path),
                    "clients_dir": .string(service.resolvedClientsDirectoryURL.path),
                    "boot_dir": .string(service.resolvedApple2BootDirectoryURL.path),
                ]
            }
            folders.merge(params) { $1 }
            return try await standalone.serviceAction(serviceID: "netboot", action: "list_images", params: folders)
        }
        let snapshot = await coordinator.snapshot()
        let clients = await service.resolvedClientsDirectoryURL
        var answer = Self.encode(images: snapshot.images, bootFiles: await service.apple2BootFiles, id: id)
        answer["client_shadows"] = DaemonValue.fromEncodable(NetBootClientShadowInfo.scan(clientsDirectory: clients))
        return DaemonValue.object(answer).toMCPValue()
    }

    private static func encode(
        images: [NetBootImageSet], bootFiles: [A2BootFileInfo], id: String
    ) -> [String: DaemonValue] {
        [
            "service_id": .string(id),
            "images_count": .int(images.count),
            "images": .array(images.map(DaemonServiceSnapshots.encodeNetBootImage)),
            "apple2_boot_files": .array(bootFiles.map(DaemonServiceSnapshots.encodeA2BootFile)),
        ]
    }

    // MARK: - Backup

    private func perform(
        _ action: String, _ params: [String: Value], on service: BackupService, id: String
    ) async throws -> DaemonValue? {
        let manager = service.manager
        func jobID() throws -> String {
            try Self.text(params["job_id"] != nil ? "job_id" : params["id"] != nil ? "id" : "job_id", in: params, for: action)
        }
        var answer: [String: DaemonValue] = ["service_id": .string(id)]
        switch action {
        case "list_jobs":
            return .object(DaemonServiceSnapshots.encodeBackupJobs(await manager.snapshot(), serviceID: id))
        case "add_job":
            let parsed = try MCPServiceConfigParser.parseBackupJob(params)
            let saved = try await service.upsertJob(parsed.job, credentials: parsed.credentials)
            answer["job"] = DaemonValue.fromEncodable(saved)
            answer["ok"] = true
        case "remove_job":
            let jobID = try jobID()
            guard await service.removeJob(id: jobID) else { throw AFPBackupError.jobNotFound(jobID) }
            answer["job_id"] = .string(jobID)
            answer["removed"] = true
            answer["ok"] = true
        case "run_now":
            let jobID = try jobID()
            let manifest = try await manager.runBackupNow(jobID: jobID, dryRun: params["dry_run"]?.boolValue ?? false)
            answer["job_id"] = .string(jobID)
            answer["snapshot"] = DaemonValue.fromEncodable(manifest.withoutEntries())
            answer["ok"] = .bool(manifest.status != .failed)
        case "cancel":
            let jobID = try jobID()
            try await manager.cancelRunningBackup(jobID: jobID)
            answer["job_id"] = .string(jobID)
            answer["cancelled"] = true
            answer["ok"] = true
        case "list_snapshots":
            let jobID = try jobID()
            let snapshots = try await manager.listSnapshots(forJobID: jobID).map { $0.withoutEntries() }
            answer["job_id"] = .string(jobID)
            answer["count"] = .int(snapshots.count)
            answer["snapshots"] = DaemonValue.fromEncodable(snapshots)
        default:
            return nil
        }
        return .object(answer)
    }
}

extension PrintSharingService {
    /// The printers that the bridge shares when it starts.
    fileprivate var stoppedAirPrintSnapshot: AirPrintBridgeSnapshot {
        AirPrintBridgeSnapshot(
            isRunning: false,
            bindHost: airPrintBindHost,
            boundPort: 0,
            advertisedHost: "",
            bonjourEnabled: airPrintEnableBonjour,
            printers: sharedAirPrintPrinters,
            networks: [],
            recentJobs: []
        )
    }
}
