// AFPServerService.swift
// AfterTalkDaemon

#if !os(WASI)

import AFPServer
import AFPSession
import AppleTalkCore
import AppleTalkP2P
import Foundation

/// File sharing: the AFP server and its volumes.
final class AFPServerService: WarningService {
    static let kind = DaemonServiceKind.afpServer
    static let otherNames = ["file_sharing"]

    let id: String
    private let server: AFPServerCore
    /// Runs until the server stops.
    private let task: Task<Void, Never>
    /// The settings that the server started with.
    private let startSettings: DaemonValue
    /// Which peers may open which volume.
    private let audiences: LiveVolumeMetaRegistry

    init(_ start: ServiceStart, parts: inout ServiceParts) async throws {
        let parsed = try DaemonServiceConfigParser.parseAFPServer(
            start.config, defaultInterface: start.defaultInterface, secrets: start.secrets
        )
        var config = parsed.config
        config.volumeStateDirectory = start.options.volumeStateDirectory
        var volumes: [any AFPServerVolume] = []
        for (volumeID, settings) in zip(UInt16(1)..., parsed.volumes) {
            let share = try AFPVolumeFactory.makeShare(
                from: settings,
                volumeID: volumeID,
                allowGuest: config.allowGuest,
                requiresFolder: false,
                macEncoding: config.macEncoding,
                unicodeNormalization: config.unicodeNormalization
            )
            volumes.append(share.volume)
            config.volumeAccess[volumeID] = share.access
        }
        let audiences = LiveVolumeMetaRegistry()
        start.peers.link.addResolvers(to: &config, audiences: audiences)
        let explicitFixedNetwork: UInt16? = (start.config["network"] != nil && start.config["network"]?.isNull != true)
            ? config.network
            : nil
        let ioFactory = try Self.makeIOFactory(
            for: config,
            useXPC: start.options.useXPC,
            explicitFixedNetwork: explicitFixedNetwork
        )
        let server = try await AFPServerCore(config: config, volumes: volumes, ioFactory: ioFactory)
        await Self.update(audiences, from: server)
        let startError = StartErrorBox()
        let task = Task<Void, Never> {
            do {
                try await server.start()
            } catch is CancellationError {
                // Normal shutdown
            } catch {
                startError.set(error)
                await server.stop()
            }
        }
        guard await server.waitUntilListening() else {
            await task.value
            throw startError.error ?? CancellationError()
        }
        parts.add {
            await server.stop()
            task.cancel()
        }
        // Volumes are for local clients only, unless their `p2p_audience` says otherwise.
        let peers = start.peers
        parts.add { await peers.withdraw(server) }
        await peers.offer(server)
        id = start.id
        self.audiences = audiences
        self.server = server
        self.task = task
        startSettings = DaemonServiceSnapshots.encodeAFPServerConfig(
            parsed.config, boundTCPPort: await server.boundTCPPort, volumes: await server.activeVolumes()
        )
    }

    /// Resolves the AppleTalk datagram I/O factory for `config` using the shared ``AppleTalkDatagramOpener``.
    ///
    /// Returns `nil` when AppleTalk is disabled or when standalone EtherTalk should use `ASPServer`'s
    /// default NIO ``AppleTalkIOAdapter``. When `useXPC` is true on macOS EtherTalk, returns a factory
    /// backed by `XPCDDPDatagramIO` (`AfterTalkHelper`), rejecting explicit fixed EtherTalk node/network
    /// overrides that `AfterTalkHelper` cannot honor.
    static func makeIOFactory(
        for config: AFPServerConfig,
        useXPC: Bool,
        explicitFixedNetwork: UInt16? = nil
    ) throws -> (@Sendable () throws -> any AppleTalkDatagramIO)? {
        guard config.enableAppleTalk else { return nil }
        let transport = try AppleTalkDatagramOpener.resolveTransport(interface: config.interface)
        let mode: RuntimeMode = useXPC ? .xpc : .standalone
        let fixedNode: UInt8? = config.localNode == 0 ? nil : config.localNode
        let fixedNetwork: UInt16? = explicitFixedNetwork
            ?? (config.network != AFPServerConfig.Defaults.network ? config.network : nil)
        try AppleTalkDatagramOpener.validateFixedAddress(
            transport: transport,
            mode: mode,
            fixedNode: fixedNode,
            fixedNetwork: fixedNetwork
        )
        return try AppleTalkDatagramOpener.makeServerIOFactory(
            transport: transport,
            mode: mode,
            preferredNode: fixedNode
        )
    }

