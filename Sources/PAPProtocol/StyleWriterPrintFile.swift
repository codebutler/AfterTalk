// StyleWriterPrintFile.swift
// PAPProtocol
//
// The print file that a Mac takes for a StyleWriter or LaserWriter 300 it shares.
//
// References:
// - Recorded between two System 7.5.5 Macs, `StyleWriter II` 1.2 printing to `Printer Share` 1.1.1
//   (`docs/reverse-engineering/05-printers.md` §4.4). Offsets below are from those files.
// - Recorded the same way from `LaserWriter 300` 1.2, which makes the same kind of file (§4.5).
// - Inside Macintosh: Imaging With QuickDraw (1994), Chapter 9: the `TPrint` record (p. 9-47).
// - Inside Macintosh: Imaging With QuickDraw (1994), Appendix A: picture opcodes.
// - Inside Macintosh: More Macintosh Toolbox (1993), Chapter 1: resource forks (p. 1-121).

public import Foundation
import AppleTalkCore
import ClassicMacFormats
import Utilities

/// A print file of Apple's QuickDraw printers: a data fork with one QuickDraw picture per page, and a resource fork that names
/// the document and its owner.
///
/// Data fork, big-endian:
/// ```
/// 0x00  u16  version, 1
/// 0x02  u32  length of the data fork
/// 0x06  u32  0
/// 0x0A  u16  number of pages
/// 0x0C  120  print record (`TPrint`)
/// 0x84  the pages: u32 0, a version 2 picture, u32 offset of the page's first byte
/// ```
/// Coordinates are points (1/72 inch) from the top left of the printable area.
public struct StyleWriterPrintFile: Sendable, Equatable {
    /// The printers that take such a file. They differ in the page and the resolution.
    public enum Model: Sendable {
        case styleWriter
        /// Intermediate PICTs for SC 880 6.40E. PREC 44 gives the printable
        /// rectangle and PREC 50 the sheet in dots (printer notes §4.7).
        case epsonShared
        /// Canon BJC-4550, with the same pictures in another file (``CanonSpool``, printer notes §4.6).
        case canonShared
        /// Personal LaserWriter LS and 300, and LaserWriter Select 300. Black only.
        case laserWriter300

        /// The printers' model for a type that Macs share, `nil` for the others.
        public init?(_ printer: ClassicPrinterType) {
            switch printer {
            case .styleWriter: self = .styleWriter
            case .epsonShared: self = .epsonShared
            case .canonShared: self = .canonShared
            case .laserWriter300: self = .laserWriter300
            default: return nil
            }
        }

        /// The width of the printable area of a US Letter page, in points (`rPage`).
        var pageWidth: Int {
            switch self {
            case .styleWriter, .laserWriter300: StyleWriterPrintFile.pageWidth
            case .epsonShared: 594 // 2,970 dots at 360 dpi (§4.7)
            case .canonShared: CanonSpool.dots.width / 5
            }
        }

        /// The height of the printable area of a US Letter page, in points (`rPage`).
        public var pageHeight: Int {
            switch self {
            case .styleWriter: 752
            case .epsonShared: 743
            case .canonShared: CanonSpool.dots.height / 5
            case .laserWriter300: 762
            }
        }

        /// The sheet, seen from the printable area (`rPaper`).
        var paper: (top: Int, left: Int, bottom: Int, right: Int) {
            switch self {
            case .epsonShared: (-9, -9, 783, 603)
            case .canonShared: (-8, -9, 784, 603)
            case .styleWriter: (-19, -17, 772, 594)
            case .laserWriter300: (-14, -17, 777, 594)
            }
        }

        /// The sheet in the printer's dots, seen from the printable area (`printX`). Apple's drivers round it down
        /// for `rPaper`.
        fileprivate var paperDots: [Int] {
            switch self {
            case .epsonShared: [-45, -45, 3915, 3015]
            case .canonShared: [-40, -45, 3920, 3015]
            case .styleWriter: [-99, -89, 3860, 2970]
            case .laserWriter300: [-61, -74, 3237, 2475]
            }
        }

        /// The parts of a US Letter sheet that the printer can't reach, in points.
        public var sheetMargins: (top: Double, left: Double, bottom: Double, right: Double) {
            let top = Double(-paperDots[0] * 72) / Double(dpi), left = Double(-paperDots[1] * 72) / Double(dpi)
            return (top, left, 792 - top - Double(pageHeight), 612 - left - Double(pageWidth))
        }

