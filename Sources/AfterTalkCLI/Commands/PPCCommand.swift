// PPCCommand.swift
// AfterTalkCLI
//
// Program Linking / PPC Toolbox (Remote Apple Events over ADSP & Mac OS 9 eppc://) CLI commands:
// - aft ppc hosts
// - aft ppc list <host>
// - aft ppc send <host> <app> <class> <id>
// - aft ppc dictionary <host> <app>
// - aft ppc action <host> <restart|shutdown|sleep|quit|empty-trash|open>

import ArgumentParser
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import AFPSession
import AppleTalkCore
import AFPProtocol
import AppleScriptEngine
import PPCToolbox
import Shared
import Utilities

/// Shared transport and authentication options for `aft ppc` subcommands.
struct PPCTransportOptions: ParsableArguments {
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

    @Option(name: .long, help: "TashTalk USB serial device path (e.g. /dev/cu.usbserial-...)")
    var serialDevice: String?

    @Option(name: .long, help: "Transport: ethertalk, ltoudp, tashtalk, or aurp")
    var transport: String?

    @Option(name: .long, help: "AppleTalk zone for NBP lookup (default: '*')")
    var zone: String = "*"

    @Option(name: .long, help: "Discovery timeout in seconds (default: 3)")
    var timeout: Double = 3.0

    func resolveInterface() -> String {
        if let explicit = interface, !explicit.isEmpty {
            return explicit
        }
        return NetworkInterfaces.defaultEthernetInterface()
    }

    func openDatagramIO(mode: RuntimeMode, replySocket: UInt8) async throws -> (io: any AppleTalkDatagramIO, localAddress: AppleTalkAddress, interfaceName: String) {
        let resolved: NetworkTransport
        do {
            resolved = try AppleTalkDatagramOpener.resolveTransport(
                interface: interface,
                ltoudp: ltoudp,
                ltoudpGroup: ltoudpGroup,
                aurp: aurp,
                aurpLocalPort: aurpLocalPort,
                serialDevice: serialDevice,
                transport: transport
            )
        } catch {
            throw ValidationError(error.localizedDescription)
        }
        let isEtherTalk: Bool
        if case .etherTalk = resolved { isEtherTalk = true } else { isEtherTalk = false }
        let opened = try await AppleTalkDatagramOpener.open(
            transport: resolved,
            mode: mode,
            replySocket: replySocket,
            promiscuous: true
        )
        let io = opened.io
        let iface = opened.interface

        let localAddr: AppleTalkAddress
        if let selfAddr = io as? any AppleTalkSelfAddressingIO,
           let acquired = await selfAddr.acquiredLocalAddress() {
            localAddr = AppleTalkAddress(network: acquired.network, node: acquired.node, socket: replySocket)
        } else {
            let net: UInt16 = 65280
            let node = UInt8.random(in: 1...253)
            try await io.setLocalAddress(network: net, node: node)
            localAddr = AppleTalkAddress(network: net, node: node, socket: replySocket)
        }

        if isEtherTalk, let configurable = io as? any AppleTalkRouterConfigurable {
            let router = await AppleTalkZoneDiscovery.probeRouter(
                io: io,
                replySocket: replySocket,
                timeout: .milliseconds(450)
            )
            await configurable.setRouter(router)
        }

        return (io, localAddr, iface)
    }

    /// Resolve a target host argument (either `net.node.socket` or an NBP `PPCToolBox` host name)
    /// into its AppleTalk internet socket address.
    func resolveHostAddress(
        _ host: String,
        io: any AppleTalkDatagramIO,
        localAddress: AppleTalkAddress,
        replySocket: UInt8
    ) async throws -> AppleTalkAddress {
        let parts = host.split(separator: ".")
        if parts.count == 3,
           let net = UInt16(parts[0]),
           let node = UInt8(parts[1]),
           let sock = UInt8(parts[2]) {
            return AppleTalkAddress(network: net, node: node, socket: sock)
        }

        let hosts = try await PPCClient.discoverHosts(
            io: io,
            localAddress: localAddress,
            replySocket: replySocket,
            zone: zone,
            timeout: .seconds(max(0.5, timeout))
        )
        if let match = hosts.first(where: { $0.name.lowercased() == host.lowercased() }) {
            return match.address
        }
        throw ValidationError("Could not find PPCToolBox host '\(host)' in zone '\(zone)'. Run 'aft ppc hosts' to list available hosts.")
    }
}

