// PostScriptDSC.swift
// PAPProtocol
//
// PostScript Document Structuring Conventions (DSC 2.0) metadata parser and
// LaserWriter / spooler query responder per Inside AppleTalk, Second Edition (1990),
// Chapter 14: Print Spooling Architecture (pp. 14-1 to 14-43):
// - Document Structuring Conventions (pp. 14-18 to 14-33): header, body, trailer & resource comments
// - Query Comments (pp. 14-34 to 14-40): paired `%%?Begin...` / `%%?End...: <default>` blocks
// - Sample Print Streams (pp. 14-41 to 14-43): standard, query, and exitserver jobs
// - Classic Mac OS LaserWriter 8.5.1 / `PrintingLib` 8.5.1 binary verification:
//   - `PSUtilsLib.pef` `@0x10009329`: dynamic PPD feature queries use `*?` prefix (`%%?BeginFeatureQuery: *?^p\r`).
//   - `PrintingLib` `TEXT 1004`: empty-argument spooler probe (`%%?BeginQuery:\r(OK) = flush\r%%?EndQuery: IMASpooler\r`).
//   - `PrintingLib` `STR# 1014` (`PCFSharedLibPPC.pef` `FUN_1000381c`): 11-query auto-setup sequence including
//     `*Resolution`, `*InstalledMemory`, `*Duplex`, and `ADOIsBinaryOK?`.

public import Foundation
import Utilities

// MARK: - DSC Metadata

/// Metadata extracted from PostScript DSC 2.0 header and trailer comments per
/// *Inside AppleTalk, Second Edition*, Ch. 14 (pp. 14-18–14-33).
///
/// Supports `(atend)` deferred header values resolved in the `%%Trailer` section (Ch. 14 p. 14-21),
/// CR / LF / CRLF line endings, and MacRoman fallback decoding for Classic Mac OS job titles.
public struct PostScriptMetadata: Equatable, Sendable {
    /// `%%Title:` document title (Ch. 14 p. 14-27), with optional `(...)` / `"..."` delimiters stripped.
    public var title: String?
    /// `%%Creator:` originating application / LaserWriter driver name (Ch. 14 p. 14-25).
    public var creator: String?
    /// `%%For:` originating user name (Ch. 14 p. 14-26).
    public var forUser: String?
    /// `%%CreationDate:` document creation timestamp string (Ch. 14 p. 14-25).
    public var creationDate: String?
    /// `%%Pages:` total page count (Ch. 14 p. 14-27), falling back to counting `%%Page:` comments (p. 14-29).
    public var pages: Int?
    /// True if line 0 declares a DSC query job (`%!PS-Adobe-2.0 Query`, Ch. 14 pp. 14-34, 14-42).
    public var isQueryJob: Bool
    /// True if line 0 declares an exitserver job (`%!PS-Adobe-2.0 Exitserver`, Ch. 14 pp. 14-28, 14-43).
    public var isExitServerJob: Bool

    /// Create a PostScript DSC metadata value.
    public init(
        title: String? = nil,
        creator: String? = nil,
        forUser: String? = nil,
        creationDate: String? = nil,
        pages: Int? = nil,
        isQueryJob: Bool = false,
        isExitServerJob: Bool = false
    ) {
        self.title = title
        self.creator = creator
        self.forUser = forUser
        self.creationDate = creationDate
        self.pages = pages
        self.isQueryJob = isQueryJob
        self.isExitServerJob = isExitServerJob
    }

    /// Upper bound kept for a client-declared `%%Pages:` value (Ch. 14 p. 14-27).
    static let maxDeclaredPages = 100_000

    /// The comments that ``parse(_:)`` reads a value from.
    private static let keysWithValues = ["%%Title", "%%Creator", "%%For", "%%CreationDate", "%%Pages"]

