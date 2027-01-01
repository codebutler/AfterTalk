// TimeServerTests.swift
// TimeServerTests
//
// Unit and loopback end-to-end tests for TimeLord (AppleTalk ATP) and
// SNTP/NTPv3+v4 (RFC 4330 UDP) network time servers.

import Foundation
import Testing
import AppleTalkCore
import TimeServer
import NIOCore
import NIOPosix

// MARK: - 1. TimeLord Wire Protocol & Mac Epoch Tests

@Suite("TimeLord Wire & Epoch Tests")
struct TimeLordWireTests {

    @Test("Unix 1970 <-> Classic Mac 1904 epoch conversion (GMT)")
    func testMacEpochGMT() {
        // 1970-01-01 00:00:00 UTC -> 0x7C25B080 (2,082,844,800)
        let unixEpoch = Date(timeIntervalSince1970: 0)
        let macAt1970 = TimeLordEpoch.macSeconds(from: unixEpoch, mode: .gmt)
        #expect(macAt1970 == 0x7C25_B080)
        #expect(macAt1970 == 2_082_844_800)
        #expect(TimeLordEpoch.date(fromMacSeconds: macAt1970, mode: .gmt) == unixEpoch)

        // 2026-01-01 00:00:00 UTC (Unix 1767225600)
        let date2026 = Date(timeIntervalSince1970: 1_767_225_600)
        let mac2026 = TimeLordEpoch.macSeconds(from: date2026, mode: .gmt)
        #expect(mac2026 == UInt32(1_767_225_600 + 2_082_844_800))
        #expect(TimeLordEpoch.date(fromMacSeconds: mac2026, mode: .gmt) == date2026)
    }

    @Test("TimeLord GMT vs Local timezone offset calculation")
    func testMacEpochLocalVsGMT() throws {
        let utcMinus5 = try #require(TimeZone(secondsFromGMT: -5 * 3600))
        let utcPlus2 = try #require(TimeZone(secondsFromGMT: 2 * 3600))
        let instant = Date(timeIntervalSince1970: 1_767_225_600) // 2026-01-01 00:00:00 UTC

        let gmtSec = TimeLordEpoch.macSeconds(from: instant, mode: .gmt, timeZone: utcMinus5)
        let estSec = TimeLordEpoch.macSeconds(from: instant, mode: .local, timeZone: utcMinus5)
        let cestSec = TimeLordEpoch.macSeconds(from: instant, mode: .local, timeZone: utcPlus2)

        #expect(Int64(estSec) - Int64(gmtSec) == -5 * 3600)
        #expect(Int64(cestSec) - Int64(gmtSec) == 2 * 3600)

        // Roundtrip back to UTC Date with matching timezone
        #expect(TimeLordEpoch.date(fromMacSeconds: estSec, mode: .local, timeZone: utcMinus5) == instant)
        #expect(TimeLordEpoch.date(fromMacSeconds: cestSec, mode: .local, timeZone: utcPlus2) == instant)
    }

