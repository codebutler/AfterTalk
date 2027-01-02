// PAPProtocolTests.swift
// PAPProtocolTests
//
// Comprehensive unit tests and in-process AppleTalkNode / QueuedFrameDevice
// loopback & cross-zone routed tests for PAP (Inside AppleTalk Ch. 10) and
// PostScript DSC 2.0 queries (Inside AppleTalk Ch. 14).

import Foundation
import Testing
import TestSupport
@testable import AppleTalkCore
@testable import PAPProtocol

// MARK: - In-Process Virtual Ethernet Hub & Router Helpers

/// Simulated two-network AppleTalk Phase 2 router connecting:
/// - Link A: Net 100 (range 100...100), Zone "Engineering", Router 100.1
/// - Link B: Net 200 (range 200...200), Zone "PrintRoom", Router 200.1
private final class SimulatedAppleTalkRouter: @unchecked Sendable {
    let netA: UInt16 = 100
    let netB: UInt16 = 200
    let routerNode: UInt8 = 1
    let macA: [UInt8] = [0x02, 0x00, 0x10, 0x00, 0x00, 0x01]
    let macB: [UInt8] = [0x02, 0x00, 0x20, 0x00, 0x00, 0x01]
    let zoneA = "Engineering"
    let zoneB = "PrintRoom"

    private let lock = NSLock()
    private var macTableA: [UInt8: [UInt8]] = [:]
    private var macTableB: [UInt8: [UInt8]] = [:]
    private var devA: QueuedFrameDevice?
    private var devB: QueuedFrameDevice?

    func makeDevices() -> (linkA: QueuedFrameDevice, linkB: QueuedFrameDevice) {
        let a = QueuedFrameDevice { [weak self] frame in
            self?.handleFrame(frame, fromLinkA: true)
        }
        let b = QueuedFrameDevice { [weak self] frame in
            self?.handleFrame(frame, fromLinkA: false)
        }
        lock.withLock {
            self.devA = a
            self.devB = b
        }
        return (a, b)
    }

    func close() {
        let (a, b) = lock.withLock { (devA, devB) }
        a?.close()
        b?.close()
    }

    private func handleFrame(_ frame: Data, fromLinkA: Bool) {
        guard let parsed = EtherTalkFramer.parse(frame) else { return }
        let srcMac = Array(frame[(frame.startIndex + 6)..<(frame.startIndex + 12)])
        let localNet = fromLinkA ? netA : netB
        let localRouterMac = fromLinkA ? macA : macB
        let localRouterProto: [UInt8] = [0, UInt8(localNet >> 8), UInt8(localNet & 0xFF), routerNode]
        let localDev = lock.withLock { fromLinkA ? devA : devB }

        if !parsed.isAppleTalk, let aarp = AARPHelper.parse(parsed.payload) {
            let srcNode = aarp.sourceProto[3]
            if aarp.function != 3 && srcNode != 0 && srcNode != 0xFF {
                lock.withLock {
                    if fromLinkA { macTableA[srcNode] = srcMac } else { macTableB[srcNode] = srcMac }
                }
            }
            // Defend router port against both AARP Request (1) and AARP Probe (3) per
            // Inside AppleTalk Ch. 2 so workstations/servers never acquire routerNode (1)
            // and drop router-forwarded NBP LkUp frames as own-echo.
            if (aarp.function == 1 || aarp.function == 3) && aarp.targetProto == localRouterProto {
                let resp = AARPHelper.buildResponse(
                    sourceMac: MacAddress(bytes: localRouterMac),
                    sourceProto: localRouterProto,
                    targetMac: MacAddress(bytes: srcMac),
                    targetProto: aarp.sourceProto
                )
                localDev?.deliver(EtherTalkFramer.buildAARPFrame(
                    destination: MacAddress(bytes: srcMac),
                    source: MacAddress(bytes: localRouterMac),
                    payload: resp
                ))
            }
            return
        }

        guard parsed.isAppleTalk, let ddp = DDPHelper.parse(parsed.payload) else { return }

        // Learn sender MAC on incoming link
        if ddp.source.node != 0 && ddp.source.node != 0xFF {
            lock.withLock {
                if fromLinkA { macTableA[ddp.source.node] = srcMac } else { macTableB[ddp.source.node] = srcMac }
            }
        }

        // Answer ZIP GetNetInfo on incoming link
        if ddp.protocolType == ZIPConstants.ddpProtocolType,
           ddp.destination.socket == ZIPConstants.socket,
           ddp.payload.first == ZIPConstants.getNetInfoRequest {
            let myZone = fromLinkA ? zoneA : zoneB
            let gni = ZIPBuilder.getNetInfoReply(
                flags: ZIPConstants.flagZoneInvalid | ZIPConstants.flagOnlyOneZone,
                networkRange: AppleTalkNetworkRange(start: localNet, end: localNet),
                requestedZoneName: "",
                multicastAddress: ZIPZoneMulticast.ethernetAddress(for: myZone),
                defaultZoneName: myZone
            )
            let replyDDP = DDPHelper.buildLongHeader(
                destination: ddp.source,
                source: AppleTalkAddress(network: localNet, node: routerNode, socket: ZIPConstants.socket),
                protocolType: ZIPConstants.ddpProtocolType,
                payload: gni
            )
            localDev?.deliver(EtherTalkFramer.buildAppleTalkFrame(
                destination: MacAddress(bytes: srcMac),
                source: MacAddress(bytes: localRouterMac),
                payload: replyDDP
            ))
            return
        }

        // Handle NBP BrRq addressed to router NIS -> convert to LkUp on target zone's network
        if ddp.protocolType == DDPConstants.protocolNBP,
           ddp.destination.socket == NBPConstants.nisSocket,
           ddp.payload.count >= 2,
           (ddp.payload[0] >> 4) == NBPConstants.brRq {
            // Rewrite function nibble from BrRq (1) to LkUp (2) and broadcast on matching network
            var lkupPayload = Data(ddp.payload)
            lkupPayload[0] = (NBPConstants.lookup << 4) | (lkupPayload[0] & 0x0F)
            if let (_, reqTuple) = NBPParser.parseLookupRequest(lkupPayload) {
                let targetIsB = AppleTalkNameCodec.equalsCaseInsensitive(reqTuple.zone, zoneB)
                let targetIsA = AppleTalkNameCodec.equalsCaseInsensitive(reqTuple.zone, zoneA)
                if targetIsB {
                    let fwdDDP = DDPHelper.buildLongHeader(
                        destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
                        source: AppleTalkAddress(network: netB, node: routerNode, socket: NBPConstants.nisSocket),
                        protocolType: DDPConstants.protocolNBP,
                        payload: lkupPayload
                    )
                    lock.withLock { devB }?.deliver(EtherTalkFramer.buildAppleTalkFrame(
                        destination: EtherTalkConstants.broadcastMac,
                        source: MacAddress(bytes: macB),
                        payload: fwdDDP
                    ))
                }
                if targetIsA {
                    let fwdDDP = DDPHelper.buildLongHeader(
                        destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
                        source: AppleTalkAddress(network: netA, node: routerNode, socket: NBPConstants.nisSocket),
                        protocolType: DDPConstants.protocolNBP,
                        payload: lkupPayload
                    )
                    lock.withLock { devA }?.deliver(EtherTalkFramer.buildAppleTalkFrame(
                        destination: EtherTalkConstants.broadcastMac,
                        source: MacAddress(bytes: macA),
                        payload: fwdDDP
                    ))
                }
            }
            return
        }

        // Forward off-network DDP packets between Link A (net 100) and Link B (net 200)
        if fromLinkA && ddp.destination.network == netB {
            let dstMac = lock.withLock { macTableB[ddp.destination.node] } ?? EtherTalkConstants.broadcastMac.bytes
            let fwdDDP = DDPHelper.buildLongHeader(
                destination: ddp.destination,
                source: ddp.source,
                protocolType: ddp.protocolType,
                payload: ddp.payload
            )
            lock.withLock { devB }?.deliver(EtherTalkFramer.buildAppleTalkFrame(
                destination: MacAddress(bytes: dstMac),
                source: MacAddress(bytes: macB),
                payload: fwdDDP
            ))
        } else if !fromLinkA && ddp.destination.network == netA {
            let dstMac = lock.withLock { macTableA[ddp.destination.node] } ?? EtherTalkConstants.broadcastMac.bytes
            let fwdDDP = DDPHelper.buildLongHeader(
                destination: ddp.destination,
                source: ddp.source,
                protocolType: ddp.protocolType,
                payload: ddp.payload
            )
            lock.withLock { devA }?.deliver(EtherTalkFramer.buildAppleTalkFrame(
                destination: MacAddress(bytes: dstMac),
                source: MacAddress(bytes: macA),
                payload: fwdDDP
            ))
        }
    }
}

