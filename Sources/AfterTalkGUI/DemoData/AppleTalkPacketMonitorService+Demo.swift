// AppleTalkPacketMonitorService+Demo.swift
// AfterTalkGUI
//
// Made-up packets for screenshots. They go through the real decoder.

import Foundation
import AFPProtocol
import AppleTalkCore

extension AppleTalkPacketMonitorService {
    /// Populate realistic decoded AppleTalk wire frames across AARP, RTMP, ZIP, NBP, ASP/AFP,
    /// PAP, and AEP so screenshot captures verify the real protocol dissector end-to-end.
    func seedDemo(interface: String = "vmenet0") {
        stop()
        clear()
        activeInterface = interface
        captureModeLabel = "Raw EtherTalk"
        statusMessage = "Captured on \(NetworkInterfaceDisplay.shortLabel(for: interface))"

        let baseTime = Date().addingTimeInterval(-4.2)
        let macClient: [UInt8] = [0x52, 0x54, 0x00, 0x12, 0x34, 0x56]
        let macServer: [UInt8] = [0x08, 0x00, 0x07, 0xA1, 0xB2, 0xC3]
        let macRouter: [UInt8] = [0x00, 0x05, 0x02, 0x44, 0x55, 0x66]
        let macPrinter: [UInt8] = [0x08, 0x00, 0x07, 0x77, 0x88, 0x99]
        let macBcast: [UInt8] = [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF]

        func wrapSNAP(dst: [UInt8], src: [UInt8], oui: [UInt8], pid: UInt16, payload: Data) -> Data {
            var frame = Data()
            frame.append(contentsOf: dst)
            frame.append(contentsOf: src)
            let llcLen = UInt16(8 + payload.count)
            frame.append(UInt8((llcLen >> 8) & 0xFF))
            frame.append(UInt8(llcLen & 0xFF))
            frame.append(contentsOf: [0xAA, 0xAA, 0x03])
            frame.append(contentsOf: oui)
            frame.append(UInt8((pid >> 8) & 0xFF))
            frame.append(UInt8(pid & 0xFF))
            frame.append(payload)
            if frame.count < 60 {
                frame.append(contentsOf: [UInt8](repeating: 0, count: 60 - frame.count))
            }
            return frame
        }

        func buildAARP(fn: UInt16, srcMac: [UInt8], srcNet: UInt16, srcNode: UInt8, dstMac: [UInt8], tgtMac: [UInt8], tgtNet: UInt16, tgtNode: UInt8) -> Data {
            var p = Data([0x00, 0x01, 0x80, 0x9B, 0x06, 0x04, UInt8(fn >> 8), UInt8(fn & 0xFF)])
            p.append(contentsOf: srcMac)
            p.append(contentsOf: [0x00, UInt8(srcNet >> 8), UInt8(srcNet & 0xFF), srcNode])
            p.append(contentsOf: tgtMac)
            p.append(contentsOf: [0x00, UInt8(tgtNet >> 8), UInt8(tgtNet & 0xFF), tgtNode])
            return wrapSNAP(dst: dstMac, src: srcMac, oui: [0x00, 0x00, 0x00], pid: 0x80F3, payload: p)
        }

        func buildDDPFrame(
            dstMac: [UInt8],
            srcMac: [UInt8],
            src: (UInt16, UInt8, UInt8),
            dst: (UInt16, UInt8, UInt8),
            proto: UInt8,
            payload: Data
        ) -> Data {
            let totalLen = UInt16(13 + payload.count) & 0x03FF
            var ddp = Data([
                UInt8(totalLen >> 8), UInt8(totalLen & 0xFF),
                0x00, 0x00,
                UInt8(dst.0 >> 8), UInt8(dst.0 & 0xFF),
                UInt8(src.0 >> 8), UInt8(src.0 & 0xFF),
                dst.1, src.1,
                dst.2, src.2,
                proto,
            ])
            ddp.append(payload)
            return wrapSNAP(dst: dstMac, src: srcMac, oui: [0x08, 0x00, 0x07], pid: 0x809B, payload: ddp)
        }

        // 1. AARP Probe
        let f1 = buildAARP(fn: 3, srcMac: macClient, srcNet: 100, srcNode: 42, dstMac: macBcast, tgtMac: [0, 0, 0, 0, 0, 0], tgtNet: 100, tgtNode: 42)
        // 2. RTMP Extended Data
        let rtmpPayload = RTMPBuilder.extendedResponsePacket(routerNet: 100, routerNode: 1, rangeStart: 100, rangeEnd: 105)
        let f2 = buildDDPFrame(dstMac: macBcast, srcMac: macRouter, src: (100, 1, 1), dst: (0, 255, 1), proto: DDPConstants.protocolRTMPData, payload: rtmpPayload)
        // 3. ZIP GetNetInfo Reply
        let zipReply = ZIPBuilder.getNetInfoReply(
            flags: ZIPConstants.flagOnlyOneZone,
            networkRange: AppleTalkNetworkRange(start: 100, end: 105),
            requestedZoneName: "Engineering",
            multicastAddress: [0x09, 0x00, 0x07, 0x00, 0x00, 0x42]
        )
        let f3 = buildDDPFrame(dstMac: macClient, srcMac: macRouter, src: (100, 1, 6), dst: (100, 42, 6), proto: DDPConstants.protocolZIP, payload: zipReply)
        // 4. NBP LkUp
        let nbpReq = NBPBuilder.lookupPacket(
            object: "=", type: "AFPServer", zone: "Engineering", id: 12,
            address: AppleTalkAddress(network: 100, node: 42, socket: 32)
        )
        let f4 = buildDDPFrame(dstMac: macBcast, srcMac: macClient, src: (100, 42, 32), dst: (0, 255, 2), proto: DDPConstants.protocolNBP, payload: nbpReq)
        // 5. NBP LkUp-Reply
        let nbpReply = NBPBuilder.lookupReplyPacket(id: 12, tuples: [
            NBPTuple(network: 100, node: 226, socket: 251, object: "Mac9", type: "AFPServer", zone: "Engineering"),
        ])
        let f5 = buildDDPFrame(dstMac: macClient, srcMac: macServer, src: (100, 226, 2), dst: (100, 42, 32), proto: DDPConstants.protocolNBP, payload: nbpReply)
        // 6. ASP OpenSess
        let aspOpen = Data([0x60, 0x01, 0x00, 0x01, 0x04, 0xF4, 0x01, 0x00])
        let f6 = buildDDPFrame(dstMac: macServer, srcMac: macClient, src: (100, 42, 244), dst: (100, 226, 251), proto: DDPConstants.protocolATP, payload: aspOpen)
        // 7. ASP Command: FPLogin (Cleartext password redacted automatically)
        var fpLogin = Data([18])
        let afpVer = Array("AFPVersion 2.1".utf8)
        fpLogin.append(UInt8(afpVer.count))
        fpLogin.append(contentsOf: afpVer)
        let uam = Array("Cleartxt Passwrd".utf8)
        fpLogin.append(UInt8(uam.count))
        fpLogin.append(contentsOf: uam)
        let user = Array("alice".utf8)
        fpLogin.append(UInt8(user.count))
        fpLogin.append(contentsOf: user)
        if fpLogin.count % 2 != 0 { fpLogin.append(0) }
        fpLogin.append(contentsOf: Array("secret99".utf8))
        var aspLogin = Data([0x60, 0xFF, 0x00, 0x02, 0x02, 0x01, 0x00, 0x00])
        aspLogin.append(fpLogin)
        let f7 = buildDDPFrame(dstMac: macServer, srcMac: macClient, src: (100, 42, 244), dst: (100, 226, 250), proto: DDPConstants.protocolATP, payload: aspLogin)
        // 8. PAP SendStatus
        let papSendStatus = Data([0x40, 0x01, 0x00, 0x07, 0x00, 0x08, 0x00, 0x00])
        let f8 = buildDDPFrame(dstMac: macPrinter, srcMac: macClient, src: (100, 42, 245), dst: (100, 180, 251), proto: DDPConstants.protocolATP, payload: papSendStatus)
        // 9. PAP Status Reply
        let statusStr = Array("status: idle".utf8)
        var papStatus = Data([0x90, 0x00, 0x00, 0x07, 0x00, 0x09, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, UInt8(statusStr.count)])
        papStatus.append(contentsOf: statusStr)
        let f9 = buildDDPFrame(dstMac: macClient, srcMac: macPrinter, src: (100, 180, 251), dst: (100, 42, 245), proto: DDPConstants.protocolATP, payload: papStatus)
        // 10. AEP Echo Request
        let aepReq = Data([0x01, 0x41, 0x66, 0x74, 0x65, 0x72, 0x54, 0x61, 0x6C, 0x6B])
        let f10 = buildDDPFrame(dstMac: macServer, srcMac: macClient, src: (100, 42, 246), dst: (100, 226, 4), proto: DDPConstants.protocolAEP, payload: aepReq)

        let frames = [f1, f2, f3, f5, f7, f6, f4, f8, f9, f10]
        for (idx, frame) in frames.enumerated() {
            let ts = baseTime.addingTimeInterval(Double(idx) * 0.347)
            if let decoded = AppleTalkPacketDecoder.decodeFrame(
                frame,
                timestamp: ts,
                interface: interface,
                id: nextID
            ) {
                appendPacket(decoded)
            }
        }
        // Select row #5 (ASP Command: FPLogin) so the highlighted row, decoded fields,
        // and redacted hex dump are immediately visible together.
        selectedPacketID = 5
        needsScrollToBottom = false
    }
}
