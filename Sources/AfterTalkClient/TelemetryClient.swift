// TelemetryClient.swift
// AfterTalkClient
//
// Cross-platform (macOS & Linux) privacy-preserving TelemetryDeck Ingest API v3
// client for anonymous launch telemetry.

public import Foundation
import Logging
#if !os(WASI)
import Crypto
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// MARK: - Configuration

/// Configuration for the TelemetryDeck Ingest API v3 client.
///
/// Implements the TelemetryDeck Ingest API v3 specification
/// (`POST https://nom.telemetrydeck.com/v3/{namespace}/`, flat JSON array of
/// event objects, `Content-Type: application/json; charset=utf-8`).
///
/// References:
/// - TelemetryDeck Ingest API v3: `https://telemetrydeck.com/docs/ingest/v3/`
/// - TelemetryDeck Default Parameters: `https://telemetrydeck.com/docs/ingest/default-parameters/`
public struct TelemetryConfig: Sendable, Equatable {
    /// Default AfterTalk TelemetryDeck application identifier.
    public static let defaultAppID = "1D260624-EF41-4597-B670-4B77114BAC0B"

    /// Default AfterTalk TelemetryDeck organization namespace.
    public static let defaultNamespace = "com.codebutler"

    /// Default TelemetryDeck ingestion server base URL.
    public static let defaultAPIBaseURL = URL(string: "https://nom.telemetrydeck.com")!

    /// TelemetryDeck application identifier from the dashboard.
    public let appID: String

    /// Organization namespace routed in the v3 ingest URL path (`/v3/{namespace}/`).
    public let namespace: String

    /// Base URL for the TelemetryDeck ingestion server.
    public let apiBaseURL: URL

    /// Optional client-side salt appended to the raw install identifier before SHA-256 hashing.
    public let salt: String

    /// Whether emitted events carry `isTestMode: "true"` (excluded from production queries).
    public let isTestMode: Bool

    /// Network timeout in seconds for a single telemetry POST request.
    public let timeoutSeconds: Int

    /// Default AfterTalk production/debug telemetry configuration.
    public static var afterTalk: TelemetryConfig {
        #if DEBUG
        let testMode = true
        #else
        let testMode = false
        #endif
        return TelemetryConfig(
            appID: defaultAppID,
            namespace: defaultNamespace,
            apiBaseURL: defaultAPIBaseURL,
            salt: "",
            isTestMode: testMode,
            timeoutSeconds: 5
        )
    }

    /// Creates a TelemetryDeck Ingest API v3 configuration.
    public init(
        appID: String = TelemetryConfig.defaultAppID,
        namespace: String = TelemetryConfig.defaultNamespace,
        apiBaseURL: URL = TelemetryConfig.defaultAPIBaseURL,
        salt: String = "",
        isTestMode: Bool = false,
        timeoutSeconds: Int = 5
    ) {
        self.appID = appID
        self.namespace = namespace
        self.apiBaseURL = apiBaseURL
        self.salt = salt
        self.isTestMode = isTestMode
        self.timeoutSeconds = max(1, timeoutSeconds)
    }

    /// Constructs the validated TelemetryDeck Ingest API v3 events endpoint URL
    /// (`{apiBaseURL}/v3/{namespace}/`).
    ///
    /// Per TelemetryDeck Ingest API v3:
    /// - `appID` must be non-empty.
    /// - `namespace` must be non-empty, contain only ASCII letters, digits, `.`, `_`, or `-`,
    ///   and must not be `"w"` (which is reserved for the web events endpoint `/v3/w/`).
    public func validatedEndpointURL() throws -> URL {
        let trimmedAppID = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAppID.isEmpty else {
            throw TelemetryError.invalidConfiguration("TelemetryDeck appID must not be empty.")
        }

        let trimmedNamespace = namespace.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedNamespace.isEmpty else {
            throw TelemetryError.invalidConfiguration("TelemetryDeck namespace must not be empty.")
        }
        guard TelemetryIdentifier.isValid(trimmedNamespace) else {
            throw TelemetryError.invalidConfiguration(
                "TelemetryDeck namespace may only contain ASCII letters, digits, '.', '_', and '-'."
            )
        }
        guard trimmedNamespace != "w" else {
            throw TelemetryError.invalidConfiguration(
                "TelemetryDeck namespace 'w' is reserved for the web events endpoint."
            )
        }

        var baseString = apiBaseURL.absoluteString
        if !baseString.hasSuffix("/") {
            baseString += "/"
        }
        guard let url = URL(string: baseString + "v3/\(trimmedNamespace)/") else {
            throw TelemetryError.invalidConfiguration("Failed to construct TelemetryDeck endpoint URL.")
        }
        return url
    }
}

// MARK: - Errors & Results

/// Errors raised during telemetry configuration, encoding, or HTTP delivery.
public enum TelemetryError: Error, Sendable, Equatable, LocalizedError {
    case invalidConfiguration(String)
    case unsupportedPlatform
    case invalidResponse(String)
    case httpFailure(statusCode: Int)
    case transportError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let message): return message
        case .unsupportedPlatform: return "Telemetry transport is not available on this platform."
        case .invalidResponse(let message): return message
        case .httpFailure(let code): return "TelemetryDeck ingest returned HTTP \(code)."
        case .transportError(let message): return message
        }
    }
}

/// Outcome returned by ``TelemetryClient/sendAppOpenedIfAllowed(surface:environment:isDebugBuild:)``
/// and ``TelemetryClient/sendHeartbeatIfAllowed(surface:environment:isDebugBuild:)``.
public enum TelemetrySendResult: Sendable, Equatable {
    /// Telemetry was suppressed by user opt-out, environment variables, or debug build policy.
    case skipped(reason: String)
    /// Event was accepted by TelemetryDeck (HTTP 2xx).
    case sent(statusCode: Int)
    /// Event could not be delivered (swallowed silently in production app code).
    case failed(String)
}

// MARK: - Key / Identifier Validation

/// Validates and sanitizes keys and event types per TelemetryDeck Ingest API v3.
///
/// Per TelemetryDeck Ingest API v3 ("Custom Parameters" & "Responses"):
/// Event `type`, `namespace`, and all top-level parameter keys may only contain
/// ASCII letters (`A-Z`, `a-z`), digits (`0-9`), `.`, `_`, and `-`. Any other
/// character causes the ingestion server to reject the entire batch with HTTP 422.
public enum TelemetryIdentifier {
    /// Returns `true` iff `value` is non-empty and consists solely of allowed v3 identifier scalars.
    public static func isValid(_ value: String) -> Bool {
        !value.isEmpty && value.unicodeScalars.allSatisfy(isAllowed)
    }

