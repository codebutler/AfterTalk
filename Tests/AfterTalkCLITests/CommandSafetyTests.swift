// CommandSafetyTests.swift
// AfterTalkCLITests
//
// Commands that must refuse, or say what went wrong, instead of guessing.

#if !os(WASI)

import Foundation
import TestSupport
import Testing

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

    @Test("`aft p2p run` refuses a visibility or identity it cannot use", arguments: [
        ["--visibility", "everyone"], ["--seed-hex", "1234"],
    ])
    func peerOptions(options: [String]) async throws {
        defer { computer.remove() }
        let result = try await computer.aft(["p2p", "run", "--relay", "ws://127.0.0.1:9", "--no-stun"] + options, timeout: .seconds(30))
        #expect(result.exitCode == 64, "\(result)")
    }

    @Test("`aft mcp --remote` explains that it takes a peer, not an address")
    func remoteAddress() async throws {
        defer { computer.remove() }
        let result = try await computer.aft(["mcp", "--remote", "192.0.2.1:8749"])
        #expect(result.exitCode == 64, "\(result)")
        #expect(result.errorOutput.contains("--remote-endpoint"), "\(result)")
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
}
#endif
