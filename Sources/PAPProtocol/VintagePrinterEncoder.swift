// VintagePrinterEncoder.swift
// PAPProtocol
//
// Pure-Swift, WASI-safe client-side encoders converting modern plain text or
// RGBA `RasterPage` images into authentic byte streams for physical vintage
// AppleTalk printers:
// - Apple ImageWriter II (8-pin 72/144 dpi `ESC G` / `ESC K` 4-color CMYK ribbon)
// - Apple ImageWriter LQ (24-pin 216 dpi `ESC C` 3-byte columns / `ESC K` 4-color ribbon)
// - HP DeskWriter PCL3 (`ESC E`, `ESC * t R`, `ESC * r U/S/A/C`, `ESC * b M/V/W`
//   with Uncompressed, RLE, TIFF PackBits, and Delta Row compression).
//
// Specification references:
// - Apple ImageWriter II Technical Reference Manual (Addison-Wesley, 1986):
//   Ch. 3 (pitch `ESC n`/`N`/`E`/`p`/`P`), Ch. 4 (`ESC K 0..6` 4-color ribbon),
//   Ch. 5 (`ESC T nn`, `ESC G nnnn`, LSB bit 0 = top pin, bare CR for overprint passes).
// - Apple ImageWriter LQ Reference Manual (Addison-Wesley, 1988, ISBN 0-201-17751-X):
//   Ch. 5 (`ESC C nnnn` 3-byte 24-pin vertical columns at 216 dpi, LSB bit 0 = top pin
//   within each 8-pin group, `ESC T 16` = 16/144" = 24/216" exact band advance).
// - HP PCL 5 Printer Language Technical Reference Manual (HP Part No. 5961-0509) &
//   HP PCL 5 Color Technical Reference Manual, Ch. 4 & Ch. 15:
//   Simple Color (`1 U`, `-3 U`, `-4 U`, `3 U`), Compression Methods 0/1/2/3,
//   plane order (KCMY for `-4 U`, CMY for `-3 U`, RGB for `3 U`), `ESC * b <n> V` / `W`.

public import Foundation

/// A paper size that PCL printers know, as `ESC & l <n> A` takes it (*HP PCL 5 Printer Language Technical Reference
/// Manual*, Ch. 5, "Page Size").
public enum PCLPaper: Int, Sendable, CaseIterable {
    case letter = 2
    case a4 = 26
    case legal = 3

    /// In inches.
    public var height: Double {
        switch self {
        case .letter: 11
        case .a4: 11.69
        case .legal: 14
        }
    }

    /// The shortest paper that holds a page of this height, in inches. Small pages, such as labels, go on Letter.
    public init(holding height: Double) {
        // A raster can be a few dots taller than its paper.
        self = Self.allCases.first { height < $0.height + 0.1 } ?? .legal
    }
}

/// Turns text and pages into the data that an old AppleTalk printer expects.
///
/// It knows `ImageWriter`, `LQ`, `DeskWriter` and `StyleWriter` (text and PCL3).
public enum VintagePrinterEncoder {

    /// Appends `text` with CR+LF line ends and a form feed that ejects the last page.
    ///
    /// A form feed that already ends the text is that one: a second would eject an empty sheet. Blank lines
    /// after it are left out, because they would only move the next job down the page. So are blank lines
    /// at the end of a text without one: after a full page they would begin an empty sheet.
    static func appendTextAndFormFeed(_ text: String, to out: inout Data) {
        let normalized = PrintOutputBackend.withoutByteOrderMark(text)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var scalars = normalized.unicodeScalars[...]
        if let lastFormFeed = scalars.lastIndex(of: "\u{0C}"),
           scalars[lastFormFeed...].allSatisfy(\.properties.isWhitespace) {
            scalars = scalars[..<lastFormFeed]
        } else if let lastVisible = scalars.lastIndex(where: { !$0.properties.isWhitespace }),
                  let lineEnd = scalars[lastVisible...].firstIndex(of: "\n") {
            scalars = scalars[...lineEnd]
        }
        for scalar in scalars {
            switch scalar {
            case "\n": out.append(contentsOf: [0x0D, 0x0A])
            case "\t": out.append(0x09)
            case "\u{0C}": out.append(0x0C)
            case " "..."~": out.append(UInt8(scalar.value))
            default: out.append(0x3F) // '?'
            }
        }
        out.append(0x0C)
    }

