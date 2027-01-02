// FileSharingService+MCP.swift
// AfterTalkGUI

import AFPServer
import AfterTalkClient
import AfterTalkDaemon
import AfterTalkMCP
import ClassicMacArchives
import Foundation
import MCP

extension FileSharingService: MCPService {
    var mcpName: String { "file_sharing" }
    var mcpKind: String { "afp_server" }
    var otherMCPKinds: [String] { ["file_sharing"] }

    /// False if the countdown was called off: the server then goes on.
    func stopForMCP(graceSeconds: Int?, message: String?) async -> Bool {
        await stopAndWait(graceSeconds: graceSeconds, message: message)
    }

    func mcpStatus() async -> DaemonValue? {
        guard let server = serverCore else { return nil }
        let volumes = await server.activeVolumes()
        var config = await server.config
        config.loginMessage = await server.loginMessage
        return DaemonServiceSnapshots.encodeAFPServerSnapshot(
            config: DaemonServiceSnapshots.encodeAFPServerConfig(
                config, boundTCPPort: await server.boundTCPPort, volumes: volumes
            ),
            networks: await server.servedNetworks(),
            volumes: volumes,
            sessions: await server.sessions(),
            serviceID: mcpID
        )
    }

    nonisolated func performMCPAction(_ call: MCPServiceCall) async throws -> MCP.Value? {
        var answer: [String: DaemonValue] = ["service_id": .string(call.serviceID)]
        let message = call.params["message"]?.stringValue
        switch call.action {
        case "list_volumes":
            let volumes = await activeVolumeSnapshots().map(DaemonServiceSnapshots.encodeVolume)
            answer["count"] = .int(volumes.count)
            answer["volumes"] = .array(volumes)
            return DaemonValue.object(answer).toMCPValue()
        case "add_volume":
            return try await addVolume(call)
        case "remove_volume":
            let volume = try await volume(for: call)
            answer["volume_id"] = volume.id.map { .int(Int($0)) }
            let removed = if let found = volume.found {
                await removeVolumeLive(volumeID: found.volumeID)
            } else {
                false
            }
            answer["removed"] = .bool(removed)
            answer["ok"] = .bool(removed)
        case "update_volume":
            let audience = call.params["p2p_audience"]?.stringValue.flatMap(AFPP2PAudience.init(rawValue:))
            let quota: UInt64?? = call.params.keys.contains("quota_mb")
                ? .some(try MCPServiceConfigParser.quotaMegabytes(call.params["quota_mb"])) : nil
            let cap = try MCPServiceConfigParser.legacyVolumeCap(call.params["legacy_volume_cap"])
            let volume = try await volume(for: call)
            let updated = if let found = volume.found {
                await updateVolumeLive(
                    volumeID: found.volumeID,
                    newName: call.params["new_name"]?.stringValue,
                    isReadOnly: call.params["read_only"]?.boolValue,
                    p2pAudience: audience,
                    isTimeMachineTarget: call.params["time_machine"]?.boolValue,
                    quotaMegabytes: quota,
                    legacyVolumeSizeCap: cap,
                    autoRestoreTypeCreator: call.params["fix_a_fork"]?.boolValue,
                    guestReadOnly: call.params["guest_write"]?.boolValue.map { !$0 }
                )
            } else {
                false
            }
            answer["volume_id"] = volume.found.map { .int(Int($0.volumeID)) }
            answer["updated"] = .bool(updated)
            answer["ok"] = .bool(updated)
        case "broadcast_message":
            let message = try call.text("message")
            _ = await broadcastMessage(message)
            answer["broadcast"] = .string(message)
            answer["ok"] = true
        case "disconnect_peer":
            let peerID = try call.text("peer_id")
            await disconnectPeer(peerID: peerID)
            answer["disconnected_peer"] = .string(peerID)
            answer["ok"] = true
        case "disconnect_session":
            guard let number = call.params["session_id"]?.intValue else {
                throw AfterTalkMCPError.invalidArgument("'session_id' (integer) is required for disconnect_session.")
            }
            guard let sessionID = UInt32(exactly: number) else {
                throw AfterTalkMCPError.invalidArgument("'session_id' must be from 0 to \(UInt32.max).")
            }
            let ok = await disconnectSession(
                id: sessionID, graceSeconds: call.params["grace_seconds"]?.intValue, message: message
            )
            answer["disconnected_session_id"] = .int(number)
            answer["ok"] = .bool(ok)
        case "cancel_shutdown":
            _ = await cancelShutdown(message: message)
            answer["action"] = "cancel_shutdown"
            answer["ok"] = true
        case "set_login_message":
            await setLoginMessage(message ?? "")
            answer["login_message"] = .string(message ?? "")
            answer["ok"] = true
        default:
            return nil
        }
        return DaemonValue.object(answer).toMCPValue()
    }

    private nonisolated func addVolume(_ call: MCPServiceCall) async throws -> MCP.Value {
        let audience = call.params["p2p_audience"]?.stringValue.flatMap(AFPP2PAudience.init(rawValue:)) ?? .localLANOnly
        let settings = try MCPServiceConfigParser.parseVolume(call.params)
        let added: (volume: SharedVolumeConfig, volumeID: UInt16?)
        if let remote = settings.remoteAFPConfig {
            added = await addProxyVolumeLive(
                config: remote,
                password: remote.password,
                p2pAudience: audience,
                guestReadOnly: settings.guestReadOnly,
                legacyVolumeSizeCap: settings.legacyVolumeSizeCap
            )
        } else if let volume = await addVolumeLive(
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
            serviceID: call.serviceID
        ).toMCPValue()
    }

    /// The volume that the parameters name by `volume_id` or `name`, as far as there is one.
    private nonisolated func volume(
        for call: MCPServiceCall
    ) async throws -> (id: UInt16?, found: AFPServerVolumeSnapshot?) {
        let volumes = await activeVolumeSnapshots()
        if let id = call.params["volume_id"]?.intValue.flatMap(UInt16.init(exactly:)), id > 0 {
            return (id, volumes.first { $0.volumeID == id })
        }
        guard let name = call.params["name"]?.stringValue, !name.isEmpty else {
            throw AfterTalkMCPError.invalidArgument("'volume_id' or 'name' is required for \(call.action).")
        }
        let found = volumes.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        return (found?.volumeID, found)
    }
}
