// AppleTalkPacketDecoderTests.swift
// AppleTalkCoreTests
//
// Unit tests for AppleTalkPacketDecoder covering AARP, RTMP, ZIP (DDP + ATP),
// NBP (with MacRoman), ASP/AFP (with credential redaction), PAP, AEP, ADSP,
// IEEE 802.1Q VLAN frames, and malformed/truncated packets.

import Foundation
import Testing
@testable import AppleTalkCore

@Suite struct AppleTalkPacketDecoderTests {

    private let srcMAC = MacAddress(bytes: [0x52, 0x54, 0x00, 0x12, 0x34, 0x56])
    private let dstMAC = MacAddress(bytes: [0x08, 0x00, 0x07, 0xA1, 0xB2, 0xC3])
    private let bcastMAC = MacAddress(bytes: [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF])

    private func makeDDPFrame(
        src: AppleTalkAddress,
        dst: AppleTalkAddress,
        protocolType: UInt8,
        payload: Data,
        destinationMAC: MacAddress? = nil,
        vlanID: UInt16? = nil
    ) -> Data {
        let ddp = DDPHelper.buildLongHeader(destination: dst, source: src, protocolType: protocolType, payload: payload)
        let baseFrame = EtherTalkFramer.buildAppleTalkFrame(
            destination: destinationMAC ?? dstMAC,
            source: srcMAC,
            payload: ddp
        )
        guard let vlanID else { return baseFrame }
        return insertVLANTag(into: baseFrame, vlanID: vlanID)
    }

    private func insertVLANTag(into frame: Data, vlanID: UInt16) -> Data {
        var tagged = Data()
        tagged.append(frame.prefix(12))
        tagged.append(contentsOf: [0x81, 0x00, UInt8((vlanID >> 8) & 0x0F), UInt8(vlanID & 0xFF)])
        tagged.append(frame.dropFirst(12))
        return tagged
    }

    private func detailValue(_ packet: DecodedAppleTalkPacket, field: String) -> String? {
        packet.details.first { $0.field == field }?.value
    }

    // MARK: - AARP

    @Test func decodeAARPProbeRequestResponse() throws {
        let protoA: [UInt8] = [0x00, 0x00, 0x64, 0x2A] // 100.42
        let protoB: [UInt8] = [0x00, 0x00, 0x64, 0xE2] // 100.226

        // Probe
        let probeFrame = EtherTalkFramer.buildAARPFrame(
            destination: bcastMAC,
            source: srcMAC,
            payload: AARPHelper.buildProbe(sourceMac: srcMAC, sourceProto: protoA)
        )
        let probe = try #require(AppleTalkPacketDecoder.decodeFrame(probeFrame, interface: "vmenet0", id: 1))
        #expect(probe.protocolKind == .aarp)
        #expect(probe.sourceAddress == "100.42")
        #expect(probe.sourceMAC == "52:54:00:12:34:56")
        #expect(probe.summary.contains("Probe"))
        #expect(probe.summary.contains("100.42"))
        #expect(detailValue(probe, field: "AARP Operation") == "Probe (3)")

        // Request
        let reqFrame = EtherTalkFramer.buildAARPFrame(
            destination: bcastMAC,
            source: srcMAC,
            payload: AARPHelper.buildRequest(sourceMac: srcMAC, sourceProto: protoA, targetProto: protoB)
        )
        let req = try #require(AppleTalkPacketDecoder.decodeFrame(reqFrame, interface: "vmenet0", id: 2))
        #expect(req.protocolKind == .aarp)
        #expect(req.summary.contains("Request"))
        #expect(req.summary.contains("Who has 100.226"))
        #expect(detailValue(req, field: "Target Protocol") == "100.226")

        // Response
        let respFrame = EtherTalkFramer.buildAARPFrame(
            destination: srcMAC,
            source: dstMAC,
            payload: AARPHelper.buildResponse(sourceMac: dstMAC, sourceProto: protoB, targetMac: srcMAC, targetProto: protoA)
        )
        let resp = try #require(AppleTalkPacketDecoder.decodeFrame(respFrame, interface: "vmenet0", id: 3))
        #expect(resp.protocolKind == .aarp)
        #expect(resp.sourceAddress == "100.226")
        #expect(resp.destinationAddress == "100.42")
        #expect(resp.summary.contains("Response"))
        #expect(resp.summary.contains("08:00:07:A1:B2:C3"))
    }

