// AirPrintBridgeConfiguration.swift
// AirPrintBridge
//
// Shared, WASI-safe single-source-of-truth configuration models, slug/UUID helpers,
// and job lifecycle event types for AfterTalk's AirPrint / IPP 2.0-to-AppleTalk
// printer bridge. Consumed uniformly by `AfterTalkCLI`, `AfterTalkGUI`, and `AfterTalkMCP`.
//
// Specification references:
// - RFC 8011 (IPP/1.1 Model & Semantics): printer URI resource paths, job states
// - PWG 5100.14 (IPP Everywhere) §4.2: `printer-uuid` (`urn:uuid:...`) stability
// - RFC 4122 §4.3: deterministic UUID formatting (`xxxxxxxx-xxxx-5xxx-xxxx-xxxxxxxxxxxx`)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import PAPProtocol

// MARK: - Bridged Printer Configuration

/// Configuration for a single AppleTalk printer exposed over AirPrint / IPP 2.0.
///
/// Each enabled entry is published at HTTP path `/printers/<slug>` and advertised over
/// Bonjour (`_ipp._tcp` + `_universal._sub._ipp._tcp` subtype) with its deterministic
/// RFC 4122 UUID so iOS, iPadOS, and macOS clients recognize the printer stably across restarts.
public struct AirPrintBridgedPrinterConfig: Codable, Equatable, Hashable, Sendable, Identifiable {
    /// Stable URL slug (e.g. `"office-laserwriter"`), used in `/printers/<slug>` and Bonjour `rp=`.
    public var id: String
    /// Human-readable printer name advertised over Bonjour (`ty=`) and IPP `printer-name`.
    public var displayName: String
    /// AppleTalk target: NBP name (`"LaserWriter"`, `"Office:ImageWriter@*"`) or `net.node.socket`.
    public var appleTalkTarget: String
    /// Classic AppleTalk printer family governing the wire-format rendering pipeline.
    public var printerType: ClassicPrinterType
    /// AppleTalk NBP zone (default `"*"`).
    public var zone: String
    /// Optional cached `net.node.socket` display/direct address from NBP discovery.
    public var address: String
    /// The network on which the printer was found, looked at first. Any network can have it if this is empty.
    public var interface: String
    /// Whether this printer supports color printing (`Color=T`, `SRGB24`, 4-color ribbon/CMYK).
    public var colorSupported: Bool
    /// Whether this printer is actively shared via AirPrint ("Share via AirPrint" toggle).
    public var enabled: Bool

    /// Create a bridged AppleTalk printer configuration.
    public init(
        id: String? = nil,
        displayName: String,
        appleTalkTarget: String,
        printerType: ClassicPrinterType = .laserWriter,
        zone: String = "*",
        address: String = "",
        interface: String = "",
        colorSupported: Bool? = nil,
        enabled: Bool = true
    ) {
        let cleanDisplay = Self.trimWhitespace(displayName)
        let cleanTarget = Self.trimWhitespace(appleTalkTarget)
        let effectiveName = cleanDisplay.isEmpty ? (cleanTarget.isEmpty ? printerType.displayName : cleanTarget) : cleanDisplay
        self.displayName = effectiveName
        self.appleTalkTarget = cleanTarget.isEmpty ? effectiveName : cleanTarget
        self.printerType = printerType
        let cleanZone = Self.trimWhitespace(zone)
        self.zone = cleanZone.isEmpty ? "*" : cleanZone
        self.address = Self.trimWhitespace(address)
        self.interface = interface
        // Of the StyleWriters that a Mac shares, this model prints in black only.
        let isBlackOnly = self.appleTalkTarget.lowercased().hasSuffix(":stylewriterii")
        self.colorSupported = colorSupported ?? (!isBlackOnly && Self.defaultColorSupport(for: printerType))
        self.enabled = enabled
        let requestedSlug = id.map { Self.makeSlug($0) } ?? ""
        self.id = requestedSlug.isEmpty ? Self.makeSlug(effectiveName) : requestedSlug
    }

    /// URL resource path without leading slash (e.g. `"printers/office-laserwriter"`),
    /// matching Bonjour `rp=` conventions (RFC 6763 / Apple Bonjour Printing Spec).
    public var resourcePath: String {
        "printers/\(id)"
    }

