// ImageWriterDecoder.swift
// PAPProtocol
//
// Pure-Swift, WASI-safe state-machine decoder for Apple ImageWriter II (8-pin
// 72/80/96/120/136/144/160 dpi dot-matrix graphics, text pitches, 4-color CMYK
// ribbon) and Apple ImageWriter LQ (24-pin 216 dpi graphics, 4-color ribbon,
// and backward-compatible ImageWriter II commands).
//
// Specification references:
// - Apple ImageWriter II Technical Reference Manual (Addison-Wesley, 1986):
//   - Chapter 3 (Character Sets & Pitch): `ESC n` (9 cpi / 72 dpi), `ESC N` (10 cpi / 80 dpi),
//     `ESC E` (12 cpi / 96 dpi), `ESC q` (15 cpi / 120 dpi), `ESC Q` (17 cpi / 136 dpi),
//     `ESC p` (Proportional Pica / 144 dpi), `ESC P` (Proportional Elite / 160 dpi),
//     `SO` (0x0E) / `SI` (0x0F) double-width, `ESC !`/`ESC "` bold, `ESC X`/`ESC Y` underline.
//   - Chapter 4 (Color Ribbon): `ESC K 0..6` (0=Black, 1=Yellow, 2=Magenta, 3=Cyan,
//     4=Orange, 5=Green, 6=Purple).
//   - Chapter 5 (Graphics & Paper Motion): `ESC G nnnn` (nnnn 8-pin columns),
//     `ESC g nnn` (nnn*8 8-pin columns), `ESC S nnnn` (alternate graphics),
//     `ESC V nnnn c` (repeat column byte c nnnn times), LSB bit 0 = top pin / MSB bit 7 = bottom pin,
//     `ESC A` (6 lpi), `ESC B` (8 lpi), `ESC T nn` (nn/144" line feed), `ESC f` / `ESC r`
//     (forward/reverse line feed), `ESC <` / `ESC >` (bidirectional/unidirectional),
//     `ESC L nnn` (left margin), `ESC F nnnn` (dot position), `ESC c` (reset).
// - Apple ImageWriter LQ Reference Manual (Addison-Wesley, 1988, ISBN 0-201-17751-X) &
//   `LQ AppleTalk ImageWriter` v7.0.1 (`PDEF 5` `FUN_00000416`, `FUN_0000058c`, `FUN_00001820`):
//   - 27-pin printhead (24 active graphics pins at 216 x 216 dpi), NBP type `"LQ"`,
//     `ESC C nnnn` 3-byte-per-column (24-pin) literal graphics and `ESC U nnnn b0 b1 b2`
//     (`0x55`) 24-pin repeated-column graphics (emitted when a 3-byte column repeats >= 5 times)
//     where Byte 0 = pins 1–8, Byte 1 = pins 9–16, Byte 2 = pins 17–24 (LSB bit 0 = top pin of
//     each 8-pin slice), plus backward-compatible ImageWriter II commands and 4-color CMYK ribbon (`ESC K`).

public import Foundation

// MARK: - ImageWriter Model, Pitch, Ribbon & Options

/// Hardware model emulated by ``ImageWriterDecoder``.
public enum ImageWriterModel: String, Sendable, Equatable, Codable {
    /// Apple ImageWriter II (8-pin graphics rendered onto a 144×144 dpi canvas).
    case imageWriterII
    /// Apple ImageWriter LQ (24-pin 216 dpi graphics + ImageWriter II compatibility on a 216×216 dpi canvas).
    case imageWriterLQ

    /// Native canvas horizontal and vertical DPI used when rasterizing pages for this model.
    public var canvasDPI: Int {
        switch self {
        case .imageWriterII: return 144
        case .imageWriterLQ: return 216
        }
    }
}

/// ImageWriter II / LQ character pitch and paired horizontal graphics density
/// (*Apple ImageWriter II Technical Reference Manual*, Ch. 3 & Ch. 5).
///
/// On the ImageWriter family, text pitch escape commands simultaneously select the
/// horizontal dot pitch used by subsequent `ESC G` / `ESC g` / `ESC S` / `ESC V` commands.
public enum ImageWriterPitch: Sendable, Equatable {
    /// `ESC n`: Extended 9 cpi / 72 horizontal dpi.
    case extended72
    /// `ESC N`: Pica 10 cpi / 80 horizontal dpi (power-on default).
    case pica80
    /// `ESC E`: Elite 12 cpi / 96 horizontal dpi.
    case elite96
    /// `ESC q`: Semi-condensed 15 cpi / 120 horizontal dpi.
    case semiCondensed120
    /// `ESC Q`: Ultracondensed 17 cpi / 136 horizontal dpi.
    case ultraCondensed136
    /// `ESC p`: Proportional Pica / 144 horizontal dpi.
    case proportionalPica144
    /// `ESC P`: Proportional Elite / 160 horizontal dpi.
    case proportionalElite160
    /// ImageWriter LQ native 216 horizontal dpi high-density graphics mode.
    case lq216