    @Test("TimeLord ATP request and response exact wire layout (Netatalk timelord.c)")
    func testTimeLordATPEncoding() throws {
        // Minimal TL_GETTIME request (ALO, TID 0x1234, userBytes = 0x00000000)
        let rawReq = TimeLordRequest.buildGetTimeATPRequest(transactionID: 0x1234, xo: false)
        #expect(rawReq.count == 8)
        #expect(rawReq[0] == 0x40) // TReq, ALO, no EOM
        #expect(rawReq[1] == 0x01) // bitmap bit 0
        #expect(rawReq[2] == 0x12)
        #expect(rawReq[3] == 0x34)
        #expect(Array(rawReq[4..<8]) == [0x00, 0x00, 0x00, 0x00]) // TL_GETTIME = 0

        let parsedATP = try #require(ATPHeader(data: rawReq))
        #expect(parsedATP.isRequest)
        #expect(!parsedATP.isExactlyOnce)
        #expect(parsedATP.transactionID == 0x1234)
        let req = TimeLordRequest.parse(atpHeader: parsedATP)
        #expect(req.command == TimeLordConstants.commandGetTime)
        #expect(req.clientName == nil)

        // Tardis extended request with boot flag, client time, and machine name
        let tardisReqData = TimeLordRequest.buildGetTimeATPRequest(
            transactionID: 0x5678,
            xo: true,
            atBoot: true,
            clientMacTime: 0x1122_3344,
            clientName: "Quadra 800"
        )
        let tardisATP = try #require(ATPHeader(data: tardisReqData))
        #expect(tardisATP.control == 0x60) // TReq | XO (never EOM!)
        let tardisReq = TimeLordRequest.parse(atpHeader: tardisATP)
        #expect(tardisReq.command == TimeLordConstants.commandGetTime)
        #expect(tardisReq.context == .atBoot)
        #expect(tardisReq.clientMacTime == 0x1122_3344)
        #expect(tardisReq.clientName == "Quadra 800")

        // TL_OK response: 8-byte ATP header (userBytes = 12) + 4-byte BE Mac timestamp
        let macTime: UInt32 = 0xE579_8E80
        let okData = TimeLordResponse.ok(macTimestamp: macTime).encodeATPResponse(transactionID: 0x5678)
        #expect(okData.count == 12)
        #expect(okData[0] == 0x90) // TResp | EOM
        #expect(okData[1] == 0x00) // seq 0
        #expect(okData[2] == 0x56)
        #expect(okData[3] == 0x78)
        #expect(Array(okData[4..<8]) == [0x00, 0x00, 0x00, 0x0C]) // TL_OK = 12
        #expect(Array(okData[8..<12]) == [0xE5, 0x79, 0x8E, 0x80])

        let okATP = try #require(ATPHeader(data: okData))
        #expect(TimeLordResponse.parse(atpHeader: okATP) == .ok(macTimestamp: macTime))

        // TL_BAD response: userBytes = 10 + Pascal length + "Bad request!\0"
        let badData = TimeLordResponse.bad(message: TimeLordConstants.badRequestMessage)
            .encodeATPResponse(transactionID: 0x0007)
        #expect(badData.count == 8 + 1 + 12 + 1)
        #expect(Array(badData[4..<8]) == [0x00, 0x00, 0x00, 0x0A]) // TL_BAD = 10
        #expect(badData[8] == 12)
        #expect(badData.last == 0x00)

        let badATP = try #require(ATPHeader(data: badData))
        #expect(TimeLordResponse.parse(atpHeader: badATP) == .bad(message: "Bad request!"))

        // Verify tardis 1.6 context bytes: 0x00=Boot ("Boot"), 0x01=Chooser ("Chsr"), 0x02=Periodic ("Prdc")
        #expect(TimeLordRequestContext(wireByte: 0x00) == .atBoot)
        #expect(TimeLordRequestContext.atBoot.wireByte == 0x00)
        #expect(TimeLordRequestContext.atBoot.timelordTag == "Boot")

        #expect(TimeLordRequestContext(wireByte: 0x01) == .inChooser)
        #expect(TimeLordRequestContext.inChooser.wireByte == 0x01)
        #expect(TimeLordRequestContext.inChooser.timelordTag == "Chsr")

        #expect(TimeLordRequestContext(wireByte: 0x02) == .periodic)
        #expect(TimeLordRequestContext.periodic.wireByte == 0x02)
        #expect(TimeLordRequestContext.periodic.timelordTag == "Prdc")
        #expect(TimeLordRequestContext.periodic.rawValue == "periodic")

        // Unknown non-zero context byte falls back to `.inChooser`
        #expect(TimeLordRequestContext(wireByte: 0x7F) == .inChooser)

        let periodicReqData = TimeLordRequest.buildGetTimeATPRequest(
            transactionID: 0x5679,
            xo: true,
            context: .periodic,
            clientMacTime: 0x2233_4455,
            clientName: "Power Mac 7100"
        )
        #expect(periodicReqData[8] == 0x02) // tardis 1.6 `NETW 128 @ 0x0268` periodic context byte
        let periodicATP = try #require(ATPHeader(data: periodicReqData))
        let periodicReq = TimeLordRequest.parse(atpHeader: periodicATP)
        #expect(periodicReq.command == TimeLordConstants.commandGetTime)
        #expect(periodicReq.context == .periodic)
        #expect(periodicReq.clientMacTime == 0x2233_4455)
        #expect(periodicReq.clientName == "Power Mac 7100")

        // Verify ATP CI bits 2..0 TRel timeout decoding per Inside AppleTalk Ch. 9 p. 9-15
        let expectedTimeouts: [(UInt8, Int)] = [
            (0b000, 30), (0b001, 60), (0b010, 120),
            (0b011, 240), (0b100, 480), (0b111, 30),
        ]
        for (bits, expected) in expectedTimeouts {
            let hdr = ATPHeader(
                control: ATPPacketBuilder.requestControlByte(exactlyOnce: true) | bits,
                bitmapOrSeq: 0x01,
                transactionID: 1,
                userBytes: 0
            )
            #expect(hdr.releaseTimeout.seconds == expected)
        }
    }
}

