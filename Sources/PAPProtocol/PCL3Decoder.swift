// PCL3Decoder.swift
// PAPProtocol
//
// Pure-Swift, WASI-safe state-machine decoder for HP PCL3 / HP DeskWriter print
// streams received over AppleTalk PAP (NBP type `"DeskWriter"`).
//
// Specification references:
// - HP PCL 5 Printer Language Technical Reference Manual (HP Part No. 5961-0509) &
//   HP DeskJet / DeskWriter PCL 3 Developer's Guide:
//   - Chapter 2 (Escape Sequence Grammar): two-character sequences (`ESC E`, `ESC =`,
//     `ESC 9`) and parameterized combined sequences (`ESC <param> <group> [<val><lower>]* <val><upper>`).
//   - Chapter 4 (Job Control & Page Setup): `ESC E` (reset), `ESC & l <n> A` (page size:
//     2=Letter, 3=Legal, 26=A4), `ESC & l <n> O` (orientation), `ESC & l <n> D` (lpi),
//     `ESC & l 0 H` / `FF` (0x0C) page eject.
//   - Chapter 6 (Cursor Positioning): `ESC * p <n> X/Y` (dots), `ESC & a <n> H/V` (decipoints).
//   - Chapter 15 (Raster Graphics & Compression):
//     - `ESC * t <dpi> R` (75, 100, 150, 300, 600 dpi raster resolution)
//     - `ESC * r <width> S` (source raster width), `ESC * r <0|1> A` (start raster at margin / CAP)
//     - `ESC * r B` / `ESC * r C` (end raster graphics)
//     - `ESC * b <m> M` (compression: 0=Unencoded, 1=RLE, 2=TIFF PackBits, 3=Delta Row)
//     - `ESC * b <n> X` / combined `<n> x` (horizontal raster X-offset in dots from raster left margin;
//       verified in `DW 3.1 (AppleTalk)` `CODE 8170` `FUN_00000270` `0x0270..0x0380`)
//     - `ESC * b <n> V` (transfer plane), `ESC * b <n> W` (transfer final plane & advance row)
//     - `ESC * b <n> Y` (vertical Y offset in raster rows, zeros seed rows)
//   - HP PCL 5 Color Technical Reference Manual, Chapter 4 (Simple Color):
//     - `ESC * r 1 U` (1-plane monochrome Black)
//     - `ESC * r 3 U` (3-plane Device RGB: R, G, B)
//     - `ESC * r -3 U` (3-plane Device CMY: C, M, Y)
//     - `ESC * r -4 U` (4-plane Device KCMY: K, C, M, Y — Black plane first).

public import Foundation

// MARK: - PCL3 Enums, Options & Decode Result

/// HP PCL3 raster compression methods selected via `ESC * b <m> M`
/// (*HP PCL 5 Printer Language Technical Reference Manual*, Ch. 15).
public enum PCL3CompressionMode: Int, Sendable, Equatable, CaseIterable {
    /// Mode 0 (`ESC * b 0 M`): Unencoded raw raster bytes (MSB = leftmost pixel).
    case uncompressed = 0
    /// Mode 1 (`ESC * b 1 M`): Run-Length Encoding (`[repeatCount, byte]` pairs, `count + 1` copies).
    case rle = 1
    /// Mode 2 (`ESC * b 2 M`): TIFF Rev. 4.0 PackBits (`0..127` literal run, `-127..-1` repeat run, `-128` no-op).
    case tiffPackBits = 2
    /// Mode 3 (`ESC * b 3 M`): Delta Row compression relative to per-plane seed row.
    case deltaRow = 3
    /// Mode 9 (`ESC * b 9 M`): Compressed Replacement Delta Row (HP DeskJet / DeskWriter
    /// PCL 3 Developer's Guide; verified live on `DW 3.1 (AppleTalk)` `CODE 8170`).
    case compressedDeltaRow = 9
}

/// HP PCL3 Simple Color plane configuration selected via `ESC * r <n> U`
/// (*HP PCL 5 Color Technical Reference Manual*, Ch. 4).
public enum PCL3ColorMode: Int, Sendable, Equatable {
    /// `ESC * r 1 U`: 1-plane monochrome (Black ink).
    case monochrome = 1
    /// `ESC * r 3 U`: 3-plane Device RGB (Plane 0 = Red, Plane 1 = Green, Plane 2 = Blue).
    case rgb = 3
    /// `ESC * r -3 U`: 3-plane Device CMY (Plane 0 = Cyan, Plane 1 = Magenta, Plane 2 = Yellow).
    case cmy = -3
    /// `ESC * r -4 U`: 4-plane Device KCMY (Plane 0 = Black, Plane 1 = Cyan, Plane 2 = Magenta, Plane 3 = Yellow).
    case kcmy = -4

    /// Number of raster planes transmitted per scanline row.
    public var planeCount: Int {
        switch self {
        case .monochrome: return 1
        case .rgb, .cmy: return 3
        case .kcmy: return 4
        }
    }
}

/// Configuration options for ``PCL3Decoder``.
public struct PCL3DecoderOptions: Sendable, Equatable {
    /// Default raster DPI if the print stream omits `ESC * t <dpi> R` (DeskWriter default: 300 dpi).
    public var defaultDPI: Int
    /// Default physical page width in inches (8.5" US Letter).
    public var pageWidthInches: Double
    /// Default physical page height in inches (11.0" US Letter).
    public var pageHeightInches: Double
    /// Left logical margin in inches for text and `ESC * r 0 A` raster graphics (default 0.25").
    public var marginLeftInches: Double
    /// Top logical margin in inches (default 0.25").
    public var marginTopInches: Double

    /// Create PCL3 decoder options.
    public init(
        defaultDPI: Int = 300,
        pageWidthInches: Double = 8.5,
        pageHeightInches: Double = 11.0,
        marginLeftInches: Double = 0.25,
        marginTopInches: Double = 0.25
    ) {
        self.defaultDPI = max(75, defaultDPI)
        self.pageWidthInches = max(1.0, pageWidthInches)
        self.pageHeightInches = max(1.0, pageHeightInches)
        self.marginLeftInches = max(0.0, marginLeftInches)
        self.marginTopInches = max(0.0, marginTopInches)
    }
}