        /// The printer's dots per inch.
        var dpi: Int {
            switch self {
            case .styleWriter, .epsonShared, .canonShared: 360
            case .laserWriter300: 300
            }
        }

        /// Highest resolution of pages that are sent as images: of dots in black, or of pixels in color.
        public func imageDPI(color: Bool) -> Int { color && self != .laserWriter300 ? 180 : dpi }

        /// Resolutions of color images.
        fileprivate var colorResolutions: [Int] { [72, 144, imageDPI(color: true)] }

        /// Images are cut into pieces at multiples of this many pixels, which are a whole number of points, so that
        /// the pieces meet without a seam: 2 points at 360 dpi, or 6 points at 300.
        fileprivate var pixelStep: Int {
            switch self {
            case .styleWriter, .epsonShared, .canonShared: 10
            case .laserWriter300: 25
            }
        }

        /// Rows of an image in one piece, a multiple of ``pixelStep``.
        fileprivate var bandHeight: Int { self != .laserWriter300 ? 40 : 50 }

        /// Apple's driver for these printers. The StyleWriters have several, see ``Driver/adapt(_:)``.
        fileprivate var driver: Driver { self != .laserWriter300 ? .styleWriterII : .laserWriter300 }
    }

    /// The width of the printable area of a US Letter page, in points (`rPage`).
    public static let pageWidth = 576

    private static let version: UInt16 = 1
    private static let headerSize = 0x84

    /// The printer that the pages are for.
    public let model: Model
    /// One version 2 picture per page.
    public private(set) var pages: [Data] = []
    /// Most pages in one file. The Mac keeps the whole file on its disk before it prints.
    public static let maxPages = 500

    public init(for model: Model = .styleWriter) {
        self.model = model
    }

    // MARK: - Data fork

    /// The data fork, as it goes into opcode `0x0E` with flag 0.
    public func dataFork() -> Data {
        var out = Data(count: Self.headerSize)
        for page in pages {
            let start = UInt32(out.count)
            out.append(be32: 0)
            out.append(page)
            out.append(be32: start)
        }
        var header = Data(capacity: Self.headerSize)
        header.append(be16: Self.version)
        header.append(be32: UInt32(out.count))
        header.append(be32: 0)
        header.append(be16: UInt16(pages.count))
        header.append(Self.printRecord(for: model))
        out.replaceSubrange(0..<Self.headerSize, with: header)
        return out
    }

    /// Both forks, one after the other. The length in the header tells where the resource fork starts.
    ///
    /// AfterTalk keeps a job in this form, and also saves received ones this way.
    public func job(title: String) -> Data {
        dataFork() + Self.resourceFork(title: title, user: "AfterTalk", pages: pages.count, for: model)
    }

    /// Splits what ``job(title:)`` makes. `nil` if it is not a StyleWriter print file.
    static func forks(of job: Data) -> (data: Data, resources: Data)? {
        guard let pages = pageRanges(ofDataFork: job) else { return nil }
        let length = pages.last.map { $0.upperBound + 4 } ?? headerSize
        return (Data(job.prefix(length)), Data(job.dropFirst(length)))
    }

    /// Reads a data fork. Bytes after it are ignored. `nil` if it is not a StyleWriter print file.
    public init?(dataFork: Data) {
        guard let ranges = Self.pageRanges(ofDataFork: dataFork) else { return nil }
        model = Self.model(ofRecord: Data(dataFork.dropFirst(12).prefix(120)))
        pages = ranges.map { Data(dataFork.dropFirst($0.lowerBound).prefix($0.count)) }
    }

    /// How many pages a data fork has, without copying them. `nil` if it is not a StyleWriter print file.
    static func pageCount(ofDataFork data: Data) -> Int? {
        pageRanges(ofDataFork: data)?.count
    }

    /// Where the pictures are in a data fork, counted from its start.
    ///
    /// The pages are found from the end, because only the offset after each page tells where it starts.
    private static func pageRanges(ofDataFork data: Data) -> [Range<Int>]? {
        func be(_ at: Int, _ count: Int) -> Int {
            data.dropFirst(at).prefix(count).reduce(0) { $0 << 8 | Int($1) }
        }
        guard data.count >= headerSize, be(0, 2) == Int(version) else { return nil }
        var end = be(2, 4)
        guard end <= data.count, end >= headerSize else { return nil }
        let count = be(10, 2)
        var found: [Range<Int>] = []
        while end > headerSize {
            guard end - headerSize >= 8 else { return nil }
            let start = be(end - 4, 4)
            guard start >= headerSize, start <= end - 8 else { return nil }
            found.append((start + 4)..<(end - 4))
            end = start
        }
        return found.count == count ? found.reversed() : nil
    }