private final class JobCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var jobs: [PAPReceivedJob] = []

    func append(_ job: PAPReceivedJob) {
        lock.withLock { jobs.append(job) }
    }

    var all: [PAPReceivedJob] {
        lock.withLock { jobs }
    }
}

// MARK: - Test Suite

@Suite("PAP Protocol & PostScript DSC 2.0 Tests")
struct PAPProtocolTests {

    // MARK: - 1. Wire Codec Tests (All 9 Functions)

    @Test("OpenConn and OpenConnReply wire format (NoError + PrinterBusy + MacRoman status)")
    func testOpenConnWireFormat() {
        let openRaw = PAPWire.buildOpenConn(
            transactionID: 0x1234,
            connID: 0x42,
            workstationSocket: 0x81,
            flowQuantum: 8,
            waitTime: 0x0102
        )
        #expect(openRaw.count == 12) // 8B ATP + 4B PAP OpenConn data
        let openHdr = ATPHeader(data: openRaw)
        #expect(openHdr != nil)
        #expect(openHdr?.isRequest == true)
        #expect(openHdr?.transactionID == 0x1234)
        #expect(openHdr?.userByte(0) == 0x42)
        #expect(openHdr?.userByte(1) == PAPFunction.openConn.rawValue)
        #expect(openHdr?.userByte(2) == 0)
        #expect(openHdr?.userByte(3) == 0)

        let openReq = openHdr.flatMap(PAPWire.parseOpenConn)
        #expect(openReq == PAPOpenConnRequest(connID: 0x42, workstationSocket: 0x81, flowQuantum: 8, waitTime: 0x0102))

        // OpenConnReply NoError
        let okRaw = PAPWire.buildOpenConnReply(
            transactionID: 0x1234,
            connID: 0x42,
            serverSocket: 0x90,
            flowQuantum: 8,
            result: .noError,
            status: "status: idle — Café"
        )
        let okHdr = ATPHeader(data: okRaw)
        #expect(okHdr?.isResponse == true)
        #expect(okHdr?.isEndOfMessage == true)
        #expect(okHdr?.papFunction == .openConnReply)
        let okReply = okHdr.flatMap(PAPWire.parseOpenConnReply)
        #expect(okReply == PAPOpenConnReply(
            connID: 0x42,
            serverSocket: 0x90,
            flowQuantum: 8,
            result: .noError,
            status: "status: idle — Café"
        ))

        // OpenConnReply PrinterBusy (0xFFFF)
        let busyRaw = PAPWire.buildOpenConnReply(
            transactionID: 0x1234,
            connID: 0x42,
            serverSocket: 0,
            flowQuantum: 8,
            result: .printerBusy,
            status: "status: busy"
        )
        let busyReply = ATPHeader(data: busyRaw).flatMap(PAPWire.parseOpenConnReply)
        #expect(busyReply?.result == .printerBusy)
        #expect(busyReply?.status == "status: busy")
    }

    @Test("SendData XO wire format, bitmap calculation, and SeqNo wrap (65535 -> 1, 0 unsequenced)")
    func testSendDataAndSequenceNumbers() {
        #expect(PAPFlowQuantum.bitmap(forFlowQuantum: 1) == 0x01)
        #expect(PAPFlowQuantum.bitmap(forFlowQuantum: 4) == 0x0F)
        #expect(PAPFlowQuantum.bitmap(forFlowQuantum: 8) == 0xFF)

        let raw = PAPWire.buildSendData(transactionID: 0xABCD, connID: 7, sequenceNumber: 0xFFFF, flowQuantum: 8)
        #expect(raw.count == 8)
        #expect(raw[0] == 0x60) // TReq + XO, NO EOM
        #expect(raw[1] == 0xFF) // Quantum 8 bitmap
        let hdr = ATPHeader(data: raw)
        #expect(hdr?.isRequest == true)
        #expect(hdr?.isExactlyOnce == true)
        #expect(hdr?.isEndOfMessage == false)
        let req = hdr.flatMap(PAPWire.parseSendData)
        #expect(req == PAPSendDataRequest(connID: 7, sequenceNumber: 0xFFFF, bitmap: 0xFF))

        // Sequence wrap: 1 -> 2, 65535 -> 1, 0 -> 1
        #expect(PAPSequenceNumber.next(after: 0) == 1)
        #expect(PAPSequenceNumber.next(after: 1) == 2)
        #expect(PAPSequenceNumber.next(after: 65534) == 65535)
        #expect(PAPSequenceNumber.next(after: 65535) == 1)

        // Legacy unsequenced 0 is always accepted; non-zero must match expected
        #expect(PAPSequenceNumber.isAccepted(incoming: 0, expected: 1))
        #expect(PAPSequenceNumber.isAccepted(incoming: 0, expected: 42))
        #expect(PAPSequenceNumber.isAccepted(incoming: 42, expected: 42))
        #expect(!PAPSequenceNumber.isAccepted(incoming: 41, expected: 42))
    }

    @Test("Data packet 512B chunking, EOM only on last packet, and 0-byte EOF packet")
    func testDataChunkingAndZeroByteEOF() {
        // 1200 bytes -> 512 + 512 + 176 (strictly <= 512B per packet, NOT 578B!)
        let payload = Data((0..<1200).map { UInt8($0 & 0xFF) })
        let packets = PAPWire.buildDataPackets(transactionID: 0x0055, connID: 9, payload: payload, eof: true)
        #expect(packets.count == 3)

        let parsed = packets.compactMap { ATPHeader(data: $0).flatMap(PAPWire.parseData) }
        #expect(parsed.count == 3)
        #expect(parsed[0].sequenceIndex == 0)
        #expect(parsed[0].payload.count == 512)
        #expect(parsed[0].endOfMessage == false)
        #expect(parsed[0].eof == true)

        #expect(parsed[1].sequenceIndex == 1)
        #expect(parsed[1].payload.count == 512)
        #expect(parsed[1].endOfMessage == false)

        #expect(parsed[2].sequenceIndex == 2)
        #expect(parsed[2].payload.count == 176)
        #expect(parsed[2].endOfMessage == true)
        #expect(parsed[2].eof == true)

        var reassembled = Data()
        for p in parsed { reassembled.append(p.payload) }
        #expect(reassembled == payload)

        // 0-byte Data with EOF = true is valid
        let zeroEOF = PAPWire.buildDataPackets(transactionID: 0x0056, connID: 9, payload: Data(), eof: true)
        #expect(zeroEOF.count == 1)
        let zParsed = ATPHeader(data: zeroEOF[0]).flatMap(PAPWire.parseData)
        #expect(zParsed == PAPDataPacket(connID: 9, sequenceIndex: 0, eof: true, endOfMessage: true, payload: Data()))

        // Reject packets claiming > 512 bytes payload
        let oversized = ATPHeader(
            control: ATPPacketBuilder.responseControlByte(endOfMessage: true),
            bitmapOrSeq: 0,
            transactionID: 1,
            userBytes: ATPHeader.userBytes(9, PAPFunction.data.rawValue, 0, 0),
            payload: Data(repeating: 0x41, count: 513)
        )
        #expect(PAPWire.parseData(oversized) == nil)
    }

    @Test("Tickle, CloseConn, CloseConnReply, SendStatus, and Status (4-byte offset, U0 == 0)")
    func testControlAndStatusPackets() {
        // Tickle: ALO (0x40), bitmap 0, U = [connID, 5, 0, 0]
        let tickleRaw = PAPWire.buildTickle(transactionID: 10, connID: 33)
        let tickle = ATPHeader(data: tickleRaw)
        #expect(tickle?.control == 0x40)
        #expect(tickle?.bitmapOrSeq == 0x00)
        #expect(tickle?.connID == 33)
        #expect(tickle?.papFunction == .tickle)
        #expect(tickle?.payload.isEmpty == true)

        // CloseConn & CloseConnReply
        let closeReq = ATPHeader(data: PAPWire.buildCloseConn(transactionID: 11, connID: 33))
        #expect(closeReq?.isRequest == true)
        #expect(closeReq?.papFunction == .closeConn)
        #expect(closeReq?.connID == 33)

        let closeRep = ATPHeader(data: PAPWire.buildCloseConnReply(transactionID: 11, connID: 33))
        #expect(closeRep?.isResponse == true)
        #expect(closeRep?.isEndOfMessage == true)
        #expect(closeRep?.papFunction == .closeConnReply)
        #expect(closeRep?.connID == 33)

        // SendStatus: U0 MUST be 0, U1 = 8
        let sendStatusRaw = PAPWire.buildSendStatus(transactionID: 0x0077)
        let sendStatus = ATPHeader(data: sendStatusRaw)
        #expect(sendStatus?.userByte(0) == 0x00)
        #expect(sendStatus?.papFunction == .sendStatus)
        #expect(sendStatus?.payload.isEmpty == true)

        // Status: U0 MUST be 0, U1 = 9, 4 unused zero bytes before Pascal string
        let statusRaw = PAPWire.buildStatus(transactionID: 0x0077, status: "status: idle")
        let statusHdr = ATPHeader(data: statusRaw)
        #expect(statusHdr?.userByte(0) == 0x00)
        #expect(statusHdr?.papFunction == .status)
        #expect(Array(statusHdr!.payload.prefix(4)) == [0x00, 0x00, 0x00, 0x00])
        #expect(statusHdr!.payload[4] == UInt8("status: idle".count))
        let parsedStatus = statusHdr.flatMap(PAPWire.parseStatus)
        #expect(parsedStatus == PAPStatusReply(status: "status: idle"))

        // Binary ImageWriter II / LQ status bitmask (2 raw bytes `[0x80, 0x00]` after length 0x02)
        let iwStatusRaw = PAPWire.buildStatus(transactionID: 0x0078, statusBytes: ImageWriterStatusBitmask.idleColor)
        let iwStatusHdr = ATPHeader(data: iwStatusRaw)
        #expect(Array(iwStatusHdr!.payload) == [0x00, 0x00, 0x00, 0x00, 0x02, 0x80, 0x00])
        let parsedIWStatus = iwStatusHdr.flatMap(PAPWire.parseStatus)
        #expect(parsedIWStatus?.rawStatus == Data([0x80, 0x00]))

        // Non-zero U0 on Status must be rejected
        let badStatus = ATPHeader(
            control: ATPPacketBuilder.responseControlByte(endOfMessage: true),
            bitmapOrSeq: 0,
            transactionID: 1,
            userBytes: ATPHeader.userBytes(0x01, PAPFunction.status.rawValue, 0, 0),
            payload: Data([0, 0, 0, 0, 2, 0x4F, 0x4B])
        )
        #expect(PAPWire.parseStatus(badStatus) == nil)
    }

    // MARK: - 2. Server Arbitration State Machine Tests (Fig. 10-2)

    @Test("Arbitration selects highest WaitTime, rejects lower immediately, transitions Blocked/Waiting/Unblocked")
    func testServerArbitrationStateMachine() {
        var sm = PAPArbitrationStateMachine(maxConcurrentJobs: 1)
        #expect(sm.state == .blocked)

        let c1 = PAPArbitrationCandidate(
            requester: AppleTalkAddress(network: 100, node: 10, socket: 128),
            transactionID: 1,
            request: PAPOpenConnRequest(connID: 1, workstationSocket: 128, flowQuantum: 8, waitTime: 5)
        )
        let cLow = PAPArbitrationCandidate(
            requester: AppleTalkAddress(network: 100, node: 11, socket: 129),
            transactionID: 2,
            request: PAPOpenConnRequest(connID: 2, workstationSocket: 129, flowQuantum: 8, waitTime: 2)
        )
        let cHigh = PAPArbitrationCandidate(
            requester: AppleTalkAddress(network: 100, node: 12, socket: 130),
            transactionID: 3,
            request: PAPOpenConnRequest(connID: 3, workstationSocket: 130, flowQuantum: 8, waitTime: 12)
        )

        // Blocked -> immediate PrinterBusy
        #expect(sm.receiveOpenConn(c1) == .replyBusy(c1))

        // Open slot -> Waiting
        sm.openJobSlots(1)
        #expect(sm.state == .waiting)

        // First OpenConn -> Arbitration
        #expect(sm.receiveOpenConn(c1) == .startArbitration)
        #expect(sm.state == .arbitration)

        // Smaller WaitTime rejected immediately with PrinterBusy
        #expect(sm.receiveOpenConn(cLow) == .replyBusy(cLow))

        // Larger WaitTime displaces c1 (c1 gets PrinterBusy)
        #expect(sm.receiveOpenConn(cHigh) == .displace(rejected: c1))

        // Finish ARB -> cHigh wins; 0 slots left -> Blocked
        let winners = sm.finishArbitration()
        #expect(winners == [cHigh])
        #expect(sm.state == .blocked)

        // Job finishes -> Waiting
        sm.jobCompleted()
        #expect(sm.state == .waiting)

        // Multi-slot spooler -> Unblocked accepts immediately without ARB
        var spooler = PAPArbitrationStateMachine(maxConcurrentJobs: 2)
        spooler.openJobSlots(2)
        #expect(spooler.receiveOpenConn(c1) == .startArbitration)
        let spoolWinners = spooler.finishArbitration()
        #expect(spoolWinners == [c1])
        #expect(spooler.state == .unblocked)
        #expect(spooler.receiveOpenConn(cLow) == .acceptImmediately(cLow))
        #expect(spooler.state == .blocked)
    }

    // MARK: - 3. PostScript DSC 2.0 Metadata & Query Responder Tests

    @Test("PostScript DSC metadata parser extracts Title, Creator, For, CreationDate, Pages (with CR and atend)")
    func testPostScriptMetadataParsing() {
        let ps = [
            "%!PS-Adobe-2.0",
            "%%Title: (Quarterly Report)",
            "%%Creator: SimpleText",
            "%%For: \"Alice\"",
            "%%CreationDate: Friday, Dec 25, 2026",
            "%%Pages: (atend)",
            "%%EndComments",
            "%%Page: 1 1",
            "showpage",
            "%%Page: 2 2",
            "showpage",
            "%%Trailer",
            "%%Pages: 2",
            "%%EOF",
        ].joined(separator: "\r")

        let meta = PostScriptMetadata.parse(Data(ps.utf8))
        #expect(meta.title == "Quarterly Report")
        #expect(meta.creator == "SimpleText")
        #expect(meta.forUser == "Alice")
        #expect(meta.creationDate == "Friday, Dec 25, 2026")
        #expect(meta.pages == 2)
        #expect(meta.isQueryJob == false)
    }

    @Test("PostScript DSC 2.0 query responder handles all standard queries and unknown <default> fallback")
    func testPostScriptDSCQueries() {
        let responder = PostScriptQueryResponder()

        let queryDoc = [
            "%!PS-Adobe-2.0 Query",
            "%%?BeginQuery: rUaSpooler",
            "false = flush",
            "%%?EndQuery: true",
            "%%?BeginPrinterQuery",
            "statusdict begin product = version = revision = end flush",
            "%%?EndPrinterQuery: Unknown",
            "%%?BeginFeatureQuery: *LanguageLevel 2",
            "languagelevel = flush",
            "%%?EndFeatureQuery: 1",
            "%%?BeginFeatureQuery: *ColorDevice",
            "%%?EndFeatureQuery: false",
            "%%?BeginFeatureQuery: *TTRasterizer",
            "%%?EndFeatureQuery: None",
            "%%?BeginFeatureQuery: *FreeVM",
            "%%?EndFeatureQuery: 0",
            "%%?BeginFeatureQuery: *Product",
            "%%?EndFeatureQuery: Unknown",
            "%%?BeginFeatureQuery: *PSVersion",
            "%%?EndFeatureQuery: Unknown",
            "%%?BeginFeatureQuery: *SomeUnknownOption",
            "%%?EndFeatureQuery: FallbackOpt",
            "%%?BeginFontQuery: Times-Roman NonExistentFont Helvetica",
            "%%?EndFontQuery: 0",
            "%%?BeginProcSetQuery: \"AppleDict md\" 71 0",
            "%%?EndProcSetQuery: 0",
            "%%?BeginCustomFutureQuery: foo bar",
            "(custom) = flush",
            "%%?EndCustomFutureQuery: CustomDefault42",
            "%%EOF",
        ].joined(separator: "\r")

        let data = Data(queryDoc.utf8)
        #expect(responder.isQueryDocument(data) == true)

        let reply = String(decoding: responder.respond(to: data), as: UTF8.self)
        let expected = [
            "false",
            "LaserWriter 16/600 PS",
            "2014.106",
            "1",
            "2",
            "true",
            "Type42",
            "8388608",
            "(LaserWriter 16/600 PS)",
            "(2014.106) 1",
            "FallbackOpt",
            "1",
            "0",
            "1",
            "*",
            "0",
            "CustomDefault42",
        ].joined(separator: "\r") + "\r"
        #expect(reply == expected)

        // FontListQuery returns all 35 fonts terminated by *\r
        let fontListQuery = Data("%!PS-Adobe-2.0 Query\r%%?BeginFontListQuery\r%%?EndFontListQuery: *\r%%EOF\r".utf8)
        let fontListReply = String(decoding: responder.respond(to: fontListQuery), as: UTF8.self)
        let fontLines = fontListReply.split(separator: "\r").map(String.init)
        #expect(fontLines.count == 36) // 35 fonts + "*"
        #expect(fontLines.first == "AvantGarde-Book")
        #expect(fontLines.contains("Times-Roman"))
        #expect(fontLines.last == "*")
    }

    @Test("LaserWriter 8.5.1 DSC queries: `*?` dynamic PPD features (`PSUtilsLib`), `STR# 1014`, and empty-arg `TEXT 1004` spooler probe")
    func testLaserWriter851DSCQueries() {
        let printerResponder = PostScriptQueryResponder(profile: .laserWriter16_600PS)

        // 1. Dynamic PPD feature queries with `*?` prefix (`PSUtilsLib.pef` `@0x10009329`)
        //    plus `PrintingLib` `STR# 1014` (`*Resolution`, `*InstalledMemory`, `*Duplex`, `ADOIsBinaryOK?`)
        let lw8Query = [
            "%!PS-Adobe-3.0 Query",
            "%%?BeginFeatureQuery: *?LanguageLevel",
            "%%?EndFeatureQuery: 1",
            "%%?BeginFeatureQuery: *?ColorDevice",
            "%%?EndFeatureQuery: false",
            "%%?BeginFeatureQuery: *?Resolution",
            "%%?EndFeatureQuery: Unknown",
            "%%?BeginFeatureQuery: *Resolution",
            "%%?EndFeatureQuery: Unknown",
            "%%?BeginFeatureQuery: *?InstalledMemory",
            "%%?EndFeatureQuery: Unknown",
            "%%?BeginFeatureQuery: *InstalledMemory",
            "%%?EndFeatureQuery: Unknown",
            "%%?BeginFeatureQuery: *?Duplex",
            "%%?EndFeatureQuery: Unknown",
            "%%?BeginFeatureQuery: *Duplex",
            "%%?EndFeatureQuery: Unknown",
            "%%?BeginFeatureQuery: *?TTRasterizer",
            "%%?EndFeatureQuery: None",
            "%%?BeginFeatureQuery: *?FreeVM",
            "%%?EndFeatureQuery: 0",
            "%%?BeginQuery: ADOIsBinaryOK?",
            "%%?EndQuery: NoADOIsBinaryOKInfo",
            "%%EOF",
        ].joined(separator: "\r")

        let lw8Data = Data(lw8Query.utf8)
        #expect(printerResponder.isQueryDocument(lw8Data) == true)
        let lw8Reply = String(decoding: printerResponder.respond(to: lw8Data), as: UTF8.self)
        let expectedLW8 = [
            "2",
            "true",
            "600dpi",
            "600dpi",
            "16Meg",
            "16Meg",
            "None",
            "None",
            "Type42",
            "8388608",
            "True",
        ].joined(separator: "\r") + "\r"
        #expect(lw8Reply == expectedLW8)

        // Verify `ADOIsBinaryOK?` reflects `supportsBinaryPostScript = false`
        let asciiOnlyResponder = PostScriptQueryResponder(
            profile: PostScriptPrinterProfile(duplex: "True", supportsBinaryPostScript: false)
        )
        let binQuery = Data("%!PS-Adobe-3.0 Query\r%%?BeginFeatureQuery: *?Duplex\r%%?EndFeatureQuery: Unknown\r%%?BeginQuery: ADOIsBinaryOK?\r%%?EndQuery: NoADOIsBinaryOKInfo\r%%EOF\r".utf8)
        #expect(String(decoding: asciiOnlyResponder.respond(to: binQuery), as: UTF8.self) == "True\rFalse\r")

        // 2. `PrintingLib` `TEXT 1004` empty-argument spooler probe (`IMASpooler` default):
        //    non-spooler virtual printer MUST return `"OK\r"`, spooler MUST return `"IMASpooler\r"`.
        let text1004 = Data([
            "%!PS-Adobe-3.0 Query",
            "%%?BeginQuery:",
            "(OK) = flush",
            "%%?EndQuery: IMASpooler",
            "%%EOF",
        ].joined(separator: "\r").utf8)
        #expect(printerResponder.isQueryDocument(text1004) == true)
        #expect(String(decoding: printerResponder.respond(to: text1004), as: UTF8.self) == "OK\r")

        let spoolerResponder = PostScriptQueryResponder(profile: PostScriptPrinterProfile(isSpooler: true))
        #expect(String(decoding: spoolerResponder.respond(to: text1004), as: UTF8.self) == "IMASpooler\r")

        // 3. LaserWriter 8.3.4 Auto Setup & pre-print DSC 3.0 queries (`ADOSpooler`, `ADORamSize`,
        //    and named `/<Font>:Yes` / `/<Font>:No` `BeginFontQuery`).
        let lw834Query = Data([
            "%!PS-Adobe-3.0 Query",
            "%%?BeginQuery: ADOSpooler",
            "0 ==",
            "%%?EndQuery: spooler",
            "%%?BeginQuery: ADORamSize",
            "statusdict /ramsize get ==",
            "%%?EndQuery: 0",
            "%%?BeginFontQuery: Times-Roman NonExistentFont Helvetica",
            "{ (/)print dup str cvs print (:)print { (Yes) }{ (No) } ifelse = } forall",
            "%%?EndFontQuery: *",
            "%%EOF",
        ].joined(separator: "\r").utf8)
        let lw834Reply = String(decoding: printerResponder.respond(to: lw834Query), as: UTF8.self)
        #expect(lw834Reply == "0\r8388608\r/Times-Roman:Yes\r/NonExistentFont:No\r/Helvetica:Yes\r*\r")
        #expect(String(decoding: spoolerResponder.respond(to: Data("%!PS-Adobe-3.0 Query\r%%?BeginQuery: ADOSpooler\r%%?EndQuery: spooler\r%%EOF\r".utf8)), as: UTF8.self) == "spooler\r")
    }

    @Test("Loopback: PAPServer answers Classic LaserWriter 8 DSC 3.0 query sent with PAP EOF=0")
    func testLoopbackDSCQueryWithoutPAPEOF() async throws {
        // Real Classic LaserWriter 8.3.4 sends `%!PS-Adobe-3.0 Query ... %%EOF\r` with PAP EOF=0
        // and immediately waits for the printer's response on the same connection.
        let hub = VirtualEthernet()
        defer { hub.closeAll() }

        let serverNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0x00, 0x00, 0x09, 0x01])
        let clientNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0x00, 0x00, 0x09, 0x02])
        defer {
            serverNode.close()
            clientNode.close()
        }

        let server = PAPServer(
            node: serverNode,
            configuration: PAPServerConfiguration(printerName: "LW834 Test", timing: Self.fastTiming)
        )
        let sls = try await server.start()
        defer { Task { await server.stop() } }

        let client = PAPClient(node: clientNode, timing: Self.fastTiming)
        _ = try await client.openConnection(to: sls)
        let query = Data("%!PS-Adobe-3.0 Query\r%%?BeginQuery: ADOSpooler\r0 ==\r%%?EndQuery: spooler\r%%EOF\r".utf8)
        // Crucial: send with eof: false (matching Classic LaserWriter 8.3.4)!
        try await client.write(query, eof: false)
        let reply = try await client.read()
        #expect(String(decoding: reply.data, as: UTF8.self) == "0\r")
        await client.close()
        await server.stop()
    }

    @Test("PAPServer discards a job larger than maxJobBytes and stays available", .timeLimit(.minutes(5)))
    func oversizeJobIsDiscarded() async throws {
        let hub = VirtualEthernet()
        defer { hub.closeAll() }
        let serverNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0x00, 0x00, 0x0A, 0x01])
        let clientNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0x00, 0x00, 0x0A, 0x02])
        defer {
            serverNode.close()
            clientNode.close()
        }
        let collector = JobCollector()
        let server = PAPServer(
            node: serverNode,
            configuration: PAPServerConfiguration(printerName: "Small", timing: Self.fastTiming, maxJobBytes: 6_000),
            onJobReceived: { collector.append($0) }
        )
        let sls = try await server.start()

        let big = PAPClient(node: clientNode, timing: Self.fastTiming)
        _ = try await big.openConnection(to: sls)
        await #expect(throws: (any Error).self) {
            for _ in 0..<10 { try await big.write(Data(repeating: 0x20, count: 4_096), eof: false) }
        }
        await big.close()

        let small = PAPClient(node: clientNode, timing: Self.fastTiming)
        _ = try await small.openConnection(to: sls)
        try await small.write(Data("%!PS-Adobe-2.0\rshowpage\r%%EOF\r".utf8), eof: true)
        await small.close()
        let deadline = ContinuousClock.now + .seconds(10)
        while collector.all.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(collector.all.count == 1)
        #expect(collector.all.allSatisfy { $0.data.count < 100 })
        await server.stop()
    }

    @Test("PrintOutputBackend wraps plain text into valid DSC 2.0 PostScript and saves .ps")
    func testPrintOutputBackendPlainTextAndSavePS() throws {
        let ps = try PrintOutputBackend.wrapPlainTextAsPostScript("Hello LaserWriter!\nLine 2", title: "Test Note")
        let meta = PostScriptMetadata.parse(ps)
        #expect(meta.title == "Test Note")
        #expect(meta.creator == "AfterTalk")
        #expect(meta.pages == 1)

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-pap-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let job = PAPReceivedJob(
            data: ps,
            metadata: meta,
            sourceAddress: AppleTalkAddress(network: 65280, node: 5, socket: 128)
        )
        let res = try PrintOutputBackend.process(job: job, mode: .savePostScript(directory: tmpDir))
        #expect(res.format == "PostScript")
        #expect(res.outputURL != nil)
        let saved = try Data(contentsOf: res.outputURL!)
        #expect(saved == ps)
    }

    @Test("Accented letters in plain text are kept, other characters become question marks")
    func plainTextKeepsAccents() throws {
        let ps = String(decoding: try PrintOutputBackend.wrapPlainTextAsPostScript("Caf\u{E9} (\u{65E5})"), as: UTF8.self)
        #expect(ps.contains(#"(Caf\351 \(?\)) show"#))
        #expect(ps.contains("/Encoding ISOLatin1Encoding 256 array copy"))
        let plain = String(decoding: try PrintOutputBackend.wrapPlainTextAsPostScript("Cafe"), as: UTF8.self)
        #expect(!plain.contains("ISOLatin1Encoding"))
    }

    // MARK: - 4. In-Process Loopback Tests over QueuedFrameDevice / AppleTalkNode

    private static var fastTiming: PAPTiming {
        PAPTiming(
            // The limits are long, because a busy Mac runner can stand still for 45 s.
            openConnRetryInterval: .seconds(2),
            printerBusyRetryInterval: .milliseconds(80),
            arbitrationDuration: .milliseconds(40),
            sendDataRetryInterval: .milliseconds(400),
            tickleInterval: .seconds(5),
            connectionTimeout: .seconds(120),
            statusTimeout: .seconds(60),
            statusRetryInterval: .milliseconds(250),
            closeTimeout: .seconds(1)
        )
    }

    @Test("Loopback: PAPClient.getStatus <-> PAPServer")
    func testLoopbackGetStatus() async throws {
        let hub = VirtualEthernet()
        defer { hub.closeAll() }

        let serverNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0x00, 0x00, 0x01, 0x01])
        let clientNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0x00, 0x00, 0x01, 0x02])
        defer {
            serverNode.close()
            clientNode.close()
        }

        let config = PAPServerConfiguration(
            printerName: "Lab LaserWriter",
            idleStatus: "status: idle; toner: full",
            timing: Self.fastTiming
        )
        let server = PAPServer(node: serverNode, configuration: config)
        let sls = try await server.start()
        defer { Task { await server.stop() } }

        // Discover via NBP first
        let found = try await clientNode.lookup(object: "=", type: PAPConstants.nbpType, zone: "*", timeout: .milliseconds(1500), interval: .milliseconds(250))
        #expect(found.count == 1)
        let firstFound = try #require(found.first)
        #expect(firstFound.object == "Lab LaserWriter")
        #expect(firstFound.socket == sls.socket)

        let client = PAPClient(node: clientNode, timing: Self.fastTiming)
        let status = try await client.getStatus(at: sls)
        #expect(status == "status: idle; toner: full")

        await server.stop()
    }

    @Test("Loopback: PAPClient.sendQuery (%!PS-Adobe-2.0 Query) <-> PAPServer DSC query round-trip")
    func testLoopbackDSCQueryRoundTrip() async throws {
        let hub = VirtualEthernet()
        defer { hub.closeAll() }

        let serverNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0x00, 0x00, 0x02, 0x01])
        let clientNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0x00, 0x00, 0x02, 0x02])
        defer {
            serverNode.close()
            clientNode.close()
        }

        let collector = JobCollector()
        let server = PAPServer(
            node: serverNode,
            configuration: PAPServerConfiguration(printerName: "QueryWriter", timing: Self.fastTiming),
            onJobReceived: { job in collector.append(job) }
        )
        let sls = try await server.start()

        let query = Data([
            "%!PS-Adobe-2.0 Query",
            "%%?BeginQuery: rUaSpooler",
            "false = flush",
            "%%?EndQuery: true",
            "%%?BeginPrinterQuery",
            "%%?EndPrinterQuery: Unknown",
            "%%?BeginFeatureQuery: *LanguageLevel 2",
            "%%?EndFeatureQuery: 1",
            "%%EOF",
        ].joined(separator: "\r").utf8)

        let client = PAPClient(node: clientNode, timing: Self.fastTiming)
        let response = try await client.sendQuery(query, to: sls)
        let replyText = String(decoding: response, as: UTF8.self)
        #expect(replyText == "false\rLaserWriter 16/600 PS\r2014.106\r1\r2\r")

        // Query jobs must NOT be delivered to print job output handler
        #expect(collector.all.isEmpty)

        await server.stop()
    }

    @Test("Mac OS 9.2.2 regression: multiple sequential EOF-delimited DSC queries on one PAP connection")
    func testLoopbackMultiQueryDSCAutoSetupSingleConnection() async throws {
        let hub = VirtualEthernet()
        defer { hub.closeAll() }

        let serverNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0x00, 0x00, 0x02, 0x11])
        let clientNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0x00, 0x00, 0x02, 0x12])
        defer {
            serverNode.close()
            clientNode.close()
        }

        let collector = JobCollector()
        let server = PAPServer(
            node: serverNode,
            configuration: PAPServerConfiguration(printerName: "LW87 MultiQuery", timing: Self.fastTiming),
            onJobReceived: { job in collector.append(job) }
        )
        let sls = try await server.start()

        // Mac OS 9.2.2 LaserWriter 8.7 Auto Setup sends multiple sequential EOF-delimited DSC
        // queries over a single PAP connection (starting with RBIUAMListQuery) and expects the
        // server to keep pulling via SendData rather than closing the connection after Query #1.
        let client = PAPClient(node: clientNode, timing: Self.fastTiming)
        _ = try await client.openConnection(to: sls)

        func readUntilEOF() async throws -> Data {
            var buf = Data()
            while true {
                let res = try await client.read()
                buf.append(res.data)
                if res.eof { break }
            }
            return buf
        }

        let query1 = Data("%!PS-Adobe-3.0 Query\r%%?BeginQuery: RBIUAMListQuery\r(*)= flush\r%%?EndQuery: *\r%%EOF\r".utf8)
        try await client.write(query1, eof: true)
        let reply1 = try await readUntilEOF()
        #expect(String(decoding: reply1, as: UTF8.self) == "*\r")

        let query2 = Data("%!PS-Adobe-3.0 Query\r%%?BeginQuery: rUaSpooler\rfalse = flush\r%%?EndQuery: true\r%%EOF\r".utf8)
        try await client.write(query2, eof: true)
        let reply2 = try await readUntilEOF()
        #expect(String(decoding: reply2, as: UTF8.self) == "false\r")

        let query3 = Data("%!PS-Adobe-3.0 Query\r%%?BeginFeatureQuery: *ColorDevice\r%%?EndFeatureQuery: false\r%%EOF\r".utf8)
        try await client.write(query3, eof: true)
        let reply3 = try await readUntilEOF()
        #expect(String(decoding: reply3, as: UTF8.self) == "true\r")

        await client.close()
        #expect(collector.all.isEmpty)
        await server.stop()
    }

    @Test("Stopping the server finishes a job the Mac was told is printed", .timeLimit(.minutes(5)))
    func stopFinishesAcceptedJob() async throws {
        let hub = VirtualEthernet()
        defer { hub.closeAll() }
        let serverNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0x00, 0x00, 0x03, 0x05])
        let clientNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0x00, 0x00, 0x03, 0x06])
        defer {
            serverNode.close()
            clientNode.close()
        }
        let collector = JobCollector()
        let server = PAPServer(
            node: serverNode,
            configuration: PAPServerConfiguration(printerName: "Slow LW", timing: Self.fastTiming),
            onJobReceived: { job in
                // Saving takes a moment, and would fail if it were cancelled.
                guard (try? await Task.sleep(for: .milliseconds(500))) != nil else { return }
                collector.append(job)
            }
        )
        let sls = try await server.start()
        let document = Data("%!PS-Adobe-2.0\n%%EndComments\nshowpage\n%%EOF\n".utf8)
        try await PAPClient(node: clientNode, timing: Self.fastTiming).sendJob(document, to: sls)

        await server.stop()
        #expect(collector.all.map(\.data) == [document])
    }

    @Test("Loopback: Multi-quantum (16 KB) PostScript print job byte-for-byte integrity and DSC metadata")
    func testLoopbackMultiQuantumPrintJob() async throws {
        let hub = VirtualEthernet()
        defer { hub.closeAll() }

        let serverNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0x00, 0x00, 0x03, 0x01])
        let clientNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0x00, 0x00, 0x03, 0x02])
        defer {
            serverNode.close()
            clientNode.close()
        }

        let collector = JobCollector()
        let server = PAPServer(
            node: serverNode,
            configuration: PAPServerConfiguration(printerName: "BigJob LW", timing: Self.fastTiming),
            onJobReceived: { job in collector.append(job) }
        )
        let sls = try await server.start()

        // Build > 16 KB PostScript document (> 4 flow quanta of 4096B each)
        var body = """
        %!PS-Adobe-2.0
        %%Title: (16KB Multi-Quantum Test)
        %%Creator: AfterTalk Test Suite
        %%For: Eric
        %%Pages: 1
        %%EndComments
        %%Page: 1 1
        /Courier findfont 10 scalefont setfont

        """
        for i in 0..<320 {
            body += "72 \(700 - (i % 50) * 12) moveto (Line \(i) — The quick brown fox jumps over the lazy dog 0123456789) show\n"
        }
        body += "showpage\n%%Trailer\n%%EOF\n"
        let psData = Data(body.utf8)
        #expect(psData.count > 16_384)

        let client = PAPClient(node: clientNode, timing: Self.fastTiming)
        try await client.sendJob(psData, to: sls)

        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline && collector.all.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }

        let jobs = collector.all
        #expect(jobs.count == 1)
        let job = try #require(jobs.first)
        #expect(job.data == psData)
        #expect(job.metadata.title == "16KB Multi-Quantum Test")
        #expect(job.metadata.creator == "AfterTalk Test Suite")
        #expect(job.metadata.forUser == "Eric")
        #expect(job.metadata.pages == 1)

        await server.stop()
    }

    @Test("Cross-zone routed PAP: Net 100 (Engineering) discovers and prints to LaserWriter on Net 200 (PrintRoom)")
    func testCrossZoneRoutedPAP() async throws {
        let router = SimulatedAppleTalkRouter()
        let (devA, devB) = router.makeDevices()
        defer { router.close() }

        let clientIO = LocalAppleTalkService(device: devA, mac: [0x02, 0x00, 0x10, 0x00, 0x00, 0x10])
        let serverIO = LocalAppleTalkService(device: devB, mac: [0x02, 0x00, 0x20, 0x00, 0x00, 0x20])

        let collector = JobCollector()
        let server = PAPServer(
            io: serverIO,
            interface: "linkB",
            ownsIO: false,
            configuration: PAPServerConfiguration(
                printerName: "Remote LaserWriter",
                zone: "*",
                idleStatus: "status: idle in PrintRoom",
                timing: Self.fastTiming
            ),
            onJobReceived: { job in collector.append(job) }
        )

        // Server on Link B (Net 200) acquires Phase 2 address via GetNetInfo and registers in zone PrintRoom
        let serverSLS = try await server.start()
        #expect(serverSLS.network == router.netB)
        #expect(serverSLS.node != router.routerNode)

        // Client on Link A (Net 100) acquires Phase 2 address via GetNetInfo in zone Engineering
        let replySocket: UInt8 = 0x22
        let (clientAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "linkA",
            io: clientIO,
            replySocket: replySocket,
            fetchZoneList: false,
            probeTimeout: .seconds(5)
        )
        #expect(clientAddr.network == router.netA)
        #expect(clientAddr.node != router.routerNode)
        #expect(discovery.myZone == router.zoneA)
        #expect(discovery.router?.address == AppleTalkAddress(network: router.netA, node: router.routerNode, socket: 0))

        // Client sends NBP BrRq for LaserWriter in remote zone "PrintRoom"
        let printers = try await AppleTalkZoneDiscovery.nbpLookup(
            io: clientIO,
            localAddress: clientAddr,
            replySocket: replySocket,
            router: discovery.router,
            object: "=",
            type: PAPConstants.nbpType,
            zone: router.zoneB,
            timeout: .seconds(6),
            retryInterval: .milliseconds(250)
        )
        #expect(printers.count == 1)
        let firstPrinter = try #require(printers.first)
        #expect(firstPrinter.object == "Remote LaserWriter")
        #expect(firstPrinter.network == router.netB)
        #expect(firstPrinter.socket == serverSLS.socket)

        let discoveredSLS = AppleTalkAddress(
            network: firstPrinter.network,
            node: firstPrinter.node,
            socket: firstPrinter.socket
        )

        // Query live PAP status across the router
        let client = PAPClient(io: clientIO, localSocket: replySocket, timing: Self.fastTiming)
        let status = try await client.getStatus(at: discoveredSLS)
        #expect(status == "status: idle in PrintRoom")

        // Print a PostScript job across Net 100 -> Router -> Net 200
        let psJob = Data("""
        %!PS-Adobe-2.0
        %%Title: (Cross-Zone Print Job)
        %%Creator: Engineering Mac
        %%Pages: 1
        %%EndComments
        %%Page: 1 1
        showpage
        %%EOF
        """.utf8)
        try await client.sendJob(psJob, to: discoveredSLS)

        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline && collector.all.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }

        let jobs = collector.all
        #expect(jobs.count == 1)
        let job = try #require(jobs.first)
        #expect(job.data == psJob)
        #expect(job.metadata.title == "Cross-Zone Print Job")
        #expect(job.sourceAddress.network == router.netA)

        await server.stop()
    }

    #if !os(WASI)
    @Test("PAPServer and PAPClient discover, query status, and print end-to-end over LToUDP")
    func papServerEndToEndOverLToUDP() async throws {
        let bus = LToUDPPacketBus()
        let serverIO = LToUDPService(
            isServerNode: true,
            preferredNode: 200,
            senderID: 0x1111_0200,
            probeCount: 2,
            probeInterval: .milliseconds(5),
            bus: bus
        )
        let clientIO = LToUDPService(
            isServerNode: false,
            preferredNode: 42,
            senderID: 0x1111_0042,
            probeCount: 2,
            probeInterval: .milliseconds(5),
            bus: bus
        )

        let collector = JobCollector()
        let server = PAPServer(
            io: serverIO,
            interface: LToUDPConstants.interfaceString(),
            ownsIO: true,
            configuration: PAPServerConfiguration(
                printerName: "LToUDP LaserWriter",
                idleStatus: "status: idle on LToUDP",
                slsSocket: 140,
                timing: Self.fastTiming
            ),
            onJobReceived: { job in
                collector.append(job)
            }
        )
        let serverSLS = try await server.start()
        #expect(serverSLS.node == 200)
        #expect(serverSLS.socket == 140)

        try await clientIO.open(interface: LToUDPConstants.interfaceString(), promiscuous: true)
        defer { Task { await clientIO.close() } }

        let replySocket: UInt8 = 210
        let (clientAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: LToUDPConstants.interfaceString(),
            io: clientIO,
            replySocket: replySocket,
            fetchZoneList: false,
            probeTimeout: .milliseconds(60)
        )
        #expect(clientAddr.node == 42)

        let printers = try await AppleTalkZoneDiscovery.nbpLookup(
            io: clientIO,
            localAddress: clientAddr,
            replySocket: replySocket,
            router: discovery.router,
            object: "=",
            type: PAPConstants.nbpType,
            zone: "*",
            timeout: .milliseconds(2500),
            retryInterval: .milliseconds(250)
        )
        #expect(printers.count == 1)
        let firstPrinter = try #require(printers.first)
        #expect(firstPrinter.object == "LToUDP LaserWriter")
        #expect(firstPrinter.node == 200)
        #expect(firstPrinter.socket == 140)

        let discoveredSLS = AppleTalkAddress(
            network: firstPrinter.network,
            node: firstPrinter.node,
            socket: firstPrinter.socket
        )
        let client = PAPClient(io: clientIO, localSocket: replySocket, timing: Self.fastTiming)
        let status = try await client.getStatus(at: discoveredSLS)
        #expect(status == "status: idle on LToUDP")

        let psJob = Data("""
        %!PS-Adobe-2.0
        %%Title: (LToUDP Test Page)
        %%Creator: Mini vMac
        %%Pages: 1
        %%EndComments
        %%Page: 1 1
        showpage
        %%EOF
        """.utf8)
        try await client.sendJob(psJob, to: discoveredSLS)

        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline && collector.all.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }

        let jobs = collector.all
        #expect(jobs.count == 1)
        let job = try #require(jobs.first)
        #expect(job.data == psJob)
        #expect(job.metadata.title == "LToUDP Test Page")
        #expect(job.sourceAddress.node == 42)

        await server.stop()
        await clientIO.close()
    }

    @Test("PAPServer and PAPClient discover (NBP BrRq -> FwdReq), query status, and print end-to-end over AURP", arguments: ["*", "AfterTalk"])
    func papServerEndToEndOverAURP(zone: String) async throws {
        let (linkClient, linkServer) = AURPLoopbackWireLink.makePair()

        // Server side exports virtual net 0xFE01 in zone "AfterTalk"
        let serverAURP = AURPTunnelService(
            peerHost: "10.0.0.1",
            localNetwork: 0xFE01,
            localNode: 20,
            exportedRoutes: [
                AURPRouteTuple(rangeStart: 0xFE01, rangeEnd: 0xFE01, isExtended: true, distance: 1)
            ],
            exportedZones: [0xFE01: ["AfterTalk"]],
            handshakeTimeout: .seconds(5),
            tickleInterval: .seconds(60),
            link: linkServer
        )
        try await serverAURP.startListenerOnly()

        let collector = JobCollector()
        let server = PAPServer(
            io: serverAURP,
            interface: "aurp://10.0.0.1:387",
            ownsIO: false,
            configuration: PAPServerConfiguration(
                printerName: "AURP LaserWriter",
                zone: zone,
                idleStatus: "status: idle over AURP",
                slsSocket: 145,
                timing: Self.fastTiming
            ),
            onJobReceived: { job in
                collector.append(job)
            }
        )
        let serverSLS = try await server.start()
        #expect(serverSLS.network == 0xFE01)
        #expect(serverSLS.node == 20)
        #expect(serverSLS.socket == 145)

        // Remote Classic Mac / AURP client opens tunnel and discovers "AfterTalk" zone
        let clientAURP = AURPTunnelService(
            peerHost: "10.0.0.2",
            localNetwork: 0x0200,
            localNode: 55,
            exportedRoutes: [
                AURPRouteTuple(rangeStart: 0x0200, rangeEnd: 0x0200, isExtended: true, distance: 1)
            ],
            exportedZones: [0x0200: ["RemoteOffice"]],
            handshakeTimeout: .seconds(5),
            tickleInterval: .seconds(60),
            link: linkClient
        )
        try await clientAURP.open(interface: "aurp://10.0.0.2:387", promiscuous: true)

        let replySocket: UInt8 = 215
        let (clientAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "aurp://10.0.0.2:387",
            io: clientAURP,
            replySocket: replySocket,
            fetchZoneList: true,
            probeTimeout: .seconds(2),
            queryTimeout: .seconds(2)
        )
        #expect(clientAddr.network == 0x0200)
        #expect(discovery.zones.contains("AfterTalk"))

        // Remote client sends NBP BrRq -> AURP FwdReq -> PAPServer answers with LkUp-Reply!
        let printers = try await AppleTalkZoneDiscovery.nbpLookup(
            io: clientAURP,
            localAddress: clientAddr,
            replySocket: replySocket,
            router: discovery.router,
            object: "=",
            type: PAPConstants.nbpType,
            zone: "AfterTalk",
            timeout: .milliseconds(2500),
            retryInterval: .milliseconds(250)
        )
        #expect(printers.count == 1)
        let firstPrinter = try #require(printers.first)
        #expect(firstPrinter.object == "AURP LaserWriter")
        #expect(firstPrinter.network == 0xFE01)
        #expect(firstPrinter.node == 20)
        #expect(firstPrinter.socket == 145)

        let discoveredSLS = AppleTalkAddress(
            network: firstPrinter.network,
            node: firstPrinter.node,
            socket: firstPrinter.socket
        )
        let client = PAPClient(io: clientAURP, localSocket: replySocket, timing: Self.fastTiming)
        let status = try await client.getStatus(at: discoveredSLS)
        #expect(status == "status: idle over AURP")

        let psJob = Data("""
        %!PS-Adobe-2.0
        %%Title: (GlobalTalk Print Job)
        %%Creator: Macintosh SE/30
        %%Pages: 1
        %%EndComments
        %%Page: 1 1
        showpage
        %%EOF
        """.utf8)
        try await client.sendJob(psJob, to: discoveredSLS)

        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline && collector.all.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }

        let jobs = collector.all
        #expect(jobs.count == 1)
        let job = try #require(jobs.first)
        #expect(job.data == psJob)
        #expect(job.metadata.title == "GlobalTalk Print Job")
        #expect(job.sourceAddress.network == 0x0200)
        #expect(job.sourceAddress.node == 55)

        await server.stop()
        await serverAURP.close()
        await clientAURP.close()
    }

    @Test("PrintOutputBackend async wrappers execute off Swift's cooperative pool")
    func testPrintOutputBackendAsyncWrappersOffloadFromCooperativePool() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-pap-async-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let inputTxt = tmpDir.appendingPathComponent("hello.txt")
        try Data("Hello from strict cooperative pool test\n".utf8).write(to: inputTxt)

        let prepared = try await PrintOutputBackend.prepareJobAsync(from: inputTxt, for: .laserWriter)
        #expect(!prepared.isEmpty)

        let processed = try await PrintOutputBackend.processAsync(
            data: prepared,
            title: "StrictPoolJob",
            mode: .savePostScript(directory: tmpDir)
        )
        #expect(processed.outputURL != nil)

        // Ensure listCUPSPrintersAsync completes cleanly off-pool without blocking cooperative threads.
        _ = await PrintOutputBackend.listCUPSPrintersAsync()
    }

    @Test("PAPServer replays OpenConnReply(NoError) for retransmitted OpenConn after transitioning to blocked")
    func testDuplicateOpenConnReplaysAcceptedReplyInsteadOfBusy() async throws {
        let hub = VirtualEthernet()
        defer { hub.closeAll() }

        let serverNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0x00, 0x00, 0x09, 0x01])
        let clientNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0x00, 0x00, 0x09, 0x02])
        defer {
            serverNode.close()
            clientNode.close()
        }

        let server = PAPServer(
            node: serverNode,
            configuration: PAPServerConfiguration(printerName: "LW Idempotent", maxConcurrentJobs: 1, timing: Self.fastTiming)
        )
        let sls = try await server.start()
        defer { Task { await server.stop() } }

        let rawSock = try await clientNode.openSocket()
        defer { Task { await rawSock.close() } }

        let connID: UInt8 = 0x5A
        let open1 = PAPWire.buildOpenConn(
            transactionID: 101,
            connID: connID,
            workstationSocket: rawSock.number,
            flowQuantum: 8,
            waitTime: 0
        )
        try await rawSock.sendDDP(
            destination: sls,
            sourceSocket: rawSock.number,
            protocolType: PAPConstants.ddpProtocolType,
            payload: open1
        )

        func awaitOpenReply(tid: UInt16) async throws -> PAPOpenConnReply {
            let deadline = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < deadline {
                if let dgram = try await rawSock.readDDP() {
                    if dgram.protocolType == PAPConstants.ddpProtocolType,
                       let hdr = ATPHeader(data: dgram.payload),
                       hdr.transactionID == tid,
                       hdr.connID == connID,
                       let reply = PAPWire.parseOpenConnReply(hdr) {
                        return reply
                    }
                } else {
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
            throw PAPError.openTimedOut
        }

        let firstReply = try await awaitOpenReply(tid: 101)
        #expect(firstReply.result == .noError)
        #expect(firstReply.serverSocket != 0)
        // Server's single job slot is now occupied (`.blocked`).
        #expect(await server.serverState == .blocked)

        // Retransmit OpenConn for the SAME `(requester, workstationSocket, connID)` (e.g. client retry race).
        let openDup = PAPWire.buildOpenConn(
            transactionID: 102,
            connID: connID,
            workstationSocket: rawSock.number,
            flowQuantum: 8,
            waitTime: 0
        )
        try await rawSock.sendDDP(
            destination: sls,
            sourceSocket: rawSock.number,
            protocolType: PAPConstants.ddpProtocolType,
            payload: openDup
        )
        let dupReply = try await awaitOpenReply(tid: 102)
        #expect(dupReply.result == .noError)
        #expect(dupReply.serverSocket == firstReply.serverSocket)

        // Meanwhile, a DIFFERENT `connID` from another job must still receive `.printerBusy`.
        let otherConn = PAPWire.buildOpenConn(
            transactionID: 103,
            connID: 0x5B,
            workstationSocket: rawSock.number,
            flowQuantum: 8,
            waitTime: 0
        )
        try await rawSock.sendDDP(
            destination: sls,
            sourceSocket: rawSock.number,
            protocolType: PAPConstants.ddpProtocolType,
            payload: otherConn
        )
        let deadline = ContinuousClock.now + .seconds(2)
        var otherReply: PAPOpenConnReply?
        while ContinuousClock.now < deadline {
            if let dgram = try await rawSock.readDDP() {
                if dgram.protocolType == PAPConstants.ddpProtocolType,
                   let hdr = ATPHeader(data: dgram.payload),
                   hdr.transactionID == 103,
                   hdr.connID == 0x5B,
                   let reply = PAPWire.parseOpenConnReply(hdr) {
                    otherReply = reply
                    break
                }
            } else {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        #expect(otherReply?.result == .printerBusy)
    }
    #endif
}