/// Shared Users & Groups / Guest authentication options for `aft ppc` subcommands.
struct PPCAuthOptions: ParsableArguments {
    @Option(name: [.short, .long], help: "Users & Groups username (omit for Guest access)")
    var user: String?

    @Flag(name: .long, help: "Read password from stdin (or set AFTERTALK_PASSWORD environment variable)")
    var passwordStdin: Bool = false

    func resolveAuth(fallbackUser: String? = nil) async throws -> PPCAuth {
        let effectiveUser = user ?? fallbackUser
        guard let effectiveUser, !effectiveUser.isEmpty else {
            return .guest
        }
        let password: String
        if passwordStdin {
            password = await TerminalHelpers.readLineAsync(strippingNewline: true) ?? ""
        } else if let envPass = ProcessInfo.processInfo.environment["AFTERTALK_PASSWORD"] {
            password = envPass
        } else {
            password = ""
        }
        return .registeredUser(username: effectiveUser, password: password)
    }
}

/// Parses an `eppc://` host argument. One that contains a password is refused, because every local
/// user can read it in the process list.
private func parseEPPCHost(_ host: String) throws -> EPPCURL {
    let url = try EPPCURL.parse(host)
    guard url.password == nil else {
        throw ValidationError("The eppc:// URL contains a password. Use --user with --password-stdin or AFTERTALK_PASSWORD instead.")
    }
    return url
}

// MARK: - Root `aft ppc` Command