    /// The print record for one copy of all pages on US Letter paper, upright, at the driver's normal quality.
    ///
    /// The recorded record, without the address of the application's idle procedure, which means nothing here.
    static func printRecord(for model: Model = .styleWriter) -> Data {
        if model == .epsonShared { return EpsonSpool.printRecord() }
        if model == .canonShared { return CanonSpool.printRecord() }
        let (top, left, bottom, right) = model.paper
        let isLaser = model == .laserWriter300
        /// Points in the printer's dots.
        func dots(_ points: Int) -> Int { points * model.dpi / 72 }
        var record = Data()
        record.append(be16: 0x000C) // iPrVersion: driver version 12
        for value in [0, 72, 72, 0, 0, model.pageHeight, pageWidth] { record.append(be16: UInt16(value)) } // prInfo
        for value in [top, left, bottom, right] { record.append(be16: UInt16(bitPattern: Int16(value))) } // rPaper
        // prStl: wDev, page height and width in 1/120 inch (11 x 8.5), cut-sheet feed
        for value: UInt16 in [isLaser ? Self.laserWriterDevice : 0x6402, 1320, 1020, 0x0100] { record.append(be16: value) }
        // prInfoPT: the printable area in dots
        for value in [0, model.dpi, model.dpi, 0, 0, dots(model.pageHeight), dots(pageWidth)] { record.append(be16: UInt16(value)) }
        // prXInfo: the driver's own band sizes
        for value: UInt16 in [1, 0x0100, 100] + (isLaser ? [0, 0x0101] : [1, 0]) + [1, 0, 0] { record.append(be16: value) }
        // prJob: first and last page, copies, bJDocLoop 0 and fFromUsr, no idle procedure, no file
        for value: UInt16 in [1, 9999, 1, 0x0001, 0, 0, 0, 0, 0, 0] { record.append(be16: value) }
        // printX: the driver's private part. After some flags, it has the paper in dots.
        for value in [0x4000, 0, 0, 0, 0, 0] + model.paperDots + [8, 0, 0, 1, 0, 0, 0, 0, 0] {
            record.append(be16: UInt16(truncatingIfNeeded: value))
        }
        return record
    }

    /// `wDev` in the record of a `LaserWriter 300`. The StyleWriters have others.
    private static let laserWriterDevice: UInt16 = 0x2A02

    private static func model(ofRecord record: Data) -> Model {
        // SC 880 driver signature at the end of PREC 44 (§4.7).
        if record.suffix(4) == Data("6Mz ".utf8) { return .epsonShared }
        switch Array(record.dropFirst(24).prefix(2)) {
        case [UInt8(laserWriterDevice >> 8), UInt8(laserWriterDevice & 0xFF)]: return .laserWriter300
        case [0xB3, 0x02]: return .canonShared
        default: return .styleWriter
        }
    }

    /// The record of a data fork as it goes into the resource fork: two flags are off there, as recorded.
    private static func recordInResourceFork(_ record: Data) -> Data {
        var bytes = [UInt8](record)
        bytes[69] = 0 // fFromUsr
        bytes[82] &= ~0x40
        return Data(bytes)
    }

    // MARK: - The driver that prints

    /// Apple's driver on the Mac that shares the printer. Each of them only prints files that name it: another
    /// one says "Someone tried to print document ... using out-of-date printer software".
    struct Driver: Equatable {
        /// `PREC 124`, such as "Color StyleWriter 2500".
        var name: String
        /// `STR -4096`, the NBP type of its printers.
        var nbpType: String
        /// `PREC 0`, its print record for a new document.
        var record: Data

        static let styleWriterII = Driver(name: "StyleWriter II", nbpType: "StyleWriterII", record: printRecord())
        static let laserWriter300 = Driver(
            name: "LaserWriter 300", nbpType: "LWSelect300", record: printRecord(for: .laserWriter300)
        )

        init(name: String, nbpType: String, record: Data) {
            self.name = name
            self.nbpType = nbpType
            self.record = record
        }