    // MARK: - Apple ImageWriter II (8-Pin Dot Matrix)

    /// Encode plain UTF-8/ASCII text as an Apple ImageWriter II print stream
    /// (*Apple ImageWriter II Technical Reference Manual*, Ch. 3–4).
    ///
    /// Emits software reset (`ESC c`), pitch command, ribbon color (`ESC K <n>`),
    /// 6 lpi (`ESC A`), CR+LF line endings, and a trailing Form Feed (`0x0C`).
    public static func encodeTextForImageWriterII(
        _ text: String,
        pitch: ImageWriterPitch = .pica80,
        color: ImageWriterRibbonColor = .black
    ) -> Data {
        var out = Data()
        // ESC c (reset), pitch selector, ESC A (6 lpi), ESC K <color>
        out.append(contentsOf: [0x1B, 0x63])
        out.append(contentsOf: [0x1B, pitch.escapeCommandByte])
        out.append(contentsOf: [0x1B, 0x41])
        out.append(contentsOf: [0x1B, 0x4B, 0x30 + color.rawValue])

        appendTextAndFormFeed(text, to: &out)
        return out
    }

    /// Encode an RGBA ``RasterPage`` into an Apple ImageWriter II 8-pin graphics stream
    /// (*Apple ImageWriter II Technical Reference Manual*, Ch. 4 & Ch. 5).
    ///
    /// - Parameters:
    ///   - page: Source RGBA raster image (each pixel represents one ImageWriter column/row dot
    ///     at the chosen `pitch`, typically `.extended72` for 72 dpi or `.proportionalPica144` for 144 dpi).
    ///   - colorMode: When `true`, separates each 8-pin band into 4 subtractive ribbon passes
    ///     (`ESC K 1` Yellow → `CR` → `ESC K 2` Magenta → `CR` → `ESC K 3` Cyan → `CR` → `ESC K 0` Black)
    ///     before advancing paper with `LF`. When `false`, thresholds luminance into single-pass Black.
    ///   - pitch: Horizontal graphics pitch (default `.extended72` = `ESC n`, 72 dpi).
    ///   - paper: The sheet to print on, or `nil` for the length that the printer is set to.
    public static func encodeImageForImageWriterII(
        _ page: RasterPage,
        colorMode: Bool = false,
        pitch: ImageWriterPitch = .extended72,
        paper: PCLPaper? = nil
    ) -> Data {
        var out = Data()
        // ESC c (reset), horizontal pitch, ESC T 16 (16/144" = 8/72" = exact 8-pin band height),
        // ESC > (unidirectional graphics alignment for crisp vertical registration).
        out.append(contentsOf: [0x1B, 0x63])
        out.append(contentsOf: [0x1B, pitch.escapeCommandByte])
        out.append(contentsOf: [0x1B, 0x3E])
        out.append(imageWriterFormLength(paper))
        out.append(contentsOf: Array("\u{1B}T16".utf8))

        let width = page.width
        let height = page.height
        let passes: [ImageWriterRibbonColor] = colorMode ? [.yellow, .magenta, .cyan, .black] : [.black]

        var bandY = 0
        while bandY < height {
            for pass in passes {
                var columns = [UInt8](repeating: 0, count: width)
                var lastNonZero = -1

                for x in 0..<width {
                    var colByte: UInt8 = 0
                    for pin in 0..<8 {
                        let y = bandY + pin
                        guard y < height else { break }
                        let px = page.pixel(x: x, y: y)
                        if pixelFiresPin(px, forRibbon: pass, colorMode: colorMode) {
                            // ImageWriter II Tech Ref Ch. 5: Bit 0 (LSB) = top pin, Bit 7 (MSB) = bottom pin.
                            colByte |= UInt8(1 << pin)
                        }
                    }
                    columns[x] = colByte
                    if colByte != 0 {
                        lastNonZero = x
                    }
                }

                if lastNonZero >= 0 {
                    let trimmedCount = lastNonZero + 1
                    out.append(contentsOf: [0x1B, 0x4B, 0x30 + pass.rawValue]) // ESC K <color>
                    // Emit ESC G nnnn in chunks <= 9999 columns
                    var offset = 0
                    while offset < trimmedCount {
                        let chunkLen = min(9999, trimmedCount - offset)
                        out.append(0x1B)
                        out.append(0x47) // 'G'
                        out.append(contentsOf: formatFourDigits(chunkLen))
                        out.append(contentsOf: columns[offset..<(offset + chunkLen)])
                        offset += chunkLen
                    }
                    // Bare CR returns head to left margin for next color pass on the same band.
                    out.append(0x0D)
                }
            }
            // Advance paper by exactly 8 pins (16/144" = 8/72")
            out.append(0x0A)
            bandY += 8
        }

        // Restore black ribbon and eject page
        out.append(contentsOf: [0x1B, 0x4B, 0x30, 0x0C])
        return out
    }