struct PPCCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "ppc",
        abstract: "Program Linking / PPC Toolbox client (Remote Apple Events over ADSP & eppc://)",
        subcommands: [Hosts.self, List.self, Send.self, Dictionary.self, Action.self, Clipboard.self, Eval.self, Run.self]
    )

    @OptionGroup var root: AFTCommand

    // MARK: - aft ppc hosts

    struct Hosts: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "hosts",
            abstract: "Discover Classic Mac hosts advertising Program Linking (PPCToolBox) via NBP"
        )

        @OptionGroup var parent: PPCCommand
        @OptionGroup var tx: PPCTransportOptions

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let replySocket: UInt8 = 0x90
            let (io, localAddr, iface) = try await tx.openDatagramIO(
                mode: parent.root.globalOptions.mode,
                replySocket: replySocket
            )
            defer { Task { await io.close() } }

            let hosts = try await PPCClient.discoverHosts(
                io: io,
                localAddress: localAddr,
                replySocket: replySocket,
                zone: tx.zone,
                timeout: .seconds(max(0.5, tx.timeout))
            )

            if hosts.isEmpty {
                printLine("No PPCToolBox hosts found on \(iface) (zone '\(tx.zone)').")
                return
            }

            let nameW = max(4, hosts.map(\.name.count).max() ?? 4)
            let zoneW = max(4, hosts.map(\.zone.count).max() ?? 4)
            printLine("\(pad("HOST", to: nameW))  \(pad("ZONE", to: zoneW))  ADDRESS")
            printLine("\(String(repeating: "-", count: nameW))  \(String(repeating: "-", count: zoneW))  -------------")
            for host in hosts {
                printLine("\(pad(host.name, to: nameW))  \(pad(host.zone, to: zoneW))  \(host.addressString)")
            }
        }
    }

    // MARK: - aft ppc list <host>

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "list",
            abstract: "List linkable applications on a Classic Mac host (IPCListPorts)"
        )

        @OptionGroup var parent: PPCCommand
        @OptionGroup var tx: PPCTransportOptions

        @Argument(help: "Host NBP name, net.node.socket address, or eppc://host[:port] URL")
        var host: String

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let ports: [PortInfoRec]

            if host.lowercased().hasPrefix("eppc://") {
                let parsed = try parseEPPCHost(host)
                let client = try await EPPCClient.connect(host: parsed.host, port: parsed.port)
                defer { Task { await client.close() } }
                ports = try await client.listPorts()
            } else {
                let replySocket: UInt8 = 0x91
                let (io, localAddr, _) = try await tx.openDatagramIO(
                    mode: parent.root.globalOptions.mode,
                    replySocket: replySocket
                )
                defer { Task { await io.close() } }
                let targetAddr = try await tx.resolveHostAddress(host, io: io, localAddress: localAddr, replySocket: replySocket)
                ports = try await PPCClient.listPorts(on: targetAddr, over: io, localSocket: replySocket)
            }

            if ports.isEmpty {
                printLine("No linkable applications advertised on \(host).")
                return
            }

            let appW = max(11, ports.map(\.port.name.count).max() ?? 11)
            let kindW = max(12, ports.map(\.port.kind.summary.count).max() ?? 12)
            printLine("\(pad("APPLICATION", to: appW))  \(pad("CREATOR/TYPE", to: kindW))  AUTH")
            printLine("\(String(repeating: "-", count: appW))  \(String(repeating: "-", count: kindW))  --------")
            for info in ports {
                let authLabel = info.authRequired ? "Required" : "Guest OK"
                printLine("\(pad(info.port.name, to: appW))  \(pad(info.port.kind.summary, to: kindW))  \(authLabel)")
            }
        }
    }

    // MARK: - aft ppc send <host> <app> <class> <id>

    struct Send: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "send",
            abstract: "Send a raw Apple Event (4CC class & ID) to a linkable Classic Mac application"
        )

        @OptionGroup var parent: PPCCommand
        @OptionGroup var tx: PPCTransportOptions
        @OptionGroup var authOptions: PPCAuthOptions

        @Argument(help: "Host NBP name, net.node.socket address, or eppc://host[:port] URL")
        var host: String

        @Argument(help: "Target application name (e.g. Finder, SimpleText)")
        var app: String

        @Argument(help: "4-character Apple Event class (e.g. aevt, core, fndr, ascr)")
        var eventClass: String

        @Argument(help: "4-character Apple Event ID (e.g. oapp, quit, rest, getd)")
        var eventID: String

        @Option(name: .long, help: "Direct object ('----') as MacRoman 'TEXT'")
        var directText: String?

        @Option(name: .long, help: "Direct object ('----') as 32-bit signed integer ('long')")
        var directInt: Int32?

        @Option(name: .long, help: "Direct object ('----') as 4-character type code ('type')")
        var directType: String?

        @Flag(name: .long, help: "Fire-and-forget without waiting for an Apple Event reply")
        var noReply: Bool = false

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            guard let cls = AEFourCC(macRoman: eventClass) else {
                throw ValidationError("Event class '\(eventClass)' must be exactly 4 MacRoman characters.")
            }
            guard let eid = AEFourCC(macRoman: eventID) else {
                throw ValidationError("Event ID '\(eventID)' must be exactly 4 MacRoman characters.")
            }

            var params: [AERecordField] = []
            if let text = directText {
                params.append(AERecordField(keyword: AEConstants.keyDirectObject, value: .text(text)))
            } else if let number = directInt {
                params.append(AERecordField(keyword: AEConstants.keyDirectObject, value: .int32(number)))
            } else if let typeStr = directType {
                guard let code = AEFourCC(macRoman: typeStr) else {
                    throw ValidationError("--direct-type '\(typeStr)' must be exactly 4 MacRoman characters.")
                }
                params.append(AERecordField(keyword: AEConstants.keyDirectObject, value: .type(code)))
            }

            let event = PPCToolbox.AppleEvent(eventClass: cls, eventID: eid, parameters: params)
            let reply = try await sendEvent(
                event,
                host: host,
                appName: app,
                expectReply: !noReply,
                tx: tx,
                mode: parent.root.globalOptions.mode,
                authOptions: authOptions
            )

            if let reply {
                printReply(reply)
                // `errn` is the application's result code; scripts need a failure status for it.
                if let error = reply.errorNumber, error != 0 { throw ExitCode(1) }
            } else {
                printLine("Sent \(cls.quotedDescription)/\(eid.quotedDescription) to \(app) on \(host).")
            }
        }
    }

    // MARK: - aft ppc dictionary <host> <app>

    struct Dictionary: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "dictionary",
            abstract: "Fetch and decode an application's live scripting dictionary via GetAETE ('ascr'/'gdte')"
        )

        @OptionGroup var parent: PPCCommand
        @OptionGroup var tx: PPCTransportOptions
        @OptionGroup var authOptions: PPCAuthOptions

        @Argument(help: "Host NBP name, net.node.socket address, or eppc://host[:port] URL")
        var host: String

        @Argument(help: "Target application name (e.g. Finder, SimpleText)")
        var app: String

        @Option(name: .long, help: "Script Manager language code (default: 0 = English)")
        var language: Int16 = 0

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let request = PPCToolbox.AppleEvent.getAETE(languageCode: language)
            guard let reply = try await sendEvent(
                request,
                host: host,
                appName: app,
                expectReply: true,
                tx: tx,
                mode: parent.root.globalOptions.mode,
                authOptions: authOptions
            ) else {
                print("No reply received for GetAETE.")
                return
            }

            if let errn = reply.errorNumber, errn != 0 {
                throw PPCError.appleEventError(code: errn, message: reply.errorString)
            }

            let dictionaries = try AETEDecoder.decodeFromReply(reply)
            if dictionaries.isEmpty {
                printLine("Application '\(app)' returned no 'aete' scripting terminology.")
                return
            }
            for (idx, dict) in dictionaries.enumerated() {
                if idx > 0 { print("\n---") }
                printText(dict.formattedSummary())
            }
        }
    }

    // MARK: - aft ppc action <host> <action>

    struct Action: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "action",
            abstract: "Run a built-in remote action (restart, shutdown, sleep, empty-trash, quit, open)"
        )

        @OptionGroup var parent: PPCCommand
        @OptionGroup var tx: PPCTransportOptions
        @OptionGroup var authOptions: PPCAuthOptions

        @Argument(help: "Host NBP name, net.node.socket address, or eppc://host[:port] URL")
        var host: String

        @Argument(help: "Action: restart, shutdown, sleep, empty-trash, quit, or open")
        var action: String

        @Option(name: .long, help: "Target application name (defaults to 'Finder' for Finder actions)")
        var app: String?

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            guard let remoteAction = PPCRemoteAction(rawValue: action.lowercased()) else {
                let choices = PPCRemoteAction.allCases.map(\.rawValue).joined(separator: ", ")
                throw ValidationError("Unknown action '\(action)'. Choose one of: \(choices)")
            }
            let targetApp = app ?? (remoteAction.targetsFinder ? "Finder" : nil)
            guard let targetApp, !targetApp.isEmpty else {
                throw ValidationError("--app <name> is required for '\(remoteAction.rawValue)'.")
            }

            let event = remoteAction.makeAppleEvent()
            let reply = try await sendEvent(
                event,
                host: host,
                appName: targetApp,
                expectReply: true,
                tx: tx,
                mode: parent.root.globalOptions.mode,
                authOptions: authOptions
            )

            printLine("Executed '\(remoteAction.rawValue)' (\(event.eventClass.quotedDescription)/\(event.eventID.quotedDescription)) on \(targetApp) @ \(host).")
            if let reply {
                printReply(reply)
                // `errn` is the application's result code; scripts need a failure status for it.
                if let error = reply.errorNumber, error != 0 { throw ExitCode(1) }
            }
        }
    }

    // MARK: - aft ppc eval "<script>"

    struct Eval: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "eval",
            abstract: "Evaluate an AppleScript snippet locally or against remote Classic Macs via Program Linking"
        )

        @OptionGroup var parent: PPCCommand
        @OptionGroup var tx: PPCTransportOptions
        @OptionGroup var authOptions: PPCAuthOptions

        @Argument(help: "AppleScript source code to evaluate")
        var script: String

        @Option(name: .long, help: "Default target host (NBP name, net.node.socket, or eppc://host[:port]) when script omits 'of machine'")
        var host: String?

        @Flag(name: .long, help: "Check AppleScript syntax only without executing")
        var checkOnly: Bool = false

        @Flag(name: .long, help: "Print the full Apple Event & log execution trace")
        var eventLog: Bool = false

        @Flag(name: .long, inversion: .prefixedNo, help: "Pretty-print structured AppleScript results with multi-line indentation and dictionary names (default: auto on TTY)")
        var pretty: Bool?

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            try await executeAppleScriptCLI(
                source: script,
                defaultHost: host,
                checkOnly: checkOnly,
                showEventLog: eventLog,
                pretty: pretty,
                tx: tx,
                mode: parent.root.globalOptions.mode,
                authOptions: authOptions
            )
        }
    }

    // MARK: - aft ppc run <file.applescript>

    struct Run: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "run",
            abstract: "Run an AppleScript file (.applescript) against remote Classic Macs via Program Linking"
        )

        @OptionGroup var parent: PPCCommand
        @OptionGroup var tx: PPCTransportOptions
        @OptionGroup var authOptions: PPCAuthOptions

        @Argument(help: "Path to an .applescript file (or '-' to read from stdin)")
        var filePath: String

        @Option(name: .long, help: "Default target host (NBP name, net.node.socket, or eppc://host[:port]) when script omits 'of machine'")
        var host: String?

        @Flag(name: .long, help: "Check AppleScript syntax only without executing")
        var checkOnly: Bool = false

        @Flag(name: .long, help: "Print the full Apple Event & log execution trace")
        var eventLog: Bool = false

        @Flag(name: .long, inversion: .prefixedNo, help: "Pretty-print structured AppleScript results with multi-line indentation and dictionary names (default: auto on TTY)")
        var pretty: Bool?

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let source: String
            if filePath == "-" {
                let data: Data = await withCheckedContinuation { cont in
                    DispatchQueue.global(qos: .userInitiated).async {
                        cont.resume(returning: FileHandle.standardInput.readDataToEndOfFile())
                    }
                }
                source = String(decoding: data, as: UTF8.self)
            } else {
                source = try String(contentsOfFile: filePath, encoding: .utf8)
            }
            try await executeAppleScriptCLI(
                source: source,
                defaultHost: host,
                checkOnly: checkOnly,
                showEventLog: eventLog,
                pretty: pretty,
                tx: tx,
                mode: parent.root.globalOptions.mode,
                authOptions: authOptions
            )
        }
    }
}

