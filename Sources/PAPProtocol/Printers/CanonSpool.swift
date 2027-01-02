// CanonSpool.swift
// PAPProtocol
//
// The print job that a Mac takes for a Canon printer it shares.
//
// Recorded on Mac OS 8.1: `BJC-4550(Server)` 1.00B printing to another Mac's `BJ Backgrounder`, and `BJC-2100(Server)`
// 3.42 printing to a pretend one (`docs/reverse-engineering/05-printers.md` §4.6).

import Foundation

/// The two parts of a job for `BJ Backgrounder`: a data fork with the pages, and resources that describe them.
///
/// The Mac stores the data fork unchanged in its `Canon Spool Folder` and adds the resources one by one. The pages in
/// the data fork are version 2 pictures. What else says something about them depends on the driver, see ``Format``.
struct CanonSpool: Equatable {
    /// A resource of the spool file.
    struct Resource: Equatable {
        var type: String
        var id: Int16
        var data: Data
    }

    /// What the jobs of one of Canon's drivers look like.
    struct Format: Sendable {
        /// As the driver calls itself in the job.
        let driverName: String
        /// The printable area of US Letter paper in the printer's dots, 360 per inch.
        let dots: (width: Int, height: Int)
        /// `TPrint` for US Letter, upright, plain paper, normal quality, color cartridge, one copy.
        ///
        /// As recorded. The fields are those of Inside Macintosh: Imaging With QuickDraw, p. 9-47. `prXInfo` and `printX`
        /// are Canon's own.
        let printRecord: Data
        /// Where the driver notes in the print record how many pages the job has, 2 bytes.
        let pageCountOffset: Int
        /// Resources with settings of the driver, which don't depend on the job.
        let settings: [Resource]
        /// The data fork and the resources that describe its pages, in the messages they are sent in.
        let layOut: @Sendable (_ pictures: [Data]) -> (data: Data, resources: [[Resource]])
    }

    /// The data fork.
    let data: Data
    /// The resources of each message: first the print record and the names of the document, its user and its program,
    /// then the number of pages and where each picture starts and ends in ``data``.
    let resources: [[Resource]]
    /// What the Mac shows in its queue.
    let title: String, user: String

    /// Turns a job in AfterTalk's own form (``StyleWriterPrintFile/job(title:)``) into one for `BJ Backgrounder`.
    ///
    /// The job may have been made for another printer: only its pages and names are used.
    ///
    /// Throws if it isn't one, or has no pages or more than ``StyleWriterPrintFile/maxPages``.
    init(job: Data, format: Format) throws {
        guard let file = StyleWriterPrintFile(dataFork: job), let forks = StyleWriterPrintFile.forks(of: job),
              (1...StyleWriterPrintFile.maxPages).contains(file.pages.count)
        else { throw CanonSharedPrinterDriver.Failure.invalidJob }
        let names = StyleWriterPrintFile.names(inResourceFork: forks.resources)
        title = names.title ?? "Untitled"
        user = names.user ?? "AfterTalk"

        var record = format.printRecord
        record[format.pageCountOffset] = UInt8(file.pages.count >> 8)
        record[format.pageCountOffset + 1] = UInt8(file.pages.count & 0xFF)
        let description = [
            Resource(type: "PREC", id: 1, data: record),
            Self.string(0, title), Self.string(1, user), Self.string(2, "AfterTalk"),
            Self.string(3, format.driverName), Self.string(5, "Canon Back Grounder"),
        ]
        let (data, pages) = format.layOut(file.pages)
        self.data = data
        resources = [description + format.settings] + pages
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

    /// The start of a `DirectBitsRect` (0x009A), which holds a color image. Its first field is always 0x000000FF
    /// (Imaging With QuickDraw, p. A-18).
    fileprivate static let directPixels = Data([0x00, 0x9A, 0x00, 0x00, 0x00, 0xFF])

    fileprivate static func hasColorImage(_ picture: Data) -> Bool { picture.range(of: directPixels) != nil }

    /// The size of the largest picture, a resource that is always 0, and the number of pages.
    fileprivate static func counts(of pictures: [Data], unusedSize: Int) -> [Resource] {
        [
            Resource(type: "Page", id: -8192, data: be32(pictures.map(\.count).max() ?? 0)),
            Resource(type: "Page", id: -7840, data: Data(count: unusedSize)),
            Resource(type: "Page", id: 0, data: be32(pictures.count)),
        ]
    }

    /// What follows each picture of a BJC-4550. It tells the Mac where the ink is, so that it can skip blank paper.
    ///
    /// ```
    /// u16 first row with ink, u16 row after the last one
    /// per row: u16 255 for pixels in color or gray, 0 for black dots and text; u16 left; u16 right
    /// zeros up to byte 51,000: the table has room for larger paper
    /// u32 seed, u16 flags, u16 size, 256 entries of the page's color table
    /// ```
    /// This one says that the whole page has ink, which is always true enough.
    fileprivate static func inkTable(isColor: Bool, dots: (width: Int, height: Int)) -> Data {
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

    fileprivate static func string(_ id: Int16, _ text: String) -> Resource {
        Resource(type: "STR ", id: id, data: text.pascalField(256).prefixOfPascalString)
    }

    fileprivate static func words(_ words: [Int]) -> Data { Data(words.flatMap(be16)) }

    fileprivate static func be16(_ value: Int) -> Data {
        Data([UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)])
    }

    fileprivate static func be32(_ value: Int) -> Data { be16(value >> 16) + be16(value) }
}

extension CanonSpool.Format {
    /// `BJC-4550(Server)` 1.00B. 512 zeros come first, and after each picture 53,056 bytes about its ink.
    static let bjc4550: Self = {
        let dots = (width: 2960, height: 3815)
        return Self(
            driverName: "BJC-4550", dots: dots,
            printRecord: CanonSpool.words([
                2, 0, 72, 72, 0, 0, 763, 592, // iPrVersion, prInfo with rPage
                -8, -9, 784, 603, // rPaper
                0xB302, 1320, 1020, 0, // prStl: wDev, page height and width in 1/120 inch
                0, 360, 360, 0, 0, 3815, 2960, // prInfoPT: the printable area in dots
                0x168, 0x50, 0xB40, 0, 0, 1, 0x0101, 0, // prXInfo
                1, 9999, 1, 0x0101, 0, 0, 0, 0, 0, 0, // prJob: first and last page, copies
                0x0106, 0x64, 0x0D, 0, 0x6A92, 0x0632, 1, 1, 9999, 0x0100, // printX, with the page count in its seventh word
                0xA200, 0x1220, 0, 0x0100, 0, 0, 0, 0, 0,
            ]),
            pageCountOffset: 94, settings: [],
            layOut: { pictures in
                var data = Data(count: 512)
                var index: [CanonSpool.Resource] = []
                for (number, picture) in pictures.enumerated() {
                    let start = data.count
                    data.append(picture)
                    let range = CanonSpool.be32(start) + CanonSpool.be32(data.count)
                    index.append(CanonSpool.Resource(type: "Page", id: Int16(number + 1), data: range))
                    data.append(CanonSpool.inkTable(isColor: CanonSpool.hasColorImage(picture), dots: dots))
                }
                return (data, [CanonSpool.counts(of: pictures, unusedSize: 4) + index])
            }
        )
    }()

