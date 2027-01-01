// PrintServerConfiguration.swift
// PAPProtocol
//
// Shared, single-source-of-truth virtual print server configuration builder and defaults
// consumed by `AfterTalkCLI` (`aft print serve`), `AfterTalkGUI` (`PrintSharingService`),
// and `AfterTalkMCP` (`StandaloneMCPBackend` and `GUIMCPBackend`).
//
// Specification references:
// - Inside AppleTalk, Second Edition (1990), Chapter 10: Printer Access Protocol (PAP, pp. 10-4–10-19)
// - Inside AppleTalk, Second Edition (1990), Chapter 14: Print Spooling Architecture (pp. 14-7–14-12)
// - RFC 1179: Line Printer Daemon Protocol (LPR/LPD, TCP port 515)

import AppleTalkCore
#if !os(WASI)
public import Foundation
#else
import Foundation
#endif

/// Validation errors thrown while constructing a ``PrintServerServiceConfiguration``.
public enum PrintServerConfigError: Error, CustomStringConvertible, Equatable, Sendable {
    case unknownPrinterType(String)
    case noPrintersSelected
    /// AfterTalk can print to this printer, but can't pretend to be one (``ClassicPrinterType/canBeHosted``).
    case printerCannotBeHosted(ClassicPrinterType)

    public var description: String {
        switch self {
        case .unknownPrinterType(let token):
            return "Unknown printer type '\(token)'. Expected laserwriter, imagewriter, lq, deskwriter, stylewriter, epson, csw6500, lw300, or all."
        case .noPrintersSelected:
            return "Select at least one classic printer type or enable LPR."
        case .printerCannotBeHosted(let type):
            return "AfterTalk can print to a printer of the type \(type.displayName), but can't pretend to be one."
        }
    }
}

#if !os(WASI)
extension PrintServerConfigError: LocalizedError {
    public var errorDescription: String? { description }
}
#endif

/// Unified virtual print server configuration shared across CLI, GUI, and MCP frontends.
///
/// Captures both AppleTalk PAP / GrayShare ADSP multi-printer hosting (`PAPMultiPrinterServer`)
/// and optional RFC 1179 LPR TCP hosting (`LPRServer`) plus processing options such as
/// ImageWriter green-bar tractor-feed paper rendering.
public struct PrintServerServiceConfiguration: Sendable, Equatable {
    /// Canonical single-source-of-truth defaults for virtual print servers.
    public enum Defaults {
        public static var printerName: String { ClassicPrinterType.laserWriter.derivedPrinterName(fromBaseName: ComputerName.system) }
        public static let printerTypes: [ClassicPrinterType] = [.laserWriter]
        public static let zone = "*"
        public static let maxConcurrentJobs = 1
        public static let greenBarPaper = false
        public static let enableLPR = false
        public static let lprOnly = false
        public static let lprBindHost = "0.0.0.0"
        public static let lprPort: UInt16 = LPRConstants.defaultPort
    }

    /// Base printer name (single printer uses this verbatim; multiple printers derive clean per-type names).
    public var printerName: String
    /// Adds its type to the name of a single printer too, so that it keeps its name when another one is turned on.
    public var alwaysAddsType: Bool
    /// Ordered, deduplicated set of classic AppleTalk printer types to host.
    public var printerTypes: [ClassicPrinterType]
    /// AppleTalk NBP zone (`"*"` for local/default zone per *Inside AppleTalk* Ch. 7 p. 7-17).
    public var zone: String
    /// Maximum concurrent PAP jobs per printer (`>= 1`).
    public var maxConcurrentJobs: Int
    /// Render ImageWriter II/LQ dot-matrix output on classic green-bar tractor-feed paper.
    public var greenBarPaper: Bool
    /// Enable the RFC 1179 LPR TCP listener alongside AppleTalk PAP/GrayShare.
    public var enableLPR: Bool
    /// Run RFC 1179 LPR TCP only without opening an AppleTalk datagram interface.
    public var lprOnly: Bool
    /// Local bind host for the RFC 1179 LPR TCP listener (default `"0.0.0.0"`).
    public var lprBindHost: String
    /// Local TCP port for the RFC 1179 LPR listener (default `515`).
    public var lprPort: UInt16
    /// PostScript DSC 2.0 printer profile reported for `.laserWriter` queries.
    public var printerProfile: PostScriptPrinterProfile
    /// Optional override for PAP idle status string (applied to text-status printers).
    public var idleStatus: String?
    /// Optional override for PAP busy status string (applied to text-status printers).
    public var busyStatus: String?

    public init(
        printerName: String = Defaults.printerName,
        alwaysAddsType: Bool = false,
        printerTypes: [ClassicPrinterType] = Defaults.printerTypes,
        zone: String = Defaults.zone,
        maxConcurrentJobs: Int = Defaults.maxConcurrentJobs,
        greenBarPaper: Bool = Defaults.greenBarPaper,
        enableLPR: Bool = Defaults.enableLPR,
        lprOnly: Bool = Defaults.lprOnly,
        lprBindHost: String = Defaults.lprBindHost,
        lprPort: UInt16 = Defaults.lprPort,
        printerProfile: PostScriptPrinterProfile = .laserWriter16_600PS,
        idleStatus: String? = nil,
        busyStatus: String? = nil
    ) {
        let trimmedName = Self.trimWhitespace(printerName)
        self.printerName = trimmedName.isEmpty ? Defaults.printerName : trimmedName
        self.alwaysAddsType = alwaysAddsType
        self.printerTypes = Self.deduplicated(printerTypes)
        let trimmedZone = Self.trimWhitespace(zone)
        self.zone = trimmedZone.isEmpty ? Defaults.zone : trimmedZone
        self.maxConcurrentJobs = max(1, maxConcurrentJobs)
        self.greenBarPaper = greenBarPaper
        self.enableLPR = enableLPR || lprOnly
        self.lprOnly = lprOnly
        let trimmedHost = Self.trimWhitespace(lprBindHost)
        self.lprBindHost = trimmedHost.isEmpty ? Defaults.lprBindHost : trimmedHost
        self.lprPort = lprPort
        self.printerProfile = printerProfile
        self.idleStatus = idleStatus
        self.busyStatus = busyStatus
    }