    /// Horizontal graphics density in dots per inch.
    public var graphicsDPI: Double {
        switch self {
        case .extended72: return 72.0
        case .pica80: return 80.0
        case .elite96: return 96.0
        case .semiCondensed120: return 120.0
        case .ultraCondensed136: return 136.0
        case .proportionalPica144: return 144.0
        case .proportionalElite160: return 160.0
        case .lq216: return 216.0
        }
    }

    /// Nominal text advance in characters per inch.
    public var charactersPerInch: Double {
        switch self {
        case .extended72: return 9.0
        case .pica80: return 10.0
        case .elite96: return 12.0
        case .semiCondensed120: return 15.0
        case .ultraCondensed136: return 17.0
        case .proportionalPica144: return 10.0
        case .proportionalElite160: return 12.0
        case .lq216: return 12.0
        }
    }

    /// Escape sequence selector byte following `ESC` (0x1B) for this pitch.
    public var escapeCommandByte: UInt8 {
        switch self {
        case .extended72: return 0x6E // 'n'
        case .pica80: return 0x4E // 'N'
        case .elite96: return 0x45 // 'E'
        case .semiCondensed120: return 0x71 // 'q'
        case .ultraCondensed136: return 0x51 // 'Q'
        case .proportionalPica144: return 0x70 // 'p'
        case .proportionalElite160: return 0x50 // 'P'
        case .lq216: return 0x50 // 'P'
        }
    }
}

/// 4-color CMYK ribbon selection values for `ESC K n` (*Apple ImageWriter II Technical Reference Manual*, Ch. 4).
public enum ImageWriterRibbonColor: UInt8, Sendable, Equatable, CaseIterable {
    /// `ESC K 0`: Black ribbon band.
    case black = 0
    /// `ESC K 1`: Yellow ribbon band.
    case yellow = 1
    /// `ESC K 2`: Magenta ribbon band.
    case magenta = 2
    /// `ESC K 3`: Cyan ribbon band.
    case cyan = 3
    /// `ESC K 4`: Orange (two-pass Yellow + Magenta).
    case orange = 4
    /// `ESC K 5`: Green (two-pass Yellow + Cyan).
    case green = 5
    /// `ESC K 6`: Purple (two-pass Magenta + Cyan).
    case purple = 6

    /// Corresponding subtractive RGBA ink color for ``RasterPage/overprintDot(x:y:color:dotWidth:dotHeight:)``.
    public var rasterColor: RasterColor {
        switch self {
        case .black: return .black
        case .yellow: return .yellow
        case .magenta: return .magenta
        case .cyan: return .cyan
        case .orange: return .orange
        case .green: return .green
        case .purple: return .purple
        }
    }
}

/// Configuration options for ``ImageWriterDecoder``.
public struct ImageWriterDecoderOptions: Sendable, Equatable {
    /// Hardware model to emulate (`.imageWriterII` or `.imageWriterLQ`).
    public var model: ImageWriterModel
    /// Render authentic continuous-form green-bar tractor-feed paper behind printed output.
    public var greenBarPaper: Bool
    /// Physical page width in inches (default 8.5" US Letter; set e.g. 13.6" for wide-carriage LQ).
    public var pageWidthInches: Double
    /// Physical page height in inches (default 11.0" US Letter).
    public var pageHeightInches: Double
    /// Left printable origin offset in inches (default 0.25", or 0.45" when `greenBarPaper` is enabled).
    public var marginLeftInches: Double
    /// Top printable origin offset in inches (default 0.25").
    public var marginTopInches: Double

    /// Create ImageWriter decoder options.
    public init(
        model: ImageWriterModel = .imageWriterII,
        greenBarPaper: Bool = false,
        pageWidthInches: Double = 8.5,
        pageHeightInches: Double = 11.0,
        marginLeftInches: Double? = nil,
        marginTopInches: Double = 0.25
    ) {
        self.model = model
        self.greenBarPaper = greenBarPaper
        self.pageWidthInches = max(1.0, pageWidthInches)
        self.pageHeightInches = max(1.0, pageHeightInches)
        self.marginLeftInches = marginLeftInches ?? (greenBarPaper ? 0.48 : 0.25)
        self.marginTopInches = max(0.0, marginTopInches)
    }
}

/// Output produced by ``ImageWriterDecoder/decode(_:)``.
public struct ImageWriterDecodeResult: Equatable, Sendable {
    /// Rendered RGBA pages in document order.
    public let pages: [RasterPage]
    /// Extracted printable plain text encountered in the stream (useful for job titles/diagnostics).
    public let extractedText: String
    /// Total number of dot-matrix graphics columns decoded across all pages.
    public let graphicsColumnsDecoded: Int
    /// Whether any non-black ribbon color (`ESC K 1..6`) was used in the job.
    public let usedColorRibbon: Bool
    /// True when decoding stopped early because the job reached its ``RasterJobLimits``.
    public let isTruncated: Bool

    public init(
        pages: [RasterPage],
        extractedText: String,
        graphicsColumnsDecoded: Int,
        usedColorRibbon: Bool,
        isTruncated: Bool = false
    ) {
        self.isTruncated = isTruncated
        self.pages = pages
        self.extractedText = extractedText
        self.graphicsColumnsDecoded = graphicsColumnsDecoded
        self.usedColorRibbon = usedColorRibbon
    }
}