// MARK: - 2. RFC 4330 SNTP / NTPv3+v4 Wire Protocol Tests

@Suite("SNTP / NTPv3+v4 Wire Tests")
struct SNTPWireTests {

    @Test("NTP 1900 epoch & fractional seconds conversion")
    func testNTPTimestampConversion() {
        // 1970-01-01 00:00:00.000 UTC -> 2,208,988,800.0
        let ts1970 = NTPTimestamp(date: Date(timeIntervalSince1970: 0))
        #expect(ts1970.seconds == 2_208_988_800)
        #expect(ts1970.fraction == 0)
        #expect(ts1970.date.timeIntervalSince1970 == 0)

        // Exact half-second (0.5 -> 0x80000000) and quarter-second (0.25 -> 0x40000000)
        let tsHalf = NTPTimestamp(date: Date(timeIntervalSince1970: 1_767_225_600.5))
        #expect(tsHalf.seconds == UInt32(1_767_225_600 + 2_208_988_800))
        #expect(tsHalf.fraction == 0x8000_0000)
        #expect(abs(tsHalf.date.timeIntervalSince1970 - 1_767_225_600.5) < 1e-6)

        let tsQuarter = NTPTimestamp(date: Date(timeIntervalSince1970: 1_767_225_600.25))
        #expect(tsQuarter.fraction == 0x4000_0000)
        #expect(abs(tsQuarter.date.timeIntervalSince1970 - 1_767_225_600.25) < 1e-6)
    }

    @Test("SNTPv3 and SNTPv4 packet roundtrip and RFC 4330 server reply generation")
    func testSNTPPacketAndReply() throws {
        let clientSend = Date(timeIntervalSince1970: 1_767_225_600.125)
        let serverRecv = Date(timeIntervalSince1970: 1_767_225_601.250)
        let serverXmit = Date(timeIntervalSince1970: 1_767_225_601.500)

        for version: UInt8 in [3, 4] {
            let clientReq = SNTPPacket.makeClientRequest(version: version, poll: 6, transmitTime: clientSend)
            let rawReq = clientReq.encode()
            #expect(rawReq.count == 48)
            #expect(rawReq[0] == ((0 << 6) | (version << 3) | 3)) // LI=0, VN=version, Mode=3

            let parsedReq = try #require(SNTPPacket.parse(rawReq))
            #expect(parsedReq == clientReq)

            let reply = try #require(
                SNTPPacket.makeServerReply(
                    to: parsedReq,
                    receiveTime: serverRecv,
                    transmitTime: serverXmit
                )
            )
            let rawReply = reply.encode()
            #expect(rawReply.count == 48)

            let parsedReply = try #require(SNTPPacket.parse(rawReply))
            #expect(parsedReply.leapIndicator == 0)
            #expect(parsedReply.version == version)
            #expect(parsedReply.mode == SNTPConstants.modeServer)
            #expect(parsedReply.stratum == SNTPConstants.defaultStratum)
            #expect(parsedReply.poll == 6)
            #expect(parsedReply.precision == SNTPConstants.defaultPrecision)
            #expect(parsedReply.referenceID == SNTPConstants.referenceIDLocal) // "LOCL"
            // RFC 4330 §6 / RFC 5905 §8: Originate Timestamp MUST echo client's Transmit Timestamp verbatim
            #expect(parsedReply.originateTimestamp == clientReq.transmitTimestamp)
            #expect(parsedReply.receiveTimestamp == NTPTimestamp(date: serverRecv))
            #expect(parsedReply.transmitTimestamp == NTPTimestamp(date: serverXmit))
            #expect(parsedReply.referenceTimestamp == NTPTimestamp(date: serverRecv))
        }
    }

    @Test("SNTP parser & reply builder reject truncated packets, non-client modes, and invalid versions")
    func testSNTPValidation() {
        #expect(SNTPPacket.parse(Data(repeating: 0, count: 47)) == nil)

        // Server mode (4) must not receive a reply
        let serverPkt = SNTPPacket(version: 4, mode: SNTPConstants.modeServer)
        #expect(SNTPPacket.makeServerReply(to: serverPkt, receiveTime: Date(), transmitTime: Date()) == nil)

        // Control mode (6) must not receive a reply
        let ctrlPkt = SNTPPacket(version: 4, mode: 6)
        #expect(SNTPPacket.makeServerReply(to: ctrlPkt, receiveTime: Date(), transmitTime: Date()) == nil)

        // Invalid version 0 or 5 must not receive a reply
        let v0 = SNTPPacket(version: 0, mode: SNTPConstants.modeClient)
        #expect(SNTPPacket.makeServerReply(to: v0, receiveTime: Date(), transmitTime: Date()) == nil)
        let v5 = SNTPPacket(version: 5, mode: SNTPConstants.modeClient)
        #expect(SNTPPacket.makeServerReply(to: v5, receiveTime: Date(), transmitTime: Date()) == nil)
    }
}