    /// Parse DSC 2.0 structure comments from raw PostScript bytes (handles CR, LF, and CRLF line endings)
    /// per *Inside AppleTalk, 2nd Ed.*, Ch. 14 (pp. 14-18–14-33).
    public static func parse(_ data: Data) -> PostScriptMetadata {
        var meta = PostScriptMetadata()
        var inHeader = true
        var inTrailer = false
        var deferredKeys: Set<String> = []
        var pageCommentCount = 0

        PostScriptLines.forEach(in: data) { rawLine in
            // Line 0: DSC job-type comment (`%!PS-Adobe-2.0`, `Query`, or `Exitserver`; Ch. 14 pp. 14-20, 14-41–14-43).
            if rawLine.index == 0, rawLine.hasPrefix("%!") {
                let lowered = rawLine.text.lowercased()
                if lowered.contains("query") {
                    meta.isQueryJob = true
                }
                if lowered.contains("exitserver") {
                    meta.isExitServerJob = true
                }
                return true
            }

            // Ch. 14 p. 14-27: any non-comment line implicitly terminates the header section.
            guard rawLine.firstByte == PostScriptLines.percent else {
                inHeader = false
                return true
            }
            guard rawLine.hasPrefix("%%") else { return true }

            // Ch. 14 p. 14-27: `%%EndComments` explicitly terminates the DSC header section.
            if rawLine.hasPrefix("%%EndComments"), rawLine.text == "%%EndComments" {
                inHeader = false
                return true
            }
            // Ch. 14 p. 14-31: `%%Trailer` begins the trailer where `(atend)` values are resolved.
            if rawLine.hasPrefix("%%Trailer"), rawLine.text == "%%Trailer" {
                inHeader = false
                inTrailer = true
                return true
            }
            // Ch. 14 p. 14-29: count `%%Page:` markers as fallback if `%%Pages:` is absent.
            if rawLine.hasPrefix("%%Page:") {
                pageCommentCount += 1
                return true
            }

            guard inHeader || inTrailer, keysWithValues.contains(where: rawLine.hasPrefix) else { return true }
            let line = rawLine.text
            guard let colonIdx = line.firstIndex(of: ":") else { return true }

            let key = String(line[..<colonIdx])
            let rawValue = trimDSCWhitespace(String(line[line.index(after: colonIdx)...]))
            let cleanedValue = commentText(rawValue)

            // Ch. 14 p. 14-21: `(atend)` defers the value until the `%%Trailer` section.
            if rawValue == "(atend)" {
                if inHeader {
                    deferredKeys.insert(key)
                }
                return true
            }

            let allowWrite: Bool = inHeader || deferredKeys.contains(key)
            guard allowWrite else { return true }

            switch key {
            case "%%Title":
                if meta.title == nil, !cleanedValue.isEmpty {
                    meta.title = cleanedValue
                }
            case "%%Creator":
                if meta.creator == nil, !cleanedValue.isEmpty {
                    meta.creator = cleanedValue
                }
            case "%%For":
                if meta.forUser == nil, !cleanedValue.isEmpty {
                    meta.forUser = cleanedValue
                }
            case "%%CreationDate":
                if meta.creationDate == nil, !cleanedValue.isEmpty {
                    meta.creationDate = cleanedValue
                }
            case "%%Pages":
                if meta.pages == nil {
                    // `%%Pages: <num> [<order>]` — take only the leading page-count token.
                    let firstToken = cleanedValue.split(whereSeparator: { $0 == " " || $0 == "\t" }).first
                    // The count comes from the client, so keep it inside a printable range:
                    // it is later added to the simulated engine page counter.
                    if let firstToken, let n = Int(firstToken) {
                        meta.pages = min(max(0, n), maxDeclaredPages)
                    }
                }
            default:
                break
            }
            return true
        }

        if meta.pages == nil && pageCommentCount > 0 {
            meta.pages = pageCommentCount
        }
        return meta
    }
}

// MARK: - Printer Profile

