// CommandSafetyTests.swift
// AfterTalkCLITests
//
// Commands that must refuse, or say what went wrong, instead of guessing.

#if !os(WASI)

import Foundation
import TestSupport
import Testing
@testable import AfterTalkCLI

@Suite("aft: commands that refuse to guess", .timeLimit(.minutes(2)))
struct CommandSafetyTests {
    let computer: AftComputer

    init() throws {
        computer = try AftComputer("safety")
    }

    @Test("The status of a daemon that does not run is valid JSON for any path")
    func daemonStatusJSON() async throws {
        defer { computer.remove() }
        let result = try await computer.aft(["daemon", "status", "--json", "--status-file", "no \"such\" file"])
        #expect(result.exitCode == 1)
        let status = try #require(try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
        #expect(status["running"] as? Bool == false)
        #expect((status["status_file"] as? String)?.hasSuffix("no \"such\" file") == true)
    }

    @Test("The help of a command group lists all its commands, also when one of them is the default", arguments: [
        (["daemon", "config"], "SUBCOMMANDS"), (["daemon"], "SUBCOMMANDS"), (["daemon", "config", "show"], "USAGE"),
    ])
    func groupHelp(command: [String], expected: String) async throws {
        defer { computer.remove() }
        for flag in ["--help", "-h"] {
            let help = try await computer.aft(command + [flag])
            #expect(help.exitCode == 0 && help.output.contains(expected), "\(help)")
        }
    }

    @Test("The daemon listens on an IPv6 address in brackets")
    func listenOnIPv6() throws {
        #expect(try parseHostPortAllowZero("[::1]:8749") == ("::1", 8749))
        #expect(try parseHostPortAllowZero("127.0.0.1:8749") == ("127.0.0.1", 8749))
        #expect(try parseHostPortAllowZero(":8749") == ("0.0.0.0", 8749))
        for wrong in ["::1:8749", "[::1]", "host", "host:", "host:99999"] {
            #expect(throws: (any Error).self, "\(wrong)") { try parseHostPortAllowZero(wrong) }
        }
    }

    @Test("`aft mac decode` keeps to --max-size-mb for an archive of one layer", arguments: ["bin", "hqx", "zip"])
    func decodeSizeLimit(format: String) async throws {
        defer { computer.remove() }
        try Data(count: 1_500_000).write(to: computer.home.appendingPathComponent("Big"))
        let encoded = try await computer.aft(["mac", "encode", "Big", "--format", format, "-o", "Big.\(format)"])
        #expect(encoded.exitCode == 0, "\(encoded)")
        let refused = try await computer.aft(["mac", "decode", "Big.\(format)", "-o", "small", "--max-size-mb", "1"])
        #expect(refused.exitCode != 0, "\(refused)")
        #expect(!FileManager.default.fileExists(atPath: computer.home.appendingPathComponent("small/Big").path))
        let allowed = try await computer.aft(["mac", "decode", "Big.\(format)", "-o", "large", "--max-size-mb", "2"])
        #expect(allowed.exitCode == 0, "\(allowed)")

        // Only the file counts, not the archive's own headers, checksums and Finder information.
        try Data(count: 1_048_576).write(to: computer.home.appendingPathComponent("Exact"))
        let exact = try await computer.aft(
            ["mac", "encode", "Exact", "--format", format, "--type", "TEXT", "--creator", "ttxt", "-o", "Exact.\(format)"]
        )
        #expect(exact.exitCode == 0, "\(exact)")
        for options in [[], ["--recursive"]] {
            let decoded = try await computer.aft(
                ["mac", "decode", "Exact.\(format)", "-o", "exact\(options.count)", "--max-size-mb", "1"] + options
            )
            #expect(decoded.exitCode == 0, "\(decoded)")
        }
    }

    @Test("An admin key can come from standard input or the environment", arguments: [
        ["daemon", "remote", "pair"], ["daemon", "remote", "pair", "-"],
        ["daemon", "remote", "ws-status", "ws://127.0.0.1:9/ws", "--pair", "-"],
    ])
    func adminKeyInput(arguments: [String]) async throws {
        defer { computer.remove() }
        let arguments = arguments + ["--identity-path", "client.json"]
        // Each says what is wrong with the key that it got.
        let none = try await computer.aft(arguments)
        #expect(none.errorOutput.contains("No admin key was given"), "\(none)")
        let typed = try await computer.aft(arguments, input: "not-a-key\n")
        let set = try await computer.aft(arguments, environment: ["AFTERTALK_ADMIN_KEY": "not-a-key"])
        for result in [typed, set] {
            #expect(result.exitCode != 0 && !result.errorOutput.contains("No admin key was given"), "\(result)")
        }
        let mcp = try await computer.aft(["mcp", "--pair", "-", "--identity-path", "client.json"], input: "not-a-key\n")
        #expect(mcp.errorOutput.contains("AFTERTALK_ADMIN_KEY"), "\(mcp)")
    }