    /// `BJC-2100(Server)` 3.42. The data fork is nothing but the pictures, and one resource of a fixed size has 24 bytes
    /// about each of them:
    /// ```
    /// 0   6  zeros
    /// 6   2  -1 for a page with a color image, else 0
    /// 8   4  start of the picture in the data fork
    /// 12  4  end of it
    /// 16  4  height of the page in dots
    /// 20  4  zeros
    /// ```
    static let bjc2100: Self = {
        let dots = (width: 2880, height: 3820)
        return Self(
            driverName: "BJC-2100", dots: dots,
            printRecord: CanonSpool.words([
                0x0102, 0, 72, 72, 0, 0, 764, 576, // iPrVersion, prInfo with rPage
                -8, -17, 784, 595, // rPaper
                0xB402, 1320, 1020, 0, // prStl: wDev, page height and width in 1/120 inch
                0, 360, 360, 0, 0, 3820, 2880, // prInfoPT: the printable area in dots
                0, 0, 0, 0, 0, 1, 0x0101, 0, // prXInfo
                1, 9999, 1, 1, 0, 0, 0, 0, 0, 0, // prJob: first and last page, copies
                16, 0x406A, 0x64, 0x2108, 0x4700, 1, 0x0100, 0x4528, 0x2101, 0x8CFA, // printX, with the page count in its sixth word
                0x233A, 0x3458, 0x8B20, 0xA524, 0x0100, 0, 0, 0x57, 1,
            ]),
            pageCountOffset: 92,
            settings: [
                CanonSpool.Resource(type: "cPin", id: -8192, data: Data([0x88, 0x01])),
                CanonSpool.Resource(type: "Rdrt", id: -8193, data: CanonSpool.words([360, 360])), // Dots per inch
                // Words of the driver's dialog, from a string list: their count, then a Pascal string for each.
                CanonSpool.Resource(type: "sTan", id: -8140, data: CanonSpool.words([6])
                    + ["Width : ", "Height : ", "pica", "mm", "inch", "."].reduce(Data()) { $0 + $1.pascalField(256).prefixOfPascalString }),
            ],
            layOut: { pictures in
                var data = Data()
                var index = CanonSpool.words([0x8002]) + Data(count: 18)
                for picture in pictures {
                    let range = CanonSpool.be32(data.count) + CanonSpool.be32(data.count + picture.count)
                    index.append(CanonSpool.words([0, 0, 0, CanonSpool.hasColorImage(picture) ? -1 : 0]) + range)
                    index.append(CanonSpool.be32(dots.height) + CanonSpool.be32(0))
                    data.append(picture)
                }
                index.append(Data(count: 12_800 - index.count)) // Room for 532 pages
                return (data, [
                    CanonSpool.counts(of: pictures, unusedSize: 6), [CanonSpool.Resource(type: "Page", id: 1, data: index)],
                ])
            }
        )
    }()
}

extension Data {
    /// A Pascal string without the unused rest of its field.
    fileprivate var prefixOfPascalString: Data { Data(prefix(Int(self[startIndex]) + 1)) }
}
