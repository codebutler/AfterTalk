// WASIMCPBridge+AppleTalk.swift
// AfterTalkGUI
//
// `talk_*` tools: interfaces, discovery, probes and packet decoding.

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
    // MARK: - AppleTalk Tools (`talk_*`)

    func handleTalkListInterfaces() async -> WASIMCPCallResult {
        let mac = WASIVirtualEnvironment.virtualMAC.map { String(format: "%02x", $0) }.joined(separator: ":")
        let nodeAddr = WASIVirtualEnvironment.node.address.map { "\($0.network).\($0.node)" }
        let payload: WASIJSONValue = .object([
            "runtime": "wasm32-unknown-wasip1",
            "interfaces": .array([
                .object([
                    "name": "wasm0",
                    "description": "Browser Virtual EtherTalk Phase 2 Switch (IEEE 802.3 SNAP)",
                    "mac": .string(mac),
                    "node_address": nodeAddr.map(WASIJSONValue.string) ?? .null,
                    "eth_tx_frames": .number(WASIVirtualEnvironment.ethTxCount),
                    "eth_rx_frames": .number(WASIVirtualEnvironment.ethRxCount),
                    "is_default": true,
                ]),
            ]),
        ])
        return .successJSON(payload)
    }

    func handleTalkDiscover(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let nbpObject = args["nbp_object"]?.stringValue ?? "="
        let nbpType = args["nbp_type"]?.stringValue ?? "="
        let zone = args["zone"]?.stringValue ?? "*"
        let groupByMachine = args["group_by_machine"]?.boolValue ?? true
        let timeoutSec = min(10.0, max(0.3, args["timeout_seconds"]?.doubleValue ?? 1.5))

        let node = WASIVirtualEnvironment.node
        _ = try await node.start()

        // When a local router advertises multiple zones (e.g., bridged P2P peers on `wasm0`)
        // and the caller requested wildcard zone `"*"`, query every discovered zone so remote
        // P2P servers are returned immediately via NBP `BrRq -> FwdReq -> LkUp`.
        var queryZones: [String] = [zone]
        if zone == "*", node.router != nil {
            if let zoneRes = try? await node.discoverRouterAndZones(
                probeTimeout: .milliseconds(200),
                queryTimeout: .milliseconds(450)
            ), !zoneRes.zones.isEmpty {
                queryZones = zoneRes.zones
            } else if let known = boundAppState?.discovery.nbp.availableZones, !known.isEmpty {
                queryZones = known
            }
        }

        let perZoneMs = max(350, Int((timeoutSec * 1000.0 / Double(max(1, queryZones.count))).rounded()))
        var liveTuples: [(tuple: NBPTuple, resolvedZone: String)] = []
        for qz in queryZones {
            let found = (try? await node.lookup(
                object: nbpObject,
                type: nbpType,
                zone: qz,
                timeout: .milliseconds(perZoneMs),
                interval: .milliseconds(min(350, max(150, perZoneMs / 2))),
                limit: 128
            )) ?? []
            for t in found {
                let rz = (t.zone == "*" && qz != "*") ? qz : t.zone
                liveTuples.append((t, rz))
            }
        }

        // Merge with recently cached NBPBrowseService entries matching the requested filter
        // so servers already discovered on the virtual LAN never flake out between ticks.
        struct EntryRecord {
            let object: String
            let type: String
            let zone: String
            let network: UInt16
            let node: UInt8
            let socket: UInt8
        }

        var merged: [String: EntryRecord] = [:]
        for item in liveTuples {
            let t = item.tuple
            let rz = item.resolvedZone
            let key = "\(t.object.lowercased()):\(t.type.lowercased())@\(rz.lowercased())#\(t.network).\(t.node).\(t.socket)"
            merged[key] = EntryRecord(
                object: t.object,
                type: t.type,
                zone: rz,
                network: t.network,
                node: t.node,
                socket: t.socket
            )
        }

        if let cached = boundAppState?.discovery.nbp.allEntries {
            for e in cached {
                let objMatch = nbpObject == "=" || AppleTalkNameCodec.equalsCaseInsensitive(e.object, nbpObject)
                let typeMatch = nbpType == "=" || AppleTalkNameCodec.equalsCaseInsensitive(e.type, nbpType)
                let zoneMatch = zone == "*" || AppleTalkNameCodec.equalsCaseInsensitive(e.zone, zone)
                guard objMatch && typeMatch && zoneMatch else { continue }
                let key = "\(e.object.lowercased()):\(e.type.lowercased())@\(e.zone.lowercased())#\(e.network).\(e.node).\(e.socket)"
                if merged[key] == nil {
                    merged[key] = EntryRecord(
                        object: e.object,
                        type: e.type,
                        zone: e.zone,
                        network: e.network,
                        node: e.node,
                        socket: e.socket
                    )
                }
            }
        }

        let sorted = merged.values.sorted { lhs, rhs in
            if lhs.object.lowercased() != rhs.object.lowercased() {
                return lhs.object.lowercased() < rhs.object.lowercased()
            }
            return lhs.type.lowercased() < rhs.type.lowercased()
        }

        let entriesJSON: [WASIJSONValue] = sorted.map { e in
            .object([
                "object": .string(e.object),
                "type": .string(e.type),
                "zone": .string(e.zone),
                "nbp_name": .string("\(e.object):\(e.type)@\(e.zone)"),
                "network": .int(Int(e.network)),
                "node": .int(Int(e.node)),
                "socket": .int(Int(e.socket)),
                "address": .string("\(e.network).\(e.node).\(e.socket)"),
                "interface": "wasm0",
            ])
        }

        var response: [String: WASIJSONValue] = [
            "interface": "wasm0",
            "node_address": node.address.map { .string("\($0.network).\($0.node)") } ?? .null,
            "count": .int(sorted.count),
            "entities": .array(entriesJSON),
        ]

        if groupByMachine {
            var byNode: [String: (name: String, network: UInt16, node: UInt8, zone: String, services: [WASIJSONValue])] = [:]
            for e in sorted {
                let nodeKey = "\(e.network).\(e.node)"
                let svc: WASIJSONValue = .object([
                    "object": .string(e.object),
                    "type": .string(e.type),
                    "socket": .int(Int(e.socket)),
                    "nbp_name": .string("\(e.object):\(e.type)@\(e.zone)"),
                ])
                if var existing = byNode[nodeKey] {
                    existing.services.append(svc)
                    // Prefer AFPServer or MLS 2.0 object name as primary machine label
                    if e.type.caseInsensitiveCompare("AFPServer") == .orderedSame {
                        existing.name = e.object
                    }
                    byNode[nodeKey] = existing
                } else {
                    byNode[nodeKey] = (e.object, e.network, e.node, e.zone, [svc])
                }
            }
            let machinesJSON: [WASIJSONValue] = byNode.values
                .sorted { $0.name.lowercased() < $1.name.lowercased() }
                .map { m in
                    .object([
                        "name": .string(m.name),
                        "network": .int(Int(m.network)),
                        "node": .int(Int(m.node)),
                        "address": .string("\(m.network).\(m.node)"),
                        "zone": .string(m.zone),
                        "services": .array(m.services),
                    ])
                }
            response["machines"] = .array(machinesJSON)
        }

        return .successJSON(.object(response))
    }

    func handleTalkProbe(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let target = try reqString(args, "target")
        let requestedChecks = Set(
            (args["checks"]?.arrayValue?.compactMap(\.stringValue) ?? ["resolve", "ping", "afp"])
                .map { $0.lowercased() }
        )
        let pingCount = min(10, max(1, args["ping_count"]?.intValue ?? 3))
        let payloadSize = min(512, max(0, args["payload_size"]?.intValue ?? 32))

        let resolved = try await resolveAppleTalkTarget(target, defaultType: "AFPServer")
        var out: [String: WASIJSONValue] = [
            "target": .string(target),
            "interface": "wasm0",
            "resolved": .object([
                "name": .string(resolved.name),
                "type": .string(resolved.type),
                "zone": .string(resolved.zone),
                "address": .string("\(resolved.address.network).\(resolved.address.node).\(resolved.address.socket)"),
                "network": .int(Int(resolved.address.network)),
                "node": .int(Int(resolved.address.node)),
                "socket": .int(Int(resolved.address.socket)),
            ]),
        ]

        if requestedChecks.contains("ping") {
            let io = WASIVirtualEnvironment.makeNodeDatagramIO(preferredSocket: AEPConstants.defaultClientSocket)
            do {
                try await io.open(interface: "wasm0", promiscuous: true)
                let client = AEPPingClient(io: io)
                let cfg = AEPPingConfiguration(
                    count: pingCount,
                    interval: .milliseconds(150),
                    timeout: .milliseconds(1500),
                    payloadSize: payloadSize,
                    sourceSocket: AEPConstants.defaultClientSocket
                )
                let echoTarget = AppleTalkAddress(
                    network: resolved.address.network,
                    node: resolved.address.node,
                    socket: AEPConstants.echoerSocket
                )
                var replies: [AEPPingReply] = []
                for try await reply in client.pingStream(target: echoTarget, configuration: cfg) {
                    replies.append(reply)
                }
                await io.close()
                let stats = AEPPingStatistics(target: echoTarget, replies: replies)
                out["ping"] = .object([
                    "transmitted": .int(stats.transmitted),
                    "received": .int(stats.received),
                    "packet_loss_percent": .double(stats.packetLossPercent),
                    "min_rtt_ms": stats.minRTTMilliseconds.map(WASIJSONValue.double) ?? .null,
                    "avg_rtt_ms": stats.avgRTTMilliseconds.map(WASIJSONValue.double) ?? .null,
                    "max_rtt_ms": stats.maxRTTMilliseconds.map(WASIJSONValue.double) ?? .null,
                ])
            } catch {
                await io.close()
                out["ping"] = .object(["error": .string(error.localizedDescription)])
            }
        }

        if requestedChecks.contains("afp") {
            let transport = WASIVirtualEnvironment.shared.makeAFPTransport(to: resolved.address)
            do {
                try await transport.connect()
                let statusData = try await transport.getServerStatus()
                let info = try AFPServerInfo(data: statusData)
                await transport.disconnect()
                out["afp"] = .object([
                    "server_name": .string(info.serverName),
                    "machine_type": .string(info.machineType),
                    "afp_versions": .array(info.afpVersions.map(WASIJSONValue.string)),
                    "uams": .array(info.uamList.map(WASIJSONValue.string)),
                    "supports_copy_file": .bool(info.serverFlags.contains(.supportsCopyFile)),
                    "supports_server_messages": .bool(info.serverFlags.contains(.supportsServerMessages)),
                ])
            } catch {
                await transport.disconnect()
                out["afp"] = .object(["error": .string(error.localizedDescription)])
            }
        }

        return .successJSON(.object(out))
    }

    func handleTalkDecodePacket(args: [String: WASIJSONValue]) throws -> WASIMCPCallResult {
        let raw = try reqString(args, "data")
        let layer = (args["layer"]?.stringValue ?? "ethernet_frame").lowercased()
        let bytes = try Self.decodeHexOrBase64(raw)

        let decoded: DecodedAppleTalkPacket
        if layer == "ddp_datagram" {
            // LLAP type 2: always the 13-byte extended header (*Inside AppleTalk, 2nd Ed.*, Ch. 4).
            guard let ddp = DDPHelper.parse(bytes, lapType: 2) else {
                throw WASIMCPError.invalidArgument("Not a whole DDP datagram with a long (13-byte) header.")
            }
            let dgram = AppleTalkDatagram(
                sourceNet: ddp.source.network,
                sourceNode: ddp.source.node,
                sourceSocket: ddp.source.socket,
                destinationNet: ddp.destination.network,
                destinationNode: ddp.destination.node,
                destinationSocket: ddp.destination.socket,
                protocolType: ddp.protocolType,
                payload: ddp.payload
            )
            decoded = AppleTalkPacketDecoder.decodeDatagram(dgram, interface: "wasm0")
        } else {
            guard let frameDecoded = AppleTalkPacketDecoder.decodeFrame(bytes, interface: "wasm0") else {
                throw WASIMCPError.invalidArgument("Bytes do not form a valid EtherTalk Phase 2 / 802.3 SNAP frame.")
            }
            decoded = frameDecoded
        }

        let detailsJSON: [WASIJSONValue] = decoded.details.map { pair in
            .object(["field": .string(pair.field), "value": .string(pair.value)])
        }

        return .successJSON(.object([
            "protocol": .string(decoded.protocolKind.displayLabel),
            "source": .string(decoded.sourceAddress),
            "destination": .string(decoded.destinationAddress),
            "source_mac": decoded.sourceMAC.map(WASIJSONValue.string) ?? .null,
            "destination_mac": decoded.destinationMAC.map(WASIJSONValue.string) ?? .null,
            "length": .int(decoded.length),
            "summary": .string(decoded.summary),
            "details": .array(detailsJSON),
        ]))
    }
}

#endif
