// AppleTalkPingService.swift
// AfterTalkGUI
//
// In-app AppleTalk Echo Protocol (AEP) ping service (`aft talk ping`)
// wrapping `AEPPingClient` for AppleTalkToolsScreen.

import Foundation
import AppleTalkCore
import AFPProtocol
import SwiftImGui

@MainActor
final class AppleTalkPingService {
    @State var target: String = ""
    @State var countText: String = "4"
    @State var continuous: Bool = false
    @State var payloadSizeText: String = "\(AEPConstants.defaultPingPayloadSize)"
    @State var intervalText: String = "1.0"
    @State var timeoutText: String = "2.0"
    @State var autoScroll: Bool = true

    @State var isPinging: Bool = false
    @State var resolvedTargetLabel: String = ""
    @State var resolvedAddress: AppleTalkAddress? = nil
    @State var replies: [AEPPingReply] = []
    @State var statusMessage: String = ""
    @State var errorMessage: String = ""

    var needsScrollToBottom: Bool = false

    private var pingTask: Task<Void, Never>?
    private var pingGeneration: UInt64 = 0

    var statistics: AEPPingStatistics? {
        guard let targetAddr = resolvedAddress, !replies.isEmpty else { return nil }
        return AEPPingStatistics(target: targetAddr, replies: replies)
    }

    func start(
        transport: AppleTalkToolTransportSpec,
        localNode: UInt8
    ) {
        let query = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            errorMessage = "Enter an AppleTalk address (65280.128) or NBP name (Mac7)."
            return
        }

        guard let parsedTarget = AEPPingTarget.parse(query) else {
            errorMessage = "Invalid AppleTalk target '\(query)'."
            return
        }

        let parsedSize = Int(payloadSizeText.trimmingCharacters(in: .whitespacesAndNewlines))
            ?? AEPConstants.defaultPingPayloadSize
        guard (0...AEPConstants.maxDataSize).contains(parsedSize) else {
            errorMessage = "Payload size must be between 0 and \(AEPConstants.maxDataSize) bytes."
            return
        }

        let parsedCount: Int?
        if continuous {
            parsedCount = nil
        } else {
            guard let c = Int(countText.trimmingCharacters(in: .whitespacesAndNewlines)), c > 0 else {
                errorMessage = "Count must be a positive integer (or enable Continuous)."
                return
            }
            parsedCount = c
        }

        guard let intervalSec = Double(intervalText.trimmingCharacters(in: .whitespacesAndNewlines)),
              intervalSec >= 0.05 else {
            errorMessage = "Interval must be at least 0.05 seconds."
            return
        }

        guard let timeoutSec = Double(timeoutText.trimmingCharacters(in: .whitespacesAndNewlines)),
              timeoutSec >= 0.1 else {
            errorMessage = "Timeout must be at least 0.1 seconds."
            return
        }

        let ifaceSpec = transport.interfaceSpec
        let ifaceLabel = transport.displayLabel
        let clientSocket = AEPConstants.defaultClientSocket

        pingTask?.cancel()
        pingGeneration &+= 1
        let gen = pingGeneration
        isPinging = true
        errorMessage = ""
        resolvedTargetLabel = ""
        resolvedAddress = nil
        replies = []
        statusMessage = "Resolving \(query) on \(ifaceLabel)..."

        pingTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let io = transport.makeDatagramIO(socket: clientSocket, preferredNode: localNode)
            var isOpen = false

            do {
                try await io.open(interface: ifaceSpec, promiscuous: true)
                isOpen = true
                guard !Task.isCancelled, self.pingGeneration == gen else { throw CancellationError() }

                let (acquired, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                    interface: ifaceSpec,
                    io: io,
                    replySocket: clientSocket,
                    fetchZoneList: false,
                    probeTimeout: .milliseconds(350)
                )
                guard !Task.isCancelled, self.pingGeneration == gen else { throw CancellationError() }

                var localAddress = acquired
                if !(io is any AppleTalkSelfAddressingIO) && localNode != 1 {
                    localAddress = AppleTalkAddress(network: localAddress.network, node: localNode, socket: 0)
                    try await io.setLocalAddress(network: localAddress.network, node: localNode)
                }

                let (resolvedAddr, resolvedNBPName) = try await AEPPingClient.resolveTarget(
                    parsedTarget,
                    io: io,
                    localAddress: localAddress,
                    replySocket: clientSocket,
                    router: discovery.router,
                    timeout: .seconds(3)
                )
                guard !Task.isCancelled, self.pingGeneration == gen else { throw CancellationError() }

                self.resolvedAddress = resolvedAddr
                if let nbp = resolvedNBPName {
                    self.resolvedTargetLabel = "\(nbp) (\(resolvedAddr))"
                } else {
                    self.resolvedTargetLabel = "\(resolvedAddr)"
                }
                self.statusMessage = "Pinging \(self.resolvedTargetLabel) (\(parsedSize) B data)..."

                let config = AEPPingConfiguration(
                    count: parsedCount,
                    interval: Self.duration(fromSeconds: intervalSec),
                    timeout: Self.duration(fromSeconds: timeoutSec),
                    payloadSize: parsedSize,
                    sourceSocket: clientSocket
                )

                let client = AEPPingClient(io: io)
                let stream = client.pingStream(target: resolvedAddr, configuration: config)
                for try await reply in stream {
                    if Task.isCancelled || self.pingGeneration != gen { break }
                    self.replies.append(reply)
                    self.needsScrollToBottom = true
                }

                if self.pingGeneration == gen {
                    if Task.isCancelled {
                        self.statusMessage = "Stopped."
                    } else if let stats = self.statistics {
                        self.statusMessage = "Done — \(stats.received)/\(stats.transmitted) replies received."
                    } else {
                        self.statusMessage = "Done."
                    }
                }
            } catch is CancellationError {
                if self.pingGeneration == gen {
                    self.statusMessage = "Stopped."
                }
            } catch {
                if self.pingGeneration == gen {
                    self.errorMessage = PlatinumForm.friendlyError(error)
                    self.statusMessage = "Ping failed."
                }
            }

