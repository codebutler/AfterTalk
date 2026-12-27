// TimeServerConfiguration.swift
// TimeServer
//
// Shared single-source-of-truth configuration builder and defaults for AfterTalk's
// Network Time Server (Classic Mac TimeLord over AppleTalk ATP + RFC 4330 SNTP/NTP),
// consumed by `AfterTalkCLI`, `AfterTalkGUI`, and `AfterTalkMCP`.
//
// Specification references:
// - University of Melbourne `Timelord 1.4` (`DRVR 45 @ 0x04b0`) & `tardis 1.6` (`NETW 128 @ 0x02aa`):
//   default local wall-clock epoch mode and standalone ATP socket `204` (`0xCC`).
// - RFC 4330 §4 & §6 / RFC 5905 §8: SNTP UDP port `123`, stratum `1`, Reference ID `"LOCL"`.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Validation errors thrown when constructing a ``TimeServerServiceConfiguration``.
public enum TimeServerConfigError: Error, CustomStringConvertible, Equatable, Sendable {
    case noProtocolsEnabled
    case invalidTimeZoneMode(String)

    public var description: String {
        switch self {
        case .noProtocolsEnabled:
            return "Enable at least one time protocol (TimeLord or SNTP)."
        case .invalidTimeZoneMode(let raw):
            return "Invalid TimeLord timezone mode '\(raw)'. Expected 'local' or 'gmt'."
        }
    }
}

#if !os(WASI)
extension TimeServerConfigError: LocalizedError {
    public var errorDescription: String? { description }
}
#endif

/// Unified Network Time Server configuration covering both AppleTalk ATP TimeLord and
/// IPv4 UDP RFC 4330 SNTP, shared across `AfterTalkCLI`, `AfterTalkGUI`, and `AfterTalkMCP`.
public struct TimeServerServiceConfiguration: Sendable, Equatable {
    /// Canonical defaults aligned with verified Classic Mac OS behavior (`Timelord 1.4` / `tardis 1.6`)
    /// and RFC 4330 §4.
    public enum Defaults {
        public static let enableTimeLord = true
        public static let enableSNTP = true
        public static let zone = "*"
        /// Authentic default matching `Timelord 1.4` (`DRVR 45 @ 0x04b0`) and `tardis 1.6` (`_SetDateTime`).
        public static let timeZoneMode: TimeLordTimeZoneMode = .local
        public static let standaloneSocket: UInt8 = TimeLordConstants.defaultStandaloneSocket
        public static let sntpHost = "0.0.0.0"
        public static let sntpPort: UInt16 = SNTPConstants.defaultPort
        public static let sntpStratum: UInt8 = SNTPConstants.defaultStratum
        public static let sntpReferenceID: UInt32 = SNTPConstants.referenceIDLocal
    }

    public var enableTimeLord: Bool
    public var enableSNTP: Bool
    public var serverName: String
    public var zone: String
    public var timeZoneMode: TimeLordTimeZoneMode
    /// Optional explicit DDP socket for TimeLord (nil -> dynamic or ``Defaults/standaloneSocket`` = `204`).
    public var socket: UInt8?
    public var sntpHost: String
    public var sntpPort: UInt16
    public var sntpStratum: UInt8
    public var sntpReferenceID: UInt32

