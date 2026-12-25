// PostScriptDSC.swift
// PAPProtocol
//
// PostScript Document Structuring Conventions (DSC 2.0) metadata parser and
// query responder per Inside AppleTalk, 2nd Ed., Chapter 14 (pp. 14-1 to 14-43).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

// MARK: - DSC Metadata

/// Metadata extracted from PostScript DSC header/trailer comments.
public struct PostScriptMetadata: Equatable, Sendable {
    public var title: String?
    public var creator: String?
    public var forUser: String?
    public var creationDate: String?
    public var pages: Int?
    public var isQueryJob: Bool
    public var isExitServerJob: Bool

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

    /// Parse DSC comments from raw PostScript bytes (handles CR, LF, and CRLF line endings).
    public static func parse(_ data: Data) -> PostScriptMetadata {
        let text = decodePostScriptText(data)
        let lines = splitLines(text)

        var meta = PostScriptMetadata()
        var inHeader = true
        var inTrailer = false
        var deferredKeys: Set<String> = []
        var pageCommentCount = 0

        for (index, rawLine) in lines.enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if index == 0, line.hasPrefix("%!") {
                let lowered = line.lowercased()
                if lowered.contains("query") {
                    meta.isQueryJob = true
                }
                if lowered.contains("exitserver") {
                    meta.isExitServerJob = true
                }
                continue
            }

            if line == "%%EndComments" {
                inHeader = false
                continue
            }
            if line == "%%Trailer" {
                inHeader = false
                inTrailer = true
                continue
            }
            if line.hasPrefix("%%Page:") {
                pageCommentCount += 1
            }

            if inHeader && !line.hasPrefix("%") {
                inHeader = false
            }

            guard inHeader || inTrailer else { continue }
            guard line.hasPrefix("%%"), let colonIdx = line.firstIndex(of: ":") else { continue }

            let key = String(line[..<colonIdx])
            let rawValue = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
            let cleanedValue = stripOptionalDelimiters(rawValue)

            if rawValue == "(atend)" {
                if inHeader {
                    deferredKeys.insert(key)
                }
                continue
            }

            let allowWrite: Bool = inHeader || deferredKeys.contains(key)
            guard allowWrite else { continue }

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
                    let firstToken = cleanedValue.split(whereSeparator: { $0 == " " || $0 == "\t" }).first
                    if let firstToken, let n = Int(firstToken) {
                        meta.pages = n
                    }
                }
            default:
                break
            }
        }

        if meta.pages == nil && pageCommentCount > 0 {
            meta.pages = pageCommentCount
        }
        return meta
    }
}

// MARK: - Printer Profile

/// Capabilities advertised by the virtual LaserWriter in response to DSC 2.0 queries.
public struct PostScriptPrinterProfile: Equatable, Sendable {
    public var product: String
    public var version: String
    public var revision: String
    public var languageLevel: Int
    public var colorDevice: Bool
    public var ttRasterizer: String
    public var freeVM: Int
    public var isSpooler: Bool
    public var fonts: [String]

    public init(
        product: String = "LaserWriter 16/600 PS",
        version: String = "2014.106",
        revision: String = "1",
        languageLevel: Int = 2,
        colorDevice: Bool = true,
        ttRasterizer: String = "Type42",
        freeVM: Int = 8_388_608,
        isSpooler: Bool = false,
        fonts: [String] = PostScriptPrinterProfile.laserWriter35Fonts
    ) {
        self.product = product
        self.version = version
        self.revision = revision
        self.languageLevel = languageLevel
        self.colorDevice = colorDevice
        self.ttRasterizer = ttRasterizer
        self.freeVM = freeVM
        self.isSpooler = isSpooler
        self.fonts = fonts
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
/// inline `%%?Begin...` / `%%?End...` blocks) per Inside AppleTalk Ch. 14.
public struct PostScriptQueryResponder: Sendable {
    public let profile: PostScriptPrinterProfile
    private let fontSet: Set<String>

    public init(profile: PostScriptPrinterProfile = .laserWriter16_600PS) {
        self.profile = profile
        self.fontSet = Set(profile.fonts)
    }

    /// Returns true if the document is a DSC query job (`%!PS-Adobe-2.0 Query` or
    /// consists solely of DSC comments and `%%?Begin...%%?End...` query blocks).
    public func isQueryDocument(_ data: Data) -> Bool {
        let text = decodePostScriptText(data)
        let lines = splitLines(text)
        var sawQueryBlock = false
        var inQueryBlock = false

        for (index, rawLine) in lines.enumerated() {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }

            if index == 0, trimmed.hasPrefix("%!") {
                if trimmed.lowercased().contains("query") {
                    return true
                }
                continue
            }

            if trimmed.hasPrefix("%%?Begin") {
                sawQueryBlock = true
                inQueryBlock = true
                continue
            }
            if trimmed.hasPrefix("%%?End") {
                inQueryBlock = false
                continue
            }
            if inQueryBlock {
                continue
            }
            if trimmed.hasPrefix("%") || trimmed == "\u{04}" {
                continue
            }
            // Executable PostScript outside a query block -> regular print job.
            return false
        }
        return sawQueryBlock
    }

    /// Returns true if the buffer contains at least one complete `%%?Begin...%%?End...` block.
    public func hasCompleteQueryBlock(_ data: Data) -> Bool {
        let text = decodePostScriptText(data)
        let lines = splitLines(text)
        var inQueryBlock = false
        var completed = false
        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("%%?Begin") {
                inQueryBlock = true
            } else if trimmed.hasPrefix("%%?End"), inQueryBlock {
                inQueryBlock = false
                completed = true
            }
        }
        return completed && !inQueryBlock
    }