    /// Parse comma-separated or array tokens (`laserwriter`, `imagewriter`, `lq`, `deskwriter`,
    /// `stylewriter`, or `all`) into an ordered, deduplicated `[ClassicPrinterType]`.
    ///
    /// `all` stands for the printers that AfterTalk can pretend to be. Returns `[.laserWriter]` when `rawTokens` is empty.
    public static func parsePrinterTypes(_ rawTokens: [String]) throws -> [ClassicPrinterType] {
        let expanded = rawTokens
            .flatMap { $0.split(separator: ",").map(String.init) }
            .map { Self.trimWhitespace($0) }
            .filter { !$0.isEmpty }

        guard !expanded.isEmpty else {
            return Defaults.printerTypes
        }

        var result: [ClassicPrinterType] = []
        for token in expanded {
            if token.lowercased() == "all" {
                for pType in ClassicPrinterType.hostable where !result.contains(pType) {
                    result.append(pType)
                }
            } else if let parsed = ClassicPrinterType.from(cliToken: token) {
                if !result.contains(parsed) {
                    result.append(parsed)
                }
            } else {
                throw PrintServerConfigError.unknownPrinterType(token)
            }
        }
        return result.isEmpty ? Defaults.printerTypes : result
    }

    /// Build a validated ``PrintServerServiceConfiguration`` from string printer-type tokens.
    public static func build(
        printerName: String? = nil,
        printerTypeTokens: [String] = [],
        zone: String? = nil,
        maxConcurrentJobs: Int = Defaults.maxConcurrentJobs,
        greenBarPaper: Bool = Defaults.greenBarPaper,
        enableLPR: Bool = Defaults.enableLPR,
        lprOnly: Bool = Defaults.lprOnly,
        lprBindHost: String? = nil,
        lprPort: UInt16 = Defaults.lprPort,
        printerProfile: PostScriptPrinterProfile = .laserWriter16_600PS,
        idleStatus: String? = nil,
        busyStatus: String? = nil
    ) throws -> PrintServerServiceConfiguration {
        let types = try parsePrinterTypes(printerTypeTokens)
        if let other = types.first(where: { !$0.canBeHosted }) {
            throw PrintServerConfigError.printerCannotBeHosted(other)
        }
        return PrintServerServiceConfiguration(
            printerName: printerName ?? Defaults.printerName,
            printerTypes: types,
            zone: zone ?? Defaults.zone,
            maxConcurrentJobs: maxConcurrentJobs,
            greenBarPaper: greenBarPaper,
            enableLPR: enableLPR,
            lprOnly: lprOnly,
            lprBindHost: lprBindHost ?? Defaults.lprBindHost,
            lprPort: lprPort,
            printerProfile: printerProfile,
            idleStatus: idleStatus,
            busyStatus: busyStatus
        )
    }

    /// Build the ordered `[PAPServerConfiguration]` array for ``PAPMultiPrinterServer``.
    ///
    /// When hosting a single printer whose type matches the default LaserWriter name, `printerName`
    /// is used verbatim; when hosting multiple printers (or a non-LaserWriter with the default
    /// `"<computer name> LaserWriter"` base name), each printer receives a clean derived NBP name via
    /// ``ClassicPrinterType/derivedPrinterName(fromBaseName:)``.
    public func buildPAPConfigurations() -> [PAPServerConfiguration] {
        guard !lprOnly else { return [] }
        let useDerivedName = alwaysAddsType || printerTypes.count > 1
            || (printerTypes.count == 1 && printerTypes[0] != .laserWriter && printerName == Defaults.printerName)
        return printerTypes.map { pType in
            let effectiveName = useDerivedName
                ? pType.derivedPrinterName(fromBaseName: printerName)
                : printerName
            return PAPServerConfiguration(
                printerName: effectiveName,
                printerType: pType,
                zone: zone,
                maxConcurrentJobs: maxConcurrentJobs,
                idleStatus: idleStatus,
                busyStatus: busyStatus,
                printerProfile: printerProfile
            )
        }
    }

    #if !os(WASI)
    /// Processing options (such as green-bar tractor-feed paper) applied to decoded raster/PDF jobs.
    public var processingOptions: PrintProcessingOptions {
        PrintProcessingOptions(greenBarPaper: greenBarPaper)
    }

    /// Build the ``LPRServerConfiguration`` for RFC 1179 TCP printing.
    public func buildLPRConfiguration() -> LPRServerConfiguration {
        LPRServerConfiguration(
            printerName: printerName,
            bindHost: lprBindHost,
            port: lprPort
        )
    }
    #endif

    private static func deduplicated(_ types: [ClassicPrinterType]) -> [ClassicPrinterType] {
        var seen: [ClassicPrinterType] = []
        for t in types where !seen.contains(t) {
            seen.append(t)
        }
        return seen
    }

    private static func trimWhitespace(_ value: String) -> String {
        let scalars = value.unicodeScalars
            .drop(while: { $0.properties.isWhitespace })
            .reversed()
            .drop(while: { $0.properties.isWhitespace })
            .reversed()
        return String(String.UnicodeScalarView(scalars))
    }
}