    func stop(grace: Duration, message: String?) async -> Bool {
        await server.stop(grace: grace, message: message)
        guard await server.isStopped else { return false }
        task.cancel()
        return true
    }

    static func macPorts(in config: [String: DaemonValue]) -> [UInt16] {
        guard config["enable_tcp"]?.boolValue != false,
              let port: UInt16 = try? DaemonServiceConfigParser.optionalInteger(config["tcp_port"], "tcp_port") else { return [] }
        return [port]
    }

    var macPorts: [UInt16] { get async { await server.boundTCPPort.map { [$0] } ?? [] } }

    func status() async -> DaemonValue {
        DaemonServiceSnapshots.encodeAFPServerSnapshot(
            config: startSettings,
            volumes: await server.activeVolumes(),
            sessions: await server.sessions(),
            serviceID: id
        )
    }

    func perform(_ action: ServiceAction) async throws -> DaemonValue? {
        let params = action.params
        let message = params["message"]?.stringValue
        switch action.name {
        case "list_volumes":
            let volumes = await server.activeVolumes().map(DaemonServiceSnapshots.encodeVolume)
            return answer(["count": .int(volumes.count), "volumes": .array(volumes)])
        case "add_volume":
            return try await addVolume(action)
        case "remove_volume":
            return try await removeVolume(params)
        case "update_volume":
            return try await updateVolume(params)
        case "broadcast_message":
            guard let message else { throw DaemonError.invalidArgument("'message' is required.") }
            await server.sendServerMessage(message)
            return answer(["broadcast": .string(message), "ok": true])
        case "disconnect_peer":
            guard let peerID = params["peer_id"]?.stringValue, !peerID.isEmpty else {
                throw DaemonError.invalidArgument("'peer_id' is required.")
            }
            await server.disconnectPeer(peerID: peerID)
            return answer(["disconnected_peer": .string(peerID), "ok": true])
        case "disconnect_session":
            guard let sessionID: UInt32 = try DaemonServiceConfigParser.optionalInteger(params["session_id"], "session_id") else {
                throw DaemonError.invalidArgument("'session_id' (integer) is required for disconnect_session.")
            }
            let grace: Int? = try DaemonServiceConfigParser.optionalInteger(params["grace_seconds"], "grace_seconds", in: 0...86_400)
            let ok = await server.disconnectSession(id: sessionID, grace: .seconds(grace ?? 0), message: message)
            return answer(["disconnected_session_id": .int(Int(sessionID)), "ok": .bool(ok)])
        case "cancel_shutdown":
            await server.cancelShutdown(message: message)
            return answer(["action": "cancel_shutdown", "ok": true])
        case "set_login_message":
            await server.setLoginMessage(message ?? "")
            return answer(["login_message": .string(message ?? ""), "ok": true])
        default:
            return nil
        }
    }

    private func addVolume(_ action: ServiceAction) async throws -> DaemonValue {
        var settings = try DaemonServiceConfigParser.parseVolume(action.params, secrets: action.secrets)
        if settings.kind == .folder {
            var isFolder: ObjCBool = false
            guard unsafe FileManager.default.fileExists(atPath: settings.path, isDirectory: &isFolder), isFolder.boolValue else {
                throw DaemonError.invalidArgument("Directory does not exist: \(settings.path)")
            }
            if settings.name.isEmpty {
                let folderName = URL(fileURLWithPath: settings.path).lastPathComponent
                settings.name = folderName.isEmpty ? "Shared" : folderName
            }
        }
        let config = await server.config
        let share: (volume: any AFPServerVolume, access: AFPVolumeAccess)
        do {
            share = try AFPVolumeFactory.makeShare(
                from: settings,
                volumeID: await server.allocateVolumeID(),
                allowGuest: config.allowGuest,
                macEncoding: config.macEncoding,
                unicodeNormalization: config.unicodeNormalization
            )
        } catch where settings.isDiskImage {
            throw DaemonError.invalidArgument("Failed to open classic disk image '\(settings.path)': \(error)")
        }
        await server.addVolume(share.volume, access: share.access)
        await Self.update(audiences, from: server)
        return DaemonServiceSnapshots.encodeAddedVolume(share.volume, settings: settings, serviceID: id)
    }

