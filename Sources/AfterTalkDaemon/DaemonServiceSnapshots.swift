// DaemonServiceSnapshots.swift
// AfterTalkDaemon
//
// The status of every kind of service as a `DaemonValue`. The encoders take plain values, never a
// running server, so that anything that runs these services can answer in the same format.

#if !os(WASI)

public import AFPServer
public import AfterTalkChat
public import AfterTalkClient
public import AirPrintBridge
public import AppleTalkCore
public import AppleTalkP2P
public import AppleTalkRouter
public import ARAPServer
import ClassicMacArchives
import Foundation
public import MacIPGateway
public import NetBootServer
public import PAPProtocol
public import RetroProxy
public import TimeServer
import Utilities

/// Structured snapshot encoders producing canonical ``DaemonValue`` objects for
/// `aft daemon status`, `AfterTalkMCP`, and Phase 1+ CBOR control-plane responses.
public enum DaemonServiceSnapshots {

    // MARK: - File sharing

    /// The settings that a file server runs with, for the `config` field of its status.
    ///
    /// - Parameters:
    ///   - boundTCPPort: The port that the server listens on, when it differs from `config`.
    ///   - volumes: The volumes it started with.
    public static func encodeAFPServerConfig(
        _ config: AFPServerConfig,
        boundTCPPort: UInt16?,
        volumes: [AFPServerVolumeSnapshot]
    ) -> DaemonValue {
        .object([
            "server_name": .string(config.serverName),
            "enable_appletalk": .bool(config.enableAppleTalk),
            "enable_tcp": .bool(config.enableTCP),
            "tcp_host": .string(config.tcpHost),
            "tcp_port": .int(Int(boundTCPPort ?? config.tcpPort)),
            "allow_guest": .bool(config.allowGuest),
            "auth_user": config.users.first.map { .string($0.username) } ?? .null,
            "user_count": .int(config.users.count),
            "allow_change_password": .bool(config.userStore != nil),
            "supports_change_password": .bool(config.supportsPasswordChange),
            "login_message": .string(config.loginMessage),
            "mac_encoding": .string(config.macEncoding.rawValue),
            "unicode_normalization": .string(config.unicodeNormalization.rawValue),
            "uam_policy_uniform": .bool(config.transportUAMPolicy.isUniform),
            "tcp_uams": .array(config.advertisedUAMs(for: .localLAN, transport: .tcp).map { .string($0) }),
            "appletalk_uams": .array(config.advertisedUAMs(for: .localLAN, transport: .etherTalk).map { .string($0) }),
            "volumes": .array(volumes.map { .string($0.name) }),
            "proxy_volumes": .array(volumes.compactMap(encodeProxyVolume)),
        ])
    }

    /// - Parameter config: The answer of ``encodeAFPServerConfig(_:boundTCPPort:volumes:)`` when the server started.
    public static func encodeAFPServerSnapshot(
        config: DaemonValue,
        networks: [AppleTalkServedNetwork],
        volumes: [AFPServerVolumeSnapshot],
        sessions: [AFPServerSessionInfo],
        serviceID: String
    ) -> DaemonValue {
        .object([
            "service_id": .string(serviceID),
            "kind": .string("afp_server"),
            "config": config,
            "networks": encodeNetworks(networks),
            "volumes": .array(volumes.map { .string($0.name) }),
            "proxy_volumes": .array(volumes.compactMap(encodeProxyVolume)),
            "active_sessions": .array(sessions.map { s in
                .object([
                    "id": .int(Int(s.id)),
                    "client": .string(s.clientDescription),
                    "user": .string(s.userName),
                    "is_guest": .bool(s.isGuest),
                    "open_forks": .int(s.openForks),
                    "open_volumes": .array(s.openVolumes.map { .string($0) }),
                ])
            }),
        ])
    }

    /// One volume in the answer to `list_volumes`.
    public static func encodeVolume(_ v: AFPServerVolumeSnapshot) -> DaemonValue {
        let kind: AFPSharedVolumeKind = v.isRemoteAFP ? .remoteAFP : v.isDiskImage ? .diskImage : .folder
        var dict: [String: DaemonValue] = [
            "volume_id": .int(Int(v.volumeID)),
            "name": .string(v.name),
            "kind": .string(kind.rawValue),
            "is_disk_image": .bool(v.isDiskImage),
            "is_remote_afp": .bool(v.isRemoteAFP),
            "is_read_only": .bool(v.isReadOnly),
            "time_machine": .bool(v.isTimeMachineTarget),
            "quota_mb": v.quotaMegabytes.map { .int(Int(clamping: $0)) } ?? .null,
            "legacy_volume_cap": .string(v.legacyVolumeSizeCap.rawValue),
            "fix_a_fork": .bool(v.autoRestoreTypeCreator),
            "p2p_audience": .string(v.access.p2pAudience.rawValue),
            "guest_write": .bool(!v.access.guestReadOnly),
        ]
        if v.isRemoteAFP, let remote = v.remoteAFPConfig {
            dict["remote_afp"] = .object(encodeRemoteAFP(remote))
        }
        return .object(dict)
    }

