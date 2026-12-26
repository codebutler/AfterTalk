// TalkPingCommand.swift
// AfterTalkCLI
//
// AppleTalk Echo Protocol (AEP) ping subcommand (`aft talk ping`)

import ArgumentParser
import Dispatch
import Foundation
import AppleTalkCore
import AFPProtocol
import AFPSession
import Shared

extension TalkCommand {
    // MARK: - Ping Subcommand (AEP)

    struct Ping: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "ping",
            abstract: "Send AppleTalk Echo Protocol (AEP) requests to a node or NBP entity"
        )

        @OptionGroup var parent: TalkCommand

        @Argument(help: "AppleTalk address (net.node or net.node.socket) or NBP name (e.g., Mac7 or Mac7:AFPServer@*)")
        var target: String

        @Option(name: [.short, .long], help: "Number of echo requests to send (default: 4; 0 for unlimited)")
        var count: Int = 4

        @Option(name: .long, help: "Interval between echo requests in seconds (default: 1.0)")
        var interval: Double = 1.0

        @Option(name: [.short, .long], help: "Echo data payload size in bytes, 0-585 (default: 32)")
        var size: Int = AEPConstants.defaultPingPayloadSize

        @Option(name: [.short, .long], help: "Reply timeout per request in seconds (default: 2.0)")
        var timeout: Double = 2.0

        @Option(name: .long, help: "Local AppleTalk node ID override (1-254, optional)")
        var localNode: UInt8?

        func validate() throws {
            if count < 0 {
                throw ValidationError("--count must be 0 (unlimited) or a positive integer.")
            }
            if interval < 0 || !interval.isFinite {
                throw ValidationError("--interval must be a non-negative number of seconds.")
            }
            if timeout <= 0 || !timeout.isFinite {
                throw ValidationError("--timeout must be a positive number of seconds.")
            }
            if !(0...AEPConstants.maxDataSize).contains(size) {
                throw ValidationError("--size must be between 0 and \(AEPConstants.maxDataSize) bytes (DDP maximum is \(DDPConstants.maxPayloadSize) bytes including the 1-byte AEP function code).")
            }
            if let localNode, localNode == 0 || localNode == 0xFF {
                throw ValidationError("--local-node must be between 1 and 254.")
            }
            if AEPPingTarget.parse(target) == nil {
                throw ValidationError("Invalid target '\(target)'. Use net.node, net.node.socket, or an NBP name (e.g., Mac7 or Mac7:AFPServer@*).")
            }
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            guard let parsedTarget = AEPPingTarget.parse(target) else {
                throw ValidationError("Invalid target '\(target)'.")
            }

            let clientSocket = AEPConstants.defaultClientSocket
            let transport = parent.resolveTransport()
            let interfaceLabel: String
            let interfaceSpec: String
            let io: AppleTalkDatagramIO

            switch transport {
            case .tcp:
                throw ServiceFactoryError.discoveryNotSupported
            case .etherTalk(let iface):
                interfaceLabel = iface
                interfaceSpec = parent.root.globalOptions.receiveInterface.map { "\(iface),\($0)" } ?? iface
                #if os(macOS)
                if parent.root.globalOptions.mode == .xpc {
                    io = XPCDDPDatagramIO(socket: clientSocket)
                } else {
                    io = LocalAppleTalkService()
                }
                #else
                io = LocalAppleTalkService()
                #endif
            case .ltoUDP(let group, let port):
                interfaceLabel = LToUDPConstants.interfaceString(group: group, port: port)
                interfaceSpec = interfaceLabel
                io = LToUDPService(group: group, port: port, preferredNode: localNode)
            case .aurp(let peerHost, let peerPort, let localPort):
                interfaceLabel = AURPConstants.interfaceString(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
                interfaceSpec = interfaceLabel
                io = AURPTunnelService(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
            case .tashTalk(let device):
                interfaceLabel = TashTalkConstants.interfaceString(device: device)
                interfaceSpec = interfaceLabel
                io = TashTalkService(devicePath: device, preferredNode: localNode)
            }

            try await io.open(interface: interfaceSpec, promiscuous: true)
            do {
                let (acquiredAddress, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                    interface: interfaceLabel,
                    io: io,
                    replySocket: clientSocket,
                    fetchZoneList: false,
                    probeTimeout: .milliseconds(350)
                )

                var localAddress = acquiredAddress
                if let explicitNode = localNode, !(io is any AppleTalkSelfAddressingIO) {
                    localAddress = AppleTalkAddress(network: localAddress.network, node: explicitNode, socket: 0)
                    try await io.setLocalAddress(network: localAddress.network, node: explicitNode)
                }

                let (resolvedAddress, resolvedNBPName) = try await AEPPingClient.resolveTarget(
                    parsedTarget,
                    io: io,
                    localAddress: localAddress,
                    replySocket: clientSocket,
                    router: discovery.router,
                    timeout: .seconds(3)
                )

                let headerTarget: String
                if let nbp = resolvedNBPName {
                    headerTarget = "\(nbp.sanitizedForDisplay()) (\(resolvedAddress))"
                } else {
                    headerTarget = "\(resolvedAddress)"
                }
                print("PING \(headerTarget): \(size) data bytes (\(size + 1) DDP bytes)")
                fflush(nil)

                let config = AEPPingConfiguration(
                    count: count == 0 ? nil : count,
                    interval: Self.duration(fromSeconds: interval),
                    timeout: Self.duration(fromSeconds: timeout),
                    payloadSize: size,
                    sourceSocket: clientSocket
                )

                let client = AEPPingClient(io: io)
                let replies = try await runPingWithSignalHandling(
                    client: client,
                    target: resolvedAddress,
                    configuration: config
                )

                await io.close()

                let stats = AEPPingStatistics(target: resolvedAddress, replies: replies)
                printSummary(stats)
                fflush(nil)

                if stats.received == 0 {
                    throw ExitCode(1)
                }
            } catch {
                await io.close()
                throw error
            }
        }

        private func runPingWithSignalHandling(
            client: AEPPingClient,
            target: AppleTalkAddress,
            configuration: AEPPingConfiguration
        ) async throws -> [AEPPingReply] {
            let task = Task<[AEPPingReply], Error> {
                var collected: [AEPPingReply] = []
                for try await reply in client.pingStream(target: target, configuration: configuration) {
                    collected.append(reply)
                    if let responder = reply.responder, let rttMs = reply.roundTripMilliseconds {
                        print("\(reply.ddpPayloadSize) bytes from \(responder): aep_seq=\(reply.sequence) time=\(String(format: "%.2f", rttMs)) ms")
                    } else {
                        print("Request timeout for aep_seq \(reply.sequence)")
                    }
                    fflush(nil)
                }
                return collected
            }

            signal(SIGINT, SIG_IGN)
            signal(SIGTERM, SIG_IGN)
            let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
            let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
            sigInt.setEventHandler { task.cancel() }
            sigTerm.setEventHandler { task.cancel() }
            sigInt.resume()
            sigTerm.resume()
            defer {
                sigInt.cancel()
                sigTerm.cancel()
                signal(SIGINT, SIG_DFL)
                signal(SIGTERM, SIG_DFL)
            }

            return try await task.value
        }

        private func printSummary(_ stats: AEPPingStatistics) {
            print("")
            print("--- \(stats.target) aep ping statistics ---")
            print("\(stats.transmitted) packets transmitted, \(stats.received) packets received, \(String(format: "%.1f", stats.packetLossPercent))% packet loss")
            if let minMs = stats.minRTTMilliseconds,
               let avgMs = stats.avgRTTMilliseconds,
               let maxMs = stats.maxRTTMilliseconds {
                print("round-trip min/avg/max = \(String(format: "%.2f", minMs))/\(String(format: "%.2f", avgMs))/\(String(format: "%.2f", maxMs)) ms")
            }
        }

        private static func duration(fromSeconds seconds: Double) -> Duration {
            .nanoseconds(Int64((seconds * 1_000_000_000.0).rounded()))
        }
    }
}