    /// `ESC H nnnn`: how far a form feed goes, in 1/144 inch. Apple's driver sends it for the paper that the user chose
    /// (`docs/reverse-engineering/05-printers.md` §2.4). After a reset it is what the printer's switches say.
    private static func imageWriterFormLength(_ paper: PCLPaper?) -> Data {
        guard let paper else { return Data() }
        return Data([0x1B, 0x48]) + formatFourDigits(Int((paper.height * 144).rounded()))
    }

    // MARK: - Apple ImageWriter LQ (24-Pin 216 dpi Dot Matrix)

    /// Encode plain text for an Apple ImageWriter LQ (*Apple ImageWriter LQ Reference Manual*).
    public static func encodeTextForImageWriterLQ(
        _ text: String,
        pitch: ImageWriterPitch = .elite96,
        color: ImageWriterRibbonColor = .black
    ) -> Data {
        var out = Data()
        // ESC c (reset), ESC a 2 (Letter Quality mode), pitch, 6 lpi, ribbon color
        out.append(contentsOf: [0x1B, 0x63])
        out.append(contentsOf: [0x1B, 0x61, 0x32])
        out.append(contentsOf: [0x1B, pitch.escapeCommandByte])
        out.append(contentsOf: [0x1B, 0x41])
        out.append(contentsOf: [0x1B, 0x4B, 0x30 + color.rawValue])

        appendTextAndFormFeed(text, to: &out)
        return out
    }

    /// Encode an RGBA ``RasterPage`` into an Apple ImageWriter LQ 24-pin 216 dpi graphics stream
    /// (*Apple ImageWriter LQ Reference Manual*, Ch. 5).
    ///
    /// Emits `ESC T 16` (`16/144" = 24/216"` exact 24-pin band height) and `ESC C nnnn`
    /// followed by `nnnn * 3` bytes (Byte 0 = pins 0–7, Byte 1 = pins 8–15, Byte 2 = pins 16–23;
    /// LSB bit 0 = top pin of each 8-pin group).
    ///
    /// - Parameter paper: The sheet to print on, or `nil` for the length that the printer is set to.
    public static func encodeImageForImageWriterLQ(
        _ page: RasterPage,
        colorMode: Bool = false,
        paper: PCLPaper? = nil
    ) -> Data {
        var out = Data()
        // ESC c (reset), ESC > (unidirectional), ESC T 16 (16/144" = 24/216" band height)
        out.append(contentsOf: [0x1B, 0x63, 0x1B, 0x3E])
        out.append(imageWriterFormLength(paper))
        out.append(contentsOf: Array("\u{1B}T16".utf8))

        let width = page.width
        let height = page.height
        let passes: [ImageWriterRibbonColor] = colorMode ? [.yellow, .magenta, .cyan, .black] : [.black]

        var bandY = 0
        while bandY < height {
            for pass in passes {
                var colBytes = [UInt8](repeating: 0, count: width * 3)
                var lastNonZeroCol = -1

                for x in 0..<width {
                    var anyPin = false
                    for group in 0..<3 {
                        var sliceByte: UInt8 = 0
                        for pin in 0..<8 {
                            let y = bandY + group * 8 + pin
                            guard y < height else { break }
                            let px = page.pixel(x: x, y: y)
                            if pixelFiresPin(px, forRibbon: pass, colorMode: colorMode) {
                                // ImageWriter LQ: LSB bit 0 = top pin of each 8-pin vertical slice.
                                sliceByte |= UInt8(1 << pin)
                            }
                        }
                        colBytes[x * 3 + group] = sliceByte
                        if sliceByte != 0 {
                            anyPin = true
                        }
                    }
                    if anyPin {
                        lastNonZeroCol = x
                    }
                }

                if lastNonZeroCol >= 0 {
                    let trimmedCols = lastNonZeroCol + 1
                    out.append(contentsOf: [0x1B, 0x4B, 0x30 + pass.rawValue]) // ESC K <color>
                    var offsetCols = 0
                    while offsetCols < trimmedCols {
                        let chunkCols = min(9999, trimmedCols - offsetCols)
                        out.append(0x1B)
                        out.append(0x43) // 'C' (LQ 24-pin 3 bytes/column)
                        out.append(contentsOf: formatFourDigits(chunkCols))
                        let byteStart = offsetCols * 3
                        let byteEnd = (offsetCols + chunkCols) * 3
                        out.append(contentsOf: colBytes[byteStart..<byteEnd])
                        offsetCols += chunkCols
                    }
                    out.append(0x0D) // CR for next ribbon color pass
                }
            }
            out.append(0x0A) // LF advances 16/144" = 24/216"
            bandY += 24
        }

        out.append(contentsOf: [0x1B, 0x4B, 0x30, 0x0C])
        return out
    }

