// AppleTalkRouterService+Demo.swift
// AfterTalkGUI
//
// A made-up router with its ports, routes and zones for screenshots.

import Foundation
import AppleTalkCore
import AppleTalkRouter

extension AppleTalkRouterService {
    func seedDemo(primaryInterface: String) {
        let iface = primaryInterface.isEmpty ? "en0" : primaryInterface
        ports = [
            RouterPortDraft(
                kind: .etherTalk,
                interface: iface,
                seedMode: .seed,
                rangeStart: "100",
                rangeEnd: "105",
                zones: "Engineering, QA"
            ),
            RouterPortDraft(
                kind: .udpEthernet,
                interface: "udp://127.0.0.1:15000",
                seedMode: .seed,
                rangeStart: "110",
                rangeEnd: "115",
                zones: "QEMU Lab"
            ),
            RouterPortDraft(
                kind: .ltoUDP,
                interface: "239.192.76.84:1954",
                seedMode: .seed,
                rangeStart: "200",
                rangeEnd: "200",
                zones: "LocalTalk"
            ),
            RouterPortDraft(
                kind: .aurp,
                interface: "air.globaltalk.example:387",
                seedMode: .nonSeed,
                rangeStart: "",
                rangeEnd: "",
                zones: "",
                localPort: "387"
            ),
        ]
        selectedPortIndex = 1
        selectedAURPIndex = 0
        phase1TransitionRouting = true
        isRunning = true
        isStarting = false
        errorMessage = ""

        snapshot = Self.demoSnapshot(interface: iface)
        let now = Date()
        let blocked = PacketFirewallLog()
        func block(_ rule: PacketFirewallRule, _ origin: String, _ source: String, _ destination: String, _ count: Int, _ age: TimeInterval) {
            for _ in 0..<count {
                blocked.record(rule, origin: origin, source: source, destination: destination, at: now.addingTimeInterval(-age))
            }
        }
        block(.malformedNBP, "aurp:air.globaltalk.example:387", "4204.17", "100.42.2", 12, 48)
        block(.remoteZoneChange, "aurp:air.globaltalk.example:387", "5100.9", "100.42.6", 3, 410)
        block(.broadcastEcho, "aurp:air.globaltalk.example:387", "4207.130", "200.255.4", 1, 1260)
        block(.pingOfDeath, "MacIP", "192.168.199.14", "192.168.199.11", 45, 2105)
        firewallLog = blocked
        activityLog = [
            RouterActivityLogEntry(timestamp: now.addingTimeInterval(-32), category: "Route", source: "aurp:air.globaltalk.example:387", message: "Net 5100 changed state Good to Suspect (missed RTMP keepalive)."),
            RouterActivityLogEntry(timestamp: now.addingTimeInterval(-185), category: "Zone", source: "aurp:air.globaltalk.example:387", message: "Learned zones \"GlobalTalk\", \"RetroNet\" via ZIP."),
            RouterActivityLogEntry(timestamp: now.addingTimeInterval(-190), category: "Route", source: "aurp:air.globaltalk.example:387", message: "Learned route to Net 4200–4210 (2 hops)."),
            RouterActivityLogEntry(timestamp: now.addingTimeInterval(-640), category: "Route", source: iface, message: "Learned route to Net 310–315 via 100.254 (1 hop, Zone: Media Lab)."),
            RouterActivityLogEntry(timestamp: now.addingTimeInterval(-3835), category: "Port", source: "udp://127.0.0.1:15000", message: "UDP Ethernet (QEMU) port active at 110.1 (Net 110–115, QEMU Lab)."),
            RouterActivityLogEntry(timestamp: now.addingTimeInterval(-3836), category: "Port", source: "ltoudp", message: "LocalTalk over UDP port active at 200.128 (Net 200, LocalTalk)."),
            RouterActivityLogEntry(timestamp: now.addingTimeInterval(-3838), category: "Port", source: iface, message: "EtherTalk port active at 100.1 (Net 100–105, Engineering, QA, Phase 1/2 transition)."),
            RouterActivityLogEntry(timestamp: now.addingTimeInterval(-3840), category: "Router", source: "Core", message: "Router started, 4 ports, 6 routes, 7 zones."),
        ]
    }

