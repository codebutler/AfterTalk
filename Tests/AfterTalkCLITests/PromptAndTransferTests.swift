// PromptAndTransferTests.swift
// AfterTalkCLITests
//
// The AFP prompt: completing names with Tab, and files whose names or resource forks could get mixed up.

#if !os(WASI)

import AFPProtocol
import AfterTalkClient
import ClassicMacArchives
import Foundation
import TestSupport
import Testing
import ClassicMacFormats
import Utilities
@testable import AfterTalkCLI

@Suite("aft: lines typed in the Lobby")
struct LobbyCommandTests {
    @Test("A command is found also after spaces and tabs, so that a private message does not go to everybody")
    func commands() {
        for line in ["/msg Anna Are you there?", "  /msg Anna Are you there?", "\t/MSG\tAnna  Are you there?", "/msg \"Anna\" Are you there?"] {
            let command = LobbyCommand(line)
            #expect([command.name, command.computer, command.text] == ["msg", "Anna", "Are you there?"], "\(line)")
        }
        #expect(LobbyCommand("/send Anna ~/My Files/Read Me").text == "~/My Files/Read Me")
        #expect(LobbyCommand("/save Anna").computer == "Anna")
        #expect(LobbyCommand("/stop Anna Read Me").text == "Read Me")
        #expect(LobbyCommand(" /block Ben's Mac ").computer == "Ben's Mac")
        #expect(LobbyCommand("/mgs Anna Hello").name == "mgs", "Refused, not sent")
        for line in ["Hello /msg", "/etc/hosts is a file", "/", "// no"] { #expect(LobbyCommand(line).name.isEmpty, "\(line)") }
    }
}

@Suite("aft: completing a line with Tab")
struct CompletionTests {
    private func complete(_ line: String, remote: [String] = []) -> [String] {
        REPLRunner.completions(for: line) { _, _ in remote }
    }

    @Test("A local path keeps its folder")
    func localFolder() throws {
        let folder = try makeTempDir("completion")
        defer { try? FileManager.default.removeItem(at: folder) }
        let base = folder.path
        try Data().write(to: folder.appendingPathComponent("foo.txt"))
        try Data().write(to: folder.appendingPathComponent("My \"new\" file"))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)

        #expect(complete("put \(base)/fo") == ["put \(base)/foo.txt"])
        #expect(complete("put \(base)/s") == ["put \(base)/sub/"])
        #expect(complete("put \(base)/").count == 3)
        #expect(complete("put \"\(base)/My ") == ["put \"\(base)/My \\\"new\\\" file\""])
        let completed = try #require(complete("put \(base)/M").first)
        #expect(REPLRunner.parseCommandLine(completed) == ["put", "\(base)/My \"new\" file"])
    }

    @Test("What stands before the word stays as it was typed")
    func earlierWords() {
        #expect(complete("mv \"My File\" Ot", remote: ["Other File"]) == ["mv \"My File\" \"Other File\""])
        #expect(complete("mv My\\ File Ot", remote: ["Other"]) == ["mv My\\ File Other"])
        #expect(complete("get ", remote: ["Read Me", "Notes"]) == ["get \"Read Me\"", "get Notes"])
        #expect(complete("sta") == ["stat"])
    }

    @Test("A name with control characters can't drive the terminal, and still names the file", arguments: [
        "\u{1B}[2Jgone", "Icon\r", "a\u{9B}31m \"b\" \\u{d}", "\u{202E}txt.exe",
    ])
    func controlCharacters(name: String) throws {
        let completed = try #require(complete("get ", remote: [name]).first)
        #expect(completed.sanitizedForDisplay() == completed)
        #expect(REPLRunner.parseCommandLine(completed) == ["get", name])
        #expect(REPLRunner.splitLastArgument(completed).word == name)
    }

    @Test("A name that only looks like an escape stays as it is")
    func incompleteEscapes() {
        #expect(REPLRunner.parseCommandLine("get \\u{zz} \\u{d '\\u{d}'") == ["get", "u{zz}", "u{d", "\\u{d}"])
    }

    @Test("The word at the cursor is found with its quotes and escapes", arguments: [
        ("get", "", "get"), ("get ", "get ", ""), ("get \"My F", "get ", "My F"), ("get 'a b' c", "get 'a b' ", "c"),
        ("get My\\ F", "get ", "My F"), ("get \"a\\\" b", "get ", "a\" b"),
    ])
    func lastWord(line: String, prefix: String, word: String) {
        let split = REPLRunner.splitLastArgument(line)
        #expect(split.prefix == prefix)
        #expect(split.word == word)
    }
}

@Suite("aft: files with names and forks that could get mixed up", .timeLimit(.minutes(3)))
struct MixedUpFileTests {
    let computer: AftComputer
    let share: URL
    let port: Int

    init() throws {
        computer = try AftComputer("mixed-up")
        share = try computer.folder("Shared")
        port = Int(try unusedPort())
    }