    /// The answer to `add_volume` for a volume that a running server shares.
    static func encodeAddedVolume(
        _ volume: any AFPServerVolume, settings: AFPSharedVolumeConfig, serviceID: String
    ) -> DaemonValue {
        encodeAddedVolume(
            named: volume.name,
            volumeID: volume.volumeID,
            isReadOnly: volume.isReadOnly,
            containerFormat: (volume as? DiskImageVolume)?.containerFormat.rawValue,
            settings: settings,
            serviceID: serviceID
        )
    }

    /// The answer to `add_volume`. Its keys depend on the kind of volume.
    ///
    /// - Parameters:
    ///   - volumeID: `nil` while no server shares the volume.
    ///   - containerFormat: The format of a disk image.
    public static func encodeAddedVolume(
        named name: String,
        volumeID: UInt16?,
        isReadOnly: Bool,
        containerFormat: String?,
        settings: AFPSharedVolumeConfig,
        serviceID: String
    ) -> DaemonValue {
        var dict: [String: DaemonValue] = [
            "service_id": .string(serviceID),
            "volume_id": volumeID.map { .int(Int($0)) } ?? .null,
            "name": .string(name),
            "kind": .string(settings.kind.rawValue),
            "is_read_only": .bool(isReadOnly),
            "p2p_audience": .string(settings.p2pAudience.rawValue),
            "ok": .bool(true),
        ]
        if let remote = settings.remoteAFPConfig {
            dict["is_remote_afp"] = .bool(true)
            dict["remote_afp"] = .object(encodeRemoteAFP(remote))
            return .object(dict)
        }
        dict["is_disk_image"] = .bool(settings.isDiskImage)
        dict["time_machine"] = .bool(settings.isTimeMachineTarget)
        dict["quota_mb"] = settings.quotaMegabytes.map { .int(Int(clamping: $0)) } ?? .null
        if let containerFormat {
            dict["container_format"] = .string(containerFormat)
        } else {
            dict["legacy_volume_cap"] = .string(settings.legacyVolumeSizeCap.rawValue)
            dict["fix_a_fork"] = .bool(settings.autoRestoreTypeCreator)
        }
        return .object(dict)
    }

    /// The other server behind a bridged volume, without its passwords.
    static func encodeRemoteAFP(_ remote: RemoteAFPProxyConfig) -> [String: DaemonValue] {
        [
            "host": .string(remote.host),
            "port": .int(Int(remote.port)),
            "volume": .string(remote.remoteVolume),
            "is_guest": .bool(remote.isGuest),
            "username": remote.isGuest ? .null : .string(remote.username),
            "url": .string(remote.formattedURL(includeCredentials: false)),
        ]
    }

    private static func encodeProxyVolume(_ v: AFPServerVolumeSnapshot) -> DaemonValue? {
        guard v.isRemoteAFP, let remote = v.remoteAFPConfig else { return nil }
        return .object(encodeRemoteAFP(remote).merging([
            "volume_id": .int(Int(v.volumeID)),
            "display_name": .string(v.name),
            "read_only": .bool(v.isReadOnly),
        ]) { $1 })
    }

    // MARK: - Printing

    /// - Parameters:
    ///   - boundPrinters: The printers that are visible on AppleTalk, `nil` when AppleTalk printing is off.
    ///   - lprPort: The port that the LPR server listens on, `nil` when it is off.
    public static func encodePrintServerSnapshot(
        config: PrintServerServiceConfiguration,
        outputMode: String,
        appleTalk: PrinterServers.Snapshot?,
        isPeersOnly: Bool = false,
        lprPort: UInt16?,
        jobs: [DaemonPrintJobRecorder.Entry],
        serviceID: String
    ) -> DaemonValue {
        .object([
            "service_id": .string(serviceID),
            "kind": .string("print_server"),
            "config": .object([
                "printer_name": .string(config.printerName),
                "printer_types": .array(config.printerTypes.map { .string($0.rawValue) }),
                "zone": .string(config.zone),
                "green_bar": .bool(config.greenBarPaper),
                "output_mode": .string(outputMode),
                "pap_enabled": .bool(appleTalk != nil),
                "peers_only": .bool(isPeersOnly && appleTalk != nil),
                "bound_printers": .array((appleTalk?.printers ?? []).map { b in
                    .object([
                        "name": .string(b.printerName),
                        "type": .string(b.printerType.rawValue),
                        "nbp_type": .string(b.nbpType),
                        "address": .string("\(b.address.network).\(b.address.node).\(b.address.socket)"),
                        "interface": .string(b.interface),
                    ])
                }),
                "networks": encodeNetworks(appleTalk?.networks ?? []),
                "lpr_enabled": .bool(lprPort != nil),
                "lpr_bind_host": .string(config.lprBindHost),
                "lpr_port": lprPort.map { .int(Int($0)) } ?? .null,
            ]),
            "recent_jobs": DaemonValue.fromEncodable(jobs),
        ])
    }

