// GUIMCPBackend+ServiceActions.swift
// AfterTalkGUI
//
// Live GUI-mirrored service status snapshots (`service_status`) and runtime
// actions (`service_action`) across all GUI-managed background services, keeping
// full parity with `StandaloneMCPBackend`.

import Foundation
import MCP
import AfterTalkClient
import AfterTalkMCP
import AppleTalkCore
import NetBootServer
import RetroProxy
import AFPServer
import ARAPServer
import AppleTalkRouter
import MacIPGateway
import PAPProtocol
import AirPrintBridge
import TimeServer

extension GUIMCPBackend {

    // MARK: - Service Status

    func serviceStatus(serviceID: String) async throws -> Value {
        if let guiID = resolveGUIServiceID(serviceID) {
            if let val = await MainActor.run(body: { [weak appState] () -> Value? in
                guard let appState else { return nil }
                switch guiID {
                case "gui:file_sharing":
                    let s = appState.fileSharingService
                    let sessions: [Value] = s.connectedSessions.map { sess in
                        .object([
                            "id": .int(Int(sess.id)),
                            "client": .string(sess.clientDescription),
                            "user": .string(sess.userName),
                            "is_guest": .bool(sess.isGuest),
                            "open_forks": .int(sess.openForks),
                            "open_volumes": .array(sess.openVolumes.map { .string($0) }),
                        ])
                    }
                    let proxyVolumes: [Value] = s.volumes.compactMap { v in
                        guard v.isRemoteAFP, let cfg = v.remoteAFPConfig else { return nil }
                        return .object([
                            "display_name": .string(v.name),
                            "host": .string(cfg.host),
                            "port": .int(Int(cfg.port)),
                            "volume": .string(cfg.remoteVolume),
                            "is_guest": .bool(cfg.isGuest),
                            "username": cfg.isGuest ? .null : .string(cfg.username),
                            "read_only": .bool(s.effectiveReadOnly(for: v)),
                            "url": .string(cfg.formattedURL(includeCredentials: false)),
                        ])
                    }
                    return .object([
                        "service_id": .string(serviceID),
                        "gui_service_id": .string(guiID),
                        "kind": .string("afp_server"),
                        "managed_by": .string("gui"),
                        "is_running": .bool(s.isRunning),
                        "server_name": .string(s.serverName),
                        "bound_address": .string(s.boundAddress),
                        "bound_tcp_address": .string(s.boundTCPAddress),
                        "tcp_port": .int(Int(s.boundTCPPort)),
                        "allow_guest": .bool(s.allowGuest),
                        "auth_user": s.authUsername.isEmpty ? .null : .string(s.authUsername),
                        "allow_change_password": .bool(s.allowChangePassword && !s.authUsername.isEmpty),
                        "login_message": .string(s.loginMessage),
                        "volumes": .array(s.volumes.map { .string($0.name) }),
                        "proxy_volumes": .array(proxyVolumes),
                        "active_sessions": .array(sessions),
                    ])
                case "gui:print_sharing":
                    let s = appState.printSharingService
                    let jobs: [Value] = s.receivedJobs.map { j in
                        .object([
                            "title": .string(j.title),
                            "source": .string(j.fromAddress),
                            "bytes": .int(j.byteCount),
                            "transport": .string(j.transport.rawValue),
                            "format": .string(j.format),
                            "detail": .string(j.detail),
                        ])
                    }
                    return .object([
                        "service_id": .string(serviceID),
                        "gui_service_id": .string(guiID),
                        "kind": .string("print_server"),
                        "managed_by": .string("gui"),
                        "is_running": .bool(s.isRunning),
                        "printer_name": .string(s.printerName),
                        "zone": .string(s.zone),
                        "green_bar": .bool(s.imageWriterGreenBar),
                        "bound_address": .string(s.boundAddress),
                        "bound_lpr_address": .string(s.boundLPRAddress),
                        "lpr_port": s.boundLPRPort > 0 ? .int(Int(s.boundLPRPort)) : .null,
                        "active_printers": .string(s.activePrinterSummary),
                        "received_jobs": .int(s.receivedJobs.count),
                        "recent_jobs": .array(jobs),
                    ])
                case "gui:airprint_bridge":
                    let s = appState.printSharingService
                    let airPrintJobs: [Value] = s.receivedJobs
                        .filter { $0.transport == .airPrint }
                        .map { j in
                            .object([
                                "title": .string(j.title),
                                "source": .string(j.userHost ?? j.fromAddress),
                                "bytes": .int(j.byteCount),
                                "format": .string(j.format),
                                "detail": .string(j.detail),
                            ])
                        }
                    return .object([
                        "service_id": .string(serviceID),
                        "gui_service_id": .string(guiID),
                        "kind": .string("airprint_bridge"),
                        "managed_by": .string("gui"),
                        "is_running": .bool(s.isAirPrintRunning),
                        "bind_host": .string(s.airPrintBindHost),
                        "port": s.airPrintBoundPort > 0 ? .int(Int(s.airPrintBoundPort)) : .null,
                        "bound_address": .string(s.airPrintBoundAddress),
                        "bonjour_enabled": .bool(s.airPrintEnableBonjour),
                        "printers": .array(s.sharedAirPrintPrinters.map { p in
                            .object([
                                "id": .string(p.id),
                                "display_name": .string(p.displayName),
                                "appletalk_target": .string(p.appleTalkTarget),
                                "printer_type": .string(p.printerType.rawValue),
                                "color_supported": .bool(p.colorSupported),
                            ])
                        }),
                        "recent_jobs": .array(airPrintJobs),
                    ])
                case "gui:router":
                    let snap = appState.routerService.snapshot
                    return .object([
                        "service_id": .string(serviceID),
                        "gui_service_id": .string(guiID),
                        "kind": .string("router"),
                        "managed_by": .string("gui"),
                        "is_running": .bool(appState.routerService.isRunning),
                        "ports_count": .int(snap.ports.count),
                        "routes_count": .int(snap.routes.count),
                        "zones": .array(snap.zones.map { .string($0.zoneName) }),
                    ])
                case "gui:macip":
                    let s = appState.macIPGatewayService
                    return .object([
                        "service_id": .string(serviceID),
                        "gui_service_id": .string(guiID),
                        "kind": .string("macip"),
                        "managed_by": .string("gui"),
                        "is_running": .bool(s.isRunning),
                        "gateway_name": .string(s.gatewayName),
                        "zone": .string(s.zone),
                        "bound_address": .string(s.boundAddress),
                        "subnet": .string(s.subnetCIDR),
                        "gateway_ip": .string(s.gatewayIPDisplay),
                        "dns_server": .string(s.dnsServer),
                        "leases_count": .int(s.leases.count),
                    ])
                case "gui:time_server":
                    let s = appState.timeServerService
                    return .object([
                        "service_id": .string(serviceID),
                        "gui_service_id": .string(guiID),
                        "kind": .string("time_server"),
                        "managed_by": .string("gui"),
                        "is_running": .bool(s.isRunning),
                        "timelord": .object([
                            "is_running": .bool(s.timeLordRunning),
                            "address": .string(s.timeLordAddress),
                            "zone": .string(s.zone),
                            "time_zone_mode": .string(s.timeZoneMode.rawValue),
                            "requests_served": .int(Int(s.timeLordRequests)),
                        ]),
                        "sntp": .object([
                            "is_running": .bool(s.sntpRunning),
                            "host": .string(s.sntpHost),
                            "port": .int(Int(s.sntpBoundPort ?? 0)),
                            "requests_served": .int(Int(s.sntpRequests)),
                        ]),
                    ])
                case "gui:netboot":
                    let s = appState.netBootService
                    return .object([
                        "service_id": .string(serviceID),
                        "gui_service_id": .string(guiID),
                        "kind": .string("netboot"),
                        "managed_by": .string("gui"),
                        "is_running": .bool(s.isRunning),
                        "ppc_enabled": .bool(s.enablePowerPCNetBoot),
                        "images_count": .int(s.discoveredImages.count),
                        "images": .array(s.discoveredImages.map(Self.encodeNetBootImage)),
                        "tftp_port": s.boundTFTPPort.map { .int(Int($0)) } ?? .null,
                        "bsdp_port": s.boundBSDPPort.map { .int(Int($0)) } ?? .null,
                        "afp_port": s.boundAFPPort.map { .int(Int($0)) } ?? .null,
                        "tftp_transfers": .int(Int(s.tftpTransfersCompleted)),
                        "bsdp_list_count": .int(Int(s.bsdpListCount)),
                        "bsdp_select_count": .int(Int(s.bsdpSelectCount)),
                        "netboot1_enabled": .bool(s.enableNetBoot1),
                        "apple2": .object([
                            "enabled": .bool(s.enableApple2),
                            "is_running": .bool(s.apple2Running),
                            "bound_address": s.apple2BoundAddress.isEmpty ? .null : .string(s.apple2BoundAddress),
                            "registered_nbp_types": .array(s.apple2RegisteredNBPTypes.map { .string($0) }),
                            "boot_files": .array(s.apple2BootFiles.map(Self.encodeA2BootFile)),
                            "blocks_served": .int(Int(s.apple2BlocksServed)),
                            "bytes_served": .int(Int(s.apple2BytesServed)),
                            "completed_boots": .int(Int(s.apple2CompletedBoots)),
                            "afp_running": .bool(s.apple2AFPRunning),
                            "afp_connected_clients": .int(s.apple2AFPConnectedClients),
                        ]),
                    ])
                case "gui:retro_proxy":
                    let s = appState.retroProxyService
                    return .object([
                        "service_id": .string(serviceID),
                        "gui_service_id": .string(guiID),
                        "kind": .string("retro_proxy"),
                        "managed_by": .string("gui"),
                        "is_running": .bool(s.isAnyRunning),
                        "http_running": .bool(s.isHTTPRunning),
                        "http_port": .int(Int(s.httpBoundPort)),
                        "bind_host": .string(s.httpBindHost),
                        "mode": .string(s.currentTransformMode.rawValue),
                        "upgrade_http_to_https": .bool(s.upgradeHTTPToHTTPS),
                        "transcode_modern_images": .bool(s.transcodeModernImages),
                        "max_image_width": .int(s.maxImageWidth),
                        "wayback_date": .string(s.waybackDate),
                        "total_requests": .int(Int(s.httpTotalRequests)),
                        "active_connections": .int(s.httpActiveConnections),
                        "tls_running": .bool(s.isTLSRunning),
                        "tls_active_listeners": .int(s.tlsActiveListeners),
                        "log_count": .int(s.logEntries.count),
                    ])
                case "gui:arap":
                    let s = appState.arapService
                    let clients: [Value] = s.snapshot.clients.map { c -> Value in
                        let usernameVal: Value = c.username.isEmpty ? .null : .string(c.username)
                        let addrVal: Value = c.assignedAddress.map { Value.string("\($0.network).\($0.node)") } ?? .null
                        let ipv4Val: Value = c.assignedIPv4.map { Value.string($0.description) } ?? .null
                        let authVal: Value = c.authMethod.map { Value.string($0) } ?? .null
                        return .object([
                            "id": .string(c.id),
                            "protocol": .string(c.dialInProtocol.rawValue),
                            "phase": .string(c.phase.rawValue),
                            "username": usernameVal,
                            "auth_method": authVal,
                            "assigned_address": addrVal,
                            "assigned_ipv4": ipv4Val,
                            "address_display": .string(c.addressDisplay),
                            "rx_packets": .int(Int(c.rxPackets)),
                            "tx_packets": .int(Int(c.txPackets)),
                            "rx_bytes": .int(Int(c.rxBytes)),
                            "tx_bytes": .int(Int(c.txBytes)),
                        ])
                    }
                    let tcpPortVal: Value = s.snapshot.tcpBoundPort.map { Value.int(Int($0)) } ?? .null
                    return .object([
                        "service_id": .string(serviceID),
                        "gui_service_id": .string(guiID),
                        "kind": .string("arap"),
                        "managed_by": .string("gui"),
                        "is_running": .bool(s.isRunning),
                        "protocol_mode": .string(s.snapshot.protocolMode.rawValue),
                        "server_name": .string(s.serverName),
                        "zone": .string(s.snapshot.zone),
                        "network": .int(Int(s.snapshot.network)),
                        "ppp_subnet": s.snapshot.pppSubnet.map { .string($0.description) } ?? .null,
                        "ppp_gateway_ip": s.snapshot.pppGatewayIP.map { .string($0.description) } ?? .null,
                        "ppp_primary_dns": s.snapshot.pppPrimaryDNS.map { .string($0.description) } ?? .null,
                        "ppp_secondary_dns": s.snapshot.pppSecondaryDNS.map { .string($0.description) } ?? .null,
                        "tcp_port": tcpPortVal,
                        "serial_active": .bool(s.snapshot.serialActive),
                        "active_clients": .int(s.snapshot.clients.count),
                        "clients": .array(clients),
                        "total_sessions_served": .int(Int(s.snapshot.totalSessionsServed)),
                    ])
                case "gui:packet_monitor":
                    let pm = appState.packetMonitor
                    return .object([
                        "service_id": .string(serviceID),
                        "gui_service_id": .string(guiID),
                        "kind": .string("packet_monitor"),
                        "managed_by": .string("gui"),
                        "is_running": .bool(pm.isCapturing),
                        "interface": .string(pm.activeInterface),
                        "buffered_count": .int(pm.packets.count),
                        "total_captured": .int(Int(pm.totalCapturedCount)),
                    ])
                case "gui:backup":
                    let bk = appState.backupService
                    return .object([
                        "service_id": .string(serviceID),
                        "gui_service_id": .string(guiID),
                        "kind": .string("backup"),
                        "managed_by": .string("gui"),
                        "is_running": .bool(bk.isSchedulerRunning),
                        "overdue_count": .int(bk.overdueCount),
                        "running_count": .int(bk.runningCount),
                        "jobs": MCPValueCodec.encodeValue(bk.jobStatuses),
                    ])
                default: return nil
                }
            }) {
                return val
            }
        }
        return try await standalone.serviceStatus(serviceID: serviceID)
    }

