// ArchiveTests.swift
// AfterTalkCLITests
//
// `aft mac`: classic Mac files, archives, and disk images on a modern computer.

#if !os(WASI)

import ClassicMacArchives
import Foundation
import TestSupport
import Testing
import ClassicMacFormats

@Suite("aft: classic Mac archives", .timeLimit(.minutes(2)))
struct ArchiveTests {
    let computer: AftComputer

    init() throws {
        computer = try AftComputer("archives")
    }

    @Test("Each archive format keeps both forks, the type, and the creator", arguments: ["macbinary", "binhex", "maczip"])
    func roundTrip(format: String) async throws {
        defer { computer.remove() }
        try BinHex4.encode(game).write(to: computer.home.appendingPathComponent("game.hqx"))
        for step in [
            ["mac", "decode", "game.hqx", "--output-dir", "One"],
            ["mac", "encode", "One/Maze Game", "--format", format, "--output", "archive"],
            ["mac", "decode", "archive", "--output-dir", "Two"],
            ["mac", "encode", "Two/Maze Game", "--format", "binhex", "--output", "result.hqx"],
        ] {
            let result = try await computer.aft(step)
            #expect(result.exitCode == 0, "\(result)")
        }
        let result = try BinHex4.decode(Data(contentsOf: computer.home.appendingPathComponent("result.hqx")))
        #expect(result.fileType == game.fileType)
        #expect(result.creator == game.creator)
        #expect(result.dataFork == game.dataFork)
        #expect(result.resourceFork == game.resourceFork)
    }

    @Test("A disk image inside an archive can be listed, and its files taken out")
    func diskImage() async throws {
        defer { computer.remove() }
        var image = HFSImageBuilder(volumeName: "Game Disk")
        let folder = image.addFolder("Games")
        image.addFile(
            "Maze Game", in: folder, type: "APPL", creator: "MAZE",
            dataFork: game.dataFork, resourceFork: game.resourceFork
        )
        let floppy = ClassicMacFile(
            filename: "game.img",
            fileType: FourCharCode("dImg"),
            creator: FourCharCode("dCpy"),
            dataFork: wrapInDiskCopy42(image.build(), name: "Game Disk")
        )
        try MacBinary.encode(floppy).write(to: computer.home.appendingPathComponent("game.img.bin"))

        let list = try await computer.aft(["mac", "diskimage", "list", "game.img.bin", "--path", "Games"])
        #expect(list.exitCode == 0, "\(list)")
        #expect(list.output.contains("Game Disk"))
        #expect(list.output.contains("Maze Game"))

        for step in [
            ["mac", "diskimage", "extract", "game.img.bin", "Games/Maze Game", "--output", "Maze Game"],
            ["mac", "encode", "Maze Game", "--format", "binhex", "--output", "result.hqx"],
        ] {
            let result = try await computer.aft(step)
            #expect(result.exitCode == 0, "\(result)")
        }
        let result = try BinHex4.decode(Data(contentsOf: computer.home.appendingPathComponent("result.hqx")))
        #expect(result.fileType == game.fileType)
        #expect(result.resourceFork == game.resourceFork)
    }

    @Test("A disk image path can name an item with \"/\" in its name", arguments: ["Games/Maze 1:2", "Game Disk:Games:Maze 1/2"])
    func diskImagePathWithSlash(path: String) async throws {
        defer { computer.remove() }
        var image = HFSImageBuilder(volumeName: "Game Disk")
        let folder = image.addFolder("Games")
        image.addFile(
            "Maze 1/2", in: folder, type: "APPL", creator: "MAZE",
            dataFork: game.dataFork, resourceFork: game.resourceFork
        )
        try image.build().write(to: computer.home.appendingPathComponent("game.img"))

        let result = try await computer.aft(["mac", "diskimage", "extract", "game.img", path, "--output", "Maze"])
        #expect(result.exitCode == 0, "\(result)")
        #expect(try Data(contentsOf: computer.home.appendingPathComponent("Maze")) == game.dataFork)

        // Without an output path the disk image chooses the name, which must not replace anything.
        let own = computer.home.appendingPathComponent("Maze 1-2")
        try Data("mine".utf8).write(to: own)
        let kept = try await computer.aft(["mac", "diskimage", "extract", "game.img", path])
        #expect(kept.exitCode == 0, "\(kept)")
        #expect(try Data(contentsOf: own) == Data("mine".utf8))
        let copies = try FileManager.default.contentsOfDirectory(atPath: computer.home.path)
            .filter { $0.hasPrefix("Maze 1-2") && !$0.hasPrefix("._") }
        #expect(copies.count == 2, "\(copies)")

        let missing = try await computer.aft(["mac", "diskimage", "extract", "game.img", "Games/Chess"])
        #expect(missing.exitCode != 0)
        #expect(missing.errorOutput.contains("'Chess' was not found"), "\(missing)")
    }