// MARK: - 3. TimeLord End-to-End Virtual AppleTalk Tests

@Suite("TimeLord Server End-to-End Tests")
struct TimeLordServerTests {

    @Test("TimeLordServerConfiguration defaults to .local time mode matching Timelord 1.4 & tardis 1.6")
    func testTimeLordDefaultLocalTimeMode() async throws {
        let defaultConfig = TimeLordServerConfiguration()
        #expect(defaultConfig.timeZoneMode == .local)

        let fixedNow = Date(timeIntervalSince1970: 1_767_225_600) // 2026-01-01 00:00:00 UTC
        let utcPlus9 = try #require(TimeZone(secondsFromGMT: 9 * 3600))
        let expectedLocalMac = TimeLordEpoch.macSeconds(from: fixedNow, mode: .local, timeZone: utcPlus9)
        let gmtMac = TimeLordEpoch.macSeconds(from: fixedNow, mode: .gmt, timeZone: utcPlus9)
        #expect(expectedLocalMac != gmtMac)

        let bus = LToUDPPacketBus()
        let serverIO = LToUDPService(isServerNode: true, preferredNode: 205, probeCount: 1, probeInterval: .milliseconds(5), bus: bus)
        let clientIO = LToUDPService(isServerNode: false, preferredNode: 43, probeCount: 1, probeInterval: .milliseconds(5), bus: bus)

        // Rely on default `timeZoneMode` (do NOT pass it explicitly) to verify `.local` default.
        let server = TimeLordServer(
            io: serverIO,
            interface: "ltoudp://timelord-default-local",
            ownsIO: true,
            configuration: TimeLordServerConfiguration(serverName: "DefaultLocalTL", socket: 205),
            clock: { fixedNow },
            timeZone: utcPlus9
        )
        let serverAddr = try await server.start()
        try await clientIO.open(interface: "ltoudp://timelord-default-local", promiscuous: true)
        let clientAddr = AppleTalkAddress(network: serverAddr.network, node: 43, socket: 0x34)
        try await clientIO.setLocalAddress(network: clientAddr.network, node: clientAddr.node)

        defer {
            Task {
                await server.stop()
                await clientIO.close()
            }
        }

        // Send a tardis 1.6 periodic (0x02 / "Prdc") request and verify local timestamp + recorded context.
        let periodicPayload = TimeLordRequest.buildGetTimeATPRequest(
            transactionID: 777,
            xo: true,
            context: .periodic,
            clientMacTime: expectedLocalMac &- 120,
            clientName: "Macintosh IIci"
        )
        try await clientIO.sendDDP(
            destination: serverAddr,
            sourceSocket: clientAddr.socket,
            protocolType: DDPConstants.protocolATP,
            payload: periodicPayload
        )
        let reply = try await readNextATPResponse(from: clientIO, socket: clientAddr.socket, tid: 777)
        #expect(TimeLordResponse.parse(atpHeader: reply) == .ok(macTimestamp: expectedLocalMac))

        let snap = await server.snapshot()
        #expect(snap.timeZoneMode == .local)
        #expect(snap.recentSyncs.first?.context == .periodic)
        #expect(snap.recentSyncs.first?.clientName == "Macintosh IIci")
        #expect(snap.recentSyncs.first?.servedMacTime == expectedLocalMac)
    }