    // MARK: - HP DeskWriter PCL3

    /// Encode plain text as an HP PCL3 / DeskWriter job (`ESC E`, CR+LF text, `FF`, `ESC E`).
    public static func encodeTextForDeskWriter(_ text: String) -> Data {
        var out = Data()
        out.append(contentsOf: Array("\u{1B}E\u{1B}&l6D".utf8)) // Reset + 6 lpi
        appendTextAndFormFeed(text, to: &out)
        out.append(contentsOf: Array("\u{1B}E".utf8))
        return out
    }

    /// Encode an RGBA ``RasterPage`` into an HP PCL3 / DeskWriter raster stream
    /// (*HP PCL 5 Technical Reference Manual*, Ch. 15; *PCL 5 Color Tech Ref*, Ch. 4).
    ///
    /// Supports all four PCL3 compression modes (`.uncompressed`, `.rle`, `.tiffPackBits`,
    /// `.deltaRow`) and all Simple Color modes (`.monochrome`, `.cmy`, `.kcmy`, `.rgb`).
    ///
    /// - Parameter setup: Commands that go right after the reset, which would undo them if they came earlier.
    public static func encodeImageForDeskWriter(
        _ page: RasterPage,
        colorMode: PCL3ColorMode = .monochrome,
        compression: PCL3CompressionMode = .tiffPackBits,
        dpi: Int? = nil,
        setup: String = ""
    ) -> Data {
        let effectiveDPI = dpi ?? page.dpiX

        var out = Data()
        // ESC E (Reset), ESC * t <dpi> R, ESC * r <width> S, ESC * r <U> U, ESC * r 0 A, ESC * b <M> M
        out.append(contentsOf: Array("\u{1B}E\(setup)".utf8))
        out.append(contentsOf: Array("\u{1B}*t\(effectiveDPI)R".utf8))
        out.append(contentsOf: Array("\u{1B}*r\(page.width)S".utf8))
        out.append(contentsOf: Array("\u{1B}*r\(colorMode.rawValue)U".utf8))
        out.append(contentsOf: Array("\u{1B}*r0A".utf8))
        out.append(contentsOf: Array("\u{1B}*b\(compression.rawValue)M".utf8))

        appendRasterRows(of: page, colorMode: colorMode, compression: compression, to: &out)

        // End raster graphics (`ESC * r C`), eject page (`FF`), and reset (`ESC E`)
        out.append(contentsOf: Array("\u{1B}*rC\u{0C}\u{1B}E".utf8))
        return out
    }