        /// From the driver's own resources. `nil` if they are not what Apple's drivers have.
        init?(name: Data, nbpType: Data, record: Data) {
            func string(_ field: Data) -> String? {
                guard let length = field.first.map(Int.init), length > 0, length < field.count else { return nil }
                // Some have an ellipsis after the type.
                return AppleTalkNameCodec.decode(field.dropFirst().prefix(length).filter { $0 != 0xC5 })
            }
            guard let name = string(name), let nbpType = string(nbpType), record.count == 120 else { return nil }
            self.init(name: name, nbpType: nbpType, record: Data(record))
        }

        /// The creator of the driver's file, as it goes into `PREC 126`.
        fileprivate var creator: String {
            switch name {
            case "Color StyleWriter 1500": "chle"
            case "Color StyleWriter 2500": "auro"
            case "Color StyleWriter Pro": "CRKt"
            case "StyleWriter 1200": "dblo"
            case Self.laserWriter300.name: "LWL2"
            default: "IJR2"
            }
        }

        /// Turns a print record for any of these printers into one for this driver.
        ///
        /// Among StyleWriters the size of the page stays. Otherwise only the page range and the copies (`prJob`) do.
        fileprivate func adapt(_ other: Data) -> Data {
            let own = [UInt8](record)
            let target = StyleWriterPrintFile.model(ofRecord: record)
            var bytes = [UInt8](other)
            if target != StyleWriterPrintFile.model(ofRecord: other) || target == .laserWriter300 {
                bytes = [UInt8](printRecord(for: target))
                bytes.replaceSubrange(62..<68, with: [UInt8](other)[62..<68])
            }
            if target == .laserWriter300 { return Data(bytes) }
            bytes.replaceSubrange(0..<2, with: own[0..<2]) // iPrVersion: 12, or 15 for the 1500 and 2500
            bytes.replaceSubrange(24..<26, with: own[24..<26]) // wDev: 0x64, or the printer's model
            bytes.replaceSubrange(46..<62, with: own[46..<62]) // prXInfo
            // The private part, as recorded. Its first word has a flag that only differs between the forks.
            let isColor = own[59] == 2, isNew = own[1] >= 15
            let flags = Int(bytes[82]) & 0x40 | (isColor ? 0x20 : 0) | (isNew ? 0x10 : 0)
            for (word, value) in [(0, flags << 8), (1, isNew ? 0x10 : 0), (5, isNew ? 0x1000 : 0),
                                  (10, isColor ? 32 : 8), (18, isNew ? 0x1901 : 0)] {
                bytes[82 + 2 * word] = UInt8(value >> 8)
                bytes[83 + 2 * word] = UInt8(value & 0xFF)
            }
            return Data(bytes)
        }
    }

    /// Makes both forks of a job name `driver`, unless they already do.
    static func forks(_ job: (data: Data, resources: Data), for driver: Driver) -> (data: Data, resources: Data) {
        let named = ResourceFork.getResource(from: job.resources, type: "PREC", id: 124).map { Data($0) }
        guard named != driver.name.pascalField(driver.name.utf8.count + 1),
              let pages = pageCount(ofDataFork: job.data) else { return job }
        let record = driver.adapt(Data(job.data.dropFirst(12).prefix(120)))
        let names = names(inResourceFork: job.resources)
        return (
            job.data.prefix(12) + record + job.data.dropFirst(headerSize),
            resourceFork(
                title: names.title ?? "Untitled", user: names.user ?? "AfterTalk", pages: pages, driver: driver, record: record,
                icon: ResourceFork.getResource(from: job.resources, type: "ics#", id: 131).map { Data($0) }
            )
        )
    }

    // MARK: - Pages

