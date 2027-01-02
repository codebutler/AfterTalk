// CrashReportingConfig.swift
// CrashReporting
//
// Cross-platform (macOS & Linux) privacy-preserving crash reporting configuration,
// Sentry/GlitchTip DSN parser, preference persistence, and opt-out policy.

public import Foundation
#if os(macOS)
import Security
#endif
public import Utilities

// MARK: - Errors

/// Errors raised while parsing crash reporting configuration, DSNs, pending crash files,
/// or transmitting Sentry Envelopes.
public enum CrashReportingError: Error, Sendable, Equatable, LocalizedError {
    case invalidDSN(String)
    case invalidPendingCrash(String)
    case unsupportedPlatform
    case invalidResponse(String)
    case httpFailure(statusCode: Int)
    case transportError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidDSN(let message):
            return message
        case .invalidPendingCrash(let message):
            return message
        case .unsupportedPlatform:
            return "Crash reporting transport is not available on this platform."
        case .invalidResponse(let message):
            return message
        case .httpFailure(let code):
            return "Sentry ingest returned HTTP \(code)."
        case .transportError(let message):
            return message
        }
    }
}

// MARK: - Sentry / GlitchTip DSN Parser

/// Parsed and validated Sentry / GlitchTip Data Source Name (DSN).
///
/// Implements the Sentry DSN URI specification:
/// `{PROTOCOL}://{PUBLIC_KEY}[:{SECRET_KEY}]@{HOST}[:{PORT}][{PATH}]/{PROJECT_ID}`
///
/// Reference:
/// - Sentry SDK Development — DSN Utilization:
///   `https://develop.sentry.dev/sdk/overview/#parsing-the-dsn`
/// - Sentry Envelopes Endpoint:
///   `POST {PROTOCOL}://{HOST}[:{PORT}]{PATH}/api/{PROJECT_ID}/envelope/`
public struct SentryDSN: Sendable, Equatable {
    /// Original normalized DSN string.
    public let rawString: String

    /// URI scheme (`"https"` or `"http"`).
    public let scheme: String

    /// Public project key (`sentry_key`).
    public let publicKey: String

    /// Optional legacy secret key (omitted in modern Sentry/GlitchTip DSNs).
    public let secretKey: String?

    /// Server host (domain name or IP literal).
    public let host: String

    /// Optional explicit port (when omitted, defaults to 443 for HTTPS / 80 for HTTP).
    public let port: Int?

    /// Optional base path prefix before `/{PROJECT_ID}` (empty string when mounted at root).
    public let pathPrefix: String

    /// Numeric or string project identifier (final non-empty path segment).
    public let projectID: String

    /// Parses and validates a Sentry or GlitchTip DSN string.
    public init(parsing raw: String) throws {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CrashReportingError.invalidDSN("Sentry DSN is empty.")
        }

        guard let components = URLComponents(string: trimmed) else {
            throw CrashReportingError.invalidDSN("Malformed Sentry DSN URL.")
        }

        guard let rawScheme = components.scheme?.lowercased(),
              rawScheme == "https" || rawScheme == "http" else {
            throw CrashReportingError.invalidDSN("Sentry DSN scheme must be 'https' or 'http'.")
        }

        guard let user = components.user, !user.isEmpty else {
            throw CrashReportingError.invalidDSN("Sentry DSN is missing its public key.")
        }

        guard let host = components.host, !host.isEmpty else {
            throw CrashReportingError.invalidDSN("Sentry DSN is missing its host.")
        }

        if let port = components.port, !(1...65535).contains(port) {
            throw CrashReportingError.invalidDSN("Sentry DSN port \(port) is out of range.")
        }

        // Split path segments: the last segment is the project ID, preceding segments form pathPrefix.
        let segments = components.path
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        guard let projectID = segments.last, !projectID.isEmpty else {
            throw CrashReportingError.invalidDSN("Sentry DSN is missing its project ID.")
        }

        let prefixSegments = segments.dropLast()
        let pathPrefix = prefixSegments.isEmpty ? "" : "/" + prefixSegments.joined(separator: "/")