    /// Five ports with traffic, the routes behind them and their zones.
    private static func demoSnapshot(interface iface: String) -> RouterSnapshot {
        RouterSnapshot(
            isRunning: true,
            startedAt: Date().addingTimeInterval(-3840),
            phase1TransitionRouting: true,
            ports: [
                RouterPortSnapshot(
                    id: iface,
                    kind: .etherTalk,
                    interface: iface,
                    seedMode: .seed,
                    isExtended: true,
                    phase1TransitionEnabled: true,
                    isActive: true,
                    isSeeded: true,
                    address: AppleTalkAddress(network: 100, node: 1, socket: 0),
                    networkRange: AppleTalkNetworkRange(start: 100, end: 105),
                    zones: ["Engineering", "QA"],
                    defaultZone: "Engineering",
                    rxPackets: 4812,
                    txPackets: 4940,
                    forwardedPackets: 1428,
                    droppedPackets: 3,
                    localDeliveredPackets: 1940
                ),
                RouterPortSnapshot(
                    id: "udp://127.0.0.1:15000",
                    kind: .udpEthernet,
                    interface: "udp://127.0.0.1:15000",
                    seedMode: .seed,
                    isExtended: true,
                    phase1TransitionEnabled: true,
                    isActive: true,
                    isSeeded: true,
                    address: AppleTalkAddress(network: 110, node: 1, socket: 0),
                    networkRange: AppleTalkNetworkRange(start: 110, end: 115),
                    zones: ["QEMU Lab"],
                    defaultZone: "QEMU Lab",
                    rxPackets: 1284,
                    txPackets: 1310,
                    forwardedPackets: 612,
                    droppedPackets: 0,
                    localDeliveredPackets: 642
                ),
                RouterPortSnapshot(
                    id: "ltoudp",
                    kind: .ltoUDP,
                    interface: "239.192.76.84:1954",
                    seedMode: .seed,
                    isExtended: false,
                    isActive: true,
                    isSeeded: true,
                    address: AppleTalkAddress(network: 200, node: 128, socket: 0),
                    networkRange: AppleTalkNetworkRange(start: 200, end: 200),
                    zones: ["LocalTalk"],
                    defaultZone: "LocalTalk",
                    rxPackets: 1926,
                    txPackets: 2104,
                    forwardedPackets: 864,
                    droppedPackets: 1,
                    localDeliveredPackets: 892
                ),
                RouterPortSnapshot(
                    id: "aurp:air.globaltalk.example:387",
                    kind: .aurp,
                    interface: "air.globaltalk.example:387",
                    seedMode: .nonSeed,
                    isExtended: true,
                    isActive: true,
                    isSeeded: true,
                    address: nil,
                    networkRange: nil,
                    zones: ["GlobalTalk", "RetroNet"],
                    defaultZone: nil,
                    rxPackets: 642,
                    txPackets: 589,
                    forwardedPackets: 412,
                    droppedPackets: 0,
                    localDeliveredPackets: 358
                ),
            ],
            routes: [
                RouteTableEntrySnapshot(
                    networkRange: AppleTalkNetworkRange(start: 100, end: 105),
                    portID: iface,
                    nextHop: nil,
                    hops: 0,
                    state: .good,
                    isExtended: true,
                    zones: ["Engineering", "QA"]
                ),
                RouteTableEntrySnapshot(
                    networkRange: AppleTalkNetworkRange(start: 110, end: 115),
                    portID: "udp://127.0.0.1:15000",
                    nextHop: nil,
                    hops: 0,
                    state: .good,
                    isExtended: true,
                    zones: ["QEMU Lab"]
                ),
                RouteTableEntrySnapshot(
                    networkRange: AppleTalkNetworkRange(start: 200, end: 200),
                    portID: "ltoudp",
                    nextHop: nil,
                    hops: 0,
                    state: .good,
                    isExtended: false,
                    zones: ["LocalTalk"]
                ),
                RouteTableEntrySnapshot(
                    networkRange: AppleTalkNetworkRange(start: 310, end: 315),
                    portID: iface,
                    nextHop: AppleTalkAddress(network: 100, node: 254, socket: 0),
                    hops: 1,
                    state: .good,
                    isExtended: true,
                    zones: ["Media Lab"]
                ),
                RouteTableEntrySnapshot(
                    networkRange: AppleTalkNetworkRange(start: 4200, end: 4210),
                    portID: "aurp:air.globaltalk.example:387",
                    nextHop: nil,
                    hops: 2,
                    state: .good,
                    isExtended: true,
                    zones: ["GlobalTalk"]
                ),
                RouteTableEntrySnapshot(
                    networkRange: AppleTalkNetworkRange(start: 5100, end: 5100),
                    portID: "aurp:air.globaltalk.example:387",
                    nextHop: nil,
                    hops: 3,
                    state: .suspect,
                    isExtended: true,
                    zones: ["RetroNet"]
                ),
            ],
            zones: [
                ZoneTableEntrySnapshot(zoneName: "Engineering", networks: [AppleTalkNetworkRange(start: 100, end: 105)], portIDs: [iface]),
                ZoneTableEntrySnapshot(zoneName: "GlobalTalk", networks: [AppleTalkNetworkRange(start: 4200, end: 4210)], portIDs: ["aurp:air.globaltalk.example:387"]),
                ZoneTableEntrySnapshot(zoneName: "LocalTalk", networks: [AppleTalkNetworkRange(start: 200, end: 200)], portIDs: ["ltoudp"]),
                ZoneTableEntrySnapshot(zoneName: "Media Lab", networks: [AppleTalkNetworkRange(start: 310, end: 315)], portIDs: [iface]),
                ZoneTableEntrySnapshot(zoneName: "QA", networks: [AppleTalkNetworkRange(start: 100, end: 105)], portIDs: [iface]),
                ZoneTableEntrySnapshot(zoneName: "QEMU Lab", networks: [AppleTalkNetworkRange(start: 110, end: 115)], portIDs: ["udp://127.0.0.1:15000"]),
                ZoneTableEntrySnapshot(zoneName: "RetroNet", networks: [AppleTalkNetworkRange(start: 5100, end: 5100)], portIDs: ["aurp:air.globaltalk.example:387"]),
            ],
            stats: RouterStatsSnapshot(
                totalForwarded: 3316,
                totalDropped: 4,
                totalLocalDelivered: 3832,
                hopLimitDrops: 2,
                noRouteDrops: 2,
                checksumDrops: 0
            )
        )
    }

    func clearDemo() {
        isRunning = false
        isStarting = false
        errorMessage = ""
        snapshot = .stopped
        activityLog.removeAll()
        firewallLog = .shared
        customSerialPathPortIDs.removeAll()
        loadPersistedPorts()
    }
}