    /// Deterministic lowercase RFC 4122 UUID derived from this printer's slug, AppleTalk target,
    /// and printer family so iOS/macOS AirPrint remembers the same printer across restarts.
    public var deterministicUUID: String {
        Self.deriveUUID(seed: "aftertalk:airprint:\(id):\(appleTalkTarget):\(printerType.rawValue)")
    }

    /// Default color capability hint for each classic printer family.
    public static func defaultColorSupport(for type: ClassicPrinterType) -> Bool {
        switch type {
        case .laserWriter, .laserWriter300: return false
        case .imageWriterII, .imageWriterLQ, .deskWriter, .styleWriter, .epsonStylus, .epsonShared, .colorStyleWriter6500: return true
        }
    }

    /// Convert an arbitrary printer name into a clean lowercase URL slug (`a-z`, `0-9`, `-`).
    public static func makeSlug(_ raw: String) -> String {
        var out = ""
        var prevDash = false
        for scalar in raw.lowercased().unicodeScalars {
            if (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || (scalar.value >= 0x30 && scalar.value <= 0x39) {
                out.unicodeScalars.append(scalar)
                prevDash = false
            } else if !prevDash && !out.isEmpty {
                out.append("-")
                prevDash = true
            }
        }
        while out.last == "-" {
            out.removeLast()
        }
        return out.isEmpty ? "printer" : String(out.prefix(48))
    }

    /// Derive a deterministic canonical RFC 4122 UUID (`8-4-4-4-12` lowercase hex) using
    /// dual 64-bit FNV-1a hashes with version `5` (`0x50`) and RFC 4122 variant (`0x80`) bits set.
    public static func deriveUUID(seed: String) -> String {
        func fnv64(_ input: String, basis: UInt64) -> UInt64 {
            var h = basis
            for b in input.utf8 {
                h ^= UInt64(b)
                h = h &* 0x0000_0100_0000_01b3
            }
            return h
        }
        let hi = fnv64(seed, basis: 0xcbf2_9ce4_8422_2325)
        let lo = fnv64("v2:\(seed)", basis: 0x8422_2325_cbf2_9ce4)

        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 {
            bytes[i] = UInt8((hi >> ((7 - i) * 8)) & 0xFF)
            bytes[8 + i] = UInt8((lo >> ((7 - i) * 8)) & 0xFF)
        }
        // RFC 4122 §4.1.3 version 5 + variant 10xx.
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80

        let hex: [Character] = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "a", "b", "c", "d", "e", "f"]
        var chars: [Character] = []
        chars.reserveCapacity(36)
        for (i, b) in bytes.enumerated() {
            if i == 4 || i == 6 || i == 8 || i == 10 {
                chars.append("-")
            }
            chars.append(hex[Int(b >> 4)])
            chars.append(hex[Int(b & 0x0F)])
        }
        return String(chars)
    }

    private static func trimWhitespace(_ value: String) -> String {
        let trimmed = value.unicodeScalars
            .drop(while: { $0.properties.isWhitespace })
            .reversed()
            .drop(while: { $0.properties.isWhitespace })
            .reversed()
        return String(String.UnicodeScalarView(trimmed))
    }
}

// MARK: - Bridge Configuration & Errors

/// Validation errors thrown when constructing an ``AirPrintBridgeConfiguration``.
public enum AirPrintConfigError: Error, Equatable, Sendable, CustomStringConvertible {
    case noPrintersConfigured
    case duplicatePrinterSlug(String)
    case invalidPort(Int)

    public var description: String {
        switch self {
        case .noPrintersConfigured:
            return "Select or specify at least one AppleTalk printer to share via AirPrint."
        case .duplicatePrinterSlug(let slug):
            return "Duplicate AirPrint printer slug '\(slug)'."
        case .invalidPort(let port):
            return "Invalid AirPrint IPP TCP port \(port) (expected 0–65535)."
        }
    }
}

#if !os(WASI)
extension AirPrintConfigError: LocalizedError {
    public var errorDescription: String? { description }
}
#endif

