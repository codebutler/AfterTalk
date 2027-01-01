// PostScriptFontConverter.swift
// PAPProtocol
//
// Pure-Swift PostScript Type 1 font unpacker and downloader payload builder
// supporting PFA (ASCII), PFB (Printer Font Binary), and Classic Mac OS LWFN
// ('POST' resource fork chunks, raw resource forks, AppleDouble, and MacBinary I/II/III).
//
// Authoritative specifications:
// - Adobe Technical Note #5040: "Supporting Downloadable PostScript Language Fonts"
//   (Section 2.3: Macintosh Type 1 Font Format / 'POST' resources ID 501+; Section 3: PFB)
// - Adobe Technical Note #5041: "Supporting Downloadable PostScript Language Fonts" (PFB segments)
// - Inside AppleTalk, Second Edition (1990), Chapter 14: Print Spooling Architecture
//   (pp. 14-28–14-29, 14-43: `%%BeginExitServer` / `exitserver` persistent downloads)
// - PostScript Language Reference Manual, Second Edition (PLRM), §5.7 & Appendix D

public import Foundation
import ClassicMacArchives
import Utilities

// MARK: - Font Format & Destination Types

/// Recognized source encoding of a PostScript Type 1 font prior to ASCII normalization.
///
/// Covers standard Adobe PostScript Type 1 interchange formats (Adobe TN #5040/#5041)
/// and Classic Mac OS `'LWFN'` outline font containers.
public enum PostScriptFontFormat: String, Equatable, Sendable, Codable {
    /// Printer Font ASCII (`.pfa`): plain ASCII PostScript font definition (`%!PS-AdobeFont-1.0`).
    case pfa
    /// Printer Font Binary (`.pfb`): 0x80-tagged ASCII/Binary/EOF segments (Adobe TN #5040 §3).
    case pfb
    /// Classic Mac OS `'LWFN'` raw resource fork containing `'POST'` resources ID 501+ (Adobe TN #5040 §2.3).
    case lwfnResourceFork
    /// Classic Mac OS `'LWFN'` wrapped in a MacBinary I, II, or III container (`.bin`).
    case lwfnMacBinary
    /// Classic Mac OS `'LWFN'` wrapped in an AppleDouble header file (`._<name>`).
    case lwfnAppleDouble

    /// Human-readable label suitable for CLI and GUI display.
    public var displayName: String {
        switch self {
        case .pfa: return "Type 1 PFA (ASCII)"
        case .pfb: return "Type 1 PFB (Binary)"
        case .lwfnResourceFork: return "Classic Mac LWFN (Resource Fork)"
        case .lwfnMacBinary: return "Classic Mac LWFN (MacBinary)"
        case .lwfnAppleDouble: return "Classic Mac LWFN (AppleDouble)"
        }
    }
}

/// Target storage location on a PostScript printer when downloading a font.
///
/// - `ram`: Downloads the font into printer VM using `serverdict begin <pw> exitserver`
///   so it remains resident across print jobs until the printer is power-cycled
///   (*Inside AppleTalk, 2nd Ed.*, Ch. 14 p. 14-28 & p. 14-43).
/// - `disk`: Writes the font persistently to an attached SCSI/internal printer font disk
///   (`%disk0%fonts/<FontName>`, falling back to `fonts/<FontName>`) via PostScript Level 2
///   `file` / `writestring` / `closefile` operators (PLRM 2nd Ed., §3.8.2).
public enum PostScriptFontDestination: String, Equatable, Sendable, Codable, CaseIterable {
    case ram
    case disk

    /// Human-readable label suitable for CLI and GUI display.
    public var displayName: String {
        switch self {
        case .ram: return "Printer RAM"
        case .disk: return "Printer Disk"
        }
    }
}

/// Normalized ASCII PostScript Type 1 font ready for download over PAP.
public struct ConvertedPostScriptFont: Equatable, Sendable, Codable {
    /// PostScript `/FontName` extracted from the font dictionary (e.g. `"Garamond-Light"`), if found.
    public let fontName: String?
    /// Detected original container/encoding format.
    public let sourceFormat: PostScriptFontFormat
    /// Clean ASCII PostScript Type 1 font bytes (hex-encoded `eexec` body, `\n` line endings).
    public let postScriptData: Data