    public static func encodeAirPrintSnapshot(_ snap: AirPrintBridgeSnapshot, serviceID: String) -> DaemonValue {
        .object([
            "service_id": .string(serviceID),
            "kind": .string("airprint_bridge"),
            "is_running": .bool(snap.isRunning),
            "bind_host": .string(snap.bindHost),
            "port": .int(Int(snap.boundPort)),
            "advertised_host": .string(snap.advertisedHost),
            "bonjour_enabled": .bool(snap.bonjourEnabled),
            "networks": encodeNetworks(snap.networks),
            "printers": .array(snap.printers.map { p in
                .object(encodeAirPrintPrinter(p, of: snap).merging([
                    "zone": .string(p.zone),
                    "address": .string(p.address),
                    "interface": .string(p.interface),
                    "uuid": .string(p.deterministicUUID),
                ]) { $1 })
            }),
            "recent_jobs": .array(snap.recentJobs.map { j in
                .object(encodeAirPrintJob(j).merging([
                    "incoming_bytes": .int(j.incomingBytes),
                    "forwarded_bytes": .int(j.forwardedBytes),
                ]) { $1 })
            }),
        ])
    }

    /// One printer in the answer to `list_printers`.
    public static func encodeAirPrintPrinter(
        _ p: AirPrintBridgedPrinterConfig, of snap: AirPrintBridgeSnapshot
    ) -> [String: DaemonValue] {
        [
            "id": .string(p.id),
            "display_name": .string(p.displayName),
            "appletalk_target": .string(p.appleTalkTarget),
            "printer_type": .string(p.printerType.rawValue),
            // A bridge that is off has no address.
            "ipp_uri": snap.boundPort == 0
                ? .null : .string("ipp://\(snap.advertisedHost):\(snap.boundPort)/\(p.resourcePath)"),
            "color_supported": .bool(p.colorSupported),
        ]
    }

    /// One job in the answer to `list_jobs`.
    public static func encodeAirPrintJob(_ j: AirPrintJobEvent) -> [String: DaemonValue] {
        [
            "job_id": .int(Int(j.jobID)),
            "printer": .string(j.printerName),
            "job_name": .string(j.jobName),
            "user": .string(j.requestingUser),
            "format": .string(j.documentFormat),
            "state": .int(Int(j.state.rawValue)),
            "detail": .string(j.detail),
        ]
    }

    // MARK: - Networks

    public static func encodeRouterSnapshot(_ snap: RouterSnapshot, serviceID: String) -> DaemonValue {
        let portValues: [DaemonValue] = snap.ports.map { p in
            var dict: [String: DaemonValue] = [:]
            dict["id"] = .string(p.id)
            dict["kind"] = .string(p.kind.displayName)
            dict["interface"] = .string(p.interface)
            dict["seed_mode"] = .string(p.seedMode.displayName)
            dict["is_extended"] = .bool(p.isExtended)
            dict["phase1_transition_enabled"] = .bool(p.phase1TransitionEnabled)
            dict["is_active"] = .bool(p.isActive)
            dict["is_seeded"] = .bool(p.isSeeded)
            dict["address"] = p.address.map { .string("\($0.network).\($0.node)") } ?? .null
            dict["network_range"] = p.networkRange.map { .string("\($0.start)-\($0.end)") } ?? .null
            dict["default_zone"] = p.defaultZone.map { .string($0) } ?? .null
            dict["zones"] = .array(p.zones.map { .string($0) })
            dict["rx_packets"] = .int(Int(p.rxPackets))
            dict["tx_packets"] = .int(Int(p.txPackets))
            dict["forwarded_packets"] = .int(Int(p.forwardedPackets))
            dict["dropped_packets"] = .int(Int(p.droppedPackets))
            dict["local_delivered_packets"] = .int(Int(p.localDeliveredPackets))
            dict["problem"] = p.problem.map { .string($0) } ?? .null
            return .object(dict)
        }
        let routeValues: [DaemonValue] = snap.routes.map { r in
            var dict: [String: DaemonValue] = [:]
            dict["range"] = .string("\(r.networkRange.start)-\(r.networkRange.end)")
            dict["port_id"] = .string(r.portID)
            dict["next_hop"] = r.nextHop.map { .string("\($0.network).\($0.node)") } ?? .null
            dict["hops"] = .int(Int(r.hops))
            dict["state"] = .string(r.state.rawValue)
            dict["is_extended"] = .bool(r.isExtended)
            dict["zones"] = .array(r.zones.map { .string($0) })
            return .object(dict)
        }
        return .object([
            "service_id": .string(serviceID),
            "kind": .string("router"),
            "phase1_transition_routing": .bool(snap.phase1TransitionRouting),
            "ports": .array(portValues),
            "routes": .array(routeValues),
            "zones": .array(snap.zones.map { .string($0.zoneName) }),
            "counters": .object([
                "forwarded": .int(Int(snap.stats.totalForwarded)),
                "dropped": .int(Int(snap.stats.totalDropped)),
                "local_delivered": .int(Int(snap.stats.totalLocalDelivered)),
                "hop_limit_drops": .int(Int(snap.stats.hopLimitDrops)),
                "no_route_drops": .int(Int(snap.stats.noRouteDrops)),
                "checksum_drops": .int(Int(snap.stats.checksumDrops)),
                "bogus_source_drops": .int(Int(snap.stats.bogusSourceDrops)),
                "firewall_drops": .int(Int(snap.stats.firewallDrops)),
            ]),
            "blocked": .array(PacketFirewallLog.shared.snapshot().map(encodeBlockedTraffic)),
        ])
    }

