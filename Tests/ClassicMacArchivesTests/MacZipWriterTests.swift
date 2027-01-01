// MacZipWriterTests.swift
// ClassicMacArchivesTests

import Foundation
import Testing
import TestSupport
@testable import ClassicMacArchives

@Suite("MacZipWriter (streaming .zip export)")
struct MacZipWriterTests {
    private func sampleEntries() -> [MacZipEntry] {
        let date = Date(timeIntervalSince1970: 800_000_000)
        return [
            MacZipEntry(pathComponents: ["Folder"], isDirectory: true, creationDate: date, modificationDate: date),
            MacZipEntry(
                pathComponents: ["Folder", "App"], isDirectory: false,
                dataFork: Data(repeating: 0x41, count: 20_000),
                resourceFork: Data((0..<3_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }),
                creationDate: date, modificationDate: date
            ),
            MacZipEntry(
                pathComponents: ["Folder", "Note"], isDirectory: false,
                dataFork: Data("hello".utf8), creationDate: date, modificationDate: date
            ),
        ]
    }

    @Test("Streamed archive decodes to the same files as the in-memory encoder")
    func matchesEncoder() throws {
        let entries = sampleEntries()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("out.zip")
        let writer = try MacZipFileWriter(destination: url)
        for entry in entries { try writer.append(entry) }
        try writer.finish()

        let streamed = try Data(contentsOf: url)
        #expect(Int64(streamed.count) == writer.bytesWritten)
        let a = try MacZipArchive.parse(streamed).entries.sorted { $0.pathComponents.joined() < $1.pathComponents.joined() }
        let b = try MacZipArchive.parse(MacZipArchive.encode(entries)).entries
            .sorted { $0.pathComponents.joined() < $1.pathComponents.joined() }
        #expect(a == b)
        #expect(a.count == 3)
        #expect(a.first { $0.pathComponents.last == "App" }?.resourceFork.count == 3_000)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["out.zip"])
    }

    @Test("A Mac name with a slash or backslash stays one file", arguments: [
        ("Report 9/1/99", "Report 9:1:99"), ("A\\B", "A-B"), ("/", ":"), ("..", "Untitled"), ("", "Untitled"),
    ])
    func macNames(name: String, stored: String) throws {
        let entry = MacZipEntry(file: ClassicMacFile(filename: name, dataFork: Data("x".utf8)))
        let parsed = try MacZipArchive.parse(MacZipArchive.encode([entry])).entries
        #expect(parsed.map(\.pathComponents) == [[stored]])
    }

    @Test("Two folders whose names become the same stay two folders")
    func folderNames() {
        var taken: Set<String> = []
        let names = ["A\\B", "A-B", "A-B 2", "C"].map { MacZipEntry.folderComponent(MacZipEntry.component(named: $0), taken: &taken) }
        #expect(names == ["A-B", "A-B 2", "A-B 2 2", "C"])
    }

    @Test("Each entry reaches the sink before the next one is read")
    func writesIncrementally() throws {
        var received = 0
        var writer = MacZipWriter { received += $0.count }
        var last = 0
        for entry in sampleEntries() {
            try writer.append(entry)
            #expect(received > last)
            #expect(Int64(received) == writer.bytesWritten)
            last = received
        }
    }

    @Test("Files that end up with the same name are all kept")
    func duplicateNames() throws {
        let entries = ["1", "2", "3"].map { MacZipEntry(pathComponents: ["Folder", "Note.txt"], dataFork: Data($0.utf8)) }
            + [MacZipEntry(pathComponents: ["Folder", "Note 2.txt"], dataFork: Data("4".utf8))]
        let files = try MacZipArchive.parse(MacZipArchive.encode(entries)).entries.filter { !$0.isDirectory }
        #expect(files.map { $0.pathComponents.last } == ["Note.txt", "Note 2.txt", "Note 3.txt", "Note 2 2.txt"])
        #expect(files.map(\.dataFork) == ["1", "2", "3", "4"].map { Data($0.utf8) })
    }

    @Test("A file and a folder never get the same path, whichever comes first", arguments: [false, true])
    func fileAndFolderNames(folderFirst: Bool) throws {
        let files = ["1", "2"].map { MacZipEntry(pathComponents: ["Note"], dataFork: Data($0.utf8)) }
        let folder = [
            MacZipEntry(pathComponents: ["Note 2"], isDirectory: true),
            MacZipEntry(pathComponents: ["Note 2", "Inside"], dataFork: Data("3".utf8), resourceFork: Data([1])),
        ]
        let entries = try MacZipArchive.parse(MacZipArchive.encode(folderFirst ? folder + files : files + folder)).entries
        let paths = entries.map { $0.pathComponents.joined(separator: "/") }
        #expect(Set(paths).count == 4)
        let folderName = folderFirst ? "Note 2" : "Note 2 2"
        #expect(entries.filter(\.isDirectory).map { $0.pathComponents } == [[folderName]])
        let inside = entries.first { $0.pathComponents == [folderName, "Inside"] }
        #expect(inside?.resourceFork == Data([1]))
        #expect(Set(entries.filter { !$0.isDirectory }.map(\.dataFork)) == Set(["1", "2", "3"].map { Data($0.utf8) }))
    }

    @Test("An abandoned export keeps the file that was already there and leaves nothing behind")
    func abandonedExport() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("out.zip")
        try Data("original".utf8).write(to: url)
        do {
            let writer = try MacZipFileWriter(destination: url)
            try writer.append(sampleEntries()[1])
            #expect(throws: (any Error).self) {
                try writer.append(MacZipEntry(pathComponents: ["..", "evil"], isDirectory: false))
            }
        }
        #expect(try Data(contentsOf: url) == Data("original".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["out.zip"])
    }
}
