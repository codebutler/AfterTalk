// ClassicPrinterType.swift
// PAPProtocol
//
// What AfterTalk knows about a kind of AppleTalk printer. Each printer describes itself in one place, next to its
// driver or in a file of its own in this folder. Everything else asks the description, so nothing else has to name
// each printer.
//
// Specification references:
// - Inside AppleTalk, Second Edition (1990), Chapter 7: a printer's NBP type tells what it speaks (p. 7-4). Types have
//   at most 32 characters, and the case of letters doesn't count.

import Foundation
public import AppleTalkCore

/// A kind of AppleTalk printer: its names, and what it takes.
///
/// To add a printer, write its description as a `static let` in an extension, and give it to its driver in
/// ``PrinterDrivers/all``. The Chooser, `aft`, AirPrint, the Network Map and the MCP tools then know it.
public struct ClassicPrinterType: Sendable {
    /// What prints the dots. Decides the icon, and the supplies that AirPrint shows.
    public enum Kind: Sendable {
        case laser, dotMatrix, inkjet

        /// The name that people read.
        public var displayName: String {
            switch self {
            case .laser: "Laser"
            case .dotMatrix: "Dot matrix"
            case .inkjet: "Inkjet"
            }
        }
    }

    /// What a printer takes.
    public enum JobFormat: Sendable {
        /// PostScript (*Inside AppleTalk, 2nd Ed.*, Ch. 14).
        case postScript
        /// The printer's own commands, with pages made of dots.
        case raster(RasterPrinterFormat)
        /// A print file for a Mac that shares the printer.
        case printFile(StyleWriterPrintFile.Model)
    }

    /// The short name in `aft`, the MCP tools and saved settings, such as `lq`.
    public let rawValue: String
    /// Other names for it in `aft` and the MCP tools, in lower case and without spaces, `-` and `_`.
    let otherTokens: [String]
    /// The name that people read.
    public let displayName: String
    /// The name in the Chooser, where it differs from `displayName`.
    let chooserName: String?
    /// The NBP type of these printers (*Inside AppleTalk, 2nd Ed.*, Ch. 7 pp. 7-4 to 7-5).
    public let nbpType: String
    /// NBP types of other models of the family, which are looked for too.
    let otherNBPTypes: [String]
    /// More NBP types that mean this printer. Nobody looks for them.
    let recognizedNBPTypes: [String]
    public let kind: Kind
    /// What AirPrint says about the speed. Rough, from the printers of the time.
    public let pagesPerMinute: Int
    /// Whether AirPrint offers color when nobody has chosen.
    public let offersColor: Bool
    /// Whether the printer describes its status in two bytes of flags (``ImageWriterStatusBitmask``), not in words.
    public let usesBinaryPAPStatus: Bool
    /// How jobs reach the printer, as the MCP tools call it: `pap` (*Inside AppleTalk, 2nd Ed.*, Ch. 10), or the name of
    /// the protocol of a Mac that shares it.
    public let transport: String
    /// Whether requests carry the printer's NBP name, so that an address alone is not enough to print.
    public let needsName: Bool
    public let jobFormat: JobFormat
    /// What AfterTalk needs to pretend to be such a printer, `nil` if it can't.
    public let virtual: VirtualPrinter?

    init(
        token: String,
        otherTokens: [String] = [],
        displayName: String,
        chooserName: String? = nil,
        nbpType: String,
        otherNBPTypes: [String] = [],
        recognizedNBPTypes: [String] = [],
        kind: Kind,
        pagesPerMinute: Int = 4,
        offersColor: Bool = true,
        usesBinaryPAPStatus: Bool = false,
        transport: String = "pap",
        needsName: Bool = false,
        jobFormat: JobFormat,
        virtual: VirtualPrinter? = nil
    ) {
        rawValue = token
        self.otherTokens = otherTokens
        self.displayName = displayName
        self.chooserName = chooserName
        self.nbpType = nbpType
        self.otherNBPTypes = otherNBPTypes
        self.recognizedNBPTypes = recognizedNBPTypes
        self.kind = kind
        self.pagesPerMinute = pagesPerMinute
        self.offersColor = offersColor
        self.usesBinaryPAPStatus = usesBinaryPAPStatus
        self.transport = transport
        self.needsName = needsName
        self.jobFormat = jobFormat
        self.virtual = virtual
    }

    /// What the Chooser calls a printer that it found under this NBP type. In a family of several models, the type
    /// itself says which model it is.
    public func chooserName(forNBPType type: String) -> String {
        otherNBPTypes.isEmpty ? chooserName ?? displayName : type
    }

    /// The NBP types to look for, the printer's own first.
    public var allNBPTypes: [String] { [nbpType] + otherNBPTypes }