    /// Replaces any disallowed Unicode scalar with `_`.
    public static func sanitized(_ value: String) -> String {
        String(String.UnicodeScalarView(value.unicodeScalars.map { isAllowed($0) ? $0 : "_" }))
    }

    private static func isAllowed(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "A"..."Z", "a"..."z", "0"..."9", ".", "_", "-":
            return true
        default:
            return false
        }
    }
}

// MARK: - Typed Parameter Values & Event Codec

/// Typed JSON primitive value supported as a top-level parameter in TelemetryDeck Ingest API v3.
///
/// Per TelemetryDeck Ingest API v3, parameter values retain their native JSON types
/// (`string`, `int`, `double`, `bool`) rather than being coerced to strings.
public enum TelemetryParameterValue: Sendable, Codable, Equatable, Hashable {
    case string(String)
    case int(Int64)
    case double(Double)
    case bool(Bool)

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let intValue = try? container.decode(Int64.self) {
            self = .int(intValue)
        } else if let doubleValue = try? container.decode(Double.self) {
            self = .double(doubleValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported TelemetryParameterValue JSON type"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .bool(let value):
            try container.encode(value)
        }
    }
}

/// Coarse runtime surface identifying whether telemetry originates from the
/// AfterTalk desktop app or a long-running headless `aft` server/daemon.
///
/// Intentionally limited to two static categories with zero PII (no subcommand
/// arguments, hostnames, paths, AppleTalk zones, or usernames).
public enum TelemetrySurface: String, Sendable, Codable, Equatable, Hashable {
    /// AfterTalk desktop GUI application (`macOS` / `Linux`).
    case gui = "gui"
    /// Long-running headless `aft` CLI server or daemon process.
    case cliServer = "cli-server"
}

/// A single flat TelemetryDeck Ingest API v3 event.
///
/// Wire layout (TelemetryDeck Ingest API v3, `POST /v3/{namespace}/`):
/// Each request body is a JSON array of flat objects where required metadata
/// (`appID`, `clientUser`, `receivedAt`), optional standard fields (`type`,
/// `sessionID`, `isTestMode`), and `TelemetryDeck.*` parameters all live at
/// the top level of each object (no nested `payload` dictionary).
public struct TelemetryEvent: Sendable, Equatable {
    /// Standard TelemetryDeck session-start event type used by built-in dashboards.
    public static let sessionStartedType = "TelemetryDeck.Session.started"

    /// Dot-separated periodic heartbeat event type emitted every 24 hours by
    /// long-running AfterTalk desktop sessions and headless `aft` servers.
    ///
    /// Keeps launch counts on `TelemetryDeck.Session.started` accurate while ensuring
    /// long-running installations remain represented in daily/monthly active counts
    /// via `clientUser` per TelemetryDeck Ingest API v3 conventions.
    public static let heartbeatType = "app.heartbeat"

    /// Application ID (uppercased by TelemetryDeck on ingest).
    public let appID: String

    /// Pre-hashed anonymous user identifier (double-salted & hashed server-side by TelemetryDeck).
    public let clientUser: String

    /// Event type name (e.g. `"TelemetryDeck.Session.started"`).
    public let type: String

    /// Per-launch random session identifier.
    public let sessionID: String

    /// UTC timestamp when the event was created (required by Ingest API v3).
    public let receivedAt: Date

    /// Test-mode flag, serialized on the wire as `"true"` or `"false"` per Ingest API v3.
    public let isTestMode: Bool

    /// Additional top-level parameters (e.g. `TelemetryDeck.Device.*`, `TelemetryDeck.AppInfo.*`).
    public let parameters: [String: TelemetryParameterValue]

    /// Creates a TelemetryDeck Ingest API v3 event.
    public init(
        appID: String,
        clientUser: String,
        type: String = TelemetryEvent.sessionStartedType,
        sessionID: String = UUID().uuidString,
        receivedAt: Date = Date(),
        isTestMode: Bool = false,
        parameters: [String: TelemetryParameterValue] = [:]
    ) {
        self.appID = appID
        self.clientUser = clientUser
        self.type = type
        self.sessionID = sessionID
        self.receivedAt = receivedAt
        self.isTestMode = isTestMode
        self.parameters = parameters
    }

    /// Converts the event into the flat key-value dictionary expected by TelemetryDeck Ingest API v3.
    ///
    /// Core fields (`appID`, `clientUser`, `receivedAt`, `type`, `sessionID`, `isTestMode`) always
    /// take precedence over custom parameters, and any parameter key with disallowed characters is
    /// sanitized to prevent HTTP 422 batch rejections.
    public func ingestFields() -> [String: TelemetryParameterValue] {
        var fields: [String: TelemetryParameterValue] = [:]

        // First insert already-valid keys, then sanitized fallbacks for non-conforming keys.
        for (key, value) in parameters where TelemetryIdentifier.isValid(key) {
            fields[key] = value
        }
        for (key, value) in parameters.sorted(by: { $0.key < $1.key }) where !TelemetryIdentifier.isValid(key) {
            let sanitizedKey = TelemetryIdentifier.sanitized(key)
            guard !sanitizedKey.isEmpty, fields[sanitizedKey] == nil else { continue }
            fields[sanitizedKey] = value
        }

        // Core TelemetryDeck Ingest API v3 fields.
        fields["appID"] = .string(appID)
        fields["clientUser"] = .string(clientUser)
        fields["receivedAt"] = .string(Self.formatISO8601UTC(receivedAt))
        let sanitizedType = TelemetryIdentifier.sanitized(type)
        if !sanitizedType.isEmpty {
            fields["type"] = .string(sanitizedType)
        }
        fields["sessionID"] = .string(sessionID)
        // Per TelemetryDeck Ingest API v3, `isTestMode` is encoded as the string `"true"` or `"false"`.
        fields["isTestMode"] = .string(isTestMode ? "true" : "false")
        return fields
    }