    @Test("Peer commands act only on a peer that was clearly named")
    func peerNames() async throws {
        defer { computer.remove() }
        for command in ["approve", "revoke", "block", "unblock", "ignore", "cancel", "permissions"] {
            // What an unset shell variable gives.
            let empty = try await computer.aft(["p2p", command, ""])
            #expect(empty.exitCode != 0, "\(empty)")
        }
        // A name is no peer ID, so nobody would be blocked.
        let stranger = try await computer.aft(["p2p", "block", "Pat's Mac"])
        #expect(stranger.exitCode != 0, "\(stranger)")

        let id = String(repeating: "ab", count: 32)
        let blocked = try await computer.aft(["p2p", "block", id])
        #expect(blocked.exitCode == 0, "\(blocked)")
        let status = try await computer.aft(["p2p", "status"])
        #expect(status.output.contains("Blocked Peers (1)"), "\(status)")
    }

    @Test("A change to a peer that could not be saved is an error")
    func unsavedPeerChange() async throws {
        defer { computer.remove() }
        // The settings folder can't be created, because a file has its name.
        try Data().write(to: computer.home.appendingPathComponent(".config"))
        let result = try await computer.aft(["p2p", "block", String(repeating: "ab", count: 32)])
        #expect(result.exitCode != 0 && !result.output.contains("Blocked"), "\(result)")
    }

    @Test("`aft talk info` finds the port after an IPv6 address", arguments: [
        ("::1", "::1", 548), ("fe80::1", "fe80::1", 548), ("[::1]:8548", "::1", 8548), ("mac.local:8548", "mac.local", 8548),
    ] as [(String, String, UInt16)])
    func hostAndPort(typed: String, host: String, port: UInt16) {
        #expect(TalkCommand.Info.splitHostPort(typed, defaultPort: 548) == (host, port))
    }

    @Test("`aft p2p run` refuses a visibility, identity or interface it cannot use", arguments: [
        ["--visibility", "everyone"], ["--seed-hex", "1234"], ["--interface", "ltoudp://239.192.76.84:0"],
    ])
    func peerOptions(options: [String]) async throws {
        defer { computer.remove() }
        let result = try await computer.aft(["p2p", "run", "--relay", "ws://127.0.0.1:9", "--no-stun"] + options, timeout: .seconds(30))
        #expect(result.exitCode == 64, "\(result)")
    }

    @Test("`aft p2p run` approves every Trust Request only with relays on this computer", arguments: [
        ["--auto-approve"],
        ["--auto-approve", "--relay", "wss://relay.example.com"],
        ["--auto-approve", "--relay", "ws://127.0.0.1:9", "--relay", "ws://127.0.0.1.example.com:9"],
        ["--auto-approve", "--relay", "ws://127.0.0.1:9", "--bridge-lan"],
        ["--auto-approve-peer", "A7F2-91C4", "--relay", "ws://127.0.0.1:9"],
    ])
    func blanketAutoApproval(options: [String]) async throws {
        defer { computer.remove() }
        let result = try await computer.aft(["p2p", "run", "--no-stun"] + options, timeout: .seconds(30))
        #expect(result.exitCode == 64, "\(result)")
        #expect(result.errorOutput.contains("--auto-approve"), "\(result)")
    }

    @Test("`aft p2p id --seed-hex` names the identity that `aft p2p run --seed-hex` uses")
    func seededIdentity() async throws {
        defer { computer.remove() }
        let result = try await computer.aft(["p2p", "id", "--seed-hex", String(repeating: "a1", count: 32)])
        #expect(result.exitCode == 0, "\(result)")
        #expect(result.output.contains("Peer ID (hex):"), "\(result)")
        #expect(!FileManager.default.fileExists(atPath: computer.home.appendingPathComponent(".config/aftertalk").path))
    }

    @Test("`aft mcp --remote` explains that it takes a peer, not an address")
    func remoteAddress() async throws {
        defer { computer.remove() }
        let result = try await computer.aft(["mcp", "--remote", "192.0.2.1:8749"])
        #expect(result.exitCode == 64, "\(result)")
        #expect(result.errorOutput.contains("--remote-endpoint"), "\(result)")
    }