// MARK: - ImageWriter II & LQ State-Machine Decoder

/// Byte-oriented state-machine decoder for Apple ImageWriter II and ImageWriter LQ print streams.
///
/// Implements the ImageWriter escape command grammar directly as an explicit finite state machine
/// (zero regular expressions), handling text rendering, line spacing (`ESC A`/`B`/`T nn`),
/// forward/reverse paper motion (`ESC f`/`r`), bidirectional/unidirectional flags (`ESC <`/`>`),
/// 4-color CMYK ribbon selection (`ESC K 0..6`), 8-pin bit-image graphics (`ESC G`, `ESC g`,
/// `ESC S`, `ESC V`), and ImageWriter LQ 24-pin 216 dpi vertical column graphics (`ESC C` literal
/// and `ESC U` repeated columns per `LQ AppleTalk ImageWriter` v7.0.1 `PDEF 5` `FUN_00000416`).
public struct ImageWriterDecoder: Sendable {
    /// Decoder configuration options.
    public let options: ImageWriterDecoderOptions

    /// Create a decoder for the given ImageWriter options.
    public init(options: ImageWriterDecoderOptions = ImageWriterDecoderOptions()) {
        self.options = options
    }

    /// Explicit parser state for the byte-by-byte ImageWriter ESC state machine.
    private enum ParserState {
        case normal
        case escape
        /// Accumulating fixed-length ASCII decimal digits (leading spaces normalized to `'0'`).
        case readDigits(command: DigitCommand, expected: Int, buffer: [UInt8])
        /// Reading single parameter byte (e.g., `ESC K <color>`, `ESC a <quality>`, `ESC V` fill byte).
        case readSingleParam(command: SingleParamCommand)
        /// Consuming `remaining` raw 8-pin graphics column bytes (ImageWriter II `ESC G`/`g`/`S`).
        case read8PinGraphics(remaining: Int)
        /// Consuming `remaining` raw bytes for ImageWriter LQ 24-pin graphics (`ESC C`, 3 bytes per column).
        case read24PinGraphics(remaining: Int, columnBytes: [UInt8])
        /// Consuming the 3 vertical pin bytes (`b0 b1 b2`) for ImageWriter LQ 24-pin repeat (`ESC U nnnn b0 b1 b2`,
        /// `LQ AppleTalk ImageWriter` v7.0.1 `PDEF 5` `FUN_00000416`).
        case read24PinRepeatFillU(count: Int, columnBytes: [UInt8])
        /// Consuming fixed number of ignored parameter bytes (e.g., `ESC Z`/`ESC D` 2-byte DIP bitmasks).
        case skipBytes(remaining: Int)
    }

    private enum DigitCommand {
        case lineSpacingT       // ESC T nn (nn/144")
        case leftMarginL        // ESC L nnn (character columns)
        case dotPositionF       // ESC F nnnn (absolute dot X at current pitch DPI)
        case lqDotPositionH     // ESC h nnnn (LQ absolute 24-pin dot X at 216 dpi; PDEF_LQ_AT_5 @ 0x02e4)
        case formLengthH        // ESC H nnnn (form length)
        case graphicsG          // ESC G nnnn (nnnn bytes)
        case graphicsSmallG     // ESC g nnn (nnn * 8 bytes)
        case graphicsS          // ESC S nnnn (nnnn bytes)
        case repeatV            // ESC V nnnn c (repeat c nnnn times)
        case lqGraphicsC        // ESC C nnnn (nnnn 3-byte 24-pin columns on LQ)
        case lqRepeatU          // ESC U nnnn b0 b1 b2 (repeat 3-byte 24-pin column nnnn times on LQ)
    }

    private enum SingleParamCommand {
        case ribbonColorK       // ESC K 0..6
        case repeatFillByteV(count: Int)
        case printQualityA      // ESC a 0..2 (Draft / NLQ / LQ)
        case cutSheetFeederBin  // ESC @ n (LQ cut-sheet feeder bin 0..2; PDEF_LQ_AT_5 @ 0x2402)
    }

    /// Decode a complete ImageWriter II or ImageWriter LQ byte stream into rendered RGBA pages.
    ///
    /// Keeps every page in memory, within ``RasterJobLimits/collected``. Use
    /// ``decode(_:limits:onPage:)`` for long jobs.
    public func decode(_ data: Data) -> ImageWriterDecodeResult {
        var pages: [RasterPage] = []
        let result = decode(data, limits: .collected) { pages.append($0) }
        return ImageWriterDecodeResult(
            pages: pages,
            extractedText: result.extractedText,
            graphicsColumnsDecoded: result.graphicsColumnsDecoded,
            usedColorRibbon: result.usedColorRibbon,
            isTruncated: result.isTruncated
        )
    }