    /// The sender chose the addresses, so they prove nothing about who it is.
    private static func encodeBlockedTraffic(_ b: BlockedTraffic) -> DaemonValue {
        .object([
            "origin": .string(b.origin),
            "source": .string(b.source),
            "destination": .string(b.destination),
            "rule": .string(b.rule.rawValue),
            "reason": .string(b.rule.displayName),
            "count": .int(b.count),
            "last_seen": .string(b.lastSeen.ISO8601Format()),
        ])
    }

    /// The networks that a service runs on. `address` is missing where it does not run, with the reason in
    /// `problem` if there is one.
    static func encodeNetworks(_ networks: [AppleTalkServedNetwork]) -> DaemonValue {
        .array(networks.map { network in
            var dict: [String: DaemonValue] = ["interface": .string(network.interface)]
            dict["address"] = network.addressText.map { .string($0) }
            dict["problem"] = network.problem.map { .string($0) }
            dict["warning"] = network.warning.map { .string($0) }
            dict["same_network_as"] = network.sameNetworkAs.map { .string($0) }
            return .object(dict)
        })
    }

    public static func encodeMacIPSnapshot(_ snap: MacIPGatewaySnapshot, serviceID: String) -> DaemonValue {
        let leaseValues: [DaemonValue] = snap.leases.map { l in
            .object([
                "ip": .string(l.ipAddress.description),
                "appletalk": .string(l.appleTalkAddressString),
                "interface": .string(l.interface),
                "kind": .string(l.kind.rawValue),
            ])
        }
        var dict: [String: DaemonValue] = [:]
        dict["service_id"] = .string(serviceID)
        dict["kind"] = .string("macip")
        dict["is_running"] = .bool(snap.isRunning)
        dict["gateway_name"] = .string(snap.gatewayName)
        dict["networks"] = encodeNetworks(snap.networks)
        dict["mode"] = .string(snap.directInterface == nil ? "shared" : "direct")
        if let interface = snap.directInterface { dict["lan_interface"] = .string(interface) }
        if let problem = snap.problem { dict["problem"] = .string(problem) }
        dict["subnet"] = .string(snap.subnet.description)
        dict["gateway_ip"] = .string(snap.gatewayIP.description)
        dict["dns_server"] = .string(snap.dnsServer.description)
        dict["active_tcp"] = .int(snap.activeTCPConnections)
        dict["active_udp"] = .int(snap.activeUDPFlows)
        dict["total_packets_rx"] = .int(Int(snap.totalPacketsRx))
        dict["total_packets_tx"] = .int(Int(snap.totalPacketsTx))
        dict["total_bytes_rx"] = .int(Int(snap.totalBytesRx))
        dict["total_bytes_tx"] = .int(Int(snap.totalBytesTx))
        dict["leases"] = .array(leaseValues)
        return .object(dict)
    }

