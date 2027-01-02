// MetadataWriterTests.swift
// AfterTalkClientTests
//
// Tests for local metadata preservation, covering the "metadata failure" and
// "malformed sidecar" scenarios from the verification matrix.

import Foundation
import Testing

@testable import AfterTalkClient
@testable import ClassicMacFormats

@Suite(.serialized) struct MetadataWriterTests {

    private func makeTempFile(contents: String = "hello") throws -> (url: URL, cleanup: () -> Void) {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("aftertalk-metadata-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("file.txt")
        try Data(contents.utf8).write(to: file)
        return (file, { try? FileManager.default.removeItem(at: dir) })
    }

    private var sampleFinderInfo: Data {
        var data = Data("TEXTttxt".utf8)
        data.append(Data(repeating: 0, count: 32 - data.count))
        return data
    }

    @Test("Finder info round-trips")
    func finderInfoRoundTrips() throws {
        let (file, cleanup) = try makeTempFile()
        defer { cleanup() }

        try MetadataWriter.writeFinderInfo(sampleFinderInfo, to: file)
        let read = MetadataWriter.readFinderInfo(at: file)
        #expect(read?.prefix(8) == Data("TEXTttxt".utf8))
    }

    @Test("A resource fork round-trips")
    func resourceForkRoundTrips() throws {
        let (file, cleanup) = try makeTempFile()
        defer { cleanup() }

        let fork = Data(repeating: 0xAB, count: 512)
        try MetadataWriter.writeResourceFork(fork, to: file)
        #expect(MetadataWriter.readResourceFork(at: file) == fork)
    }

    @Test("Finder info and a resource fork coexist")
    func bothCoexist() throws {
        let (file, cleanup) = try makeTempFile()
        defer { cleanup() }

        let fork = Data(repeating: 0xCD, count: 128)
        try MetadataWriter.writeResourceFork(fork, to: file)
        try MetadataWriter.writeFinderInfo(sampleFinderInfo, to: file)

        // Writing one must not destroy the other.
        #expect(MetadataWriter.readResourceFork(at: file) == fork)
        #expect(MetadataWriter.readFinderInfo(at: file)?.prefix(4) == Data("TEXT".utf8))
    }

    @Test("Finder info shorter than 32 bytes is rejected")
    func shortFinderInfoRejected() throws {
        let (file, cleanup) = try makeTempFile()
        defer { cleanup() }

        #expect(throws: TransferError.self) {
            try MetadataWriter.writeFinderInfo(Data([1, 2, 3]), to: file)
        }
    }

    @Test("An empty resource fork is a no-op, not an error")
    func emptyResourceForkIsNoOp() throws {
        let (file, cleanup) = try makeTempFile()
        defer { cleanup() }
        try MetadataWriter.writeResourceFork(Data(), to: file)
    }

    @Test("A file with no metadata reads as nil rather than failing")
    func missingMetadataReadsNil() throws {
        let (file, cleanup) = try makeTempFile()
        defer { cleanup() }

        #expect(MetadataWriter.readFinderInfo(at: file) == nil)
        #expect(MetadataWriter.readResourceFork(at: file) == nil)
    }

    @Test("The modification date can be set")
    func modificationDateIsSet() throws {
        let (file, cleanup) = try makeTempFile()
        defer { cleanup() }

        let target = Date(timeIntervalSince1970: 1_000_000_000)
        try MetadataWriter.writeModificationDate(target, to: file)

        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let stored = attributes[.modificationDate] as? Date
        #expect(stored?.timeIntervalSince1970 == target.timeIntervalSince1970)
    }

    @Test("Setting a date on a missing file reports an error")
    func dateOnMissingFileFails() {
        let missing = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("aftertalk-missing-\(UUID().uuidString)")
        #expect(throws: TransferError.self) {
            try MetadataWriter.writeModificationDate(Date(), to: missing)
        }
    }

    #if !canImport(Darwin)
    @Test("A malformed AppleDouble sidecar is an error, not something to clobber")
    func malformedSidecarIsRejected() throws {
        let (file, cleanup) = try makeTempFile()
        defer { cleanup() }

        // Something else's data sitting at the sidecar path. Overwriting it in
        // silence would destroy it.
        let sidecar = MetadataWriter.appleDoubleURL(for: file)
        try Data("not an AppleDouble file".utf8).write(to: sidecar)

        #expect(throws: TransferError.self) {
            try MetadataWriter.writeFinderInfo(self.sampleFinderInfo, to: file)
        }
    }
    #endif

    @Test("The sidecar path is the AppleDouble convention")
    func sidecarPathConvention() {
        let file = URL(fileURLWithPath: "/tmp/dir/Report.txt")
        #expect(MetadataWriter.appleDoubleURL(for: file).lastPathComponent == "._Report.txt")
    }

    @Test("Creation date round-trips alongside FinderInfo and ResourceFork")
    func creationDateRoundTrips() throws {
        let (file, cleanup) = try makeTempFile()
        defer { cleanup() }

        let created = Date(timeIntervalSince1970: 1_600_000_000)
        let fork = Data(repeating: 0xEF, count: 64)
        try MetadataWriter.writeResourceFork(fork, to: file)
        try MetadataWriter.writeFinderInfo(sampleFinderInfo, to: file)
        try MetadataWriter.writeCreationDate(created, to: file)

        #expect(MetadataWriter.readResourceFork(at: file) == fork)
        #expect(MetadataWriter.readFinderInfo(at: file)?.prefix(8) == Data("TEXTttxt".utf8))
        let stored = MetadataWriter.readCreationDate(at: file)
        #expect(Int64((stored?.timeIntervalSince1970 ?? 0).rounded()) == Int64(created.timeIntervalSince1970))
    }

    @Test("AppleDouble v2 Entry ID 8 dates coexist with FinderInfo and ResourceFork")
    func appleDoubleDatesCoexistWithFinderInfoAndResourceFork() throws {
        let created = Date(timeIntervalSince1970: 1_600_000_000)
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        let fork = Data(repeating: 0x42, count: 96)
        let built = AppleDouble.build(
            finderInfo: sampleFinderInfo,
            resourceFork: fork,
            dates: AppleDouble.FileDates(creationDate: created, modificationDate: modified)
        )
        let parsed = try #require(AppleDouble.parse(built))
        #expect(parsed.finderInfo?.prefix(8) == Data("TEXTttxt".utf8))
        #expect(parsed.resourceFork == fork)
        #expect(parsed.dates?.creationDate?.timeIntervalSince1970 == created.timeIntervalSince1970)
        #expect(parsed.dates?.modificationDate?.timeIntervalSince1970 == modified.timeIntervalSince1970)
    }
}
