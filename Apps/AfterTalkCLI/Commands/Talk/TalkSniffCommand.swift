// TalkSniffCommand.swift
// AfterTalkCLI
//
// Live AppleTalk packet sniffer and dissector subcommand (`aft talk sniff`)

import ArgumentParser
import Dispatch
import Foundation
import AppleTalkCore
import AFPProtocol
import AFPSession
import Shared

extension TalkCommand {
    // MARK: - Sniff Subcommand

    struct Sniff: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "sniff",
            abstract: "Live AppleTalk packet sniffer and protocol dissector"
        )

        @OptionGroup var parent: TalkCommand

        @Option(name: .long, help: "Comma-separated protocol filter (aarp,rtmp,zip,nbp,atp,asp,pap,aep,adsp,ddp)")
        var filter: String?

        @Option(name: [.short, .long], help: "Stop after capturing N matching packets")
        var count: Int?

        @Flag(name: .long, help: "Print formatted hex and ASCII payload dump for each packet")
        var hex: Bool = false

        func validate() throws {
            if let count, count <= 0 {
                throw ValidationError("--count must be a positive integer.")
            }
            if let filter {
                let (_, invalid) = AppleTalkPacketProtocol.parseFilterList(filter)
                if !invalid.isEmpty {
                    let valid = AppleTalkPacketProtocol.allCases.map(\.rawValue).joined(separator: ",")
                    throw ValidationError("Unknown protocol(s) in --filter: \(invalid.joined(separator: ", ")). Valid values: \(valid)")
                }
            }
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let allowedProtocols: Set<AppleTalkPacketProtocol>
            if let filter {
                allowedProtocols = AppleTalkPacketProtocol.parseFilterList(filter).protocols
            } else {
                allowedProtocols = []
            }

            let transport = parent.resolveTransport()
            let timeFormatter = DateFormatter()
            timeFormatter.dateFormat = "HH:mm:ss.SSS"

            let interfaceLabel: String
            switch transport {
            case .tcp:
                throw ServiceFactoryError.discoveryNotSupported
            case .etherTalk(let iface):
                interfaceLabel = iface
                let interfaceSpec = parent.root.globalOptions.receiveInterface != nil
                    ? "\(iface),\(parent.root.globalOptions.receiveInterface!)"
                    : iface

                #if os(macOS)
                if parent.root.globalOptions.mode == .xpc {
                    let io = XPCDDPDatagramIO(socket: 0x20)
                    try await io.open(interface: interfaceSpec, promiscuous: true)
                    printHeader(interface: interfaceLabel, mode: "DDP via Helper", filter: allowedProtocols)
                    do {
                        try await runDatagramLoop(
                            io: io,
                            interface: interfaceLabel,
                            allowedProtocols: allowedProtocols,
                            timeFormatter: timeFormatter
                        )
                        await io.close()
                    } catch {
                        await io.close()
                        throw error
                    }
                    return
                }
                #endif

                let localIO = LocalAppleTalkService()
                try await localIO.open(interface: interfaceSpec, promiscuous: true)
                printHeader(interface: interfaceLabel, mode: "raw EtherTalk frames", filter: allowedProtocols)
                do {
                    try await runFrameLoop(
                        io: localIO,
                        interface: interfaceLabel,
                        allowedProtocols: allowedProtocols,
                        timeFormatter: timeFormatter
                    )
                    await localIO.close()
                } catch {
                    await localIO.close()
                    throw error
                }

            case .ltoUDP(let group, let port):
                interfaceLabel = LToUDPConstants.interfaceString(group: group, port: port)
                let io = LToUDPService(group: group, port: port)
                try await io.open(interface: interfaceLabel, promiscuous: true)
                printHeader(interface: interfaceLabel, mode: "LocalTalk over UDP DDP", filter: allowedProtocols)
                do {
                    try await runDatagramLoop(
                        io: io,
                        interface: interfaceLabel,
                        allowedProtocols: allowedProtocols,
                        timeFormatter: timeFormatter
                    )
                    await io.close()
                } catch {
                    await io.close()
                    throw error
                }

            case .aurp(let peerHost, let peerPort, let localPort):
                interfaceLabel = AURPConstants.interfaceString(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
                let io = AURPTunnelService(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
                try await io.open(interface: interfaceLabel, promiscuous: true)
                printHeader(interface: interfaceLabel, mode: "AURP tunnel DDP", filter: allowedProtocols)
                do {
                    try await runDatagramLoop(
                        io: io,
                        interface: interfaceLabel,
                        allowedProtocols: allowedProtocols,
                        timeFormatter: timeFormatter
                    )
                    await io.close()
                } catch {
                    await io.close()
                    throw error
                }

            case .tashTalk(let device):
                interfaceLabel = TashTalkConstants.interfaceString(device: device)
                let io = TashTalkService(devicePath: device)
                try await io.open(interface: interfaceLabel, promiscuous: true)
                printHeader(interface: interfaceLabel, mode: "TashTalk LocalTalk DDP", filter: allowedProtocols)
                do {
                    try await runDatagramLoop(
                        io: io,
                        interface: interfaceLabel,
                        allowedProtocols: allowedProtocols,
                        timeFormatter: timeFormatter
                    )
                    await io.close()
                } catch {
                    await io.close()
                    throw error
                }
            }
        }

        private func printHeader(interface: String, mode: String, filter: Set<AppleTalkPacketProtocol>) {
            let filterDesc = filter.isEmpty
                ? "all"
                : filter.map(\.displayLabel).sorted().joined(separator: ",")
            print("Sniffing AppleTalk on \(interface) (\(mode), filter: \(filterDesc))... (Ctrl+C to stop)")
            print("TIME          PROTO  SRC -> DST                        SUMMARY")
            try? FileHandle.standardOutput.synchronize()
        }

        private func runFrameLoop(
            io: LocalAppleTalkService,
            interface: String,
            allowedProtocols: Set<AppleTalkPacketProtocol>,
            timeFormatter: DateFormatter
        ) async throws {
            var nextID: UInt64 = 1
            var matched = 0

            while !Task.isCancelled {
                if let frame = try await io.readFrame() {
                    await io.clearPendingDatagrams()
                    guard let packet = AppleTalkPacketDecoder.decodeFrame(
                        frame,
                        timestamp: Date(),
                        interface: interface,
                        id: nextID
                    ) else {
                        continue
                    }
                    nextID += 1
                    guard allowedProtocols.isEmpty || allowedProtocols.contains(packet.protocolKind) else {
                        continue
                    }
                    printPacket(packet, timeFormatter: timeFormatter)
                    matched += 1
                    if let limit = count, matched >= limit {
                        break
                    }
                } else {
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
        }

        private func runDatagramLoop(
            io: AppleTalkDatagramIO,
            interface: String,
            allowedProtocols: Set<AppleTalkPacketProtocol>,
            timeFormatter: DateFormatter
        ) async throws {
            var nextID: UInt64 = 1
            var matched = 0

            while !Task.isCancelled {
                if let datagram = try await io.readDDP() {
                    let packet = AppleTalkPacketDecoder.decodeDatagram(
                        datagram,
                        timestamp: Date(),
                        interface: interface,
                        id: nextID
                    )
                    nextID += 1
                    guard allowedProtocols.isEmpty || allowedProtocols.contains(packet.protocolKind) else {
                        continue
                    }
                    printPacket(packet, timeFormatter: timeFormatter)
                    matched += 1
                    if let limit = count, matched >= limit {
                        break
                    }
                } else {
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
        }

        private func printPacket(_ packet: DecodedAppleTalkPacket, timeFormatter: DateFormatter) {
            let ts = timeFormatter.string(from: packet.timestamp)
            let proto = padRight(packet.protocolKind.displayLabel, to: 5)
            let endpoints = padRight("\(packet.sourceAddress) -> \(packet.destinationAddress)", to: 32)
            print("\(ts)  \(proto)  \(endpoints)  \(packet.summary.sanitizedForDisplay())")
            if hex {
                for line in packet.formattedHexDump().split(separator: "\n", omittingEmptySubsequences: false) {
                    print("    \(line)")
                }
            }
            try? FileHandle.standardOutput.synchronize()
        }

        private func padRight(_ text: String, to width: Int) -> String {
            if text.count >= width { return text }
            return text + String(repeating: " ", count: width - text.count)
        }
    }
}