    /// `nil` for a part that is off.
    public static func encodeTimeServerSnapshot(
        timeLord: TimeLordServerSnapshot?,
        sntp: SNTPServerSnapshot?,
        serviceID: String
    ) -> DaemonValue {
        var obj: [String: DaemonValue] = ["service_id": .string(serviceID), "kind": .string("time_server")]
        if let s = timeLord {
            var tlDict: [String: DaemonValue] = [:]
            tlDict["is_running"] = .bool(s.isRunning)
            tlDict["server_name"] = .string(s.serverName)
            tlDict["networks"] = encodeNetworks(s.networks)
            tlDict["time_zone_mode"] = .string(s.timeZoneMode.rawValue)
            tlDict["requests_served"] = .int(Int(s.requestsServed))
            tlDict["invalid_requests"] = .int(Int(s.invalidRequests))
            obj["timelord"] = .object(tlDict)
        }
        if let s = sntp {
            var sntpDict: [String: DaemonValue] = [:]
            sntpDict["is_running"] = .bool(s.isRunning)
            sntpDict["host"] = .string(s.boundHost)
            sntpDict["port"] = .int(Int(s.boundPort ?? 0))
            sntpDict["requests_served"] = .int(Int(s.requestsServed))
            sntpDict["invalid_packets"] = .int(Int(s.invalidPackets))
            obj["sntp"] = .object(sntpDict)
        }
        return .object(obj)
    }

    // MARK: - Chat

    /// Names and texts come from anyone on the network.
    public static func encodeChatSnapshot(_ s: ChatServerSnapshot, serviceID: String) -> DaemonValue {
        .object([
            "service_id": .string(serviceID),
            "kind": .string("chat"),
            "is_running": .bool(s.isRunning),
            "room": .string(s.roomName),
            "zone": .string(s.zone),
            "nickname": s.nickname.map { .string($0) } ?? .null,
            "networks": encodeNetworks(s.networks),
            "message_count": .int(s.messageCount),
            "last_message_id": .int(Int(s.lines.last?.id ?? 0)),
            "typing": .array(s.typing.map { .string($0) }),
            "users": .array(s.users.map { user in
                .object([
                    "nickname": .string(user.nickname),
                    "is_online": .bool(user.presence == .online),
                    "is_idle": .bool(user.isIdle),
                    "last_active": .string(user.lastActive.ISO8601Format()),
                ])
            }),
        ])
    }

    public static func encodeChatLine(_ line: ChatLine) -> DaemonValue {
        var fields: [String: DaemonValue] = [:]
        if let about = line.about {
            fields["about"] = encodeQuote(about.line, about.nickname, about.text)
        }
        let kind = switch line.event {
        case .message: "message"
        case .action: "action"
        case .reaction(true): "reaction"
        case .reaction(false): "reaction_taken_back"
        case .picture: "picture"
        case .presence(.online): "joined"
        case .presence: "left"
        }
        return .object([
            "id": .int(Int(line.id)),
            "date": .string(line.date.ISO8601Format()),
            "kind": .string(kind),
            "nickname": .string(line.nickname),
            "text": .string(line.text),
        ].merging(encodeStyles(line.styles, of: line.text)) { $1 }.merging(fields) { $1 })
    }

    /// What a reply or a reaction is about. The ID is left out if the line is not in the room.
    private static func encodeQuote(_ line: UInt32, _ nickname: String, _ text: String) -> DaemonValue {
        var fields: [String: DaemonValue] = ["nickname": .string(nickname), "text": .string(text)]
        if line != 0 { fields["id"] = .int(Int(line)) }
        return .object(fields)
    }

    /// `runs`, the text in stretches with their styles, or nothing if all is plain.
    private static func encodeStyles(_ styles: ChatStyles, of text: String) -> [String: DaemonValue] {
        if styles.isPlain { return [:] }
        return ["runs": .array(styles.runs(of: text).map { run in
            var fields: [String: DaemonValue] = ["text": .string(run.text)]
            for (name, style) in ChatStyle.names where run.style.contains(style) { fields[name] = .bool(true) }
            if let color = run.style.color { fields["color"] = .string(color.name) }
            return .object(fields)
        })]
    }

    public static func encodeNetBootImage(_ img: NetBootImageSet) -> DaemonValue {
        var dict: [String: DaemonValue] = [:]
        dict["id"] = .int(Int(img.id.rawValue))
        dict["name"] = .string(img.name)
        dict["architecture"] = .string(img.architecture)
        dict["is_default"] = .bool(img.isDefault)
        dict["is_enabled"] = .bool(img.isEnabled)
        dict["booter_path"] = .string(img.booterRelativePath)
        dict["system_image_path"] = .string(img.systemImageRelativePath)
        dict["system_image_bytes"] = .int(Int(img.systemImageSizeBytes))
        return .object(dict)
    }

    public static func encodeA2BootFile(_ f: A2BootFileInfo) -> DaemonValue {
        .object([
            "kind": .int(Int(f.kind.rawValue)),
            "stage": .string(f.kind.stageLabel),
            "display_name": .string(f.kind.displayName),
            "nbp_type": .string(f.nbpType),
            "file_name": .string(f.fileName),
            "relative_path": .string(f.relativePath),
            "size_bytes": .int(Int(f.sizeBytes)),
            "block_count": .int(Int(f.blockCount)),
        ])
    }