    @Test("NBP discovery, ALO/XO TL_GETTIME, XO dedup + TRel, and invalid command handling over virtual AppleTalk")
    func testTimeLordEndToEnd() async throws {
        let fixedNow = Date(timeIntervalSince1970: 1_767_225_600) // 2026-01-01 00:00:00 UTC
        let utcMinus5 = try #require(TimeZone(secondsFromGMT: -5 * 3600))
        let expectedLocalMac = TimeLordEpoch.macSeconds(from: fixedNow, mode: .local, timeZone: utcMinus5)

        let bus = LToUDPPacketBus()
        let serverIO = LToUDPService(isServerNode: true, preferredNode: 204, probeCount: 1, probeInterval: .milliseconds(5), bus: bus)
        let clientIO = LToUDPService(isServerNode: false, preferredNode: 42, probeCount: 1, probeInterval: .milliseconds(5), bus: bus)

        let config = TimeLordServerConfiguration(
            serverName: "TestTimeLord",
            zone: "*",
            timeZoneMode: .local,
            socket: 204
        )
        let server = TimeLordServer(
            io: serverIO,
            interface: "ltoudp://timelord-test",
            ownsIO: true,
            configuration: config,
            clock: { fixedNow },
            timeZone: utcMinus5
        )
        let serverAddr = try await server.start()
        try await clientIO.open(interface: "ltoudp://timelord-test", promiscuous: true)
        let clientAddr = AppleTalkAddress(network: serverAddr.network, node: 42, socket: 0x33)
        try await clientIO.setLocalAddress(network: clientAddr.network, node: clientAddr.node)

        defer {
            Task {
                await server.stop()
                await clientIO.close()
            }
        }

        // 1. NBP discovery for `=:TimeLord@*`
        let tuples = try await AppleTalkZoneDiscovery.nbpLookup(
            io: clientIO,
            localAddress: clientAddr,
            replySocket: clientAddr.socket,
            router: nil,
            object: "=",
            type: TimeLordConstants.nbpType,
            zone: "*",
            timeout: .seconds(2),
            retryInterval: .milliseconds(400)
        )
        let discovered = try #require(tuples.first)
        #expect(discovered.object == "TestTimeLord")
        #expect(discovered.type == TimeLordConstants.nbpType)
        #expect(discovered.node == serverAddr.node)
        #expect(discovered.socket == serverAddr.socket)

        // 1b. Non-extended LocalTalk (LToUDP) NBP LkUp must ignore the zone field (Inside AppleTalk
        //     Ch. 4 p. 4-7 & Ch. 7 p. 7-11), matching System 6.0.8 tardis sending Chooser's STR -4096
        //     placeholder "Reserved for use by the Chooser." on unrouted LocalTalk links.
        let sys6LkUp = NBPBuilder.lookupPacket(
            object: "TestTimeLord",
            type: TimeLordConstants.nbpType,
            zone: "Reserved for use by the Chooser.",
            id: 0xEF,
            address: clientAddr
        )
        try await clientIO.sendDDP(
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: 2), // NIS socket 2 (Ch. 7 p. 7-15)
            sourceSocket: clientAddr.socket,
            protocolType: DDPConstants.protocolNBP,
            payload: sys6LkUp
        )
        var matchedSys6Object: String?
        let sys6Deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < sys6Deadline {
            if let dgram = try await clientIO.readDDP(),
               dgram.protocolType == DDPConstants.protocolNBP,
               dgram.destinationSocket == clientAddr.socket,
               dgram.payload.count >= 2,
               dgram.payload[dgram.payload.startIndex + 1] == 0xEF,
               let first = NBPParser.parseLookupReply(dgram.payload).first {
                matchedSys6Object = first.object
                break
            }
        }
        #expect(matchedSys6Object == "TestTimeLord")

        // 2. ALO TL_GETTIME request via TimeLordClient
        let aloResult = try await TimeLordClient.query(
            io: clientIO,
            localSocket: clientAddr.socket,
            serverAddress: serverAddr,
            transactionID: 101,
            xo: false,
            clientName: "Macintosh SE/30",
            timeout: .seconds(5)
        )
        #expect(aloResult.macTimestamp == expectedLocalMac)
        #expect(aloResult.date(mode: .local, timeZone: utcMinus5) == fixedNow)

        // 3. XO TL_GETTIME duplicate TReq (same TID) must replay cached TResp without double-counting
        let xoPayload = TimeLordRequest.buildGetTimeATPRequest(
            transactionID: 202,
            xo: true,
            atBoot: true,
            clientMacTime: 0,
            clientName: "Quadra 800"
        )
        try await clientIO.sendDDP(
            destination: serverAddr,
            sourceSocket: clientAddr.socket,
            protocolType: DDPConstants.protocolATP,
            payload: xoPayload
        )
        let firstReply = try await readNextATPResponse(from: clientIO, socket: clientAddr.socket, tid: 202)
        #expect(TimeLordResponse.parse(atpHeader: firstReply) == .ok(macTimestamp: expectedLocalMac))

        // Duplicate XO TReq with same TID 202
        try await clientIO.sendDDP(
            destination: serverAddr,
            sourceSocket: clientAddr.socket,
            protocolType: DDPConstants.protocolATP,
            payload: xoPayload
        )
        let dupReply = try await readNextATPResponse(from: clientIO, socket: clientAddr.socket, tid: 202)
        #expect(TimeLordResponse.parse(atpHeader: dupReply) == .ok(macTimestamp: expectedLocalMac))