    /// Adds pages of text in Monaco 9, which the sharing Mac draws with its own font.
    ///
    /// Lines wrap at the right edge, without the spaces there. A form feed starts a new page.
    ///
    /// Throws if the file gets more than ``maxPages`` pages.
    public mutating func appendText(_ text: String) throws {
        let margin = 18, characterWidth = 6, lineHeight = 11
        let columns = (model.pageWidth - 2 * margin) / characterWidth
        let rows = (model.pageHeight - 2 * margin) / lineHeight

        var lines: [[UInt8]] = []
        func finishPage() -> Data {
            defer { lines = [] }
            var picture = pictureStart()
            // fontName (0x002C): the name counts if the Mac has another font under this number.
            let name = Array("Monaco".utf8)
            picture.append(be16: 0x002C)
            picture.append(be16: UInt16(3 + name.count))
            picture.append(be16: 4)
            picture.append(UInt8(name.count))
            picture.append(contentsOf: name)
            if picture.count % 2 != 0 { picture.append(0) }
            picture.append(be16: 0x0003) // TxFont
            picture.append(be16: 4)
            picture.append(be16: 0x000D) // TxSize
            picture.append(be16: 9)
            for (row, line) in lines.enumerated() where !line.isEmpty {
                picture.append(be16: 0x0028) // LongText: baseline and left edge, then a Pascal string
                picture.append(be16: UInt16(margin + (row + 1) * lineHeight))
                picture.append(be16: UInt16(margin))
                picture.append(UInt8(line.count))
                picture.append(contentsOf: line)
                if picture.count % 2 != 0 { picture.append(0) }
            }
            return Self.finished(picture)
        }

        var line: [UInt8] = []
        func newLine() throws {
            if lines.count == rows { try appendPage(finishPage()) }
            lines.append(line)
            line = []
        }
        for character in PrintOutputBackend.withoutByteOrderMark(text) {
            switch character {
            case "\n", "\r", "\r\n":
                try newLine()
            case "\u{0C}":
                if !line.isEmpty { try newLine() }
                try appendPage(finishPage())
            case "\t":
                // Up to the next multiple of 8, but not past the right edge.
                let width = min(8 - line.count % 8, columns - line.count)
                line.append(contentsOf: [UInt8](repeating: 0x20, count: width))
            default:
                for byte in MacRomanCodec.encode(String(character)).map(Array.init) ?? [0x3F] where byte >= 0x20 {
                    if line.count >= columns {
                        if byte == 0x20 { continue } // Spaces that hang over the edge don't indent the next line
                        try newLine()
                    }
                    line.append(byte)
                }
            }
        }
        if !line.isEmpty { try newLine() }
        if !lines.isEmpty || pages.isEmpty { try appendPage(finishPage()) }
    }

    /// Adds a page with an image, at its size in ``RasterPage/dpiX`` and ``RasterPage/dpiY``.
    ///
    /// An image that is larger than the printable area is shrunk to fit. A LaserWriter 300 has no color.
    ///
    /// Without `color` the page is made of black dots, one for each dot of the printer. The Mac could turn grays into
    /// dots itself, but not in the 160 KB that PrintMonitor has: with an image wider than about 200 pixels it stops
    /// with "There is not enough memory to print" (`StyleWriter II` 1.2 on System 7.5.5, January 2027).
    ///
    /// - Parameter isSheet: Whether the image is a whole sheet of paper, with its margins. One that fits on the
    ///   paper keeps its size.
    ///
    /// Throws if the file has ``maxPages`` pages already.
    public mutating func appendImage(_ image: RasterPage, isSheet: Bool, color: Bool) throws {
        let color = color && model != .laserWriter300
        let scaled = canvas(for: image, isSheet: isSheet, color: color)
        let canvas = color ? scaled : scaled.dithered(color: false)
        var picture = pictureStart()
        // In bands, as the Mac's own files, so that the Mac needs little memory at a time.
        for top in stride(from: 0, to: canvas.height, by: model.bandHeight) {
            let rows = top..<min(top + model.bandHeight, canvas.height)
            guard let columns = Self.inkedColumns(of: canvas, rows: rows, step: model.pixelStep) else { continue }
            if color {
                Self.appendColorBand(of: canvas, rows: rows, columns: columns, to: &picture)
            } else {
                Self.appendBlackBand(of: canvas, rows: rows, columns: columns, to: &picture)
            }
        }
        try appendPage(Self.finished(picture))
    }

    /// The part of a band that isn't white, from and to a multiple of `step` pixels or the right edge. `nil` if all of it is white.
    ///
    /// At least `step` pixels, because QuickDraw doesn't pack rows of fewer than 8 bytes (Appendix A p. A-17).
    private static func inkedColumns(of canvas: RasterPage, rows: Range<Int>, step: Int) -> Range<Int>? {
        var first = canvas.width, last = -1
        for y in rows {
            let row = canvas.rgba[(y * canvas.width * 4)..<((y + 1) * canvas.width * 4)]
            guard let start = row.firstIndex(where: { $0 != 0xFF }), let end = row.lastIndex(where: { $0 != 0xFF }) else {
                continue
            }
            first = min(first, (start - row.startIndex) / 4)
            last = max(last, (end - row.startIndex) / 4)
        }
        guard last >= first else { return nil }
        let end = min(canvas.width, (last / step + 1) * step)
        return (min(first, end - step) / step * step)..<end
    }