/// Capabilities advertised by the virtual LaserWriter in response to DSC 2.0/3.0 queries
/// (*Inside AppleTalk* Ch. 14 pp. 14-34–14-40; `PrintingLib` 8.5.1 `STR# 1014` & `TEXT 1004`).
public struct PostScriptPrinterProfile: Equatable, Sendable {
    public var product: String
    public var version: String
    public var revision: String
    public var languageLevel: Int
    public var colorDevice: Bool
    public var ttRasterizer: String
    public var freeVM: Int
    /// Advertised PPD resolution (`*Resolution` / `*?Resolution`, `PrintingLib` `STR# 1014` query #3).
    public var resolution: String
    /// Advertised PPD installed memory (`*InstalledMemory` / `*?InstalledMemory`, `STR# 1014` query #4).
    public var installedMemory: String
    /// Advertised PPD duplex capability (`*Duplex` / `*?Duplex`, `STR# 1014` query #10: `"None"`, `"True"`, `"False"`).
    public var duplex: String
    /// Whether binary PostScript transfer is supported (`ADOIsBinaryOK?`, `STR# 1014` query #11).
    public var supportsBinaryPostScript: Bool
    public var isSpooler: Bool
    public var fonts: [String]
    /// Initial simulated engine lifetime page count (`statusdict/pagecount`).
    public var pageCount: Int
    /// Total PostScript VM in bytes (`vmstatus` maximum).
    public var vmTotalBytes: Int
    /// Whether power-on startup page printing is enabled (`statusdict/dostartpage`).
    public var doStartPage: Bool

    public init(
        product: String = "LaserWriter 16/600 PS",
        version: String = "2014.106",
        revision: String = "1",
        languageLevel: Int = 2,
        colorDevice: Bool = true,
        ttRasterizer: String = "Type42",
        freeVM: Int = 8_388_608,
        resolution: String = "600dpi",
        installedMemory: String = "16Meg",
        duplex: String = "None",
        supportsBinaryPostScript: Bool = true,
        isSpooler: Bool = false,
        fonts: [String] = PostScriptPrinterProfile.laserWriter35Fonts,
        pageCount: Int = 1_247,
        vmTotalBytes: Int = 16_777_216,
        doStartPage: Bool = false
    ) {
        self.product = product
        self.version = version
        self.revision = revision
        self.languageLevel = languageLevel
        self.colorDevice = colorDevice
        self.ttRasterizer = ttRasterizer
        self.freeVM = freeVM
        self.resolution = resolution
        self.installedMemory = installedMemory
        self.duplex = duplex
        self.supportsBinaryPostScript = supportsBinaryPostScript
        self.isSpooler = isSpooler
        self.fonts = fonts
        self.pageCount = pageCount
        self.vmTotalBytes = vmTotalBytes
        self.doStartPage = doStartPage
    }

    public static let laserWriter16_600PS = PostScriptPrinterProfile()

    /// Standard 35 PostScript fonts resident on Apple LaserWriter Plus / 16/600 PS.
    public static let laserWriter35Fonts: [String] = [
        "AvantGarde-Book",
        "AvantGarde-BookOblique",
        "AvantGarde-Demi",
        "AvantGarde-DemiOblique",
        "Bookman-Demi",
        "Bookman-DemiItalic",
        "Bookman-Light",
        "Bookman-LightItalic",
        "Courier",
        "Courier-Bold",
        "Courier-BoldOblique",
        "Courier-Oblique",
        "Helvetica",
        "Helvetica-Bold",
        "Helvetica-BoldOblique",
        "Helvetica-Narrow",
        "Helvetica-Narrow-Bold",
        "Helvetica-Narrow-BoldOblique",
        "Helvetica-Narrow-Oblique",
        "Helvetica-Oblique",
        "NewCenturySchlbk-Bold",
        "NewCenturySchlbk-BoldItalic",
        "NewCenturySchlbk-Italic",
        "NewCenturySchlbk-Roman",
        "Palatino-Bold",
        "Palatino-BoldItalic",
        "Palatino-Italic",
        "Palatino-Roman",
        "Symbol",
        "Times-Bold",
        "Times-BoldItalic",
        "Times-Italic",
        "Times-Roman",
        "ZapfChancery-MediumItalic",
        "ZapfDingbats",
    ]
}

// MARK: - DSC 2.0 Query Responder

/// Parses and answers PostScript DSC 2.0 queries (`%!PS-Adobe-2.0 Query` and
/// inline `%%?Begin...` / `%%?End...: <default>` blocks) per *Inside AppleTalk, Second Edition*,
/// Chapter 14 (pp. 14-34–14-40).
///
/// Supports all 8 query categories defined in Ch. 14 (Feature p. 14-37, File p. 14-37,
/// Font List p. 14-38, Font p. 14-38, Global p. 14-39, Printer p. 14-39, ProcSet p. 14-40,
/// and VM Status p. 14-40) plus LaserWriter 8 extensions (`UAMethodsQuery`, `PassThroughQuery`).
public struct PostScriptQueryResponder: Sendable {
    public let profile: PostScriptPrinterProfile
    private let fontSet: Set<String>