    /// Evaluate all DSC 2.0 query blocks in `queryData` and return the concatenated
    /// CR-delimited response bytes to send back over PAP.
    public func respond(to queryData: Data) -> Data {
        let text = decodePostScriptText(queryData)
        let rawLines = splitLines(text)
        let lines = joinContinuationLines(rawLines)

        var output = ""
        var currentKeyword: String?
        var currentArgs: String = ""

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("%%?Begin") {
                let (keyword, args) = parseDirective(trimmed)
                currentKeyword = keyword
                currentArgs = args
            } else if trimmed.hasPrefix("%%?End"), let keyword = currentKeyword {
                let (_, defaultVal) = parseDirective(trimmed)
                output += answerQuery(keyword: keyword, args: currentArgs, defaultResponse: defaultVal)
                currentKeyword = nil
                currentArgs = ""
            }
        }

        return Data(output.utf8)
    }

    private func answerQuery(keyword: String, args: String, defaultResponse: String) -> String {
        switch keyword {
        case "%%?BeginQuery":
            let queryName = firstToken(in: args)
            if queryName == "rUaSpooler" {
                return "\(profile.isSpooler ? "true" : "false")\r"
            }
            return defaultLine(defaultResponse)

        case "%%?BeginUAMethodsQuery":
            return "NoUserLogin\r"

        case "%%?BeginPassThroughQuery":
            return "false\r"

        case "%%?BeginPrinterQuery":
            return "\(profile.product)\r\(profile.version)\r\(profile.revision)\r"

        case "%%?BeginFeatureQuery":
            let feature = firstToken(in: args)
            switch feature {
            case "*LanguageLevel":
                return "\(profile.languageLevel)\r"
            case "*ColorDevice":
                return "\(profile.colorDevice ? "true" : "false")\r"
            case "*TTRasterizer":
                return "\(profile.ttRasterizer)\r"
            case "*FreeVM", "*VMOption":
                return "\(profile.freeVM)\r"
            case "*Product":
                return "(\(profile.product))\r"
            case "*PSVersion":
                return "(\(profile.version)) \(profile.revision)\r"
            default:
                return defaultLine(defaultResponse)
            }

        case "%%?BeginFontListQuery":
            var reply = ""
            for font in profile.fonts {
                reply += "\(font)\r"
            }
            reply += "*\r"
            return reply

        case "%%?BeginFontQuery":
            let requested = args.split(whereSeparator: { $0 == " " || $0 == "\t" }).map { token -> String in
                let s = String(token)
                return s.hasPrefix("/") ? String(s.dropFirst()) : s
            }
            if requested.isEmpty {
                return "*\r"
            }
            var reply = ""
            for font in requested {
                reply += fontSet.contains(font) ? "1\r" : "0\r"
            }
            reply += "*\r"
            return reply

        case "%%?BeginProcSetQuery":
            return "0\r"

        case "%%?BeginFileQuery":
            return defaultResponse.isEmpty ? "0\r" : defaultLine(defaultResponse)

        case "%%?BeginVMStatusQuery":
            return "\(profile.freeVM)\r1048576\r0\r"

        default:
            // Ch. 14 p. 14-35: unrecognized queries MUST return <default>.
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
            let keyword = String(line[..<colonIdx]).trimmingCharacters(in: .whitespaces)
            let args = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
            return (keyword, args)
        }
        if let spaceIdx = line.firstIndex(where: { $0 == " " || $0 == "\t" }) {
            let keyword = String(line[..<spaceIdx])
            let args = String(line[line.index(after: spaceIdx)...]).trimmingCharacters(in: .whitespaces)
            return (keyword, args)
        }
        return (line, "")
    }

    /// Join DSC `%%+` continuation lines onto the preceding directive line.
    private func joinContinuationLines(_ lines: [String]) -> [String] {
        var merged: [String] = []
        merged.reserveCapacity(lines.count)
        for line in lines {
            if line.hasPrefix("%%+"), !merged.isEmpty {
                let tail = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                if !tail.isEmpty {
                    merged[merged.count - 1] += " " + tail
                }
            } else {
                merged.append(line)
            }
        }
        return merged
    }
}

// MARK: - Text Helpers

private func decodePostScriptText(_ data: Data) -> String {
    if let utf8 = String(data: data, encoding: .utf8) {
        return utf8
    }
    return MacRomanCodec.decode(data) ?? String(decoding: data, as: UTF8.self)
}

private func splitLines(_ text: String) -> [String] {
    var lines: [String] = []
    var current = ""
    var previousWasCR = false
    for scalar in text.unicodeScalars {
        if scalar == "\r" {
            lines.append(current)
            current = ""
            previousWasCR = true
        } else if scalar == "\n" {
            if !previousWasCR {
                lines.append(current)
                current = ""
            }
            previousWasCR = false
        } else {
            previousWasCR = false
            current.unicodeScalars.append(scalar)
        }
    }
    if !current.isEmpty {
        lines.append(current)
    }
    return lines
}

private func stripOptionalDelimiters(_ value: String) -> String {
    guard value.count >= 2 else { return value }
    if (value.hasPrefix("(") && value.hasSuffix(")")) || (value.hasPrefix("\"") && value.hasSuffix("\"")) {
        return String(value.dropFirst().dropLast())
    }
    return value
}
