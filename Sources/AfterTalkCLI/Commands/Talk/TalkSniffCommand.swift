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
import Utilities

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
            let transport = try parent.resolveTransport()
            do {
                try AppleTalkDatagramOpener.validatePromiscuousCapture(
                    transport: transport,
                    mode: parent.root.globalOptions.mode
                )
            } catch {
                throw ValidationError(error.localizedDescription)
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

            let transport = try parent.resolveTransport()
            try AppleTalkDatagramOpener.validatePromiscuousCapture(
                transport: transport,
                mode: parent.root.globalOptions.mode
            )
            let timeFormatter = DateFormatter()
            timeFormatter.dateFormat = "HH:mm:ss.SSS"

            let opened = try await AppleTalkDatagramOpener.open(
                transport: transport,
                mode: parent.root.globalOptions.mode,
                replySocket: 0x20,
                receiveInterface: parent.root.globalOptions.receiveInterface,
                promiscuous: true
            )
            try await withCleanup({ await opened.io.close() }) {
                if let localIO = opened.localEtherTalk {
                    printHeader(interface: opened.interface, mode: "raw EtherTalk frames", filter: allowedProtocols)
                    try await runFrameLoop(
                        io: localIO,
                        interface: opened.interface,
                        allowedProtocols: allowedProtocols,
                        timeFormatter: timeFormatter
                    )
                } else {
                    let modeDesc: String
                    switch transport {
                    case .etherTalk: modeDesc = "AppleTalk DDP"
                    case .ltoUDP: modeDesc = "LocalTalk over UDP DDP"
                    case .aurp: modeDesc = "AURP tunnel DDP"
                    case .tashTalk: modeDesc = "TashTalk LocalTalk DDP"
                    case .tcp: modeDesc = "AppleTalk DDP"
                    }
                    printHeader(interface: opened.interface, mode: modeDesc, filter: allowedProtocols)
                    try await runDatagramLoop(
                        io: opened.io,
                        interface: opened.interface,
                        allowedProtocols: allowedProtocols,
                        timeFormatter: timeFormatter
                    )
                }
            }
        }

        private func printHeader(interface: String, mode: String, filter: Set<AppleTalkPacketProtocol>) {
            let filterDesc = filter.isEmpty
                ? "all"
                : filter.map(\.displayLabel).sorted().joined(separator: ",")
            print("Sniffing AppleTalk on \(interface) (\(mode), filter: \(filterDesc))... (Ctrl+C to stop)")
            print("TIME          PROTO  SRC -> DST                        SUMMARY")
            fflush(nil)
        }

        private func runFrameLoop(
            io: LocalAppleTalkService,
            interface: String,
            allowedProtocols: Set<AppleTalkPacketProtocol>,
            timeFormatter: Foundation.DateFormatter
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
            io: any AppleTalkDatagramIO,
            interface: String,
            allowedProtocols: Set<AppleTalkPacketProtocol>,
            timeFormatter: Foundation.DateFormatter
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

        private func printPacket(_ packet: DecodedAppleTalkPacket, timeFormatter: Foundation.DateFormatter) {
            let ts = timeFormatter.string(from: packet.timestamp)
            let proto = padRight(packet.protocolKind.displayLabel, to: 5)
            let endpoints = padRight("\(packet.sourceAddress) -> \(packet.destinationAddress)", to: 32)
            print("\(ts)  \(proto)  \(endpoints)  \(packet.summary.sanitizedForDisplay())")
            if hex {
                for line in packet.formattedHexDump().split(separator: "\n", omittingEmptySubsequences: false) {
                    print("    \(line)")
                }
            }
            fflush(nil)
        }

        private func padRight(_ text: String, to width: Int) -> String {
            if text.count >= width { return text }
            return text + String(repeating: " ", count: width - text.count)
        }
    }
}