    /// Byte count of the normalized PostScript Type 1 font payload.
    public var byteCount: Int { postScriptData.count }

    /// Creates a converted PostScript Type 1 font value.
    public init(fontName: String?, sourceFormat: PostScriptFontFormat, postScriptData: Data) {
        self.fontName = fontName
        self.sourceFormat = sourceFormat
        self.postScriptData = postScriptData
    }
}

/// Errors thrown while detecting, unpacking, or converting PostScript Type 1 fonts.
public enum PostScriptFontError: Error, Equatable, Sendable, CustomStringConvertible {
    case emptyInput
    case unsupportedFormat(String)
    case malformedPFB(String)
    case malformedLWFN(String)
    case missingPOSTResources
    case missingDataForkForLWFN
    case missingFontNameForDiskDownload

    public var description: String {
        switch self {
        case .emptyInput:
            return "Font input is empty."
        case .unsupportedFormat(let detail):
            return "Unsupported font format: \(detail)"
        case .malformedPFB(let detail):
            return "Malformed PFB font: \(detail)"
        case .malformedLWFN(let detail):
            return "Malformed Classic Mac LWFN font: \(detail)"
        case .missingPOSTResources:
            return "Resource fork does not contain any 'POST' Type 1 font chunks."
        case .missingDataForkForLWFN:
            return "LWFN 'POST' chunk type 4 references the data fork, but no data fork was provided."
        case .missingFontNameForDiskDownload:
            return "Cannot determine PostScript /FontName required for printer disk download."
        }
    }
}

#if !os(WASI)
extension PostScriptFontError: LocalizedError {
    public var errorDescription: String? { description }
}
#endif

// MARK: - PostScript Font Converter

/// Pure-Swift converter that unpacks `.pfa`, `.pfb`, and Classic Mac `'LWFN'` font files
/// (raw resource fork, MacBinary I/II/III, AppleDouble) into clean ASCII PostScript suitable
/// for bidirectional PAP download to Apple LaserWriters and PostScript printers.
///
/// Conforms to:
/// - Adobe Technical Note #5040 §2.3 (`'POST'` resource chunk types `0`–`5`, ID `501`+)
/// - Adobe Technical Note #5040 §3 / #5041 (`.pfb` `0x80` segment framing)
/// - *Inside AppleTalk, 2nd Ed.*, Ch. 14 pp. 14-28–14-29 & 14-43 (`exitserver` framing)
public enum PostScriptFontConverter {
    /// Four-character resource type `'POST'` (`0x504F5354`) used by Classic Mac `'LWFN'` fonts.
    private static let postResourceType: Utilities.FourCharCode = Utilities.FourCharCode(0x504F_5354)
    /// Hex characters per line emitted when encoding binary PFB / LWFN `eexec` sections (Adobe TN #5040 §2.3).
    private static let hexLineWidth = 64
    /// Uppercase hexadecimal lookup table for zero-allocation binary-to-ASCII encoding.
    private static let hexDigits: [UInt8] = Array("0123456789ABCDEF".utf8)

    // MARK: - Public Entry Points

