// ArchiveTests.swift
// AfterTalkCLITests
//
// `aft mac`: classic Mac files, archives, and disk images on a modern computer.

#if !os(WASI)

import ClassicMacArchives
import Foundation
import TestSupport
import Testing
import Utilities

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
