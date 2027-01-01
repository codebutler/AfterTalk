// FileSharingTests.swift
// AfterTalkCLITests
//
// `aft afp serve` and `aft afp connect` together, over real sockets.

#if !os(WASI)

import ClassicMacArchives
import Foundation
import TestSupport
import Testing
import Utilities

/// A classic Mac application: its code is in the resource fork, and Finder opens it by its type.
let game = ClassicMacFile(
    filename: "Maze Game",
    fileType: FourCharCode("APPL"),
    creator: FourCharCode("MAZE"),
    dataFork: Data("Level data".utf8),
    resourceFork: Data((0..<3000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
)

@Suite("aft: file sharing", .timeLimit(.minutes(3)))
struct FileSharingTests {
    let computer: AftComputer
    let share: URL
    let port: UInt16

    init() throws {
        computer = try AftComputer("sharing")
        share = try computer.folder("Shared")
        port = try unusedPort()
    }

    /// Runs `body` while `aft afp serve` shares `share` as "Projects".
    func sharing(
        _ options: [String] = [],
        password: String? = nil,
        body: () async throws -> Void
    ) async throws {
        defer { computer.remove() }
        try await computer.whileRunning(
            [
                "afp", "serve", "--tcp-only", "--tcp-host", "127.0.0.1", "--tcp-port", "\(port)",
                "--no-bonjour", "--no-slp", "--volume", "\(share.path):Projects",
            ] + options,
            environment: password.map { ["AFTERTALK_SERVER_PASSWORD": $0] } ?? [:],
            isReady: { await accepts(port: port) },
            body: body
        )
    }

    /// Runs `aft afp connect` with the given options.
    func connect(
        _ options: [String],
        environment: [String: String] = [:],
        input: String = ""
    ) async throws -> CommandResult {
        try await computer.aft(
            ["afp", "connect", "--host", "127.0.0.1", "--port", "\(port)"] + options,
            environment: environment,
            input: input
        )
    }

    /// Runs one command on the shared volume as a guest.
    func guest(_ command: String) async throws -> CommandResult {
        try await connect(["--guest", "--volume", "Projects", "--command", command])
    }

    @Test("A guest sees the volume and reads its files")
    func guestReads() async throws {
        try Data("Hello from 1994\n".utf8).write(to: share.appendingPathComponent("Read Me"))
        try await sharing {
            let volumes = try await connect(["--guest", "--list-volumes"])
            #expect(volumes.exitCode == 0, "\(volumes)")
            #expect(volumes.output == "Projects\n")

            let list = try await guest("ls -l")
            #expect(list.exitCode == 0, "\(list)")
            #expect(list.output.contains("Read Me"))

            let text = try await guest("cat \"Read Me\"")
            #expect(text.output.contains("Hello from 1994"))
        }
    }

    @Test("Guests cannot change files unless the owner allows it")
    func guestsOnlyRead() async throws {
        try Data("Keep me".utf8).write(to: share.appendingPathComponent("Notes"))
        try await sharing {
            for command in ["mkdir Mine", "rm Notes", "mv Notes Other"] {
                let result = try await guest(command)
                #expect(result.exitCode == 1, "\(result)")
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: share.path).filter { !$0.hasPrefix(".") } == ["Notes"])
        }
    }

    @Test("A read-only server refuses changes from a user with a password")
    func readOnlyServer() async throws {
        try Data("Keep me".utf8).write(to: share.appendingPathComponent("Notes"))
        try await sharing(["--read-only", "--auth-user", "pat"], password: "secret") {
            let options = ["--user", "pat", "--volume", "Projects", "--command"]
            let read = try await connect(options + ["cat Notes"], environment: ["AFTERTALK_PASSWORD": "secret"])
            #expect(read.output.contains("Keep me"), "\(read)")
            let delete = try await connect(options + ["rm Notes"], environment: ["AFTERTALK_PASSWORD": "secret"])
            #expect(delete.exitCode == 1, "\(delete)")
            #expect(FileManager.default.fileExists(atPath: share.appendingPathComponent("Notes").path))
        }
    }

    @Test("A whole volume is saved as a zip with the volume's name")
    func zipOfVolume() async throws {
        try Data("Hello".utf8).write(to: share.appendingPathComponent("Read Me"))
        try await sharing {
            for command in ["get --zip /", "get --zip / all.zip"] {
                let result = try await guest(command)
                #expect(result.exitCode == 0, "\(result)")
            }
            for name in ["Projects.zip", "all.zip"] {
                let zip = try Data(contentsOf: computer.home.appendingPathComponent(name))
                #expect(zip.range(of: Data("Projects/Read Me".utf8)) != nil)
            }
        }
    }

    @Test("`get .` saves the current folder and stays in it")
    func currentFolder() async throws {
        let inner = share.appendingPathComponent("A/B")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try Data("PARENT".utf8).write(to: share.appendingPathComponent("A/Read Me"))
        try Data("CHILD".utf8).write(to: inner.appendingPathComponent("Read Me"))
        try await sharing {
            for (command, copy) in [("get . Copy", "Copy"), ("get .", "B")] {
                let result = try await connect(["--guest", "--volume", "Projects"], input: "cd A/B\n\(command)\ncat \"Read Me\"\n")
                #expect(result.exitCode == 0, "\(result)")
                #expect(result.output.contains("CHILD"), "\(result)")
                let saved = computer.home.appendingPathComponent(copy).appendingPathComponent("Read Me")
                #expect(try String(contentsOf: saved, encoding: .utf8) == "CHILD")
            }
        }
    }

    /// "!Logo" comes before "._!Logo" in the folder, and "Logo" comes after "._Logo".
    @Test("A downloaded \"._Name\" is not lost when \"Name\" is saved too", arguments: ["Logo", "!Logo"])
    func appleDoubleOnServer(name: String) async throws {
        let sidecar = AppleDouble.build(finderInfo: nil, resourceFork: Data("only copy".utf8))
        var image = HFSImageBuilder(volumeName: "Mixed Disk")
        image.addFile("._\(name)", type: "????", creator: "????", dataFork: sidecar)
        image.addFile(name, type: "TEXT", creator: "ttxt", dataFork: Data("picture".utf8))
        let disk = computer.home.appendingPathComponent("mixed.dsk")
        try image.build().write(to: disk)
        try await sharing(["--image", disk.path]) {
            let result = try await connect(["--guest", "--volume", "Mixed Disk", "--command", "get / Copy"])
            let copy = computer.home.appendingPathComponent("Copy")
            #expect(try Data(contentsOf: copy.appendingPathComponent(name)) == Data("picture".utf8))
            #expect(MetadataPreserver.readResourceFork(at: copy.appendingPathComponent(name).path) == Data("only copy".utf8))
            #if !os(macOS)
            // The type of `name` has no place.
            #expect(result.exitCode != 0 && result.output.contains("without its resource fork"), "\(result)")
            #endif
        }
    }

    @Test("A resource with a negative ID can be shown")
    func negativeResourceID() async throws {
        try Data().write(to: share.appendingPathComponent("Icons"))
        try await sharing {
            let result = try await guest("resdump Icons icl8 -16455")
            #expect(!"\(result)".contains("Unknown option"), "\(result)")
        }
    }

    @Test("Folders and files can be created, renamed, and deleted")
    func changesFiles() async throws {
        try await sharing(["--guest-write"]) {
            try Data("Draft".utf8).write(to: computer.home.appendingPathComponent("draft.txt"))
            for command in ["mkdir Letters", "put draft.txt", "mv draft.txt \"Final Letter\""] {
                let result = try await guest(command)
                #expect(result.exitCode == 0, "\(result)")
            }
            var isFolder: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: share.appendingPathComponent("Letters").path, isDirectory: &isFolder))
            #expect(isFolder.boolValue)
            #expect(try Data(contentsOf: share.appendingPathComponent("Final Letter")) == Data("Draft".utf8))
            #expect(!FileManager.default.fileExists(atPath: share.appendingPathComponent("draft.txt").path))

            let delete = try await guest("rm \"Final Letter\"")
            #expect(delete.exitCode == 0, "\(delete)")
            #expect(!FileManager.default.fileExists(atPath: share.appendingPathComponent("Final Letter").path))
        }
    }

    @Test("An application still opens on a Mac after a trip through a server")
    func applicationSurvives() async throws {
        try await sharing(["--guest-write"]) {
            try BinHex4.encode(game).write(to: computer.home.appendingPathComponent("game.hqx"))
            let decode = try await computer.aft(["mac", "decode", "game.hqx", "--output-dir", "Before"])
            #expect(decode.exitCode == 0, "\(decode)")
            let put = try await guest("put \"Before/Maze Game\"")
            #expect(put.exitCode == 0, "\(put)")

            let info = try await guest("stat \"Maze Game\"")
            #expect(info.output.contains("Type: APPL"), "\(info)")
            #expect(info.output.contains("Creator: MAZE"))
            #expect(info.output.contains("Resource fork: 3000 bytes"))

            _ = try computer.folder("After")
            let get = try await guest("get \"Maze Game\" \"After/Maze Game\"")
            #expect(get.exitCode == 0, "\(get)")
            let encode = try await computer.aft(
                ["mac", "encode", "After/Maze Game", "--format", "binhex", "--output", "after.hqx"]
            )
            #expect(encode.exitCode == 0, "\(encode)")

            let result = try BinHex4.decode(Data(contentsOf: computer.home.appendingPathComponent("after.hqx")))
            #expect(result.filename == game.filename)
            #expect(result.fileType == game.fileType)
            #expect(result.creator == game.creator)
            #expect(result.dataFork == game.dataFork)
            #expect(result.resourceFork == game.resourceFork)
        }
    }

    @Test("A disk image is shared as a volume that nobody can change")
    func diskImage() async throws {
        var image = HFSImageBuilder(volumeName: "Install Disk")
        image.addFile("Read Me", type: "TEXT", creator: "ttxt", dataFork: Data("Insert disk 2".utf8))
        try image.build().write(to: computer.home.appendingPathComponent("install.dsk"))
        try await sharing(["--guest-write", "--image", computer.home.appendingPathComponent("install.dsk").path]) {
            let volumes = try await connect(["--guest", "--list-volumes"])
            #expect(volumes.output.split(separator: "\n").sorted() == ["Install Disk", "Projects"])

            let options = ["--guest", "--volume", "Install Disk", "--command"]
            let text = try await connect(options + ["cat \"Read Me\""])
            #expect(text.output.contains("Insert disk 2"), "\(text)")
            let change = try await connect(options + ["mkdir Mine"])
            #expect(change.exitCode == 1, "\(change)")
        }
    }

    @Test("The right password opens the server, from stdin or the environment. A wrong one does not")
    func passwords() async throws {
        try await sharing(["--auth-user", "pat", "--no-guest"], password: "secret") {
            let list = ["--user", "pat", "--list-volumes"]
            let fromEnvironment = try await connect(list, environment: ["AFTERTALK_PASSWORD": "secret"])
            #expect(fromEnvironment.exitCode == 0, "\(fromEnvironment)")
            #expect(fromEnvironment.output.contains("Projects"))

            let fromInput = try await connect(list + ["--password-stdin"], input: "secret\n")
            #expect(fromInput.exitCode == 0, "\(fromInput)")
            #expect(fromInput.output.contains("Projects"))

            let wrong = try await connect(list, environment: ["AFTERTALK_PASSWORD": "guess"])
            #expect(wrong.exitCode != 0, "\(wrong)")
            #expect(!wrong.output.contains("Projects"))

            let guest = try await connect(["--guest", "--list-volumes"])
            #expect(guest.exitCode != 0, "\(guest)")
            #expect(!guest.output.contains("Projects"))
        }
    }

    @Test("A password never crosses the network unencrypted unless the person asks for it")
    func unencryptedPassword() async throws {
        try await sharing(["--auth-user", "pat", "--no-guest", "--tcp-uams", "cleartext"], password: "secret") {
            let list = ["--user", "pat", "--list-volumes"]
            let password = ["AFTERTALK_PASSWORD": "secret"]
            let refused = try await connect(list, environment: password)
            #expect(refused.exitCode != 0, "\(refused)")
            #expect((refused.output + refused.errorOutput).contains("--uam cleartext"), "The error should say how to go on")

            let allowed = try await connect(list + ["--uam", "cleartext"], environment: password)
            #expect(allowed.exitCode == 0, "\(allowed)")
            #expect(allowed.output.contains("Projects"))
        }
    }

    @Test("A script can tell that a command failed")
    func failuresHaveExitCodes() async throws {
        let noServer = try await connect(["--guest", "--list-volumes"])
        #expect(noServer.exitCode != 0, "\(noServer)")

        try await sharing {
            let volume = try await connect(["--guest", "--volume", "Nothing", "--command", "ls"])
            #expect(volume.exitCode != 0, "\(volume)")
            #expect(volume.output.contains("Projects"), "The error should name the volumes that exist")

            let file = try await guest("cat Nothing")
            #expect(file.exitCode != 0, "\(file)")

            let command = try await guest("dance")
            #expect(command.exitCode != 0, "\(command)")
        }
    }

    @Test("Internet Peering with a shared folder starts and stops cleanly")
    func peering() async throws {
        defer { computer.remove() }
        // No relay listens on port 1 of this computer, so nothing leaves it.
        let running = try computer.start([
            "p2p", "run", "--no-stun", "--no-auto-lan-bridge", "--relay", "ws://127.0.0.1:1",
            "--share", "Projects=\(share.path)", "--status-json",
        ])
        for _ in 0..<300 where !running.output.contains("\"ready\"") && !running.hasExited {
            try await Task.sleep(for: .milliseconds(100))
        }
        let result = try await running.stop()
        #expect(result.output.contains("\"ready\""), "\(result)")
        #expect(result.exitCode == 0, "\(result)")
    }

    @Test("Options that contradict each other are refused before the server starts", arguments: [
        [],
        ["--volume", "/tmp:Files", "--no-guest"],
        ["--volume", "/tmp:Files", "--read-only", "--guest-write"],
        ["--volume", "/tmp:Files", "--read-only", "--time-machine"],
        ["--volume", "/tmp:Files", "--auth-user", "pat"],
        ["--proxy-volume", "afp://pat:secret@127.0.0.1/Files"],
    ])
    func contradictions(options: [String]) async throws {
        defer { computer.remove() }
        let result = try await computer.aft(["afp", "serve", "--tcp-only", "--tcp-port", "\(port)"] + options)
        #expect(result.exitCode == 64, "\(result)")
        #expect(!result.errorOutput.contains("secret"), "An error must not repeat a password")
    }

    @Test("Every command that connects to a server refuses the same mistakes", arguments: [
        ["connect", "--guest", "--list-volumes"],
        ["passwd", "--user", "pat"],
        ["backup", "--guest", "--dest", "Backups"],
        ["unpack", "game.hqx", "/", "--guest"],
        ["mount", "Volume", "--guest"],
    ])
    func connectionMistakes(command: [String]) async throws {
        defer { computer.remove() }
        for mistake in [
            ["--transport", "carrier-pigeon"],
            ["--transport", "aurp"],
            ["--local-node", "300"],
        ] {
            let result = try await computer.aft(["afp"] + command + ["--host", "65280.1.250"] + mistake)
            #expect(result.exitCode == 64, "\(result)")
        }
    }
}

#endif