    /// Encodes a batch of events as a UTF-8 JSON array for `POST /v3/{namespace}/`.
    public static func encodeBatchJSON(_ events: [TelemetryEvent]) throws -> Data {
        let payload = events.map { $0.ingestFields() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(payload)
    }

    /// Formats a `Date` as an ISO-8601 UTC string with fractional seconds (`yyyy-MM-dd'T'HH:mm:ss.SSSZ`),
    /// matching TelemetryDeck Ingest API v3's required `receivedAt` format.
    public static func formatISO8601UTC(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

// MARK: - Device & App Context

/// Coarse, non-identifying operating system and app version metadata sent with launch pings.
///
/// Intentionally omits hardware model identifiers, screen resolution, locale, timezone,
/// hostnames, usernames, and network configuration to minimize fingerprinting surface.
/// Uses standard `TelemetryDeck.Device.*`, `TelemetryDeck.AppInfo.*`, and
/// `TelemetryDeck.RunContext.*` parameter names so TelemetryDeck's built-in dashboards
/// populate automatically.
public struct TelemetryDeviceContext: Sendable, Equatable {
    /// Base OS name (`"macOS"`, `"Linux"`, `"Windows"`, or `"Unknown"`).
    public let operatingSystem: String

    /// Platform identifier (`"macOS"`, `"Linux"`, `"Windows"`, or `"Unknown"`).
    public let platform: String

    /// Full coarse OS version string (e.g. `"macOS 26.0.0"` or `"Ubuntu 24.04"`).
    public let systemVersion: String

    /// Major OS version label (e.g. `"macOS 26"` or `"Ubuntu 24"`).
    public let systemMajorVersion: String

    /// Major.minor OS version label (e.g. `"macOS 26.0"` or `"Ubuntu 24.04"`).
    public let systemMajorMinorVersion: String

    /// Normalized CPU architecture (`"arm64"`, `"x86_64"`, etc.).
    public let architecture: String

    /// App marketing version string (e.g. `"1.0"`).
    public let appVersion: String

    /// Optional app build number string (e.g. `"42"`).
    public let buildNumber: String?

    /// Whether the running binary was compiled in `DEBUG` configuration.
    public let isDebug: Bool

    /// Coarse runtime surface (`"gui"` vs `"cli-server"`).
    public let surface: TelemetrySurface

    /// Creates an explicit device context (useful for deterministic unit testing).
    public init(
        operatingSystem: String,
        platform: String,
        systemVersion: String,
        systemMajorVersion: String,
        systemMajorMinorVersion: String,
        architecture: String,
        appVersion: String,
        buildNumber: String? = nil,
        isDebug: Bool = false,
        surface: TelemetrySurface = .gui
    ) {
        self.operatingSystem = operatingSystem
        self.platform = platform
        self.systemVersion = systemVersion
        self.systemMajorVersion = systemMajorVersion
        self.systemMajorMinorVersion = systemMajorMinorVersion
        self.architecture = architecture
        self.appVersion = appVersion
        self.buildNumber = buildNumber
        self.isDebug = isDebug
        self.surface = surface
    }

    /// Collects coarse metadata for the current host and application bundle.
    public static func current(
        appVersionOverride: String? = nil,
        buildNumberOverride: String? = nil,
        surface: TelemetrySurface = .gui
    ) -> TelemetryDeviceContext {
        #if DEBUG
        let isDebugBuild = true
        #else
        let isDebugBuild = false
        #endif

        let bundleVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        let bundleBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
        let appVersion = (appVersionOverride?.isEmpty == false ? appVersionOverride : nil)
            ?? (bundleVersion?.isEmpty == false ? bundleVersion : nil)
            ?? "dev"
        let buildNumber = (buildNumberOverride?.isEmpty == false ? buildNumberOverride : nil)
            ?? (bundleBuild?.isEmpty == false ? bundleBuild : nil)

        let arch = currentArchitecture()

        #if os(macOS)
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let osName = "macOS"
        return TelemetryDeviceContext(
            operatingSystem: osName,
            platform: osName,
            systemVersion: "\(osName) \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
            systemMajorVersion: "\(osName) \(v.majorVersion)",
            systemMajorMinorVersion: "\(osName) \(v.majorVersion).\(v.minorVersion)",
            architecture: arch,
            appVersion: appVersion,
            buildNumber: buildNumber,
            isDebug: isDebugBuild,
            surface: surface
        )
        #elseif os(Linux)
        let osReleaseText = (try? String(contentsOfFile: "/etc/os-release", encoding: .utf8)) ?? ""
        let parsed = parseLinuxOSRelease(osReleaseText)
        return TelemetryDeviceContext(
            operatingSystem: "Linux",
            platform: "Linux",
            systemVersion: parsed.systemVersion,
            systemMajorVersion: parsed.majorVersion,
            systemMajorMinorVersion: parsed.majorMinorVersion,
            architecture: arch,
            appVersion: appVersion,
            buildNumber: buildNumber,
            isDebug: isDebugBuild,
            surface: surface
        )
        #elseif os(Windows)
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let osName = "Windows"
        return TelemetryDeviceContext(
            operatingSystem: osName,
            platform: osName,
            systemVersion: "\(osName) \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
            systemMajorVersion: "\(osName) \(v.majorVersion)",
            systemMajorMinorVersion: "\(osName) \(v.majorVersion).\(v.minorVersion)",
            architecture: arch,
            appVersion: appVersion,
            buildNumber: buildNumber,
            isDebug: isDebugBuild,
            surface: surface
        )
        #else
        return TelemetryDeviceContext(
            operatingSystem: "Unknown",
            platform: "Unknown",
            systemVersion: "Unknown",
            systemMajorVersion: "Unknown",
            systemMajorMinorVersion: "Unknown",
            architecture: arch,
            appVersion: appVersion,
            buildNumber: buildNumber,
            isDebug: isDebugBuild,
            surface: surface
        )
        #endif
    }

    /// Exports TelemetryDeck standard parameter dictionary (`TelemetryDeck.Device.*`,
    /// `TelemetryDeck.AppInfo.*`, `TelemetryDeck.RunContext.isDebug`, and `surface`).
    public func telemetryParameters() -> [String: TelemetryParameterValue] {
        var params: [String: TelemetryParameterValue] = [
            "TelemetryDeck.AppInfo.version": .string(appVersion),
            "TelemetryDeck.Device.operatingSystem": .string(operatingSystem),
            "TelemetryDeck.Device.platform": .string(platform),
            "TelemetryDeck.Device.systemVersion": .string(systemVersion),
            "TelemetryDeck.Device.systemMajorVersion": .string(systemMajorVersion),
            "TelemetryDeck.Device.systemMajorMinorVersion": .string(systemMajorMinorVersion),
            "TelemetryDeck.Device.architecture": .string(architecture),
            "TelemetryDeck.RunContext.isDebug": .bool(isDebug),
            "surface": .string(surface.rawValue),
        ]
        if let buildNumber, !buildNumber.isEmpty {
            params["TelemetryDeck.AppInfo.buildNumber"] = .string(buildNumber)
            params["TelemetryDeck.AppInfo.versionAndBuildNumber"] = .string("\(appVersion) \(buildNumber)")
        }
        return params
    }

    /// Normalizes the current host CPU architecture across macOS and Linux.
    ///
    /// Maps Linux's `aarch64` to `"arm64"` so macOS and Linux ARM64 devices group
    /// cleanly alongside `"x86_64"` in TelemetryDeck dashboards.
    public static func currentArchitecture() -> String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #elseif arch(arm)
        return "arm"
        #elseif arch(i386)
        return "i386"
        #else
        return "unknown"
        #endif
    }

    /// Parsed coarse Linux distribution strings derived from freedesktop `/etc/os-release`.
    public struct LinuxOSReleaseSummary: Sendable, Equatable {
        public let systemVersion: String
        public let majorVersion: String
        public let majorMinorVersion: String
    }

    /// Parses freedesktop `/etc/os-release` key-value lines into coarse version labels
    /// without using regular expressions.
    ///
    /// Follows the `os-release(5)` shell-assignment format: skips blank lines and `#`
    /// comments, splits on the first `=`, strips matching surrounding single/double quotes,
    /// and unescapes `\"`, `\\`, `\$`, and `` \` `` inside double-quoted values.
    public static func parseLinuxOSRelease(_ contents: String) -> LinuxOSReleaseSummary {
        var fields: [String: String] = [:]
        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"),
                  let eqIdx = line.firstIndex(of: "=") else {
                continue
            }
            let key = String(line[..<eqIdx]).trimmingCharacters(in: .whitespaces)
            let rawValue = String(line[line.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            fields[key] = unquoteOSReleaseValue(rawValue)
        }

        let name = fields["NAME"]?.trimmingCharacters(in: .whitespaces)
        let distroName = (name?.isEmpty == false ? name! : nil) ?? "Linux"
        let versionID = fields["VERSION_ID"]?.trimmingCharacters(in: .whitespaces) ?? ""

        guard !versionID.isEmpty else {
            return LinuxOSReleaseSummary(
                systemVersion: distroName,
                majorVersion: distroName,
                majorMinorVersion: distroName
            )
        }

        let components = versionID.split(separator: ".").map(String.init)
        let major = components.first ?? versionID
        let majorMinor = components.count >= 2 ? "\(components[0]).\(components[1])" : major

        return LinuxOSReleaseSummary(
            systemVersion: "\(distroName) \(versionID)",
            majorVersion: "\(distroName) \(major)",
            majorMinorVersion: "\(distroName) \(majorMinor)"
        )
    }

    /// Unquotes a single `os-release(5)` assignment value.
    private static func unquoteOSReleaseValue(_ raw: String) -> String {
        guard raw.count >= 2 else { return raw }
        if raw.first == "'", raw.last == "'" {
            return String(raw.dropFirst().dropLast())
        }
        if raw.first == "\"", raw.last == "\"" {
            let inner = raw.dropFirst().dropLast()
            var result = ""
            result.reserveCapacity(inner.count)
            var escaping = false
            for ch in inner {
                if escaping {
                    result.append(ch)
                    escaping = false
                } else if ch == "\\" {
                    escaping = true
                } else {
                    result.append(ch)
                }
            }
            if escaping {
                result.append("\\")
            }
            return result
        }
        return raw
    }
}

// MARK: - Preferences & Install Identifier Storage

/// Persistence abstraction for the telemetry opt-out preference and random per-install UUID.
///
/// The install identifier is a randomly generated `UUID` stored only in AfterTalk's own
/// preferences—never derived from hardware serial numbers, MAC addresses, or user accounts.
public protocol TelemetryPreferencesStore: Sendable {
    /// Whether anonymous telemetry is enabled (defaults to `true` until opted out).
    var isTelemetryEnabled: Bool { get set }

    /// Stored random per-install UUID, or `nil` if none has been generated yet.
    var installIdentifier: String? { get set }
}

extension TelemetryPreferencesStore {
    /// Returns the existing random per-install UUID, or generates and persists a new one.
    public mutating func getOrCreateInstallIdentifier() -> String {
        if let existing = installIdentifier, !existing.isEmpty {
            return existing
        }
        let generated = UUID().uuidString
        installIdentifier = generated
        return generated
    }

    /// Clears the persisted install identifier so re-enabling telemetry later starts with a fresh ID.
    public mutating func resetInstallIdentifier() {
        installIdentifier = nil
    }
}

/// `UserDefaults`-backed telemetry preference store shared across macOS and Linux.
public struct UserDefaultsTelemetryPreferencesStore: TelemetryPreferencesStore, @unchecked Sendable {
    /// Default `UserDefaults` key for the opt-out boolean toggle (`true` by default).
    public static let enabledDefaultsKey = "AfterTalkGUI.TelemetryEnabled"

    /// Default `UserDefaults` key for the random per-install UUID.
    public static let installIDDefaultsKey = "AfterTalkGUI.TelemetryInstallID"

    private let defaults: UserDefaults
    private let enabledKey: String
    private let installIDKey: String

    /// Creates a store backed by the given `UserDefaults` suite.
    public init(
        defaults: UserDefaults = .standard,
        enabledKey: String = UserDefaultsTelemetryPreferencesStore.enabledDefaultsKey,
        installIDKey: String = UserDefaultsTelemetryPreferencesStore.installIDDefaultsKey
    ) {
        self.defaults = defaults
        self.enabledKey = enabledKey
        self.installIDKey = installIDKey
    }

    public var isTelemetryEnabled: Bool {
        get {
            // Opt-out model: enabled by default when the key has never been written.
            if defaults.object(forKey: enabledKey) == nil {
                return true
            }
            return defaults.bool(forKey: enabledKey)
        }
        set {
            defaults.set(newValue, forKey: enabledKey)
        }
    }

    public var installIdentifier: String? {
        get {
            defaults.string(forKey: installIDKey)
        }
        set {
            if let newValue, !newValue.isEmpty {
                defaults.set(newValue, forKey: installIDKey)
            } else {
                defaults.removeObject(forKey: installIDKey)
            }
        }
    }
}

/// In-memory ``TelemetryPreferencesStore`` for deterministic unit tests.
public struct InMemoryTelemetryPreferencesStore: TelemetryPreferencesStore, Sendable, Equatable {
    public var isTelemetryEnabled: Bool
    public var installIdentifier: String?

    public init(isTelemetryEnabled: Bool = true, installIdentifier: String? = nil) {
        self.isTelemetryEnabled = isTelemetryEnabled
        self.installIdentifier = installIdentifier
    }
}

// MARK: - Opt-Out & Environment Policy

/// Evaluates whether a telemetry ping should be emitted for the current runtime environment.
///
/// Honors:
/// - User opt-out preference (`isEnabled == false`)
/// - Standard `DO_NOT_TRACK=1` (`https://consoledonottrack.com/`)
/// - `AFTERTALK_NO_TELEMETRY=1`
/// - CI / automated screenshot / Wayland demo / idle purity runs
///   (`CI`, `AFTERTALK_CAPTURE_DIR`, `AFTERTALK_SCREENSHOT_MODE`,
///    `AFTERTALK_WAYLAND_DEMO`, `AFTERTALK_IDLE_PURITY_CHECK`)
/// - Debug build suppression unless `AFTERTALK_TELEMETRY_TEST_MODE=1` is explicitly set
public enum TelemetryEnvironmentPolicy {
    /// Result of evaluating whether telemetry is permitted to send.
    public enum Decision: Sendable, Equatable {
        case send(isTestMode: Bool)
        case skip(reason: String)
    }

    /// Evaluates opt-out preferences, environment variables, and debug build status.
    public static func evaluate(
        isEnabled: Bool,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isDebugBuild: Bool = defaultIsDebugBuild
    ) -> Decision {
        guard isEnabled else {
            return .skip(reason: "disabled by user preference")
        }
        if isTruthyFlag(environment["DO_NOT_TRACK"]) {
            return .skip(reason: "disabled by DO_NOT_TRACK")
        }
        if isTruthyFlag(environment["AFTERTALK_NO_TELEMETRY"]) {
            return .skip(reason: "disabled by AFTERTALK_NO_TELEMETRY")
        }
        if isTruthyFlag(environment["CI"]) {
            return .skip(reason: "disabled in CI environment")
        }
        if let captureDir = environment["AFTERTALK_CAPTURE_DIR"], !captureDir.isEmpty {
            return .skip(reason: "disabled during screenshot capture")
        }
        if isTruthyFlag(environment["AFTERTALK_SCREENSHOT_MODE"]) {
            return .skip(reason: "disabled in AFTERTALK_SCREENSHOT_MODE")
        }
        if isTruthyFlag(environment["AFTERTALK_WAYLAND_DEMO"]) {
            return .skip(reason: "disabled during Wayland demo run")
        }
        if isTruthyFlag(environment["AFTERTALK_IDLE_PURITY_CHECK"]) {
            return .skip(reason: "disabled during idle purity check")
        }

        let explicitTestMode = isTruthyFlag(environment["AFTERTALK_TELEMETRY_TEST_MODE"])
        if isDebugBuild && !explicitTestMode {
            return .skip(reason: "disabled in DEBUG build (set AFTERTALK_TELEMETRY_TEST_MODE=1 to test)")
        }
        return .send(isTestMode: isDebugBuild || explicitTestMode)
    }

    /// Compile-time default for whether the current build is a `DEBUG` build.
    public static var defaultIsDebugBuild: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    private static func isTruthyFlag(_ value: String?) -> Bool {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else {
            return false
        }
        switch trimmed {
        case "1", "true", "yes", "on":
            return true
        default:
            return false
        }
    }
}

// MARK: - HTTP Transport Abstraction

/// Minimal HTTP POST transport used by ``TelemetryClient`` so network delivery can be
/// implemented natively per platform and tested end-to-end against loopback servers.
public protocol TelemetryHTTPTransport: Sendable {
    /// Sends a JSON `POST` request to `url` with `Content-Type: application/json; charset=utf-8`
    /// and returns the HTTP status code.
    func postJSON(_ body: Data, to url: URL, timeoutSeconds: Int) async throws -> Int
}

#if !os(WASI)

#if os(macOS)
/// macOS HTTP transport using an ephemeral `URLSession` (zero cookies, zero disk cache,
/// automatic macOS trust store and system proxy support).
public struct URLSessionTelemetryHTTPTransport: TelemetryHTTPTransport, Sendable {
    public init() {}

    public func postJSON(_ body: Data, to url: URL, timeoutSeconds: Int) async throws -> Int {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = TimeInterval(timeoutSeconds)
        config.timeoutIntervalForResource = TimeInterval(timeoutSeconds)

        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("AfterTalk", forHTTPHeaderField: "User-Agent")
        request.httpBody = body

        let (_, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw TelemetryError.invalidResponse("Non-HTTP response from TelemetryDeck.")
        }
        return httpResponse.statusCode
    }
}
#endif

/// Cross-platform SwiftNIO + NIOSSL HTTP/HTTPS POST transport.
///
/// Used as the default transport on Linux so release binaries built with
/// `--static-swift-stdlib` require zero `libcurl` / `FoundationNetworking` runtime
/// libraries, and compiled on macOS as well so loopback tests cover the exact Linux wire path.
public struct NIOTelemetryHTTPTransport: TelemetryHTTPTransport, Sendable {
    public init() {}

    public func postJSON(_ body: Data, to url: URL, timeoutSeconds: Int) async throws -> Int {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty else {
            throw TelemetryError.invalidConfiguration("Invalid TelemetryDeck endpoint URL: \(url.absoluteString)")
        }

        let isHTTPS = (scheme == "https")
        let port = url.port ?? (isHTTPS ? 443 : 80)

        // Build origin-form request target (RFC 9112 §3.2.1).
        let requestURI: String = {
            var uri = url.path.isEmpty ? "/" : url.path
            if url.absoluteString.hasSuffix("/"), !uri.hasSuffix("/") {
                uri += "/"
            }
            if let query = url.query, !query.isEmpty {
                uri += "?\(query)"
            }
            return uri
        }()

        let hostHeader: String
        if let explicitPort = url.port, explicitPort != (isHTTPS ? 443 : 80) {
            hostHeader = "\(host):\(explicitPort)"
        } else {
            hostHeader = host
        }

        let sslContext: NIOSSLContext?
        if isHTTPS {
            let tlsConfig = TLSConfiguration.makeClientConfiguration()
            sslContext = try NIOSSLContext(configuration: tlsConfig)
        } else {
            sslContext = nil
        }

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let responsePromise = group.next().makePromise(of: Int.self)

        // RFC 6066 §3 forbids IP literals in TLS SNI hostnames.
        let sniHost: String? = Self.isIPLiteral(host) ? nil : host

        let bootstrap = ClientBootstrap(group: group)
            .connectTimeout(.seconds(Int64(max(1, timeoutSeconds))))
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    if let sslContext {
                        let sslHandler = try NIOSSLClientHandler(
                            context: sslContext,
                            serverHostname: sniHost
                        )
                        try channel.pipeline.syncOperations.addHandler(sslHandler)
                    }
                    try channel.pipeline.syncOperations.addHTTPClientHandlers()
                    try channel.pipeline.syncOperations.addHandler(
                        NIOTelemetryHTTPHandler(
                            uri: requestURI,
                            hostHeader: hostHeader,
                            body: body,
                            promise: responsePromise
                        )
                    )
                }
            }

        do {
            let channel = try await bootstrap.connect(host: host, port: port).get()
            let timeoutTask = channel.eventLoop.scheduleTask(in: .seconds(Int64(max(1, timeoutSeconds)))) {
                responsePromise.fail(TelemetryError.transportError("TelemetryDeck request timed out."))
                channel.close(promise: nil)
            }
            let statusCode: Int
            do {
                statusCode = try await responsePromise.futureResult.get()
            } catch {
                timeoutTask.cancel()
                try? await channel.close().get()
                throw error
            }
            timeoutTask.cancel()
            try? await channel.close().get()
            try? await group.shutdownGracefully()
            return statusCode
        } catch {
            responsePromise.fail(error)
            try? await group.shutdownGracefully()
            if let telemetryError = error as? TelemetryError {
                throw telemetryError
            }
            throw TelemetryError.transportError(error.localizedDescription)
        }
    }

    /// Returns `true` when `host` is an IPv4 or IPv6 literal (must not be sent in TLS SNI per RFC 6066 §3).
    private static func isIPLiteral(_ host: String) -> Bool {
        var addr4 = in_addr()
        if host.withCString({ inet_pton(AF_INET, $0, &addr4) }) == 1 {
            return true
        }
        var addr6 = in6_addr()
        let stripped = host.hasPrefix("[") && host.hasSuffix("]")
            ? String(host.dropFirst().dropLast())
            : host
        if stripped.withCString({ inet_pton(AF_INET6, $0, &addr6) }) == 1 {
            return true
        }
        return false
    }
}

/// SwiftNIO client handler that transmits one HTTP/1.1 `POST` request with JSON body
/// and fulfills `promise` with the received HTTP response status code.
private final class NIOTelemetryHTTPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart

    private let uri: String
    private let hostHeader: String
    private let body: Data
    private let promise: EventLoopPromise<Int>
    private var statusCode: Int?
    private var completed = false

    init(
        uri: String,
        hostHeader: String,
        body: Data,
        promise: EventLoopPromise<Int>
    ) {
        self.uri = uri
        self.hostHeader = hostHeader
        self.body = body
        self.promise = promise
    }

    func channelActive(context: ChannelHandlerContext) {
        var headers = HTTPHeaders()
        headers.add(name: "Host", value: hostHeader)
        headers.add(name: "Content-Type", value: "application/json; charset=utf-8")
        headers.add(name: "Content-Length", value: "\(body.count)")
        headers.add(name: "User-Agent", value: "AfterTalk")
        headers.add(name: "Connection", value: "close")

        let head = HTTPRequestHead(
            version: .http1_1,
            method: .POST,
            uri: uri,
            headers: headers
        )
        context.write(wrapOutboundOut(.head(head)), promise: nil)

        var buffer = context.channel.allocator.buffer(capacity: body.count)
        buffer.writeBytes(body)
        context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let responseHead):
            statusCode = Int(responseHead.status.code)
        case .body:
            break
        case .end:
            finish(with: statusCode.map(Result.success) ?? .failure(
                TelemetryError.invalidResponse("TelemetryDeck response ended without HTTP status head.")
            ))
            context.close(promise: nil)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        finish(with: .failure(TelemetryError.transportError(error.localizedDescription)))
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !completed {
            if let statusCode {
                finish(with: .success(statusCode))
            } else {
                finish(with: .failure(TelemetryError.transportError("Connection closed before HTTP response.")))
            }
        }
    }

    private func finish(with result: Result<Int, any Error>) {
        guard !completed else { return }
        completed = true
        promise.completeWith(result)
    }
}