    /// Decode a byte stream page by page: `onPage` receives each ejected page in document order
    /// and the returned result has an empty `pages` array.
    ///
    /// Decoding stops when the job exceeds `limits` (`isTruncated`) or `onPage` throws.
    public func decode(
        _ data: Data,
        limits: RasterJobLimits,
        onPage: (RasterPage) throws -> Void
    ) rethrows -> ImageWriterDecodeResult {
        var interpreter = Interpreter(options: options, limits: limits)
        for byte in data {
            // Stop at the job's page or pixel limit instead of rendering without bound.
            if interpreter.budget.isExhausted { break }
            try interpreter.consume(byte, onPage)
        }
        try interpreter.finish(isEmptyJob: data.isEmpty, onPage)
        return interpreter.result
    }

    // MARK: - Interpreter

    /// The printer while it works through one job: paper, print head, type style and the unfinished escape sequence.
    private struct Interpreter {
        let options: ImageWriterDecoderOptions
        let dpi: Int
        let pageWidth: Int
        var pageHeight: Int
        let baseLeftX: Double
        let baseTopY: Double

        var budget: RasterJobBudget
        // Every page starts as a copy-on-write copy of this blank sheet, so a page that receives
        // no ink (a bare form feed) costs no pixel memory.
        var blankPage: RasterPage
        var currentPage: RasterPage

        // Printer mechanical & formatting state (ImageWriter II Tech Ref Ch. 3–5 defaults)
        var pitch: ImageWriterPitch = .pica80
        var ribbonColor: ImageWriterRibbonColor = .black
        var lineSpacingInches: Double = 1.0 / 6.0 // Default 6 lpi (24/144")
        var reverseFeed = false
        var doubleWidth = false
        var bold = false
        var underline = false
        var leftMarginCols = 0
        var cursorX: Double
        var cursorY: Double

        var extractedChars: [UInt8] = []
        var graphicsColumns = 0
        var usedColor = false
        var state: ParserState = .normal

        /// Whether the last line feed ejected a full page and nothing has moved or printed since.
        var pageEndedByItself = false
        /// Whether line feeds moved the paper over the edge of a sheet, but not yet to the first line of the next one.
        var isAboveFirstLine = false
        /// The length of the next sheets, if `ESC H` changed it in the middle of a sheet.
        var nextPageHeight: Int?

        init(options: ImageWriterDecoderOptions, limits: RasterJobLimits) {
            self.options = options
            dpi = options.model.canvasDPI
            pageWidth = max(16, Int((options.pageWidthInches * Double(dpi)).rounded()))
            pageHeight = max(16, Int((options.pageHeightInches * Double(dpi)).rounded()))
            baseLeftX = options.marginLeftInches * Double(dpi)
            baseTopY = options.marginTopInches * Double(dpi)
            budget = RasterJobBudget(limits: limits)
            blankPage = Self.makeBlankPage(options, width: pageWidth, height: pageHeight)
            currentPage = blankPage
            cursorX = baseLeftX
            cursorY = baseTopY
        }

        static func makeBlankPage(_ options: ImageWriterDecoderOptions, width: Int, height: Int) -> RasterPage {
            let dpi = options.model.canvasDPI
            var page = RasterPage(width: width, height: height, dpiX: dpi, dpiY: dpi)
            if options.greenBarPaper {
                page.applyGreenBarPaperBackground()
            }
            return page
        }