    /// The dots of a printer that takes pages in its own commands, `nil` for the others.
    public var rasterFormat: RasterPrinterFormat? {
        if case .raster(let format) = jobFormat { format } else { nil }
    }

    /// The print file for a printer that a Mac shares, `nil` for the others.
    public var printFile: StyleWriterPrintFile.Model? {
        if case .printFile(let model) = jobFormat { model } else { nil }
    }

    /// Whether the printer speaks PAP. A Mac that shares one has a protocol of its own, and doesn't answer PAP.
    public var speaksPAP: Bool { transport == "pap" }
}

// MARK: - All printers

extension ClassicPrinterType: CaseIterable {
    /// Every printer that AfterTalk has a driver for, in the order of ``PrinterDrivers/all``.
    public static let allCases = PrinterDrivers.all.flatMap(\.printers)

    /// The printers that AfterTalk can pretend to be.
    public static let hostable = allCases.filter { $0.virtual != nil }

    /// The NBP types to look for to find every printer.
    public static let allSupportedNBPTypes = allCases.flatMap(\.allNBPTypes)

    /// Every NBP type that means a printer, with those that nobody looks for.
    public static let allKnownNBPTypes = allCases.flatMap { $0.allNBPTypes + $0.recognizedNBPTypes }

    /// The short names, for help and error texts: "laserwriter, imagewriter, lq".
    public static let tokenList = allCases.map(\.rawValue).joined(separator: ", ")

    /// The short names of the printers that AfterTalk can pretend to be.
    public static let hostableTokenList = hostable.map(\.rawValue).joined(separator: ", ")

    /// The names that people read, for help texts: "LaserWriter, ImageWriter II or ImageWriter LQ".
    public static let nameList = allCases.dropLast().map(\.displayName).joined(separator: ", ")
        + " or " + (allCases.last?.displayName ?? "")
}

// MARK: - Finding a printer by name

extension ClassicPrinterType {
    private static let byToken = index { [$0.rawValue] + $0.otherTokens }
    private static let byNBPType = index { $0.allNBPTypes + $0.recognizedNBPTypes }

    private static func index(_ names: (ClassicPrinterType) -> [String]) -> [String: ClassicPrinterType] {
        Dictionary(
            allCases.flatMap { type in names(type).map { ($0.lowercased(), type) } }, uniquingKeysWith: { first, _ in first }
        )
    }

    /// The printer with this short name, or one of its other names. Case, spaces, `-` and `_` don't count.
    public static func from(cliToken raw: String) -> ClassicPrinterType? {
        byToken[raw.lowercased().filter { !$0.isWhitespace && $0 != "-" && $0 != "_" }]
    }

    /// The printer that registers this NBP type (*Inside AppleTalk, 2nd Ed.*, Ch. 7 p. 7-4).
    public static func from(nbpType raw: String) -> ClassicPrinterType? {
        byNBPType[raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }
}

extension NBPZoneEntity {
    /// What kind of service this is. Every ``ClassicPrinterType`` is a printer.
    public var category: NBPServiceCategory {
        ClassicPrinterType.from(nbpType: type) != nil ? .printer : Self.category(forType: type)
    }
}

// MARK: - Identity

/// Two descriptions with the same short name are the same printer. Settings keep only that name.
extension ClassicPrinterType: RawRepresentable, Codable, Hashable {
    public init?(rawValue: String) {
        guard let known = Self.byToken[rawValue], known.rawValue == rawValue else { return nil }
        self = known
    }

    public static func == (a: Self, b: Self) -> Bool { a.rawValue == b.rawValue }

    public func hash(into hasher: inout Hasher) { hasher.combine(rawValue) }
}

// MARK: - Names of virtual printers

extension ClassicPrinterType {
    /// What follows a computer's name in the name of its printers, longest first. "ImageWriter" and "StyleWriter" are
    /// how people shorten two of them.
    private static let nameSuffixes = (allCases.map(\.displayName) + ["ImageWriter", "StyleWriter"])
        .map { " " + $0.lowercased() }.sorted { $0.count > $1.count }

    /// This printer's NBP name for a base name such as `"Studio"` or `"Studio LaserWriter"`.
    ///
    /// The name of a printer at the end is replaced, so that nothing is called "Studio LaserWriter ImageWriter II".
    public func derivedPrinterName(fromBaseName baseName: String) -> String {
        var stem = baseName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let suffix = Self.nameSuffixes.first(where: { stem.count > $0.count && stem.lowercased().hasSuffix($0) }) {
            stem = String(stem.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !stem.isEmpty else { return virtual?.name ?? "AfterTalk \(displayName)" }
        return ComputerName.adding(displayName, to: stem, maxBytes: NBPConstants.maxNameLength)
    }
}
