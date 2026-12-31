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
import Utilities
@testable import AfterTalkCLI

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