        self.rawString = trimmed
        self.scheme = rawScheme
        self.publicKey = user
        self.secretKey = components.password?.isEmpty == false ? components.password : nil
        self.host = host
        self.port = components.port
        self.pathPrefix = pathPrefix
        self.projectID = projectID
    }

    /// Constructs the Sentry Envelope ingestion endpoint URL:
    /// `{scheme}://{host}[:{port}]{pathPrefix}/api/{projectID}/envelope/`
    public var envelopeEndpointURL: URL {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.port = port
        components.path = "\(pathPrefix)/api/\(projectID)/envelope/"
        // Validated components always produce a valid URL.
        return components.url!
    }

    /// Builds the `X-Sentry-Auth` request header required by Sentry & GlitchTip ingest endpoints.
    ///
    /// Format (Sentry Auth Header spec):
    /// `Sentry sentry_version=7, sentry_client=<client>, sentry_key=<publicKey>[, sentry_secret=<secretKey>]`
    public func authHeader(clientName: String = "aftertalk.linux.crash/1.0.0") -> String {
        var parts = [
            "sentry_version=7",
            "sentry_client=\(clientName)",
            "sentry_key=\(publicKey)",
        ]
        if let secretKey, !secretKey.isEmpty {
            parts.append("sentry_secret=\(secretKey)")
        }
        return "Sentry " + parts.joined(separator: ", ")
    }
}

// MARK: - Component & Configuration

/// Identifies which AfterTalk executable or extension is reporting crashes.
public enum CrashReportingComponent: String, Sendable, Equatable {
    case gui = "gui"
    case cli = "cli"
    case fskitExtension = "fskit"
    case helperDaemon = "helper"
}

/// Configuration for AfterTalk's cross-platform privacy-preserving crash reporter.
public struct CrashReportingConfig: Sendable, Equatable {
    /// Info.plist key checked on macOS bundles for a baked-in Sentry/GlitchTip DSN.
    public static let infoPlistDSNKey = "AfterTalkSentryDSN"

    /// Alternate Info.plist key supported for convenience.
    public static let fallbackInfoPlistDSNKey = "SentryDSN"

    /// Environment variable allowing explicit DSN configuration (e.g., staging or self-hosted GlitchTip).
    public static let environmentDSNKey = "AFTERTALK_SENTRY_DSN"

    /// Build-time default DSN for `codebutler/aftertalk` (public client ingest key).
    ///
    /// Crash reporting still remains a strict no-op in `#if DEBUG` builds, CI, screenshot
    /// capture runs, when `DO_NOT_TRACK=1` / `AFTERTALK_NO_TELEMETRY=1` /
    /// `AFTERTALK_NO_CRASH_REPORTS=1` is set, or when the user disables
    /// `"Send anonymous crash reports"` in Settings.
    public static let defaultDSN = "https://78b7c0d90bf5663cfcf834a30eca868a@o4512674681847808.ingest.us.sentry.io/4512674687942656"

    /// Configured Sentry / GlitchTip DSN string (empty means disabled / no-op).
    public let dsn: String

    /// AfterTalk component identifier attached as a non-PII `component` tag.
    public let component: CrashReportingComponent

    /// Optional explicit app marketing version override (falls back to bundle version or `"dev"`).
    public let appVersion: String?

    /// Optional explicit app build number override (falls back to bundle build number).
    public let buildNumber: String?

    /// Deployment environment label (`"production"` for release builds, `"debug"` for debug builds).
    public let environment: String

    /// Network timeout in seconds for pending crash uploads.
    public let timeoutSeconds: Int

    /// Directory used on Linux to store pending `.crash` files until next launch.
    public let cacheDirectoryURL: URL?

    /// Maximum age (in seconds) of a pending `.crash` file before it is discarded without uploading.
    public let maxPendingCrashAgeSeconds: TimeInterval

    /// Maximum number of transient upload retries before a pending `.crash` file is discarded.
    public let maxUploadRetries: Int

    /// Explicit opt-in flag allowing activation in `#if DEBUG` builds (for deterministic unit tests).
    public let allowInDebugBuild: Bool