    private func whileSharing(_ body: () async throws -> Void) async throws {
        let port = port
        try await computer.whileRunning(
            [
                "afp", "serve", "--tcp-only", "--tcp-host", "127.0.0.1", "--tcp-port", "\(port)",
                "--no-bonjour", "--no-slp", "--guest-write", "--volume", "\(share.path):Projects",
            ],
            isReady: { await accepts(port: UInt16(port)) },
            body: body
        )
    }

    private func run(_ command: String) async throws -> CommandResult {
        try await computer.aft([
            "afp", "connect", "--host", "127.0.0.1", "--port", "\(port)", "--guest", "--volume", "Projects",
            "--command", command,
        ])
    }

    @Test("Names from the server are shown without control characters, and `--help` is not an error")
    func prompt() async throws {
        defer { computer.remove() }
        try FileManager.default.createDirectory(at: share.appendingPathComponent("Red\u{1B}[31m"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: share.appendingPathComponent("Note\u{1B}[2J"))
        try Data("home".utf8).write(to: computer.home.appendingPathComponent("letter.txt"))
        try await whileSharing {
            for command in ["size \"Note\\u{1b}[2J\"", "size \"Red\\u{1b}[31m\"", "stat \"Note\\u{1b}[2J\""] {
                let result = try await run(command)
                #expect(result.exitCode == 0, "\(result)")
                #expect(!result.output.contains("\u{1B}"), "\(result)")
                #expect(!result.output.contains("Backup:"), "\(result)")
            }
            let help = try await run("get --help")
            #expect(help.exitCode == 0, "\(help)")
            #expect(help.output.contains("USAGE"), "\(help)")
            #expect(try await run("get --no-such-option").exitCode != 0)
            let upload = try await run("put ~/letter.txt")
            #expect(upload.exitCode == 0, "\(upload)")
            #expect(try String(contentsOf: share.appendingPathComponent("letter.txt"), encoding: .utf8) == "home")
        }
    }

    @Test("Setting a local file's type keeps its label and flags")
    func localType() async throws {
        defer { computer.remove() }
        let file = computer.home.appendingPathComponent("doc.txt")
        try Data("%PDF-1.2\n".utf8).write(to: file)
        var info = FinderInfo()
        info.finderFlags = [.isInvisible]
        info.finderFlags.setLabelColor(3)
        #expect(MetadataPreserver.setFinderInfo(info, at: file.path))
        try await whileSharing {
            let result = try await run("ldetecttype -a ~/doc.txt")
            #expect(result.exitCode == 0, "\(result)")
        }
        let updated = try #require(MetadataPreserver.getFinderInfo(at: file.path))
        #expect(updated.fileType == FourCharCode("PDF "))
        #expect(updated.finderFlags == info.finderFlags)
    }

    @Test("Names that are the same after 31 characters stay separate files and folders")
    func longNames() async throws {
        defer { computer.remove() }
        func entry(_ path: [String], _ text: String) -> MacZipEntry {
            MacZipEntry(pathComponents: path, file: ClassicMacFile(
                filename: path[path.count - 1], fileType: FourCharCode("TEXT"), creator: FourCharCode("ttxt"),
                dataFork: Data(text.utf8), resourceFork: Data()
            ))
        }
        try MacZipArchive.encode([
            entry(["Quarterly Report for the Year 2025.txt"], "one"),
            entry(["Quarterly Report for the Year 2026.txt"], "two"),
            entry(["Pictures of the Summer Holiday 2025", "Beach"], "three"),
            entry(["Pictures of the Summer Holiday 2026", "Beach"], "four"),
            entry(["last"], "five"),
        ]).write(to: computer.home.appendingPathComponent("long.zip"))

        try await whileSharing {
            let result = try await run("put --unzip long.zip")
            #expect(result.exitCode == 0, "\(result)")
            var contents: [String] = []
            let files = try #require(FileManager.default.enumerator(at: share, includingPropertiesForKeys: [.isRegularFileKey]))
            for case let file as URL in files.allObjects where !file.lastPathComponent.hasPrefix(".") {
                if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                    contents.append(try String(contentsOf: file, encoding: .utf8))
                }
            }
            #expect(contents.sorted() == ["five", "four", "one", "three", "two"])
        }
    }

    @Test("A folder whose cut name is taken gets a number, also beside a folder whose name differs in case")
    func longNamesAndCase() async throws {
        defer { computer.remove() }
        for name in ["Quarterly Project Documentation", "quarterly project documentation"] {
            try FileManager.default.createDirectory(
                at: share.appendingPathComponent(name), withIntermediateDirectories: true
            )
        }
        try MacZipArchive.encode(["2025", "2026"].map { year in
            MacZipEntry(pathComponents: ["Quarterly Project Documentation - \(year)", year], file: ClassicMacFile(
                filename: year, fileType: FourCharCode("TEXT"), creator: FourCharCode("ttxt"),
                dataFork: Data(year.utf8), resourceFork: Data()
            ))
        }).write(to: computer.home.appendingPathComponent("reports.zip"))

        try await whileSharing {
            let result = try await run("put --unzip reports.zip .")
            #expect(result.exitCode == 0, "\(result)")
            let files = FileManager.default
            #expect(files.fileExists(atPath: share.appendingPathComponent("Quarterly Project Documentation/2025").path))
            #expect(files.fileExists(atPath: share.appendingPathComponent("Quarterly Project Documentati 2/2026").path))
        }
    }