    /// Appends every row of `page`, one `ESC * b` command for each ink.
    ///
    /// - Parameter doublesBlackWidth: Writes each black dot twice, for a printer set to 600 dpi across for black.
    private static func appendRasterRows(
        of page: RasterPage, colorMode: PCL3ColorMode, compression: PCL3CompressionMode,
        doublesBlackWidth: Bool = false, to out: inout Data
    ) {
        let rowByteCount = (page.width + 7) / 8
        let planeCount = colorMode.planeCount
        var seedRows = Array(repeating: [UInt8](repeating: 0, count: rowByteCount), count: planeCount)

        for y in 0..<page.height {
            // Build uncompressed bit-packed planes (MSB bit 7 = leftmost pixel)
            var planes = Array(repeating: [UInt8](repeating: 0, count: rowByteCount), count: planeCount)
            for x in 0..<page.width {
                let px = page.pixel(x: x, y: y)
                let byteIdx = x >> 3
                let mask: UInt8 = 0x80 >> (x & 7)
                switch colorMode {
                case .monochrome:
                    if pixelFiresPin(px, forRibbon: .black, colorMode: false) {
                        planes[0][byteIdx] |= mask
                    }
                case .cmy:
                    let (c, m, yInk, _) = separateCMYK(px, includeBlack: false)
                    if c { planes[0][byteIdx] |= mask }
                    if m { planes[1][byteIdx] |= mask }
                    if yInk { planes[2][byteIdx] |= mask }
                case .kcmy:
                    // HP PCL 5 Color Tech Ref Ch. 4 (`-4 U`): Plane 0 = K, Plane 1 = C, Plane 2 = M, Plane 3 = Y
                    let (c, m, yInk, k) = separateCMYK(px, includeBlack: true)
                    if k { planes[0][byteIdx] |= mask }
                    if c { planes[1][byteIdx] |= mask }
                    if m { planes[2][byteIdx] |= mask }
                    if yInk { planes[3][byteIdx] |= mask }
                case .rgb:
                    // HP PCL 5 Color Tech Ref Ch. 4 (`3 U`): Plane 0 = R, Plane 1 = G, Plane 2 = B
                    if px.r >= 128 { planes[0][byteIdx] |= mask }
                    if px.g >= 128 { planes[1][byteIdx] |= mask }
                    if px.b >= 128 { planes[2][byteIdx] |= mask }
                }
            }

            for planeIdx in 0..<planeCount {
                let isBlack = planeIdx == 0 && (colorMode == .monochrome || colorMode == .kcmy)
                let rawRow = doublesBlackWidth && isBlack ? planes[0].flatMap(doubledBits) : planes[planeIdx]
                let encoded: [UInt8]
                switch compression {
                case .uncompressed:
                    encoded = rawRow
                case .rle:
                    encoded = compressPCL3RLE(rawRow)
                case .tiffPackBits:
                    encoded = compressPCL3TIFFPackBits(rawRow)
                case .deltaRow:
                    encoded = compressPCL3DeltaRow(rawRow, seedRow: seedRows[planeIdx])
                case .compressedDeltaRow:
                    encoded = compressPCL3CompressedDeltaRow(rawRow, seedRow: seedRows[planeIdx])
                }
                seedRows[planeIdx] = rawRow

                let op: String = (planeIdx == planeCount - 1) ? "W" : "V"
                out.append(contentsOf: Array("\u{1B}*b\(encoded.count)\(op)".utf8))
                out.append(contentsOf: encoded)
            }
        }
    }

    /// The eight dots of `byte`, each written twice.
    private static func doubledBits(_ byte: UInt8) -> [UInt8] {
        var doubled: UInt16 = 0
        for bit in 0..<8 where byte & (1 << bit) != 0 { doubled |= 3 << (2 * bit) }
        return [UInt8(doubled >> 8), UInt8(doubled & 0xFF)]
    }

