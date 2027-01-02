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

/// Captures AppleTalk packets for the Packet Monitor tab.
@MainActor
final class AppleTalkPacketMonitorService: Sendable {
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

    var nextID: UInt64 = 1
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

    func appendPacket(_ packet: DecodedAppleTalkPacket) {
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
}