    public static func encodeNetBootSnapshot(
        _ s: NetBootServerSnapshot,
        config: NetBootServerConfiguration,
        serviceID: String
    ) -> DaemonValue {
        let clientsURL = config.clientsDirectory
            ?? config.imagesDirectory.appendingPathComponent("NetBootClients", isDirectory: true)
        let shadows = NetBootClientShadowInfo.scan(clientsDirectory: clientsURL)
        var dict: [String: DaemonValue] = [:]
        dict["service_id"] = .string(serviceID)
        dict["kind"] = .string("netboot")
        dict["is_running"] = .bool(s.isRunning)
        dict["ppc_enabled"] = .bool(config.enablePowerPCNetBoot)
        dict["server_ip"] = .string(s.serverIP.description)
        dict["images_count"] = .int(s.images.count)
        dict["images"] = .array(s.images.map(encodeNetBootImage))
        dict["client_shadows"] = DaemonValue.fromEncodable(shadows)
        dict["tftp_port"] = s.tftp?.boundPort.map { .int(Int($0)) } ?? .null
        dict["tftp_transfers"] = .int(Int(s.tftp?.transfersCompleted ?? 0))
        dict["bsdp_port"] = s.bsdp?.boundPort.map { .int(Int($0)) } ?? .null
        dict["bsdp_clients"] = .int(s.bsdp?.activeNetBoot1Leases.count ?? 0)
        dict["afp_running"] = .bool(s.afpRunning)
        dict["afp_port"] = s.afpPort.map { .int(Int($0)) } ?? .null
        dict["afp_connected_clients"] = .int(s.afpConnectedClients)
        dict["netboot1_enabled"] = .bool(config.netBoot1.isEnabled)
        if let a2 = s.apple2 {
            dict["apple2"] = .object([
                "enabled": .bool(true),
                "is_running": .bool(a2.isRunning),
                "server_name": .string(a2.serverName),
                "zone": .string(a2.zone),
                "networks": encodeNetworks(a2.networks),
                "registered_nbp_types": .array(a2.registeredNBPTypes.map { .string($0) }),
                "boot_files": .array(a2.bootFiles.map(encodeA2BootFile)),
                "blocks_served": .int(Int(a2.blocksServed)),
                "bytes_served": .int(Int(a2.bytesServed)),
                "completed_boots": .int(Int(a2.completedBoots)),
                "invalid_requests": .int(Int(a2.invalidRequests)),
                "afp_running": .bool(a2.afpRunning),
                "afp_connected_clients": .int(a2.afpConnectedClients),
            ])
        } else {
            dict["apple2"] = .object(["enabled": .bool(config.apple2.isEnabled), "is_running": .bool(false)])
        }
        return .object(dict)
    }

    public static func encodeRetroLogEntry(_ entry: RetroProxyLogEntry) -> DaemonValue {
        var dict: [String: DaemonValue] = [:]
        dict["id"] = .int(Int(entry.id))
        dict["timestamp"] = .string(ISO8601DateFormatter().string(from: entry.timestamp))
        dict["kind"] = .string(entry.kind.rawValue)
        dict["client"] = .string(entry.clientAddress)
        dict["summary"] = .string(entry.summary)
        dict["status"] = .string(entry.status)
        dict["bytes"] = .int(Int(entry.bytesTransferred))
        dict["is_error"] = .bool(entry.isError)
        return .object(dict)
    }

    /// `nil` for a part that is off.
    ///
    /// - Parameter log: The newest entries come last. The status holds the last 20 of them.
    public static func encodeRetroProxySnapshot(
        http: (config: RetroHTTPProxyConfiguration, stats: RetroHTTPProxyStats)?,
        tls: RetroTLSBridgeStats?,
        log: [RetroProxyLogEntry],
        serviceID: String
    ) -> DaemonValue {
        var obj: [String: DaemonValue] = [
            "service_id": .string(serviceID),
            "kind": .string("retro_proxy"),
            "is_running": .bool(http != nil || tls != nil),
        ]
        if let (httpCfg, st) = http {
            obj["bind_host"] = .string(httpCfg.bindHost)
            obj["http_port"] = .int(Int(st.boundPort))
            obj["active_connections"] = .int(st.activeConnections)
            obj["total_requests"] = .int(Int(st.totalRequests))
            obj["total_bytes_transferred"] = .int(Int(st.totalBytesTransferred))
            obj["transform_mode"] = .string(httpCfg.transformMode.rawValue)
            obj["upgrade_http_to_https"] = .bool(httpCfg.upgradeHTTPToHTTPS)
            obj["transcode_modern_images"] = .bool(httpCfg.transcodeModernImages)
            obj["max_image_width"] = .int(httpCfg.maxImageWidth)
            obj["wayback_date"] = .string(httpCfg.waybackDate)
        }
        if let tst = tls {
            obj["tls_running"] = .bool(true)
            obj["tls_active_listeners"] = .int(tst.activeListeners)
            obj["tls_active_sessions"] = .int(tst.activeSessions)
            obj["tls_total_sessions"] = .int(Int(tst.totalSessions))
            obj["tls_total_bytes"] = .int(Int(tst.totalBytesTransferred))
        } else {
            obj["tls_running"] = .bool(false)
        }
        let recent = log.suffix(20).map(encodeRetroLogEntry)
        obj["recent_logs"] = .array(recent)
        return .object(obj)
    }