private func executeAppleScriptCLI(
    source: String,
    defaultHost: String?,
    checkOnly: Bool,
    showEventLog: Bool,
    pretty: Bool?,
    tx: PPCTransportOptions,
    mode: RuntimeMode,
    authOptions: PPCAuthOptions
) async throws {
    if checkOnly {
        switch AppleScriptParser.checkSyntax(source) {
        case .success(let program):
            printLine("Syntax OK (\(program.statements.count) statement(s)).")
            return
        case .failure(let err):
            throw err
        }
    }

    let fallbackUser: String?
    if let defaultHost, defaultHost.lowercased().hasPrefix("eppc://") {
        fallbackUser = try parseEPPCHost(defaultHost).username
    } else {
        fallbackUser = nil
    }
    let auth = try await authOptions.resolveAuth(fallbackUser: fallbackUser)
    let txCopy = tx
    let modeCopy = mode

    let transport = PPCAppleScriptTransport(
        defaultTarget: PPCAppleScriptDefaultTarget(
            host: defaultHost,
            zone: tx.zone,
            auth: auth
        ),
        openAppleTalkIO: { replySocket in
            let opened = try await txCopy.openDatagramIO(mode: modeCopy, replySocket: replySocket)
            return (io: opened.io, localAddress: opened.localAddress)
        }
    )

    let report = await AppleScriptInterpreter.report(try AppleScriptParser.parse(source), transport: transport)
    // Printed after an error too: it shows which commands the remote Mac already got.
    if showEventLog {
        for entry in report.eventLog {
            let targetPart = entry.target.map { " [\($0)]" } ?? ""
            if entry.detail.isEmpty {
                printLine("[\(entry.timestamp)]\(targetPart) \(entry.summary)")
            } else if entry.detail.contains("\n") {
                printLine("[\(entry.timestamp)]\(targetPart) \(entry.summary)")
                for line in entry.detail.split(separator: "\n", omittingEmptySubsequences: false) {
                    printLine("    \(line)")
                }
            } else {
                printLine("[\(entry.timestamp)]\(targetPart) \(entry.summary) — \(entry.detail)")
            }
        }
    } else {
        for logLine in report.logs {
            printLine("(* \(logLine) *)")
        }
    }
    let execResult = try report.outcome.get()
    let usePretty = pretty ?? (isatty(STDOUT_FILENO) != 0)
    let renderedResult = usePretty ? execResult.prettyFormattedResult() : execResult.formattedResult
    if !renderedResult.isEmpty {
        printText(renderedResult)
    }
}