    /// Auto-detect and convert raw font bytes (and an optional separate resource fork) into
    /// normalized ASCII PostScript Type 1 data.
    ///
    /// Detection priority:
    /// 1. Explicit `resourceForkData` containing `'POST'` resources (`lwfnResourceFork`).
    /// 2. MacBinary I/II/III container (`MacBinary.detectVersion`) whose resource fork contains
    ///    `'POST'` chunks (`lwfnMacBinary`) or whose data fork holds PFB/PFA bytes.
    /// 3. AppleDouble header (`._*`) carrying a resource fork with `'POST'` chunks (`lwfnAppleDouble`).
    /// 4. Printer Font Binary (`.pfb`, leading `0x80 0x01` or `0x80 0x02`).
    /// 5. Standalone raw Classic Mac resource fork containing `'POST'` chunks (`lwfnResourceFork`).
    /// 6. Printer Font ASCII (`.pfa`, PostScript header `%!`).
    public static func convert(
        data: Data,
        resourceForkData: Data? = nil,
        filename: String? = nil
    ) throws -> ConvertedPostScriptFont {
        // 1. Explicit resource fork supplied alongside data fork (e.g. macOS `..namedfork/rsrc`).
        if let rsrc = resourceForkData, !rsrc.isEmpty, hasPOSTResources(rsrc) {
            let unpacked = try unpackLWFN(resourceForkData: rsrc, dataForkData: data.isEmpty ? nil : data)
            return ConvertedPostScriptFont(
                fontName: extractFontName(from: unpacked),
                sourceFormat: .lwfnResourceFork,
                postScriptData: unpacked
            )
        }

        guard !data.isEmpty else {
            throw PostScriptFontError.emptyInput
        }

        // 2. MacBinary I/II/III container (common distribution format for Classic Mac LWFN fonts).
        if MacBinary.detectVersion(data) != nil,
           let macFile = try? MacBinary.decode(data) {
            if !macFile.resourceFork.isEmpty, hasPOSTResources(macFile.resourceFork) {
                let unpacked = try unpackLWFN(
                    resourceForkData: macFile.resourceFork,
                    dataForkData: macFile.dataFork.isEmpty ? nil : macFile.dataFork
                )
                return ConvertedPostScriptFont(
                    fontName: extractFontName(from: unpacked),
                    sourceFormat: .lwfnMacBinary,
                    postScriptData: unpacked
                )
            }
            if isPFB(macFile.dataFork) {
                let ascii = try convertPFB(macFile.dataFork)
                return ConvertedPostScriptFont(
                    fontName: extractFontName(from: ascii),
                    sourceFormat: .pfb,
                    postScriptData: ascii
                )
            }
            if isPFA(macFile.dataFork) {
                let normalized = normalizeASCIILineEndings(macFile.dataFork)
                return ConvertedPostScriptFont(
                    fontName: extractFontName(from: normalized),
                    sourceFormat: .pfa,
                    postScriptData: normalized
                )
            }
        }

        // 3. AppleDouble container (`0x00051607`, e.g. `._GaramLig` sidecar file).
        if let rsrc = AppleDouble.parse(data)?.resourceFork, hasPOSTResources(rsrc) {
            let unpacked = try unpackLWFN(resourceForkData: rsrc, dataForkData: nil)
            return ConvertedPostScriptFont(
                fontName: extractFontName(from: unpacked),
                sourceFormat: .lwfnAppleDouble,
                postScriptData: unpacked
            )
        }

        // 4. Adobe PFB (Printer Font Binary: 0x80 + 0x01/0x02 segment header).
        if isPFB(data) {
            let ascii = try convertPFB(data)
            return ConvertedPostScriptFont(
                fontName: extractFontName(from: ascii),
                sourceFormat: .pfb,
                postScriptData: ascii
            )
        }

        // 5. Raw Classic Mac resource fork file containing `'POST'` chunks.
        if hasPOSTResources(data) {
            let unpacked = try unpackLWFN(resourceForkData: data, dataForkData: nil)
            return ConvertedPostScriptFont(
                fontName: extractFontName(from: unpacked),
                sourceFormat: .lwfnResourceFork,
                postScriptData: unpacked
            )
        }

        // 6. Plain ASCII PostScript Type 1 (`.pfa`).
        if isPFA(data) {
            let normalized = normalizeASCIILineEndings(data)
            return ConvertedPostScriptFont(
                fontName: extractFontName(from: normalized),
                sourceFormat: .pfa,
                postScriptData: normalized
            )
        }

        let label = filename ?? "input (\(data.count) bytes)"
        throw PostScriptFontError.unsupportedFormat(
            "\(label) is not a recognized .pfa, .pfb, or Classic Mac LWFN font."
        )
    }