    public static func encodeARAPSnapshot(_ s: ARAPServerSnapshot, serviceID: String) -> DaemonValue {
        let clientValues: [DaemonValue] = s.clients.map { c in
            var cDict: [String: DaemonValue] = [:]
            cDict["id"] = .string(c.id)
            cDict["protocol"] = .string(c.dialInProtocol.rawValue)
            cDict["phase"] = .string(c.phase.rawValue)
            cDict["username"] = .string(c.username)
            cDict["auth_method"] = c.authMethod.map { .string($0) } ?? .null
            cDict["assigned_address"] = c.assignedAddress.map { .string("\($0.network).\($0.node)") } ?? .null
            cDict["assigned_ipv4"] = c.assignedIPv4.map { .string($0.description) } ?? .null
            cDict["address_display"] = .string(c.addressDisplay)
            cDict["rx_packets"] = .int(Int(c.rxPackets))
            cDict["tx_packets"] = .int(Int(c.txPackets))
            cDict["rx_bytes"] = .int(Int(c.rxBytes))
            cDict["tx_bytes"] = .int(Int(c.txBytes))
            return .object(cDict)
        }
        var dict: [String: DaemonValue] = [:]
        dict["service_id"] = .string(serviceID)
        dict["kind"] = .string("arap")
        dict["is_running"] = .bool(s.isRunning)
        dict["protocol_mode"] = .string(s.protocolMode.rawValue)
        dict["network"] = .int(Int(s.network))
        dict["zone"] = .string(s.zone)
        dict["ppp_subnet"] = s.pppSubnet.map { .string($0.description) } ?? .null
        dict["ppp_gateway_ip"] = s.pppGatewayIP.map { .string($0.description) } ?? .null
        dict["ppp_primary_dns"] = s.pppPrimaryDNS.map { .string($0.description) } ?? .null
        dict["ppp_secondary_dns"] = s.pppSecondaryDNS.map { .string($0.description) } ?? .null
        dict["serial_device"] = s.serialDevice.map { .string($0) } ?? .null
        dict["serial_active"] = .bool(s.serialActive)
        dict["serial_problem"] = s.serialProblem.map { .string($0) }
        dict["tcp_bound_address"] = s.tcpBoundAddress.map { .string($0) } ?? .null
        dict["tcp_bound_port"] = s.tcpBoundPort.map { .int(Int($0)) } ?? .null
        dict["active_clients"] = .int(s.clients.count)
        dict["clients"] = .array(clientValues)
        dict["total_sessions_served"] = .int(Int(s.totalSessionsServed))
        return .object(dict)
    }

    // MARK: - Backups, peers and packets

    public static func encodeBackupSnapshot(_ snap: AFPBackupManagerSnapshot, serviceID: String) -> DaemonValue {
        .object(encodeBackupJobs(snap, serviceID: serviceID).merging(["kind": .string("backup")]) { $1 })
    }

    /// The answer to `list_jobs`.
    public static func encodeBackupJobs(_ snap: AFPBackupManagerSnapshot, serviceID: String) -> [String: DaemonValue] {
        [
            "service_id": .string(serviceID),
            "is_scheduler_running": .bool(snap.isSchedulerRunning),
            "overdue_count": .int(snap.overdueCount),
            "running_count": .int(snap.runningCount),
            "jobs": DaemonValue.fromEncodable(snap.jobs),
        ]
    }

    public static func encodeP2PSnapshot(_ snap: P2PSnapshot, config: P2PNodeConfig, serviceID: String) -> DaemonValue {
        .object([
            "service_id": .string(serviceID),
            "kind": .string("p2p"),
            "is_running": .bool(snap.isRunning),
            "peer_code": .string(snap.peerCode),
            "fingerprint": .string(snap.fingerprint),
            "display_name": .string(config.displayName),
            "zone_name": .string(config.zoneName),
            "connected_relays": .int(snap.connectedRelayCount),
            "trusted_peer_count": .int(snap.trustedPeers.count),
            "lobby": encodeLobby(snap.lobby, peers: snap.trustedPeers),
        ])
    }