    public init(profile: PostScriptPrinterProfile = .laserWriter16_600PS) {
        self.profile = profile
        self.fontSet = Set(profile.fonts)
    }

    /// Returns true if the document is a DSC query job (`%!PS-Adobe-2.0 Query`, Ch. 14 pp. 14-34, 14-42)
    /// or consists solely of DSC comments and `%%?Begin...%%?End...` query blocks.
    public func isQueryDocument(_ data: Data) -> Bool {
        var sawQueryBlock = false
        var inQueryBlock = false
        var isQuery: Bool?

        PostScriptLines.forEach(in: data) { line in
            guard let firstByte = line.firstByte else { return true }
            guard firstByte == PostScriptLines.percent else {
                // Executable PostScript outside a query block -> regular print job.
                if !inQueryBlock, line.text != "\u{04}" { isQuery = false }
                return isQuery == nil
            }

            if line.index == 0, line.hasPrefix("%!") {
                if line.text.lowercased().contains("query") { isQuery = true }
            } else if line.hasPrefix("%%?Begin") {
                sawQueryBlock = true
                inQueryBlock = true
            } else if line.hasPrefix("%%?End") {
                inQueryBlock = false
            }
            return isQuery == nil
        }
        if let isQuery { return isQuery }
        return sawQueryBlock
    }

    /// Returns true if the buffer contains at least one complete paired `%%?Begin...%%?End...` block.
    public func hasCompleteQueryBlock(_ data: Data) -> Bool {
        var inQueryBlock = false
        var completed = false
        PostScriptLines.forEach(in: data) { line in
            if line.hasPrefix("%%?Begin") {
                inQueryBlock = true
            } else if line.hasPrefix("%%?End"), inQueryBlock {
                inQueryBlock = false
                completed = true
            }
            return true
        }
        return completed && !inQueryBlock
    }

    /// Most bytes of all answers together. Printer drivers ask for the font list once.
    private static let maxReplyBytes = 1 << 20

    /// Evaluate all DSC 2.0 query blocks in `queryData` and return the concatenated
    /// CR-delimited response bytes to send back over PAP (Ch. 14 pp. 14-35–14-40).
    public func respond(to queryData: Data) -> Data {
        var output = ""
        var currentKeyword: String?
        var currentArgs: String = ""
        var currentBody = ""

        /// Evaluates one line whose `%%+` continuations are joined. Returns false when the answers are long enough.
        func evaluate(_ trimmed: String) -> Bool {
            if trimmed.hasPrefix("%%?Begin") {
                let (keyword, args) = parseDirective(trimmed)
                currentKeyword = keyword
                currentArgs = args
                currentBody = ""
            } else if trimmed.hasPrefix("%%?End"), let keyword = currentKeyword {
                let (_, defaultVal) = parseDirective(trimmed)
                let answer = answerQuery(
                    keyword: keyword,
                    args: currentArgs,
                    body: currentBody,
                    defaultResponse: defaultVal
                )
                // A short query for the font list has a long answer, so a job of nothing else could ask for gigabytes.
                guard output.utf8.count + answer.utf8.count <= Self.maxReplyBytes else { return false }
                output += answer
                currentKeyword = nil
                currentArgs = ""
                currentBody = ""
            } else if currentKeyword != nil, !trimmed.isEmpty,
                      currentBody.utf8.count + trimmed.utf8.count < PostScriptLines.maxTextBytes {
                currentBody += trimmed + "\n"
            }
            return true
        }

        // Ch. 14 p. 14-21: merge `%%+` continuation lines before parsing query arguments.
        var pending: String?
        var isFinished = false
        PostScriptLines.forEach(in: queryData) { line in
            if let start = pending, line.hasPrefix("%%+") {
                let tail = trimDSCWhitespace(String(line.text.dropFirst(3)))
                if !tail.isEmpty, start.utf8.count + tail.utf8.count < PostScriptLines.maxTextBytes {
                    pending = start + " " + tail
                }
                return true
            }
            if let complete = pending, !evaluate(complete) {
                isFinished = true
                return false
            }
            pending = line.firstByte == nil ? "" : line.text
            return true
        }
        if !isFinished, let pending { _ = evaluate(pending) }

        return Data(output.utf8)
    }

