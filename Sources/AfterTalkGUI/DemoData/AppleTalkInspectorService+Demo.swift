// AppleTalkInspectorService+Demo.swift
// AfterTalkGUI
//
// A made-up network scan for screenshots.

import Foundation
import AFPProtocol
import AppleTalkCore

extension AppleTalkInspectorService {
    func seedDemo(interface: String = "vmenet0") {
        stopAll()
        lastScannedInterface = interface
        watchMode = false
        errorMessage = ""
        searchText = ""
        selectedZone = NBPZoneInspectionResult.allZonesSentinel
        selectedTypeFilter = "="
        sortField = .name
        sortAscending = true

        let router = AppleTalkRouterInfo(
            address: AppleTalkAddress(network: 100, node: 1, socket: 0),
            networkRange: AppleTalkNetworkRange(start: 100, end: 105),
            isExtended: true,
            defaultZone: "Engineering"
        )

        let demoEntities: [NBPZoneEntity] = [
            NBPZoneEntity(object: "Quadra 800", type: "AFPServer", zone: "Engineering", network: 100, node: 42, socket: 250, interface: interface),
            NBPZoneEntity(object: "Quadra 800", type: "Workstation", zone: "Engineering", network: 100, node: 42, socket: 4, interface: interface),
            NBPZoneEntity(object: "Quadra 800", type: "PPCToolBox", zone: "Engineering", network: 100, node: 42, socket: 252, interface: interface),
            NBPZoneEntity(object: "Macintosh SE/30", type: "AFPServer", zone: "Engineering", network: 100, node: 88, socket: 254, interface: interface),
            NBPZoneEntity(object: "Macintosh SE/30", type: "Timbuktu", zone: "Engineering", network: 100, node: 88, socket: 248, interface: interface),
            NBPZoneEntity(object: "LaserWriter 16/600 PS", type: "LaserWriter", zone: "Engineering", network: 100, node: 180, socket: 251, interface: interface),
            NBPZoneEntity(object: "AfterTalk", type: "TimeLord", zone: "Engineering", network: 100, node: 1, socket: 128, interface: interface),
            NBPZoneEntity(object: "AfterTalk MacIP", type: "IPGATEWAY", zone: "Engineering", network: 100, node: 1, socket: 72, interface: interface),
            NBPZoneEntity(object: "PowerMac G4", type: "AFPServer", zone: "Media Lab", network: 310, node: 142, socket: 254, interface: interface),
            NBPZoneEntity(object: "PowerMac G4", type: "Network Assistant", zone: "Media Lab", network: 310, node: 142, socket: 245, interface: interface),
            NBPZoneEntity(object: "Marathon Arena", type: "Marathon Infinity", zone: "Media Lab", network: 310, node: 199, socket: 249, interface: interface),
            NBPZoneEntity(object: "ImageWriter II", type: "ImageWriter", zone: "LocalTalk", network: 200, node: 12, socket: 250, interface: interface),
            NBPZoneEntity(object: "Macintosh Plus", type: "Workstation", zone: "LocalTalk", network: 200, node: 25, socket: 4, interface: interface),
            NBPZoneEntity(object: "Payroll Server", type: "AFPServer", zone: "Accounting", network: 400, node: 10, socket: 250, interface: interface),
        ]

        let result = NBPZoneInspectionResult(
            router: router,
            myZone: "Engineering",
            zones: ["Accounting", "Engineering", "LocalTalk", "Media Lab"],
            entities: demoEntities
        )
        inspection = result
        statusMessage = "Found \(result.entities.count) entities across \(result.zones.count) zones on \(NetworkInterfaceDisplay.shortLabel(for: interface))."

        // Select Macintosh SE/30 (AFPServer, mid-table) and populate a completed 4-packet AEP Echo Test
        if let targetEntity = demoEntities.first(where: { $0.object == "Macintosh SE/30" && $0.type == "AFPServer" }) ?? demoEntities.first {
            selectedEntityID = targetEntity.id
            let echoTarget = targetEntity.echoAddress
            let replies: [AEPPingReply] = [
                AEPPingReply(sequence: 1, target: echoTarget, responder: echoTarget, payloadSize: 32, roundTripTime: .microseconds(1180)),
                AEPPingReply(sequence: 2, target: echoTarget, responder: echoTarget, payloadSize: 32, roundTripTime: .microseconds(840)),
                AEPPingReply(sequence: 3, target: echoTarget, responder: echoTarget, payloadSize: 32, roundTripTime: .microseconds(1480)),
                AEPPingReply(sequence: 4, target: echoTarget, responder: echoTarget, payloadSize: 32, roundTripTime: .microseconds(980)),
            ]
            pingTargetLabel = "\(targetEntity.object) (\(echoTarget))"
            pingTargetAddress = echoTarget
            pingReplies = replies
            pingStatistics = AEPPingStatistics(target: echoTarget, replies: replies)
            pingStatus = "Completed: 4/4 replies received."
            pingError = ""
        }
    }

    func clearDemo() {
        stopAll()
        inspection = .empty
        selectedZone = NBPZoneInspectionResult.allZonesSentinel
        selectedTypeFilter = "="
        searchText = ""
        selectedEntityID = nil
        statusMessage = ""
        errorMessage = ""
        lastScannedInterface = ""
        clearPing()
    }
}