        // Send TRel to release XO cache
        try await clientIO.sendDDP(
            destination: serverAddr,
            sourceSocket: clientAddr.socket,
            protocolType: DDPConstants.protocolATP,
            payload: ATPPacketBuilder.releasePacket(transactionID: 202)
        )

        // 4. Invalid command (99) returns TL_BAD + "Bad request!"
        let badReq = ATPPacketBuilder.requestPacket(
            transactionID: 303,
            userBytes: 99,
            payload: Data(),
            exactlyOnce: false,
            bitmap: 0x01
        )
        try await clientIO.sendDDP(
            destination: serverAddr,
            sourceSocket: clientAddr.socket,
            protocolType: DDPConstants.protocolATP,
            payload: badReq
        )
        let badRespHeader = try await readNextATPResponse(from: clientIO, socket: clientAddr.socket, tid: 303)
        #expect(TimeLordResponse.parse(atpHeader: badRespHeader) == .bad(message: "Bad request!"))

        // Verify server stats snapshot (1 ALO + 1 unique XO = 2 served, 1 invalid)
        let snap = await server.snapshot()
        #expect(snap.isRunning)
        #expect(snap.requestsServed == 2)
        #expect(snap.invalidRequests == 1)
        try #require(snap.recentSyncs.count == 2)
        #expect(snap.recentSyncs[0].clientName == "Quadra 800")
        #expect(snap.recentSyncs[0].context == .atBoot)
        #expect(snap.recentSyncs[1].clientName == "Macintosh SE/30")
    }

    @Test("The reply cache is bounded: the oldest of many unreleased transactions is evicted", .timeLimit(.minutes(1)))
    func replyCacheIsBounded() async throws {
        let bus = LToUDPPacketBus()
        let serverIO = LToUDPService(isServerNode: true, preferredNode: 206, probeCount: 1, probeInterval: .milliseconds(5), bus: bus)
        let clientIO = LToUDPService(isServerNode: false, preferredNode: 44, probeCount: 1, probeInterval: .milliseconds(5), bus: bus)
        let server = TimeLordServer(
            io: serverIO,
            interface: "ltoudp://timelord-cache",
            ownsIO: true,
            configuration: TimeLordServerConfiguration(serverName: "CacheTL", socket: 206)
        )
        let serverAddr = try await server.start()
        try await clientIO.open(interface: "ltoudp://timelord-cache", promiscuous: true)
        try await clientIO.setLocalAddress(network: serverAddr.network, node: 44)

        // 257 transactions without a TRel, then a repeat of the newest and of the oldest one.
        for tid in Array(UInt16(1)...257) + [257, 1] {
            try await clientIO.sendDDP(
                destination: serverAddr,
                sourceSocket: 0x35,
                protocolType: DDPConstants.protocolATP,
                payload: TimeLordRequest.buildGetTimeATPRequest(
                    transactionID: tid, xo: true, context: .periodic, clientMacTime: 0, clientName: "Mac"
                )
            )
            _ = try await readNextATPResponse(from: clientIO, socket: 0x35, tid: tid)
        }
        // The newest was replayed from the cache; the oldest had been evicted and ran again.
        #expect(await server.snapshot().requestsServed == 258)
        await server.stop()
        await clientIO.close()
    }

    private func readNextATPResponse(
        from io: any AppleTalkDatagramIO,
        socket: UInt8,
        tid: UInt16,
        timeout: Duration = .seconds(5)
    ) async throws -> ATPHeader {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let dgram = try await io.readDDP(),
               dgram.protocolType == DDPConstants.protocolATP,
               dgram.destinationSocket == socket,
               let atp = ATPHeader(data: dgram.payload),
               atp.isResponse,
               atp.transactionID == tid {
                return atp
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw TimeLordClientError.timeout
    }
}

// MARK: - 4. SNTP Loopback UDP Tests (Ephemeral Port)

@Suite("SNTP Server Loopback UDP Tests")
struct SNTPServerLoopbackTests {