    private mutating func appendPage(_ picture: Data) throws {
        guard pages.count < Self.maxPages else {
            throw PrintBackendError.unsupportedInputFormat("it has more than \(Self.maxPages) pages")
        }
        pages.append(picture)
    }

    /// The printable area, white, with the image on it.
    ///
    /// Its resolution is the printer's, or for color the lowest that keeps the image's pixels.
    private func canvas(for image: RasterPage, isSheet: Bool, color: Bool) -> RasterPage {
        let pageWidth = model.pageWidth, pageHeight = model.pageHeight
        var width = image.widthPoints, height = image.heightPoints
        var left = 0.0, top = 0.0
        if isSheet, width <= 613, height <= 793 { // US Letter, with a point to spare for rounding
            left = -model.sheetMargins.left
            top = -model.sheetMargins.top
        } else if width > Double(pageWidth) || height > Double(pageHeight) {
            let factor = min(Double(pageWidth) / width, Double(pageHeight) / height)
            width *= factor
            height *= factor
        }
        let needed = max(Double(image.width) / width, Double(image.height) / height) * 72
        let highest = model.imageDPI(color: color)
        let dpi = color ? model.colorResolutions.first { Double($0) >= needed * 0.9 } ?? highest : highest
        let perPoint = Double(dpi) / 72
        var canvas = RasterPage(width: pageWidth * dpi / 72, height: pageHeight * dpi / 72, dpiX: dpi, dpiY: dpi)
        let originX = Int((left * perPoint).rounded()), originY = Int((top * perPoint).rounded())
        let columns = max(1, Int((width * perPoint).rounded())), rows = max(1, Int((height * perPoint).rounded()))
        /// The source pixels under one pixel of the canvas: their average when shrinking, the nearest when enlarging.
        func span(_ index: Int, of count: Int, in size: Int) -> Range<Int> {
            let start = index * size / count
            return start..<max(start + 1, (index + 1) * size / count)
        }
        // A small sheet can lie outside the printable area, so these ranges can be empty.
        for y in max(0, originY)..<max(0, originY, min(canvas.height, originY + rows)) {
            let sourceRows = span(y - originY, of: rows, in: image.height)
            for x in max(0, originX)..<max(0, originX, min(canvas.width, originX + columns)) {
                let sourceColumns = span(x - originX, of: columns, in: image.width)
                var sums = (0, 0, 0)
                for sourceY in sourceRows {
                    for sourceX in sourceColumns {
                        let at = (sourceY * image.width + sourceX) * 4
                        sums.0 += Int(image.rgba[at])
                        sums.1 += Int(image.rgba[at + 1])
                        sums.2 += Int(image.rgba[at + 2])
                    }
                }
                let count = sourceRows.count * sourceColumns.count
                let at = (y * canvas.width + x) * 4
                canvas.rgba[at] = UInt8(sums.0 / count)
                canvas.rgba[at + 1] = UInt8(sums.1 / count)
                canvas.rgba[at + 2] = UInt8(sums.2 / count)
            }
        }
        return canvas
    }

    /// `PackBitsRect` (0x0098) with a `BitMap`, in which a set bit is black (Appendix A p. A-17).
    private static func appendBlackBand(
        of canvas: RasterPage, rows: Range<Int>, columns: Range<Int>, to picture: inout Data
    ) {
        let width = columns.count
        // Even, and at least 8, because QuickDraw doesn't pack shorter rows.
        let rowBytes = max(8, (width + 15) / 16 * 2)
        picture.append(be16: 0x0098)
        picture.append(be16: UInt16(rowBytes))
        appendRect(top: 0, left: 0, bottom: rows.count, right: width, to: &picture)
        appendPlacement(of: canvas, rows: rows, columns: columns, to: &picture)
        for y in rows {
            var row = [UInt8](repeating: 0, count: rowBytes)
            for x in 0..<width where canvas.rgba[(y * canvas.width + columns.lowerBound + x) * 4] == 0 {
                row[x / 8] |= 0x80 >> UInt8(x % 8)
            }
            appendPackedRow(row, rowBytes: rowBytes, to: &picture)
        }
        if picture.count % 2 != 0 { picture.append(0) }
    }

