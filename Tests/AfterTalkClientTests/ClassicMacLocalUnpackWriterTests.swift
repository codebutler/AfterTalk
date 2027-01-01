// ClassicMacLocalUnpackWriterTests.swift
// AfterTalkClientTests

#if !os(WASI)

import Foundation
import Testing
@testable import AfterTalkClient

@Suite("Classic Mac local unpack writer")
struct ClassicMacLocalUnpackWriterTests {
    @Test("Names that are already in the destination folder are not used again")
    func existingNamesAreKept() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-unpack-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("mine".utf8).write(to: dir.appendingPathComponent("Read Me"))
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Games"), withIntermediateDirectories: true)

        var used = try ClassicMacLocalUnpackWriter.lowercasedNames(in: dir)
        // Upper and lower case count as equal, as on a Mac volume.
        #expect(ClassicMacLocalUnpackWriter.uniqueLocalName(base: "READ ME", usedLowercased: &used) == "READ ME 2")
        #expect(ClassicMacLocalUnpackWriter.uniqueLocalName(base: "Games", usedLowercased: &used) == "Games 2")
        #expect(ClassicMacLocalUnpackWriter.uniqueLocalName(base: "New", usedLowercased: &used) == "New")
        #expect(throws: (any Error).self) {
            _ = try ClassicMacLocalUnpackWriter.lowercasedNames(in: dir.appendingPathComponent("missing"))
        }
    }

    #if !canImport(Darwin)
    @Test("A file avoids a name whose metadata file is already there")
    func metadataFilesAreKept() {
        var used: Set<String> = ["._read me"]
        #expect(ClassicMacLocalUnpackWriter.uniqueLocalName(base: "Read Me", usedLowercased: &used, isFile: true) == "Read Me 2")
        #expect(ClassicMacLocalUnpackWriter.uniqueLocalName(base: "Read Me", usedLowercased: &used) == "Read Me")

        // An item of the archive can't take the place of another item's metadata file either.
        used = []
        #expect(ClassicMacLocalUnpackWriter.uniqueLocalName(base: "foo", usedLowercased: &used, isFile: true) == "foo")
        #expect(ClassicMacLocalUnpackWriter.uniqueLocalName(base: "._FOO", usedLowercased: &used, isFile: true) == "._FOO 2")
    }
    #endif
}

#endif