    @Test("A disk image path names exactly one item", arguments: [
        ("/Utilities/Read Me", "in folder"), ("Utilities:Read Me", "at root"), ("/Read Me", "at root"),
        ("/Read Me ", "with space"), ("Utilities:.", "dot"),
    ])
    func diskImageExactNames(path: String, expected: String) async throws {
        defer { computer.remove() }
        var image = HFSImageBuilder(volumeName: "Utilities")
        let root = HFSVolume.rootDirectoryID
        let folder = image.addFolder("Utilities")
        for (name, parent, text) in [
            ("Read Me", folder, "in folder"), ("Read Me", root, "at root"), ("Read Me ", root, "with space"), (".", root, "dot"),
        ] {
            image.addFile(name, in: parent, type: "TEXT", creator: "ttxt", dataFork: Data(text.utf8), resourceFork: Data())
        }
        try image.build().write(to: computer.home.appendingPathComponent("tools.img"))

        let result = try await computer.aft(["mac", "diskimage", "extract", "tools.img", path, "--output", "Out"])
        #expect(result.exitCode == 0, "\(result)")
        #expect(try String(contentsOf: computer.home.appendingPathComponent("Out"), encoding: .utf8) == expected)
    }

    @Test("Unpacking keeps what is already in the folder", arguments: ["binhex", "maczip"])
    func existingFilesAreKept(format: String) async throws {
        defer { computer.remove() }
        let home = computer.home
        try BinHex4.encode(game).write(to: home.appendingPathComponent("game.hqx"))
        for step in [
            ["mac", "decode", "game.hqx", "--output-dir", "One"],
            ["mac", "encode", "One/Maze Game", "--format", format, "--output", "archive"],
        ] {
            let result = try await computer.aft(step)
            #expect(result.exitCode == 0, "\(result)")
        }
        let existing = home.appendingPathComponent("Maze Game")
        try Data("mine".utf8).write(to: existing)
        for name in ["Maze Game 2", "Maze Game 3"] {
            let result = try await computer.aft(["mac", "decode", "archive"])
            #expect(result.exitCode == 0, "\(result)")
            #expect(result.output.contains(name), "\(result)")
            #expect(try Data(contentsOf: home.appendingPathComponent(name)) == game.dataFork)
        }
        #expect(try Data(contentsOf: existing) == Data("mine".utf8))
    }

    @Test("Folders of an archive whose names differ only in case stay apart")
    func foldersByCase() async throws {
        defer { computer.remove() }
        let home = computer.home
        var zip = Data()
        var writer = MacZipWriter(sink: { zip.append($0) })
        for (folder, name) in [("Docs", "Read Me"), ("docs", "Read Me"), ("Docs", "Manual")] {
            try writer.append(MacZipEntry(pathComponents: [folder, name], isDirectory: false, dataFork: Data(folder.utf8)))
        }
        try writer.finish()
        try zip.write(to: home.appendingPathComponent("a.zip"))
        let result = try await computer.aft(["mac", "decode", "a.zip", "-o", "Out"])
        #expect(result.exitCode == 0, "\(result)")
        for (path, text) in [("Docs/Read Me", "Docs"), ("Docs/Manual", "Docs"), ("docs 2/Read Me", "docs")] {
            #expect(try Data(contentsOf: home.appendingPathComponent("Out/" + path)) == Data(text.utf8), "\(path)")
        }
    }