    private func removeVolume(_ params: [String: DaemonValue]) async throws -> DaemonValue {
        guard let volumeID = try await volume(in: params, for: "remove_volume").id else {
            return answer(["removed": false, "ok": false])
        }
        let removed = await server.removeVolume(volumeID: volumeID)
        await Self.update(audiences, from: server)
        return answer(["volume_id": .int(Int(volumeID)), "removed": .bool(removed), "ok": .bool(removed)])
    }

    private func updateVolume(_ params: [String: DaemonValue]) async throws -> DaemonValue {
        guard let current = try await volume(in: params, for: "update_volume").snapshot else {
            return answer(["updated": false, "ok": false])
        }
        let newName = params["new_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let readOnly = params["read_only"]?.boolValue
        var access = current.access
        // Without an explicit `guest_write`, guests keep write access only if they have it now.
        let guestWrite = params["guest_write"]?.boolValue ?? !access.guestReadOnly
        access.guestReadOnly = (readOnly ?? current.isReadOnly) || !guestWrite
        if let audience = DaemonServiceConfigParser.peerAudience(params) { access.p2pAudience = audience }
        let updated = await server.updateVolume(
            volumeID: current.volumeID,
            name: newName?.isEmpty == false ? newName : nil,
            isReadOnly: readOnly,
            access: access,
            isTimeMachineTarget: params["time_machine"]?.boolValue,
            quotaMegabytes: params.keys.contains("quota_mb")
                ? .some(try DaemonServiceConfigParser.quotaMegabytes(params["quota_mb"])) : nil,
            legacyVolumeSizeCap: try DaemonServiceConfigParser.legacyVolumeCap(params["legacy_volume_cap"]),
            autoRestoreTypeCreator: params["fix_a_fork"]?.boolValue
        )
        await Self.update(audiences, from: server)
        return answer(["volume_id": .int(Int(current.volumeID)), "updated": .bool(updated), "ok": .bool(updated)])
    }

    /// The volume that the parameters name by `volume_id` or `name`, as far as there is one.
    private func volume(
        in params: [String: DaemonValue], for action: String
    ) async throws -> (id: UInt16?, snapshot: AFPServerVolumeSnapshot?) {
        let volumes = await server.activeVolumes()
        if let id = params["volume_id"]?.intValue.flatMap(UInt16.init(exactly:)), id > 0 {
            return (id, volumes.first { $0.volumeID == id })
        }
        guard let name = params["name"]?.stringValue, !name.isEmpty else {
            throw DaemonError.invalidArgument("'volume_id' or 'name' is required for \(action).")
        }
        let found = volumes.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        return (found?.volumeID, found)
    }

    /// A volume that `audiences` does not list yet is hidden from peers.
    private static func update(_ audiences: LiveVolumeMetaRegistry, from server: AFPServerCore) async {
        await audiences.refresh {
            Dictionary(uniqueKeysWithValues: await server.activeVolumes().map {
                ($0.volumeID, (name: $0.name, defaultAudience: $0.access.p2pAudience, isReadOnly: $0.isReadOnly))
            })
        }
    }
}

/// Keeps why the server did not start until `waitUntilListening()` returns.
private final class StartErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: (any Error)?

    func set(_ error: any Error) {
        lock.withLock { stored = error }
    }

    var error: (any Error)? {
        lock.withLock { stored }
    }
}

#endif
