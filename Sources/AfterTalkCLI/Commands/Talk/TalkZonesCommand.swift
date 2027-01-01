// TalkZonesCommand.swift
// AfterTalkCLI
//
// AppleTalk RTMP/ZIP zone discovery subcommand (`aft talk zones`)

import ArgumentParser
import Dispatch
import Foundation
import AppleTalkCore
import AFPProtocol
import AFPSession
import Shared
import Utilities

extension TalkCommand {
    // MARK: - Zones Subcommand

    struct Zones: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "zones",
            abstract: "Discover AppleTalk router and zones via RTMP/ZIP"
        )

        @OptionGroup var parent: TalkCommand

        @Flag(name: .long, help: "List only zones on the local cable (ZIP GetLocalZones)")
        var localOnly: Bool = false

        @Option(name: .long, help: "Discovery timeout in seconds (default: 2.0)")
        var timeout: Double = 2.0

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let probeMs = wholeMilliseconds(seconds: timeout * 0.35, atLeast: 0.25)
            let queryMs = wholeMilliseconds(seconds: timeout * 0.65, atLeast: 0.6)
            let (localAddr, discovery) = try await withAppleTalkClient(
                transport: parent.resolveTransport(),
                mode: parent.root.globalOptions.mode,
                replySocket: 0x20,
                receiveInterface: parent.root.globalOptions.receiveInterface,
                setup: AppleTalkClientSetup(
                    zones: localOnly ? .local : .all,
                    probeTimeout: .milliseconds(probeMs),
                    queryTimeout: .milliseconds(queryMs)
                )
            ) { ($0.address, $0.discovery) }

            guard let router = discovery.router else {
                print("No AppleTalk router found (no zones on local network; local address \(localAddr.network).\(localAddr.node)).")
                return
            }

            print("Router:  \(router.address.network).\(router.address.node) (\(router.isExtended ? "Phase 2 extended" : "Phase 1"))")
            print("Network: \(router.networkRange.start)-\(router.networkRange.end) (local \(localAddr.network).\(localAddr.node))")
            if let myZone = discovery.myZone {
                print("My Zone: \(myZone.sanitizedForDisplay())")
            }

            if discovery.zones.isEmpty {
                print("Zones:   (none)")
            } else {
                let heading = localOnly ? "Local Zones" : "Zones"
                print("\(heading) (\(discovery.zones.count)):")
                for zone in discovery.zones {
                    let isMine = discovery.myZone.map { AppleTalkNameCodec.equalsCaseInsensitive($0, zone) } ?? false
                    let marker = isMine ? "*" : " "
                    print("  \(marker) \(zone.sanitizedForDisplay())")
                }
            }
        }
    }
}
