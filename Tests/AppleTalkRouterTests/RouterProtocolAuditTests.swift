// RouterProtocolAuditTests.swift
// Targeted regression tests for AppleTalkRouter and AURPRouterPort audit fixes.

import Testing
import TestSupport
import Foundation
import AppleTalkCore
@testable import AppleTalkRouter

@Suite("Router Protocol Wire Audit Regression Tests")
struct RouterProtocolAuditTests {

    @Test("AppleTalkRouter.deliverLocally replies with addressed port's source address for AEP and ATP ZIP")
    func deliverLocallyUsesEffectivePortAddress() async throws {
        let lanA = VirtualEthernet()
        let lanB = VirtualEthernet()

        let cfgA = RouterPortConfig(
            id: "a", kind: .etherTalk, interface: "a", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 100, end: 100), zones: ["ZoneA"], preferredNode: 1
        )
        let cfgB = RouterPortConfig(
            id: "b", kind: .etherTalk, interface: "b", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 200, end: 200), zones: ["ZoneB"], preferredNode: 2
        )
        let macA: [UInt8] = [0x02, 0xAA, 0x01, 0, 0, 1]
        let macB: [UInt8] = [0x02, 0xAA, 0x02, 0, 0, 2]
        let devA = lanA.attach(mac: macA)
        let devB = lanB.attach(mac: macB)
        defer { devA.close(); devB.close() }

        let router = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [cfgA, cfgB]),
            ports: [
                EtherTalkRouterPort(config: cfgA, device: devA, mac: macA, probeCount: 2, probeInterval: .milliseconds(5)),
                EtherTalkRouterPort(config: cfgB, device: devB, mac: macB, probeCount: 2, probeInterval: .milliseconds(5)),
            ]
        )
        try await router.start()
        defer { Task { await router.stop() } }

        let repliesLock = NSLock()
        nonisolated(unsafe) var replies: [DDPDatagram] = []
        lanA.tap { frame in
            guard let parsed = EtherTalkFramer.parse(frame), parsed.isAppleTalk,
                  let ddp = DDPHelper.parse(parsed.payload, lapType: 2),
                  ddp.destination.node == 42 else { return }
            repliesLock.withLock { replies.append(ddp) }
        }

        let clientMac: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x00, 0x2A]
        let clientAddr = AppleTalkAddress(network: 100, node: 42, socket: 140)
        // Send AEP Echo Request from LAN A addressed to router's Port B address (200.2:4)
        let echoReq = DDPHelper.buildLongHeader(
            destination: AppleTalkAddress(network: 200, node: 2, socket: AEPConstants.echoerSocket),
            source: clientAddr,
            protocolType: AEPConstants.protocolType,
            payload: Data([AEPConstants.echoRequest, 0x11, 0x22])
        )
        lanA.forward(EtherTalkFramer.buildAppleTalkFrame(destination: MacAddress(bytes: macA), source: MacAddress(bytes: clientMac), payload: echoReq), from: clientMac)

        // Send ATP ZIP GetLocalZones from LAN A addressed to router's Port B ZIS (200.2:6)
        let glzReq = ZIPBuilder.atpQueryPacket(function: ZIPConstants.atpGetLocalZones, transactionID: 0x0777, startIndex: 1)
        let zipDDP = DDPHelper.buildLongHeader(
            destination: AppleTalkAddress(network: 200, node: 2, socket: ZIPConstants.socket),
            source: clientAddr,
            protocolType: DDPConstants.protocolATP,
            payload: glzReq
        )
        lanA.forward(EtherTalkFramer.buildAppleTalkFrame(destination: MacAddress(bytes: macA), source: MacAddress(bytes: clientMac), payload: zipDDP), from: clientMac)

        let deadline = ContinuousClock.now + .seconds(15)
        while repliesLock.withLock({ replies.count }) < 2 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }

        let captured = repliesLock.withLock { replies }
        let aepReply = try #require(captured.first { $0.protocolType == AEPConstants.protocolType })
        #expect(aepReply.source == AppleTalkAddress(network: 200, node: 2, socket: AEPConstants.echoerSocket))

        let zipReply = try #require(captured.first { $0.protocolType == DDPConstants.protocolATP })
        #expect(zipReply.source == AppleTalkAddress(network: 200, node: 2, socket: ZIPConstants.socket))
        let parsedZones = try #require(ZIPParser.parseATPQueryReply(zipReply.payload))
        #expect(parsedZones.zones == ["ZoneA"], "GetLocalZones must return requestor's network (100 -> ZoneA)")

        // Verify usedNetworkRanges(excludingPortID:) excludes only the specified port
        let allRanges = await router.usedNetworkRanges()
        #expect(allRanges.count == 2)
        let withoutB = await router.usedNetworkRanges(excludingPortID: "b")
        #expect(withoutB == [AppleTalkNetworkRange(start: 100, end: 100)])

        await router.stop()
    }
}