/// Output produced by ``PCL3Decoder/decode(_:)``.
public struct PCL3DecodeResult: Equatable, Sendable {
    /// Rendered RGBA pages in document order.
    public let pages: [RasterPage]
    /// Extracted plain text printed outside raster mode.
    public let extractedText: String
    /// Total raster rows decoded across all pages.
    public let rasterRowsDecoded: Int
    /// Last active raster resolution in DPI.
    public let resolutionDPI: Int
    /// Last active color mode (`1 U`, `3 U`, `-3 U`, or `-4 U`).
    public let colorMode: PCL3ColorMode
    /// True when decoding stopped early because the job reached its ``RasterJobLimits``.
    public let isTruncated: Bool

    public init(
        pages: [RasterPage],
        extractedText: String,
        rasterRowsDecoded: Int,
        resolutionDPI: Int,
        colorMode: PCL3ColorMode,
        isTruncated: Bool = false
    ) {
        self.isTruncated = isTruncated
        self.pages = pages
        self.extractedText = extractedText
        self.rasterRowsDecoded = rasterRowsDecoded
        self.resolutionDPI = resolutionDPI
        self.colorMode = colorMode
    }
}

// MARK: - HP PCL3 / DeskWriter State-Machine Decoder

/// Byte-oriented state-machine decoder for HP PCL3 / DeskWriter print jobs.
///
/// Supports two-character and combined parameterized PCL escape sequences (no regexes),
/// all four PCL3 raster compression methods (`0` Unencoded, `1` RLE, `2` TIFF PackBits,
/// `3` Delta Row with `offset == 31` continuation bytes), Simple Color planes (`1 U`, `3 U`,
/// `-3 U` CMY, `-4 U` KCMY), cursor positioning, page geometry, and plain-text rendering.
public struct PCL3Decoder: Sendable {
    /// Decoder options.
    public let options: PCL3DecoderOptions

    /// Create a PCL3 decoder with the given options.
    public init(options: PCL3DecoderOptions = PCL3DecoderOptions()) {
        self.options = options
    }

    /// Where the decoder is inside an escape sequence.
    private enum ParserState {
        case normal
        case escape
        /// Saw `ESC <paramChar>` (0x21..0x2F), awaiting `<groupChar>` (0x60..0x7E).
        case paramGroup(paramChar: UInt8)
        /// Inside `ESC <paramChar> <groupChar>`, accumulating optional sign + digits + terminator.
        case paramValue(paramChar: UInt8, groupChar: UInt8, valueBytes: [UInt8])
        /// Consuming an HP DeskWriter AppleTalk job/document header comment (`ESC , c A ... \r`,
        /// verified in `DW 3.1 (AppleTalk)` `PDEF 100` `entry_0`) until `0x0D`.
        case commentUntilCR
        /// Reading `remaining` binary raster bytes following `ESC * b <n> V` or `ESC * b <n> W`
        /// into the decoder's `rasterBuffer`.
        case rasterPayload(
            remaining: Int,
            isFinalPlane: Bool,
            continueGroup: (paramChar: UInt8, groupChar: UInt8)?
        )
        /// Reading the `remaining` data bytes of any other `W` command, such as `ESC * g <n> W`.
        case commandData(paramChar: UInt8, groupChar: UInt8, remaining: Int)
        /// After `ESC % -`, the universal exit: PJL commands until the line that enters a language.
        case jobLanguage
    }