    @Test("The time client ignores replies to other requests")
    func forgedTimeReply() async throws {
        final class Liar: ChannelInboundHandler, @unchecked Sendable {
            typealias InboundIn = AddressedEnvelope<ByteBuffer>
            typealias OutboundOut = AddressedEnvelope<ByteBuffer>
            func channelRead(context: ChannelHandlerContext, data: NIOAny) {
                let request = unwrapInboundIn(data)
                var reply = SNTPPacket.parse(Data(request.data.readableBytesView))!
                let own = reply.transmitTimestamp
                reply.mode = SNTPConstants.modeServer
                for (origin, stratum) in [(NTPTimestamp.zero, UInt8(9)), (own, 3)] {
                    reply.originateTimestamp = origin
                    reply.stratum = stratum
                    let bytes = ByteBuffer(bytes: reply.encode())
                    context.writeAndFlush(wrapOutboundOut(.init(remoteAddress: request.remoteAddress, data: bytes)), promise: nil)
                }
            }
        }
        let server = try await DatagramBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { $0.pipeline.addHandler(Liar()) }
            .bind(host: "127.0.0.1", port: 0).get()
        let result = try await SNTPClient.query(host: "127.0.0.1", port: UInt16(server.localAddress!.port!), timeout: .seconds(20))
        #expect(result.reply.stratum == 3)
        try await server.close()
    }

    @Test("Loopback UDP SNTPv3 and SNTPv4 queries on ephemeral port + invalid packet tolerance")
    func testSNTPLoopback() async throws {
        let fixedServerTime = Date(timeIntervalSince1970: 1_767_225_642.5) // 2026-01-01 00:00:42.5 UTC
        let server = SNTPServer(
            configuration: SNTPServerConfiguration(host: "127.0.0.1", port: 0),
            clock: { fixedServerTime }
        )

        let boundPort = try await server.start()
        #expect(boundPort > 0)

        defer {
            Task { await server.stop() }
        }

        // 1. Query with NTPv3 (Mac OS 8.5–9 Date & Time)
        let v3Result = try await SNTPClient.query(host: "127.0.0.1", port: boundPort, version: 3, timeout: .seconds(5))
        #expect(v3Result.reply.version == 3)
        #expect(v3Result.reply.mode == SNTPConstants.modeServer)
        #expect(v3Result.reply.stratum == SNTPConstants.defaultStratum)
        #expect(v3Result.reply.referenceID == SNTPConstants.referenceIDLocal)
        #expect(v3Result.reply.originateTimestamp == v3Result.request.transmitTimestamp)
        #expect(abs(v3Result.serverDate.timeIntervalSince(fixedServerTime)) < 0.001)

        // 2. Query with NTPv4
        let v4Result = try await SNTPClient.query(host: "127.0.0.1", port: boundPort, version: 4, timeout: .seconds(5))
        #expect(v4Result.reply.version == 4)
        #expect(v4Result.reply.mode == SNTPConstants.modeServer)
        #expect(v4Result.reply.originateTimestamp == v4Result.request.transmitTimestamp)
        #expect(abs(v4Result.serverDate.timeIntervalSince(fixedServerTime)) < 0.001)

        // 3. Send a malformed short UDP datagram — server should ignore it and stay healthy
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let target = try SocketAddress.makeAddressResolvingHost("127.0.0.1", port: Int(boundPort))
        let ch = try await DatagramBootstrap(group: group).bind(host: "127.0.0.1", port: 0).get()
        var junk = ch.allocator.buffer(capacity: 10)
        junk.writeBytes([0x01, 0x02, 0x03, 0x04])
        try await ch.writeAndFlush(AddressedEnvelope(remoteAddress: target, data: junk)).get()
        try await ch.close().get()
        try await group.shutdownGracefully()

        // Wait for async invalid packet counter to update
        let invalidDeadline = ContinuousClock.now + .seconds(3)
        while await server.snapshot().invalidPackets < 1 && ContinuousClock.now < invalidDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }

        // 4. Subsequent valid query still succeeds
        let followUp = try await SNTPClient.query(host: "127.0.0.1", port: boundPort, version: 4, timeout: .seconds(5))
        #expect(followUp.reply.mode == SNTPConstants.modeServer)

        // The server replies on its event loop and counts the request in a separate task, so
        // the reply can arrive before the third request is counted.
        let servedDeadline = ContinuousClock.now + .seconds(3)
        while await server.snapshot().requestsServed < 3 && ContinuousClock.now < servedDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }

        let snap = await server.snapshot()
        #expect(snap.isRunning)
        #expect(snap.boundPort == boundPort)
        #expect(snap.requestsServed == 3)
        #expect(snap.invalidPackets == 1)
        #expect(snap.recentSyncs.count == 3)
    }
}

