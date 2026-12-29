// AUXEtherTalkInteropTests.swift
// AppleTalkCoreTests
//
// Spec-verified protocol & wire-loopback interoperability tests for Apple A/UX 3.1.1
// EtherTalk Phase 2 (`appletalk(4)`), AARP, Long DDP, NBP, and AEP behavior.
//
// Authoritative specifications:
// - *Inside AppleTalk, Second Edition* (1990):
//   - Ch. 2 (AARP, pp. 2-8–2-16, Fig. 2-2)
//   - Ch. 3 (ELAP / EtherTalk Phase 2, pp. 3-3–3-12, Figs. 3-1, 3-2, 3-4, 3-5)
//   - Ch. 4 (Extended Long DDP, pp. 4-6–4-21, Figs. 4-3, 4-4)
//   - Ch. 6 (AEP Echoer, pp. 6-1–6-4, Fig. 6-1)
//   - Ch. 7 (NBP `BrRq`/`LkUp`/`LkUp-Reply`, wildcards `=`/`≈`, null zone, pp. 7-4–7-17)
//   - Ch. 8 (Zone multicast address hash, p. 8-18)
//   - Appendix C (pp. C-4–C-9) & Appendix D (Table D-2, p. D-3)

import Foundation
import Testing
@testable import AppleTalkCore

@Suite("A/UX 3.1.1 EtherTalk Phase 2, NBP & AEP Interop Tests", .timeLimit(.minutes(1)))
struct AUXEtherTalkInteropTests {

    /// In-memory IEEE 802.3 Ethernet hub connecting two or more EtherTalk Phase 2 nodes.
    private final class EtherTalkSwitch: @unchecked Sendable {
        private let lock = NSLock()
        private var ports: [(mac: [UInt8], device: QueuedFrameDevice)] = []
        private var captured: [Data] = []

        func attach(mac: [UInt8]) -> QueuedFrameDevice {
            let device = QueuedFrameDevice { [weak self] frame in
                self?.forward(frame, from: mac)
            }
            lock.withLock { ports.append((mac, device)) }
            return device
        }

        var capturedFrames: [Data] {
            lock.withLock { captured }
        }

        private func forward(_ frame: Data, from source: [UInt8]) {
            guard frame.count >= 14 else { return }
            let dst = Array(frame.prefix(6))
            let isMulticast = (dst[0] & 0x01) != 0
            let targets = lock.withLock {
                captured.append(frame)
                return ports.filter { $0.mac != source && (isMulticast || $0.mac == dst) }
            }
            for target in targets {
                target.device.deliver(frame)
            }
        }
    }

    // MARK: - EtherTalk Phase 2 Framing & AARP