    /// A message between two people in the Lobby.
    public static func encodeLobbyMessage(_ message: LobbyMessageToOne) -> DaemonValue {
        let kind = switch message.kind {
        case .say: "message"
        case .do: "action"
        case .react: "reaction"
        case .unreact: "reaction_taken_back"
        }
        let about = message.about.map { ["about": encodeQuote(0, $0.name, $0.text)] } ?? [:]
        let file = message.file.map { file -> [String: DaemonValue] in
            var fields: [String: DaemonValue] = ["size": .int(Int(file.total)), "state": .string(message.transfer?.step.rawValue ?? "")]
            fields["reason"] = message.transfer?.reason.map { .string($0.rawValue) }
            fields["path"] = message.transfer?.path.map { .string($0) }
            return ["file": .object(fields)]
        } ?? [:]
        return .object([
            "date": .string(message.date.ISO8601Format()),
            "kind": .string(message.file == nil ? kind : "file"),
            "direction": .string(message.isOwn ? "sent" : "received"),
            "nickname": .string(message.name),
            "computer": .string(message.node),
            "computer_id": .string(message.correspondent.node.p2pHexString),
            "text": .string(message.text),
        ].merging(encodeStyles(message.styles, of: message.text)) { $1 }.merging(about) { $1 }.merging(file) { $1 })
    }

    /// The chat room that trusted peers share. Names come from anyone in it.
    public static func encodeLobby(_ lobby: LobbyService.Status, peers: [TrustedPeerRecord]) -> DaemonValue {
        .object([
            "is_on": .bool(lobby.isOn),
            "peer_count": .int(lobby.peerCount),
            "nodes": .array(lobby.nodes.map { node in
                .object([
                    "id": .string(node.id.p2pHexString),
                    "name": .string(node.name),
                    "is_this_computer": .bool(node.isSelf),
                    "is_trusted_peer": .bool(peers.contains { $0.lobbyID == node.id }),
                    "peer_id": peers.first { $0.lobbyID == node.id }.map { .string($0.peerID) } ?? .null,
                    "is_blocked": .bool(node.isBlocked),
                    "people": .array(node.people.map { person in
                        .object([
                            "name": .string(person.name),
                            "computer": person.computer.map { .string($0) } ?? .null,
                            "is_idle": .bool(node.idle.contains(person)),
                        ])
                    }),
                ])
            }),
        ])
    }

    /// One packet.
    ///
    /// - Parameter redactCredentials: Hides passwords in the hex dump.
    public static func encodePacket(
        _ packet: DecodedAppleTalkPacket,
        includeDetails: Bool,
        includeHex: Bool,
        redactCredentials: Bool
    ) -> DaemonValue {
        var dict: [String: DaemonValue] = [
            "id": .int(Int(packet.id)),
            "timestamp": .string(ISO8601DateFormatter().string(from: packet.timestamp)),
            "interface": .string(packet.interface),
            "protocol": .string(packet.protocolKind.displayLabel),
            "source": .string(packet.sourceAddress),
            "destination": .string(packet.destinationAddress),
            "length": .int(packet.length),
            "summary": .string(packet.summary),
            "has_redacted_credentials": .bool(!packet.redactedByteRanges.isEmpty),
        ]
        if let address = packet.sourceMAC { dict["source_mac"] = .string(address) }
        if let address = packet.destinationMAC { dict["destination_mac"] = .string(address) }
        if includeDetails {
            dict["details"] = .array(packet.details.map { .object(["field": .string($0.field), "value": .string($0.value)]) })
        }
        if includeHex {
            dict["hex_dump"] = .string(redactCredentials
                ? packet.formattedHexDump()
                : DecodedAppleTalkPacket.formatHexDump(packet.rawPayload, redactedRanges: []))
        }
        return .object(dict)
    }

    /// The packets that the monitor holds, the last 50 of them one by one.
    public static func encodePacketBuffer(_ buffer: DaemonSupervisor.PacketBufferSnapshot) -> DaemonValue {
        let recent = buffer.packets.suffix(50).map {
            encodePacket($0, includeDetails: false, includeHex: false, redactCredentials: true)
        }
        return .object([
            "is_capturing": .bool(buffer.isCapturing),
            "interface": .string(buffer.interface),
            "mode": .string(buffer.modeLabel),
            "active_filters": .array(buffer.activeProtocolFilter.map(\.displayLabel).sorted().map { .string($0) }),
            "total_captured": .int(Int(buffer.totalCaptured)),
            "buffered_count": .int(buffer.packets.count),
            "selected_packet_id": buffer.selectedPacketID.map { .int(Int($0)) } ?? .null,
            "recent_packets": .array(recent),
        ])
    }
}

#endif