    /// Answer a single DSC 2.0/3.0 query block per *Inside AppleTalk, 2nd Ed.*, Ch. 14 (pp. 14-35–14-40)
    /// and LaserWriter 8.3–8.5.1 `PrintingLib` (`PSUtilsLib.pef` `@0x10009329`, `TEXT 1004`, `STR# 1014`).
    private func answerQuery(keyword: String, args: String, body: String, defaultResponse: String) -> String {
        switch keyword {
        case "%%?BeginQuery":
            // Ch. 14 p. 14-39: Global Query (`rUaSpooler`, `ADOSpooler`, `ADOIsBinaryOK?`, `ADORamSize`,
            // and empty-arg `TEXT 1004` probe).
            let queryName = firstToken(in: args)
            if queryName == "rUaSpooler" {
                return "\(profile.isSpooler ? "true" : "false")\r"
            }
            if queryName == "ADOSpooler" {
                // LaserWriter 8.3+ pre-print & auto-setup spooler query (`0 ==` / `%%?EndQuery: spooler`):
                // direct PostScript printers execute `0 ==` -> `"0\r"`, whereas spoolers return `"spooler\r"`.
                return profile.isSpooler ? "spooler\r" : "0\r"
            }
            if queryName == "RBIUAMListQuery" {
                // Mac OS 9.2.2 LaserWriter 8.7 PSSP UAM probe (`%%?BeginQuery: RBIUAMListQuery`):
                // `"*\r"` indicates no print authentication UAM is required.
                return "*\r"
            }
            if queryName == "ADOIsBinaryOK?" {
                // `PrintingLib` `STR# 1014` query #11 (`PCFSharedLibPPC.pef` `FUN_1000381c`).
                return "\(profile.supportsBinaryPostScript ? "True" : "False")\r"
            }
            if queryName == "ADORamSize" {
                // LaserWriter 8.3+ Auto Setup RAM query (`statusdict/ramsize` fallback).
                return "\(profile.freeVM)\r"
            }
            if queryName.isEmpty && defaultResponse == "IMASpooler" {
                // `PrintingLib` `TEXT 1004`: sends empty-arg `%%?BeginQuery:\r(OK) = flush\r%%?EndQuery: IMASpooler\r`.
                // A direct PostScript printer executes `(OK) = flush` -> `"OK\r"`, whereas a spooler
                // returns the `%%?EndQuery` default `"IMASpooler\r"`.
                return profile.isSpooler ? "IMASpooler\r" : "OK\r"
            }
            return defaultLine(defaultResponse)

        case "%%?BeginUAMethodsQuery":
            // LaserWriter 8 authentication query extension: advertise guest/no-login printing.
            return "NoUserLogin\r"

        case "%%?BeginPassThroughQuery":
            // LaserWriter 8 pass-through capability query extension.
            return "false\r"

        case "%%?BeginPrinterQuery":
            // Ch. 14 p. 14-39: Printer Query returns 3 CR-terminated lines: product, version, revision.
            return "\(profile.product)\r\(profile.version)\r\(profile.revision)\r"

        case "%%?BeginFeatureQuery":
            // Ch. 14 p. 14-37: Feature Query returns the PPD feature value or `<default>`.
            // `PSUtilsLib.pef` `@0x10009329` emits dynamic PPD queries with a `*?` prefix
            // (`%%?BeginFeatureQuery: *?^p\r`), so strip the optional `?` immediately after `*`.
            let rawFeature = firstToken(in: args)
            let feature: String
            if rawFeature.hasPrefix("*?") {
                feature = "*" + rawFeature.dropFirst(2)
            } else {
                feature = rawFeature
            }
            let wantsQuotes = body.contains("(\")print") || body.contains("(\"\\()print")
            let quote: (String) -> String = { wantsQuotes ? "\"\($0)\"" : $0 }
            switch feature {
            case "*LanguageLevel":
                return "\(quote("\(profile.languageLevel)"))\r"
            case "*ColorDevice":
                if body.contains("(True)") {
                    return "\(profile.colorDevice ? "True" : "False")\r"
                }
                return "\(profile.colorDevice ? "true" : "false")\r"
            case "*Separations":
                // `PrintingLib` `PS_-8127`: `%%?BeginFeatureQuery: *?Separations` prints `(True)` or `(False)`.
                return "False\r"
            case "*TTRasterizer":
                return "\(profile.ttRasterizer)\r"
            case "*FreeVM", "*VMOption":
                return "\(quote("\(profile.freeVM)"))\r"
            case "*Resolution":
                // `PrintingLib` `STR# 1014` query #3 (`PCFSharedLibPPC.pef` `FUN_1000381c`).
                return "\(profile.resolution)\r"
            case "*InstalledMemory":
                // `PrintingLib` `STR# 1014` query #4 (`PCFSharedLibPPC.pef` `FUN_1000381c`).
                return "\(profile.installedMemory)\r"
            case "*Duplex":
                // `PrintingLib` `STR# 1014` query #10 (`PCFSharedLibPPC.pef` `FUN_1000381c`).
                return "\(profile.duplex)\r"
            case "*Product":
                return "\(quote("(\(profile.product))"))\r"
            case "*PSVersion":
                return "\(quote("(\(profile.version)) \(profile.revision)"))\r"
            default:
                return defaultLine(defaultResponse)
            }

        case "%%?BeginFontListQuery":
            // Ch. 14 p. 14-38: Font List Query returns one font name per line, terminated by `*\r`.
            // `PrintingLib` `PS_-8130` uses `{cvn ==}` which emits `/FontName\r` per font.
            let prefix = body.contains("cvn ==") ? "/" : ""
            var reply = ""
            for font in profile.fonts {
                reply += "\(prefix)\(font)\r"
            }
            reply += "*\r"
            return reply

        case "%%?BeginFontQuery":
            // Ch. 14 p. 14-38 (DSC 2.0): returns `1\r` (present) or `0\r` (absent) per font, then `*\r`.
            // DSC 3.0 / Classic LaserWriter 8.3+ pre-print query embeds PostScript printing
            // `(/)print dup str cvs print (:)print ... (Yes)/(No) =` expecting `/<Font>:Yes\r`
            // or `/<Font>:No\r` followed by `*\r` (verified live on System 7.5.5 LaserWriter 8.3.4).
            let requested = args.split(whereSeparator: { $0 == " " || $0 == "\t" }).map { token -> String in
                let s = String(token)
                return s.hasPrefix("/") ? String(s.dropFirst()) : s
            }
            if requested.isEmpty {
                return "*\r"
            }
            let usesNamedYesNoFormat = body.contains("(Yes)") && body.contains("(No)")
            var reply = ""
            for font in requested {
                if usesNamedYesNoFormat {
                    reply += fontSet.contains(font) ? "/\(font):Yes\r" : "/\(font):No\r"
                } else {
                    reply += fontSet.contains(font) ? "1\r" : "0\r"
                }
            }
            reply += "*\r"
            return reply

        case "%%?BeginProcSetQuery":
            // Ch. 14 p. 14-40: ProcSet Query returns `0\r` (not resident; driver should include procset).
            return "0\r"

        case "%%?BeginFileQuery":
            // Ch. 14 p. 14-37: File Query returns `<default>` or `0\r` (file not present).
            return defaultResponse.isEmpty ? "0\r" : defaultLine(defaultResponse)

        case "%%?BeginVMStatusQuery":
            // Ch. 14 p. 14-40: VM Status Query returns 3 lines (available, max, used) — here freeVM/used/level.
            return "\(profile.freeVM)\r1048576\r0\r"

        default:
            // Ch. 14 pp. 14-35–14-36: unrecognized queries MUST return `<default>` from `%%?End...: <default>`.
            return defaultLine(defaultResponse)
        }
    }

