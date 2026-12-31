// MacZipWriterTests.swift
// ClassicMacArchivesTests

import Foundation
import Testing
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

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("maczip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("Streamed archive decodes to the same files as the in-memory encoder")
    func matchesEncoder() throws {
        let entries = sampleEntries()
        let dir = try temporaryDirectory()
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

    @Test("An abandoned export keeps the file that was already there and leaves nothing behind")
    func abandonedExport() throws {
        let dir = try temporaryDirectory()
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
