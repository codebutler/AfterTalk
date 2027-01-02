// AppleTalkTests.swift
// AfterTalkCLITests
//
// Several `aft` processes on one AppleTalk network. The network is a UDP hub on this computer that
// carries Ethernet frames, the same link that the emulated Macs in scripts/vm-lab use.

#if !os(WASI)

import ClassicMacArchives
import Foundation
import TestSupport
import Testing

@Suite("aft: AppleTalk network", .timeLimit(.minutes(3)))
struct AppleTalkTests {
    let computer: AftComputer
    let hub: LoopbackUDPL2Hub
    let network: String

    init() throws {
        computer = try AftComputer("appletalk")
        hub = try LoopbackUDPL2Hub()
        network = "udp://127.0.0.1:\(hub.port)"
    }

    func finish() {
        hub.stop()
        computer.remove()
    }

    /// The AppleTalk address on the line that names `service`.
    func address(of service: String, in output: String) -> String? {
        output.split(separator: "\n").first { $0.contains(service) }?
            .split { !($0.isNumber || $0 == ".") }
            .map(String.init)
            .last { $0.split(separator: ".").count == 3 && $0.allSatisfy { $0.isNumber || $0 == "." } }
    }

    func discover(_ options: [String] = []) async throws -> String {
        try await computer.aft(["talk", "discover", "--interface", network, "--timeout", "1"] + options).output
    }

    @Test("People chat in a room while its host waits at the keyboard")
    func chatRoom() async throws {
        defer { finish() }
        func rooms() async throws -> String {
            try await computer.aft(["chat", "rooms", "--interface", network]).output
        }
        try await computer.whileRunning(
            ["chat", "serve", "--interface", network, "--name", "Lounge", "--join"], input: nil,
            isReady: { try await rooms().contains("Lounge") }
        ) {
            for name in ["Grace", "Alan"] {
                let sent = try await computer.aft(["chat", "send", "Lounge", "Hello", "--computer-name", name, "--interface", network])
                #expect(sent.exitCode == 0, "\(sent)")
            }
        }
    }

    @Test("`talk resolve` fails when it finds nothing", arguments: ["No Such Mac", "0.99", "0.99.128"])
    func resolveNothing(target: String) async throws {
        defer { finish() }
        let result = try await computer.aft(["talk", "resolve", target, "--interface", network])
        #expect(result.exitCode == 1, "\(result)")
    }

    @Test("A file server is found by name, answers a ping, and shares its files")
    func fileServer() async throws {
        defer { finish() }
        let share = try computer.folder("Shared")
        try Data("Hello from 1994\n".utf8).write(to: share.appendingPathComponent("Read Me"))
        try await computer.whileRunning(
            ["afp", "serve", "--interface", network, "--name", "Attic Mac", "--volume", "\(share.path):Projects", "--guest-write"],
            isReady: { try await discover().contains("Attic Mac") }
        ) {
            let found = try await discover()
            let serverAddress = try #require(address(of: "Attic Mac", in: found), "\(found)")

            let ping = try await computer.aft(
                ["talk", "ping", "Attic Mac:AFPServer", "--interface", network, "--count", "2", "--interval", "0.1"]
            )
            #expect(ping.exitCode == 0, "\(ping)")

            let text = try await computer.aft([
                "afp", "connect", "--transport", "ethertalk", "--interface", network, "--host", serverAddress,
                "--guest", "--volume", "Projects", "--command", "cat \"Read Me\"",
            ])
            #expect(text.exitCode == 0, "\(text)")
            #expect(text.output.contains("Hello from 1994"))

            // The other commands that connect to a file server take the same options.
            let backup = try await computer.aft([
                "afp", "backup", "--interface", network, "--host", serverAddress, "--guest", "--dest", "Backups",
            ])
            #expect(backup.exitCode == 0, "\(backup)")
            let saved = FileManager.default.enumerator(atPath: computer.home.appendingPathComponent("Backups").path)?
                .compactMap { $0 as? String } ?? []
            #expect(saved.contains { $0.hasSuffix("/Read Me") }, "\(saved)")

            try BinHex4.encode(game).write(to: computer.home.appendingPathComponent("game.hqx"))
            let unpack = try await computer.aft([
                "afp", "unpack", "game.hqx", "/", "--interface", network, "--host", serverAddress, "--guest",
            ])
            #expect(unpack.exitCode == 0, "\(unpack)")
        }
        #expect(try await !discover().contains("Attic Mac"), "A stopped server should be gone")
    }