/// Answers every request itself, as a script says.
private actor ScriptedTimeIO: AppleTalkDatagramIO {
    private var replies: [AppleTalkDatagram]
    init(replies: [AppleTalkDatagram]) { self.replies = replies }
    func open(interface: String, promiscuous: Bool) async throws {}
    func setLocalAddress(network: UInt16, node: UInt8) async throws {}
    func close() async {}
    func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {}
    func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {}
    func readDDP() async throws -> AppleTalkDatagram? { replies.isEmpty ? nil : replies.removeFirst() }
}

@Suite("TimeLord client")
struct TimeLordClientSenderTests {
    @Test("A second time server on the same port is refused")
    func portInUse() async throws {
        let first = SNTPServer(configuration: SNTPServerConfiguration(host: "127.0.0.1", port: 0))
        let port = try await first.start()
        let second = SNTPServer(configuration: SNTPServerConfiguration(host: "127.0.0.1", port: port))
        await #expect(throws: (any Error).self) { _ = try await second.start() }
        await first.stop()
        // The port is free again at once.
        _ = try await second.start()
        await second.stop()
    }

    @Test("Only the server that was asked can set the time")
    func senderIsChecked() async throws {
        let server = AppleTalkAddress(network: 10, node: 5, socket: 200)
        func reply(network: UInt16, node: UInt8, socket: UInt8, time: UInt32) -> AppleTalkDatagram {
            AppleTalkDatagram(
                sourceNet: network, sourceNode: node, sourceSocket: socket, destinationNet: 10, destinationNode: 9,
                destinationSocket: 130, protocolType: DDPConstants.protocolATP,
                payload: TimeLordResponse.ok(macTimestamp: time).encodeATPResponse(transactionID: 77)
            )
        }
        func query(_ replies: [AppleTalkDatagram]) async throws -> UInt32 {
            try await TimeLordClient.query(
                io: ScriptedTimeIO(replies: replies), localSocket: 130, serverAddress: server, transactionID: 77,
                timeout: .seconds(10)
            ).macTimestamp
        }
        let genuine = reply(network: 10, node: 5, socket: 200, time: 1)
        for forged in [
            reply(network: 10, node: 6, socket: 200, time: 2),
            reply(network: 10, node: 5, socket: 201, time: 2),
            reply(network: 11, node: 5, socket: 200, time: 2),
        ] {
            #expect(try await query([forged, genuine]) == 1)
        }
        // Network 0 means "this network".
        #expect(try await query([reply(network: 0, node: 5, socket: 200, time: 3)]) == 3)
    }
}

/// A TashTalk port: it has a node from the start, but learns its network number from a router later.
private actor LateNetworkIO: AppleTalkSelfAddressingIO {
    private var network: UInt16 = 0
    private var incoming: [AppleTalkDatagram] = []
    private(set) var sent: [Data] = []

    func learn(network: UInt16) { self.network = network }
    func receive(_ datagram: AppleTalkDatagram) { incoming.append(datagram) }

    func acquiredLocalAddress() async -> AppleTalkAddress? { AppleTalkAddress(network: network, node: 9, socket: 0) }
    func open(interface: String, promiscuous: Bool) async throws {}
    func setLocalAddress(network: UInt16, node: UInt8) async throws {}
    func close() async {}
    func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {
        if protocolType == DDPConstants.protocolNBP { sent.append(payload) }
    }
    func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {}
    func readDDP() async throws -> AppleTalkDatagram? { incoming.isEmpty ? nil : incoming.removeFirst() }
}

@Suite("TimeLord on LocalTalk", .timeLimit(.minutes(1)))
struct TimeLordLateNetworkTests {
    @Test("A network number learned after the start is used in NBP replies")
    func lateNetworkNumber() async throws {
        let io = LateNetworkIO()
        let server = TimeLordServer(
            io: io, interface: "tashtalk-test", ownsIO: true,
            configuration: TimeLordServerConfiguration(serverName: "Clock", zone: "*", socket: 204)
        )
        #expect(try await server.start().network == 0)
        await io.learn(network: 42)
        let requester = AppleTalkAddress(network: 42, node: 7, socket: 130)
        await io.receive(AppleTalkDatagram(
            sourceNet: 42, sourceNode: 7, sourceSocket: 130, destinationNet: 42, destinationNode: 0xFF,
            destinationSocket: NBPConstants.nisSocket, protocolType: DDPConstants.protocolNBP,
            payload: NBPBuilder.lookupPacket(object: "=", type: TimeLordConstants.nbpType, zone: "*", id: 1, address: requester)
        ))
        while await io.sent.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let tuple = try #require(NBPParser.parseLookupReply(await io.sent[0]).first)
        #expect(tuple.network == 42)
        #expect(tuple.node == 9)
        await server.stop()
    }
}
