// ANACommand+CopyQuit.swift
// AfterTalkCLI
//
// `aft ana copy` (authentic ANA 4.0 / ARD 1.x `0x28`/`0x0F`/`0x2A`/`0x02` dual-fork push)
// and `aft ana quit` (authentic ANA 4.0 `0x41` Quit Applications).

import ArgumentParser
import Foundation
import AppleNetworkAssistant
import AfterTalkClient

extension ANACommand {

    // MARK: - aft ana copy <host> <local-paths...>

    struct Copy: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "copy",
            abstract: "Push local dual-fork files/folders (or MacBinary/BinHex) via ANA Copy Items (0x28/0x0F/0x2A/0x02)"
        )

        @OptionGroup var parent: ANACommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions

        @Option(
            name: [.short, .long],
            help: "Destination folder: desktop, top, system, extensions, control-panels, preferences, apple-menu, documents, fonts, startup, shutdown, or an HFS path (e.g. 'Macintosh HD:Apps')"
        )
        var dest: String = "desktop"

        @Option(
            name: .long,
            help: "Conflict policy when an item already exists on the workstation: 'cancel' (default) or 'replace'"
        )
        var conflict: String = "cancel"

        @Flag(name: .long, help: "Replace existing items with the same name (shorthand for --conflict replace)")
        var replace: Bool = false

        @Flag(name: .long, help: "Copy and Open: automatically open/launch the copied item on the workstation upon completion")
        var open: Bool = false

        @Flag(name: .long, help: "Do not auto-unwrap MacBinary (.bin) or BinHex (.hqx) files; push raw bytes instead")
        var rawArchive: Bool = false

        @Option(name: .long, help: "Optional 4-character Mac File Type override (e.g. APPL, TEXT) when copying a single file")
        var type: String?

        @Option(name: .long, help: "Optional 4-character Mac Creator Code override (e.g. ttxt) when copying a single file")
        var creator: String?

        @Option(name: .long, help: "Optional remote filename override when copying a single item")
        var name: String?

        @Flag(name: .long, help: "Enable per-block 16-bit rotating checksums in 0x0F packets")
        var checksum: Bool = false

        @Argument(help: "Workstation IPv4 address (for --transport udp) or AppleTalk NBP name / net.node.socket")
        var host: String

        @Argument(help: "One or more local file or folder paths (native forks, AppleDouble ._*, MacBinary .bin, or BinHex .hqx)")
        var paths: [String]

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            guard !paths.isEmpty else {
                throw ValidationError("Specify at least one local file or folder path to copy.")
            }

            let destination = ANACopyDestination.parse(dest)
            let effectivePolicy: ANACopyConflictPolicy
            if replace {
                effectivePolicy = .replace
            } else {
                switch conflict.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "replace", "overwrite":
                    effectivePolicy = .replace
                case "cancel", "fail", "skip":
                    effectivePolicy = .cancel
                default:
                    throw ValidationError("Invalid --conflict value '\(conflict)'. Expected 'cancel' or 'replace'.")
                }
            }

            var items: [ANACopyItem] = []
            items.reserveCapacity(paths.count)
            for path in paths {
                let item = try ANACopyItemLoader.load(
                    fromLocalPath: path,
                    overrideName: paths.count == 1 ? name : nil,
                    overrideType: paths.count == 1 ? type : nil,
                    overrideCreator: paths.count == 1 ? creator : nil,
                    unwrapArchives: !rawArchive
                )
                items.append(item)
            }

            let result = try await ANACommand.withConnectedSession(
                host: host,
                transport: transport,
                auth: auth,
                globalOptions: parent.root.globalOptions
            ) { session in
                try await session.copyItems(
                    items,
                    to: destination,
                    conflictPolicy: effectivePolicy,
                    copyAndOpen: open,
                    includeChecksum: checksum
                )
            }

            let itemNames = items.map(\.name).joined(separator: ", ")
            printLine("Copied \(result.itemsCopied) item(s) [\(itemNames)] to \(host) -> \(result.destination)")
            printLine("  Data fork:      \(result.totalDataForkBytes) B")
            printLine("  Resource fork:  \(result.totalResourceForkBytes) B")
            printLine("  Windows / Retx: \(result.windowsSent) / \(result.retransmittedPackets)")
            if result.replacedExisting {
                print("  Conflict:       Replaced existing item")
            }
            if result.openedAfterCopy {
                print("  Action:         Copy and Open requested")
            }
        }
    }

    // MARK: - aft ana quit <host>

    struct Quit: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "quit",
            abstract: "Quit all running applications on a vintage Mac (or log out on OS X ARD) via ANA 4.0 opcode 0x41"
        )

        @OptionGroup var parent: ANACommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions

        @Flag(name: .long, help: "Quit all running applications (authentic ANA 4.0 opcode 0x41 behavior; default)")
        var all: Bool = false

        @Option(name: .long, help: "Single application name (unsupported by ANA 4.0 0x41; use 'aft ppc quit' for single-app quit)")
        var app: String?

        @Argument(help: "Workstation IPv4 address (for --transport udp) or AppleTalk NBP name / net.node.socket")
        var host: String

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            if let specificApp = app?.trimmingCharacters(in: .whitespacesAndNewlines), !specificApp.isEmpty {
                throw ValidationError(
                    "ANA 4.0 wire protocol (opcode 0x41) only supports quitting all running applications. Omit --app (or pass --all) to quit all applications via ANA, or use Program Linking ('aft ppc' / 'ppc_send_event' aevt/quit) to quit '\(specificApp)' individually."
                )
            }

            let result = try await ANACommand.withConnectedSession(
                host: host,
                transport: transport,
                auth: auth,
                globalOptions: parent.root.globalOptions
            ) { session in
                try await session.quitApplications(.allApplications)
            }
            printLine("Quit applications on \(host): \(result.message)")
        }
    }
}
