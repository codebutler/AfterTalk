// DaemonServiceSnapshots.swift
// AfterTalkDaemon
//
// Structured `DaemonValue` snapshot encoders shared across all managed services
// (Router, MacIP, Time Server, NetBoot, Retro Proxy, ARAP, Print, AirPrint, AFP).

#if !os(WASI)

import Foundation
import AppleTalkCore
public import AppleTalkRouter
public import MacIPGateway
public import TimeServer
public import NetBootServer
public import RetroProxy
public import ARAPServer

/// Structured snapshot encoders producing canonical ``DaemonValue`` objects for
/// `aft daemon status`, `AfterTalkMCP`, and Phase 1+ CBOR control-plane responses.
public enum DaemonServiceSnapshots {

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
            ]),
        ])
    }

    public static func encodeMacIPSnapshot(_ snap: MacIPGatewaySnapshot, serviceID: String) -> DaemonValue {
        let leaseValues: [DaemonValue] = snap.leases.map { l in
            .object([
                "ip": .string(l.ipAddress.description),
                "appletalk": .string(l.appleTalkAddressString),
                "kind": .string(l.kind.rawValue),
            ])
        }
        var dict: [String: DaemonValue] = [:]
        dict["service_id"] = .string(serviceID)
        dict["kind"] = .string("macip")
        dict["is_running"] = .bool(snap.isRunning)
        dict["gateway_name"] = .string(snap.gatewayName)
        dict["interface"] = .string(snap.interface)
        dict["bound_address"] = snap.boundAddress.map { .string("\($0.network).\($0.node).\($0.socket)") } ?? .null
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

    public static func encodeTimeServerSnapshot(
        timeLord: TimeLordServer?,
        sntp: SNTPServer?,
        serviceID: String
    ) async -> DaemonValue {
        var obj: [String: DaemonValue] = ["service_id": .string(serviceID), "kind": .string("time_server")]
        if let tl = timeLord {
            let s = await tl.snapshot()
            var tlDict: [String: DaemonValue] = [:]
            tlDict["is_running"] = .bool(s.isRunning)
            tlDict["server_name"] = .string(s.serverName)
            tlDict["interface"] = .string(s.interface)
            tlDict["bound_address"] = s.boundAddress.map { .string("\($0.network).\($0.node).\($0.socket)") } ?? .null
            tlDict["time_zone_mode"] = .string(s.timeZoneMode.rawValue)
            tlDict["requests_served"] = .int(Int(s.requestsServed))
            tlDict["invalid_requests"] = .int(Int(s.invalidRequests))
            obj["timelord"] = .object(tlDict)
        }
        if let sntp {
            let s = await sntp.snapshot()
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
                "interface": .string(a2.interface),
                "bound_address": a2.boundAddress.map { .string($0) } ?? .null,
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

    public static func encodeRetroProxySnapshot(
        http: RetroHTTPProxyServer?,
        tls: RetroTLSBridgeServer?,
        logBuffer: RetroProxyLogBuffer,
        serviceID: String
    ) async -> DaemonValue {
        var obj: [String: DaemonValue] = [
            "service_id": .string(serviceID),
            "kind": .string("retro_proxy"),
            "is_running": .bool(http != nil || tls != nil),
        ]
        if let http {
            let st = await http.stats()
            let httpCfg = await http.configuration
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
        if let tls {
            let tst = await tls.stats()
            obj["tls_running"] = .bool(true)
            obj["tls_active_listeners"] = .int(tst.activeListeners)
            obj["tls_active_sessions"] = .int(tst.activeSessions)
            obj["tls_total_sessions"] = .int(Int(tst.totalSessions))
            obj["tls_total_bytes"] = .int(Int(tst.totalBytesTransferred))
        } else {
            obj["tls_running"] = .bool(false)
        }
        let recent = logBuffer.snapshot().suffix(20).map(encodeRetroLogEntry)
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
        dict["tcp_bound_address"] = s.tcpBoundAddress.map { .string($0) } ?? .null
        dict["tcp_bound_port"] = s.tcpBoundPort.map { .int(Int($0)) } ?? .null
        dict["active_clients"] = .int(s.clients.count)
        dict["clients"] = .array(clientValues)
        dict["total_sessions_served"] = .int(Int(s.totalSessionsServed))
        return .object(dict)
    }
}

#endif