    public init(
        enableTimeLord: Bool = Defaults.enableTimeLord,
        enableSNTP: Bool = Defaults.enableSNTP,
        serverName: String = TimeLordServerConfiguration.defaultServerName(),
        zone: String = Defaults.zone,
        timeZoneMode: TimeLordTimeZoneMode = Defaults.timeZoneMode,
        socket: UInt8? = nil,
        sntpHost: String = Defaults.sntpHost,
        sntpPort: UInt16 = Defaults.sntpPort,
        sntpStratum: UInt8 = Defaults.sntpStratum,
        sntpReferenceID: UInt32 = Defaults.sntpReferenceID
    ) {
        self.enableTimeLord = enableTimeLord
        self.enableSNTP = enableSNTP
        let trimmedName = Self.trimWhitespace(serverName)
        self.serverName = trimmedName.isEmpty ? TimeLordServerConfiguration.defaultServerName() : trimmedName
        let trimmedZone = Self.trimWhitespace(zone)
        self.zone = trimmedZone.isEmpty ? Defaults.zone : trimmedZone
        self.timeZoneMode = timeZoneMode
        self.socket = socket
        let trimmedHost = Self.trimWhitespace(sntpHost)
        self.sntpHost = trimmedHost.isEmpty ? Defaults.sntpHost : trimmedHost
        self.sntpPort = sntpPort
        self.sntpStratum = sntpStratum
        self.sntpReferenceID = sntpReferenceID
    }

    /// Effective standalone DDP socket for opening `AppleTalkDatagramOpener` (`socket ?? 204`).
    public var resolvedTimeLordSocket: UInt8 {
        socket ?? Defaults.standaloneSocket
    }

    /// Parse a TimeLord timezone token (`"local"`, `"gmt"`, `"utc"`).
    public static func parseTimeZoneMode(_ raw: String) throws -> TimeLordTimeZoneMode {
        switch Self.trimWhitespace(raw).lowercased() {
        case "local", "wall", "wallclock":
            return .local
        case "gmt", "utc":
            return .gmt
        default:
            throw TimeServerConfigError.invalidTimeZoneMode(raw)
        }
    }

    /// Build a validated ``TimeServerServiceConfiguration``.
    public static func build(
        enableTimeLord: Bool = Defaults.enableTimeLord,
        enableSNTP: Bool = Defaults.enableSNTP,
        serverName: String? = nil,
        zone: String? = nil,
        timeZoneMode: TimeLordTimeZoneMode = Defaults.timeZoneMode,
        socket: UInt8? = nil,
        sntpHost: String? = nil,
        sntpPort: UInt16 = Defaults.sntpPort,
        sntpStratum: UInt8 = Defaults.sntpStratum,
        sntpReferenceID: UInt32 = Defaults.sntpReferenceID
    ) throws -> TimeServerServiceConfiguration {
        guard enableTimeLord || enableSNTP else {
            throw TimeServerConfigError.noProtocolsEnabled
        }
        return TimeServerServiceConfiguration(
            enableTimeLord: enableTimeLord,
            enableSNTP: enableSNTP,
            serverName: serverName ?? TimeLordServerConfiguration.defaultServerName(),
            zone: zone ?? Defaults.zone,
            timeZoneMode: timeZoneMode,
            socket: socket,
            sntpHost: sntpHost ?? Defaults.sntpHost,
            sntpPort: sntpPort,
            sntpStratum: sntpStratum,
            sntpReferenceID: sntpReferenceID
        )
    }

    /// Materialize ``TimeLordServerConfiguration`` for ``TimeLordServer``.
    public func buildTimeLordConfiguration() -> TimeLordServerConfiguration {
        TimeLordServerConfiguration(
            serverName: serverName,
            zone: zone,
            timeZoneMode: timeZoneMode,
            socket: socket
        )
    }

    #if !os(WASI)
    /// Materialize ``SNTPServerConfiguration`` for ``SNTPServer``.
    public func buildSNTPConfiguration() -> SNTPServerConfiguration {
        SNTPServerConfiguration(
            host: sntpHost,
            port: sntpPort,
            stratum: sntpStratum,
            referenceID: sntpReferenceID
        )
    }
    #endif

    private static func trimWhitespace(_ value: String) -> String {
        let scalars = value.unicodeScalars
            .drop(while: { $0.properties.isWhitespace })
            .reversed()
            .drop(while: { $0.properties.isWhitespace })
            .reversed()
        return String(String.UnicodeScalarView(scalars))
    }
}
