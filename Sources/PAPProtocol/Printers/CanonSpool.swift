// CanonSpool.swift
// PAPProtocol
//
// The print job that a Mac takes for a Canon printer it shares.
//
// Recorded between two Macs with Mac OS 8.1, `BJC-4550(Server)` 1.00B printing to `BJ Backgrounder`
// (`docs/reverse-engineering/05-printers.md` §4.6).

import Foundation

/// The two parts of a job for `BJ Backgrounder`: a data fork with the pages, and resources that describe them.
///
/// The Mac stores the data fork unchanged in its `Canon Spool Folder` and adds the resources one by one. Data fork,
/// big-endian:
/// ```
/// 0x000  512  zeros
/// 0x200  the pages: a version 2 picture, then 53,056 bytes about its ink
/// ```
struct CanonSpool: Equatable {
    /// A resource of the spool file.
    struct Resource: Equatable {
        var type: String
        var id: Int16
        var data: Data
    }

    /// The data fork.
    let data: Data
    /// The print record and the names of the document, its user and its program.
    let names: [Resource]
    /// The number of pages and where each picture starts and ends in ``data``.
    let pages: [Resource]
    /// What the Mac shows in its queue.
    let title: String, user: String

    /// Turns a job in AfterTalk's own form (``StyleWriterPrintFile/job(title:)``) into one for `BJ Backgrounder`.
    ///
    /// Throws if it isn't one, or has no pages or more than ``StyleWriterPrintFile/maxPages``.
    init(job: Data) throws {
        guard let file = StyleWriterPrintFile(dataFork: job), let forks = StyleWriterPrintFile.forks(of: job),
              (1...StyleWriterPrintFile.maxPages).contains(file.pages.count) else { throw CanonSharedPrinterDriver.Failure.invalidJob }
        let names = StyleWriterPrintFile.names(inResourceFork: forks.resources)
        title = names.title ?? "Untitled"
        user = names.user ?? "AfterTalk"

        var body = Data(count: 512)
        var index: [Resource] = []
        for (number, picture) in file.pages.enumerated() {
            let start = body.count
            body.append(picture)
            index.append(Resource(type: "Page", id: Int16(number + 1), data: Self.be32(start) + Self.be32(body.count)))
            body.append(Self.inkTable(isColor: picture.range(of: Self.directPixels) != nil))
        }
        data = body

        var record = Self.printRecord()
        record[Self.pageCountOffset] = UInt8(file.pages.count >> 8)
        record[Self.pageCountOffset + 1] = UInt8(file.pages.count & 0xFF)
        self.names = [
            Resource(type: "PREC", id: 1, data: record),
            Self.string(0, title), Self.string(1, user), Self.string(2, "AfterTalk"),
            Self.string(3, "BJC-4550"), Self.string(5, "Canon Back Grounder"),
        ]
        pages = [
            Resource(type: "Page", id: -8192, data: Self.be32(file.pages.map(\.count).max() ?? 0)),
            Resource(type: "Page", id: -7840, data: Self.be32(0)), // Always 0 in the recordings
            Resource(type: "Page", id: 0, data: Self.be32(file.pages.count)),
        ] + index
    }

    /// Resources as they go over the network: type, number, size and data of each.
    static func message(_ resources: [Resource]) -> Data {
        var out = Data()
        for resource in resources {
            out.append(contentsOf: resource.type.utf8)
            out.append(be16(Int(resource.id)))
            out.append(be16(resource.data.count))
            out.append(resource.data)
        }
        return out
    }

    /// The printable area of US Letter paper in the printer's dots, 360 per inch.
    static let dots = (width: 2960, height: 3815)

    /// `TPrint` for US Letter, upright, plain paper, normal quality, color cartridge, one copy.
    ///
    /// As recorded. The fields are those of Inside Macintosh: Imaging With QuickDraw, p. 9-47. `prXInfo` and `printX`
    /// are Canon's own.
    static func printRecord() -> Data {
        var record = Data()
        for word in [
            2, 0, 72, 72, 0, 0, 763, 592, // iPrVersion, prInfo with rPage
            -8, -9, 784, 603, // rPaper
            0xB302, 1320, 1020, 0, // prStl: wDev, page height and width in 1/120 inch
            0, 360, 360, 0, 0, 3815, 2960, // prInfoPT: the printable area in dots
            0x168, 0x50, 0xB40, 0, 0, 1, 0x0101, 0, // prXInfo
            1, 9999, 1, 0x0101, 0, 0, 0, 0, 0, 0, // prJob: first and last page, copies
            0x0106, 0x64, 0x0D, 0, 0x6A92, 0x0632, 1, 1, 9999, 0x0100, // printX, with the page count in its seventh word
            0xA200, 0x1220, 0, 0x0100, 0, 0, 0, 0, 0,
        ] as [Int] { record.append(be16(word)) }
        return record
    }

    /// Where Canon's driver notes in the print record how many pages the job has.
    private static let pageCountOffset = 94

    /// The start of a `DirectBitsRect` (0x009A), which holds a color image. Its first field is always 0x000000FF
    /// (Imaging With QuickDraw, p. A-18).
    private static let directPixels = Data([0x00, 0x9A, 0x00, 0x00, 0x00, 0xFF])

    /// What follows each picture. It tells the Mac where the ink is, so that it can skip blank paper.
    ///
    /// ```
    /// u16 first row with ink, u16 row after the last one
    /// per row: u16 255 for pixels in color or gray, 0 for black dots and text; u16 left; u16 right
    /// zeros up to byte 51,000: the table has room for larger paper
    /// u32 seed, u16 flags, u16 size, 256 entries of the page's color table
    /// ```
    /// This one says that the whole page has ink, which is always true enough.
    private static func inkTable(isColor: Bool) -> Data {
        var table = Data(capacity: inkTableSize)
        table.append(be16(0))
        table.append(be16(dots.height))
        let row = be16(isColor ? 255 : 0) + be16(0) + be16(dots.width)
        for _ in 0..<dots.height { table.append(row) }
        table.append(Data(count: inkTableSize - colorTableSize - table.count))
        // White and black, or nothing for an image that carries its own colors (size -1).
        table.append(be32(0x5BE) + be16(0) + be16(isColor ? -1 : 1))
        for entry in 0..<256 {
            table.append(be16(entry))
            table.append(Data(repeating: entry == 1 ? 0 : 0xFF, count: 6))
        }
        return table
    }

    private static let inkTableSize = 53_056
    private static let colorTableSize = 8 + 256 * 8

    private static func string(_ id: Int16, _ text: String) -> Resource {
        Resource(type: "STR ", id: id, data: text.pascalField(256).prefixOfPascalString)
    }

    private static func be16(_ value: Int) -> Data {
        Data([UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)])
    }

    private static func be32(_ value: Int) -> Data { be16(value >> 16) + be16(value) }
}

extension Data {
    /// A Pascal string without the unused rest of its field.
    fileprivate var prefixOfPascalString: Data { Data(prefix(Int(self[startIndex]) + 1)) }
}