// MARK: - Shared CLI Execution Helpers

private func sendEvent(
    _ event: PPCToolbox.AppleEvent,
    host: String,
    appName: String,
    expectReply: Bool,
    tx: PPCTransportOptions,
    mode: RuntimeMode,
    authOptions: PPCAuthOptions
) async throws -> PPCToolbox.AppleEvent? {
    if host.lowercased().hasPrefix("eppc://") {
        let parsed = try parseEPPCHost(host)
        let effectiveApp = parsed.applicationName ?? appName
        let auth = try await authOptions.resolveAuth(fallbackUser: parsed.username)
        // Resolve the exact server-advertised PPCPortRec (e.g. Finder -> ppcByString "MACSep01")
        // on a dedicated 'LPRT' connection because Mac OS 9.2.2 closes TCP 3031 after 'LRSP' and
        // rejects wildcard "=" on 'SREQ' with destPortErr (-906) (`04-ppc-eppc.md` §2.3-§2.4).
        let targetPort = try await EPPCClient.resolvePort(named: effectiveApp, host: parsed.host, port: parsed.port)
        let client = try await EPPCClient.connect(host: parsed.host, port: parsed.port)
        defer { Task { await client.close() } }
        try await client.startSession(targetPort: targetPort, auth: auth)
        return try await client.sendAppleEvent(event, expectReply: expectReply)
    }

    let auth = try await authOptions.resolveAuth()
    let replySocket: UInt8 = 0x92
    let (io, localAddr, _) = try await tx.openDatagramIO(mode: mode, replySocket: replySocket)
    defer { Task { await io.close() } }

    let targetAddr = try await tx.resolveHostAddress(host, io: io, localAddress: localAddr, replySocket: replySocket)
    // Query 'LPRT' first to obtain the exact PPCPortRec (name, portKindSelector, portTypeStr)
    // required by Classic Mac OS 'SREQ' (`nlib -20987` `FUN_10008518`, `04-ppc-eppc.md` §2.4).
    let targetPort = try await PPCClient.resolvePort(
        named: appName,
        at: targetAddr,
        over: io,
        localSocket: 0x9A
    )
    let session = try await PPCClient.connect(
        to: targetAddr,
        port: targetPort,
        auth: auth,
        over: io,
        localSocket: replySocket
    )
    defer { Task { await session.end() } }
    return try await session.sendAppleEvent(event, expectReply: expectReply, throwOnReplyError: false)
}

