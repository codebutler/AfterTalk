// TimbuktuCommand.swift
// AfterTalkCLI
//
// Farallon / Netopia Timbuktu Pro remote control, screen observation, and FlashNotes CLI
// (`aft timbuktu`) supporting:
// - Native AppleTalk (EtherTalk / rootless `udp://` L2 / LToUDP / TashTalk / AURP / XPC):
//   NBP `"Timbuktu Host"` discovery, ATP transactions (`0x0023`/`0x0020`), and ADSP streams
// - TCP/IP (`--transport tcp`): UDP 407 transactions and dynamic TCP streams
//
// Subcommands:
// - `aft timbuktu list`                       Discover Timbuktu hosts via NBP
// - `aft timbuktu info <host>`                Query host identity, auth method & service capabilities
// - `aft timbuktu observe <host> --out <png>` Capture live remote screen frame to PNG
// - `aft timbuktu input <host> ...`           Inject mouse move/click or keyboard text (Control mode)
// - `aft timbuktu flashnote <host> <message>` Send a FlashNote message (with optional file attachments)

import ArgumentParser
import Foundation
import AFPSession
import AppleTalkCore
import AFPProtocol
import TimbuktuProtocol
import Shared
import Utilities

struct TimbuktuCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "timbuktu",
        abstract: "Farallon / Netopia Timbuktu Pro remote screen, control, and FlashNotes (AppleTalk & TCP/IP)",
        subcommands: [
            List.self,
            Info.self,
            Observe.self,
            Input.self,
            FlashNote.self,
            Clipboard.self,
        ]
    )

    @OptionGroup var root: AFTCommand

    // MARK: - Shared Options

    enum TransportMode: String, ExpressibleByArgument, CaseIterable {
        case ethertalk
        case tcp
    }

    struct TransportOptions: ParsableArguments {
        @Option(name: .long, help: "Transport protocol: 'ethertalk' (AppleTalk ATP+ADSP) or 'tcp' (UDP 407 + TCP)")
        var transport: TransportMode = .ethertalk

        @Option(name: [.short, .long], help: "AppleTalk interface (e.g. en0, vmenet0, udp://127.0.0.1:15620, ltoudp, aurp://host:port, tashtalk@/dev/...)")
        var interface: String?

        @Flag(name: .long, help: "Use LocalTalk over UDP (LToUDP, 239.192.76.84:1954)")
        var ltoudp: Bool = false

        @Option(name: .long, help: "TashTalk USB serial device path (e.g. /dev/cu.usbserial-...)")
        var serialDevice: String?

        @Option(name: .long, help: "AURP exterior router peer (host or host:port)")
        var aurp: String?

        @Option(name: .long, help: "AppleTalk zone for NBP lookup (default: '*')")
        var zone: String = "*"

        @Option(name: .long, help: "UDP transaction port for --transport tcp (default: 407)")
        var port: UInt16 = TimbuktuConstants.defaultUDPPort

        @Option(name: .long, help: "Network timeout in seconds (default: 5.0)")
        var timeout: Double = 5.0

        func openNodeAndProvider(
            host: String,
            mode: RuntimeMode
        ) async throws -> (provider: any TimbuktuTransportProvider, cleanup: @Sendable () async -> Void) {
            if transport == .tcp {
                let provider = TimbuktuTCPIPTransportProvider(host: host, udpPort: port)
                return (provider, {})
            }

            let resolvedTransport = try AppleTalkDatagramOpener.resolveTransport(
                interface: interface,
                ltoudp: ltoudp,
                ltoudpGroup: nil,
                aurp: aurp,
                aurpLocalPort: AURPConstants.defaultPort,
                serialDevice: serialDevice,
                transport: nil
            )

            // Prefer full AppleTalkNode on direct EtherTalk / rootless udp:// interfaces so ATP and ADSP
            // get clean multi-socket demultiplexing on a single acquired AppleTalk node address.
            if case .etherTalk(let iface) = resolvedTransport, mode == .standalone {
                let device = try await PlatformFactory.createRawEthernetDeviceAsync(
                    interface: iface,
                    promiscuous: true,
                    enableSNAPFilter: true
                )
                let mac = try PlatformFactory.macAddress(for: iface)
                let node = AppleTalkNode(device: device, mac: mac)
                do {
                    _ = try await node.start()
                    let targetAddr = try await resolveAppleTalkAddress(host: host, on: node)
                    let provider = TimbuktuAppleTalkTransportProvider(node: node, hostAddress: targetAddr)
                    return (provider, {
                        node.close()
                        device.close()
                    })
                } catch {
                    node.close()
                    device.close()
                    throw error
                }
            }

            // Fallback for LToUDP / TashTalk / AURP / XPC Helper via generic AppleTalkDatagramIO.
            let replySocket = UInt8.random(in: 140...240)
            let opened = try await AppleTalkDatagramOpener.open(
                transport: resolvedTransport,
                mode: mode,
                replySocket: replySocket,
                promiscuous: true
            )
            let io = opened.io
            let localAddr: AppleTalkAddress
            if let selfAddr = io as? any AppleTalkSelfAddressingIO,
               let acquired = await selfAddr.acquiredLocalAddress() {
                localAddr = AppleTalkAddress(network: acquired.network, node: acquired.node, socket: replySocket)
            } else {
                let net: UInt16 = 65280
                let nodeByte = UInt8.random(in: 1...253)
                try await io.setLocalAddress(network: net, node: nodeByte)
                localAddr = AppleTalkAddress(network: net, node: nodeByte, socket: replySocket)
            }

            do {
                let targetAddr = try await resolveAppleTalkAddress(
                    host: host,
                    io: io,
                    localAddress: localAddr,
                    replySocket: replySocket,
                    interface: opened.interface
                )
                let provider = TimbuktuAppleTalkIOTransportProvider(
                    io: io,
                    localSocket: replySocket,
                    hostAddress: targetAddr
                )
                return (provider, { await io.close() })
            } catch {
                await io.close()
                throw error
            }
        }

        func parseDottedAddress(_ host: String) -> AppleTalkAddress? {
            let parts = host.split(separator: ".")
            guard parts.count == 3,
                  let net = UInt16(parts[0]),
                  let node = UInt8(parts[1]),
                  let sock = UInt8(parts[2]) else {
                return nil
            }
            return AppleTalkAddress(network: net, node: node, socket: sock)
        }

        private func resolveAppleTalkAddress(host: String, on node: AppleTalkNode) async throws -> AppleTalkAddress {
            if let direct = parseDottedAddress(host) {
                return direct
            }
            let hosts = try await TimbuktuClient.discoverHosts(
                on: node,
                zone: zone,
                timeout: .seconds(max(1.0, min(timeout, 3.0)))
            )
            if let match = hosts.first(where: { $0.name.lowercased() == host.lowercased() }),
               case .appleTalk(let addr) = match.address {
                return addr
            }
            throw ValidationError("Could not find Timbuktu host '\(host)' in zone '\(zone)'. Run 'aft timbuktu list' first.")
        }

        private func resolveAppleTalkAddress(
            host: String,
            io: any AppleTalkDatagramIO,
            localAddress: AppleTalkAddress,
            replySocket: UInt8,
            interface: String
        ) async throws -> AppleTalkAddress {
            if let direct = parseDottedAddress(host) {
                return direct
            }
            let hosts = try await TimbuktuClient.discoverHosts(
                io: io,
                localAddress: localAddress,
                replySocket: replySocket,
                router: nil,
                zones: [zone],
                targetZone: zone,
                interface: interface,
                timeout: .seconds(max(1.0, min(timeout, 3.0)))
            )
            if let match = hosts.first(where: { $0.name.lowercased() == host.lowercased() }),
               case .appleTalk(let addr) = match.address {
                return addr
            }
            throw ValidationError("Could not find Timbuktu host '\(host)' in zone '\(zone)'. Run 'aft timbuktu list' first.")
        }
    }

    /// Runs a Timbuktu login. When the host needs a password others can read, the error also says which option
    /// allows it. Nothing is retried: sending the password is the person's decision.
    static func explainingReadablePassword<Result>(_ login: () async throws -> Result) async throws -> Result {
        do {
            return try await login()
        } catch TimbuktuError.reversiblePasswordRequired {
            throw CLIError.commandFailed(
                "\(TimbuktuError.reversiblePasswordRequired.localizedDescription). To send it anyway, repeat the command with --allow-cleartext-password."
            )
        }
    }

    struct AuthOptions: ParsableArguments {
        @Option(name: [.short, .long], help: "Registered User name (omit for Guest access)")
        var user: String?

        @Flag(name: .long, help: "Read password from stdin (or set AFTERTALK_PASSWORD environment variable)")
        var passwordStdin: Bool = false

        @Flag(name: .long, help: "Authenticate using legacy Timbuktu single-password ('TB2 Old Guest') mode")
        var oldGuest: Bool = false

        @Flag(name: .long, help: "Allow an old host (Timbuktu Pro 1.x-2.x) that accepts passwords only in a form others on the network can read")
        var allowCleartextPassword: Bool = false

        @Option(name: .long, help: "Client display name advertised to the remote Timbuktu host")
        var clientName: String = TimbuktuConstants.defaultClientDisplayName

        func resolveCredentials() async -> TimbuktuCredentials {
            let password: String
            if passwordStdin {
                // Read stdin off Swift's cooperative thread pool so blocking on pipes/TTYs
                // never starves cooperative worker threads.
                password = await TerminalHelpers.readLineAsync() ?? ""
            } else if let envPass = ProcessInfo.processInfo.environment["AFTERTALK_PASSWORD"] {
                password = envPass
            } else {
                password = ""
            }

            if oldGuest {
                return .oldGuestPassword(password: password, allowReversible: allowCleartextPassword)
            }
            if let u = user?.trimmingCharacters(in: .whitespacesAndNewlines), !u.isEmpty {
                return .registeredUser(username: u, password: password, allowReversible: allowCleartextPassword)
            }
            return .guest
        }
    }

    // MARK: - Subcommands

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "list",
            abstract: "Discover Timbuktu hosts on AppleTalk via NBP ('Timbuktu Host', 'Timbuktu Host Windows', 'Timbuktu')"
        )

        @OptionGroup var root: AFTCommand
        @OptionGroup var transport: TransportOptions

        func run() async throws {
            root.globalOptions.configureLogging()
            let resolvedTransport = try AppleTalkDatagramOpener.resolveTransport(
                interface: transport.interface,
                ltoudp: transport.ltoudp,
                ltoudpGroup: nil,
                aurp: transport.aurp,
                aurpLocalPort: AURPConstants.defaultPort,
                serialDevice: transport.serialDevice,
                transport: nil
            )

            let endpoints: [TimbuktuEndpoint]
            if case .etherTalk(let iface) = resolvedTransport, root.globalOptions.mode == .standalone {
                let device = try await PlatformFactory.createRawEthernetDeviceAsync(
                    interface: iface,
                    promiscuous: true,
                    enableSNAPFilter: true
                )
                let mac = try PlatformFactory.macAddress(for: iface)
                let node = AppleTalkNode(device: device, mac: mac)
                defer {
                    node.close()
                    device.close()
                }
                _ = try await node.start()
                endpoints = try await TimbuktuClient.discoverHosts(
                    on: node,
                    zone: transport.zone,
                    interface: iface,
                    timeout: .seconds(max(0.5, transport.timeout))
                )
            } else {
                let replySocket = UInt8.random(in: 140...240)
                let opened = try await AppleTalkDatagramOpener.open(
                    transport: resolvedTransport,
                    mode: root.globalOptions.mode,
                    replySocket: replySocket,
                    promiscuous: true
                )
                let io = opened.io
                defer { Task { await io.close() } }
                let localAddr: AppleTalkAddress
                if let selfAddr = io as? any AppleTalkSelfAddressingIO,
                   let acquired = await selfAddr.acquiredLocalAddress() {
                    localAddr = AppleTalkAddress(network: acquired.network, node: acquired.node, socket: replySocket)
                } else {
                    let net: UInt16 = 65280
                    let nodeByte = UInt8.random(in: 1...253)
                    try await io.setLocalAddress(network: net, node: nodeByte)
                    localAddr = AppleTalkAddress(network: net, node: nodeByte, socket: replySocket)
                }
                endpoints = try await TimbuktuClient.discoverHosts(
                    io: io,
                    localAddress: localAddr,
                    replySocket: replySocket,
                    router: nil,
                    zones: [transport.zone],
                    targetZone: transport.zone,
                    interface: opened.interface,
                    timeout: .seconds(max(0.5, transport.timeout))
                )
            }

            if endpoints.isEmpty {
                printLine("No Timbuktu hosts found in zone '\(transport.zone)'.")
                return
            }
            for ep in endpoints {
                printLine("\(ep.name)\t\(ep.nbpType)\t\(ep.zone)\t\(ep.address.displayString)")
            }
        }
    }

    struct Info: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "info",
            abstract: "Query a Timbuktu host's name, system info, auth method, and service privileges"
        )

        @OptionGroup var root: AFTCommand
        @OptionGroup var transport: TransportOptions

        @Argument(help: "Target host: AppleTalk 'net.node.socket', NBP name, or IP/hostname (with --transport tcp)")
        var host: String

        @Option(name: .long, help: "Service to query: control, observe, send, exchange (default: observe)")
        var service: String = "observe"

        func run() async throws {
            root.globalOptions.configureLogging()
            let svc: TimbuktuServiceID
            switch service.lowercased() {
            case "control": svc = .control
            case "observe": svc = .observe
            case "send", "flashnote": svc = .send
            case "exchange": svc = .exchange
            default: throw ValidationError("Unknown service '\(service)'. Use control, observe, send, or exchange.")
            }

            let (provider, cleanup) = try await transport.openNodeAndProvider(host: host, mode: root.globalOptions.mode)
            defer { Task { await cleanup() } }

            let info = try await TimbuktuClient.queryHostInfo(
                provider: provider,
                service: svc,
                timeout: .seconds(max(1.0, transport.timeout))
            )
            printLine("Host Name:        \(info.hostName)")
            printLine("Machine Info:     \(info.machineInfo)")
            printLine("Protocol Version: 0x\(String(format: "%04X", info.protocolVersion))")
            printLine("Platform:         \(info.hostPlatform == .macintosh ? "Macintosh" : "Windows / Non-Mac")")
            printLine("Auth Method:      \(info.authMethod == .desChallengeResponse ? "Double-Pass DES (3)" : "Legacy Scrambled (1)")")
            printLine("Queried Service:  \(info.queriedService.displayName) (v\(info.serviceVersion))")
            printLine("Guest Allowed:    \(info.guestAllowed ? "Yes" : "No")")
            printLine("Reg User Allowed: \(info.registeredUserAllowed ? "Yes" : "No")")
            printLine("Old Guest Mode:   \(info.oldGuestAllowed ? "Yes" : "No")")
            printLine("Auth Required:    \(info.authRequired ? "Yes" : "No")")
            if !info.challenge.isEmpty {
                let hex = info.challenge.map { String(format: "%02X", $0) }.joined()
                printLine("Challenge:        \(hex)")
            }
        }
    }

    struct Observe: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "observe",
            abstract: "Capture a live screenshot from a remote Timbuktu host to a PNG file"
        )

        @OptionGroup var root: AFTCommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions

        @Argument(help: "Target host: AppleTalk 'net.node.socket', NBP name, or IP/hostname")
        var host: String

        @Option(name: [.short, .long], help: "Output PNG path")
        var out: String

        @Option(name: .long, help: "Settle window in milliseconds for trailing paint bands (default: 600)")
        var settleMs: Int = 600

        func run() async throws {
            root.globalOptions.configureLogging()
            let (provider, cleanup) = try await transport.openNodeAndProvider(host: host, mode: root.globalOptions.mode)
            defer { Task { await cleanup() } }

            let credentials = await auth.resolveCredentials()
            let frame = try await explainingReadablePassword {
                try await TimbuktuClient.captureScreenshot(
                    provider: provider,
                    credentials: credentials,
                    clientDisplayName: auth.clientName,
                    timeout: .seconds(max(2.0, transport.timeout)),
                    settleDuration: .milliseconds(max(50, settleMs))
                )
            }
            let png = frame.toPNG()
            try png.write(to: URL(fileURLWithPath: out))
            printLine("Captured \(frame.width)x\(frame.height) (\(frame.pixelDepth)-bit, seq \(frame.sequenceNumber)) -> \(out) (\(png.count) bytes)")
        }
    }

    struct Input: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "input",
            abstract: "Inject remote mouse and/or keyboard input into a Timbuktu host (Control mode)"
        )

        @OptionGroup var root: AFTCommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions

        @Argument(help: "Target host: AppleTalk 'net.node.socket', NBP name, or IP/hostname")
        var host: String

        @Option(name: .long, help: "Click coordinates as 'x,y'")
        var click: String?

        @Option(name: .long, help: "Double-click coordinates as 'x,y'")
        var doubleClick: String?

        @Option(name: .long, help: "Move cursor coordinates as 'x,y'")
        var move: String?

        @Option(name: .long, help: "Text to type on the remote Mac")
        var type: String?

        @Option(name: .long, help: "Named key or Classic Mac special combo to press (e.g. 'cmd+shift+3', 'cmd+opt+esc', 'cmd+power', 'cmd+tab', 'f1'-'f15', 'help', 'clear', 'del', 'return')")
        var key: String?

        @Option(name: .long, help: "Comma-separated Classic Mac modifiers for --key/--click (command,shift,option,control,capslock)")
        var modifiers: String?

        @Flag(name: .long, help: "Press Return after typing")
        var pressReturn: Bool = false

        @Option(name: .long, help: "Optional output PNG path captured BEFORE sending input")
        var beforeOut: String?

        @Option(name: .long, help: "Optional output PNG path captured AFTER sending input")
        var afterOut: String?

        @Option(name: .long, help: "Wait milliseconds after input before capturing --after-out (default: 600)")
        var waitMs: Int = 600

        func run() async throws {
            root.globalOptions.configureLogging()
            let (provider, cleanup) = try await transport.openNodeAndProvider(host: host, mode: root.globalOptions.mode)
            defer { Task { await cleanup() } }

            let credentials = await auth.resolveCredentials()
            let session = try await explainingReadablePassword {
                try await TimbuktuClient.openScreenSession(
                    provider: provider,
                    mode: .control,
                    credentials: credentials,
                    clientDisplayName: auth.clientName,
                    timeout: .seconds(max(2.0, transport.timeout))
                )
            }
            defer { Task { await session.close() } }

            // Wait for initial screen paint burst to settle before injecting Control input.
            let initialFrame = try await session.waitForFrame(afterSequence: 0, timeout: .seconds(max(2.0, transport.timeout)))
            var seq = initialFrame.sequenceNumber
            for _ in 0..<8 {
                if let next = try? await session.waitForFrame(afterSequence: seq, timeout: .milliseconds(350)) {
                    seq = next.sequenceNumber
                } else {
                    break
                }
            }
            if let beforePath = beforeOut {
                let beforeSnap = await session.latestFrame()
                try beforeSnap.toPNG().write(to: URL(fileURLWithPath: beforePath))
                printLine("Saved before screenshot -> \(beforePath)")
            }

            let parsedMods: TimbuktuModifiers = {
                guard let modifiers, !modifiers.isEmpty else { return [] }
                let names = modifiers.split(separator: ",").map(String.init)
                if let parsed = ClassicMacModifiers.parse(names) {
                    return TimbuktuModifiers(rawValue: parsed.rawValue)
                }
                return []
            }()

            if let moveStr = move {
                let (x, y) = try parsePoint(moveStr)
                try await session.moveMouse(x: x, y: y)
                printLine("Moved mouse to (\(x), \(y))")
            }
            if let clickStr = click {
                let (x, y) = try parsePoint(clickStr)
                try await session.click(x: x, y: y, modifiers: parsedMods)
                printLine("Clicked at (\(x), \(y))")
            }
            if let dblStr = doubleClick {
                let (x, y) = try parsePoint(dblStr)
                try await session.doubleClick(x: x, y: y, modifiers: parsedMods)
                printLine("Double-clicked at (\(x), \(y))")
            }
            if let keyName = key, !keyName.isEmpty {
                let sent = try await session.sendKeyCombo(key: keyName, modifiers: parsedMods)
                printLine("Sent key '\(keyName)' (ADB 0x\(String(format: "%02X", sent.adbKeyCode)), char 0x\(String(format: "%02X", sent.character)))")
            }
            if let text = type, !text.isEmpty {
                try await session.typeText(text)
                printLine("Typed \(text.count) character(s)")
            }
            if pressReturn {
                try await session.pressKey(adbKeyCode: 0x24, character: 0x0D)
                print("Pressed Return")
            }

            if let afterPath = afterOut {
                try await Task.sleep(for: .milliseconds(max(100, waitMs)))
                var seq = await session.latestFrame().sequenceNumber
                for _ in 0..<6 {
                    if let next = try? await session.waitForFrame(afterSequence: seq, timeout: .milliseconds(300)) {
                        seq = next.sequenceNumber
                    } else {
                        break
                    }
                }
                let afterSnap = await session.latestFrame()
                try afterSnap.toPNG().write(to: URL(fileURLWithPath: afterPath))
                printLine("Saved after screenshot -> \(afterPath)")
            }
        }

        private func parsePoint(_ raw: String) throws -> (Int16, Int16) {
            let parts = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, let x = Int16(parts[0]), let y = Int16(parts[1]) else {
                throw ValidationError("Invalid coordinate '\(raw)'. Expected 'x,y' (e.g. '12,10').")
            }
            return (x, y)
        }
    }

    struct FlashNote: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "flashnote",
            abstract: "Send a FlashNote instant message (and optional file attachments) to a Timbuktu host"
        )

        @OptionGroup var root: AFTCommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions

        @Argument(help: "Target host: AppleTalk 'net.node.socket', NBP name, or IP/hostname")
        var host: String

        @Argument(help: "FlashNote message text")
        var message: String

        @Option(name: .long, help: "Optional local file path(s) to attach to the FlashNote")
        var attach: [String] = []

        func run() async throws {
            root.globalOptions.configureLogging()
            var attachments: [TimbuktuFileAttachment] = []
            for path in attach {
                let url = URL(fileURLWithPath: path)
                let data = try Data(contentsOf: url)
                attachments.append(TimbuktuFileAttachment(
                    filename: url.lastPathComponent,
                    dataFork: data
                ))
            }

            let (provider, cleanup) = try await transport.openNodeAndProvider(host: host, mode: root.globalOptions.mode)
            defer { Task { await cleanup() } }

            let credentials = await auth.resolveCredentials()
            try await explainingReadablePassword {
                try await TimbuktuClient.sendFlashNote(
                    provider: provider,
                    note: TimbuktuFlashNote(message: message, attachments: attachments),
                    credentials: credentials,
                    clientDisplayName: auth.clientName,
                    timeout: .seconds(max(2.0, transport.timeout))
                )
            }
            printLine("FlashNote delivered to \(host)\(attachments.isEmpty ? "" : " with \(attachments.count) attachment(s)").")
        }
    }

    struct Clipboard: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "clipboard",
            abstract: "Pull or push a remote Classic Mac's clipboard via Timbuktu Pro Service 4",
            subcommands: [Get.self, Set.self]
        )

        struct Get: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "get",
                abstract: "Pull text or PICT image from a Timbuktu Pro host's clipboard"
            )

            @OptionGroup var root: AFTCommand
            @OptionGroup var transport: TransportOptions
            @OptionGroup var auth: AuthOptions

            @Argument(help: "Target host: AppleTalk 'net.node.socket', NBP name, or IP/hostname")
            var host: String

            @Option(name: [.short, .long], help: "Write retrieved text or PNG image to a local file")
            var out: String?

            func run() async throws {
                root.globalOptions.configureLogging()
                let (provider, cleanup) = try await transport.openNodeAndProvider(host: host, mode: root.globalOptions.mode)
                defer { Task { await cleanup() } }

                let credentials = await auth.resolveCredentials()
                let content = try await explainingReadablePassword {
                    try await TimbuktuClient.pullClipboard(
                        provider: provider,
                        credentials: credentials,
                        clientDisplayName: auth.clientName,
                        timeout: .seconds(max(5.0, transport.timeout))
                    )
                }
                if content.isEmpty {
                    print("Remote clipboard is empty.")
                    return
                }
                if let outPath = out {
                    let url = URL(fileURLWithPath: outPath)
                    if let png = content.pngImage, content.text == nil || outPath.lowercased().hasSuffix(".png") {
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

        struct Set: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "set",
                abstract: "Push UTF-8 text or a PNG/PICT image to a Timbuktu Pro host's clipboard"
            )

            @OptionGroup var root: AFTCommand
            @OptionGroup var transport: TransportOptions
            @OptionGroup var auth: AuthOptions

            @Argument(help: "Target host: AppleTalk 'net.node.socket', NBP name, or IP/hostname")
            var host: String

            @Argument(help: "UTF-8 text to push to the remote Classic Mac (omit when using --file or --stdin)")
            var text: String?

            @Option(name: [.short, .long], help: "Read text, PNG, or PICT payload from a local file")
            var file: String?

            @Flag(name: .long, help: "Read UTF-8 text payload from stdin")
            var stdin: Bool = false

            func run() async throws {
                root.globalOptions.configureLogging()
                let content: MacClipboardContent
                if let text {
                    content = MacClipboardContent(text: text)
                } else if let file {
                    let data = try Data(contentsOf: URL(fileURLWithPath: file))
                    if MacPNGDecoder.looksLikePNG(data) {
                        content = MacClipboardContent(pngImage: data)
                    } else if MacPICTDecoder.looksLikePICT(data) {
                        content = MacClipboardContent(rawFlavors: [MacScrapFlavor(type: MacScrapFlavor.typePICT, data: data)])
                    } else if let str = String(data: data, encoding: .utf8) {
                        content = MacClipboardContent(text: str)
                    } else {
                        throw ValidationError("File is neither PNG, QuickDraw PICT, nor UTF-8 text.")
                    }
                } else if stdin {
                    let data: Data = await withCheckedContinuation { cont in
                        DispatchQueue.global(qos: .userInitiated).async {
                            cont.resume(returning: FileHandle.standardInput.readDataToEndOfFile())
                        }
                    }
                    guard let str = String(data: data, encoding: .utf8) else {
                        throw ValidationError("Stdin is not valid UTF-8 text.")
                    }
                    content = MacClipboardContent(text: str)
                } else {
                    throw ValidationError("Provide text argument, --file <path>, or --stdin.")
                }

                let (provider, cleanup) = try await transport.openNodeAndProvider(host: host, mode: root.globalOptions.mode)
                defer { Task { await cleanup() } }

                let credentials = await auth.resolveCredentials()
                try await explainingReadablePassword {
                    try await TimbuktuClient.pushClipboard(
                        content,
                        provider: provider,
                        credentials: credentials,
                        clientDisplayName: auth.clientName,
                        timeout: .seconds(max(5.0, transport.timeout))
                    )
                }
                printLine("Pushed \(content.summaryDescription) to \(host).")
            }
        }
    }
}