    @Test("A time that no number of seconds can hold does not end the command", arguments: ["inf", "1e30", "nan", "-5"])
    func endlessTimeout(seconds: String) async throws {
        defer { computer.remove() }
        // It may really wait that long. A failed conversion would have ended it at once with a signal.
        let command = try computer.start(["talk", "info", "127.0.0.1:1", "--timeout=\(seconds)"])
        try await Task.sleep(for: .seconds(2))
        let result = try await command.stop()
        #expect(![SIGILL, SIGTRAP, SIGABRT, SIGSEGV].contains(result.exitCode), "\(result)")
    }

    @Test("A password can't be changed with a login method that has none", arguments: ["guest", "dhx2", "secret"])
    func passwordMethod(name: String) async throws {
        defer { computer.remove() }
        let result = try await computer.aft(["afp", "passwd", "--host", "127.0.0.1", "--port", "1", "--user", "pat", "--uam", name])
        #expect(result.exitCode == 64 && result.errorOutput.contains("dhcast128"), "\(result)")
    }

    @Test("A login without a password is an error")
    func noPassword() async throws {
        defer { computer.remove() }
        let result = try await computer.aft(["afp", "connect", "--host", "127.0.0.1", "--port", "1", "--user", "pat", "--password-stdin", "-c", "ls"])
        #expect(result.exitCode != 0 && !result.errorOutput.isEmpty, "\(result)")
    }

    @Test("A server refuses a transport it does not know, instead of picking a network", arguments: ["ltupod", "slp"])
    func unknownTransport(name: String) async throws {
        defer { computer.remove() }
        let share = try computer.folder("Shared")
        let result = try await computer.aft(
            ["afp", "serve", "--transport", name, "--volume", "\(share.path):Files"], timeout: .seconds(30)
        )
        #expect(result.exitCode == 64, "\(result)")
        #expect(result.errorOutput.contains(name), "\(result)")
    }

    @Test("A script stops at the first command that fails")
    func failingScript() async throws {
        defer { computer.remove() }
        let share = try computer.folder("Shared")
        let port = try unusedPort()
        try Data("Keep me".utf8).write(to: share.appendingPathComponent("Notes"))
        try await computer.whileRunning(
            [
                "afp", "serve", "--tcp-only", "--tcp-host", "127.0.0.1", "--tcp-port", "\(port)",
                "--no-bonjour", "--no-slp", "--guest-write", "--volume", "\(share.path):Projects",
            ],
            isReady: { await accepts(port: port) },
            body: {
                let result = try await computer.aft(
                    ["afp", "connect", "--host", "127.0.0.1", "--port", "\(port)", "--guest", "--volume", "Projects"],
                    input: "get Missing\nrm Notes\n"
                )
                #expect(result.exitCode == 1, "\(result)")
                #expect(FileManager.default.fileExists(atPath: share.appendingPathComponent("Notes").path))
            }
        )
    }

    @Test("A folder that does not exist is not shared")
    func missingShare() async throws {
        defer { computer.remove() }
        for command in [
            ["p2p", "run", "--relay", "ws://127.0.0.1:9", "--no-stun", "--share", "/no/such/folder"],
            ["afp", "serve", "--tcp-only", "--tcp-port", "0", "--volume", "/no/such/folder:Files"],
        ] {
            let result = try await computer.aft(command, timeout: .seconds(30))
            #expect(result.exitCode == 64, "\(result)")
            #expect(result.errorOutput.contains("/no/such/folder"), "\(result)")
        }
    }

    @Test("Two volumes can't have one name")
    func equalVolumeNames() async throws {
        defer { computer.remove() }
        let first = try computer.folder("One"), second = try computer.folder("Two")
        let result = try await computer.aft([
            "afp", "serve", "--tcp-only", "--tcp-port", "0", "--volume", "\(first.path):Music",
            "--volume", "\(second.path):music",
        ], timeout: .seconds(30))
        #expect(result.exitCode == 64, "\(result)")

        let image = computer.home.appendingPathComponent("disk.dsk")
        try HFSImageBuilder(volumeName: "Music").build().write(to: image)
        for volumes in [
            ["--volume", "\(first.path):music", "--image", image.path],
            ["--image", image.path, "--image", image.path],
            ["--volume", "\(first.path):Music", "--proxy-volume", "afp://127.0.0.1/Music"],
        ] {
            let result = try await computer.aft(
                ["afp", "serve", "--tcp-only", "--tcp-port", "0"] + volumes, timeout: .seconds(30)
            )
            #expect(result.exitCode == 64, "\(result)")
            #expect(result.errorOutput.contains("its own name"), "\(result)")
        }
        // The names of the folders, when none is given.
        try FileManager.default.createDirectory(at: second.appendingPathComponent("one"), withIntermediateDirectories: true)
        let shared = try await computer.aft([
            "p2p", "run", "--visibility", "unlisted", "--share", first.path, "--share", second.appendingPathComponent("one").path,
        ], timeout: .seconds(30))
        #expect(shared.exitCode == 64, "\(shared)")
        #expect(shared.errorOutput.contains("its own name"), "\(shared)")
    }