private func printReply(_ reply: PPCToolbox.AppleEvent) {
    printLine("Reply: \(reply.eventClass.quotedDescription)/\(reply.eventID.quotedDescription) (returnID=\(reply.returnID))")
    if let errn = reply.errorNumber {
        let errDesc = reply.errorString.map { " (\($0))" } ?? ""
        printLine("  errn: \(errn)\(errDesc)")
    }
    if let direct = reply.directObject {
        printText("  direct ('----'): \(direct.displayString)")
    }
    for param in reply.parameters where param.keyword != AEConstants.keyDirectObject
        && param.keyword != AEConstants.keyErrorNumber
        && param.keyword != AEConstants.keyErrorString {
        printText("  \(param.keyword.quotedDescription): \(param.value.displayString)")
    }
}

private func pad(_ text: String, to width: Int) -> String {
    if text.count >= width { return text }
    return text + String(repeating: " ", count: width - text.count)
}

// MARK: - aft ppc clipboard get|set

extension PPCCommand {
    struct Clipboard: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "clipboard",
            abstract: "Get or set a remote Classic Mac's clipboard over Program Linking (ADSP & eppc://)",
            subcommands: [Get.self, Set.self]
        )

        enum ClipboardTypeArg: String, ExpressibleByArgument, CaseIterable {
            case auto
            case text
            case pict
        }

        struct Get: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "get",
                abstract: "Pull text or PICT image from a Classic Mac's clipboard (Standard Additions 'Jons'/'gClp')"
            )

            @OptionGroup var parent: PPCCommand
            @OptionGroup var tx: PPCTransportOptions
            @OptionGroup var authOptions: PPCAuthOptions

            @Argument(help: "Host NBP name, net.node.socket address, or eppc://host[:port] URL")
            var host: String

            @Option(name: .long, help: "Target linkable application (default: Finder)")
            var app: String = "Finder"

            @Option(name: .long, help: "Preferred flavor: auto, text, or pict (default: auto)")
            var type: ClipboardTypeArg = .auto

            @Option(name: [.short, .long], help: "Write retrieved text or PNG image to a local file")
            var out: String?

            @Flag(name: .long, help: "List available Scrap Manager flavors and byte counts ('Jons'/'iClp') instead of fetching data")
            var info: Bool = false

            func run() async throws {
                parent.root.globalOptions.configureLogging()
                try await withPPCSender(
                    host: host,
                    appName: app,
                    tx: tx,
                    mode: parent.root.globalOptions.mode,
                    authOptions: authOptions
                ) { sender in
                    if info {
                        let flavors = try await sender.clipboardInfo()
                        if flavors.isEmpty {
                            print("Clipboard is empty (no flavors reported).")
                        } else {
                            for f in flavors {
                                printLine("'\(f.typeCode)'\t\(f.byteSize) bytes")
                            }
                        }
                        return
                    }

                    let requested: AEFourCC?
                    switch type {
                    case .auto: requested = nil
                    case .text: requested = AEConstants.typeChar
                    case .pict: requested = AEConstants.typePICT
                    }
                    let content = try await sender.getClipboard(requestedType: requested)
                    if content.isEmpty {
                        print("Remote clipboard is empty.")
                        return
                    }

                    if let outPath = out {
                        let url = URL(fileURLWithPath: outPath)
                        if (type == .pict || (type == .auto && content.pngImage != nil && content.text == nil)),
                           let png = content.pngImage {
                            try png.write(to: url)
                            printLine("Saved PNG image (\(content.imageWidth ?? 0)x\(content.imageHeight ?? 0), \(png.count) bytes) -> \(outPath)")
                        } else if let text = content.text {
                            try Data(text.utf8).write(to: url)
                            printLine("Saved UTF-8 text (\(text.count) chars) -> \(outPath)")
                        } else if let png = content.pngImage {
                            try png.write(to: url)
                            printLine("Saved PNG image (\(png.count) bytes) -> \(outPath)")
                        }
                    } else if let text = content.text {
                        printText(text)
                    } else if let png = content.pngImage {
                        printLine("Remote clipboard contains PICT image (\(content.imageWidth ?? 0)x\(content.imageHeight ?? 0), \(png.count) bytes PNG). Pass --out <file.png> to save.")
                    } else {
                        printLine("Remote clipboard: \(content.summaryDescription)")
                    }
                }
            }
        }

        struct Set: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "set",
                abstract: "Push UTF-8 text or a PNG/PICT image to a Classic Mac's clipboard ('Jons'/'pClp')"
            )

            @OptionGroup var parent: PPCCommand
            @OptionGroup var tx: PPCTransportOptions
            @OptionGroup var authOptions: PPCAuthOptions

            @Argument(help: "Host NBP name, net.node.socket address, or eppc://host[:port] URL")
            var host: String

            @Argument(help: "UTF-8 text to copy to the remote Classic Mac (omit when using --file or --stdin)")
            var text: String?

            @Option(name: .long, help: "Target linkable application (default: Finder)")
            var app: String = "Finder"

            @Option(name: [.short, .long], help: "Read text, PNG, or PICT payload from a local file")
            var file: String?

            @Flag(name: .long, help: "Read UTF-8 text payload from stdin")
            var stdin: Bool = false

            @Option(name: .long, help: "Input format override: auto, text, or pict (default: auto)")
            var type: ClipboardTypeArg = .auto

            func run() async throws {
                parent.root.globalOptions.configureLogging()
                let content = try await buildClipboardInput(text: text, filePath: file, readStdin: stdin, format: type)
                try await withPPCSender(
                    host: host,
                    appName: app,
                    tx: tx,
                    mode: parent.root.globalOptions.mode,
                    authOptions: authOptions
                ) { sender in
                    try await sender.setClipboard(content, preferImage: content.hasImage && !content.hasText)
                }
                printLine("Pushed \(content.summaryDescription) to \(host) (\(app)).")
            }
        }
    }
}