    /// Creates a crash reporting configuration.
    public init(
        dsn: String = CrashReportingConfig.defaultDSN,
        component: CrashReportingComponent = .gui,
        appVersion: String? = nil,
        buildNumber: String? = nil,
        environment: String? = nil,
        timeoutSeconds: Int = 10,
        cacheDirectoryURL: URL? = nil,
        maxPendingCrashAgeSeconds: TimeInterval = 7 * 24 * 60 * 60,
        maxUploadRetries: Int = 3,
        allowInDebugBuild: Bool = false
    ) {
        self.dsn = dsn
        self.component = component
        self.appVersion = appVersion
        self.buildNumber = buildNumber
        if let environment, !environment.isEmpty {
            self.environment = environment
        } else {
            #if DEBUG
            self.environment = "debug"
            #else
            self.environment = "production"
            #endif
        }
        self.timeoutSeconds = max(1, timeoutSeconds)
        self.cacheDirectoryURL = cacheDirectoryURL
        self.maxPendingCrashAgeSeconds = max(60, maxPendingCrashAgeSeconds)
        self.maxUploadRetries = max(1, maxUploadRetries)
        self.allowInDebugBuild = allowInDebugBuild
    }

    /// Resolves the runtime configuration for a given AfterTalk component.
    ///
    /// DSN lookup precedence:
    /// 1. `AFTERTALK_SENTRY_DSN` environment variable (if non-empty)
    /// 2. `Bundle.main.infoDictionary["AfterTalkSentryDSN"]` or `["SentryDSN"]`
    /// 3. Compile-time `CrashReportingConfig.defaultDSN` (empty unless baked in at release time)
    public static func forComponent(
        _ component: CrashReportingComponent,
        appVersion: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> CrashReportingConfig {
        let resolvedDSN = resolveDSN(environment: environment, infoDictionary: infoDictionary)
        let bundleVersion = infoDictionary?["CFBundleShortVersionString"] as? String
        let bundleBuild = infoDictionary?["CFBundleVersion"] as? String
        let cacheDir = defaultCrashCacheDirectory(environment: environment)
        return CrashReportingConfig(
            dsn: resolvedDSN,
            component: component,
            appVersion: appVersion ?? bundleVersion,
            buildNumber: bundleBuild,
            cacheDirectoryURL: cacheDir
        )
    }

    /// Resolves the effective DSN string from environment, Info.plist, and build-time default.
    public static func resolveDSN(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> String {
        if let envDSN = environment[environmentDSNKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envDSN.isEmpty {
            return envDSN
        }
        if let plistDSN = (infoDictionary?[infoPlistDSNKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !plistDSN.isEmpty {
            return plistDSN
        }
        if let fallbackDSN = (infoDictionary?[fallbackInfoPlistDSNKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !fallbackDSN.isEmpty {
            return fallbackDSN
        }
        return defaultDSN.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Computes the XDG-compliant cache directory for pending crash files:
    /// `$XDG_CACHE_HOME/aftertalk/crashes` or `~/.cache/aftertalk/crashes`.
    public static func defaultCrashCacheDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let xdgCache = environment["XDG_CACHE_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !xdgCache.isEmpty {
            return URL(fileURLWithPath: xdgCache, isDirectory: true)
                .appendingPathComponent("aftertalk", isDirectory: true)
                .appendingPathComponent("crashes", isDirectory: true)
        }
        let homeDir: URL
        if let envHome = environment["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envHome.isEmpty {
            homeDir = URL(fileURLWithPath: envHome, isDirectory: true)
        } else {
            homeDir = FileManager.default.homeDirectoryForCurrentUser
        }
        return homeDir
            .appendingPathComponent(".cache", isDirectory: true)
            .appendingPathComponent("aftertalk", isDirectory: true)
            .appendingPathComponent("crashes", isDirectory: true)
    }

    /// Returns a formatted release string (`"aftertalk@<version>+<build>"` or `"aftertalk@<version>"`).
    public var releaseName: String {
        let ver = (appVersion?.isEmpty == false ? appVersion! : "dev")
        if let build = buildNumber, !build.isEmpty {
            return "aftertalk@\(ver)+\(build)"
        }
        return "aftertalk@\(ver)"
    }
}

// MARK: - Preferences Store

/// Persistence abstraction for the `"Send anonymous crash reports"` opt-out preference.
public protocol CrashReportingPreferencesStore: Sendable {
    /// Whether anonymous crash reporting is enabled (defaults to `true` until opted out).
    var isCrashReportingEnabled: Bool { get set }
}

/// `UserDefaults`-backed crash reporting preference store shared across macOS and Linux.
///
/// On macOS, when an App Group suite is configured, writes are mirrored to both the primary
/// `UserDefaults` domain and the shared App Group suite so `AfterTalkFS.appex` and
/// `AfterTalkHelper` honor the user's Settings toggle from `AfterTalk.app`.
/// Safe to share: `UserDefaults` may be used from any thread, but is not marked `Sendable`.
public struct UserDefaultsCrashReportingPreferencesStore: CrashReportingPreferencesStore, @unchecked Sendable {
    /// Default `UserDefaults` key for the opt-out boolean toggle (`true` by default).
    public static let enabledDefaultsKey = "AfterTalkGUI.CrashReportingEnabled"

    private let defaults: UserDefaults
    private let sharedDefaults: UserDefaults?
    private let enabledKey: String
    private let optOut: OptOutMarker?

    /// Creates a store backed by the given `UserDefaults` suite (and optional mirrored App Group suite).
    ///
    /// `optOut` carries the choice to the other AfterTalk programs of this user. By default only the
    /// program's own preferences have one.
    public init(
        defaults: UserDefaults = .standard,
        optOut: OptOutMarker? = nil,
        sharedSuiteName: String? = UserDefaultsCrashReportingPreferencesStore.defaultSharedAppGroupSuiteName(),
        enabledKey: String = UserDefaultsCrashReportingPreferencesStore.enabledDefaultsKey
    ) {
        self.defaults = defaults
        if let sharedSuiteName, !sharedSuiteName.isEmpty {
            self.sharedDefaults = UserDefaults(suiteName: sharedSuiteName)
        } else {
            self.sharedDefaults = nil
        }
        self.enabledKey = enabledKey
        self.optOut = optOut ?? OptOutMarker.shared(name: OptOutMarker.crashReportsName, isStandard: defaults === UserDefaults.standard)
    }

    public var isCrashReportingEnabled: Bool {
        get {
            if optOut?.isSet == true { return false }
            // Prefer the shared App Group suite when present so sandboxed extensions
            // (`AfterTalkFS.appex`) and `AfterTalkHelper` immediately reflect toggles
            // changed in `AfterTalk.app` Settings.
            if let sharedDefaults, sharedDefaults.object(forKey: enabledKey) != nil {
                return sharedDefaults.bool(forKey: enabledKey)
            }
            if defaults.object(forKey: enabledKey) != nil {
                return defaults.bool(forKey: enabledKey)
            }
            // Opt-out model: enabled by default when the key has never been written.
            return true
        }
        set {
            optOut?.isSet = !newValue
            defaults.set(newValue, forKey: enabledKey)
            sharedDefaults?.set(newValue, forKey: enabledKey)
        }
    }

    /// Resolves the first `com.apple.security.application-groups` entitlement from the
    /// running macOS binary's code signature (returns `nil` on Linux, WASI, or unsigned builds).
    public static func defaultSharedAppGroupSuiteName() -> String? {
        #if os(macOS)
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let selfCode = code else {
            return nil
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, [], &staticCode) == errSecSuccess,
              let selfStaticCode = staticCode else {
            return nil
        }
        var infoCF: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(selfStaticCode, flags, &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any],
              let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
              let groups = entitlements["com.apple.security.application-groups"] as? [String],
              let first = groups.first, !first.isEmpty else {
            return nil
        }
        return first
        #else
        return nil
        #endif
    }
}

/// In-memory ``CrashReportingPreferencesStore`` for deterministic unit tests.
public struct InMemoryCrashReportingPreferencesStore: CrashReportingPreferencesStore, Sendable, Equatable {
    public var isCrashReportingEnabled: Bool

    public init(isCrashReportingEnabled: Bool = true) {
        self.isCrashReportingEnabled = isCrashReportingEnabled
    }
}

// MARK: - Opt-Out & No-Op Policy

/// Evaluates whether crash reporting should activate for the current configuration and runtime environment.
///
/// Automatically returns `.disabled` (making crash reporting a complete no-op with zero network
/// calls and zero signal handler or SDK initialization) when ANY of the following hold:
/// 1. User disabled `"Send anonymous crash reports"` in Settings (`isEnabled == false`).
/// 2. `DO_NOT_TRACK=1` (`https://consoledonottrack.com/`), `AFTERTALK_NO_TELEMETRY=1`,
///    or `AFTERTALK_NO_CRASH_REPORTS=1` is set.
/// 3. Running in CI or automated screenshot / demo capture mode (`CI`, `AFTERTALK_CAPTURE_DIR`,
///    `AFTERTALK_SCREENSHOT_MODE`, `AFTERTALK_WAYLAND_DEMO`, `AFTERTALK_IDLE_PURITY_CHECK`).
/// 4. Running a `#if DEBUG` build without explicit test opt-in (`allowInDebugBuild` or
///    `AFTERTALK_CRASH_REPORTING_TEST_MODE=1`).
/// 5. No valid Sentry/GlitchTip DSN is configured.
public enum CrashReportingPolicy {
    /// Result of evaluating whether crash reporting is permitted to start.
    public enum Decision: Sendable, Equatable {
        case enabled(dsn: SentryDSN)
        case disabled(reason: String)
    }

    /// Evaluates opt-out preferences, environment variables, debug build status, and DSN validity.
    public static func evaluate(
        config: CrashReportingConfig,
        isEnabled: Bool,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isDebugBuild: Bool = defaultIsDebugBuild
    ) -> Decision {
        guard isEnabled else {
            return .disabled(reason: "disabled by user preference")
        }
        if isTruthyFlag(environment["DO_NOT_TRACK"]) {
            return .disabled(reason: "disabled by DO_NOT_TRACK")
        }
        if isTruthyFlag(environment["AFTERTALK_NO_TELEMETRY"]) {
            return .disabled(reason: "disabled by AFTERTALK_NO_TELEMETRY")
        }
        if isTruthyFlag(environment["AFTERTALK_NO_CRASH_REPORTS"]) {
            return .disabled(reason: "disabled by AFTERTALK_NO_CRASH_REPORTS")
        }
        if isTruthyFlag(environment["CI"]) {
            return .disabled(reason: "disabled in CI environment")
        }
        if let captureDir = environment["AFTERTALK_CAPTURE_DIR"], !captureDir.isEmpty {
            return .disabled(reason: "disabled during screenshot capture")
        }
        if isTruthyFlag(environment["AFTERTALK_SCREENSHOT_MODE"]) {
            return .disabled(reason: "disabled in AFTERTALK_SCREENSHOT_MODE")
        }
        if isTruthyFlag(environment["AFTERTALK_WAYLAND_DEMO"]) {
            return .disabled(reason: "disabled during Wayland demo run")
        }
        if isTruthyFlag(environment["AFTERTALK_IDLE_PURITY_CHECK"]) {
            return .disabled(reason: "disabled during idle purity check")
        }

        let explicitTestMode = config.allowInDebugBuild
            || isTruthyFlag(environment["AFTERTALK_CRASH_REPORTING_TEST_MODE"])
        if isDebugBuild && !explicitTestMode {
            return .disabled(reason: "disabled in DEBUG build")
        }

        let trimmedDSN = config.dsn.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDSN.isEmpty else {
            return .disabled(reason: "no crash reporting DSN configured")
        }

        do {
            let parsed = try SentryDSN(parsing: trimmedDSN)
            return .enabled(dsn: parsed)
        } catch {
            return .disabled(reason: "invalid DSN: \(error.localizedDescription)")
        }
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