    /// Load and convert a local font file, automatically probing macOS HFS+/APFS resource forks
    /// (`<path>/..namedfork/rsrc`) and AppleDouble sidecars (`._<name>`) for Classic Mac `'LWFN'` fonts.
    public static func convertFile(at url: URL) throws -> ConvertedPostScriptFont {
        let dataFork = (try? Data(contentsOf: url)) ?? Data()

        var rsrcFork: Data? = nil
        #if !os(WASI)
        // Probe native macOS resource fork (`..namedfork/rsrc`) first, then `._<name>` AppleDouble sidecar.
        let namedForkURL = URL(fileURLWithPath: url.path + "/..namedfork/rsrc")
        if let namedData = try? Data(contentsOf: namedForkURL), !namedData.isEmpty {
            rsrcFork = namedData
        } else {
            let sidecarURL = url.deletingLastPathComponent()
                .appendingPathComponent("._" + url.lastPathComponent)
            if let sidecarData = try? Data(contentsOf: sidecarURL),
               let extracted = AppleDouble.parse(sidecarData)?.resourceFork,
               !extracted.isEmpty {
                rsrcFork = extracted
            }
        }
        #endif

        return try convert(
            data: dataFork,
            resourceForkData: rsrcFork,
            filename: url.lastPathComponent
        )
    }

    // MARK: - Format Detection

    /// Returns `true` if `data` starts with a valid Adobe PFB segment header (`0x80` followed by `0x01` or `0x02`).
    public static func isPFB(_ data: Data) -> Bool {
        guard data.count >= 6 else { return false }
        let s = data.startIndex
        let marker = data[s]
        let segType = data[s + 1]
        return marker == 0x80 && (segType == 0x01 || segType == 0x02)
    }

    /// Returns `true` if `data` appears to be an ASCII PostScript Type 1 font (`.pfa`).
    public static func isPFA(_ data: Data) -> Bool {
        guard data.count >= 2 else { return false }
        let prefix = data.prefix(512)
        guard let text = String(data: prefix, encoding: .utf8) ?? MacRomanCodec.decode(prefix) else {
            return false
        }
        let trimmed = trimLeadingWhitespace(text)
        return trimmed.hasPrefix("%!PS-AdobeFont")
            || trimmed.hasPrefix("%!FontType1")
            || (trimmed.hasPrefix("%!") && (trimmed.contains("Font") || trimmed.contains("/FontName")))
    }

    /// Returns `true` if `data` parses as a Classic Mac resource fork containing at least one `'POST'` resource.
    public static func hasPOSTResources(_ data: Data) -> Bool {
        guard let resources = ResourceFork.parse(data) else { return false }
        return resources.contains { $0.type == postResourceType }
    }

    // MARK: - PFB Binary-to-ASCII Converter

