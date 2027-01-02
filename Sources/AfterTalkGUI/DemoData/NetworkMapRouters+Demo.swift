// NetworkMapRouters+Demo.swift
// AfterTalkGUI
//
// Made-up tunnels and a made-up router on the Network Map for screenshots.

import AfterTalkClient
import AppleTalkCore
import AppleTalkRouter
import Foundation

extension AppState {
    /// Adds a router on the Ethernet and three AURP tunnels, with Macs behind them, to the demo map.
    func seedNetworkMapRouters() {
        let tunnels: [(host: String, zones: [(name: String, devices: [String])])] = [
            ("north.example.org", [
                ("Harbor Museum", ["Exhibit Server", "Front Desk"]),
                ("Lakeside", ["Lisa's Quadra"]),
                ("North Annex", []),
            ]),
            ("retro.example.net", [
                ("Basement Lab", ["SE Test Bench", "Color Classic", "LaserWriter Pro"]),
                ("Retro Cafe", ["Cafe Server"]),
            ]),
            ("south.example.com", [
                ("Orchard", ["Performa 6400", "Orchard Files"]),
                ("South Campus", ["Campus Server"]),
            ]),
        ]
        var entries: [DiscoveredServer] = discovery.nbp.allEntries
        var routes = [
            RouteTableEntrySnapshot(
                networkRange: AppleTalkNetworkRange(start: 300, end: 300),
                portID: "ethertalk:en0",
                nextHop: AppleTalkAddress(network: 100, node: 254, socket: 0),
                hops: 1,
                state: .good,
                isExtended: false,
                zones: ["Classroom"]
            ),
        ]
        var ports = [
            RouterPortSnapshot(
                id: "ethertalk:en0", kind: .etherTalk, interface: "en0", seedMode: .seed, isExtended: true,
                isActive: true, isSeeded: true, address: AppleTalkAddress(network: 100, node: 1, socket: 0),
                networkRange: AppleTalkNetworkRange(start: 100, end: 105), zones: ["Studio"], defaultZone: "Studio",
                rxPackets: 0, txPackets: 0, forwardedPackets: 0, droppedPackets: 0, localDeliveredPackets: 0
            ),
        ]
        for (index, name) in ["Classroom Plus", "Classroom SE"].enumerated() {
            entries.append(DiscoveredServer(
                object: name, type: "AFPServer", zone: "Classroom",
                network: 300, node: UInt8(20 + index), socket: 250, interface: "en0"
            ))
        }

        var network: UInt16 = 4000
        for tunnel in tunnels {
            let portID = "aurp:\(tunnel.host):387"
            ports.append(RouterPortSnapshot(
                id: portID, kind: .aurp, interface: tunnel.host, seedMode: .nonSeed, isExtended: true,
                isActive: true, isSeeded: true, address: nil, networkRange: nil,
                zones: tunnel.zones.map(\.name), defaultZone: nil,
                rxPackets: 0, txPackets: 0, forwardedPackets: 0, droppedPackets: 0, localDeliveredPackets: 0
            ))
            for zone in tunnel.zones {
                network += 10
                routes.append(RouteTableEntrySnapshot(
                    networkRange: AppleTalkNetworkRange(start: network, end: network),
                    portID: portID, nextHop: nil, hops: 2, state: .good, isExtended: true, zones: [zone.name]
                ))
                for (index, name) in zone.devices.enumerated() {
                    entries.append(DiscoveredServer(
                        object: name, type: name.hasPrefix("LaserWriter") ? "LaserWriter" : "AFPServer",
                        zone: zone.name, network: network, node: UInt8(10 + index), socket: 250, interface: portID
                    ))
                }
            }
        }
        discovery.nbp.seedDemo(
            entries: entries,
            statuses: discovery.nbp.interfaceStatuses,
            zones: discovery.nbp.availableZones,
            selectedZone: "Studio"
        )
        discovery.nbp.searchedZones = Set(tunnels.flatMap(\.zones).map { NetworkMapSnapshot.zoneKey($0.name) })
        routerService.isRunning = true
        routerService.snapshot = RouterSnapshot(
            isRunning: true, startedAt: Date(), phase1TransitionRouting: false, ports: ports, routes: routes,
            zones: [], stats: .init()
        )
    }
}