    /// `DirectBitsRect` (0x009A) with a 32-bit `PixMap`, each row packed as its red, green and blue parts
    /// (Appendix A p. A-18, `packType` 4).
    private static func appendColorBand(
        of canvas: RasterPage, rows: Range<Int>, columns: Range<Int>, to picture: inout Data
    ) {
        let width = columns.count
        picture.append(be16: 0x009A)
        picture.append(be32: 0x0000_00FF) // baseAddr, always this value in a picture
        picture.append(be16: 0x8000 | UInt16(width * 4))
        appendRect(top: 0, left: 0, bottom: rows.count, right: width, to: &picture)
        for value: UInt16 in [0, 4] { picture.append(be16: value) } // pmVersion, packType
        for value: UInt32 in [0, 72 << 16, 72 << 16] { picture.append(be32: value) } // packSize, hRes, vRes
        for value: UInt16 in [16, 32, 3, 8] { picture.append(be16: value) } // RGBDirect, 32 bits, 3 parts of 8 bits
        for value: UInt32 in [0, 0, 0] { picture.append(be32: value) } // planeBytes, pmTable, pmReserved
        appendPlacement(of: canvas, rows: rows, columns: columns, to: &picture)
        var row = [UInt8](repeating: 0, count: width * 3)
        for y in rows {
            for x in 0..<width {
                let at = (y * canvas.width + columns.lowerBound + x) * 4
                row[x] = canvas.rgba[at]
                row[width + x] = canvas.rgba[at + 1]
                row[2 * width + x] = canvas.rgba[at + 2]
            }
            appendPackedRow(row, rowBytes: width * 4, to: &picture)
        }
        if picture.count % 2 != 0 { picture.append(0) }
    }

    /// Source and destination rectangle, and the transfer mode `srcCopy`.
    private static func appendPlacement(
        of canvas: RasterPage, rows: Range<Int>, columns: Range<Int>, to picture: inout Data
    ) {
        appendRect(top: 0, left: 0, bottom: rows.count, right: columns.count, to: &picture)
        appendRect(
            top: rows.lowerBound * 72 / canvas.dpiY, left: columns.lowerBound * 72 / canvas.dpiX,
            bottom: rows.upperBound * 72 / canvas.dpiY, right: columns.upperBound * 72 / canvas.dpiX, to: &picture
        )
        picture.append(be16: 0)
    }

    /// One PackBits row. Its length takes two bytes if `rowBytes` is over 250 (Appendix A p. A-17).
    private static func appendPackedRow(_ row: [UInt8], rowBytes: Int, to picture: inout Data) {
        let packed = VintagePrinterEncoder.compressPCL3TIFFPackBits(row)
        if rowBytes > 250 {
            picture.append(be16: UInt16(packed.count))
        } else {
            picture.append(UInt8(packed.count))
        }
        picture.append(contentsOf: packed)
    }

    /// The first part of a version 2 picture as large as the printable area (Appendix A p. A-20).
    private func pictureStart() -> Data {
        let pageWidth = model.pageWidth, pageHeight = model.pageHeight
        var picture = Data()
        picture.append(be16: 0) // picSize, set by `finished`
        Self.appendRect(top: 0, left: 0, bottom: pageHeight, right: pageWidth, to: &picture)
        for value: UInt16 in [0x0011, 0x02FF, 0x0C00] { picture.append(be16: value) } // VersionOp, version 2, HeaderOp
        picture.append(be32: 0xFFFF_FFFF)
        for edge in [0, 0, pageWidth, pageHeight] { picture.append(be32: UInt32(edge) << 16) } // As fixed-point numbers
        picture.append(be32: 0)
        picture.append(be16: 0x0001) // Clip, a rectangular region
        picture.append(be16: 10)
        Self.appendRect(top: 0, left: 0, bottom: pageHeight, right: pageWidth, to: &picture)
        return picture
    }

    private static func finished(_ picture: Data) -> Data {
        var picture = picture
        picture.append(be16: 0x00FF) // OpEndPic
        // picSize has the low 16 bits of the length (Imaging With QuickDraw, p. 7-28).
        picture[0] = UInt8(truncatingIfNeeded: picture.count >> 8)
        picture[1] = UInt8(truncatingIfNeeded: picture.count)
        return picture
    }

    private static func appendRect(top: Int, left: Int, bottom: Int, right: Int, to data: inout Data) {
        for edge in [top, left, bottom, right] { data.append(be16: UInt16(truncatingIfNeeded: edge)) }
    }

    // MARK: - Resource fork

    /// The resource fork, as it goes into opcode `0x0E` with flag 1.
    ///
    /// The recorded one also has `ics#` 131, the icon of the application that printed. AfterTalk's jobs have none.
    public static func resourceFork(title: String, user: String, pages: Int, for model: Model = .styleWriter) -> Data {
        resourceFork(title: title, user: user, pages: pages, driver: model.driver, record: printRecord(for: model))
    }