    /// Convert an Adobe Printer Font Binary (`.pfb`) byte stream into clean ASCII PostScript (`.pfa`)
    /// per Adobe Technical Note #5040 §3 / #5041.
    ///
    /// ### PFB Segment Wire Format
    /// ```
    /// Offset  Size  Field
    /// ──────  ────  ──────────────────────────────────────────────────────────────
    ///   0       1   Segment marker (must be 0x80)
    ///   1       1   Segment type: 1 = ASCII, 2 = Binary (eexec), 3 = EOF
    ///   2..5    4   Segment payload length (UInt32 little-endian; absent for type 3)
    ///   6..     N   Segment payload bytes
    /// ```
    ///
    /// Binary segments (type 2) are expanded to uppercase hexadecimal lines wrapped at 64
    /// characters so they transmit cleanly over any 7-bit or 8-bit PAP PostScript channel.
    public static func convertPFB(_ data: Data) throws -> Data {
        guard data.count >= 2 else {
            throw PostScriptFontError.malformedPFB("Input is too short (\(data.count) bytes).")
        }

        var output = Data(capacity: data.count * 2)
        var cursor = data.startIndex
        var sawAnySegment = false

        while cursor < data.endIndex {
            let marker = data[cursor]
            guard marker == 0x80 else {
                throw PostScriptFontError.malformedPFB(
                    "Expected 0x80 segment marker at offset \(cursor - data.startIndex), got 0x\(String(marker, radix: 16))."
                )
            }
            guard data.distance(from: cursor, to: data.endIndex) >= 2 else {
                throw PostScriptFontError.malformedPFB("Truncated segment header at offset \(cursor - data.startIndex).")
            }
            let segType = data[data.index(after: cursor)]

            // Segment type 3: EOF marker (2 bytes total, no length field).
            if segType == 0x03 {
                break
            }

            guard segType == 0x01 || segType == 0x02 else {
                throw PostScriptFontError.malformedPFB("Unknown PFB segment type \(segType).")
            }

            // Segment types 1 & 2 carry a 4-byte little-endian UInt32 payload length at bytes 2..5.
            guard data.distance(from: cursor, to: data.endIndex) >= 6 else {
                throw PostScriptFontError.malformedPFB("Truncated 4-byte length in segment type \(segType).")
            }
            let b0 = UInt32(data[data.index(cursor, offsetBy: 2)])
            let b1 = UInt32(data[data.index(cursor, offsetBy: 3)])
            let b2 = UInt32(data[data.index(cursor, offsetBy: 4)])
            let b3 = UInt32(data[data.index(cursor, offsetBy: 5)])
            let rawSegLen = b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)

            let payloadStart = data.index(cursor, offsetBy: 6)
            let remaining = data.distance(from: payloadStart, to: data.endIndex)
            // Use `Int(exactly:)` so wire segment lengths >= 0x8000_0000 never trap on 32-bit WASI.
            guard let segLen = Int(exactly: rawSegLen), remaining >= segLen else {
                throw PostScriptFontError.malformedPFB(
                    "Segment payload length \(rawSegLen) exceeds remaining \(remaining) bytes."
                )
            }
            let payloadEnd = data.index(payloadStart, offsetBy: segLen)
            let payload = data[payloadStart..<payloadEnd]

            if segType == 0x01 {
                appendNormalizedASCII(payload, to: &output)
            } else {
                var hexCol = 0
                appendHexEncoded(payload, to: &output, column: &hexCol)
                if hexCol > 0 {
                    output.append(0x0A)
                }
            }

            sawAnySegment = true
            cursor = payloadEnd
        }

