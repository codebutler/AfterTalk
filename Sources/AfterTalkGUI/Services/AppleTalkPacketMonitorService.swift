// AppleTalkPacketMonitorService.swift
// AfterTalkGUI
//
// Live AppleTalk packet capture & protocol inspection service for the
// AppleTalk Tools -> Packet Monitor tab. Uses LocalAppleTalkService raw
// Ethernet frame capture on direct interfaces (vmenet*, Linux, Direct mode)
// and falls back to XPCDDPDatagramIO via AfterTalkHelper on macOS en* in
// Helper/Automatic mode.

import Foundation
import AppleTalkCore
import AFPProtocol
import SwiftImGui

@MainActor
final class AppleTalkPacketMonitorService {
    /// Bounded ring buffer capacity to keep memory and table rendering crisp.
    static let maxPackets = 2000

    @State var isCapturing: Bool = false
    @State var autoScroll: Bool = true
    @State var searchText: String = ""

    // Protocol filter checkboxes
    @State var filterAARP: Bool = true
    @State var filterRTMP: Bool = true
    @State var filterZIP: Bool = true
    @State var filterNBP: Bool = true
    @State var filterASP: Bool = true
    @State var filterPAP: Bool = true
    @State var filterAEP: Bool = true
    @State var filterADSP: Bool = true
    /// Datagrams of any other protocol.
    @State var filterDDP: Bool = true

    var packets: [DecodedAppleTalkPacket] = []
    var totalCapturedCount: UInt64 = 0
    var selectedPacketID: UInt64?
    var statusMessage: String = ""
    var errorMessage: String = ""
    var activeInterface: String = ""
    var captureModeLabel: String = ""
    /// Set whenever a new packet arrives while `autoScroll` is enabled; consumed by the table.
    var needsScrollToBottom: Bool = false