/// Unified configuration for AfterTalk's AirPrint / IPP 2.0-to-AppleTalk bridge, shared across
/// `AfterTalkCLI` (`aft print airprint`), `AfterTalkGUI` (Settings → Printing → AirPrint Bridge),
/// and `AfterTalkMCP` (`service_start kind=airprint_bridge`).
public struct AirPrintBridgeConfiguration: Codable, Equatable, Sendable {
    /// Canonical single-source-of-truth defaults for the AirPrint bridge.
    public enum Defaults {
        /// Bind on all local interfaces so iOS/iPadOS/macOS devices on the LAN can reach IPP.
        public static let bindHost = "0.0.0.0"
        /// Default non-privileged IPP TCP port (avoids root requirement & CUPS port 631 collisions;
        /// Bonjour `_ipp._tcp` SRV records automatically advertise the exact bound port to AirPrint).
        public static let port: UInt16 = 8631
        /// Advertise bridged printers via Bonjour (`_ipp._tcp` + `_universal._sub._ipp._tcp`).
        public static let enableBonjour = true
        /// Default AppleTalk zone for NBP lookup.
        public static let zone = "*"
        /// Maximum incoming IPP HTTP request body size (64 MiB for high-DPI multi-page AirPrint raster jobs).
        public static let maxRequestBodyBytes = 64 * 1024 * 1024
    }

    /// Local IP/hostname to bind the SwiftNIO HTTP/IPP listener to.
    public var bindHost: String
    /// Local TCP port for the HTTP/IPP listener (`0` picks an ephemeral port).
    public var port: UInt16
    /// Whether to advertise each bridged printer over Bonjour / DNS-SD (`_ipp._tcp` + `_universal`).
    public var enableBonjour: Bool
    /// Default AppleTalk zone for resolving NBP targets.
    public var zone: String
    /// Maximum incoming HTTP/IPP request body size in bytes.
    public var maxRequestBodyBytes: Int
    /// Ordered list of bridged AppleTalk printers (only `enabled == true` printers are published).
    public var printers: [AirPrintBridgedPrinterConfig]

    /// Create a bridge configuration with normalized slugs.
    public init(
        bindHost: String = Defaults.bindHost,
        port: UInt16 = Defaults.port,
        enableBonjour: Bool = Defaults.enableBonjour,
        zone: String = Defaults.zone,
        maxRequestBodyBytes: Int = Defaults.maxRequestBodyBytes,
        printers: [AirPrintBridgedPrinterConfig] = []
    ) {
        let trimmedHost = airPrintTrimWhitespace(bindHost)
        self.bindHost = trimmedHost.isEmpty ? Defaults.bindHost : trimmedHost
        self.port = port
        self.enableBonjour = enableBonjour
        let trimmedZone = airPrintTrimWhitespace(zone)
        self.zone = trimmedZone.isEmpty ? Defaults.zone : trimmedZone
        self.maxRequestBodyBytes = max(65_536, maxRequestBodyBytes)
        self.printers = Self.deduplicateSlugs(printers)
    }

    /// Enabled printers currently shared via AirPrint.
    public var activePrinters: [AirPrintBridgedPrinterConfig] {
        printers.filter(\.enabled)
    }

    /// Build a validated ``AirPrintBridgeConfiguration`` from optional fields.
    ///
    /// Throws for an enabled printer that AfterTalk has no driver for (``PrinterDrivers``), so that
    /// AirPrint never offers a printer whose jobs would all fail.
    public static func build(
        bindHost: String? = nil,
        port: UInt16 = Defaults.port,
        enableBonjour: Bool = Defaults.enableBonjour,
        zone: String? = nil,
        maxRequestBodyBytes: Int = Defaults.maxRequestBodyBytes,
        printers: [AirPrintBridgedPrinterConfig],
        requireActivePrinters: Bool = true
    ) throws -> AirPrintBridgeConfiguration {
        let cfg = AirPrintBridgeConfiguration(
            bindHost: bindHost ?? Defaults.bindHost,
            port: port,
            enableBonjour: enableBonjour,
            zone: zone ?? Defaults.zone,
            maxRequestBodyBytes: maxRequestBodyBytes,
            printers: printers
        )
        if requireActivePrinters && cfg.activePrinters.isEmpty {
            throw AirPrintConfigError.noPrintersConfigured
        }
        for printer in cfg.activePrinters {
            _ = try PrinterDrivers.driver(for: printer.printerType)
        }
        return cfg
    }