        guard sawAnySegment, !output.isEmpty else {
            throw PostScriptFontError.malformedPFB("PFB stream contained no font data segments.")
        }
        ensureTrailingNewline(&output)
        return output
    }

    // MARK: - Classic Mac LWFN 'POST' Resource Unpacker

    /// Unpack a Classic Mac OS `'LWFN'` outline font resource fork into clean ASCII PostScript
    /// per Adobe Technical Note #5040 §2.3 ("Macintosh Type 1 Font Format").
    ///
    /// ### Classic Mac `'POST'` Resource Layout (IDs `501`, `502`, `503`, …)
    /// Each `'POST'` resource starts with a 2-byte header:
    /// - Byte 0 (`chunkType`):
    ///   - `0`: Comment (ignored)
    ///   - `1`: ASCII PostScript text (CR-delimited; appended with normalized `\n` line endings)
    ///   - `2`: Binary `eexec` encrypted data (expanded to 64-column uppercase hex)
    ///   - `3`: End-of-file (stops unpacking)
    ///   - `4`: Data-fork marker (PostScript data resides in `dataForkData`)
    ///   - `5`: End-of-file (Apple LaserWriter / Adobe TN #5040 EOF sentinel; stops unpacking)
    /// - Byte 1 (`flags`): Reserved (`0x00`)
    /// - Bytes `2..<count`: Chunk payload
    public static func unpackLWFN(
        resourceForkData: Data,
        dataForkData: Data? = nil
    ) throws -> Data {
        guard let allResources = ResourceFork.parse(resourceForkData) else {
            throw PostScriptFontError.malformedLWFN("Failed to parse Classic Mac resource fork.")
        }

        let postResources = allResources
            .filter { $0.type == postResourceType }
            .sorted { $0.id < $1.id }

        guard !postResources.isEmpty else {
            throw PostScriptFontError.missingPOSTResources
        }

        // Prefer the canonical ID >= 501 sequence when present (Adobe TN #5040 §2.3);
        // fall back to all `'POST'` resources in ascending ID order for non-standard tools.
        let canonical = postResources.filter { $0.id >= 501 }
        let chunks = canonical.isEmpty ? postResources : canonical

        var output = Data()
        var inBinaryHex = false
        var hexColumn = 0

        // Each byte of the file becomes at most two hex digits, and a line end after 64 of them. More only comes from
        // chunks that share their data, or that name the data fork again and again.
        let limit = 4 * (resourceForkData.count + (dataForkData?.count ?? 0)) + 1024

        for res in chunks {
            guard output.count <= limit else {
                throw PostScriptFontError.malformedLWFN("'POST' resources use the same data many times.")
            }
            guard res.data.count >= 2 else {
                throw PostScriptFontError.malformedLWFN("'POST' resource ID \(res.id) is shorter than 2-byte header.")
            }
            let s = res.data.startIndex
            let chunkType = res.data[s]
            let payload = res.data[(s + 2)..<res.data.endIndex]

            switch chunkType {
            case 0:
                // Comment chunk: ignore per Adobe TN #5040 §2.3.
                continue

            case 1:
                // ASCII text chunk: close any preceding binary hex run cleanly first.
                if inBinaryHex {
                    if hexColumn > 0 {
                        output.append(0x0A)
                        hexColumn = 0
                    }
                    inBinaryHex = false
                }
                appendNormalizedASCII(payload, to: &output)

            case 2:
                // Binary eexec chunk: emit continuous 64-char uppercase hex lines across adjacent chunks.
                inBinaryHex = true
                appendHexEncoded(payload, to: &output, column: &hexColumn)

            case 3, 5:
                // EOF markers (Adobe TN #5040 §2.3: type 5 is canonical EOF; type 3 also terminates).
                if inBinaryHex && hexColumn > 0 {
                    output.append(0x0A)
                    hexColumn = 0
                }
                inBinaryHex = false
                ensureTrailingNewline(&output)
                guard !output.isEmpty else {
                    throw PostScriptFontError.malformedLWFN("LWFN font ended before producing any PostScript data.")
                }
                return output

            case 4:
                // Data-fork delegation: font bytes live in the file's data fork.
                if inBinaryHex {
                    if hexColumn > 0 {
                        output.append(0x0A)
                        hexColumn = 0
                    }
                    inBinaryHex = false
                }
                guard let df = dataForkData, !df.isEmpty else {
                    throw PostScriptFontError.missingDataForkForLWFN
                }
                if isPFB(df) {
                    output.append(try convertPFB(df))
                } else {
                    appendNormalizedASCII(df[df.startIndex..<df.endIndex], to: &output)
                }

            default:
                throw PostScriptFontError.malformedLWFN(
                    "Unknown 'POST' chunk type \(chunkType) in resource ID \(res.id)."
                )
            }
        }

        if inBinaryHex && hexColumn > 0 {
            output.append(0x0A)
        }
        guard !output.isEmpty else {
            throw PostScriptFontError.malformedLWFN("LWFN 'POST' resources contained no PostScript font data.")
        }
        ensureTrailingNewline(&output)
        return output
    }

    // MARK: - PostScript /FontName Scanner

    /// Extract the PostScript `/FontName` identifier from ASCII PostScript font bytes using a
    /// bounded token scanner (no regex).
    ///
    /// Recognizes both standard Type 1 dictionary definitions (`/FontName /Helvetica-Bold def`)
    /// and DSC header comments (`%%FontName: Helvetica-Bold`).
    public static func extractFontName(from postScriptData: Data) -> String? {
        // Inspect the first 16 KiB (Type 1 header & FontInfo dict precede the `eexec` body).
        let window = postScriptData.prefix(16_384)
        let text = String(data: window, encoding: .utf8)
            ?? MacRomanCodec.decode(window)
            ?? String(decoding: window, as: UTF8.self)

        // 1. Scan for `/FontName` token followed by `/<Identifier>`.
        var searchStart = text.startIndex
        while let range = text.range(of: "/FontName", range: searchStart..<text.endIndex) {
            var idx = range.upperBound
            // Skip PostScript whitespace (space, tab, CR, LF).
            while idx < text.endIndex && isPostScriptWhitespace(text[idx]) {
                idx = text.index(after: idx)
            }
            if idx < text.endIndex && text[idx] == "/" {
                let nameStart = text.index(after: idx)
                var nameEnd = nameStart
                while nameEnd < text.endIndex && !isPostScriptDelimiterOrWhitespace(text[nameEnd]) {
                    nameEnd = text.index(after: nameEnd)
                }
                if nameEnd > nameStart {
                    return String(text[nameStart..<nameEnd])
                }
            }
            searchStart = range.upperBound
        }

        // 2. Fallback: DSC `%%FontName:` comment line.
        for rawLine in text.split(whereSeparator: { $0 == "\r" || $0 == "\n" }) {
            let trimmed = trimLeadingWhitespace(String(rawLine))
            if trimmed.hasPrefix("%%FontName:") {
                let value = trimWhitespace(String(trimmed.dropFirst("%%FontName:".count)))
                if !value.isEmpty {
                    return value.hasPrefix("/") ? String(value.dropFirst()) : value
                }
            }
        }

        return nil
    }

    // MARK: - Persistent Download Payload Wrapping

    /// Wrap a normalized ASCII Type 1 font in an `exitserver` PostScript job suitable for
    /// downloading to printer RAM or an attached printer font disk over PAP.
    ///
    /// - RAM download (*Inside AppleTalk, 2nd Ed.*, Ch. 14 pp. 14-28, 14-43):
    ///   Executes `serverdict begin <password> exitserver` so the font dictionary persists in
    ///   printer VM across subsequent print jobs until power-off.
    /// - Disk download (PLRM 2nd Ed., §3.8.2):
    ///   Uses `exitserver` + PostScript Level 2 `file` / `writestring` / `closefile` to store
    ///   the font under `fonts/<FontName>` (trying `%disk0%fonts/<FontName>` first) and reads
    ///   the font body cleanly from `currentfile` up to a unique end-of-font sentinel line.
    public static func wrapForDownload(
        _ font: ConvertedPostScriptFont,
        destination: PostScriptFontDestination = .ram,
        password: UInt32 = 0
    ) throws -> Data {
        let safeLabel = LaserWriterPostScriptBuilder.escapePostScriptString(font.fontName ?? "DownloadedFont")

        switch destination {
        case .ram:
            var out = Data()
            let header = """
            %!PS-Adobe-2.0 ExitServer\r\
            %%Title: AfterTalk Font Download (\(safeLabel))\r\
            %%EndComments\r\
            %%BeginExitServer: \(password)\r\
            serverdict begin \(password) exitserver\r\
            %%EndExitServer\r
            """
            out.append(contentsOf: header.utf8)
            out.append(font.postScriptData)
            ensureTrailingNewline(&out)
            let trailer = "(@@FONT_LOADED:) print (\(safeLabel)) == flush\r"
            out.append(contentsOf: trailer.utf8)
            return out

        case .disk:
            guard let fontName = font.fontName, !fontName.isEmpty else {
                throw PostScriptFontError.missingFontNameForDiskDownload
            }
            // Validate font name contains no path traversal or PostScript delimiter characters.
            let sanitizedFile = sanitizeDiskFontFilename(fontName)
            guard !sanitizedFile.isEmpty else {
                throw PostScriptFontError.missingFontNameForDiskDownload
            }
            let escapedDiskPath = LaserWriterPostScriptBuilder.escapePostScriptString("%disk0%fonts/\(sanitizedFile)")
            let escapedRelPath = LaserWriterPostScriptBuilder.escapePostScriptString("fonts/\(sanitizedFile)")
            let sentinel = "%AfterTalkEndFontData"

            // Read font lines verbatim from `currentfile` into the target disk file until `sentinel`.
            // Note: `loop` executes immediately upon reading `loop`, so `font.postScriptData` MUST
            // follow `loop` directly and `closefile` / status output MUST follow `sentinel` (PLRM §3.8.2).
            let header = """
            %!PS-Adobe-2.0 ExitServer\r\
            %%Title: AfterTalk Disk Font Download (\(safeLabel))\r\
            %%EndComments\r\
            %%BeginExitServer: \(password)\r\
            serverdict begin \(password) exitserver\r\
            %%EndExitServer\r\
            /aftDiskTarget { (\(escapedDiskPath)) (w) file } stopped { pop pop (\(escapedRelPath)) (w) file } if def\r\
            /aftLineBuf 4096 string def\r\
            {\r\
              currentfile aftLineBuf readline not { pop exit } if\r\
              dup (\(sentinel)) eq { pop exit } if\r\
              aftDiskTarget exch writestring\r\
              aftDiskTarget (\\n) writestring\r\
            } loop\r
            """
            let trailer = """
            \(sentinel)\r\
            aftDiskTarget closefile\r\
            (@@FONT_SAVED_DISK:) print (\(safeLabel)) == flush\r
            """
            var out = Data()
            out.append(contentsOf: header.utf8)
            out.append(font.postScriptData)
            ensureTrailingNewline(&out)
            out.append(contentsOf: trailer.utf8)
            return out
        }
    }

    // MARK: - Private Byte & Text Helpers

    private static func appendNormalizedASCII(_ bytes: Data.SubSequence, to output: inout Data) {
        var prevWasCR = false
        for byte in bytes {
            if byte == 0x0D {
                output.append(0x0A)
                prevWasCR = true
            } else if byte == 0x0A {
                if !prevWasCR {
                    output.append(0x0A)
                }
                prevWasCR = false
            } else {
                output.append(byte)
                prevWasCR = false
            }
        }
    }

    private static func normalizeASCIILineEndings(_ data: Data) -> Data {
        var out = Data(capacity: data.count + 1)
        appendNormalizedASCII(data[data.startIndex..<data.endIndex], to: &out)
        ensureTrailingNewline(&out)
        return out
    }

    private static func appendHexEncoded(_ bytes: Data.SubSequence, to output: inout Data, column: inout Int) {
        for byte in bytes {
            output.append(hexDigits[Int(byte >> 4)])
            output.append(hexDigits[Int(byte & 0x0F)])
            column += 2
            if column >= hexLineWidth {
                output.append(0x0A)
                column = 0
            }
        }
    }

    private static func ensureTrailingNewline(_ data: inout Data) {
        if let last = data.last, last != 0x0A && last != 0x0D {
            data.append(0x0A)
        }
    }

    private static func isPostScriptWhitespace(_ ch: Character) -> Bool {
        ch == " " || ch == "\t" || ch == "\r" || ch == "\n"
    }

    private static func isPostScriptDelimiterOrWhitespace(_ ch: Character) -> Bool {
        if isPostScriptWhitespace(ch) { return true }
        switch ch {
        case "(", ")", "<", ">", "[", "]", "{", "}", "/", "%":
            return true
        default:
            return false
        }
    }

    private static func trimLeadingWhitespace(_ text: String) -> String {
        var s = text[...]
        while let first = s.first, first == " " || first == "\t" || first == "\r" || first == "\n" {
            s = s.dropFirst()
        }
        return String(s)
    }

    private static func trimWhitespace(_ text: String) -> String {
        var s = text[...]
        while let first = s.first, first == " " || first == "\t" || first == "\r" || first == "\n" {
            s = s.dropFirst()
        }
        while let last = s.last, last == " " || last == "\t" || last == "\r" || last == "\n" {
            s = s.dropLast()
        }
        return String(s)
    }

    private static func sanitizeDiskFontFilename(_ name: String) -> String {
        var cleaned = ""
        for scalar in name.unicodeScalars {
            let v = scalar.value
            let isAllowed = (v >= 0x30 && v <= 0x39) // 0-9
                || (v >= 0x41 && v <= 0x5A) // A-Z
                || (v >= 0x61 && v <= 0x7A) // a-z
                || v == 0x2D || v == 0x5F || v == 0x2E // - _ .
            if isAllowed {
                cleaned.unicodeScalars.append(scalar)
            }
        }
        return String(cleaned.prefix(64))
    }
}