            if isOpen {
                await io.close()
            }
            if self.pingGeneration == gen {
                self.isPinging = false
            }
        }
    }

    func stop() {
        pingGeneration &+= 1
        pingTask?.cancel()
        pingTask = nil
        if isPinging {
            isPinging = false
            statusMessage = "Stopped."
        }
    }

    func clear() {
        stop()
        replies = []
        resolvedTargetLabel = ""
        resolvedAddress = nil
        statusMessage = ""
        errorMessage = ""
    }

    func copyToClipboard(_ text: String) {
        PlatformBridge.copyToClipboard(text)
    }

    func formattedStatsLine() -> String {
        guard let stats = statistics else { return "" }
        let lossStr = String(format: "%.1f%%", stats.packetLossPercent)
        var line = "\(stats.transmitted) sent, \(stats.received) received, \(lossStr) loss"
        if let minMs = stats.minRTTMilliseconds,
           let avgMs = stats.avgRTTMilliseconds,
           let maxMs = stats.maxRTTMilliseconds {
            line += String(format: "  —  RTT min/avg/max: %.2f / %.2f / %.2f ms", minMs, avgMs, maxMs)
        }
        return line
    }

    func exportLogText() -> String {
        var lines: [String] = []
        if !resolvedTargetLabel.isEmpty {
            lines.append("PING \(resolvedTargetLabel)")
        }
        for reply in replies {
            if let rtt = reply.roundTripMilliseconds, let from = reply.responder {
                lines.append(String(
                    format: "%d bytes from %@: aep_seq=%u time=%.2f ms",
                    reply.ddpPayloadSize,
                    from.description,
                    reply.sequence,
                    rtt
                ))
            } else {
                lines.append("Request timeout for aep_seq=\(reply.sequence)")
            }
        }
        let statsLine = formattedStatsLine()
        if !statsLine.isEmpty {
            lines.append("--- \(statsLine) ---")
        }
        return lines.joined(separator: "\n")
    }

    /// Populate deterministic demo replies for automated screenshot capture.
    func seedDemo() {
        stop()
        target = "Mac7"
        countText = "4"
        continuous = false
        payloadSizeText = "32"
        intervalText = "1.0"
        timeoutText = "2.0"
        errorMessage = ""
        let targetAddr = AppleTalkAddress(network: 65280, node: 226, socket: AEPConstants.echoerSocket)
        resolvedAddress = targetAddr
        resolvedTargetLabel = "Mac7:AFPServer@* (65280.226.4)"
        replies = [
            AEPPingReply(sequence: 1, target: targetAddr, responder: targetAddr, payloadSize: 32, roundTripTime: .microseconds(1840)),
            AEPPingReply(sequence: 2, target: targetAddr, responder: targetAddr, payloadSize: 32, roundTripTime: .microseconds(1420)),
            AEPPingReply(sequence: 3, target: targetAddr, responder: targetAddr, payloadSize: 32, roundTripTime: .microseconds(1560)),
            AEPPingReply(sequence: 4, target: targetAddr, responder: targetAddr, payloadSize: 32, roundTripTime: .microseconds(1390)),
        ]
        statusMessage = "Done — 4/4 replies received."
    }

    private static func duration(fromSeconds seconds: Double) -> Duration {
        let clamped = max(0, seconds)
        let wholeSeconds = Int64(clamped)
        let nanos = Int64(((clamped - Double(wholeSeconds)) * 1_000_000_000.0).rounded())
        return .seconds(wholeSeconds) + .nanoseconds(nanos)
    }
}