    // MARK: - RTMP

    @Test func decodeRTMPExtendedAndNonExtendedAndRequest() throws {
        // Extended RTMP Data with an extra 6-byte route tuple
        var extPayload = RTMPBuilder.extendedResponsePacket(routerNet: 100, routerNode: 1, rangeStart: 100, rangeEnd: 105)
        extPayload.append(contentsOf: [0x00, 0xC8, 0x81, 0x00, 0xCF, 0x82]) // 200-207 dist 1
        let extFrame = makeDDPFrame(
            src: AppleTalkAddress(network: 100, node: 1, socket: 1),
            dst: AppleTalkAddress(network: 0, node: 255, socket: 1),
            protocolType: DDPConstants.protocolRTMPData,
            payload: extPayload,
            destinationMAC: bcastMAC
        )
        let extPkt = try #require(AppleTalkPacketDecoder.decodeFrame(extFrame))
        #expect(extPkt.protocolKind == .rtmp)
        #expect(extPkt.summary.contains("Router 100.1"))
        #expect(extPkt.summary.contains("Range 100-105"))
        #expect(extPkt.summary.contains("2 tuples"))
        #expect(detailValue(extPkt, field: "THIS-NET-RANGE") == "100-105")
        #expect(detailValue(extPkt, field: "Route Tuples") == "2")

        // Non-extended RTMP Data (Phase 1)
        let nonExtPayload = Data([0x00, 0x32, 0x08, 0x05, 0x00, 0x00, 0x82, 0x00, 0x33, 0x01])
        let nonExtDg = AppleTalkDatagram(
            sourceNet: 50, sourceNode: 5, sourceSocket: 1,
            destinationNet: 0, destinationNode: 255, destinationSocket: 1,
            protocolType: DDPConstants.protocolRTMPData,
            payload: nonExtPayload
        )
        let nonExtPkt = AppleTalkPacketDecoder.decodeDatagram(nonExtDg)
        #expect(nonExtPkt.protocolKind == .rtmp)
        #expect(nonExtPkt.summary.contains("Phase 1"))
        #expect(nonExtPkt.summary.contains("Router 50.5"))
        #expect(detailValue(nonExtPkt, field: "Route Tuples") == "1")

        // RTMP Request & RDR
        let reqDg = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 42, sourceSocket: 200,
            destinationNet: 0, destinationNode: 255, destinationSocket: 1,
            protocolType: DDPConstants.protocolRTMPRequest,
            payload: RTMPBuilder.requestPacket()
        )
        let reqPkt = AppleTalkPacketDecoder.decodeDatagram(reqDg)
        #expect(reqPkt.protocolKind == .rtmp)
        #expect(reqPkt.summary.contains("RTMP Request"))