    @Test("The export of a whole volume can be put back into a volume with that name")
    func wholeVolume() async throws {
        defer { computer.remove() }
        let folder = share.appendingPathComponent("Folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("one".utf8).write(to: folder.appendingPathComponent("Letter"))
        try await whileSharing {
            let export = try await run("get / --zip all.zip")
            #expect(export.exitCode == 0, "\(export)")
            let result = try await run("put --unzip all.zip")
            #expect(result.exitCode == 0, "\(result)")
            let copy = share.appendingPathComponent("Projects/Folder/Letter")
            #expect(try String(contentsOf: copy, encoding: .utf8) == "one")
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") } == ["Letter"])
        }
    }

    @Test("Ctrl-C during an upload leaves no half file on the server")
    func interruptedUpload() async throws {
        defer { computer.remove() }
        // Takes many seconds to send. The file needs no space on the disk here.
        let big = computer.home.appendingPathComponent("big.bin")
        try Data().write(to: big)
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: 1 << 31 - 1)
        try handle.close()
        let uploaded = share.appendingPathComponent("big.bin").path
        try await whileSharing {
            let upload = try computer.start([
                "afp", "connect", "--host", "127.0.0.1", "--port", "\(port)", "--guest", "--volume", "Projects",
                "--command", "put big.bin",
            ])
            let deadline = ContinuousClock.now + .seconds(30)
            while (try? FileManager.default.attributesOfItem(atPath: uploaded)[.size] as? Int) ?? 0 == 0 {
                try #require(!upload.hasExited && ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(10))
            }
            upload.interrupt()
            let result = try await upload.result(timeout: .seconds(60))
            #expect(result.exitCode == 130, "\(result)")
            #expect(!FileManager.default.fileExists(atPath: uploaded))
        }
    }

    @Test("`help` at the prompt explains one command, and says when there is none of that name")
    func helpForCommand() async throws {
        defer { computer.remove() }
        try await whileSharing {
            let help = try await run("help get")
            #expect(help.exitCode == 0 && help.output.contains("USAGE") && help.output.contains("--zip"), "\(help)")
            let unknown = try await run("help gte")
            #expect(unknown.exitCode != 0 && unknown.output.contains("gte"), "\(unknown)")
        }
    }

    @Test("A file downloaded over another one does not keep the other's resource fork")
    func replacedDownload() async throws {
        defer { computer.remove() }
        let app = share.appendingPathComponent("Application"), plain = share.appendingPathComponent("Plain")
        try Data("app".utf8).write(to: app)
        try MetadataWriter.writeResourceFork(Data(repeating: 7, count: 400), to: app)
        try Data("plain".utf8).write(to: plain)
        try await whileSharing {
            let local = computer.home.appendingPathComponent("copy")
            let first = try await run("get Application copy")
            #expect(MetadataPreserver.readResourceFork(at: local.path)?.count == 400, "\(first)")
            let second = try await run("get Plain copy")
            #expect(try Data(contentsOf: local) == Data("plain".utf8), "\(second)")
            #expect(MetadataPreserver.readResourceFork(at: local.path) == nil)
        }
    }

    @Test("The prompt notices that the server is gone")
    func lostServer() async throws {
        defer { computer.remove() }
        let state = CLIState(transport: DSISession(host: "127.0.0.1", port: UInt16(port)))
        try await whileSharing {
            try await state.connect()
            try await state.loginGuest()
            try await state.openVolume("Projects")
            await #expect(throws: REPLCommandError.self) {
                try await REPLRunner.executeCommand("get Missing", state: state)
            }
            let refused = REPLCommandError(message: "", cause: AFPError.notConnected)
            #expect(await !state.hasLostConnection(after: refused), "The server still answers.")
        }
        do {
            _ = try await REPLRunner.executeCommand("ls", state: state)
            Issue.record("There is no server to list files from.")
        } catch {
            #expect(await state.hasLostConnection(after: error))
        }
        await state.disconnect()
    }
}

@Suite("aft: options that must be right", .timeLimit(.minutes(2)))
struct OptionTests {
    @Test("A misspelt modifier key is refused")
    func modifiers() async throws {
        let computer = try AftComputer("modifiers")
        defer { computer.remove() }
        let result = try await computer.aft([
            "timbuktu", "input", "192.0.2.1", "--transport", "tcp", "--key", "q", "--modifiers", "comand",
        ])
        #expect(result.exitCode == 64, "\(result)")
        #expect(result.errorOutput.contains("comand"), "\(result)")
    }
}
#endif