#endif

// MARK: - Telemetry Client Actor

/// Actor coordinating anonymous launch and 24-hour heartbeat telemetry for AfterTalk
/// via TelemetryDeck Ingest API v3.
///
/// Privacy guarantees:
/// - Sends a single `TelemetryDeck.Session.started` event on launch and one
///   `app.heartbeat` event every 24 hours while running (in the desktop app and
///   long-running headless `aft` servers/daemons).
/// - Uses a randomly generated per-install `UUID` stored only in AfterTalk's own preferences,
///   hashed locally with SHA-256 before transmission (and salted/hashed again server-side by
///   TelemetryDeck, which discards IP addresses before storage).
/// - Sends only coarse OS/version/arch, app version, and runtime `surface` (`"gui"` vs
///   `"cli-server"`)—no hardware model, locale, timezone, hostnames, zones, or user data.
/// - Re-evaluates ``TelemetryEnvironmentPolicy`` fresh on every launch and heartbeat tick.
/// - Opt-out via Settings (`isTelemetryEnabled = false`), `DO_NOT_TRACK=1`, or
///   `AFTERTALK_NO_TELEMETRY=1`; disabling resets the stored install UUID.
public actor TelemetryClient {
    /// Default interval between periodic heartbeat pings (24 hours = 86,400 seconds).
    public static let defaultHeartbeatInterval: Duration = .seconds(86_400)

    private let config: TelemetryConfig
    private var store: any TelemetryPreferencesStore
    private let transport: (any TelemetryHTTPTransport)?
    private let contextProvider: @Sendable () -> TelemetryDeviceContext
    private let dateProvider: @Sendable () -> Date
    private let sessionIDProvider: @Sendable () -> String
    private let defaultSurface: TelemetrySurface?
    #if !os(WASI)
    private let sleep: @Sendable (Duration) async throws -> Void
    private var heartbeatTask: Task<Void, Never>?
    private var heartbeatGeneration: UInt64 = 0
    #endif
    private let logger = Logger(label: "com.codebutler.aftertalk.telemetry")

    /// Creates a TelemetryDeck client with optional dependency injection for testing.
    public init(
        config: TelemetryConfig = .afterTalk,
        store: any TelemetryPreferencesStore = UserDefaultsTelemetryPreferencesStore(),
        transport: (any TelemetryHTTPTransport)? = nil,
        contextProvider: @escaping @Sendable () -> TelemetryDeviceContext = { .current() },
        dateProvider: @escaping @Sendable () -> Date = { Date() },
        sessionIDProvider: @escaping @Sendable () -> String = { UUID().uuidString },
        surface: TelemetrySurface? = nil,
        sleep: (@Sendable (Duration) async throws -> Void)? = nil
    ) {
        self.config = config
        self.store = store
        if let transport {
            self.transport = transport
        } else {
            #if os(macOS)
            self.transport = URLSessionTelemetryHTTPTransport()
            #elseif !os(WASI)
            self.transport = NIOTelemetryHTTPTransport()
            #else
            self.transport = nil
            #endif
        }
        self.contextProvider = contextProvider
        self.dateProvider = dateProvider
        self.sessionIDProvider = sessionIDProvider
        self.defaultSurface = surface
        #if !os(WASI)
        // Use pure cooperative `Task.sleep(for:)` by default—never blocking POSIX/thread sleeps.
        self.sleep = sleep ?? { duration in
            try await Task.sleep(for: duration)
        }
        #else
        _ = sleep
        #endif
    }

    deinit {
        #if !os(WASI)
        heartbeatTask?.cancel()
        #endif
    }

    /// Computes the lowercase hexadecimal SHA-256 digest of `rawIdentifier + salt`.
    ///
    /// Matches TelemetryDeck's client-side user hashing convention before transmitting `clientUser`.
    public static func hashUserIdentifier(_ rawIdentifier: String, salt: String = "") -> String {
        #if !os(WASI)
        let data = Data((rawIdentifier + salt).utf8)
        let digest = SHA256.hash(data: data)
        return digest.map { byte in
            let hex = String(byte, radix: 16)
            return byte < 16 ? "0" + hex : hex
        }.joined()
        #else
        return ""
        #endif
    }

    /// Reads the persisted opt-out flag.
    public func isEnabled() -> Bool {
        store.isTelemetryEnabled
    }

    /// Updates the persisted opt-out flag; disabling also clears the random install UUID
    /// so re-enabling later starts with a fresh anonymous identifier.
    public func setEnabled(_ enabled: Bool) {
        store.isTelemetryEnabled = enabled
        if !enabled {
            store.resetInstallIdentifier()
        }
    }

    /// Returns `true` when the periodic heartbeat task is currently scheduled.
    public var isHeartbeatRunning: Bool {
        #if !os(WASI)
        return heartbeatTask != nil
        #else
        return false
        #endif
    }

    /// Builds the `TelemetryDeck.Session.started` event using the persisted random install UUID
    /// and current coarse device/app context without transmitting it.
    public func makeAppOpenedEvent(
        isTestMode: Bool,
        surface: TelemetrySurface? = nil
    ) -> TelemetryEvent {
        makeEvent(
            type: TelemetryEvent.sessionStartedType,
            isTestMode: isTestMode,
            surface: surface
        )
    }

    /// Builds an `app.heartbeat` event using the persisted random install UUID
    /// and current coarse device/app context without transmitting it.
    public func makeHeartbeatEvent(
        isTestMode: Bool,
        surface: TelemetrySurface? = nil
    ) -> TelemetryEvent {
        makeEvent(
            type: TelemetryEvent.heartbeatType,
            isTestMode: isTestMode,
            surface: surface
        )
    }

    /// Evaluates opt-out/environment policy and, if permitted, posts a single anonymous
    /// `TelemetryDeck.Session.started` event to TelemetryDeck Ingest API v3.
    ///
    /// Never throws; all network and encoding failures are swallowed and logged at `.debug`.
    @discardableResult
    public func sendAppOpenedIfAllowed(
        surface: TelemetrySurface? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isDebugBuild: Bool = TelemetryEnvironmentPolicy.defaultIsDebugBuild
    ) async -> TelemetrySendResult {
        await sendEventIfAllowed(
            eventType: TelemetryEvent.sessionStartedType,
            logLabel: "launch",
            surface: surface,
            environment: environment,
            isDebugBuild: isDebugBuild
        )
    }

    /// Evaluates opt-out/environment policy fresh and, if permitted, posts a single anonymous
    /// `app.heartbeat` event to TelemetryDeck Ingest API v3.
    ///
    /// Never throws; all network and encoding failures are swallowed and logged at `.debug`.
    @discardableResult
    public func sendHeartbeatIfAllowed(
        surface: TelemetrySurface? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isDebugBuild: Bool = TelemetryEnvironmentPolicy.defaultIsDebugBuild
    ) async -> TelemetrySendResult {
        await sendEventIfAllowed(
            eventType: TelemetryEvent.heartbeatType,
            logLabel: "heartbeat",
            surface: surface,
            environment: environment,
            isDebugBuild: isDebugBuild
        )
    }

    /// Starts the periodic background heartbeat loop (default: every 24 hours).
    ///
    /// Strictly idempotent: calling `startHeartbeat` while a heartbeat task is already
    /// scheduled is a no-op and never creates duplicate timers. Every tick sleeps via
    /// cooperative `Task.sleep(for:)` (or the injected test sleep closure) and re-evaluates
    /// ``TelemetryEnvironmentPolicy`` fresh before transmitting.
    ///
    /// On WASI builds this is a safe no-op.
    public func startHeartbeat(
        interval: Duration = TelemetryClient.defaultHeartbeatInterval,
        surface: TelemetrySurface? = nil,
        environmentProvider: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        isDebugBuild: Bool = TelemetryEnvironmentPolicy.defaultIsDebugBuild,
        onTick: (@Sendable (TelemetrySendResult) async -> Void)? = nil
    ) {
        #if !os(WASI)
        // Idempotent guard: never spawn duplicate timers, and reject non-positive intervals.
        guard heartbeatTask == nil, interval > .zero else { return }

        heartbeatGeneration &+= 1
        let generation = heartbeatGeneration
        let sleepFn = self.sleep

        // Hold only `[weak self]` across the sleep so dropping the client cancels the task via `deinit`.
        heartbeatTask = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                do {
                    try await sleepFn(interval)
                } catch {
                    break
                }
                guard !Task.isCancelled else { break }
                guard let client = self else { break }
                guard await client.isCurrentHeartbeat(generation: generation) else { break }

                let result = await client.sendHeartbeatIfAllowed(
                    surface: surface,
                    environment: environmentProvider(),
                    isDebugBuild: isDebugBuild
                )
                if let onTick {
                    await onTick(result)
                }
            }
            if let client = self {
                await client.clearHeartbeatIfCurrent(generation: generation)
            }
        }
        #else
        _ = (interval, surface, environmentProvider, isDebugBuild, onTick)
        #endif
    }

    /// Stops and cancels any active background heartbeat task cleanly.
    public func stopHeartbeat() {
        #if !os(WASI)
        heartbeatGeneration &+= 1
        heartbeatTask?.cancel()
        heartbeatTask = nil
        #endif
    }

    /// Runs a long-lived async operation alongside an anonymous launch ping and a
    /// periodic 24-hour heartbeat, stopping both cleanly when the operation returns or throws.
    ///
    /// The initial launch ping is dispatched non-blockingly in the background so offline
    /// networks or slow DNS never delay server startup or shutdown signal handling.
    public nonisolated func withHeartbeat<T>(
        interval: Duration = TelemetryClient.defaultHeartbeatInterval,
        surface: TelemetrySurface? = nil,
        sendInitialLaunch: Bool = true,
        environmentProvider: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        isDebugBuild: Bool = TelemetryEnvironmentPolicy.defaultIsDebugBuild,
        onTick: (@Sendable (TelemetrySendResult) async -> Void)? = nil,
        operation: () async throws -> T
    ) async rethrows -> T {
        #if !os(WASI)
        await startHeartbeat(
            interval: interval,
            surface: surface,
            environmentProvider: environmentProvider,
            isDebugBuild: isDebugBuild,
            onTick: onTick
        )
        let launchTask: Task<Void, Never>? = sendInitialLaunch
            ? Task(priority: .utility) {
                _ = await self.sendAppOpenedIfAllowed(
                    surface: surface,
                    environment: environmentProvider(),
                    isDebugBuild: isDebugBuild
                )
            }
            : nil

        do {
            let result = try await operation()
            launchTask?.cancel()
            await stopHeartbeat()
            return result
        } catch {
            launchTask?.cancel()
            await stopHeartbeat()
            throw error
        }
        #else
        _ = (interval, surface, sendInitialLaunch, environmentProvider, isDebugBuild, onTick)
        return try await operation()
        #endif
    }

    // MARK: - Internal Helpers

    #if !os(WASI)
    private func isCurrentHeartbeat(generation: UInt64) -> Bool {
        heartbeatGeneration == generation && heartbeatTask != nil
    }

    private func clearHeartbeatIfCurrent(generation: UInt64) {
        if heartbeatGeneration == generation {
            heartbeatTask = nil
        }
    }
    #endif

    private func makeEvent(
        type: String,
        isTestMode: Bool,
        surface: TelemetrySurface?
    ) -> TelemetryEvent {
        let rawInstallID = store.getOrCreateInstallIdentifier()
        let hashedUser = Self.hashUserIdentifier(rawInstallID, salt: config.salt)
        let context = contextProvider()
        var parameters = context.telemetryParameters()
        // Explicit per-call or client-default surface overrides the context's default surface.
        if let effectiveSurface = surface ?? defaultSurface {
            parameters["surface"] = .string(effectiveSurface.rawValue)
        }
        return TelemetryEvent(
            appID: config.appID,
            clientUser: hashedUser,
            type: type,
            sessionID: sessionIDProvider(),
            receivedAt: dateProvider(),
            isTestMode: isTestMode,
            parameters: parameters
        )
    }

    private func sendEventIfAllowed(
        eventType: String,
        logLabel: String,
        surface: TelemetrySurface?,
        environment: [String: String],
        isDebugBuild: Bool
    ) async -> TelemetrySendResult {
        switch TelemetryEnvironmentPolicy.evaluate(
            isEnabled: store.isTelemetryEnabled,
            environment: environment,
            isDebugBuild: isDebugBuild
        ) {
        case .skip(let reason):
            logger.debug("Skipping \(logLabel) telemetry: \(reason)")
            return .skipped(reason: reason)
        case .send(let policyTestMode):
            guard let transport else {
                return .skipped(reason: "telemetry transport unavailable on this platform")
            }

            let endpointURL: URL
            do {
                endpointURL = try config.validatedEndpointURL()
            } catch {
                logger.debug("Skipping \(logLabel) telemetry due to invalid config: \(error.localizedDescription)")
                return .failed(error.localizedDescription)
            }

            let event = makeEvent(
                type: eventType,
                isTestMode: config.isTestMode || policyTestMode,
                surface: surface
            )
            let body: Data
            do {
                body = try TelemetryEvent.encodeBatchJSON([event])
            } catch {
                logger.debug("Failed to encode \(logLabel) telemetry: \(error.localizedDescription)")
                return .failed(error.localizedDescription)
            }

            do {
                let statusCode = try await transport.postJSON(
                    body,
                    to: endpointURL,
                    timeoutSeconds: config.timeoutSeconds
                )
                if (200...299).contains(statusCode) {
                    logger.debug("Sent \(logLabel) telemetry to TelemetryDeck (HTTP \(statusCode))")
                    return .sent(statusCode: statusCode)
                } else {
                    logger.debug("TelemetryDeck ingest returned HTTP \(statusCode)")
                    return .failed("HTTP \(statusCode)")
                }
            } catch {
                logger.debug("\(logLabel.capitalized) telemetry delivery failed: \(error.localizedDescription)")
                return .failed(error.localizedDescription)
            }
        }
    }
}