private func withPPCSender(
    host: String,
    appName: String,
    tx: PPCTransportOptions,
    mode: RuntimeMode,
    authOptions: PPCAuthOptions,
    body: (any PPCAppleEventSender) async throws -> Void
) async throws {
    if host.lowercased().hasPrefix("eppc://") {
        let parsed = try parseEPPCHost(host)
        let effectiveApp = parsed.applicationName ?? appName
        let auth = try await authOptions.resolveAuth(fallbackUser: parsed.username)
        let targetPort = try await EPPCClient.resolvePort(named: effectiveApp, host: parsed.host, port: parsed.port)
        let client = try await EPPCClient.connect(host: parsed.host, port: parsed.port)
        defer { Task { await client.close() } }
        try await client.startSession(targetPort: targetPort, auth: auth)
        try await body(client)
        return
    }

    let auth = try await authOptions.resolveAuth()
    let replySocket: UInt8 = 0x92
    let (io, localAddr, _) = try await tx.openDatagramIO(mode: mode, replySocket: replySocket)
    defer { Task { await io.close() } }

    let targetAddr = try await tx.resolveHostAddress(host, io: io, localAddress: localAddr, replySocket: replySocket)
    let targetPort = try await PPCClient.resolvePort(
        named: appName,
        at: targetAddr,
        over: io,
        localSocket: 0x9A
    )
    let session = try await PPCClient.connect(
        to: targetAddr,
        port: targetPort,
        auth: auth,
        over: io,
        localSocket: replySocket
    )
    defer { Task { await session.end() } }
    try await body(session)
}

