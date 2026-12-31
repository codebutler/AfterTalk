import Foundation
import Testing
@testable import ClassicMacArchives

private func bigEndian(_ value: Int, _ count: Int) -> [UInt8] {
    (0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
}

private func littleEndian(_ value: Int, _ count: Int) -> [UInt8] {
    (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
}

/// A ZIP file with one stored file.
private func storedZip(path: String, contents: Data = Data("hi".utf8)) -> Data {
    let name = Array(path.utf8)
    let common = littleEndian(20, 2) + littleEndian(0x800, 2) + littleEndian(0, 2) + littleEndian(0, 4)
        + littleEndian(Int(ClassicMacCRC.crc32(contents)), 4) + littleEndian(contents.count, 4)
        + littleEndian(contents.count, 4) + littleEndian(name.count, 2) + littleEndian(0, 2)
    let local = Data(littleEndian(0x0403_4B50, 4) + common + name) + contents
    let central = Data(
        littleEndian(0x0201_4B50, 4) + littleEndian(20, 2) + common + [UInt8](repeating: 0, count: 14) + name
    )
    return local + central + Data(
        littleEndian(0x0605_4B50, 4) + littleEndian(0, 4) + littleEndian(1, 2) + littleEndian(1, 2)
            + littleEndian(central.count, 4) + littleEndian(local.count, 4) + littleEndian(0, 2)
    )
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
    /// Unpacks on a thread with the stack that macOS gives to Swift's worker threads.
    private func unpackOnSmallStack(_ archive: Data) async -> Result<Int, any Error> {
        await withCheckedContinuation { continuation in
            let thread = Thread {
                continuation.resume(returning: Result {
                    let result = try ClassicMacUnpacker.unpack(dataFork: archive, filename: "x.zip")
                    return result.directoryCount + result.flattenedEntries.count
                })
            }
            thread.stackSize = 512 * 1024
            thread.start()
        }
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
}