    private func defaultLine(_ value: String) -> String {
        "\(value)\r"
    }

    private func firstToken(in string: String) -> String {
        string.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
    }

    /// Split `"%%?BeginFeatureQuery: *LanguageLevel 2"` or `"%%?EndQuery: true"` or
    /// `"%%?EndPassThroughQuery false"` into `(keyword, args)`.
    private func parseDirective(_ line: String) -> (keyword: String, args: String) {
        if let colonIdx = line.firstIndex(of: ":") {
            let keyword = trimDSCWhitespace(String(line[..<colonIdx]))
            let args = trimDSCWhitespace(String(line[line.index(after: colonIdx)...]))
            return (keyword, args)
        }
        if let spaceIdx = line.firstIndex(where: { $0 == " " || $0 == "\t" }) {
            let keyword = String(line[..<spaceIdx])
            let args = trimDSCWhitespace(String(line[line.index(after: spaceIdx)...]))
            return (keyword, args)
        }
        return (line, "")
    }

}

// MARK: - Text Helpers

/// Trim leading and trailing ASCII space/tab characters (WASI-safe without `CharacterSet`).
private func trimDSCWhitespace(_ text: String) -> String {
    var slice = text[...]
    while let first = slice.first, first == " " || first == "\t" {
        slice = slice.dropFirst()
    }
    while let last = slice.last, last == " " || last == "\t" {
        slice = slice.dropLast()
    }
    return String(slice)
}