        /// What was decoded so far, without the pages.
        var result: ImageWriterDecodeResult {
            let text = String(decoding: extractedChars, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return ImageWriterDecodeResult(
                pages: [],
                extractedText: text,
                graphicsColumnsDecoded: graphicsColumns,
                usedColorRibbon: usedColor,
                isTruncated: budget.isExhausted
            )
        }

        // MARK: Paper

        func effectiveLeftMarginX() -> Double {
            baseLeftX + (Double(leftMarginCols) / pitch.charactersPerInch) * Double(dpi)
        }

        mutating func startNextPage() {
            if let height = nextPageHeight, height != pageHeight, budget.chargeWork(pageWidth * height) {
                pageHeight = height
                blankPage = Self.makeBlankPage(options, width: pageWidth, height: height)
            }
            nextPageHeight = nil
            currentPage = blankPage
        }

        mutating func commitPageAndAdvance(_ onPage: (RasterPage) throws -> Void) rethrows {
            pageEndedByItself = false
            isAboveFirstLine = false
            if budget.reservePage(width: pageWidth, height: pageHeight) {
                try onPage(currentPage)
            }
            startNextPage()
            cursorX = effectiveLeftMarginX()
            cursorY = baseTopY
        }

        /// Moves the paper by one line. Line feeds alone move it by whole sheets: 66 lines of 1/6 inch are 11 inches,
        /// so what is left of the distance at the edge of a sheet counts on the next one.
        mutating func performLineFeed(_ onPage: (RasterPage) throws -> Void) rethrows {
            pageEndedByItself = false
            let deltaY = lineSpacingInches * Double(dpi)
            if reverseFeed {
                cursorY = max(0.0, cursorY - deltaY)
            } else {
                cursorY += deltaY
                if cursorY >= Double(pageHeight) {
                    let remainder = cursorY - Double(pageHeight)
                    let column = cursorX
                    // A page of blank lines is not printed.
                    if currentPage.hasInk {
                        try commitPageAndAdvance(onPage)
                        cursorX = column
                        pageEndedByItself = true
                    } else {
                        startNextPage()
                    }
                    cursorY = remainder
                    isAboveFirstLine = true
                }
                // A hair of rounding must not make a line count as above the first one.
                if cursorY >= baseTopY - 0.5 { isAboveFirstLine = false }
            }
        }

        mutating func resetPrinterState() {
            pitch = .pica80
            ribbonColor = .black
            lineSpacingInches = 1.0 / 6.0
            reverseFeed = false
            doubleWidth = false
            bold = false
            underline = false
            leftMarginCols = 0
            cursorX = baseLeftX
        }

        /// Ejects the last page if it has ink, or if the job printed no page at all.
        mutating func finish(isEmptyJob: Bool, _ onPage: (RasterPage) throws -> Void) rethrows {
            if !budget.isExhausted, currentPage.hasInk || (budget.pageCount == 0 && !isEmptyJob) {
                try commitPageAndAdvance(onPage)
            }
        }

        // MARK: Graphics

        /// Canvas pixels from one 8-pin column to the next.
        func stepOf8Pins() -> Double { Double(dpi) / pitch.graphicsDPI }

        /// Canvas pixels from one 24-pin column to the next.
        func stepOf24Pins() -> Double {
            // In LQ 24-pin mode, horizontal step is native 216 dpi (1 canvas px) when pitch is LQ/Proportional,
            // or scaled by the active pitch density if explicitly selected.
            let effectiveDPI: Double = (options.model == .imageWriterLQ && pitch == .pica80)
                ? 216.0
                : max(pitch.graphicsDPI, options.model == .imageWriterLQ ? 216.0 : pitch.graphicsDPI)
            return Double(dpi) / effectiveDPI
        }

        /// Move right by `count` columns that print nothing.
        ///
        /// In one step, because a repeat command of six bytes stands for up to 9,999 columns. Positions far off the
        /// paper are all the same.
        mutating func skipColumns(_ count: Int, stepX: Double) {
            cursorX = min(cursorX + Double(count) * stepX, Double(pageWidth) * 64)
            graphicsColumns = min(graphicsColumns + count, Int(Int32.max) / 2)
        }

        /// Print `count` equal columns with `plot`, or only move if they have no dots. Those past the right edge of the
        /// paper print nothing either.
        mutating func repeatColumn(_ count: Int, stepX: Double, isBlank: Bool, plot: (inout Self) -> Void) {
            var remaining = count
            while !isBlank, remaining > 0, !budget.isExhausted, cursorX < Double(pageWidth) {
                plot(&self)
                remaining -= 1
            }
            skipColumns(remaining, stepX: stepX)
        }

        /// Plot one 8-pin vertical column byte (ImageWriter II / LQ compatibility mode).
        ///
        /// Per *Apple ImageWriter II Technical Reference Manual*, Ch. 5:
        /// - Bit 0 (LSB, mask `0x01`) = top-most graphics pin (row 0)
        /// - Bit 7 (MSB, mask `0x80`) = bottom-most graphics pin (row 7)
        /// Vertical pin pitch is 72 dpi (`dpi / 72` canvas rows per pin).
        mutating func plot8PinColumn(_ byte: UInt8) {
            let stepX = stepOf8Pins()
            let dotW = max(1, Int(stepX.rounded(.up)))
            let pinStepY = max(1, dpi / 72) // 2px on 144 dpi IW II canvas; 3px on 216 dpi LQ canvas
            let xInt = Int(cursorX.rounded())
            let yBase = Int(cursorY.rounded())

            // Columns past the right edge of the paper print nothing.
            if byte != 0, xInt < currentPage.width, budget.chargeWork(8 * dotW * pinStepY) {
                let ink = ribbonColor.rasterColor
                for pin in 0..<8 {
                    if (byte & (1 << pin)) != 0 {
                        currentPage.overprintDot(
                            x: xInt,
                            y: yBase + pin * pinStepY,
                            color: ink,
                            dotWidth: dotW,
                            dotHeight: pinStepY
                        )
                    }
                }
            }
            skipColumns(1, stepX: stepX)
        }

        /// Plot one 24-pin vertical column (3 bytes) for ImageWriter LQ 216 dpi graphics (`ESC C`).
        ///
        /// Per *Apple ImageWriter LQ Reference Manual*, Ch. 5:
        /// - Byte 0 = top 8 pins (pins 0–7), Byte 1 = middle 8 pins (pins 8–15), Byte 2 = bottom 8 pins (pins 16–23)
        /// - Within each byte, Bit 0 (LSB) = top pin of that 8-pin group, Bit 7 (MSB) = bottom pin.
        /// Vertical pin pitch is native 216 dpi (`dpi / 216` = 1 canvas row per pin on LQ).
        mutating func plot24PinColumn(b0: UInt8, b1: UInt8, b2: UInt8) {
            let stepX = stepOf24Pins()
            let dotW = max(1, Int(stepX.rounded(.up)))
            let pinStepY = max(1, dpi / 216) // 1px on 216 dpi LQ canvas
            let xInt = Int(cursorX.rounded())
            let yBase = Int(cursorY.rounded())
            let ink = ribbonColor.rasterColor

            let groupBytes: (UInt8, UInt8, UInt8) = xInt < currentPage.width && budget.chargeWork(24 * dotW * pinStepY)
                ? (b0, b1, b2) : (0, 0, 0)
            for (groupIdx, byte) in [(0, groupBytes.0), (1, groupBytes.1), (2, groupBytes.2)] {
                guard byte != 0 else { continue }
                let groupOffsetY = groupIdx * 8 * pinStepY
                for pin in 0..<8 {
                    if (byte & (1 << pin)) != 0 {
                        currentPage.overprintDot(
                            x: xInt,
                            y: yBase + groupOffsetY + pin * pinStepY,
                            color: ink,
                            dotWidth: dotW,
                            dotHeight: pinStepY
                        )
                    }
                }
            }
            skipColumns(1, stepX: stepX)
        }

        // MARK: Bytes

        /// Takes the next byte of the job.
        mutating func consume(_ byte: UInt8, _ onPage: (RasterPage) throws -> Void) rethrows {
            switch state {
            case .normal:
                try consumePlain(byte, onPage)

            case .escape:
                state = .normal
                executeEscape(byte)

            case .readDigits(let command, let expected, var digits):
                digits.append(byte)
                if digits.count < expected {
                    state = .readDigits(command: command, expected: expected, buffer: digits)
                } else {
                    state = .normal
                    execute(command, count: ImageWriterDecoder.parseASCIIDecimal(digits))
                }

            case .readSingleParam(let command):
                state = .normal
                execute(command, parameter: byte)

            case .read8PinGraphics(let remaining):
                plot8PinColumn(byte)
                if remaining > 1 {
                    state = .read8PinGraphics(remaining: remaining - 1)
                } else {
                    state = .normal
                }

            case .read24PinGraphics(let remaining, var colBytes):
                colBytes.append(byte)
                if colBytes.count == 3 {
                    plot24PinColumn(b0: colBytes[0], b1: colBytes[1], b2: colBytes[2])
                    colBytes.removeAll(keepingCapacity: true)
                }
                if remaining > 1 {
                    state = .read24PinGraphics(remaining: remaining - 1, columnBytes: colBytes)
                } else {
                    state = .normal
                }

            case .read24PinRepeatFillU(let count, var colBytes):
                // `LQ AppleTalk ImageWriter` v7.0.1 `PDEF 5` `FUN_00000416` (`0x0416..0x048e`):
                // Bytes arrive top-to-bottom: b0 = pins 0..7, b1 = pins 8..15, b2 = pins 16..23.
                colBytes.append(byte)
                if colBytes.count == 3 {
                    let (b0, b1, b2) = (colBytes[0], colBytes[1], colBytes[2])
                    repeatColumn(count, stepX: stepOf24Pins(), isBlank: b0 | b1 | b2 == 0) { $0.plot24PinColumn(b0: b0, b1: b1, b2: b2) }
                    state = .normal
                } else {
                    state = .read24PinRepeatFillU(count: count, columnBytes: colBytes)
                }

            case .skipBytes(let remaining):
                if remaining > 1 {
                    state = .skipBytes(remaining: remaining - 1)
                } else {
                    state = .normal
                }
            }
        }

        /// Takes a control character or a character to print.
        mutating func consumePlain(_ byte: UInt8, _ onPage: (RasterPage) throws -> Void) rethrows {
            switch byte {
            case 0x1B: // ESC
                state = .escape
            case 0x0D: // CR - return printhead to left margin without advancing paper
                cursorX = effectiveLeftMarginX()
                extractedChars.append(0x0A)
            case 0x0A: // LF - advance paper by current line spacing
                try performLineFeed(onPage)
            case 0x0C: // FF - eject current page
                if (isAboveFirstLine || pageEndedByItself) && !currentPage.hasInk {
                    // The text filled its page exactly, or up to the first line of the next one, and this ends the
                    // same page.
                    pageEndedByItself = false
                    isAboveFirstLine = false
                    cursorX = effectiveLeftMarginX()
                    cursorY = baseTopY
                } else {
                    try commitPageAndAdvance(onPage)
                }
                extractedChars.append(0x0A)
            case 0x08: // BS - backspace one character cell
                let charAdvance = (Double(dpi) / pitch.charactersPerInch) * (doubleWidth ? 2.0 : 1.0)
                cursorX = max(effectiveLeftMarginX(), cursorX - charAdvance)
            case 0x09: // HT - horizontal tab (every 8 character columns)
                let charAdvance = Double(dpi) / pitch.charactersPerInch
                let relCols = max(0, Int(((cursorX - effectiveLeftMarginX()) / charAdvance).rounded()))
                let nextTabCol = ((relCols / 8) + 1) * 8
                cursorX = effectiveLeftMarginX() + Double(nextTabCol) * charAdvance
            case 0x0E: // SO - double-width headline characters on
                doubleWidth = true
            case 0x0F: // SI - double-width characters off
                doubleWidth = false
            case 0x00, 0x07, 0x11, 0x13, 0x18: // NUL, BEL, XON, XOFF, CAN
                break
            default:
                if byte >= 0x20 {
                    try printCharacter(byte, onPage)
                }
            }
        }

        /// Draws one character at the print head, on the next line if it doesn't fit on this one.
        mutating func printCharacter(_ byte: UInt8, _ onPage: (RasterPage) throws -> Void) rethrows {
            let charAdvance = (Double(dpi) / pitch.charactersPerInch) * (doubleWidth ? 2.0 : 1.0)
            // Wrap to next line if character would extend past right margin
            if cursorX + charAdvance > Double(pageWidth) - baseLeftX {
                cursorX = effectiveLeftMarginX()
                try performLineFeed(onPage)
            }
            let scaleX = max(1, Int((charAdvance / 8.0).rounded()))
            let scaleY = max(1, dpi / 72) // 8x8 glyph -> ~1/9" tall (16px @ 144 dpi, 24px @ 216 dpi)
            currentPage.drawGlyph(
                byte: byte,
                originX: Int(cursorX.rounded()),
                originY: Int(cursorY.rounded()),
                scaleX: scaleX,
                scaleY: scaleY,
                color: ribbonColor.rasterColor,
                bold: bold,
                underline: underline
            )
            cursorX += charAdvance
            if byte <= 0x7E {
                extractedChars.append(byte)
            }
        }

        /// Runs the command that one letter after ESC stands for, or waits for its parameters.
        mutating func executeEscape(_ byte: UInt8) {
            switch byte {
            // Character pitch & graphics horizontal DPI (ImageWriter II Tech Ref Ch. 3 & Ch. 5)
            case 0x6E: pitch = .extended72              // ESC n (9 cpi / 72 dpi)
            case 0x4E: pitch = .pica80                  // ESC N (10 cpi / 80 dpi)
            case 0x45: pitch = .elite96                 // ESC E (12 cpi / 96 dpi)
            case 0x71: pitch = .semiCondensed120        // ESC q (15 cpi / 120 dpi)
            case 0x51: pitch = .ultraCondensed136       // ESC Q (17 cpi / 136 dpi)
            case 0x70: pitch = .proportionalPica144     // ESC p (Proportional Pica / 144 dpi)
            case 0x50: pitch = .proportionalElite160    // ESC P (Proportional Elite / 160 dpi)
            case 0x65: pitch = .pica80                  // ESC e (ImageWriter LQ 216 dpi native pitch; PDEF_LQ_AT_5 @ 0x2486)

            // Line spacing & paper motion (ImageWriter II Tech Ref Ch. 5; PDEF_LQ_AT_5 @ 0x219c / 0x2402)
            case 0x41: lineSpacingInches = 1.0 / 6.0    // ESC A (6 lpi = 24/144")
            case 0x42: lineSpacingInches = 1.0 / 8.0    // ESC B (8 lpi = 18/144")
            case 0x54: state = .readDigits(command: .lineSpacingT, expected: 2, buffer: []) // ESC T nn
            case 0x66: reverseFeed = false              // ESC f (forward line feed)
            case 0x72: reverseFeed = true               // ESC r (reverse line feed)
            case 0x3C, 0x3E: break                      // ESC < / ESC > (bidirectional / unidirectional)
            case 0x6F: break                            // ESC o (LQ paper-out sensor / form control; PDEF_LQ_AT_5 @ 0x219c)
            case 0x40: state = .readSingleParam(command: .cutSheetFeederBin) // ESC @ n (LQ sheet feeder bin)

            // Positioning & margins
            case 0x4C: state = .readDigits(command: .leftMarginL, expected: 3, buffer: [])    // ESC L nnn
            case 0x46: state = .readDigits(command: .dotPositionF, expected: 4, buffer: [])   // ESC F nnnn
            case 0x68: state = .readDigits(command: .lqDotPositionH, expected: 4, buffer: []) // ESC h nnnn (LQ 24-pin dot X)
            case 0x48: state = .readDigits(command: .formLengthH, expected: 4, buffer: [])    // ESC H nnnn

            // Text attributes
            case 0x21: bold = true                      // ESC ! (boldface on)
            case 0x22: bold = false                     // ESC " (boldface off)
            case 0x58: underline = true                 // ESC X (underline on)
            case 0x59: underline = false                // ESC Y (underline off)
            case 0x61: state = .readSingleParam(command: .printQualityA) // ESC a n (Draft/NLQ/LQ)
            case 0x78, 0x79, 0x7A: break                // ESC x/y/z (superscript/subscript)

            // 4-color CMYK ribbon selection (ImageWriter II Tech Ref Ch. 4)
            case 0x4B: state = .readSingleParam(command: .ribbonColorK) // ESC K 0..6

            // Bit-image graphics (ImageWriter II Ch. 5 & LQ Ch. 5 / PDEF 5 FUN_00000416)
            case 0x47: state = .readDigits(command: .graphicsG, expected: 4, buffer: [])      // ESC G nnnn
            case 0x67: state = .readDigits(command: .graphicsSmallG, expected: 3, buffer: []) // ESC g nnn
            case 0x53: state = .readDigits(command: .graphicsS, expected: 4, buffer: [])      // ESC S nnnn
            case 0x56: state = .readDigits(command: .repeatV, expected: 4, buffer: [])        // ESC V nnnn c
            case 0x43: state = .readDigits(command: .lqGraphicsC, expected: 4, buffer: [])    // ESC C nnnn (LQ 24-pin literal)
            case 0x55: state = .readDigits(command: .lqRepeatU, expected: 4, buffer: [])      // ESC U nnnn b0 b1 b2 (LQ 24-pin repeat)

            // Interactive device identification query (answered at PAP layer by PAPServer; ignored if in stream)
            case 0x3F: break                                                                  // ESC ? (LQ ID query)

            // Reset & DIP-switch parameter sequences
            case 0x63: resetPrinterState()              // ESC c (software reset)
            case 0x5A, 0x44: state = .skipBytes(remaining: 2) // ESC Z / ESC D (2-byte feature flags)
            default:
                break
            }
        }

        /// Runs a command whose decimal number has arrived.
        mutating func execute(_ command: DigitCommand, count: Int) {
            switch command {
            case .lineSpacingT:
                // ESC T nn: nn/144 inch vertical feed per line (ImageWriter II Tech Ref Ch. 5)
                lineSpacingInches = Double(count) / 144.0
            case .leftMarginL:
                leftMarginCols = count
                cursorX = max(cursorX, effectiveLeftMarginX())
            case .dotPositionF:
                // ESC F nnnn: absolute horizontal dot position from left margin at current pitch DPI
                let stepX = Double(dpi) / pitch.graphicsDPI
                cursorX = effectiveLeftMarginX() + Double(count) * stepX
            case .lqDotPositionH:
                // ESC h nnnn (`LQ AppleTalk ImageWriter` v7.0.1 `PDEF 5` @ `0x02e4`):
                // Absolute horizontal dot position from left margin in LQ 216 dpi columns.
                let stepX = Double(dpi) / 216.0
                cursorX = effectiveLeftMarginX() + Double(count) * stepX
            case .formLengthH:
                // ESC H nnnn: nnnn/144 inch from one sheet to the next. Apple's driver sends it for the paper
                // size that the user chose. Nothing shorter than 1 inch or longer than 22 inches is paper.
                if (144...3168).contains(count) {
                    nextPageHeight = Int((Double(count) / 144 * Double(dpi)).rounded())
                    if !currentPage.hasInk { startNextPage() }
                }
            case .graphicsG, .graphicsS:
                state = count > 0 ? .read8PinGraphics(remaining: count) : .normal
            case .graphicsSmallG:
                // ESC g nnn: nnn groups of 8 bytes = nnn * 8 horizontal dot columns
                let totalBytes = count * 8
                state = totalBytes > 0 ? .read8PinGraphics(remaining: totalBytes) : .normal
            case .repeatV:
                state = .readSingleParam(command: .repeatFillByteV(count: count))
            case .lqGraphicsC:
                // ESC C nnnn: ImageWriter LQ 24-pin graphics — nnnn columns * 3 bytes/column
                let totalBytes = count * 3
                state = totalBytes > 0 ? .read24PinGraphics(remaining: totalBytes, columnBytes: []) : .normal
            case .lqRepeatU:
                // ESC U nnnn b0 b1 b2 (`LQ AppleTalk ImageWriter` v7.0.1 `PDEF 5` `FUN_00000416`):
                // Always consume the 3 vertical pin bytes even if count == 0 to keep parser synchronized.
                state = .read24PinRepeatFillU(count: count, columnBytes: [])
            }
        }

        /// Runs a command whose one-byte parameter has arrived.
        mutating func execute(_ command: SingleParamCommand, parameter byte: UInt8) {
            switch command {
            case .ribbonColorK:
                // Accept ASCII '0'..'6' (0x30..0x36) or raw numeric 0..6
                let rawVal: UInt8 = (byte >= 0x30 && byte <= 0x36) ? (byte - 0x30) : byte
                if let parsedColor = ImageWriterRibbonColor(rawValue: rawVal) {
                    ribbonColor = parsedColor
                    if parsedColor != .black {
                        usedColor = true
                    }
                }
            case .repeatFillByteV(let count):
                repeatColumn(count, stepX: stepOf8Pins(), isBlank: byte == 0) { $0.plot8PinColumn(byte) }
            case .printQualityA:
                // ESC a 0 (Draft), ESC a 1 (NLQ/Correspondence), ESC a 2 (LQ)
                break
            case .cutSheetFeederBin:
                // ESC @ 0..2 (`LQ AppleTalk ImageWriter` v7.0.1 `PDEF 5` @ `0x2402`)
                break
            }
        }
    }

    /// Parse ImageWriter fixed-width ASCII decimal digits where leading spaces (`0x20`)
    /// are normalized to `'0'` (`0x30`) per *Apple ImageWriter II Technical Reference Manual*, Ch. 5.
    private static func parseASCIIDecimal(_ bytes: [UInt8]) -> Int {
        var value = 0
        for b in bytes {
            if b >= 0x30 && b <= 0x39 {
                value = value * 10 + Int(b - 0x30)
            } else if b == 0x20 {
                value *= 10
            }
        }
        return value
    }
}