    private var nextID: UInt64 = 1
    private var captureTask: Task<Void, Never>?

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss.SSS"
        return df
    }()

    // MARK: - Filtering & Selection

    var enabledProtocols: Set<AppleTalkPacketProtocol> {
        var set: Set<AppleTalkPacketProtocol> = []
        if filterAARP { set.insert(.aarp) }
        if filterRTMP { set.insert(.rtmp) }
        if filterZIP  { set.insert(.zip) }
        if filterNBP  { set.insert(.nbp) }
        if filterASP  { set.insert(.asp) }
        if filterPAP  { set.insert(.pap) }
        if filterAEP  { set.insert(.aep) }
        if filterADSP { set.insert(.adsp) }
        if filterDDP  { set.insert(.ddp) }
        // Generic ATP rides alongside ASP/PAP
        if filterASP || filterPAP { set.insert(.atp) }
        return set
    }

    var filteredPackets: [DecodedAppleTalkPacket] {
        let allowed = enabledProtocols
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !allowed.isEmpty else { return [] }
        return packets.filter { packet in
            allowed.contains(packet.protocolKind) && packet.matches(protocols: [], searchQuery: query)
        }
    }

    var selectedPacket: DecodedAppleTalkPacket? {
        guard let selectedPacketID else { return nil }
        return packets.first { $0.id == selectedPacketID }
    }

    func formatTimestamp(_ date: Date) -> String {
        Self.timeFormatter.string(from: date)
    }

    // MARK: - Capture Lifecycle

    private var captureGeneration: UInt64 = 0

    func start(transport: AppleTalkToolTransportSpec, localNode: UInt8 = 1) {
        captureTask?.cancel()
        captureGeneration &+= 1
        let gen = captureGeneration
        isCapturing = true
        errorMessage = ""
        activeInterface = transport.interfaceSpec
        let ifaceLabel = transport.displayLabel

        switch transport {
        case .etherTalk(let iface, let useXPC):
            #if os(macOS)
            let shouldUseXPC = useXPC
            captureModeLabel = shouldUseXPC ? "Helper DDP" : "Raw EtherTalk"
            #else
            _ = useXPC
            captureModeLabel = "Raw EtherTalk"
            #endif
            statusMessage = "Capturing on \(ifaceLabel)..."
            captureTask = Task { @MainActor [weak self] in
                guard let self else { return }
                #if os(macOS)
                if shouldUseXPC {
                    await self.runXPCCapture(interface: iface, ifaceLabel: ifaceLabel, generation: gen)
                    return
                }
                #endif
                await self.runFrameCapture(interface: iface, ifaceLabel: ifaceLabel, generation: gen)
            }

        case .peers:
            // A socket on the links to peers gets only its own datagrams.
            captureTask = nil
            isCapturing = false
            errorMessage = "Packets on the links to peers can't be captured. Choose another transport."

        case .ltoUDP, .tashTalk:
            captureModeLabel = if case .tashTalk = transport { "TashTalk" } else { "LToUDP" }
            statusMessage = "Capturing on \(ifaceLabel)..."
            captureTask = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.runDatagramCapture(transport: transport, localNode: localNode, generation: gen)
            }

        case .aurp:
            captureModeLabel = "AURP"
            statusMessage = "Capturing on \(ifaceLabel)..."
            captureTask = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.runDatagramCapture(transport: transport, localNode: localNode, generation: gen)
            }
        }
    }

    func stop() {
        captureGeneration &+= 1
        captureTask?.cancel()
        captureTask = nil
        if isCapturing {
            isCapturing = false
            statusMessage = "Stopped."
        }
    }

    func clear() {
        packets.removeAll(keepingCapacity: true)
        totalCapturedCount = 0
        nextID = 1
        selectedPacketID = nil
        errorMessage = ""
        needsScrollToBottom = false
        if !isCapturing {
            statusMessage = ""
        }
    }

    // MARK: - Capture Loops

    private func runFrameCapture(interface: String, ifaceLabel: String, generation gen: UInt64) async {
        let localIO = LocalAppleTalkService()
        var isOpen = false
        do {
            try await localIO.open(interface: interface, promiscuous: true)
            isOpen = true

            while !Task.isCancelled && captureGeneration == gen {
                if let frame = try await localIO.readFrame() {
                    guard !Task.isCancelled && captureGeneration == gen else { break }
                    await localIO.clearPendingDatagrams()
                    if let decoded = AppleTalkPacketDecoder.decodeFrame(
                        frame,
                        timestamp: Date(),
                        interface: interface,
                        id: self.nextID
                    ) {
                        self.appendPacket(decoded)
                    }
                } else {
                    try await Task.sleep(for: .milliseconds(8))
                }
            }
        } catch is CancellationError {
            if captureGeneration == gen {
                self.statusMessage = "Stopped."
            }
        } catch {
            if captureGeneration == gen {
                self.errorMessage = PlatinumForm.friendlyError(error)
                self.statusMessage = "Capture failed on \(ifaceLabel)."
            }
        }
        if isOpen {
            await localIO.close()
        }
        if captureGeneration == gen {
            self.isCapturing = false
        }
    }

    #if os(macOS)
    private func runXPCCapture(interface: String, ifaceLabel: String, generation gen: UInt64) async {
        let xpcIO = XPCDDPDatagramIO(socket: 0x23)
        var isOpen = false
        do {
            try await xpcIO.open(interface: interface, promiscuous: true)
            isOpen = true

            while !Task.isCancelled && captureGeneration == gen {
                if let datagram = try await xpcIO.readDDP() {
                    guard !Task.isCancelled && captureGeneration == gen else { break }
                    let decoded = AppleTalkPacketDecoder.decodeDatagram(
                        datagram,
                        timestamp: Date(),
                        interface: interface,
                        id: self.nextID
                    )
                    self.appendPacket(decoded)
                } else {
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
        } catch is CancellationError {
            if captureGeneration == gen {
                self.statusMessage = "Stopped."
            }
        } catch {
            if captureGeneration == gen {
                self.errorMessage = PlatinumForm.friendlyError(error)
                self.statusMessage = "Capture failed on \(ifaceLabel)."
            }
        }
        if isOpen {
            await xpcIO.close()
        }
        if captureGeneration == gen {
            self.isCapturing = false
        }
    }
    #endif

    private func runDatagramCapture(transport: AppleTalkToolTransportSpec, localNode: UInt8, generation gen: UInt64) async {
        let ifaceSpec = transport.interfaceSpec
        let ifaceLabel = transport.displayLabel
        let io = transport.makeDatagramIO(socket: 0x23, preferredNode: localNode)
        var isOpen = false
        do {
            try await io.open(interface: ifaceSpec, promiscuous: true)
            isOpen = true

            while !Task.isCancelled && captureGeneration == gen {
                if let datagram = try await io.readDDP() {
                    guard !Task.isCancelled && captureGeneration == gen else { break }
                    let decoded = AppleTalkPacketDecoder.decodeDatagram(
                        datagram,
                        timestamp: Date(),
                        interface: ifaceSpec,
                        id: self.nextID
                    )
                    self.appendPacket(decoded)
                } else {
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
        } catch is CancellationError {
            if captureGeneration == gen {
                self.statusMessage = "Stopped."
            }
        } catch {
            if captureGeneration == gen {
                self.errorMessage = PlatinumForm.friendlyError(error)
                self.statusMessage = "Capture failed on \(ifaceLabel)."
            }
        }
        if isOpen {
            await io.close()
        }
        if captureGeneration == gen {
            self.isCapturing = false
        }
    }

    private func appendPacket(_ packet: DecodedAppleTalkPacket) {
        nextID = max(nextID + 1, packet.id + 1)
        totalCapturedCount += 1
        packets.append(packet)
        if packets.count > Self.maxPackets {
            let overflow = packets.count - Self.maxPackets
            packets.removeFirst(overflow)
            if let sel = selectedPacketID, !packets.contains(where: { $0.id == sel }) {
                selectedPacketID = nil
            }
        }
        if autoScroll {
            needsScrollToBottom = true
        }
    }

    // MARK: - Export & Clipboard Helpers

    func summaryText(for packet: DecodedAppleTalkPacket) -> String {
        var lines: [String] = [
            "#\(packet.id)  \(formatTimestamp(packet.timestamp))  \(packet.protocolKind.displayLabel)  \(packet.sourceAddress) -> \(packet.destinationAddress)  (\(packet.length) bytes)",
            "Summary: \(packet.summary)",
        ]
        for detail in packet.details {
            lines.append("  \(detail.field): \(detail.value)")
        }
        return lines.joined(separator: "\n")
    }

    func exportText() -> String {
        let visible = filteredPackets
        guard !visible.isEmpty else { return "" }
        var lines: [String] = [
            "#     TIME          PROTO  SOURCE -> DESTINATION              LEN  SUMMARY"
        ]
        lines.reserveCapacity(visible.count + 1)
        for p in visible {
            let ts = formatTimestamp(p.timestamp)
            let proto = p.protocolKind.displayLabel.padding(toLength: 5, withPad: " ", startingAt: 0)
            let endpoints = "\(p.sourceAddress) -> \(p.destinationAddress)".padding(toLength: 32, withPad: " ", startingAt: 0)
            lines.append("#\(p.id)\t\(ts)  \(proto)  \(endpoints)  \(p.length)B  \(p.summary)")
        }
        return lines.joined(separator: "\n")
    }

    func copyToClipboard(_ text: String) {
        PlatformBridge.copyToClipboard(text)
    }

    // MARK: - Demo Seeding (Visual QA / Screenshots)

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