    /// Encode a ``RasterPage`` of 300 dpi for a Color StyleWriter 6500, which is a renamed HP DeskJet.
    ///
    /// It starts like a job of Apple's own driver (`CSW 6000 Series` 3.1.1, seen on Mac OS 8.1): `ESC %-12345X`,
    /// `@PJL ENTER LANGUAGE=PCL3GUI`, `ESC E`, `ESC & l 1 H` (feed from the tray). The rest is what a DeskJet 850C
    /// takes, a printer of the same series (foomatic's match for this printer is the DeskJet 800
    /// series): four planes, black first, at 300 dpi (`doc/reports.txt` of Martin Lottermoser's `pcl3` 3.3, in
    /// Ghostscript). `ESC & l 0 L` turns off the perforation skip and with it the top margin of half an inch
    /// (`pclgen.c`, same source).
    ///
    /// - Parameter paper: The sheet to print on, or `nil` for the size that the printer is set to.
    public static func encodeImageForColorStyleWriter6500(
        _ page: RasterPage, color: Bool, paper: PCLPaper? = nil
    ) -> Data {
        Data("\u{1B}%-12345X@PJL ENTER LANGUAGE=PCL3GUI\n".utf8)
            + encodeImageForDeskWriter(
                page, colorMode: color ? .kcmy : .monochrome, compression: .tiffPackBits, dpi: 300,
                setup: (paper.map { "\u{1B}&l\($0.rawValue)A" } ?? "") + "\u{1B}&l1H\u{1B}&l0L"
            )
            + Data("\u{1B}%-12345X".utf8)
    }

    /// Encode a ``RasterPage`` of 300 dpi for a Color StyleWriter 4100 or 4500, renamed HP DeskJets of the 600 series.
    ///
    /// The commands and their order are those of Apple's `CSW 4000 Series (AT)` B1-1.0.3, recorded on Mac OS 8.1 in
    /// normal quality on plain paper (`docs/reverse-engineering/05-printers.md` §3.5). Like Apple's driver, it sends
    /// four inks in color, black first, to both models. Black has 600 dots to the inch across, the others 300.
    ///
    /// - Parameter paper: The sheet to print on, or `nil` for the size that the printer is set to.
    public static func encodeImageForColorStyleWriter4500(
        _ page: RasterPage, color: Bool, paper: PCLPaper? = nil
    ) -> Data {
        func command(_ name: String, _ data: [UInt8]) -> Data { Data("\u{1B}\(name)\(data.count)W".utf8) + Data(data) }

        // The zeros fill up a raster row that an interrupted job may have left unfinished.
        var out = Data(count: 646)
        // What `ESC * o <n> W` sets is not known. Apple's driver sends the same bytes with every job.
        out.append(command("*o", [0x04, 0x0D, 0x00, 0x2F, 0x17]))
        out.append(Data("\u{1B}%-12345X@PJL ENTER LANGUAGE=PCLSLEEK\n\u{1B}E\u{1B}&l0L".utf8))
        out.append(command("*o", [0x04, 0x09, 0x00, 0x00, 0x00]))
        let paperSize = paper.map { "\u{1B}&l\($0.rawValue)A" } ?? ""
        // Feed from the tray, normal quality, paper type, paper size, load a sheet.
        out.append(Data("\u{1B}&l1H\u{1B}*o0M\u{1B}&l1M\(paperSize)\u{1B}&l-2H\u{1B}*b2B".utf8))
        out.append(command("*o", [0x04, 0x0C, 0x00, 0x00, 0x00]))
        out.append(Data("\u{1B}*o1D\u{1B}&l0E\u{1B}*p0Y".utf8))
        // Configure Raster Data, format 2: the number of inks, then dots per inch across and down and the levels of each.
        let black: [UInt8] = [0x02, 0x58, 0x01, 0x2C, 0x00, 0x02]
        let other: [UInt8] = [0x01, 0x2C, 0x01, 0x2C, 0x00, 0x02]
        out.append(command("*g", color ? [2, 4] + black + other + other + other : [2, 1] + black))
        out.append(Data("\u{1B}*p0X\u{1B}*r1A\u{1B}*b9M".utf8))
        appendRasterRows(
            of: page, colorMode: color ? .kcmy : .monochrome, compression: .compressedDeltaRow,
            doublesBlackWidth: true, to: &out
        )
        out.append(Data("\u{1B}*rbC\u{0C}\u{1B}&l1H\u{1B}E\u{1B}%-12345X".utf8))
        return out
    }