    // MARK: - Service Actions

    func serviceAction(serviceID: String, action: String, params: [String: Value]?) async throws -> Value {
        if let guiID = resolveGUIServiceID(serviceID), let appState {
            let lowerAction = action.lowercased()
            let p = params ?? [:]
            switch (guiID, lowerAction) {
            case ("gui:packet_monitor", "clear"):
                await MainActor.run { appState.packetMonitor.clear() }
                return .object(["service_id": .string(serviceID), "action": .string("clear"), "ok": .bool(true)])

            case ("gui:packet_monitor", "select_packet"):
                guard let pid = p["packet_id"]?.intValue else {
                    throw AfterTalkMCPError.invalidArgument("'packet_id' is required.")
                }
                await MainActor.run { appState.packetMonitor.selectedPacketID = UInt64(max(0, pid)) }
                return .object(["service_id": .string(serviceID), "selected_packet_id": .int(pid)])

            case ("gui:packet_monitor", "set_filters"):
                let protos = p["protocols"]?.arrayValue?.compactMap(\.stringValue)
                let activeLabels = await MainActor.run { () -> [String] in
                    Self.applyPacketMonitorFilters(protos, to: appState.packetMonitor)
                    return appState.packetMonitor.enabledProtocols.map(\.displayLabel).sorted()
                }
                await eventBus.notifyResourceUpdated("aftertalk://packets")
                return .object([
                    "service_id": .string(serviceID),
                    "action": .string("set_filters"),
                    "active_filters": .array(activeLabels.map { .string($0) }),
                    "ok": .bool(true),
                ])

            case ("gui:file_sharing", "list_volumes"):
                let vols = await appState.fileSharingService.activeVolumeSnapshots().map { v -> Value in
                    let kindRaw: String
                    if v.isRemoteAFP {
                        kindRaw = AFPSharedVolumeKind.remoteAFP.rawValue
                    } else if v.isDiskImage {
                        kindRaw = AFPSharedVolumeKind.diskImage.rawValue
                    } else {
                        kindRaw = AFPSharedVolumeKind.folder.rawValue
                    }
                    var dict: [String: Value] = [
                        "volume_id": .int(Int(v.volumeID)),
                        "name": .string(v.name),
                        "kind": .string(kindRaw),
                        "is_disk_image": .bool(v.isDiskImage),
                        "is_remote_afp": .bool(v.isRemoteAFP),
                        "is_read_only": .bool(v.isReadOnly),
                        "time_machine": .bool(v.isTimeMachineTarget),
                        "quota_mb": v.quotaMegabytes.map { .int(Int(clamping: $0)) } ?? .null,
                        "p2p_audience": .string(v.access.p2pAudience.rawValue),
                    ]
                    if v.isRemoteAFP, let cfg = v.remoteAFPConfig {
                        dict["remote_afp"] = .object([
                            "host": .string(cfg.host),
                            "port": .int(Int(cfg.port)),
                            "volume": .string(cfg.remoteVolume),
                            "is_guest": .bool(cfg.isGuest),
                            "username": cfg.isGuest ? .null : .string(cfg.username),
                            "url": .string(cfg.formattedURL(includeCredentials: false)),
                        ])
                    }
                    return .object(dict)
                }
                return .object(["service_id": .string(serviceID), "count": .int(vols.count), "volumes": .array(vols)])

            case ("gui:file_sharing", "add_volume"):
                let explicitKind = p["kind"]?.stringValue?.lowercased()
                let audience = p["p2p_audience"]?.stringValue.flatMap(AFPP2PAudience.init(rawValue:)) ?? .localLANOnly
                if explicitKind == "remote_afp" || explicitKind == "proxy" || p["host"] != nil || p["url"] != nil {
                    let parsedProxy = try MCPServiceConfigParser.parseProxyVolumeValue(.object(p))
                    guard let proxyCfg = parsedProxy.remoteAFPConfig else {
                        throw AfterTalkMCPError.invalidArgument("Invalid remote_afp proxy volume parameters.")
                    }
                    let added = await appState.fileSharingService.addProxyVolumeLive(
                        config: proxyCfg,
                        password: proxyCfg.password,
                        p2pAudience: audience,
                        guestReadOnly: parsedProxy.guestReadOnly
                    )
                    return .object([
                        "service_id": .string(serviceID),
                        "volume_id": added.volumeID.map { .int(Int($0)) } ?? .null,
                        "name": .string(added.volume.name),
                        "kind": .string(AFPSharedVolumeKind.remoteAFP.rawValue),
                        "is_remote_afp": .bool(true),
                        "is_read_only": .bool(added.volume.isReadOnly),
                        "p2p_audience": .string(added.volume.p2pAudience.rawValue),
                        "remote_afp": .object([
                            "host": .string(proxyCfg.host),
                            "port": .int(Int(proxyCfg.port)),
                            "volume": .string(proxyCfg.remoteVolume),
                            "is_guest": .bool(proxyCfg.isGuest),
                            "username": proxyCfg.isGuest ? .null : .string(proxyCfg.username),
                            "url": .string(proxyCfg.formattedURL(includeCredentials: false)),
                        ]),
                        "ok": .bool(true),
                    ])
                }
                let explicitImagePath = p["image_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let rawPath = (explicitImagePath ?? p["local_path"]?.stringValue ?? p["path"]?.stringValue)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawPath.isEmpty else {
                    throw AfterTalkMCPError.invalidArgument("'local_path', 'image_path', or remote AFP 'host'+'volume'/'url' is required for add_volume.")
                }
                let localPath = MCPPathNormalizer.expandLocalPath(rawPath)
                let isDiskImage = (explicitImagePath != nil && !explicitImagePath!.isEmpty)
                    || explicitKind == "disk_image"
                    || explicitKind == "image"
                    || p["image"]?.boolValue == true
                    || p["is_disk_image"]?.boolValue == true
                    || AFPVolumeFactory.isDiskImageFile(at: localPath)
                let name = p["name"]?.stringValue ?? ""
                let readOnly = isDiskImage ? true : (p["read_only"]?.boolValue ?? false)
                let timeMachine = isDiskImage ? false : ((p["time_machine"]?.boolValue ?? false) && !readOnly)
                let quotaMB: UInt64? = isDiskImage ? nil : p["quota_mb"]?.intValue.flatMap { $0 > 0 ? UInt64($0) : nil }
                guard let added = await appState.fileSharingService.addVolumeLive(
                    name: name,
                    path: localPath,
                    kind: isDiskImage ? .diskImage : .folder,
                    isReadOnly: readOnly,
                    p2pAudience: audience,
                    isTimeMachineTarget: timeMachine,
                    quotaMegabytes: quotaMB,
                    guestReadOnly: p["guest_write"]?.boolValue != true
                ) else {
                    throw AfterTalkMCPError.invalidArgument("Could not add volume (missing/invalid path or duplicate): \(localPath)")
                }
                return .object([
                    "service_id": .string(serviceID),
                    "volume_id": added.volumeID.map { .int(Int($0)) } ?? .null,
                    "name": .string(added.volume.name),
                    "kind": .string(added.volume.kind.rawValue),
                    "is_disk_image": .bool(added.volume.isDiskImage),
                    "is_read_only": .bool(added.volume.isReadOnly),
                    "time_machine": .bool(added.volume.isTimeMachineTarget),
                    "quota_mb": added.volume.quotaMegabytes.map { .int(Int(clamping: $0)) } ?? .null,
                    "p2p_audience": .string(added.volume.p2pAudience.rawValue),
                    "ok": .bool(true),
                ])

            case ("gui:file_sharing", "remove_volume"):
                let vid = p["volume_id"]?.intValue.flatMap { ($0 > 0 && $0 <= Int(UInt16.max)) ? UInt16($0) : nil }
                let name = p["name"]?.stringValue
                guard vid != nil || (name?.isEmpty == false) else {
                    throw AfterTalkMCPError.invalidArgument("'volume_id' or 'name' is required for remove_volume.")
                }
                let removed = await appState.fileSharingService.removeVolumeLive(volumeID: vid, name: name)
                return .object(["service_id": .string(serviceID), "removed": .bool(removed), "ok": .bool(removed)])

            case ("gui:file_sharing", "update_volume"):
                let vid = p["volume_id"]?.intValue.flatMap { ($0 > 0 && $0 <= Int(UInt16.max)) ? UInt16($0) : nil }
                let name = p["name"]?.stringValue
                guard vid != nil || (name?.isEmpty == false) else {
                    throw AfterTalkMCPError.invalidArgument("'volume_id' or 'name' is required for update_volume.")
                }
                let newName = p["new_name"]?.stringValue
                let readOnly = p["read_only"]?.boolValue
                let timeMachine = p["time_machine"]?.boolValue
                let quotaMB: UInt64??
                if p.keys.contains("quota_mb") {
                    if let q = p["quota_mb"]?.intValue, q > 0 {
                        quotaMB = .some(UInt64(q))
                    } else {
                        quotaMB = .some(nil)
                    }
                } else {
                    quotaMB = nil
                }
                let audience = p["p2p_audience"]?.stringValue.flatMap(AFPP2PAudience.init(rawValue:))
                let updated = await appState.fileSharingService.updateVolumeLive(
                    volumeID: vid,
                    name: name,
                    newName: newName,
                    isReadOnly: readOnly,
                    p2pAudience: audience,
                    isTimeMachineTarget: timeMachine,
                    quotaMegabytes: quotaMB,
                    guestReadOnly: p["guest_write"]?.boolValue.map { !$0 }
                )
                return .object(["service_id": .string(serviceID), "updated": .bool(updated), "ok": .bool(updated)])

            case ("gui:file_sharing", "broadcast_message"):
                guard let msg = p["message"]?.stringValue, !msg.isEmpty else {
                    throw AfterTalkMCPError.invalidArgument("'message' is required.")
                }
                let delivered = await appState.fileSharingService.broadcastMessage(msg)
                return .object(["service_id": .string(serviceID), "broadcast": .string(msg), "delivered": .int(delivered), "ok": .bool(true)])

            case ("gui:file_sharing", "disconnect_peer"):
                guard let pid = p["peer_id"]?.stringValue, !pid.isEmpty else {
                    throw AfterTalkMCPError.invalidArgument("'peer_id' is required.")
                }
                await appState.fileSharingService.disconnectPeer(peerID: pid)
                return .object(["service_id": .string(serviceID), "disconnected_peer": .string(pid), "ok": .bool(true)])

            case ("gui:file_sharing", "disconnect_session"):
                guard let sessionIDInt = p["session_id"]?.intValue else {
                    throw AfterTalkMCPError.invalidArgument("'session_id' (integer) is required for disconnect_session.")
                }
                let grace = p["grace_seconds"]?.intValue
                let msg = p["message"]?.stringValue
                let disconnected = await appState.fileSharingService.disconnectSession(
                    id: UInt32(max(0, sessionIDInt)),
                    graceSeconds: grace,
                    message: msg
                )
                return .object([
                    "service_id": .string(serviceID),
                    "disconnected_session_id": .int(sessionIDInt),
                    "disconnected": .bool(disconnected),
                    "ok": .bool(disconnected),
                ])

            case ("gui:file_sharing", "cancel_shutdown"):
                let msg = p["message"]?.stringValue
                let notified = await appState.fileSharingService.cancelShutdown(message: msg)
                return .object([
                    "service_id": .string(serviceID),
                    "action": .string("cancel_shutdown"),
                    "notified": .int(notified),
                    "ok": .bool(true),
                ])

            case ("gui:file_sharing", "set_login_message"):
                let msg = p["message"]?.stringValue ?? ""
                await appState.fileSharingService.setLoginMessage(msg)
                return .object([
                    "service_id": .string(serviceID),
                    "login_message": .string(msg),
                    "ok": .bool(true),
                ])

            case ("gui:print_sharing", "list_jobs"):
                let jobs = await MainActor.run {
                    appState.printSharingService.receivedJobs.map { j in
                        Value.object([
                            "title": .string(j.title),
                            "source": .string(j.fromAddress),
                            "bytes": .int(j.byteCount),
                            "transport": .string(j.transport.rawValue),
                            "format": .string(j.format),
                            "detail": .string(j.detail),
                        ])
                    }
                }
                return .object(["service_id": .string(serviceID), "jobs": .array(jobs)])

            case ("gui:airprint_bridge", "list_printers"):
                let printers = await MainActor.run {
                    appState.printSharingService.airPrintPrinters.map { p in
                        Value.object([
                            "id": .string(p.id),
                            "display_name": .string(p.displayName),
                            "appletalk_target": .string(p.appleTalkTarget),
                            "printer_type": .string(p.printerType.rawValue),
                            "color_supported": .bool(p.colorSupported),
                            "enabled": .bool(p.enabled),
                        ])
                    }
                }
                return .object(["service_id": .string(serviceID), "count": .int(printers.count), "printers": .array(printers)])

            case ("gui:airprint_bridge", "list_jobs"):
                let jobs = await MainActor.run {
                    appState.printSharingService.receivedJobs
                        .filter { $0.transport == .airPrint }
                        .map { j in
                            Value.object([
                                "title": .string(j.title),
                                "source": .string(j.userHost ?? j.fromAddress),
                                "bytes": .int(j.byteCount),
                                "format": .string(j.format),
                                "detail": .string(j.detail),
                            ])
                        }
                }
                return .object(["service_id": .string(serviceID), "jobs": .array(jobs)])

            case ("gui:retro_proxy", "clear_log"):
                await MainActor.run { appState.retroProxyService.clearLog() }
                return .object(["service_id": .string(serviceID), "action": .string("clear_log"), "ok": .bool(true)])

            case ("gui:retro_proxy", "get_logs"):
                let limit = min(200, max(1, p["limit"]?.intValue ?? 50))
                let entries = await MainActor.run {
                    appState.retroProxyService.logBufferSnapshot(limit: limit).map(Self.encodeRetroLogEntry)
                }
                return .object([
                    "service_id": .string(serviceID),
                    "count": .int(entries.count),
                    "logs": .array(entries),
                ])

            case ("gui:retro_proxy", "update_config"):
                let parsed = try MCPServiceConfigParser.parseRetroProxy(p)
                let hasMode = p["mode"] != nil || p["transform_mode"] != nil || p["transform"] != nil
                try await appState.retroProxyService.updateLiveHTTPConfiguration(
                    mode: hasMode ? parsed.httpConfig.transformMode : nil,
                    upgradeHTTPToHTTPS: p["upgrade_http_to_https"]?.boolValue,
                    transcodeModernImages: p["transcode_modern_images"]?.boolValue,
                    maxImageWidth: p["max_image_width"]?.intValue,
                    waybackDate: p["wayback_date"] != nil ? parsed.httpConfig.waybackDate : nil,
                    allowInsecureUpstreamTLS: p["allow_insecure_upstream_tls"]?.boolValue,
                    maxBodyBytes: p["max_body_bytes"]?.intValue,
                    connectTimeoutSeconds: p["connect_timeout_seconds"]?.intValue,
                    waybackBaseURL: p["wayback_base_url"] != nil ? parsed.httpConfig.waybackBaseURL : nil
                )
                return try await serviceStatus(serviceID: serviceID)

            case ("gui:retro_proxy", "list_presets"):
                return .object([
                    "presets": .array(TLSBridgePreset.allCases.map { preset in
                        let rule = preset.makeRule()
                        return .object([
                            "id": .string(preset.rawValue),
                            "display_name": .string(preset.displayName),
                            "local_port": .int(Int(rule.localPort)),
                            "remote_host": .string(rule.remoteHost),
                            "remote_port": .int(Int(rule.remotePort)),
                            "starttls": .string(rule.startTLS.rawValue),
                        ])
                    }),
                ])

            case ("gui:netboot", "list_images"):
                let (images, imagesURL, clientsURL, a2BootURL) = await MainActor.run { () -> ([NetBootImageSet], URL, URL, URL) in
                    let nb = appState.netBootService
                    let dir = p["images_dir"]?.stringValue.map {
                        URL(fileURLWithPath: MCPPathNormalizer.expandLocalPath($0), isDirectory: true)
                    } ?? nb.resolvedImagesDirectoryURL
                    let cDir = p["clients_dir"]?.stringValue.map {
                        URL(fileURLWithPath: MCPPathNormalizer.expandLocalPath($0), isDirectory: true)
                    } ?? nb.resolvedClientsDirectoryURL
                    let bDir = p["boot_dir"]?.stringValue.map {
                        URL(fileURLWithPath: MCPPathNormalizer.expandLocalPath($0), isDirectory: true)
                    } ?? nb.resolvedApple2BootDirectoryURL
                    return (nb.discoveredImages, dir, cDir, bDir)
                }
                let resolvedImages: [NetBootImageSet]
                if p["images_dir"] != nil || images.isEmpty {
                    let mgr = NetBootImageManager(imagesDirectory: imagesURL)
                    resolvedImages = await mgr.discoverImages()
                } else {
                    resolvedImages = images
                }
                let shadows = NetBootClientShadowInfo.scan(clientsDirectory: clientsURL)
                let a2Files = A2BootBlockStore.load(fromDirectory: a2BootURL).metadata
                return .object([
                    "service_id": .string(serviceID),
                    "images_dir": .string(imagesURL.path),
                    "images_count": .int(resolvedImages.count),
                    "images": .array(resolvedImages.map(Self.encodeNetBootImage)),
                    "client_shadows": MCPValueCodec.encodeValue(shadows),
                    "apple2_boot_files": .array(a2Files.map(Self.encodeA2BootFile)),
                ])

            case ("gui:netboot", "reload_images"):
                let images = await appState.netBootService.reloadImages()
                let a2Files = await MainActor.run { appState.netBootService.apple2BootFiles }
                return .object([
                    "service_id": .string(serviceID),
                    "images_count": .int(images.count),
                    "images": .array(images.map(Self.encodeNetBootImage)),
                    "apple2_boot_files": .array(a2Files.map(Self.encodeA2BootFile)),
                ])

            case ("gui:arap", "disconnect_client"):
                guard let clientID = p["client_id"]?.stringValue, !clientID.isEmpty else {
                    throw AfterTalkMCPError.invalidArgument("'client_id' is required for ARAP disconnect_client.")
                }
                let msg = p["message"]?.stringValue ?? "Disconnected by administrator."
                let disconnected = await appState.arapService.disconnectClient(id: clientID, message: msg)
                return .object([
                    "service_id": .string(serviceID),
                    "client_id": .string(clientID),
                    "disconnected": .bool(disconnected),
                ])

            case ("gui:arap", "list_serial_ports"):
                let ports = SerialPortDiscovery.availableDevices().map { dev -> Value in
                    .object([
                        "path": .string(dev.path),
                        "name": .string(dev.name),
                        "kind": .string(dev.kind.rawValue),
                    ])
                }
                return .object(["count": .int(ports.count), "serial_ports": .array(ports)])

            case ("gui:router", "broadcast_rtmp"):
                await appState.routerService.broadcastRTMPNow()
                return .object([
                    "service_id": .string(serviceID),
                    "action": .string("broadcast_rtmp"),
                    "ok": .bool(true),
                ])

            case ("gui:backup", "list_jobs"):
                let manager = await MainActor.run { appState.backupService.manager }
                let snap = await manager.snapshot()
                return .object([
                    "service_id": .string(serviceID),
                    "gui_service_id": .string(guiID),
                    "is_scheduler_running": .bool(snap.isSchedulerRunning),
                    "overdue_count": .int(snap.overdueCount),
                    "running_count": .int(snap.runningCount),
                    "jobs": MCPValueCodec.encodeValue(snap.jobs),
                ])

            case ("gui:backup", "add_job"):
                let parsed = try MCPServiceConfigParser.parseBackupJob(p)
                let saved = try await appState.backupService.upsertJob(parsed.job, credentials: parsed.credentials)
                return .object([
                    "service_id": .string(serviceID),
                    "gui_service_id": .string(guiID),
                    "job": MCPValueCodec.encodeValue(saved),
                    "ok": .bool(true),
                ])

            case ("gui:backup", "remove_job"):
                guard let jobID = p["job_id"]?.stringValue ?? p["id"]?.stringValue, !jobID.isEmpty else {
                    throw AfterTalkMCPError.invalidArgument("'job_id' is required for remove_job.")
                }
                await appState.backupService.removeJob(id: jobID)
                return .object(["service_id": .string(serviceID), "job_id": .string(jobID), "removed": .bool(true), "ok": .bool(true)])

            case ("gui:backup", "run_now"):
                guard let jobID = p["job_id"]?.stringValue ?? p["id"]?.stringValue, !jobID.isEmpty else {
                    throw AfterTalkMCPError.invalidArgument("'job_id' is required for run_now.")
                }
                let dryRun = p["dry_run"]?.boolValue ?? false
                let manager = await MainActor.run { appState.backupService.manager }
                let manifest = try await manager.runBackupNow(jobID: jobID, dryRun: dryRun)
                return .object([
                    "service_id": .string(serviceID),
                    "job_id": .string(jobID),
                    "snapshot": MCPValueCodec.encodeValue(manifest.withoutEntries()),
                    "ok": .bool(manifest.status != .failed),
                ])

            case ("gui:backup", "cancel"):
                guard let jobID = p["job_id"]?.stringValue ?? p["id"]?.stringValue, !jobID.isEmpty else {
                    throw AfterTalkMCPError.invalidArgument("'job_id' is required for cancel.")
                }
                let manager = await MainActor.run { appState.backupService.manager }
                await manager.cancelBackup(jobID: jobID)
                return .object(["service_id": .string(serviceID), "job_id": .string(jobID), "cancelled": .bool(true), "ok": .bool(true)])

            case ("gui:backup", "list_snapshots"):
                let manager = await MainActor.run { appState.backupService.manager }
                if let jobID = p["job_id"]?.stringValue ?? p["id"]?.stringValue, !jobID.isEmpty {
                    let snaps = try await manager.listSnapshots(forJobID: jobID).map { $0.withoutEntries() }
                    return .object([
                        "service_id": .string(serviceID),
                        "job_id": .string(jobID),
                        "count": .int(snaps.count),
                        "snapshots": MCPValueCodec.encodeValue(snaps),
                    ])
                }
                throw AfterTalkMCPError.invalidArgument("'job_id' is required for list_snapshots.")

            case ("gui:backup", "refresh"):
                let manager = await MainActor.run { appState.backupService.manager }
                await manager.refreshSnapshots()
                return try await serviceStatus(serviceID: serviceID)

            default:
                throw AfterTalkMCPError.invalidArgument("Unsupported action '\(action)' for GUI service '\(guiID)'.")
            }
        }
        return try await standalone.serviceAction(serviceID: serviceID, action: action, params: params)
    }