    /// The resources that belong to a driver or font have negative IDs.
    @Test("A resource with a negative ID can be named", arguments: ["resources", "disasm"])
    func negativeResourceID(command: String) async throws {
        defer { computer.remove() }
        try Data("x".utf8).write(to: computer.home.appendingPathComponent("File"))
        let result = try await computer.aft(["mac", command, "File", "--id", "-16455"])
        // The file has no such resource, but the command must understand the ID.
        #expect(!result.errorOutput.contains("Missing value"), "\(result)")
        #expect(result.exitCode != 64 || !result.errorOutput.contains("--id"), "\(result)")
    }

    @Test("`aft netboot serve --apple2` enforces non-default, MacRoman, and isolated stdin credential rules")
    func apple2NetBootCredentialValidationCLI() async throws {
        defer { computer.remove() }
        let bootDir = try computer.folder("a2boot")

        // 1. Both stdin flags simultaneously are refused
        let bothStdin = try await computer.aft([
            "netboot", "serve", "--apple2", "--boot-dir", bootDir.path,
            "--afp-password-stdin", "--a2-afp-password-stdin",
        ])
        #expect(bothStdin.exitCode == 64, "\(bothStdin)")
        #expect(bothStdin.errorOutput.contains("not both"), "\(bothStdin)")

        // 2. Non-MacRoman Apple II username is rejected before binding sockets
        let badMacRoman = try await computer.aft(
            [
                "netboot", "serve", "--apple2", "--boot-dir", bootDir.path,
                "--no-a2-guest", "--afp-user", "ユーザー",
            ],
            environment: ["AFTERTALK_APPLE2_PASSWORD": "secret12"]
        )
        #expect(badMacRoman.exitCode == 64, "\(badMacRoman)")
        #expect(badMacRoman.errorOutput.contains("MacRoman"), "\(badMacRoman)")

        // 3. Case-folded built-in default ("NetBoot" / "netboot") is rejected when Guest is disabled
        let foldedDefault = try await computer.aft(
            [
                "netboot", "serve", "--apple2", "--boot-dir", bootDir.path,
                "--no-a2-guest", "--a2-afp-user", "NetBoot",
            ],
            environment: ["AFTERTALK_APPLE2_PASSWORD": "netboot"]
        )
        #expect(foldedDefault.exitCode == 64, "\(foldedDefault)")
        #expect(foldedDefault.errorOutput.contains("custom non-default"), "\(foldedDefault)")

        // 4. AFTERTALK_APPLE2_PASSWORD pairs with explicit --afp-user when --a2-afp-user is omitted
        //    (passes credential validation and proceeds to transport open, failing only on invalid iface)
        let pairedEnv = try await computer.aft(
            [
                "netboot", "serve", "--apple2", "--boot-dir", bootDir.path,
                "--no-a2-guest", "--afp-user", "bootuser", "--interface", "nonexistent_a2_iface0",
            ],
            environment: ["AFTERTALK_APPLE2_PASSWORD": "secret12"]
        )
        #expect(pairedEnv.exitCode != 64, "Expected credential validation to succeed and fail only on transport: \(pairedEnv)")
        #expect(!pairedEnv.errorOutput.contains("custom non-default"), "\(pairedEnv)")

        // 5. --a2-afp-password-stdin pairs with --a2-afp-user without touching PowerPC
        let stdinA2 = try await computer.aft(
            [
                "netboot", "serve", "--apple2", "--boot-dir", bootDir.path,
                "--no-a2-guest", "--a2-afp-user", "iigsuser", "--a2-afp-password-stdin",
                "--interface", "nonexistent_a2_iface0",
            ],
            input: "secret12\n"
        )
        #expect(stdinA2.exitCode != 64, "Expected --a2-afp-password-stdin to pass validation: \(stdinA2)")
        #expect(!stdinA2.errorOutput.contains("custom non-default"), "\(stdinA2)")
    }
}
#endif