    /// The commands for a page that starts at the top edge of `paper`, or of the size that the printer is set to.
    ///
    /// `pcl3` sends them to every DeskJet (`pclgen.c`), and Apple's DeskWriter driver sends `ESC & l <n> A` too
    /// (`docs/reverse-engineering/05-printers.md` §3.2).
    public static func pageSetup(_ paper: PCLPaper?) -> String {
        (paper.map { "\u{1B}&l\($0.rawValue)A" } ?? "") + "\u{1B}&l0L\u{1B}*p0Y"
    }

    // MARK: - PCL3 Compression Encoders (HP PCL 5 Tech Ref Ch. 15)

    /// Compress a raster plane row using HP PCL3 Compression Method 1 (RLE: `[repeatCount, value]`).
    public static func compressPCL3RLE(_ row: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(row.count)
        var i = 0
        while i < row.count {
            let value = row[i]
            var run = 1
            while i + run < row.count && row[i + run] == value && run < 256 {
                run += 1
            }
            out.append(UInt8(run - 1))
            out.append(value)
            i += run
        }
        return out
    }

    /// Compress a raster plane row using HP PCL3 Compression Method 2 (TIFF Rev. 4.0 PackBits).
    public static func compressPCL3TIFFPackBits(_ row: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(row.count)
        var i = 0
        while i < row.count {
            // Check for a repeat run of length >= 2
            var run = 1
            while i + run < row.count && row[i + run] == row[i] && run < 128 {
                run += 1
            }
            if run >= 2 {
                // Control byte = 1 - run (signed -127..-1)
                let ctrl = Int8(1 - run)
                out.append(UInt8(bitPattern: ctrl))
                out.append(row[i])
                i += run
            } else {
                // Accumulate literal run up to 128 bytes until a repeat run of >= 3 starts
                let litStart = i
                var litLen = 0
                while i < row.count && litLen < 128 {
                    if i + 2 < row.count && row[i] == row[i + 1] && row[i] == row[i + 2] {
                        break
                    }
                    i += 1
                    litLen += 1
                }
                if litLen == 0 {
                    litLen = 1
                    i += 1
                }
                out.append(UInt8(litLen - 1))
                out.append(contentsOf: row[litStart..<(litStart + litLen)])
            }
        }
        return out
    }

    /// Compress a raster plane row using HP PCL3 Compression Method 3 (Delta Row Compression)
    /// relative to `seedRow` (*HP PCL 5 Tech Ref*, Ch. 15).
    ///
    /// Properly emits `offset == 31` continuation bytes when unchanged spans exceed 30 bytes.
    public static func compressPCL3DeltaRow(_ row: [UInt8], seedRow: [UInt8]) -> [UInt8] {
        let len = max(row.count, seedRow.count)
        var out: [UInt8] = []
        var cursor = 0

        func byteAt(_ arr: [UInt8], _ idx: Int) -> UInt8 {
            idx < arr.count ? arr[idx] : 0
        }

        while cursor < len {
            // Skip identical bytes between current row and seedRow
            var offset = 0
            while cursor + offset < len && byteAt(row, cursor + offset) == byteAt(seedRow, cursor + offset) {
                offset += 1
            }
            cursor += offset
            if cursor >= len {
                break
            }

            // Collect 1..8 contiguous differing bytes
            var replaceCount = 0
            while cursor + replaceCount < len
                && replaceCount < 8
                && byteAt(row, cursor + replaceCount) != byteAt(seedRow, cursor + replaceCount) {
                replaceCount += 1
            }

            // Encode command byte: bits 7..5 = (replaceCount - 1), bits 4..0 = min(offset, 31)
            let countBits = UInt8((replaceCount - 1) << 5)
            if offset < 31 {
                out.append(countBits | UInt8(offset))
            } else {
                out.append(countBits | 31)
                var rem = offset - 31
                while rem >= 255 {
                    out.append(255)
                    rem -= 255
                }
                out.append(UInt8(rem))
            }

            for k in 0..<replaceCount {
                out.append(byteAt(row, cursor + k))
            }
            cursor += replaceCount
        }
        return out
    }

    // MARK: - Color Separation & Formatting Helpers