    @Test("EtherTalk Phase 2 802.2 LLC/SNAP framing for DDP (08-00-07/809B) and AARP (00-00-00/80F3)")
    func etherTalkPhase2SNAPFraming() throws {
        let auxMac = MacAddress(bytes: [0x08, 0x00, 0x07, 0x31, 0x01, 0x11])
        let aftMac = MacAddress(bytes: [0x02, 0xAF, 0x7A, 0x10, 0x00, 0x01])

        // 1. Long DDP (13-byte header, mandatory on EtherTalk Phase 2, Inside AppleTalk Ch. 4 p. 4-14)
        let ddpPayload = Data([AEPConstants.echoRequest, 0x41, 0x2F, 0x55, 0x58]) // "A/UX"
        let srcAddr = AppleTalkAddress(network: 0xFF10, node: 42, socket: 200)
        let dstAddr = AppleTalkAddress(network: 0xFF10, node: 100, socket: AEPConstants.echoerSocket)
        let unsignedDDP = DDPHelper.buildLongHeader(
            destination: dstAddr,
            source: srcAddr,
            protocolType: DDPConstants.protocolAEP,
            payload: ddpPayload
        )
        let checksum = DDPHelper.computeChecksum(forLongPacket: unsignedDDP)
        let ddpPacket = DDPHelper.buildLongHeader(
            destination: dstAddr,
            source: srcAddr,
            protocolType: DDPConstants.protocolAEP,
            payload: ddpPayload,
            checksum: checksum
        )
        let ddpFrame = EtherTalkFramer.buildAppleTalkFrame(
            destination: aftMac,
            source: auxMac,
            payload: ddpPacket
        )

        // Verify 802.3 + 802.2 LLC (AA AA 03) + AppleTalk SNAP (08 00 07 80 9B)
        #expect(ddpFrame.count >= 60) // IEEE 802.3 minimum Ethernet frame length (Ch. 3 p. 3-5)
        #expect(Array(ddpFrame[14..<22]) == [0xAA, 0xAA, 0x03, 0x08, 0x00, 0x07, 0x80, 0x9B])

        let parsedDDPFrame = try #require(EtherTalkFramer.parse(ddpFrame))
        #expect(parsedDDPFrame.isAppleTalk == true)
        let parsedDDP = try #require(DDPHelper.parse(parsedDDPFrame.payload, lapType: 2))
        #expect(DDPHelper.verifyChecksum(parsedDDP))
        #expect(parsedDDP.protocolType == DDPConstants.protocolAEP)
        #expect(parsedDDP.destination.socket == AEPConstants.echoerSocket)
        #expect(parsedDDP.payload == ddpPayload)

        // 2. AARP Probe framed with SNAP OUI 00-00-00 / PID 0x80F3 to AppleTalk broadcast 09:00:07:FF:FF:FF
        let protoAddr: [UInt8] = [0x00, 0xFF, 0x10, 42]
        let aarpPayload = AARPHelper.buildProbe(sourceMac: auxMac, sourceProto: protoAddr)
        let aarpFrame = EtherTalkFramer.buildAARPFrame(
            destination: EtherTalkConstants.broadcastMac,
            source: auxMac,
            payload: aarpPayload
        )
        #expect(Array(aarpFrame[0..<6]) == [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF])
        #expect(Array(aarpFrame[14..<22]) == [0xAA, 0xAA, 0x03, 0x00, 0x00, 0x00, 0x80, 0xF3])

        let parsedAARPFrame = try #require(EtherTalkFramer.parse(aarpFrame))
        #expect(parsedAARPFrame.isAppleTalk == false)
        let parsedAARP = try #require(AARPHelper.parse(parsedAARPFrame.payload))
        #expect(parsedAARP.function == 3) // AARP Probe
        #expect(parsedAARP.sourceMac == auxMac)
        #expect(parsedAARP.targetProto == protoAddr)

        // 3. Verify default AARP Probe parameters match Inside AppleTalk Ch. 2 p. 2-15 & EtherTalk2 atlk:10
        #expect(AppleTalkAddressAcquirer.defaultProbeCount == 10)
        #expect(AppleTalkAddressAcquirer.defaultProbeIntervalSeconds == 0.2)
        #expect(AppleTalkAddressAcquirer.startupNetworkRange == (0xFF00...0xFFFE))

        // 4. Verify zone multicast address lies in 09:00:07:00:00:00...09:00:07:00:00:FC (Ch. 8 p. 8-18)
        let zoneMac = ZIPZoneMulticast.ethernetAddress(for: "UNIX Lab")
        #expect(Array(zoneMac.prefix(5)) == [0x09, 0x00, 0x07, 0x00, 0x00])
        #expect(zoneMac[5] <= 0xFC)
        // Table D-2 case-insensitivity produces identical multicast hash
        #expect(ZIPZoneMulticast.ethernetAddress(for: "unix lab") == zoneMac)
    }

    // MARK: - NBP Registration & Lookup ("AFPServer", "Workstation", "LaserWriter", "A/UX")