    /// Only Linux writes a `._` file next to an unpacked file; macOS keeps the resource fork in the file itself.
    static let links: [(String, String)] = {
        #if canImport(Darwin)
        [("maczip", "Maze Game"), ("binhex", "Maze Game")]
        #else
        [("maczip", "Maze Game"), ("maczip", "._Maze Game"), ("binhex", "Maze Game"), ("binhex", "._Maze Game")]
        #endif
    }()

    @Test("Unpacking never writes through a link that is already in the output folder", arguments: links)
    func linkInOutputFolder(format: String, link: String) async throws {
        defer { computer.remove() }
        let home = computer.home
        try BinHex4.encode(game).write(to: home.appendingPathComponent("game.hqx"))
        for step in [
            ["mac", "decode", "game.hqx", "--output-dir", "One"],
            ["mac", "encode", "One/Maze Game", "--format", format, "--output", "archive"],
        ] {
            let result = try await computer.aft(step)
            #expect(result.exitCode == 0, "\(result)")
        }
        let precious = home.appendingPathComponent("precious.txt")
        try Data("keep me".utf8).write(to: precious)
        let output = home.appendingPathComponent("Two")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: output.appendingPathComponent(link), withDestinationURL: precious)

        let result = try await computer.aft(["mac", "decode", "archive", "--output-dir", "Two"])
        #expect(result.exitCode != 0, "\(result)")
        #expect(try Data(contentsOf: precious) == Data("keep me".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: output.path) == [link])
    }

    @Test("Unpacking never follows a linked folder out of the output folder")
    func linkedFolderInOutputFolder() async throws {
        defer { computer.remove() }
        let home = computer.home
        try MacZipArchive.encode([MacZipEntry(pathComponents: ["Games", "Maze Game"], file: game)])
            .write(to: home.appendingPathComponent("games.zip"))
        for folder in ["Elsewhere", "Out"] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try FileManager.default.createSymbolicLink(
            at: home.appendingPathComponent("Out/Games"), withDestinationURL: home.appendingPathComponent("Elsewhere")
        )
        let result = try await computer.aft(["mac", "decode", "games.zip", "--output-dir", "Out"])
        #expect(result.exitCode != 0, "\(result)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent("Elsewhere").path).isEmpty)

        // A link that unpacking never touches is no reason to refuse: folders have no `._` file.
        let normalFolder = home.appendingPathComponent("Normal")
        try FileManager.default.createDirectory(at: normalFolder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: normalFolder.appendingPathComponent("._Games"), withDestinationURL: home.appendingPathComponent("Elsewhere")
        )
        let normal = try await computer.aft(["mac", "decode", "games.zip", "--output-dir", "Normal"])
        #expect(normal.exitCode == 0, "\(normal)")
        #expect(try Data(contentsOf: home.appendingPathComponent("Normal/Games/Maze Game")) == game.dataFork)
    }

    @Test("Unpacking works when the output folder itself is a link")
    func outputFolderIsLink() async throws {
        defer { computer.remove() }
        let home = computer.home
        try BinHex4.encode(game).write(to: home.appendingPathComponent("game.hqx"))
        let real = home.appendingPathComponent("Real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("Out"), withDestinationURL: real)
        let result = try await computer.aft(["mac", "decode", "game.hqx", "--output-dir", "Out"])
        #expect(result.exitCode == 0, "\(result)")
        #expect(try Data(contentsOf: real.appendingPathComponent("Maze Game")) == game.dataFork)
    }

    @Test("A file that is not an archive is refused, and nothing is written")
    func notAnArchive() async throws {
        defer { computer.remove() }
        try Data("Just text".utf8).write(to: computer.home.appendingPathComponent("letter.txt"))
        let result = try await computer.aft(["mac", "decode", "letter.txt", "--output-dir", "Out"])
        #expect(result.exitCode != 0, "\(result)")
        let written = (try? FileManager.default.contentsOfDirectory(atPath: computer.home.appendingPathComponent("Out").path)) ?? []
        #expect(written.isEmpty)
    }
}

#endif