    /// Decide whether a pixel fires the dot-matrix pin for the given `ribbon` pass.
    private static func pixelFiresPin(
        _ px: RasterColor,
        forRibbon ribbon: ImageWriterRibbonColor,
        colorMode: Bool
    ) -> Bool {
        guard px.a >= 128 else { return false }
        if !colorMode {
            // Perceptual luma threshold (< 160 -> print black dot)
            let luma = (Int(px.r) * 299 + Int(px.g) * 587 + Int(px.b) * 114) / 1000
            return luma < 160
        }
        let (c, m, y, k) = separateCMYK(px, includeBlack: true)
        switch ribbon {
        case .black: return k
        case .cyan: return c
        case .magenta: return m
        case .yellow: return y
        case .orange: return y && m
        case .green: return y && c
        case .purple: return m && c
        }
    }

    /// The inks that a pixel takes on an inkjet printer with four of them, or whether it is black enough to print
    /// with black only.
    static func inks(for pixel: RasterColor, color: Bool) -> (c: Bool, m: Bool, y: Bool, k: Bool) {
        guard color else { return (false, false, false, pixelFiresPin(pixel, forRibbon: .black, colorMode: false)) }
        guard pixel.a >= 128 else { return (false, false, false, false) }
        return separateCMYK(pixel, includeBlack: true)
    }

    /// Simple thresholded RGB -> CMY / CMYK ink separation for vintage 1-bit-per-plane printers.
    private static func separateCMYK(
        _ px: RasterColor,
        includeBlack: Bool
    ) -> (c: Bool, m: Bool, y: Bool, k: Bool) {
        let cVal = 255 - Int(px.r)
        let mVal = 255 - Int(px.g)
        let yVal = 255 - Int(px.b)

        if includeBlack {
            // Pure dark gray/black pixels print on the K plane rather than overprinting C+M+Y.
            let minInk = min(cVal, min(mVal, yVal))
            let maxInk = max(cVal, max(mVal, yVal))
            if minInk >= 140 && (maxInk - minInk) < 60 {
                return (false, false, false, true)
            }
        }
        return (cVal >= 110, mVal >= 110, yVal >= 110, false)
    }

    /// Format an integer `0...9999` as exactly 4 ASCII decimal digits (`"0000"`..`"9999"`).
    private static func formatFourDigits(_ value: Int) -> [UInt8] {
        let clamped = max(0, min(9999, value))
        return [
            0x30 + UInt8((clamped / 1000) % 10),
            0x30 + UInt8((clamped / 100) % 10),
            0x30 + UInt8((clamped / 10) % 10),
            0x30 + UInt8(clamped % 10),
        ]
    }

    /// Compress a raster row using HP PCL3 Compression Method 9 (Compressed Replacement Delta Row,
    /// `ESC * b 9 M`) relative to `seedRow`.
    private static func compressPCL3CompressedDeltaRow(_ row: [UInt8], seedRow: [UInt8]) -> [UInt8] {
        func seed(_ index: Int) -> UInt8 { index < seedRow.count ? seedRow[index] : 0 }
        /// How many equal bytes start at `index`.
        func run(at index: Int) -> Int {
            var end = index + 1
            while end < row.count && row[end] == row[index] { end += 1 }
            return end - index
        }
        /// The bytes after a command whose field of `limit` was too small for `value`.
        func rest(of value: Int, limit: Int) -> [UInt8] {
            guard value >= limit else { return [] }
            let rest = value - limit
            return [UInt8](repeating: 255, count: rest / 255) + [UInt8(rest % 255)]
        }

        var out: [UInt8] = []
        var end = 0
        while true {
            var start = end
            while start < row.count && row[start] == seed(start) { start += 1 }
            guard start < row.count else { return out }
            let offset = start - end
            let equal = run(at: start)
            if equal >= 3 {
                let count = equal - 2
                out.append(0x80 | UInt8(min(offset, 3) << 5) | UInt8(min(count, 31)))
                out += rest(of: offset, limit: 3) + rest(of: count, limit: 31) + [row[start]]
                end = start + equal
            } else {
                end = start + 1
                while end < row.count && row[end] != seed(end) && run(at: end) < 3 { end += 1 }
                let count = end - start - 1
                out.append(UInt8(min(offset, 15) << 3) | UInt8(min(count, 7)))
                out += rest(of: offset, limit: 15) + rest(of: count, limit: 7) + row[start..<end]
            }
        }
    }
}