        let rdrDg = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 42, sourceSocket: 200,
            destinationNet: 100, destinationNode: 1, destinationSocket: 1,
            protocolType: DDPConstants.protocolRTMPRequest,
            payload: Data([RTMPConstants.routeDataRequestSplitHorizon])
        )
        let rdrPkt = AppleTalkPacketDecoder.decodeDatagram(rdrDg)
        #expect(rdrPkt.protocolKind == .rtmp)
        #expect(rdrPkt.summary.contains("RDR"))
    }

    // MARK: - ZIP (DDP + ATP)

    @Test func decodeZIPGetNetInfoAndATPZoneList() throws {
        // GetNetInfo Request
        let gniReqDg = AppleTalkDatagram(
            sourceNet: 65280, sourceNode: 42, sourceSocket: 6,
            destinationNet: 0, destinationNode: 255, destinationSocket: 6,
            protocolType: DDPConstants.protocolZIP,
            payload: ZIPBuilder.getNetInfoRequest(zoneName: "Engineering")
        )
        let gniReq = AppleTalkPacketDecoder.decodeDatagram(gniReqDg)
        #expect(gniReq.protocolKind == .zip)
        #expect(gniReq.summary.contains("GetNetInfo Request"))
        #expect(gniReq.summary.contains("Engineering"))

        // GetNetInfo Reply
        let gniReplyPayload = ZIPBuilder.getNetInfoReply(
            flags: ZIPConstants.flagZoneInvalid | ZIPConstants.flagUseBroadcast,
            networkRange: AppleTalkNetworkRange(start: 100, end: 110),
            requestedZoneName: "BadZone",
            multicastAddress: [0x09, 0x00, 0x07, 0x00, 0x00, 0x2A],
            defaultZoneName: "DefaultZone"
        )
        let gniReplyDg = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 1, sourceSocket: 6,
            destinationNet: 65280, destinationNode: 42, destinationSocket: 6,
            protocolType: DDPConstants.protocolZIP,
            payload: gniReplyPayload
        )
        let gniReply = AppleTalkPacketDecoder.decodeDatagram(gniReplyDg)
        #expect(gniReply.protocolKind == .zip)
        #expect(gniReply.summary.contains("100-110"))
        #expect(gniReply.summary.contains("DefaultZone"))
        #expect(detailValue(gniReply, field: "Flags")?.contains("ZoneInvalid") == true)
        #expect(detailValue(gniReply, field: "Flags")?.contains("UseBroadcast") == true)
        #expect(detailValue(gniReply, field: "Multicast MAC") == "09:00:07:00:00:2A")
        #expect(detailValue(gniReply, field: "Default Zone") == "DefaultZone")

        // ATP GetZoneList Request (socket 6)
        let gzlReqDg = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 42, sourceSocket: 240,
            destinationNet: 100, destinationNode: 1, destinationSocket: 6,
            protocolType: DDPConstants.protocolATP,
            payload: ZIPBuilder.atpQueryPacket(function: ZIPConstants.atpGetZoneList, transactionID: 0x1234, startIndex: 1)
        )
        let gzlReq = AppleTalkPacketDecoder.decodeDatagram(gzlReqDg)
        #expect(gzlReq.protocolKind == .zip)
        #expect(gzlReq.summary.contains("GetZoneList"))
        #expect(gzlReq.summary.contains("start=1"))

        // ATP GetZoneList Reply (from socket 6)
        let gzlReplyDg = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 1, sourceSocket: 6,
            destinationNet: 100, destinationNode: 42, destinationSocket: 240,
            protocolType: DDPConstants.protocolATP,
            payload: ZIPBuilder.atpQueryReplyPacket(transactionID: 0x1234, isLastPacket: true, zones: ["Engineering", "Marketing"])
        )
        let gzlReply = AppleTalkPacketDecoder.decodeDatagram(gzlReplyDg)
        #expect(gzlReply.protocolKind == .zip)
        #expect(gzlReply.summary.contains("Engineering"))
        #expect(gzlReply.summary.contains("Marketing"))
        #expect(gzlReply.summary.contains("[Last]"))
    }

    // MARK: - NBP (with MacRoman)

    @Test func decodeNBPBrRqLkUpAndReplyWithMacRoman() throws {
        let addr = AppleTalkAddress(network: 100, node: 42, socket: 32)

        // BrRq
        let brRqDg = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 42, sourceSocket: 32,
            destinationNet: 100, destinationNode: 1, destinationSocket: 2,
            protocolType: DDPConstants.protocolNBP,
            payload: NBPBuilder.broadcastRequestPacket(object: "=", type: "AFPServer", zone: "Café", id: 9, address: addr)
        )
        let brRq = AppleTalkPacketDecoder.decodeDatagram(brRqDg)
        #expect(brRq.protocolKind == .nbp)
        #expect(brRq.summary.contains("BrRq"))
        #expect(brRq.summary.contains("ID=9"))
        #expect(brRq.summary.contains("=:AFPServer@Café"))

        // LkUp
        let lkUpDg = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 42, sourceSocket: 32,
            destinationNet: 0, destinationNode: 255, destinationSocket: 2,
            protocolType: DDPConstants.protocolNBP,
            payload: NBPBuilder.lookupPacket(object: "Mac9", type: "AFPServer", zone: "*", id: 10, address: addr)
        )
        let lkUp = AppleTalkPacketDecoder.decodeDatagram(lkUpDg)
        #expect(lkUp.protocolKind == .nbp)
        #expect(lkUp.summary.contains("LkUp"))
        #expect(lkUp.summary.contains("Mac9:AFPServer@*"))

        // LkUp-Reply with MacRoman accented name
        let replyPayload = NBPBuilder.lookupReplyPacket(id: 10, tuples: [
            NBPTuple(network: 100, node: 226, socket: 251, object: "Café Server", type: "AFPServer", zone: "Café"),
        ])
        let replyDg = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 226, sourceSocket: 2,
            destinationNet: 100, destinationNode: 42, destinationSocket: 32,
            protocolType: DDPConstants.protocolNBP,
            payload: replyPayload
        )
        let reply = AppleTalkPacketDecoder.decodeDatagram(replyDg)
        #expect(reply.protocolKind == .nbp)
        #expect(reply.summary.contains("LkUp-Reply"))
        #expect(reply.summary.contains("Café Server:AFPServer@Café"))
        #expect(reply.summary.contains("100.226:251"))
    }

    // MARK: - ASP / AFP & Password Redaction

    @Test func decodeASPOpenSessCommandAttentionAndPasswordRedaction() throws {
        // ASP OpenSess
        let openSessDg = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 42, sourceSocket: 244,
            destinationNet: 100, destinationNode: 226, destinationSocket: 251,
            protocolType: DDPConstants.protocolATP,
            payload: Data([0x60, 0x01, 0x00, 0x01, 0x04, 0xF4, 0x01, 0x00])
        )
        let openSess = AppleTalkPacketDecoder.decodeDatagram(openSessDg)
        #expect(openSess.protocolKind == .asp)
        #expect(openSess.summary.contains("OpenSess"))
        #expect(openSess.summary.contains("WSS=244"))

        // ASP Attention
        let attnDg = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 226, sourceSocket: 250,
            destinationNet: 100, destinationNode: 42, destinationSocket: 244,
            protocolType: DDPConstants.protocolATP,
            payload: Data([0x40, 0x01, 0x00, 0x09, 0x08, 0x07, 0x80, 0x00])
        )
        let attn = AppleTalkPacketDecoder.decodeDatagram(attnDg)
        #expect(attn.protocolKind == .asp)
        #expect(attn.summary.contains("Attention"))
        #expect(attn.summary.contains("Sess=7"))
        #expect(attn.summary.contains("0x8000"))

        // ASP Command: FPLogin Cleartext — verify password NEVER leaks anywhere!
        let secretPassword = "MyTopSecret"
        var fpLogin = Data([18]) // FPLogin
        for s in ["AFPVersion 2.1", "Cleartxt Passwrd", "alice"] {
            let b = Array(s.utf8)
            fpLogin.append(UInt8(b.count))
            fpLogin.append(contentsOf: b)
        }
        if fpLogin.count % 2 != 0 { fpLogin.append(0) }
        fpLogin.append(contentsOf: Array(secretPassword.utf8))

        var aspLogin = Data([0x60, 0xFF, 0x00, 0x02, 0x02, 0x01, 0x00, 0x00])
        aspLogin.append(fpLogin)
        let loginFrame = makeDDPFrame(
            src: AppleTalkAddress(network: 100, node: 42, socket: 244),
            dst: AppleTalkAddress(network: 100, node: 226, socket: 250),
            protocolType: DDPConstants.protocolATP,
            payload: aspLogin
        )
        let loginPkt = try #require(AppleTalkPacketDecoder.decodeFrame(loginFrame))
        #expect(loginPkt.protocolKind == .asp)
        #expect(loginPkt.summary.contains("FPLogin"))
        #expect(loginPkt.summary.contains("alice"))
        #expect(loginPkt.summary.contains("<redacted>"))
        #expect(!loginPkt.summary.contains(secretPassword))
        let allDetails = loginPkt.details.map { "\($0.field)=\($0.value)" }.joined(separator: "\n")
        #expect(!allDetails.contains(secretPassword))
        let hexDump = loginPkt.formattedHexDump()
        #expect(!hexDump.contains(secretPassword))
        #expect(!hexDump.contains("4d 79 54 6f")) // "MyTo" hex bytes must be masked
        #expect(hexDump.contains("**"))

        // ASP Command: FPOpenVol with volume password — verify redaction!
        let volPwd = "VolPass1"
        var fpOpenVol = Data([24, 0x00, 0x00, 0x21]) // cmd=24, pad, bitmap
        let volName = Array("Macintosh HD".utf8)
        fpOpenVol.append(UInt8(volName.count))
        fpOpenVol.append(contentsOf: volName)
        if fpOpenVol.count % 2 != 0 { fpOpenVol.append(0) }
        fpOpenVol.append(contentsOf: Array(volPwd.utf8))
        var aspOpenVol = Data([0x60, 0xFF, 0x00, 0x03, 0x02, 0x01, 0x00, 0x01])
        aspOpenVol.append(fpOpenVol)
        let openVolPkt = AppleTalkPacketDecoder.decodeDatagram(AppleTalkDatagram(
            sourceNet: 100, sourceNode: 42, sourceSocket: 244,
            destinationNet: 100, destinationNode: 226, destinationSocket: 250,
            protocolType: DDPConstants.protocolATP,
            payload: aspOpenVol
        ))
        #expect(openVolPkt.protocolKind == .asp)
        #expect(openVolPkt.summary.contains("FPOpenVol"))
        #expect(openVolPkt.summary.contains("Macintosh HD"))
        #expect(!openVolPkt.summary.contains(volPwd))
        #expect(!openVolPkt.formattedHexDump().contains(volPwd))

        // ASP Command: FPChangePassword — verify old & new passwords redacted!
        let oldPwd = "OldPass!"
        let newPwd = "NewPass!"
        var fpChg = Data([36, 0x00])
        for s in ["Cleartxt Passwrd", "alice"] {
            let b = Array(s.utf8)
            fpChg.append(UInt8(b.count))
            fpChg.append(contentsOf: b)
            if fpChg.count % 2 != 0 { fpChg.append(0) }
        }
        fpChg.append(contentsOf: Array(oldPwd.utf8))
        fpChg.append(contentsOf: Array(newPwd.utf8))
        var aspChg = Data([0x60, 0xFF, 0x00, 0x04, 0x02, 0x01, 0x00, 0x02])
        aspChg.append(fpChg)
        let chgPkt = AppleTalkPacketDecoder.decodeDatagram(AppleTalkDatagram(
            sourceNet: 100, sourceNode: 42, sourceSocket: 244,
            destinationNet: 100, destinationNode: 226, destinationSocket: 250,
            protocolType: DDPConstants.protocolATP,
            payload: aspChg
        ))
        #expect(chgPkt.protocolKind == .asp)
        #expect(chgPkt.summary.contains("FPChangePassword"))
        #expect(!chgPkt.summary.contains(oldPwd))
        #expect(!chgPkt.summary.contains(newPwd))
        #expect(!chgPkt.formattedHexDump().contains(oldPwd))
        #expect(!chgPkt.formattedHexDump().contains(newPwd))
    }

    // MARK: - PAP

    @Test func decodePAPSendStatusStatusOpenConnAndDataEOF() throws {
        // SendStatus
        let sendStatusDg = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 42, sourceSocket: 245,
            destinationNet: 100, destinationNode: 180, destinationSocket: 251,
            protocolType: DDPConstants.protocolATP,
            payload: Data([0x40, 0x01, 0x00, 0x07, 0x00, 0x08, 0x00, 0x00])
        )
        let sendStatus = AppleTalkPacketDecoder.decodeDatagram(sendStatusDg)
        #expect(sendStatus.protocolKind == .pap)
        #expect(sendStatus.summary.contains("SendStatus"))

        // Status reply
        let statusText = Array("status: busy; source: PostScript".utf8)
        var statusPayload = Data([0x90, 0x00, 0x00, 0x07, 0x00, 0x09, 0x00, 0x00, 0, 0, 0, 0, UInt8(statusText.count)])
        statusPayload.append(contentsOf: statusText)
        let statusPkt = AppleTalkPacketDecoder.decodeDatagram(AppleTalkDatagram(
            sourceNet: 100, sourceNode: 180, sourceSocket: 251,
            destinationNet: 100, destinationNode: 42, destinationSocket: 245,
            protocolType: DDPConstants.protocolATP,
            payload: statusPayload
        ))
        #expect(statusPkt.protocolKind == .pap)
        #expect(statusPkt.summary.contains("status: busy; source: PostScript"))

        // OpenConn
        let openConnPkt = AppleTalkPacketDecoder.decodeDatagram(AppleTalkDatagram(
            sourceNet: 100, sourceNode: 42, sourceSocket: 245,
            destinationNet: 100, destinationNode: 180, destinationSocket: 251,
            protocolType: DDPConstants.protocolATP,
            payload: Data([0x40, 0x01, 0x00, 0x08, 0x2A, 0x01, 0x00, 0x00, 0xF5, 0x08, 0x00, 0x05])
        ))
        #expect(openConnPkt.protocolKind == .pap)
        #expect(openConnPkt.summary.contains("OpenConn"))
        #expect(openConnPkt.summary.contains("ConnID=42"))
        #expect(openConnPkt.summary.contains("Quantum=8"))

        // Data with EOF
        var dataPayload = Data([0x90, 0x00, 0x00, 0x09, 0x2A, 0x04, 0x01, 0x00])
        dataPayload.append(contentsOf: Array("%!PS-Adobe-3.0\n".utf8))
        let dataPkt = AppleTalkPacketDecoder.decodeDatagram(AppleTalkDatagram(
            sourceNet: 100, sourceNode: 42, sourceSocket: 245,
            destinationNet: 100, destinationNode: 180, destinationSocket: 250,
            protocolType: DDPConstants.protocolATP,
            payload: dataPayload
        ))
        #expect(dataPkt.protocolKind == .pap)
        #expect(dataPkt.summary.contains("PAP Data"))
        #expect(dataPkt.summary.contains("[EOF]"))
        #expect(detailValue(dataPkt, field: "EOF") == "True")
    }

    // MARK: - AEP, VLAN, Malformed & Filters

    @Test func decodeAEPEchoRequestAndReply() {
        let req = AppleTalkPacketDecoder.decodeDatagram(AppleTalkDatagram(
            sourceNet: 100, sourceNode: 42, sourceSocket: 200,
            destinationNet: 100, destinationNode: 226, destinationSocket: 4,
            protocolType: DDPConstants.protocolAEP,
            payload: Data([0x01, 0x41, 0x42, 0x43, 0x44])
        ))
        #expect(req.protocolKind == .aep)
        #expect(req.summary == "AEP Echo Request (4 bytes)")

        let rep = AppleTalkPacketDecoder.decodeDatagram(AppleTalkDatagram(
            sourceNet: 100, sourceNode: 226, sourceSocket: 4,
            destinationNet: 100, destinationNode: 42, destinationSocket: 200,
            protocolType: DDPConstants.protocolAEP,
            payload: Data([0x02, 0x41, 0x42, 0x43, 0x44])
        ))
        #expect(rep.protocolKind == .aep)
        #expect(rep.summary == "AEP Echo Reply (4 bytes)")
    }

    @Test func decodeVLANTaggedFrame() throws {
        let frame = makeDDPFrame(
            src: AppleTalkAddress(network: 100, node: 42, socket: 200),
            dst: AppleTalkAddress(network: 100, node: 226, socket: 4),
            protocolType: DDPConstants.protocolAEP,
            payload: Data([0x01, 0xDE, 0xAD]),
            vlanID: 42
        )
        let pkt = try #require(AppleTalkPacketDecoder.decodeFrame(frame, interface: "en0"))
        #expect(pkt.protocolKind == .aep)
        #expect(detailValue(pkt, field: "VLAN ID") == "42")
        #expect(pkt.summary == "AEP Echo Request (2 bytes)")
    }

    @Test func decodeMalformedAndNonAppleTalkPacketsSafely() throws {
        // Non-AppleTalk Ethernet II IPv4 frame -> nil
        var ipv4Frame = Data(repeating: 0, count: 60)
        ipv4Frame[12] = 0x08
        ipv4Frame[13] = 0x00
        #expect(AppleTalkPacketDecoder.decodeFrame(ipv4Frame) == nil)

        // Truncated Ethernet frame -> nil
        #expect(AppleTalkPacketDecoder.decodeFrame(Data([0x01, 0x02, 0x03])) == nil)

        // Malformed AARP inside valid AARP SNAP frame -> decoded as malformed AARP
        let badAARP = EtherTalkFramer.buildAARPFrame(
            destination: bcastMAC,
            source: srcMAC,
            payload: Data([0x00, 0x01, 0x80])
        )
        let badAARPPkt = try #require(AppleTalkPacketDecoder.decodeFrame(badAARP))
        #expect(badAARPPkt.protocolKind == .aarp)
        #expect(badAARPPkt.summary.contains("Malformed"))

        // Malformed DDP inside valid EtherTalk SNAP frame -> decoded as malformed DDP
        let badDDP = EtherTalkFramer.buildAppleTalkFrame(
            destination: dstMAC,
            source: srcMAC,
            payload: Data([0x00, 0x02])
        )
        let badDDPPkt = try #require(AppleTalkPacketDecoder.decodeFrame(badDDP))
        #expect(badDDPPkt.protocolKind == .ddp)
        #expect(badDDPPkt.summary.contains("Malformed"))

        // Truncated ATP, NBP, RTMP, ZIP, AEP datagrams never crash
        for proto in [
            DDPConstants.protocolRTMPData,
            DDPConstants.protocolRTMPRequest,
            DDPConstants.protocolZIP,
            DDPConstants.protocolNBP,
            DDPConstants.protocolATP,
            DDPConstants.protocolAEP,
            7, // ADSP
            99, // Unknown DDP
        ] {
            let emptyDg = AppleTalkDatagram(
                sourceNet: 1, sourceNode: 2, sourceSocket: 3,
                destinationNet: 4, destinationNode: 5, destinationSocket: 6,
                protocolType: proto,
                payload: Data()
            )
            let pkt = AppleTalkPacketDecoder.decodeDatagram(emptyDg)
            #expect(!pkt.summary.isEmpty)
        }
    }

    @Test func protocolFilterListParsing() {
        let parsed = AppleTalkPacketProtocol.parseFilterList("aarp, NBP, afp, pap")
        #expect(parsed.invalidTokens.isEmpty)
        #expect(parsed.protocols == [.aarp, .nbp, .asp, .pap])

        let withInvalid = AppleTalkPacketProtocol.parseFilterList("aarp,bogus")
        #expect(withInvalid.protocols == [.aarp])
        #expect(withInvalid.invalidTokens == ["bogus"])
    }
}