    // MARK: - Encoding & Filter Helpers

    @MainActor
    static func applyPacketMonitorFilters(_ protocols: [String]?, to pm: AppleTalkPacketMonitorService) {
        guard let protocols, !protocols.isEmpty else {
            pm.filterAARP = true
            pm.filterRTMP = true
            pm.filterZIP = true
            pm.filterNBP = true
            pm.filterASP = true
            pm.filterPAP = true
            pm.filterAEP = true
            return
        }
        let parsed = AppleTalkPacketProtocol.parseFilterList(protocols.joined(separator: ",")).protocols
        guard !parsed.isEmpty else {
            pm.filterAARP = true
            pm.filterRTMP = true
            pm.filterZIP = true
            pm.filterNBP = true
            pm.filterASP = true
            pm.filterPAP = true
            pm.filterAEP = true
            return
        }
        pm.filterAARP = parsed.contains(.aarp)
        pm.filterRTMP = parsed.contains(.rtmp)
        pm.filterZIP = parsed.contains(.zip)
        pm.filterNBP = parsed.contains(.nbp)
        pm.filterASP = parsed.contains(.asp) || parsed.contains(.atp)
        pm.filterPAP = parsed.contains(.pap)
        pm.filterAEP = parsed.contains(.aep)
    }

    private static func encodeA2BootFile(_ f: A2BootFileInfo) -> Value {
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

    private static func encodeNetBootImage(_ img: NetBootImageSet) -> Value {
        .object([
            "id": .int(Int(img.id.rawValue)),
            "name": .string(img.name),
            "folder_name": .string(img.folderName),
            "architecture": .string(img.architecture),
            "is_default": .bool(img.isDefault),
            "is_enabled": .bool(img.isEnabled),
            "booter_path": .string(img.booterRelativePath),
            "system_image_path": .string(img.systemImageRelativePath),
            "system_image_bytes": .int(Int(img.systemImageSizeBytes)),
        ])
    }

    private static func encodeRetroLogEntry(_ entry: RetroProxyLogEntry) -> Value {
        .object([
            "id": .int(Int(entry.id)),
            "timestamp": .string(ISO8601DateFormatter().string(from: entry.timestamp)),
            "kind": .string(entry.kind.rawValue),
            "client": .string(entry.clientAddress),
            "summary": .string(entry.summary),
            "status": .string(entry.status),
            "bytes": .int(Int(entry.bytesTransferred)),
            "is_error": .bool(entry.isError),
        ])
    }
}