    /// - Parameters:
    ///   - record: The print record in the data fork.
    ///   - icon: The small icon of the application that printed, if the job has one.
    static func resourceFork(
        title: String, user: String, pages: Int, driver: Driver, record: Data, icon: Data? = nil
    ) -> Data {
        var target = Data()
        target.append(be16: 0xFFFF)
        // PSEL: the user, the shared printer, an empty name, and who gets the Mac's messages, as name, type and zone.
        // Nobody listens for messages here, so that part has no name.
        for name in [user, "Shared Printer", driver.nbpType, "*", "", "", "Printer Share", "*"] {
            target.append(name.pascalField(34))
        }
        // PREC 126: the number of pages, and the program that printed. PrintMonitor shows "3 pages from AfterTalk".
        var application = Data()
        for value in [1, 0, UInt16(clamping: pages), 1] { application.append(be16: value) }
        application.append(contentsOf: driver.creator.utf8)
        application.append("AfterTalk".pascalField(13))
        var resources: [(type: String, items: [(id: Int16, data: Data)])] = [
            ("STR ", [(-8189, title.pascalField(80)), (-7998, user.pascalField(32))]),
            ("PREC", [
                (124, driver.name.pascalField(driver.name.utf8.count + 1)), (-6900, recordInResourceFork(record)),
                (126, application),
            ]),
            ("PSEL", [(-8191, target)]),
        ]
        if let icon { resources.append(("ics#", [(131, icon)])) }
        return resourceFork(resources)
    }

    /// The title and the user in a resource fork, where it has them.
    static func names(inResourceFork fork: Data) -> (title: String?, user: String?) {
        func string(_ id: Int16) -> String? {
            guard let field = ResourceFork.getResource(from: fork, type: "STR ", id: id).map(Array.init),
                  let length = field.first.map(Int.init), length > 0, length < field.count else { return nil }
            return AppleTalkNameCodec.decode(field[1...length])
        }
        return (string(-8189), string(-7998))
    }

    /// Builds a resource fork: header, data, and a map of types and resources (pp. 1-121 to 1-125).
    static func resourceFork(_ types: [(type: String, items: [(id: Int16, data: Data)])]) -> Data {
        var data = Data(), references = Data(), list = Data()
        let listSize = 2 + 8 * types.count
        list.append(be16: UInt16(types.count - 1))
        for (type, items) in types {
            list.append(contentsOf: type.utf8)
            list.append(be16: UInt16(items.count - 1))
            list.append(be16: UInt16(listSize + references.count))
            for item in items {
                references.append(be16: UInt16(bitPattern: item.id))
                references.append(be16: 0xFFFF) // No name
                references.append(be32: UInt32(data.count)) // Attributes 0 and the offset
                references.append(be32: 0) // Reserved for a handle
                data.append(be32: UInt32(item.data.count))
                data.append(item.data)
            }
        }
        let mapHeader = 28, dataStart = 256 // 16 bytes of header, then room for the system and the application
        let mapSize = mapHeader + list.count + references.count
        var header = Data()
        for value in [dataStart, dataStart + data.count, data.count, mapSize] { header.append(be32: UInt32(value)) }
        var fork = header + Data(count: dataStart - header.count) + data
        fork.append(header) // The map starts with a copy of the header
        fork.append(Data(count: 8)) // Handle, file number and attributes
        fork.append(be16: UInt16(mapHeader)) // Offset of the type list
        fork.append(be16: UInt16(mapSize)) // Offset of the name list, which is empty
        fork.append(list)
        fork.append(references)
        return fork
    }
}

extension String {
    /// A Pascal string in MacRoman in a field of a fixed size, filled up with zeros.
    func pascalField(_ size: Int) -> Data {
        let bytes = AppleTalkNameCodec.encode(self, maxBytes: min(size - 1, 255))
        return Data([UInt8(bytes.count)]) + Data(bytes) + Data(count: size - 1 - bytes.count)
    }
}

extension Data {
    fileprivate mutating func append(be16 value: UInt16) {
        append(contentsOf: [UInt8(value >> 8), UInt8(value & 0xFF)])
    }

    fileprivate mutating func append(be32 value: UInt32) {
        append(be16: UInt16(value >> 16))
        append(be16: UInt16(value & 0xFFFF))
    }
}
