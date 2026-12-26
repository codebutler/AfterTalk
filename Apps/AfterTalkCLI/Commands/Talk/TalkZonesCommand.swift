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

            let transport = parent.resolveTransport()
            let interface: String
            let io: AppleTalkDatagramIO

            switch transport {
            case .tcp:
                throw ServiceFactoryError.discoveryNotSupported
            case .etherTalk(let iface):
                interface = iface
                #if os(macOS)
                if parent.root.globalOptions.mode == .xpc {
                    io = XPCDDPDatagramIO(socket: 0x20)
                } else {
                    io = LocalAppleTalkService()
                }
                #else
                io = LocalAppleTalkService()
                #endif
            case .ltoUDP(let group, let port):
                interface = LToUDPConstants.interfaceString(group: group, port: port)
                io = LToUDPService(group: group, port: port)
            case .aurp(let peerHost, let peerPort, let localPort):
                interface = AURPConstants.interfaceString(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
                io = AURPTunnelService(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
            case .tashTalk(let device):
                interface = TashTalkConstants.interfaceString(device: device)
                io = TashTalkService(devicePath: device)
            }

            let interfaceSpec: String
            if case .etherTalk = transport, let rx = parent.root.globalOptions.receiveInterface {
                interfaceSpec = "\(interface),\(rx)"
            } else {
                interfaceSpec = interface
            }

            try await io.open(interface: interfaceSpec, promiscuous: true)
            do {
                let probeMs = max(250, Int((timeout * 350.0).rounded()))
                let queryMs = max(600, Int((timeout * 650.0).rounded()))
                let (localAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                    interface: interface,
                    io: io,
                    replySocket: 0x20,
                    fetchZoneList: true,
                    localOnlyZones: localOnly,
                    probeTimeout: .milliseconds(probeMs),
                    queryTimeout: .milliseconds(queryMs)
                )
                await io.close()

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
            } catch {
                await io.close()
                throw error
            }
        }
    }
}
