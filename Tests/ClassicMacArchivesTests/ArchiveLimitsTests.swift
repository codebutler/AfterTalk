import Foundation
import TestSupport
import Testing
import ClassicMacFormats
@testable import ClassicMacArchives

private func bigEndian(_ value: Int, _ count: Int) -> [UInt8] {
    (0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
}

private func littleEndian(_ value: Int, _ count: Int) -> [UInt8] {
    (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
}

/// A ZIP file with one stored file.
private func storedZip(path: String, contents: Data = Data("hi".utf8)) -> Data { storedZip([(path, contents)]) }

private func storedZip(_ files: [(path: String, contents: Data)]) -> Data {
    var all = Data(), directory = Data()
    for file in files {
        let (local, central) = storedZipEntry(path: file.path, contents: file.contents, offset: all.count)
        all += local
        directory += central
    }
    return all + directory + Data(
        littleEndian(0x0605_4B50, 4) + littleEndian(0, 4) + littleEndian(files.count, 2) + littleEndian(files.count, 2)
            + littleEndian(directory.count, 4) + littleEndian(all.count, 4) + littleEndian(0, 2)
    )
}

private func storedZipEntry(path: String, contents: Data, offset: Int) -> (local: Data, central: Data) {
    let name = Array(path.utf8)
    let common = littleEndian(20, 2) + littleEndian(0x800, 2) + littleEndian(0, 2) + littleEndian(0, 4)
        + littleEndian(Int(ClassicMacCRC.crc32(contents)), 4) + littleEndian(contents.count, 4)
        + littleEndian(contents.count, 4) + littleEndian(name.count, 2) + littleEndian(0, 2)
    let local = Data(littleEndian(0x0403_4B50, 4) + common + name) + contents
    let central = Data(
        littleEndian(0x0201_4B50, 4) + littleEndian(20, 2) + common + [UInt8](repeating: 0, count: 10) + littleEndian(offset, 4) + name
    )
    return (local, central)
}

/// A StuffIt 5 archive with uncompressed files of 200 bytes.
private func stuffIt5(_ names: [String]) -> Data {
    var archive = Data("StuffIt (c)1997-2002 Aladdin Systems, Inc., http://www.aladdinsys.com/StuffIt/\r\n".utf8)
    archive.append(contentsOf: [0x1A, 0, 5, 0] + bigEndian(0, 4) + bigEndian(100, 4))
    archive.append(contentsOf: [0, UInt8(names.count)] + bigEndian(100, 4) + [0, 0])
    for (index, name) in names.enumerated() {
        let body = Data(repeating: 0x41, count: 200)
        let headerSize = 48 + name.utf8.count
        var header = Data(count: headerSize)
        header.replaceSubrange(0..<4, with: bigEndian(0xA5A5_A5A5, 4))
        header[4] = 1
        header[7] = UInt8(headerSize)
        if index + 1 < names.count {
            header.replaceSubrange(22..<26, with: bigEndian(archive.count + headerSize + 36 + 200, 4))
        }
        header[31] = UInt8(name.utf8.count)
        header.replaceSubrange(34..<42, with: bigEndian(200, 4) + bigEndian(200, 4))
        header.replaceSubrange(42..<44, with: bigEndian(Int(ClassicMacCRC.ibm(body)), 2))
        header.replaceSubrange(48..<headerSize, with: Array(name.utf8))
        header.replaceSubrange(32..<34, with: bigEndian(Int(ClassicMacCRC.ibm(header)), 2))
        archive.append(header + Data(count: 36) + body)
    }
    archive.replaceSubrange(84..<88, with: bigEndian(archive.count, 4))
    archive.replaceSubrange(98..<100, with: bigEndian(Int(ClassicMacCRC.ibm(archive.subdata(in: 0..<100))), 2))
    return archive
}

@Suite("Archives that are cut off, nested deeply or expand too far")
struct ArchiveLimitsTests {
    @Test("Archives inside a ZIP may fill the limit for the unpacked files exactly")
    func nestedZipsAtTheLimit() throws {
        let inner = try ["a", "b"].map { name in
            MacZipEntry(
                pathComponents: ["\(name).zip"], isDirectory: false,
                dataFork: try MacZipArchive.encode(
                    [MacZipEntry(pathComponents: [name], isDirectory: false, dataFork: Data(count: 50_000))], compress: false
                )
            )
        }
        let options = ClassicMacUnpackOptions(maxDepth: 4, maxTotalBytes: 100_000, maxSingleFileBytes: 100_000)
        let outer = try MacZipArchive.encode(inner, compress: false)
        let result = try ClassicMacUnpacker.unpack(dataFork: outer, filename: "outer.zip", options: options)
        #expect(result.totalBytes == 100_000, "\(result.warnings)")
    }

    private func unpackOnSmallStack(_ archive: Data) async -> Result<Int, any Error> {
        await onSmallStack {
            Result {
                let result = try ClassicMacUnpacker.unpack(dataFork: archive, filename: "x.zip")
                return result.directoryCount + result.flattenedEntries.count
            }
        }
    }

    @Test("A ZIP unpacks with the largest limits a caller can ask for")
    func zipWithLargestLimits() throws {
        let options = ClassicMacUnpackOptions(maxTotalBytes: Int64.max, maxFileCount: Int.max)
        let result = try ClassicMacUnpacker.unpack(dataFork: storedZip(path: "f"), filename: "x.zip", options: options)
        #expect(result.flattenedEntries.count == 1)
    }

    @Test("ZIP folders may be nested 64 deep")
    func zipFolderDepth() async throws {
        let allowed = await unpackOnSmallStack(storedZip(path: String(repeating: "a/", count: 60) + "f"))
        #expect(try allowed.get() > 60)
        for depth in [100, 4_000] {
            let refused = await unpackOnSmallStack(storedZip(path: String(repeating: "a/", count: depth) + "f"))
            #expect(throws: ClassicMacArchiveError.self) { try refused.get() }
        }
    }

    @Test("Archives inside archives, each with deep folders, fit on a small stack")
    func nestedFolderDepth() async throws {
        let folders = String(repeating: "a/", count: 63)
        var archive = storedZip(path: folders + "f")
        for _ in 0..<8 { archive = storedZip(path: folders + "inner.zip", contents: archive) }
        // The archive inside would double the depth, so it stays packed.
        #expect(try await unpackOnSmallStack(archive).get() < 2 * 64)

        // Within the limit, everything comes out.
        archive = storedZip(path: "a/a/f")
        for _ in 0..<3 { archive = storedZip(path: "a/a/inner.zip", contents: archive) }
        #expect(try await unpackOnSmallStack(archive).get() > 8)
    }

    @Test("A resource fork counts for every file that gets it")
    func sharedSidecar() throws {
        let sidecar = AppleDouble.build(finderInfo: Data(count: 32), resourceFork: Data(count: 100_000))
        let files = [("__MACOSX/._a", sidecar)] + (0..<5).map { _ in ("a", Data()) }
        #expect(try MacZipArchive.parse(storedZip(files), maxTotalBytes: 600_000).entries.count == 5)
        #expect(throws: ClassicMacArchiveError.self) { try MacZipArchive.parse(storedZip(files), maxTotalBytes: 400_000) }
    }

    @Test("No StuffIt 5 name is longer than 255 bytes")
    func stuffIt5NameLength() throws {
        var archive = stuffIt5(["name"])
        archive[100 + 30] = 1 // The high byte of the name's length
        #expect(throws: ClassicMacArchiveError.self) { try ClassicMacUnpacker.unpack(dataFork: archive, filename: "x.sit") }
    }

    @Test("A StuffIt 5 archive that was cut off is reported")
    func cutOffStuffIt5() throws {
        let whole = stuffIt5(["one", "two", "three"])
        let complete = try ClassicMacUnpacker.unpack(dataFork: whole, filename: "x.sit")
        #expect(complete.fileCount == 3)
        #expect(complete.warnings.isEmpty)

        // One entry is about 287 bytes: cut inside the third, inside the second's header, and exactly after the first.
        for length in [100 + 2 * 287 + 20, 100 + 287 + 30, 100 + 287] {
            let result = try ClassicMacUnpacker.unpack(dataFork: whole.prefix(length), filename: "x.sit")
            #expect(result.fileCount >= 1)
            #expect(!result.warnings.isEmpty, "\(length) of \(whole.count) bytes")
        }
    }

    @Test("Files that fail their checksum count towards the size limit")
    func failedFilesCount() throws {
        let zeros = Data(count: 1_000_000)
        var inner = Data()
        var writer = MacZipWriter(sink: { inner.append($0) })
        try writer.append(MacZipEntry(pathComponents: ["z"], isDirectory: false, dataFork: zeros))
        try writer.finish()
        let checksum = Data(littleEndian(Int(ClassicMacCRC.crc32(zeros)), 4))
        while let range = inner.range(of: checksum) { inner.replaceSubrange(range, with: [1, 2, 3, 4]) }

        var outer = Data()
        writer = MacZipWriter(sink: { outer.append($0) })
        for index in 0..<40 {
            try writer.append(MacZipEntry(pathComponents: ["b\(index).zip"], isDirectory: false, dataFork: inner))
        }
        try writer.finish()
        #expect(throws: ClassicMacArchiveError.self) {
            try ClassicMacUnpacker.unpack(
                dataFork: outer, filename: "o.zip",
                options: .init(maxTotalBytes: 1_100_000, maxSingleFileBytes: 1_000_000)
            )
        }
    }

    @Test("Run-length decoding stops at the length it is given")
    func runLengthStops() throws {
        // "A" and ten runs of 255 more, which is 2,541 bytes.
        let input = Data([0x41]) + Data((0..<10).flatMap { _ in [UInt8(0x90), 0xFF] })
        let decoded = try StuffItDecompressor.decompress(input, method: 1, uncompressedLength: 100)
        #expect(decoded == Data(repeating: 0x41, count: 100))
        #expect(throws: ClassicMacArchiveError.self) {
            try StuffItDecompressor.decompress(input, method: 1, uncompressedLength: 5_000)
        }
        #expect(try BinHex4.decodeRLE90(input, maxDecodedBytes: 0, stopsAtLimit: true).isEmpty)
    }

    @Test("StuffIt 5 files that share their data are refused")
    func sharedStuffItData() throws {
        let archive = stuffIt5(["one", "two"])
        #expect(try StuffItArchive.parse(archive).unpackedByteCount == 400)

        // Copies of the last entry's header, each of which uses the 200 bytes that follow the last copy.
        let entrySize = 48 + 3 + 36 + 200
        let start = archive.count - entrySize
        let header = archive[start..<(start + 51)]
        var crafted = archive.prefix(start)
        let copies = 20
        for index in 0..<copies {
            var copy = Data(header)
            let next = index + 1 < copies ? start + (index + 1) * 87 : 0
            copy.replaceSubrange(22..<26, with: bigEndian(next, 4))
            // The data is as long as all the headers after this one, and the real data.
            let length = (copies - 1 - index) * 87 + 200
            copy.replaceSubrange(34..<42, with: bigEndian(length, 4) + bigEndian(length, 4))
            copy.replaceSubrange(32..<34, with: [0, 0])
            copy.replaceSubrange(32..<34, with: bigEndian(Int(ClassicMacCRC.ibm(copy)), 2))
            crafted.append(copy + Data(count: 36))
        }
        crafted.append(Data(repeating: 0x41, count: 200))
        #expect(throws: ClassicMacArchiveError.self) { try StuffItArchive.parse(crafted) }
    }

    @Test("ZIP files that share their data are refused")
    func sharedZipData() throws {
        let contents = Data(repeating: 0x42, count: 1_000)
        let single = storedZip(path: "f", contents: contents)
        let directoryStart = 30 + 1 + contents.count
        let entry = single[directoryStart..<(directoryStart + 47)]
        func zip(entries: Int) -> Data {
            single.prefix(directoryStart) + Data((0..<entries).flatMap { _ in entry }) + Data(
                littleEndian(0x0605_4B50, 4) + littleEndian(0, 4) + littleEndian(entries, 2) + littleEndian(entries, 2)
                    + littleEndian(entries * 47, 4) + littleEndian(directoryStart, 4) + littleEndian(0, 2)
            )
        }
        #expect(try MacZipArchive.parse(zip(entries: 1)).entries.count == 1)
        #expect(throws: ClassicMacArchiveError.self) { try MacZipArchive.parse(zip(entries: 50)) }
    }

    @Test("Stored ZIP files count as work, also when the archive turns out damaged")
    func storedFilesCount() throws {
        var archive = storedZip(path: "f", contents: Data(repeating: 0x42, count: 1_000))
        archive[40] ^= 1 // The checksum no longer fits.
        var expanded = 0
        #expect(throws: ClassicMacArchiveError.self) {
            try MacZipArchive.parse(
                archive, maxEntryBytes: 10_000, maxTotalBytes: 10_000, maxEntries: 10, skippingUnsupported: false,
                expandedBytes: &expanded
            )
        }
        #expect(expanded == 1_000)
    }
}