private func buildClipboardInput(
    text: String?,
    filePath: String?,
    readStdin: Bool,
    format: PPCCommand.Clipboard.ClipboardTypeArg
) async throws -> MacClipboardContent {
    if let text {
        return MacClipboardContent(text: text)
    }
    let data: Data
    if let filePath {
        data = try Data(contentsOf: URL(fileURLWithPath: filePath))
    } else if readStdin {
        // Offload blocking stdin EOF read to a non-cooperative queue per Swift Concurrency rules.
        data = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: FileHandle.standardInput.readDataToEndOfFile())
            }
        }
    } else {
        throw ValidationError("Provide text argument, --file <path>, or --stdin.")
    }

    switch format {
    case .text:
        guard let str = String(data: data, encoding: .utf8) else {
            throw ValidationError("Input is not valid UTF-8 text.")
        }
        return MacClipboardContent(text: str)
    case .pict:
        if MacPNGDecoder.looksLikePNG(data) {
            return MacClipboardContent(pngImage: data)
        }
        return MacClipboardContent(rawFlavors: [MacScrapFlavor(type: MacScrapFlavor.typePICT, data: data)])
    case .auto:
        if MacPNGDecoder.looksLikePNG(data) {
            return MacClipboardContent(pngImage: data)
        }
        if MacPICTDecoder.looksLikePICT(data) {
            return MacClipboardContent(rawFlavors: [MacScrapFlavor(type: MacScrapFlavor.typePICT, data: data)])
        }
        guard let str = String(data: data, encoding: .utf8) else {
            throw ValidationError("File is neither PNG, QuickDraw PICT, nor UTF-8 text.")
        }
        return MacClipboardContent(text: str)
    }
}
