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
import AfterTalkClient
import AppleTalkCore
import TimbuktuProtocol
import Shared
import ClassicMacFormats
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

    /// How the Mac is reached.
    enum TransportMode: String, ExpressibleByArgument, CaseIterable {
        case ethertalk
        case tcp
    }

    /// The options that say how to reach the Mac.
    struct TransportOptions: ParsableArguments {
        @Option(name: .long, help: "Transport protocol: 'ethertalk' (AppleTalk ATP+ADSP) or 'tcp' (UDP 407 + TCP)")
        var transport: TransportMode = .ethertalk

        @Option(name: [.short, .long], help: "AppleTalk interface (e.g. en0, vmenet0, udp://127.0.0.1:15620, ltoudp, aurp://host:port, tashtalk@/dev/...)")
        var interface: String?

        @Flag(name: .long, help: "Use LocalTalk over UDP (LToUDP, 239.192.76.84:1954)")
        var ltoudp: Bool = false

        @Option(name: .long, help: "TashTalk USB serial device path (e.g. /dev/cu.usbserial-...)")
        var serialDevice: String?

        @Option(name: .long, help: "Remote router for the AURP tunnel (host or host:port)")
        var aurp: String?

        @Option(name: .long, help: "AppleTalk zone for NBP lookup (default: '*', all zones)")
        var zone: String = "*"

        @Option(name: .long, help: "UDP transaction port for --transport tcp (default: 407)")
        var port: UInt16 = TimbuktuConstants.defaultUDPPort

        @Option(name: .long, help: "Network timeout in seconds (default: 5.0)")
        var timeout: Double = 5.0

        func resolve() throws -> NetworkTransport {
            try AppleTalkDatagramOpener.resolveTransport(
                interface: interface,
                ltoudp: ltoudp,
                aurp: aurp,
                serialDevice: serialDevice
            )
        }

        func openNodeAndProvider(
            host: String,
            mode: RuntimeMode
        ) async throws -> (provider: any TimbuktuTransportProvider, cleanup: @Sendable () async -> Void) {
            if transport == .tcp {
                let provider = TimbuktuTCPIPTransportProvider(host: host, udpPort: port)
                return (provider, {})
            }

            let connector = try connector(mode: mode)
            let limit: Duration = .seconds(max(1.0, min(timeout, 3.0)))
            guard let address = try await connector.address(of: host, zone: zone, timeout: limit) else {
                throw ValidationError("Could not find Timbuktu host '\(host)' in zone '\(zone)'. Run 'aft timbuktu list' first.")
            }
            let connection = try await connector.connect(to: address)
            return (connection.provider, connection.close)
        }

        func connector(mode: RuntimeMode) throws -> TimbuktuAppleTalkConnector {
            TimbuktuAppleTalkConnector(transport: try resolve(), mode: mode)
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

    /// The options with which the user signs in.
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
            let endpoints = try await transport.connector(mode: root.globalOptions.mode).discoverHosts(
                zone: transport.zone, timeout: .option(seconds: transport.timeout, atLeast: 0.5)
            )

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
            try await withCleanup(cleanup) {
                let info = try await TimbuktuClient.queryHostInfo(
                    provider: provider,
                    service: svc,
                    timeout: .option(seconds: transport.timeout, atLeast: 1)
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
            try await withCleanup(cleanup) {
                let credentials = await auth.resolveCredentials()
                let frame = try await explainingReadablePassword {
                    try await TimbuktuClient.captureScreenshot(
                        provider: provider,
                        credentials: credentials,
                        clientDisplayName: auth.clientName,
                        timeout: .option(seconds: transport.timeout, atLeast: 2),
                        settleDuration: .milliseconds(max(50, settleMs))
                    )
                }
                let png = frame.toPNG()
                try png.write(to: URL(fileURLWithPath: out))
                printLine("Captured \(frame.width)x\(frame.height) (\(frame.pixelDepth)-bit, seq \(frame.sequenceNumber)) -> \(out) (\(png.count) bytes)")
                if !frame.isFullyDrawn {
                    printLine("The picture may be incomplete: the host has not drawn the whole screen. Try a longer --settle-ms or --timeout.")
                }
            }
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
            let parsedMods = try parseModifiers()
            let (provider, cleanup) = try await transport.openNodeAndProvider(host: host, mode: root.globalOptions.mode)
            try await withCleanup(cleanup) {
                let credentials = await auth.resolveCredentials()
                let session = try await explainingReadablePassword {
                    try await TimbuktuClient.openScreenSession(
                        provider: provider,
                        mode: .control,
                        credentials: credentials,
                        clientDisplayName: auth.clientName,
                        timeout: .option(seconds: transport.timeout, atLeast: 2)
                    )
                }
                try await withCleanup({ await session.close() }) {
                    // Wait for initial screen paint burst to settle before injecting Control input.
                    let initialFrame = try await session.waitForFrame(afterSequence: 0, timeout: .option(seconds: transport.timeout, atLeast: 2))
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
            }
        }

        /// The keys named by `--modifiers`. An unknown name is an error: the key without its modifier
        /// would do something else in the front application.
        func parseModifiers() throws -> TimbuktuModifiers {
            guard let modifiers, !modifiers.isEmpty else { return [] }
            guard let parsed = ClassicMacModifiers.parse(modifiers.split(separator: ",").map(String.init)) else {
                throw ValidationError(
                    "Invalid --modifiers '\(modifiers)'. Use command, shift, option, control, or capslock, separated by commas."
                )
            }
            return TimbuktuModifiers(rawValue: parsed.rawValue)
        }

        func validate() throws {
            _ = try parseModifiers()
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
            let attachments = try attach.map { try TimbuktuFileAttachment(contentsOf: URL(fileURLWithPath: $0)) }

            let (provider, cleanup) = try await transport.openNodeAndProvider(host: host, mode: root.globalOptions.mode)
            try await withCleanup(cleanup) {
                let credentials = await auth.resolveCredentials()
                try await explainingReadablePassword {
                    try await TimbuktuClient.sendFlashNote(
                        provider: provider,
                        note: TimbuktuFlashNote(message: message, attachments: attachments),
                        credentials: credentials,
                        clientDisplayName: auth.clientName,
                        timeout: .option(seconds: transport.timeout, atLeast: 2)
                    )
                }
                printLine("FlashNote delivered to \(host)\(attachments.isEmpty ? "" : " with \(attachments.count) attachment(s)").")
            }
        }
    }

    struct Clipboard: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "clipboard",
            abstract: "Pull or push a remote vintage Mac's clipboard via Timbuktu Pro Service 4",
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
                try await withCleanup(cleanup) {
                    let credentials = await auth.resolveCredentials()
                    let content = try await explainingReadablePassword {
                        try await TimbuktuClient.pullClipboard(
                            provider: provider,
                            credentials: credentials,
                            clientDisplayName: auth.clientName,
                            timeout: .option(seconds: transport.timeout, atLeast: 5)
                        )
                    }
                    if content.isEmpty {
                        print("Remote clipboard is empty.")
                        return
                    }
                    if let outPath = out {
                        let url = URL(fileURLWithPath: outPath)
                        if let image = content.imageFile, content.text == nil || [".png", ".jpg", ".jpeg"].contains(where: outPath.lowercased().hasSuffix) {
                            try image.data.write(to: url)
                            printLine("Saved \(image.formatName) image (\(content.imageWidth ?? 0)x\(content.imageHeight ?? 0), \(image.data.count) bytes) -> \(outPath)")
                        } else if let text = content.text {
                            try Data(text.utf8).write(to: url)
                            printLine("Saved UTF-8 text (\(text.count) chars) -> \(outPath)")
                        } else if let image = content.imageFile {
                            try image.data.write(to: url)
                            printLine("Saved \(image.formatName) image (\(image.data.count) bytes) -> \(outPath)")
                        } else {
                            throw CLIError.nothingToSave(clipboard: content)
                        }
                    } else if let text = content.text {
                        printText(text)
                    } else if let image = content.imageFile {
                        printLine("Remote clipboard contains PICT image (\(content.imageWidth ?? 0)x\(content.imageHeight ?? 0), \(image.data.count) bytes \(image.formatName)). Pass --out <file> to save.")
                    } else {
                        printLine("Remote clipboard: \(content.summaryDescription)")
                    }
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

            @Argument(help: "UTF-8 text to push to the remote vintage Mac (omit when using --file or --stdin)")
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
                    } else if let picture = MacPICTDecoder.pictureData(in: data) {
                        content = MacClipboardContent(rawFlavors: [MacScrapFlavor(type: MacScrapFlavor.typePICT, data: picture)])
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
                try await withCleanup(cleanup) {
                    let credentials = await auth.resolveCredentials()
                    try await explainingReadablePassword {
                        try await TimbuktuClient.pushClipboard(
                            content,
                            provider: provider,
                            credentials: credentials,
                            clientDisplayName: auth.clientName,
                            timeout: .option(seconds: transport.timeout, atLeast: 5)
                        )
                    }
                    printLine("Pushed \(content.summaryDescription) to \(host).")
                }
            }
        }
    }
}
