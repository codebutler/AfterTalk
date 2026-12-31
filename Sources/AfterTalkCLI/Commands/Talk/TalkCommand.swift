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

    @OptionGroup var link: AppleTalkLinkOptions

    @Option(name: .long, help: "Transport: ethertalk, ltoudp, tashtalk, or aurp")
    var transport: String?

    /// Create NetworkTransport from options
    func resolveTransport() throws -> NetworkTransport {
        try link.resolve(transport: transport)
    }
}