    @Test("NBP lookup discovers A/UX 3.1.1 entity types, wildcards (=, ≈), null zone, and Table D-2 folding")
    func nbpAUXEntitiesAndWildcards() async throws {
        let sw = EtherTalkSwitch()
        let auxMac: [UInt8] = [0x08, 0x00, 0x07, 0x31, 0x01, 0x01]
        let aftMac: [UInt8] = [0x02, 0xAF, 0x7A, 0x31, 0x01, 0x02]

        var limits = AppleTalkNode.Limits()
        limits.aarpProbeIntervalSeconds = 0.005

        let auxNode = AppleTalkNode(device: sw.attach(mac: auxMac), mac: auxMac, limits: limits)
        let aftNode = AppleTalkNode(device: sw.attach(mac: aftMac), mac: aftMac, limits: limits)

        let auxAddr = try await auxNode.start()
        let aftAddr = try await aftNode.start()
        defer {
            auxNode.close()
            aftNode.close()
        }

        // Extended Phase 2 addresses must lie in startup net range 0xFF00...0xFFFE and node 1...253
        #expect(AppleTalkAddressAcquirer.startupNetworkRange.contains(auxAddr.network))
        #expect((1...253).contains(auxAddr.node))
        #expect((1...253).contains(aftAddr.node))

        // Register typical A/UX 3.1.1 services on distinct sockets
        let auxHostSock = try await auxNode.openSocket()
        let afpSock = try await auxNode.openSocket()
        let papSock = try await auxNode.openSocket()

        try auxHostSock.registerNBPName(object: "Quadra700-AUX", type: "A/UX", zone: "*")
        try auxHostSock.registerNBPName(object: "Quadra700-AUX", type: "Workstation", zone: "*")
        try afpSock.registerNBPName(object: "Quadra700-AUX", type: "AFPServer", zone: "*")
        try papSock.registerNBPName(object: "AUX-Spooler", type: "LaserWriter", zone: "*")

        // 1. Wildcard lookup across all entities (=:=@*)
        let allTuples = try await aftNode.lookup(object: "=", type: "=", zone: "*", timeout: .milliseconds(300))
        let types = Set(allTuples.map(\.type))
        #expect(types.contains("A/UX"))
        #expect(types.contains("Workstation"))
        #expect(types.contains("AFPServer"))
        #expect(types.contains("LaserWriter"))

        // 2. Wire-level null zone (zone length = 0) in incoming NBP LkUp is treated as "*"
        //    per Inside AppleTalk Ch. 7 p. 7-17 Note (responder test over raw EtherTalk Phase 2).
        let rawLookupSock = try await aftNode.openSocket()
        defer { rawLookupSock.closeNow() }
        let nullZonePacket = NBPBuilder.lookupPacket(
            object: "=",
            type: "a/ux",
            zone: "",
            id: 0x31,
            address: rawLookupSock.boundAddress
        )
        try await rawLookupSock.sendDDP(
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
            sourceSocket: rawLookupSock.number,
            protocolType: DDPConstants.protocolNBP,
            payload: nullZonePacket
        )
        let nullZoneReply: AppleTalkDatagram? = try await withThrowingTaskGroup(of: AppleTalkDatagram?.self) { group in
            group.addTask { try await rawLookupSock.readDDP() }
            group.addTask { try await Task.sleep(for: .seconds(2)); return nil }
            let first = try await group.next() ?? nil
            group.cancelAll()
            return first
        }
        let replyDatagram = try #require(nullZoneReply)
        #expect(replyDatagram.payload.count >= 2)
        #expect(replyDatagram.payload[replyDatagram.payload.startIndex + 1] == 0x31)
        let nullZoneTuples = NBPParser.parseLookupReply(replyDatagram.payload)
        #expect(nullZoneTuples.count == 1)
        let firstNullZone = try #require(nullZoneTuples.first)
        #expect(firstNullZone.object == "Quadra700-AUX")
        #expect(firstNullZone.type == "A/UX")

        // 3. Partial wildcard ≈ (MacRoman 0xC5, mandatory on Phase 2 per Ch. 7 p. 7-13)
        let partialTuples = try await aftNode.lookup(object: "quadra≈aux", type: "afpserver", zone: "*", timeout: .seconds(2))
        #expect(partialTuples.count == 1)
        let firstPartial = try #require(partialTuples.first)
        #expect(firstPartial.socket == afpSock.number)

        // 4. NBPZoneInspector classifies "A/UX" as .workstation ("A/UX Workstation")
        #expect(NBPZoneEntity.category(forType: "A/UX") == .workstation)
        #expect(NBPZoneEntity.category(forType: "a/ux") == .workstation)
        #expect(NBPZoneEntity.friendlyTypeName(forType: "A/UX") == "A/UX Workstation")

        auxNode.close()
        aftNode.close()
    }

    // MARK: - AEP Echo Protocol (DDP Type 4, Socket 4)

    @Test("AEP Echo Request (0x01) to A/UX node socket 4 receives verbatim Echo Reply (0x02)")
    func aepEchoBetweenEtherTalkPhase2Nodes() async throws {
        let sw = EtherTalkSwitch()
        let auxMac: [UInt8] = [0x08, 0x00, 0x07, 0x31, 0x02, 0x01]
        let aftMac: [UInt8] = [0x02, 0xAF, 0x7A, 0x31, 0x02, 0x02]

        var limits = AppleTalkNode.Limits()
        limits.aarpProbeIntervalSeconds = 0.005

        let auxNode = AppleTalkNode(device: sw.attach(mac: auxMac), mac: auxMac, limits: limits)
        let aftNode = AppleTalkNode(device: sw.attach(mac: aftMac), mac: aftMac, limits: limits)

        let auxAddr = try await auxNode.start()
        _ = try await aftNode.start()
        defer {
            auxNode.close()
            aftNode.close()
        }

        let clientSock = try await aftNode.openSocket()
        let echoData = Data("A/UX-3.1.1-AEP-Ping".utf8)
        let requestPayload = AEPPacketBuilder.echoRequestPacket(echoData: echoData)

        try await clientSock.sendDDP(
            destination: AppleTalkAddress(
                network: auxAddr.network,
                node: auxAddr.node,
                socket: AEPConstants.echoerSocket
            ),
            sourceSocket: clientSock.number,
            protocolType: AEPConstants.protocolType,
            payload: requestPayload
        )

        // Wait for Echo Reply (0x02) on clientSock
        let replyDatagram: AppleTalkDatagram? = try await withThrowingTaskGroup(of: AppleTalkDatagram?.self) { group in
            group.addTask { try await clientSock.readDDP() }
            group.addTask { try await Task.sleep(for: .seconds(2)); return nil }
            let first = try await group.next() ?? nil
            group.cancelAll()
            return first
        }

        let reply = try #require(replyDatagram)
        #expect(reply.protocolType == AEPConstants.protocolType)
        #expect(reply.sourceNode == auxAddr.node)
        #expect(reply.sourceSocket == AEPConstants.echoerSocket)

        let parsed = try #require(AEPPacket.decode(reply.payload))
        #expect(parsed == .reply(echoData: echoData))

        auxNode.close()
        aftNode.close()
    }
}
