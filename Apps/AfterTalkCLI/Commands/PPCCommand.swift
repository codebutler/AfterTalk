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
import AFPSession
import AppleTalkCore
import AFPProtocol
import PPCToolbox
import Shared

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
        let iface: String
        let io: any AppleTalkDatagramIO
        var isEtherTalk = false

        if let aurpSpec = aurp, let parsed = AURPConstants.parseSpec(aurpSpec) {
            iface = AURPConstants.interfaceString(
                peerHost: parsed.peerHost,
                peerPort: parsed.peerPort,
                localPort: aurpLocalPort
            )
            io = AURPTunnelService(
                peerHost: parsed.peerHost,
                peerPort: parsed.peerPort,
                localPort: aurpLocalPort
            )
        } else if serialDevice != nil
                    || transport?.lowercased() == "tashtalk"
                    || (interface.map { TashTalkConstants.isTashTalkInterface($0) } ?? false) {
            let rawDev = serialDevice ?? interface ?? SerialPortDiscovery.availableDevices().first?.path ?? ""
            let devPath = TashTalkConstants.parseSpec(rawDev) ?? rawDev.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !devPath.isEmpty else {
                throw ValidationError("--serial-device <path> is required for --transport tashtalk.")
            }
            iface = TashTalkConstants.interfaceString(device: devPath)
            io = TashTalkService(devicePath: devPath)
        } else if ltoudp || ltoudpGroup != nil || transport?.lowercased() == "ltoudp" {
            let parsed = ltoudpGroup.flatMap { LToUDPConstants.parseSpec($0) }
            let group = parsed?.group ?? LToUDPConstants.defaultMulticastGroup
            let port = parsed?.port ?? LToUDPConstants.defaultPort
            iface = LToUDPConstants.interfaceString(group: group, port: port)
            io = LToUDPService(group: group, port: port)
        } else {
            isEtherTalk = true
            iface = resolveInterface()
            #if os(macOS)
            if mode == .xpc {
                io = XPCDDPDatagramIO(socket: replySocket)
            } else {
                io = LocalAppleTalkService()
            }
            #else
            io = LocalAppleTalkService()
            #endif
        }

        try await io.open(interface: iface, promiscuous: true)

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
            let router = try? await AppleTalkZoneDiscovery.probeRouter(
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

    func resolveAuth(fallbackUser: String? = nil, fallbackPassword: String? = nil) throws -> PPCAuth {
        let effectiveUser = user ?? fallbackUser
        guard let effectiveUser, !effectiveUser.isEmpty else {
            return .guest
        }
        let password: String
        if passwordStdin {
            password = readLine(strippingNewline: true) ?? ""
        } else if let envPass = ProcessInfo.processInfo.environment["AFTERTALK_PASSWORD"] {
            password = envPass
        } else if let fallbackPassword {
            password = fallbackPassword
        } else {
            password = ""
        }
        return .registeredUser(username: effectiveUser, password: password)
    }
}

// MARK: - Root `aft ppc` Command

struct PPCCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "ppc",
        abstract: "Program Linking / PPC Toolbox client (Remote Apple Events over ADSP & eppc://)",
        subcommands: [Hosts.self, List.self, Send.self, Dictionary.self, Action.self]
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
                print("No PPCToolBox hosts found on \(iface) (zone '\(tx.zone)').")
                return
            }

            let nameW = max(4, hosts.map(\.name.count).max() ?? 4)
            let zoneW = max(4, hosts.map(\.zone.count).max() ?? 4)
            print("\(pad("HOST", to: nameW))  \(pad("ZONE", to: zoneW))  ADDRESS")
            print("\(String(repeating: "-", count: nameW))  \(String(repeating: "-", count: zoneW))  -------------")
            for host in hosts {
                print("\(pad(host.name, to: nameW))  \(pad(host.zone, to: zoneW))  \(host.addressString)")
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
                let parsed = try EPPCURL.parse(host)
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
                print("No linkable applications advertised on \(host).")
                return
            }

            let appW = max(11, ports.map(\.port.name.count).max() ?? 11)
            let kindW = max(12, ports.map(\.port.kind.summary.count).max() ?? 12)
            print("\(pad("APPLICATION", to: appW))  \(pad("CREATOR/TYPE", to: kindW))  AUTH")
            print("\(String(repeating: "-", count: appW))  \(String(repeating: "-", count: kindW))  --------")
            for info in ports {
                let authLabel = info.authRequired ? "Required" : "Guest OK"
                print("\(pad(info.port.name, to: appW))  \(pad(info.port.kind.summary, to: kindW))  \(authLabel)")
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
            } else {
                print("Sent \(cls.quotedDescription)/\(eid.quotedDescription) to \(app) on \(host).")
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
                print("Application '\(app)' returned no 'aete' scripting terminology.")
                return
            }
            for (idx, dict) in dictionaries.enumerated() {
                if idx > 0 { print("\n---") }
                print(dict.formattedSummary())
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

            print("Executed '\(remoteAction.rawValue)' (\(event.eventClass.quotedDescription)/\(event.eventID.quotedDescription)) on \(targetApp) @ \(host).")
            if let reply {
                printReply(reply)
            }
        }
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
    let targetPort = PPCPortRec(name: appName, kind: .string("="))

    if host.lowercased().hasPrefix("eppc://") {
        let parsed = try EPPCURL.parse(host)
        let effectiveApp = parsed.applicationName ?? appName
        let auth = try authOptions.resolveAuth(fallbackUser: parsed.username, fallbackPassword: parsed.password)
        let client = try await EPPCClient.connect(host: parsed.host, port: parsed.port)
        defer { Task { await client.close() } }
        try await client.startSession(targetPort: PPCPortRec(name: effectiveApp, kind: .string("=")), auth: auth)
        return try await client.sendAppleEvent(event, expectReply: expectReply)
    }

    let auth = try authOptions.resolveAuth()
    let replySocket: UInt8 = 0x92
    let (io, localAddr, _) = try await tx.openDatagramIO(mode: mode, replySocket: replySocket)
    defer { Task { await io.close() } }

    let targetAddr = try await tx.resolveHostAddress(host, io: io, localAddress: localAddr, replySocket: replySocket)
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
    print("Reply: \(reply.eventClass.quotedDescription)/\(reply.eventID.quotedDescription) (returnID=\(reply.returnID))")
    if let errn = reply.errorNumber {
        let errDesc = reply.errorString.map { " (\($0))" } ?? ""
        print("  errn: \(errn)\(errDesc)")
    }
    if let direct = reply.directObject {
        print("  direct ('----'): \(direct.displayString)")
    }
    for param in reply.parameters where param.keyword != AEConstants.keyDirectObject
        && param.keyword != AEConstants.keyErrorNumber
        && param.keyword != AEConstants.keyErrorString {
        print("  \(param.keyword.quotedDescription): \(param.value.displayString)")
    }
}

private func pad(_ text: String, to width: Int) -> String {
    if text.count >= width { return text }
    return text + String(repeating: " ", count: width - text.count)
}