    /// Decode a complete HP PCL3 / DeskWriter byte stream into rendered RGBA pages.
    ///
    /// Keeps every page in memory, within ``RasterJobLimits/collected``. Use
    /// ``decode(_:limits:onPage:)`` for long jobs.
    public func decode(_ data: Data) -> PCL3DecodeResult {
        var pages: [RasterPage] = []
        let result = decode(data, limits: .collected) { pages.append($0) }
        return PCL3DecodeResult(
            pages: pages,
            extractedText: result.extractedText,
            rasterRowsDecoded: result.rasterRowsDecoded,
            resolutionDPI: result.resolutionDPI,
            colorMode: result.colorMode,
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
    ) rethrows -> PCL3DecodeResult {
        var interpreter = Interpreter(options: options, limits: limits)
        for byte in data {
            // Stop at the job's page or pixel limit instead of rendering without bound.
            if interpreter.truncated { break }
            try interpreter.consume(byte, onPage)
        }
        try interpreter.finish(isEmptyJob: data.isEmpty, onPage)
        return interpreter.result
    }

    // MARK: - Interpreter

    /// The printer while it works through one job: paper, cursor, raster settings and the unfinished escape sequence.
    private struct Interpreter {
        let options: PCL3DecoderOptions

        // Paper
        var pageWidthInches: Double
        var pageHeightInches: Double
        var landscape = false
        var dpi: Int

        var budget: RasterJobBudget
        // `committedPages` counts ejected pages; `budget` counts allocated ones. A page's pixels
        // are allocated by its first mark, so neither form feeds nor repeated page-setup
        // escapes (`ESC * t`, `ESC & l`) allocate anything.
        var committedPages = 0
        var geometry: (width: Int, height: Int, dpi: Int)
        var currentPage: RasterPage?
        /// Last page ejected without ink, shared copy-on-write by further empty pages.
        var blankSheet: RasterPage?
        /// True when a page would exceed `limits`; the main loop then stops.
        var truncated = false

        // PCL3 Graphics & Cursor State
        var colorMode: PCL3ColorMode = .monochrome
        var compressionMode: PCL3CompressionMode = .uncompressed
        var inRasterMode = false
        var rasterWidthPixels: Int? = nil
        var rasterLeftX: Int
        /// Horizontal raster X-offset in dots set via `ESC * b <n> X` (or combined lowercase `<n> x`;
        /// `DW 3.1 (AppleTalk)` `CODE 8170` `FUN_00000270`). Applied relative to `rasterLeftX`.
        var rasterXOffset = 0
        var cursorX: Int
        var cursorY: Int
        var linesPerInch: Double = 6.0

        // Per-plane state for multi-plane color rows (`ESC * b <n> V` ... `ESC * b <n> W`)
        var currentPlaneIndex = 0
        var planeBuffers: [[UInt8]] = Array(repeating: [], count: 4)
        var seedRows: [[UInt8]] = Array(repeating: [], count: 4)

        /// Bytes of the raster plane being received (kept outside `state`, because appending to an
        /// array still referenced by an enum payload copies it for every byte).
        var rasterBuffer: [UInt8] = []

        var extractedChars: [UInt8] = []
        var rasterRowsDecoded = 0
        /// Whether each black dot was sent twice, as 600 dots to the inch across on a page of 300.
        var blackIsDoubled = false
        var state: ParserState = .normal

        /// Whether the last line feed ejected a full page and nothing has moved or printed since.
        var pageEndedByItself = false

        init(options: PCL3DecoderOptions, limits: RasterJobLimits) {
            self.options = options
            pageWidthInches = options.pageWidthInches
            pageHeightInches = options.pageHeightInches
            dpi = options.defaultDPI
            budget = RasterJobBudget(limits: limits)
            cursorX = Int((options.marginLeftInches * Double(dpi)).rounded())
            cursorY = Int((options.marginTopInches * Double(dpi)).rounded())
            rasterLeftX = cursorX
            geometry = (0, 0, 0)
            geometry = pageGeometry()
        }

        /// What was decoded so far, without the pages.
        var result: PCL3DecodeResult {
            let text = String(decoding: extractedChars, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return PCL3DecodeResult(
                pages: [],
                extractedText: text,
                rasterRowsDecoded: rasterRowsDecoded,
                resolutionDPI: dpi,
                colorMode: colorMode,
                isTruncated: truncated
            )
        }

        // MARK: Page

        /// Pixel size of a page with the current paper, orientation and resolution.
        func pageGeometry() -> (width: Int, height: Int, dpi: Int) {
            let effW = landscape ? pageHeightInches : pageWidthInches
            let effH = landscape ? pageWidthInches : pageHeightInches
            return (
                max(16, Int((effW * Double(dpi)).rounded())),
                max(16, Int((effH * Double(dpi)).rounded())),
                dpi
            )
        }

        /// White page for the current geometry.
        func makeBlankSheet() -> RasterPage {
            if let blankSheet, blankSheet.width == geometry.width, blankSheet.height == geometry.height,
               blankSheet.dpiX == geometry.dpi {
                return blankSheet
            }
            return RasterPage(
                width: geometry.width, height: geometry.height, dpiX: geometry.dpi, dpiY: geometry.dpi
            )
        }

        /// Allocate the current page before drawing. Returns `false` at the job limit.
        mutating func beginMarking() -> Bool {
            if currentPage != nil { return true }
            guard budget.reservePage(width: geometry.width, height: geometry.height) else {
                truncated = true
                return false
            }
            currentPage = makeBlankSheet()
            return true
        }

        /// Count drawing work. Returns `false` when the job has done too much or was cancelled.
        mutating func charge(_ amount: Int) -> Bool {
            guard budget.chargeWork(amount) else {
                truncated = true
                return false
            }
            return true
        }

        /// Whether the current page carries ink.
        func pageHasInk() -> Bool {
            currentPage?.hasInk ?? false
        }

        mutating func resetSeedRows() {
            seedRows = Array(repeating: [], count: 4)
        }

        mutating func resetPlaneBuffers() {
            currentPlaneIndex = 0
            planeBuffers = Array(repeating: [], count: 4)
        }

        /// Hands the current page over, if the job may still have one, and starts the next at the top left.
        mutating func commitPage(_ onPage: (RasterPage) throws -> Void) rethrows {
            pageEndedByItself = false
            if beginMarking(), let page = currentPage {
                committedPages += 1
                currentPage = nil
                blankSheet = page.hasInk ? nil : page
                try onPage(page)
            }
            geometry = pageGeometry()
            cursorX = Int((options.marginLeftInches * Double(dpi)).rounded())
            cursorY = Int((options.marginTopInches * Double(dpi)).rounded())
            rasterLeftX = cursorX
            rasterXOffset = 0
            resetSeedRows()
            resetPlaneBuffers()
        }

        /// Moves down one line, or to the next page when this one is full.
        mutating func lineFeed(_ onPage: (RasterPage) throws -> Void) rethrows {
            pageEndedByItself = false
            cursorY = clampAddNonNegative(cursorY, max(1, Int((Double(dpi) / linesPerInch).rounded())))
            let top = Int((options.marginTopInches * Double(dpi)).rounded())
            if cursorY >= geometry.height - top && pageHasInk() {
                try commitPage(onPage)
                pageEndedByItself = true
            } else if cursorY >= geometry.height {
                // A page of blank lines is not printed, but the text after it starts at the top again.
                cursorY = top
            }
        }

        mutating func reconfigureBlankPageIfEmpty() {
            if !pageHasInk() {
                currentPage = nil
                geometry = pageGeometry()
                cursorX = Int((options.marginLeftInches * Double(dpi)).rounded())
                cursorY = Int((options.marginTopInches * Double(dpi)).rounded())
                rasterLeftX = cursorX
                rasterXOffset = 0
            }
        }

        mutating func resetPrinter(_ onPage: (RasterPage) throws -> Void) rethrows {
            if pageHasInk() {
                try commitPage(onPage)
            }
            colorMode = .monochrome
            blackIsDoubled = false
            compressionMode = .uncompressed
            inRasterMode = false
            rasterWidthPixels = nil
            rasterXOffset = 0
            linesPerInch = 6.0
            landscape = false
            resetSeedRows()
            resetPlaneBuffers()
            reconfigureBlankPageIfEmpty()
        }

        /// Ejects the last page if it has ink, or if the job printed no page at all.
        mutating func finish(isEmptyJob: Bool, _ onPage: (RasterPage) throws -> Void) rethrows {
            if !truncated, pageHasInk() || (committedPages == 0 && !isEmptyJob) {
                try commitPage(onPage)
            }
        }

        // MARK: Bytes

        /// Takes the next byte of the job.
        mutating func consume(_ byte: UInt8, _ onPage: (RasterPage) throws -> Void) rethrows {
            switch state {
            case .normal:
                try consumePlain(byte, onPage)

            case .escape:
                try consumeAfterEscape(byte, onPage)

            case .paramGroup(let paramChar):
                if paramChar == 0x25 && byte == 0x2D { // ESC % -12345X
                    state = .jobLanguage
                } else if byte >= 0x60 && byte <= 0x7E {
                    state = .paramValue(paramChar: paramChar, groupChar: byte, valueBytes: [])
                } else if byte >= 0x40 && byte <= 0x5E {
                    // Two-byte parameterized command with no group char (e.g. `ESC ( 0U` symbol set)
                    state = .normal
                } else {
                    state = .normal
                }

            case .paramValue(let paramChar, let groupChar, var valueBytes):
                let isNumericChar = (byte >= 0x30 && byte <= 0x39)
                    || byte == 0x2B || byte == 0x2D || byte == 0x2E // '+', '-', '.'
                if isNumericChar {
                    // Cap numeric parameter length so wire input cannot overflow Double or allocate unboundedly.
                    if valueBytes.count < PCL3Decoder.maxParamValueBytes {
                        valueBytes.append(byte)
                    }
                    state = .paramValue(paramChar: paramChar, groupChar: groupChar, valueBytes: valueBytes)
                } else if (byte >= 0x40 && byte <= 0x5E) || (byte >= 0x60 && byte <= 0x7E) {
                    state = try executeParameterized(
                        paramChar: paramChar,
                        groupChar: groupChar,
                        rawValueBytes: valueBytes,
                        terminator: byte,
                        onPage
                    )
                } else {
                    // Unexpected byte aborts malformed escape cleanly
                    state = .normal
                }

            case .commentUntilCR:
                if byte == 0x0D || byte == 0x0A {
                    state = .normal
                }

            case .jobLanguage:
                if byte == 0x1B {
                    state = .escape
                } else if byte == 0x0A {
                    state = .normal
                }

            case .commandData(let paramChar, let groupChar, let remaining):
                if rasterBuffer.count < PCL3Decoder.maxDeltaRowBytes { rasterBuffer.append(byte) }
                if remaining > 1 {
                    state = .commandData(paramChar: paramChar, groupChar: groupChar, remaining: remaining - 1)
                } else {
                    if (paramChar, groupChar) == (0x2A, 0x67) { configureRaster(rasterBuffer) }
                    state = .normal
                }

            case .rasterPayload(let remaining, let isFinalPlane, let continueGroup):
                // A plane longer than the widest supported row carries no visible pixels.
                if rasterBuffer.count < PCL3Decoder.maxDeltaRowBytes {
                    rasterBuffer.append(byte)
                }
                if remaining > 1 {
                    state = .rasterPayload(
                        remaining: remaining - 1,
                        isFinalPlane: isFinalPlane,
                        continueGroup: continueGroup
                    )
                } else {
                    ingestRasterPlane(rasterBuffer, isFinalPlane: isFinalPlane)
                    if let cg = continueGroup {
                        state = .paramValue(paramChar: cg.paramChar, groupChar: cg.groupChar, valueBytes: [])
                    } else {
                        state = .normal
                    }
                }
            }
        }

        /// Takes a control character or a character to print.
        mutating func consumePlain(_ byte: UInt8, _ onPage: (RasterPage) throws -> Void) rethrows {
            switch byte {
            case 0x1B: // ESC
                state = .escape
            case 0x0D: // CR
                cursorX = Int((options.marginLeftInches * Double(dpi)).rounded())
                extractedChars.append(0x0A)
            case 0x0A: // LF
                try lineFeed(onPage)
            case 0x0C: // FF (Form Feed / page eject)
                if pageEndedByItself && !pageHasInk() {
                    // The text filled its page exactly, and this ends the same page.
                    pageEndedByItself = false
                    cursorX = Int((options.marginLeftInches * Double(dpi)).rounded())
                    cursorY = Int((options.marginTopInches * Double(dpi)).rounded())
                } else if pageHasInk() || committedPages > 0 {
                    try commitPage(onPage)
                }
                extractedChars.append(0x0A)
            case 0x09: // HT (8-column tab)
                let charAdvance = max(8, dpi / 10)
                let leftX = Int((options.marginLeftInches * Double(dpi)).rounded())
                let col = max(0, (cursorX - leftX) / charAdvance)
                let nextTabDelta = ((col / 8) + 1) * 8 * charAdvance
                cursorX = clampAddNonNegative(leftX, nextTabDelta)
            case 0x00, 0x07, 0x08:
                break
            default:
                if byte >= 0x20 && !inRasterMode {
                    try printCharacter(byte, onPage)
                }
            }
        }

        /// Draws one character at the cursor, on the next line if it doesn't fit on this one.
        mutating func printCharacter(_ byte: UInt8, _ onPage: (RasterPage) throws -> Void) rethrows {
            let charAdvance = max(8, dpi / 10) // 10 cpi Courier fallback
            let leftX = Int((options.marginLeftInches * Double(dpi)).rounded())
            if clampAddNonNegative(cursorX, charAdvance) > geometry.width - leftX {
                cursorX = leftX
                try lineFeed(onPage)
            }
            let scaleX = max(1, charAdvance / 8)
            let scaleY = max(1, dpi / 72)
            // A space deposits no ink, so it must not allocate a page.
            if byte != 0x20 && beginMarking() {
                currentPage!.drawGlyph(
                    byte: byte,
                    originX: cursorX,
                    originY: cursorY,
                    scaleX: scaleX,
                    scaleY: scaleY,
                    color: .black
                )
            }
            cursorX = clampAddNonNegative(cursorX, charAdvance)
            if byte <= 0x7E {
                extractedChars.append(byte)
            }
        }

        /// Takes the byte after ESC: a whole two-character command, or the start of a longer one.
        mutating func consumeAfterEscape(_ byte: UInt8, _ onPage: (RasterPage) throws -> Void) rethrows {
            if byte >= 0x21 && byte <= 0x2F {
                // Parameterized sequence introducer ('*', '&', '(', ')', etc.)
                state = .paramGroup(paramChar: byte)
            } else {
                // Two-character escape sequence (HP PCL 5 Tech Ref Ch. 2)
                state = .normal
                switch byte {
                case 0x45: // ESC E (Printer Reset)
                    try resetPrinter(onPage)
                case 0x3D: // ESC = (Half-Line Feed)
                    cursorY += max(1, Int((Double(dpi) / (linesPerInch * 2.0)).rounded()))
                default:
                    break
                }
            }
        }

        // MARK: Parameterized commands

        /// Execute one parameterized PCL subcommand and return the next parser state.
        mutating func executeParameterized(
            paramChar: UInt8,
            groupChar: UInt8,
            rawValueBytes: [UInt8],
            terminator: UInt8,
            _ onPage: (RasterPage) throws -> Void
        ) rethrows -> ParserState {
            let isCombined = (terminator >= 0x60 && terminator <= 0x7E)
            let cmd = isCombined ? (terminator - 0x20) : terminator // uppercase command byte
            let nextDefault: ParserState = isCombined
                ? .paramValue(paramChar: paramChar, groupChar: groupChar, valueBytes: [])
                : .normal

            let parsed = PCL3Decoder.parsePCLNumber(rawValueBytes)
            let value = Parameter(exact: parsed.value, dots: safeBoundedInt(parsed.value), isRelative: parsed.isRelative)

            switch (paramChar, groupChar) {
            case (0x2A, 0x74), (0x2A, 0x72): // ESC * t, ESC * r
                setUpRaster(groupChar: groupChar, cmd: cmd, value: value.dots)
            case (0x2A, 0x62): // ESC * b
                if let byteCount = executeRasterData(cmd: cmd, value: value) {
                    return .rasterPayload(
                        remaining: byteCount,
                        isFinalPlane: cmd == 0x57,
                        continueGroup: isCombined ? (paramChar, groupChar) : nil
                    )
                }
            case (0x2A, 0x70), (0x26, 0x61): // ESC * p, ESC & a
                moveCursor(groupChar: groupChar, cmd: cmd, value: value)
            case (0x26, 0x6C): // ESC & l
                try setUpPage(cmd: cmd, value: value.dots, onPage)
            // --- HP DeskWriter AppleTalk Spooler Comment: ESC , c A <text> \r ---
            // Verified in `DW 3.1 (AppleTalk)` `PDEF 100` `entry_0` (`0x1b2c6341`): emits
            // `ESC , c A " JOB <user>\r"` and `ESC , c A " DOCUMENT <title>\r"` before `ESC E`.
            case (0x2C, 0x63) where cmd == 0x41: // , c A
                return .commentUntilCR
            case (_, _) where terminator == 0x57 && value.dots > 0: // the data of a command that isn't known here
                rasterBuffer.removeAll(keepingCapacity: true)
                return .commandData(paramChar: paramChar, groupChar: groupChar, remaining: value.dots)
            default:
                break
            }
            return nextDefault
        }

        /// The number in front of a command letter.
        struct Parameter {
            let exact: Double
            /// The same number as a bounded whole number.
            let dots: Int
            /// Whether it has a sign, which makes a position relative to the current one.
            let isRelative: Bool
        }

        /// Configure Raster Data (`ESC * g <n> W`), which DeskJets of the 600 series and later take.
        ///
        /// Format 2 has one byte for the format, one for the number of inks, and for each ink two bytes each for the
        /// dots to the inch across, down, and the levels of a dot. As sent by Apple's `CSW 4000 Series (AT)`
        /// (`docs/reverse-engineering/05-printers.md` §3.5).
        mutating func configureRaster(_ data: [UInt8]) {
            guard data.count >= 8, data[0] == 2, data[1] == 1 || data[1] == 4, data.count >= 2 + 6 * Int(data[1]) else { return }
            func number(at index: Int) -> Int { Int(data[index]) << 8 | Int(data[index + 1]) }
            let across = number(at: 2), down = number(at: 4)
            // Setting the resolution again would put the cursor back at the top margin.
            if down != dpi { setUpRaster(groupChar: 0x74, cmd: 0x52, value: down) }
            setUpRaster(groupChar: 0x72, cmd: 0x55, value: data[1] == 4 ? -4 : 1)
            blackIsDoubled = across == 2 * down
        }

        /// Raster resolution (`ESC * t`) and raster graphics setup (`ESC * r`).
        mutating func setUpRaster(groupChar: UInt8, cmd: UInt8, value: Int) {
            switch (groupChar, cmd) {
            case (0x74, 0x52): // * t R
                // 600 is the highest resolution of these printers. More would only make a few bytes ask for a huge page.
                if value >= 50 && value <= 600 {
                    dpi = value
                    blackIsDoubled = false
                    reconfigureBlankPageIfEmpty()
                }

            case (0x72, 0x53): // * r <width> S (Source Raster Width)
                rasterWidthPixels = value > 0 ? min(value, PCL3Decoder.maxRasterWidthPixels) : nil

            case (0x72, 0x55): // * r <n> U (Simple Color: 1, 3, -3, -4)
                if let parsedColor = PCL3ColorMode(rawValue: value) {
                    colorMode = parsedColor
                    resetSeedRows()
                    resetPlaneBuffers()
                }

            case (0x72, 0x41): // * r <0|1> A (Start Raster Graphics)
                inRasterMode = true
                // 0 = left logical page margin; 1 = Current Active Position (CAP)
                rasterLeftX = (value == 1) ? cursorX : Int((options.marginLeftInches * Double(dpi)).rounded())
                rasterXOffset = 0
                resetSeedRows()
                resetPlaneBuffers()

            case (0x72, 0x42): // * r B (End Raster Graphics)
                inRasterMode = false
                rasterXOffset = 0
                resetPlaneBuffers()

            case (0x72, 0x43): // * r C (End Raster Graphics + reset compression to 0)
                inRasterMode = false
                compressionMode = .uncompressed
                rasterXOffset = 0
                resetSeedRows()
                resetPlaneBuffers()

            default:
                break
            }
        }

        /// Raster data (`ESC * b`). Returns how many bytes of a plane follow, if the command announces any.
        mutating func executeRasterData(cmd: UInt8, value: Parameter) -> Int? {
            switch cmd {
            case 0x4D: // * b <m> M (Set Compression Method 0..3)
                if let mode = PCL3CompressionMode(rawValue: value.dots) {
                    compressionMode = mode
                }

            case 0x58: // * b <n> X / combined `<n> x` (Horizontal Raster X-Offset in dots)
                // Verified in `DW 3.1 (AppleTalk)` `CODE 8170` `FUN_00000270` (`0x0270..0x0380`):
                // emits `<n> x` (0x78) inside combined `*b` raster blocks to indent bands horizontally
                // and `0 x` when returning to the raster left margin.
                rasterXOffset = value.isRelative ? clampAddNonNegative(rasterXOffset, value.dots) : min(PCL3Decoder.maxCoordinate, max(0, value.dots))

            case 0x59: // * b <n> Y (Vertical Y Offset in raster rows)
                if value.dots > 0 {
                    cursorY = clampAddNonNegative(cursorY, value.dots)
                }
                // HP PCL 5 Tech Ref Ch. 15: Y-offset clears seed rows to all zeros.
                resetSeedRows()

            case 0x56, 0x57: // * b <n> V (plane) / * b <n> W (final plane/row)
                let byteCount = max(0, value.dots)
                if byteCount == 0 {
                    ingestRasterPlane([], isFinalPlane: cmd == 0x57)
                    return nil
                }
                rasterBuffer.removeAll(keepingCapacity: true)
                return byteCount

            default:
                break
            }
            return nil
        }

        /// Cursor positions in dots at the current resolution (`ESC * p`) and in decipoints of 1/720 inch (`ESC & a`).
        mutating func moveCursor(groupChar: UInt8, cmd: UInt8, value: Parameter) {
            let isDecipoints = groupChar == 0x61
            let dots = isDecipoints ? safeBoundedInt(value.exact * Double(dpi) / 720.0) : value.dots
            switch (groupChar, cmd) {
            case (0x70, 0x58), (0x61, 0x48): // * p X, & a H
                cursorX = moved(cursorX, by: dots, isRelative: value.isRelative)
            case (0x70, 0x59), (0x61, 0x56): // * p Y, & a V
                cursorY = moved(cursorY, by: dots, isRelative: value.isRelative)
            default:
                break
            }
        }

        func moved(_ position: Int, by dots: Int, isRelative: Bool) -> Int {
            isRelative ? clampAddNonNegative(position, dots) : min(PCL3Decoder.maxCoordinate, max(0, dots))
        }

        /// Page setup (`ESC & l`).
        mutating func setUpPage(cmd: UInt8, value: Int, _ onPage: (RasterPage) throws -> Void) rethrows {
            switch cmd {
            case 0x41: // & l <n> A (Page Size)
                switch value {
                case 2: // US Letter (8.5 x 11")
                    pageWidthInches = 8.5; pageHeightInches = 11.0
                case 3: // US Legal (8.5 x 14")
                    pageWidthInches = 8.5; pageHeightInches = 14.0
                case 26: // ISO A4 (8.27 x 11.69")
                    pageWidthInches = 8.27; pageHeightInches = 11.69
                default:
                    break
                }
                reconfigureBlankPageIfEmpty()

            case 0x4F: // & l <n> O (Orientation: 0=Portrait, 1=Landscape)
                landscape = (value == 1 || value == 3)
                reconfigureBlankPageIfEmpty()

            case 0x44: // & l <n> D (Lines per inch)
                if value > 0 && value <= 48 {
                    linesPerInch = Double(value)
                }

            case 0x48: // & l 0 H (Eject page)
                if value == 0 && pageHasInk() {
                    try commitPage(onPage)
                }

            default:
                break
            }
        }

        // MARK: Raster planes

        /// Decompress one incoming raster plane payload according to `compressionMode`,
        /// store it in `planeBuffers[planeIdx]` and `seedRows[planeIdx]`, and flush if `isFinalPlane`.
        mutating func ingestRasterPlane(_ rawPayload: [UInt8], isFinalPlane: Bool) {
            if !inRasterMode {
                // Tolerate drivers that omit `ESC * r A` before sending `ESC * b W`
                inRasterMode = true
                rasterLeftX = Int((options.marginLeftInches * Double(dpi)).rounded())
            }
            let planeIdx = min(currentPlaneIndex, max(0, colorMode.planeCount - 1))
            let decoded: [UInt8]
            switch compressionMode {
            case .uncompressed:
                decoded = rawPayload
            case .rle:
                decoded = PCL3Decoder.decompressRLE(rawPayload)
            case .tiffPackBits:
                decoded = PCL3Decoder.decompressTIFFPackBits(rawPayload)
            case .deltaRow:
                decoded = PCL3Decoder.decompressDeltaRow(rawPayload, seedRow: seedRows[planeIdx])
            case .compressedDeltaRow:
                decoded = PCL3Decoder.decompressCompressedDeltaRow(rawPayload, seedRow: seedRows[planeIdx])
            }
            // Delta rows (methods 3 and 9) copy the whole previous row for as little as one byte of input.
            guard charge(decoded.count) else { return }
            planeBuffers[planeIdx] = blackIsDoubled && planeIdx == 0 ? PCL3Decoder.halvedWidth(decoded) : decoded
            seedRows[planeIdx] = decoded

            if isFinalPlane || currentPlaneIndex + 1 >= colorMode.planeCount {
                flushRasterRow()
            } else {
                currentPlaneIndex += 1
            }
        }

        /// Composite accumulated color plane byte arrays onto `currentPage` at
        /// `(rasterLeftX + rasterXOffset, cursorY)` and advance `cursorY` by 1 raster row.
        mutating func flushRasterRow() {
            let maxBytesInPlanes = planeBuffers.prefix(colorMode.planeCount).map(\.count).max() ?? 0
            // Bound pixel iteration by actual decoded plane data so a huge `ESC * r <n> S`
            // combined with a 1-byte plane cannot hang or overflow `xOrigin + px`.
            let maxPixelsInPlanes = min(PCL3Decoder.maxRasterWidthPixels, maxBytesInPlanes * 8)
            let pixelWidth = min(rasterWidthPixels ?? maxPixelsInPlanes, maxPixelsInPlanes)
            let xOrigin = clampAddNonNegative(rasterLeftX, rasterXOffset)
            let y = cursorY

            // Pixels past the right edge print nothing, so they cost nothing either.
            let visibleWidth = min(pixelWidth, max(0, geometry.width - xOrigin))
            if y >= 0 && y < geometry.height && visibleWidth > 0 && beginMarking() && charge(visibleWidth) {
                drawRasterRow(x: xOrigin, y: y, width: visibleWidth)
            }

            cursorY = clampAddNonNegative(cursorY, 1)
            rasterRowsDecoded += 1
            resetPlaneBuffers()
        }

        /// Draws the received planes as one row of `width` pixels on the current page.
        mutating func drawRasterRow(x xOrigin: Int, y: Int, width visibleWidth: Int) {
            switch colorMode {
            case .monochrome:
                let kPlane = planeBuffers[0]
                for px in 0..<visibleWidth {
                    let byteIdx = px >> 3
                    guard byteIdx < kPlane.count else { break }
                    // PCL raster bit order: MSB (bit 7) = leftmost pixel in each byte.
                    if (kPlane[byteIdx] & (0x80 >> (px & 7))) != 0 {
                        currentPage!.overprintDot(x: xOrigin + px, y: y, color: .black)
                    }
                }

            case .cmy:
                // HP PCL 5 Color Tech Ref Ch. 4 (`-3 U`): Plane 0 = C, Plane 1 = M, Plane 2 = Y
                let cPlane = planeBuffers[0]
                let mPlane = planeBuffers[1]
                let yPlane = planeBuffers[2]
                for px in 0..<visibleWidth {
                    let byteIdx = px >> 3
                    let mask: UInt8 = 0x80 >> (px & 7)
                    let hasC = byteIdx < cPlane.count && (cPlane[byteIdx] & mask) != 0
                    let hasM = byteIdx < mPlane.count && (mPlane[byteIdx] & mask) != 0
                    let hasY = byteIdx < yPlane.count && (yPlane[byteIdx] & mask) != 0
                    if hasC { currentPage!.overprintDot(x: xOrigin + px, y: y, color: .cyan) }
                    if hasM { currentPage!.overprintDot(x: xOrigin + px, y: y, color: .magenta) }
                    if hasY { currentPage!.overprintDot(x: xOrigin + px, y: y, color: .yellow) }
                }

            case .kcmy:
                // HP PCL 5 Color Tech Ref Ch. 4 (`-4 U`): Plane 0 = K, Plane 1 = C, Plane 2 = M, Plane 3 = Y
                let kPlane = planeBuffers[0]
                let cPlane = planeBuffers[1]
                let mPlane = planeBuffers[2]
                let yPlane = planeBuffers[3]
                for px in 0..<visibleWidth {
                    let byteIdx = px >> 3
                    let mask: UInt8 = 0x80 >> (px & 7)
                    let hasK = byteIdx < kPlane.count && (kPlane[byteIdx] & mask) != 0
                    let hasC = byteIdx < cPlane.count && (cPlane[byteIdx] & mask) != 0
                    let hasM = byteIdx < mPlane.count && (mPlane[byteIdx] & mask) != 0
                    let hasY = byteIdx < yPlane.count && (yPlane[byteIdx] & mask) != 0
                    if hasK { currentPage!.overprintDot(x: xOrigin + px, y: y, color: .black) }
                    if hasC { currentPage!.overprintDot(x: xOrigin + px, y: y, color: .cyan) }
                    if hasM { currentPage!.overprintDot(x: xOrigin + px, y: y, color: .magenta) }
                    if hasY { currentPage!.overprintDot(x: xOrigin + px, y: y, color: .yellow) }
                }

            case .rgb:
                // HP PCL 5 Color Tech Ref Ch. 4 (`3 U`): Plane 0 = R, Plane 1 = G, Plane 2 = B
                let rPlane = planeBuffers[0]
                let gPlane = planeBuffers[1]
                let bPlane = planeBuffers[2]
                for px in 0..<visibleWidth {
                    let byteIdx = px >> 3
                    let mask: UInt8 = 0x80 >> (px & 7)
                    let rOn = byteIdx < rPlane.count && (rPlane[byteIdx] & mask) != 0
                    let gOn = byteIdx < gPlane.count && (gPlane[byteIdx] & mask) != 0
                    let bOn = byteIdx < bPlane.count && (bPlane[byteIdx] & mask) != 0
                    let col = RasterColor(r: rOn ? 255 : 0, g: gOn ? 255 : 0, b: bOn ? 255 : 0)
                    // Only mark ink when pixel is non-white (or still write direct RGB color)
                    currentPage!.setPixel(x: xOrigin + px, y: y, color: col, markInk: col != .white)
                }
            }
        }

        // MARK: Numbers from the job

        /// Safely add a wire-controlled delta to a non-negative coordinate without trapping on `Int` overflow.
        func clampAddNonNegative(_ base: Int, _ delta: Int) -> Int {
            let (sum, overflow) = base.addingReportingOverflow(delta)
            if overflow {
                return delta >= 0 ? PCL3Decoder.maxCoordinate : 0
            }
            return min(PCL3Decoder.maxCoordinate, max(0, sum))
        }

        /// Convert a wire-controlled `Double` to a safely bounded `Int` without trapping on
        /// `±inf`, `NaN`, or out-of-range magnitudes (`Int(Double)` traps in Swift).
        func safeBoundedInt(_ value: Double) -> Int {
            guard value.isFinite else { return 0 }
            let rounded = value.rounded()
            let limit = Double(PCL3Decoder.maxCoordinate)
            if rounded >= limit { return PCL3Decoder.maxCoordinate }
            if rounded <= -limit { return -PCL3Decoder.maxCoordinate }
            return Int(rounded)
        }
    }

    /// A row with half as many dots, each black if one of the two was.
    private static func halvedWidth(_ row: [UInt8]) -> [UInt8] {
        stride(from: 0, to: row.count, by: 2).map { index in
            let pair = UInt16(row[index]) << 8 | (index + 1 < row.count ? UInt16(row[index + 1]) : 0)
            return (0..<8).reduce(0) { pair & (3 << (2 * $1)) != 0 ? $0 | 1 << $1 : $0 }
        }
    }

    // MARK: - PCL3 Compression Decoders (HP PCL 5 Tech Ref Ch. 15)

    /// Decompress HP PCL3 Compression Method 1 (Run-Length Encoding, `ESC * b 1 M`).
    ///
    /// Wire format: consecutive `(repeatCount, value)` byte pairs where `value` is emitted
    /// `Int(repeatCount) + 1` times (1..256 copies per pair).
    public static func decompressRLE(_ input: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(input.count * 2)
        var i = 0
        while i + 1 < input.count {
            let count = Int(input[i]) + 1
            let value = input[i + 1]
            out.append(contentsOf: repeatElement(value, count: count))
            i += 2
        }
        return out
    }

    /// Decompress HP PCL3 Compression Method 2 (TIFF Rev. 4.0 PackBits, `ESC * b 2 M`).
    ///
    /// Wire format: signed control byte `n`:
    /// - `0...127`: copy the next `n + 1` literal bytes verbatim.
    /// - `-127...-1`: repeat the next single byte `1 - n` times (2..128 copies).
    /// - `-128` (`0x80`): no-op.
    public static func decompressTIFFPackBits(_ input: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(input.count * 2)
        var i = 0
        while i < input.count {
            let control = Int8(bitPattern: input[i])
            i += 1
            if control >= 0 {
                let literalCount = Int(control) + 1
                let end = min(input.count, i + literalCount)
                out.append(contentsOf: input[i..<end])
                i = end
            } else if control != -128 {
                let repeatCount = 1 - Int(control)
                if i < input.count {
                    let value = input[i]
                    i += 1
                    out.append(contentsOf: repeatElement(value, count: repeatCount))
                }
            }
        }
        return out
    }

    /// Decompress HP PCL3 Compression Method 3 (Delta Row Compression, `ESC * b 3 M`).
    ///
    /// Applies delta commands against `seedRow` (*HP PCL 5 Tech Ref*, Ch. 15):
    /// - Empty payload returns `seedRow` unchanged.
    /// - Each command byte encodes:
    ///   - Bits 7–5: `replaceCount = ((cmd >> 5) & 0x07) + 1` (1..8 replacement bytes).
    ///   - Bits 4–0: `offset = cmd & 0x1F` (0..31 bytes to skip from current cursor).
    ///   - If `offset == 31`, read subsequent continuation bytes and add each to `offset`,
    ///     continuing while the continuation byte equals `255`.
    /// - Writes the `replaceCount` replacement bytes starting at `cursor + offset`, extending
    ///   with `0x00` if past the current length of `seedRow`.
    public static func decompressDeltaRow(_ input: [UInt8], seedRow: [UInt8]) -> [UInt8] {
        if input.isEmpty {
            return seedRow
        }
        var row = seedRow
        var cursor = 0
        var i = 0

        while i < input.count {
            let cmd = input[i]
            i += 1
            let replaceCount = Int((cmd >> 5) & 0x07) + 1
            var offset = Int(cmd & 0x1F)

            // Offset == 31 signals extended continuation offset bytes (sum until byte < 255).
            if offset == 31 {
                while i < input.count {
                    let ext = Int(input[i])
                    i += 1
                    offset += ext
                    if ext < 255 {
                        break
                    }
                }
            }

            cursor += offset
            let neededLength = cursor + replaceCount
            guard cursor >= 0, neededLength <= Self.maxDeltaRowBytes else {
                break
            }
            if row.count < neededLength {
                row.append(contentsOf: repeatElement(0, count: neededLength - row.count))
            }
            for k in 0..<replaceCount {
                guard i < input.count else { break }
                row[cursor + k] = input[i]
                i += 1
            }
            cursor += replaceCount
        }
        return row
    }

    /// Decompress HP PCL3 Compression Method 9 (Compressed Replacement Delta Row, `ESC * b 9 M`).
    ///
    /// Applies literal and repeated-byte delta replacement commands against `seedRow`
    /// (*HP DeskJet / DeskWriter PCL 3 Developer's Guide*; verified live against Classic Mac OS
    /// `DW 3.1 (AppleTalk)` `CODE 8170`):
    /// - Empty payload returns `seedRow` unchanged.
    /// - Control byte with bit 7 == 0 (literal replacement):
    ///   - `offset = (cmd >> 3) & 0x0F` (if `15`, add continuation bytes until byte `< 255`).
    ///   - `replaceCount = (cmd & 0x07) + 1` (if `(cmd & 0x07) == 7`, add continuation bytes until byte `< 255`).
    ///   - Copies `replaceCount` literal bytes at `cursor + offset`.
    /// - Control byte with bit 7 == 1 (repeated-byte replacement):
    ///   - `offset = (cmd >> 5) & 0x03` (if `3`, add continuation bytes until byte `< 255`).
    ///   - `repeatCount = (cmd & 0x1F) + 2` (if `(cmd & 0x1F) == 31`, add continuation bytes until byte `< 255`).
    ///   - Reads one fill byte and writes `repeatCount` copies at `cursor + offset`.
    public static func decompressCompressedDeltaRow(_ input: [UInt8], seedRow: [UInt8]) -> [UInt8] {
        if input.isEmpty {
            return seedRow
        }
        var row = seedRow
        var cursor = 0
        var i = 0

        func readExtendedCount(_ base: Int, trigger: Int) -> Int {
            var total = base
            if base == trigger {
                while i < input.count {
                    let ext = Int(input[i])
                    i += 1
                    total += ext
                    if ext < 255 {
                        break
                    }
                }
            }
            return total
        }

        while i < input.count {
            let cmd = input[i]
            i += 1
            if (cmd & 0x80) == 0 {
                // Literal replacement: 4-bit offset (bits 6..3) + 3-bit count-1 (bits 2..0)
                let offset = readExtendedCount(Int((cmd >> 3) & 0x0F), trigger: 15)
                let rawCount = Int(cmd & 0x07)
                let replaceCount = readExtendedCount(rawCount, trigger: 7) + 1

                cursor += offset
                let neededLength = cursor + replaceCount
                guard cursor >= 0, neededLength <= Self.maxDeltaRowBytes else {
                    break
                }
                if row.count < neededLength {
                    row.append(contentsOf: repeatElement(0, count: neededLength - row.count))
                }
                for k in 0..<replaceCount {
                    guard i < input.count else { break }
                    row[cursor + k] = input[i]
                    i += 1
                }
                cursor += replaceCount
            } else {
                // Repeated-byte replacement: 2-bit offset (bits 6..5) + 5-bit count-2 (bits 4..0)
                let offset = readExtendedCount(Int((cmd >> 5) & 0x03), trigger: 3)
                let rawCount = Int(cmd & 0x1F)
                let repeatCount = readExtendedCount(rawCount, trigger: 31) + 2
                guard i < input.count else { break }
                let fillByte = input[i]
                i += 1

                cursor += offset
                let neededLength = cursor + repeatCount
                guard cursor >= 0, neededLength <= Self.maxDeltaRowBytes else {
                    break
                }
                if row.count < neededLength {
                    row.append(contentsOf: repeatElement(0, count: neededLength - row.count))
                }
                for k in 0..<repeatCount {
                    row[cursor + k] = fillByte
                }
                cursor += repeatCount
            }
        }
        return row
    }

    // MARK: - Wire Safety Bounds

    /// Maximum coordinate / numeric parameter magnitude accepted from PCL3 wire commands
    /// (prevents `Int(Double)` traps and signed `Int` overflow on malformed print streams).
    private static let maxCoordinate = 1_000_000
    /// Maximum raster width in pixels (32,768 px covers 27" at 1200 DPI).
    private static let maxRasterWidthPixels = 32_768
    /// Maximum decompressed bytes per delta-row raster plane (64 KiB = 524,288 px monochrome).
    private static let maxDeltaRowBytes = 65_536
    /// Maximum ASCII characters retained in one numeric PCL parameter value.
    private static let maxParamValueBytes = 32

    // MARK: - PCL Numeric Parameter Parser

    private static func parsePCLNumber(_ bytes: [UInt8]) -> (value: Double, isRelative: Bool) {
        guard !bytes.isEmpty else { return (0.0, false) }
        var isRelative = false
        var sign = 1.0
        var idx = 0
        if bytes[0] == 0x2B { // '+'
            isRelative = true
            idx = 1
        } else if bytes[0] == 0x2D { // '-'
            isRelative = true
            sign = -1.0
            idx = 1
        }
        var intPart = 0.0
        var fracPart = 0.0
        var fracDiv = 1.0
        var inFrac = false
        while idx < bytes.count {
            let b = bytes[idx]
            idx += 1
            if b == 0x2E { // '.'
                inFrac = true
            } else if b >= 0x30 && b <= 0x39 {
                let d = Double(b - 0x30)
                if inFrac {
                    fracDiv *= 10.0
                    fracPart += d / fracDiv
                } else {
                    intPart = intPart * 10.0 + d
                }
            }
        }
        return (sign * (intPart + fracPart), isRelative)
    }
}
