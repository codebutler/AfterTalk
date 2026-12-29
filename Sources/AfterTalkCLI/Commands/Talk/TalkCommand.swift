// TalkCommand.swift
// AfterTalkCLI
//
// AppleTalk network operations (discovery, address resolution)

import ArgumentParser
import Dispatch
import Foundation
import AppleTalkCore
import AFPProtocol
import AFPSession
import Shared

// MARK: - Talk Command (AppleTalk operations)

struct TalkCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "talk",
        abstract: "AppleTalk network operations",
        subcommands: [Discover.self, Zones.self, Resolve.self, Ping.self, Info.self, Sniff.self, TashTalk.self, ARAP.self, DialIn.self]
    )

    @OptionGroup var root: AFTCommand

    @Option(name: [.short, .long], help: "Ethernet interface (default: system default route)")
    var interface: String?

    @Flag(name: .long, help: "Use zero-privilege LocalTalk over UDP (239.192.76.84:1954)")
    var ltoudp: Bool = false

    @Option(name: .long, help: "LToUDP multicast group[:port] (default: 239.192.76.84:1954)")
    var ltoudpGroup: String?

    @Option(name: .long, help: "AURP tunnel peer host[:port] (default port: 387)")
    var aurp: String?

    @Option(name: .long, help: "Local UDP port for AURP peering (default: 387)")
    var aurpLocalPort: UInt16 = AURPConstants.defaultPort

    @Option(name: .long, help: "TashTalk USB serial device path or 'auto' for v2 Self-ID discovery (e.g. /dev/cu.usbserial-... or auto)")
    var serialDevice: String?

    @Option(name: .long, help: "Transport: ethertalk, ltoudp, tashtalk, or aurp")
    var transport: String?

    /// Resolve the interface to use, preferring explicit option, then default route.
    func resolveInterface() -> String {
        if let explicit = interface {
            return explicit
        }
        return NetworkInterfaces.defaultEthernetInterface()
    }

    /// Create NetworkTransport from options
    func resolveTransport() -> NetworkTransport {
        if let aurpSpec = aurp, let parsed = AURPConstants.parseSpec(aurpSpec) {
            return .aurp(
                peerHost: parsed.peerHost,
                peerPort: parsed.peerPort,
                localPort: aurpLocalPort
            )
        }
        if let dev = serialDevice, !dev.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmed = dev.trimmingCharacters(in: .whitespacesAndNewlines)
            let path = TashTalkConstants.isAutoSpec(trimmed)
                ? TashTalkConstants.autoDeviceToken
                : (TashTalkConstants.parseSpec(trimmed) ?? trimmed)
            return .tashTalk(device: path)
        }
        if transport?.lowercased() == "tashtalk" {
            let candidate = interface.flatMap { TashTalkConstants.parseSpec($0) ?? $0 }
                ?? TashTalkConstants.autoDeviceToken
            return .tashTalk(device: candidate)
        }
        if let explicitIface = interface, TashTalkConstants.isTashTalkInterface(explicitIface),
           let devPath = TashTalkConstants.parseSpec(explicitIface) {
            return .tashTalk(device: devPath)
        }
        if ltoudp || ltoudpGroup != nil || transport?.lowercased() == "ltoudp" {
            if let spec = ltoudpGroup, let parsed = LToUDPConstants.parseSpec(spec) {
                return .ltoUDP(group: parsed.group, port: parsed.port)
            }
            return .ltoUDP()
        }
        return .etherTalk(interface: resolveInterface())
    }
}