    @Test("A document sent to a virtual LaserWriter is saved")
    func printer() async throws {
        defer { finish() }
        let printouts = try computer.folder("Printouts")
        let document = "%!PS-Adobe-3.0\n%%Title: Invitation\n/Times-Roman findfont 12 scalefont setfont\n72 720 moveto (Party) show\nshowpage\n%%EOF\n"
        try Data(document.utf8).write(to: computer.home.appendingPathComponent("invitation.ps"))
        try await computer.whileRunning(
            [
                "print", "serve", "--interface", network, "--name", "Attic Printer",
                "--output-dir", printouts.path, "--output-format", "raw",
            ],
            isReady: { try await discover(["--type", "LaserWriter"]).contains("Attic Printer") }
        ) {
            let list = try await computer.aft(["print", "list", "--interface", network, "--timeout", "1"])
            #expect(list.output.contains("Attic Printer"), "\(list)")

            let send = try await computer.aft(
                ["print", "send", "invitation.ps", "--interface", network, "--printer", "Attic Printer"]
            )
            #expect(send.exitCode == 0, "\(send)")

            // The printer saves the job after it has told the sender that all of it arrived.
            // It first reserves the file name with an empty file, so wait for the content too.
            var printed = Data()
            for _ in 0..<100 where printed.isEmpty {
                try await Task.sleep(for: .milliseconds(100))
                if let file = try FileManager.default.contentsOfDirectory(atPath: printouts.path).first {
                    printed = (try? Data(contentsOf: printouts.appendingPathComponent(file))) ?? Data()
                }
            }
            #expect(printed.range(of: Data("(Party) show".utf8)) != nil)

            // The AirPrint bridge offers the same printer to phones, and also stops cleanly.
            let port = try unusedPort()
            try await computer.whileRunning(
                [
                    "print", "airprint", "--interface", network, "--printer", "Attic Printer",
                    "--bind", "127.0.0.1", "--port", "\(port)", "--no-bonjour",
                ],
                isReady: { await accepts(port: port) },
                body: {}
            )
        }
    }

    @Test("A document that a virtual printer accepted just before it was stopped is still saved")
    func printerStoppedAfterJob() async throws {
        defer { finish() }
        let printouts = try computer.folder("Printouts")
        try Data("%!PS-Adobe-3.0\n%%Title: Invitation\nshowpage\n%%EOF\n".utf8)
            .write(to: computer.home.appendingPathComponent("invitation.ps"))
        try await computer.whileRunning(
            [
                "print", "serve", "--interface", network, "--name", "Attic Printer",
                "--output-dir", printouts.path, "--output-format", "raw",
            ],
            isReady: { try await discover(["--type", "LaserWriter"]).contains("Attic Printer") }
        ) {
            let send = try await computer.aft(
                ["print", "send", "invitation.ps", "--interface", network, "--printer", "Attic Printer"]
            )
            #expect(send.exitCode == 0, "\(send)")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: printouts.path).count == 1)
    }

    @Test("A time server gives the right time to old and new computers")
    func time() async throws {
        defer { finish() }
        let port = try unusedPort()
        try await computer.whileRunning(
            [
                "time", "serve", "--interface", network, "--name", "Attic Clock", "--gmt",
                "--sntp-host", "127.0.0.1", "--sntp-port", "\(port)",
            ],
            isReady: { try await discover(["--type", "TimeLord"]).contains("Attic Clock") }
        ) {
            let queries = [
                ["--interface", network, "--timeout", "2"],
                ["--sntp", "127.0.0.1", "--port", "\(port)"],
            ]
            for query in queries {
                let before = Date()
                let result = try await computer.aft(["time", "query"] + query)
                #expect(result.exitCode == 0, "\(result)")
                let time = try #require(utcTime(in: result.output), "\(result)")
                // TimeLord counts whole seconds.
                #expect(time > before.addingTimeInterval(-2) && time < Date().addingTimeInterval(2), "\(result)")
            }
        }
    }

    /// One command of each family, on a network where nobody answers.
    static let clientCommands = [
        ["talk", "zones"],
        ["talk", "discover", "--timeout", "1"],
        ["talk", "ping", "Nobody:AFPServer", "--count", "1"],
        ["talk", "resolve", "Nobody:AFPServer"],
        ["print", "list", "--timeout", "1"],
        ["print", "status", "Nobody"],
        ["print", "utility", "info", "--printer", "Nobody"],
        ["time", "query", "--timeout", "1"],
        ["ana", "list", "--timeout", "1"],
        ["ana", "status", "65280.99"],
        ["ppc", "hosts", "--timeout", "1"],
        ["ppc", "list", "Nobody"],
        ["timbuktu", "list", "--timeout", "1"],
    ]

    @Test("A command closes its connection before it ends, and can run again at once", arguments: clientCommands)
    func closes(command: [String]) async throws {
        defer { finish() }
        for _ in 0..<2 {
            let before = hub.registrationCount
            let result = try await computer.aft(command + ["--interface", network])
            #expect(hub.registrationCount > before, "The command never used the network. \(result)")
            #expect(await hub.everyDeviceHasLeft(), "\(result)")
        }
    }

    /// The ISO 8601 time in the output of `aft time query`.
    func utcTime(in output: String) -> Date? {
        let style = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        return output.split(whereSeparator: \.isWhitespace).lazy.compactMap { try? style.parse(String($0)) }.first
    }

    @Test("talk sniff rejects promiscuous EtherTalk capture in --mode xpc")
    func xpcRejectsPromiscuousEtherTalkSniff() async throws {
        defer { finish() }
        let result = try await computer.aft(["--mode", "xpc", "talk", "sniff", "-i", "en0"])
        #expect(result.exitCode == 64, "\(result)")
        #if os(macOS)
        #expect(result.errorOutput.contains("Promiscuous EtherTalk packet capture is not supported in --mode xpc"), "\(result)")
        #else
        #expect(result.errorOutput.contains("--mode xpc is only supported on macOS"), "\(result)")
        #endif
    }
}

#endif