    /// Ensure every printer in `list` has a unique URL slug by appending `-2`, `-3`, etc. on collision.
    public static func deduplicateSlugs(_ list: [AirPrintBridgedPrinterConfig]) -> [AirPrintBridgedPrinterConfig] {
        var used: Set<String> = []
        var result: [AirPrintBridgedPrinterConfig] = []
        result.reserveCapacity(list.count)
        for var item in list {
            let base = AirPrintBridgedPrinterConfig.makeSlug(item.id)
            var candidate = base
            var suffix = 2
            while used.contains(candidate) {
                candidate = "\(base)-\(suffix)"
                suffix += 1
            }
            used.insert(candidate)
            item.id = candidate
            result.append(item)
        }
        return result
    }
}

// MARK: - IPP Job State & Lifecycle Events

/// RFC 8011 §4.3.7 `job-state` enumeration values (`3...9`).
public enum IPPJobState: Int32, Codable, Equatable, Sendable {
    case pending = 3
    case pendingHeld = 4
    case processing = 5
    case processingStopped = 6
    case canceled = 7
    case aborted = 8
    case completed = 9

    /// Corresponding standard RFC 8011 §4.3.8 `job-state-reasons` keyword.
    public var defaultReason: String {
        switch self {
        case .pending: return "none"
        case .pendingHeld: return "job-incoming"
        case .processing: return "job-printing"
        case .processingStopped: return "job-stopped"
        case .canceled: return "job-canceled-by-user"
        case .aborted: return "aborted-by-system"
        case .completed: return "job-completed-successfully"
        }
    }

    /// True once the job has reached a terminal IPP state (`canceled`, `aborted`, or `completed`).
    public var isTerminal: Bool {
        self == .canceled || self == .aborted || self == .completed
    }
}

/// Lifecycle notification emitted by ``AirPrintBridge`` / ``AirPrintIPPServer`` when an AirPrint
/// client submits, renders, forwards, completes, or cancels a print job.
public struct AirPrintJobEvent: Equatable, Sendable {
    /// IPP numeric `job-id`.
    public let jobID: Int32
    /// Stable UUID correlating updates to the same job across UI tables.
    public let recordID: UUID
    /// Bridged printer slug (`id`).
    public let printerSlug: String
    /// Human-readable target printer name.
    public let printerName: String
    /// Target Classic AppleTalk printer family.
    public let printerType: ClassicPrinterType
    /// Client-supplied `job-name` (or fallback).
    public let jobName: String
    /// Client-supplied `requesting-user-name` or remote IP.
    public let requestingUser: String
    /// Client remote IP address.
    public let remoteAddress: String
    /// Detected or declared MIME document format (e.g. `"image/urf"`, `"application/pdf"`).
    public let documentFormat: String
    /// Incoming document payload byte count.
    public let incomingBytes: Int
    /// Rendered vintage printer wire stream byte count (once rendered).
    public let forwardedBytes: Int
    /// Current RFC 8011 job state.
    public let state: IPPJobState
    /// Human-readable status or error detail.
    public let detail: String
    /// Timestamp of this event.
    public let timestamp: Date

    public init(
        jobID: Int32,
        recordID: UUID,
        printerSlug: String,
        printerName: String,
        printerType: ClassicPrinterType,
        jobName: String,
        requestingUser: String,
        remoteAddress: String,
        documentFormat: String,
        incomingBytes: Int,
        forwardedBytes: Int = 0,
        state: IPPJobState,
        detail: String,
        timestamp: Date = Date()
    ) {
        self.jobID = jobID
        self.recordID = recordID
        self.printerSlug = printerSlug
        self.printerName = printerName
        self.printerType = printerType
        self.jobName = jobName
        self.requestingUser = requestingUser
        self.remoteAddress = remoteAddress
        self.documentFormat = documentFormat
        self.incomingBytes = incomingBytes
        self.forwardedBytes = forwardedBytes
        self.state = state
        self.detail = detail
        self.timestamp = timestamp
    }
}

// MARK: - Pure-Swift Whitespace Trimming (FoundationEssentials / WASI Safe)

/// Trim leading and trailing whitespace and newline characters without relying on
/// `Foundation.CharacterSet` (unavailable under WASI `FoundationEssentials`).
internal func airPrintTrimWhitespace(_ string: String) -> String {
    var start = string.startIndex
    var end = string.endIndex
    while start < end, string[start].isWhitespace || string[start].isNewline {
        start = string.index(after: start)
    }
    while end > start {
        let prev = string.index(before: end)
        if string[prev].isWhitespace || string[prev].isNewline {
            end = prev
        } else {
            break
        }
    }
    return String(string[start..<end])
}