/// Walks over the lines of a job, which end in CR, LF or CRLF (Ch. 14 p. 14-19).
///
/// A job can be hundreds of megabytes long, and as little as one byte a line. So nothing is kept per line, and only the
/// few lines whose text matters become a `String`.
private enum PostScriptLines {
    static let percent = UInt8(ascii: "%")
    /// The most text used of one line. DSC lines have at most 255 characters, but a font query can be longer.
    static let maxTextBytes = 65_536

    struct Line {
        let index: Int
        /// The first byte that isn't a space or tab, or `nil` in a blank line.
        let firstByte: UInt8?
        fileprivate let data: Data
        fileprivate let range: Range<Data.Index>

        /// Whether the line starts with `prefix`, after spaces and tabs.
        func hasPrefix(_ prefix: String) -> Bool {
            guard firstByte == prefix.utf8.first else { return firstByte != nil && prefix.isEmpty }
            return data[range].starts(with: prefix.utf8)
        }

        /// The line without spaces and tabs around it. Each line is UTF-8 or else MacRoman, as Classic Mac OS sends it.
        var text: String {
            let bytes = Data(data[range].prefix(PostScriptLines.maxTextBytes))
            return trimDSCWhitespace(
                String(data: bytes, encoding: .utf8) ?? MacRomanCodec.decode(bytes) ?? String(decoding: bytes, as: UTF8.self)
            )
        }
    }

    /// Calls `body` with each line until it returns false.
    static func forEach(in data: Data, _ body: (Line) -> Bool) {
        var index = 0
        var offset = data.startIndex
        var start = offset
        var firstByte: UInt8?
        var previousWasCR = false
        for byte in data {
            let isCR = byte == 0x0D
            if byte == 0x0A, previousWasCR {
                start = offset + 1
            } else if isCR || byte == 0x0A {
                guard body(Line(index: index, firstByte: firstByte, data: data, range: start..<offset)) else { return }
                index += 1
                start = offset + 1
                firstByte = nil
            } else if firstByte == nil {
                if byte == 0x20 || byte == 0x09 { start = offset + 1 } else { firstByte = byte }
            }
            previousWasCR = isCR
            offset += 1
        }
        if start < offset {
            _ = body(Line(index: index, firstByte: firstByte, data: data, range: start..<offset))
        }
    }
}

/// The text of a comment's value, which may be a PostScript string with escapes, such as `(Report \(1\))`
/// (Ch. 14 p. 14-20; *PostScript Language Reference Manual* §3.2.2).
private func commentText(_ value: String) -> String {
    let text = LaserWriterPostScriptBuilder.unquotePostScriptValue(value)
    // An escape can stand for a line break or another control character, which a name in a list must not have.
    return trimDSCWhitespace(String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
        scalar.value < 0x20 || scalar.value == 0x7F ? " " : scalar
    })))
}
