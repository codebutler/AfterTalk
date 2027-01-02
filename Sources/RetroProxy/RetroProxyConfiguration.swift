// RetroProxyConfiguration.swift
// RetroProxy
//
// Configuration models, built-in Classic Mac TLS bridge presets, runtime telemetry
// snapshots, and a bounded thread-safe connection log ring buffer shared across
// the Retro HTTP Proxy (RFC 9110 / RFC 9112) and Retro TLS Bridge (RFC 8446 /
// RFC 3207 / RFC 2595).

public import Foundation
import Utilities

// MARK: - HTTP Proxy Transform Mode

/// Content-transformation profile applied by ``RetroHTTPProxyServer`` to proxied
/// HTTP responses before delivering them to Classic Mac OS web browsers (Netscape
/// Navigator 1–4, Internet Explorer 3–5, MacWeb, Classilla, and iCab).
///
/// Each mode addresses a distinct era of vintage browser capability:
/// - ``passthrough`` preserves original page markup while rewriting `https://` URLs
///   and `Location` redirects (RFC 9110 §10.2.2) to `http://` for later Classic
///   browsers (Classilla, iCab 2/3, IE 5) that support CSS/HTML 4 but lack modern
///   TLS 1.2/1.3 (RFC 8446) cipher suites.
/// - ``retro`` simplifies modern HTML5 documents via `SwiftSoup` into HTML 4.01
///   Transitional markup and optionally transcodes WebP/AVIF/PNG images to JPEG/GIF
///   for 68k and early PowerPC browsers with tight RAM budgets.
/// - ``wayback`` pins browsing to a historical date via the Internet Archive Wayback
///   Machine's raw `id_` endpoint so vintage browsers see period-accurate pages.
public enum RetroTransformMode: String, CaseIterable, Codable, Sendable, Equatable {
    /// Rewrite `https://` links, CSS URLs, `Location` redirects, and `Set-Cookie`
    /// `Secure` attributes (RFC 6265 §4.1.2.5) while keeping page markup intact.
    case passthrough = "passthrough"
    /// Prune modern `<script>`, `<style>`, `<svg>`, and HTML5 attributes via DOM
    /// manipulation, emit HTML 4.01 Transitional, and transcode modern image formats.
    case retro = "retro"
    /// Route requests transparently through the Internet Archive Wayback Machine
    /// (`/web/<date>id_/<url>`) and unwrap archive links back to clean `http://` URLs.
    case wayback = "wayback"

    /// Full human-readable label displayed in the Settings → Proxy mode pop-up menu.
    public var displayLabel: String {
        switch self {
        case .passthrough: return "Pass-through TLS Downgrade"
        case .retro: return "Retro / Readability"
        case .wayback: return "Wayback Machine"
        }
    }

    /// Abbreviated status-bar label shown while the HTTP proxy is running.
    public var shortLabel: String {
        switch self {
        case .passthrough: return "TLS Downgrade"
        case .retro: return "Retro"
        case .wayback: return "Wayback"
        }
    }
}

// MARK: - Canonical Shared Defaults & Configuration Builders

/// Single-source-of-truth defaults for ``RetroHTTPProxyServer`` and ``RetroTLSBridgeServer``
/// shared across `AfterTalkCLI`, `AfterTalkGUI`, and `AfterTalkMCP`.
public enum RetroProxyDefaults {
    /// Default bind host (`"0.0.0.0"`) so Classic Macs on the LAN or VM network can connect.
    public static let bindHost = "0.0.0.0"
    /// Default forward HTTP proxy port (`1984` — Macintosh launch year, unprivileged, avoids local dev-server collisions).
    public static let httpPort: UInt16 = 1984
    /// Default HTML/CSS transformation mode (`.passthrough`).
    public static let transformMode: RetroTransformMode = .passthrough
    /// Default HTTP -> HTTPS upstream upgrade flag (`true`).
    public static let upgradeHTTPToHTTPS = true
    /// Default Internet Archive Wayback date pin (`"19991231"`).
    public static let waybackDate = "19991231"
    /// Default modern image transcoding toggle in Retro mode (`true`).
    public static let transcodeModernImages = true
    /// Default maximum image width when downscaling for Classic Mac 640×480 displays.
    public static let maxImageWidth = 640
    /// Default upstream X.509 certificate verification setting (`false` = verify certificates).
    public static let allowInsecureUpstreamTLS = false
    /// Default response body buffer cap (32 MiB).
    public static let maxBodyBytes = 32 * 1024 * 1024
    /// Default upstream TCP/TLS connection timeout (20 seconds).
    public static let connectTimeoutSeconds = 20
    /// Default Wayback Machine base URL.
    public static let waybackBaseURL = "https://web.archive.org"
    /// Default bind host for ``RetroTLSBridgeServer`` forwarding rules (`"0.0.0.0"`).
    public static let tlsBindHost = "0.0.0.0"
    /// Default ring buffer capacity for ``RetroProxyLogBuffer``.
    public static let logBufferCapacity = 200
    /// Ports a client may reach with `CONNECT`: HTTPS (443, 8443) and NNTPS (563). Other ports
    /// would turn the proxy into a general relay, for example for SMTP (RFC 9110 §9.3.6).
    public static let connectPorts: Set<UInt16> = [443, 563, 8443]
    /// Most client connections served at once.
    public static let maxClientConnections = 128
}

/// Validation errors thrown when building ``RetroHTTPProxyConfiguration`` or ``TLSBridgeForwardRule`` sets.
public enum RetroProxyConfigError: Error, LocalizedError, Equatable, Sendable {
    case invalidTransformMode(String)
    case invalidWaybackDate(String)
    case invalidTLSForwardSpec(String)
    case unknownTLSPreset(String)

    public var errorDescription: String? {
        switch self {
        case .invalidTransformMode(let mode):
            return "Invalid Retro Proxy transform mode '\(mode)'. Expected passthrough, retro, or wayback."
        case .invalidWaybackDate(let date):
            return "Invalid Wayback date '\(date)'. Expected 4 to 14 ASCII digits (YYYY, YYYYMM, YYYYMMDD, or YYYYMMDDhhmmss)."
        case .invalidTLSForwardSpec(let spec):
            return "Invalid TLS bridge forward rule '\(spec)'. Expected localPort:remoteHost:remotePort[:none|smtp|imap|pop3]."
        case .unknownTLSPreset(let name):
            let valid = TLSBridgePreset.allCases.map(\.rawValue).joined(separator: ", ")
            return "Unknown TLS bridge preset '\(name)'. Valid presets: \(valid)."
        }
    }
}

extension RetroTransformMode {
    /// Parse a user-supplied transform mode token (case-insensitive, supporting aliases such as
    /// `"pass-through"`, `"downgrade"`, `"readability"`, `"archive"`).
    public static func parse(_ raw: String) -> RetroTransformMode? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
        switch normalized {
        case "passthrough", "tlsdowngrade", "downgrade":
            return .passthrough
        case "retro", "readability", "simplify", "html4":
            return .retro
        case "wayback", "archive":
            return .wayback
        default:
            return nil
        }
    }
}

extension RetroHTTPProxyConfiguration {
    /// Build a validated, normalized ``RetroHTTPProxyConfiguration`` using ``RetroProxyDefaults``
    /// so CLI, GUI, and MCP frontends never drift on bind host, Wayback date, or image caps.
    public static func build(
        bindHost: String? = nil,
        port: UInt16 = RetroProxyDefaults.httpPort,
        transformMode: RetroTransformMode = RetroProxyDefaults.transformMode,
        upgradeHTTPToHTTPS: Bool = RetroProxyDefaults.upgradeHTTPToHTTPS,
        waybackDate: String? = nil,
        transcodeModernImages: Bool = RetroProxyDefaults.transcodeModernImages,
        maxImageWidth: Int = RetroProxyDefaults.maxImageWidth,
        allowInsecureUpstreamTLS: Bool = RetroProxyDefaults.allowInsecureUpstreamTLS,
        maxBodyBytes: Int = RetroProxyDefaults.maxBodyBytes,
        connectTimeoutSeconds: Int = RetroProxyDefaults.connectTimeoutSeconds,
        waybackBaseURL: String? = nil
    ) throws -> RetroHTTPProxyConfiguration {
        let trimmedHost = (bindHost ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveHost = trimmedHost.isEmpty ? RetroProxyDefaults.bindHost : trimmedHost

        let trimmedDate = (waybackDate ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveDate = trimmedDate.isEmpty ? RetroProxyDefaults.waybackDate : trimmedDate
        if transformMode == .wayback, !WaybackURLRewriter.isValidDatePin(effectiveDate) {
            throw RetroProxyConfigError.invalidWaybackDate(effectiveDate)
        }

        let trimmedBase = (waybackBaseURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveBase = trimmedBase.isEmpty ? RetroProxyDefaults.waybackBaseURL : trimmedBase

        return RetroHTTPProxyConfiguration(
            bindHost: effectiveHost,
            port: port,
            transformMode: transformMode,
            upgradeHTTPToHTTPS: upgradeHTTPToHTTPS,
            waybackDate: effectiveDate,
            transcodeModernImages: transcodeModernImages,
            maxImageWidth: max(0, maxImageWidth),
            allowInsecureUpstreamTLS: allowInsecureUpstreamTLS,
            maxBodyBytes: max(64 * 1024, maxBodyBytes),
            connectTimeoutSeconds: max(1, connectTimeoutSeconds),
            waybackBaseURL: effectiveBase
        )
    }
}

/// Shared builder assembling ``TLSBridgeForwardRule`` arrays from CLI/MCP preset names and
/// `localPort:remoteHost:remotePort[:mode]` forward specifications.
public enum TLSBridgeRuleBuilder {
    /// Parse preset names and forward specs into enabled ``TLSBridgeForwardRule`` values.
    public static func build(
        presets: [String] = [],
        forwardSpecs: [String] = [],
        localHost: String = RetroProxyDefaults.tlsBindHost,
        allowInsecureTLS: Bool = false
    ) throws -> [TLSBridgeForwardRule] {
        let trimmedHost = localHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveHost = trimmedHost.isEmpty ? RetroProxyDefaults.tlsBindHost : trimmedHost
        var rules: [TLSBridgeForwardRule] = []
        for rawPreset in presets {
            let key = rawPreset.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let preset = TLSBridgePreset(rawValue: key) else {
                throw RetroProxyConfigError.unknownTLSPreset(rawPreset)
            }
            var rule = preset.makeRule(localHost: effectiveHost, enabled: true)
            rule.allowInsecureTLS = allowInsecureTLS
            rules.append(rule)
        }
        for spec in forwardSpecs {
            guard let rule = TLSBridgeForwardRule.parse(
                spec: spec,
                localHost: effectiveHost,
                allowInsecureTLS: allowInsecureTLS
            ) else {
                throw RetroProxyConfigError.invalidTLSForwardSpec(spec)
            }
            rules.append(rule)
        }
        return rules
    }
}

// MARK: - HTTP Proxy Configuration

/// Runtime configuration for ``RetroHTTPProxyServer`` (RFC 9110 / RFC 9112 forward
/// HTTP proxy with upstream TLS 1.2/1.3 termination per RFC 8446).
public struct RetroHTTPProxyConfiguration: Codable, Sendable, Equatable {
    /// Local interface address to bind the TCP listener (e.g. `"0.0.0.0"` for LAN /
    /// MacIPGateway clients or `"127.0.0.1"` for local emulator loopback).
    public var bindHost: String
    /// Local listening TCP port (default `1984`; `0` requests an OS-assigned ephemeral
    /// port for automated loopback testing).
    public var port: UInt16
    /// HTML/CSS/image transformation profile applied to proxied upstream responses.
    public var transformMode: RetroTransformMode
    /// When `true`, `http://` requests targeting default port 80 are attempted over
    /// HTTPS (port 443) first, falling back to plaintext HTTP if TLS fails, and
    /// same-host `http://` → `https://` 3xx redirects are followed internally to avoid
    /// redirect loops on vintage clients.
    public var upgradeHTTPToHTTPS: Bool
    /// Target Wayback Machine timestamp (`YYYY`, `YYYYMM`, `YYYYMMDD`, or up to
    /// `YYYYMMDDhhmmss`) used when ``transformMode`` is ``RetroTransformMode/wayback``.
    public var waybackDate: String
    /// When `true` in ``RetroTransformMode/retro`` mode, transcodes `image/webp`,
    /// `image/avif`, `image/png`, `image/heic`, and `image/svg+xml` payloads to JPEG
    /// or GIF89a (`SVGRasterizer` works on all platforms; `ImageIO` handles raster
    /// formats on macOS).
    public var transcodeModernImages: Bool
    /// Maximum pixel width when downscaling transcoded images in Retro mode (`0`
    /// disables downscaling). Default `640` matches Classic Mac 640×480 displays.
    public var maxImageWidth: Int
    /// Disables X.509 certificate chain verification on upstream TLS connections
    /// (RFC 5280). Defaults to `false`; intended strictly for local loopback tests
    /// against self-signed fixtures.
    public var allowInsecureUpstreamTLS: Bool
    /// Hard upper bound (in bytes) on buffered upstream HTTP response bodies to
    /// prevent unbounded memory growth. Defaults to 32 MiB.
    public var maxBodyBytes: Int
    /// Upstream TCP/TLS connection establishment timeout in seconds.
    public var connectTimeoutSeconds: Int
    /// Base URL for Wayback Machine archive lookups (defaults to
    /// `"https://web.archive.org"`; overrideable for offline loopback tests).
    public var waybackBaseURL: String
    /// Lets clients reach services on this computer itself and link-local addresses through the
    /// proxy. Off by default: such services often trust every connection from this computer.
    public var allowLocalDestinations: Bool
    /// Serves clients from the whole Internet, not only this computer, private address ranges
    /// and directly attached networks.
    public var allowPublicClients: Bool
    /// Destination ports accepted for `CONNECT` tunnels.
    public var allowedConnectPorts: Set<UInt16>

    /// Creates a new ``RetroHTTPProxyConfiguration`` with vintage-browser defaults.
    public init(
        bindHost: String = "0.0.0.0",
        port: UInt16 = RetroProxyDefaults.httpPort,
        transformMode: RetroTransformMode = .passthrough,
        upgradeHTTPToHTTPS: Bool = true,
        waybackDate: String = "19991231",
        transcodeModernImages: Bool = true,
        maxImageWidth: Int = 640,
        allowInsecureUpstreamTLS: Bool = false,
        maxBodyBytes: Int = 32 * 1024 * 1024,
        connectTimeoutSeconds: Int = 20,
        waybackBaseURL: String = "https://web.archive.org",
        allowLocalDestinations: Bool = false,
        allowPublicClients: Bool = false,
        allowedConnectPorts: Set<UInt16> = RetroProxyDefaults.connectPorts
    ) {
        self.bindHost = bindHost
        self.port = port
        self.transformMode = transformMode
        self.upgradeHTTPToHTTPS = upgradeHTTPToHTTPS
        self.waybackDate = waybackDate
        self.transcodeModernImages = transcodeModernImages
        self.maxImageWidth = maxImageWidth
        self.allowInsecureUpstreamTLS = allowInsecureUpstreamTLS
        self.maxBodyBytes = maxBodyBytes
        self.connectTimeoutSeconds = connectTimeoutSeconds
        self.waybackBaseURL = waybackBaseURL
        self.allowLocalDestinations = allowLocalDestinations
        self.allowPublicClients = allowPublicClients
        self.allowedConnectPorts = allowedConnectPorts
    }
}

// MARK: - STARTTLS Protocol Selection

/// Upstream TLS negotiation mode used by ``RetroTLSBridgeServer`` and
/// ``STARTTLSStateMachine`` when bridging a plaintext Classic Mac TCP client to a
/// modern TLS-requiring server.
///
/// - ``none`` performs implicit TLS immediately upon TCP connect (RFC 8446 / RFC 8314
///   §3 for IMAPS `:993`, POP3S `:995`, SMTPS `:465`; IRCv3 TLS `:6697`; NNTPS
///   RFC 8143 `:563`).
/// - ``smtp`` performs explicit SMTP `EHLO` + `STARTTLS` upgrade (RFC 3207 / RFC 5321).
/// - ``imap`` performs explicit IMAP `CAPABILITY` + `STARTTLS` upgrade (RFC 2595 §3 / RFC 3501 §6.2.1).
/// - ``pop3`` performs explicit POP3 `STLS` upgrade (RFC 2595 §4 / RFC 1939).
public enum STARTTLSProtocol: String, CaseIterable, Codable, Sendable, Equatable {
    /// Implicit TLS immediately on TCP connect (IRC `:6697`, IMAPS `:993`, POP3S `:995`, SMTPS `:465`, NNTPS `:563`).
    case none = "none"
    /// Explicit SMTP `EHLO` + `STARTTLS` upgrade (RFC 3207, typically port 587).
    case smtp = "smtp"
    /// Explicit IMAP `CAPABILITY` + `STARTTLS` upgrade (RFC 2595 §3 / RFC 3501, typically port 143).
    case imap = "imap"
    /// Explicit POP3 `STLS` upgrade (RFC 2595 §4 / RFC 1939, typically port 110).
    case pop3 = "pop3"

    /// Full protocol label used in CLI output and error diagnostics.
    public var displayLabel: String {
        switch self {
        case .none: return "Implicit TLS"
        case .smtp: return "SMTP STARTTLS"
        case .imap: return "IMAP STARTTLS"
        case .pop3: return "POP3 STLS"
        }
    }

    /// Compact table-column label displayed in the Settings → Proxy TLS Bridge list.
    public var shortLabel: String {
        switch self {
        case .none: return "TLS"
        case .smtp: return "SMTP+TLS"
        case .imap: return "IMAP+TLS"
        case .pop3: return "POP3+TLS"
        }
    }
}

// MARK: - TLS Bridge Forward Rule

/// Single plaintext-to-TLS port-forwarding rule managed by ``RetroTLSBridgeServer``.
///
/// Mirrors a single client-mode service block in `stunnel`: binds a local plaintext
/// TCP socket on `localHost:localPort` for a Classic Mac app (Eudora, Claris Emailer,
/// Ircle, NewsWatcher) and dials `remoteHost:remotePort` over TLS 1.2/1.3 (either
/// implicitly or after negotiating ``startTLS``).
public struct TLSBridgeForwardRule: Identifiable, Codable, Sendable, Equatable {
    /// Stable unique identifier used to track bound ephemeral ports and table selection.
    public var id: UUID
    /// Human-friendly display label (e.g. `"Libera.Chat IRC"`).
    public var name: String
    /// Local interface address to bind (default `"0.0.0.0"`).
    public var localHost: String
    /// Local plaintext TCP listening port (`0` selects an ephemeral port for tests).
    public var localPort: UInt16
    /// Upstream TLS server DNS hostname or IP literal.
    public var remoteHost: String
    /// Upstream TLS server TCP port.
    public var remotePort: UInt16
    /// Implicit TLS (``STARTTLSProtocol/none``) or explicit application-layer STARTTLS upgrade.
    public var startTLS: STARTTLSProtocol
    /// Whether this rule should be bound when the TLS bridge starts.
    public var enabled: Bool
    /// Disables X.509 certificate verification for local loopback testing only.
    public var allowInsecureTLS: Bool

    /// Creates a new plaintext-to-TLS port-forwarding rule.
    public init(
        id: UUID = UUID(),
        name: String,
        localHost: String = "0.0.0.0",
        localPort: UInt16,
        remoteHost: String,
        remotePort: UInt16,
        startTLS: STARTTLSProtocol = .none,
        enabled: Bool = true,
        allowInsecureTLS: Bool = false
    ) {
        self.id = id
        self.name = name
        self.localHost = localHost
        self.localPort = localPort
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        self.startTLS = startTLS
        self.enabled = enabled
        self.allowInsecureTLS = allowInsecureTLS
    }

    /// Parses a colon-delimited CLI forwarding specification of the form
    /// `localPort:remoteHost:remotePort[:none|smtp|imap|pop3]` (also supports bracketed
    /// IPv6 literals such as `6667:[::1]:6697` or `1587:[::1]:587:smtp`).
    ///
    /// - Parameters:
    ///   - spec: Raw CLI `--forward` specification string.
    ///   - localHost: Local bind address applied to the parsed rule.
    ///   - allowInsecureTLS: Whether to disable upstream certificate verification.
    /// - Returns: A parsed ``TLSBridgeForwardRule``, or `nil` if the syntax or port range is invalid.
    public static func parse(
        spec: String,
        localHost: String = "0.0.0.0",
        allowInsecureTLS: Bool = false
    ) -> TLSBridgeForwardRule? {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // First colon separates localPort from the remainder (`remoteHost:remotePort[:mode]`).
        guard let firstColon = trimmed.firstIndex(of: ":"),
              let localPort = UInt16(trimmed[..<firstColon]) else {
            return nil
        }

        let afterLocal = trimmed[trimmed.index(after: firstColon)...]
        let remoteHost: String
        let afterHost: Substring

        // Support RFC 3986 §3.2.2 bracketed IPv6 literals (`[::1]:6697[:mode]`).
        if afterLocal.hasPrefix("[") {
            guard let closeBracket = afterLocal.firstIndex(of: "]") else { return nil }
            remoteHost = String(afterLocal[afterLocal.index(after: afterLocal.startIndex)..<closeBracket])
            let remainder = afterLocal[afterLocal.index(after: closeBracket)...]
            guard remainder.hasPrefix(":") else { return nil }
            afterHost = remainder.dropFirst()
        } else {
            guard let hostColon = afterLocal.firstIndex(of: ":") else { return nil }
            remoteHost = String(afterLocal[..<hostColon])
            afterHost = afterLocal[afterLocal.index(after: hostColon)...]
        }

        guard !remoteHost.isEmpty else { return nil }

        // Parse `remotePort` and optional `:starttls` suffix.
        let tailParts = afterHost.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard tailParts.count == 1 || tailParts.count == 2 else { return nil }
        guard let remotePort = UInt16(tailParts[0]), remotePort > 0 else { return nil }

        let startTLS: STARTTLSProtocol
        if tailParts.count == 2 && !tailParts[1].isEmpty {
            guard let parsed = STARTTLSProtocol(rawValue: tailParts[1].lowercased()) else {
                return nil
            }
            startTLS = parsed
        } else {
            startTLS = .none
        }

        return TLSBridgeForwardRule(
            name: "\(remoteHost):\(remotePort)",
            localHost: localHost,
            localPort: localPort,
            remoteHost: remoteHost,
            remotePort: remotePort,
            startTLS: startTLS,
            enabled: true,
            allowInsecureTLS: allowInsecureTLS
        )
    }

    /// Formatted `host:port` representation of the upstream TLS endpoint.
    public var remoteEndpoint: String {
        "\(remoteHost):\(remotePort)"
    }
}

// MARK: - Built-in Retro TLS Bridge Presets

/// Pre-configured forwarding templates for common Classic Mac internet workflows:
/// IRC (Ircle / Snak), IMAPS/POP3S/SMTPS/SMTP STARTTLS (Eudora / Claris Emailer /
/// Outlook Express), and NNTPS Usenet (MT-NewsWatcher / YA-NewsWatcher).
public enum TLSBridgePreset: String, CaseIterable, Sendable {
    /// Libera.Chat IRC over implicit TLS (`:6667` → `irc.libera.chat:6697`).
    case ircLibera = "irc"
    /// Implicit-TLS IMAP per RFC 8314 §3.3 (`:1143` → `:993`).
    case imaps = "imaps"
    /// Implicit-TLS POP3 per RFC 8314 §3.3 (`:1110` → `:995`).
    case pop3s = "pop3s"
    /// Implicit-TLS SMTP submission per RFC 8314 §3.3 (`:1465` → `:465`).
    case smtps = "smtps"
    /// Explicit SMTP STARTTLS submission per RFC 3207 (`:1587` → `:587`).
    case smtpStartTLS = "smtp-starttls"
    /// Implicit-TLS NNTP Usenet per RFC 8143 (`:1119` → `news.eternal-september.org:563`).
    case nntps = "nntps"

    /// Human-readable menu label displayed in the Settings → Proxy Presets pop-up.
    public var displayName: String {
        switch self {
        case .ircLibera: return "IRC — Libera.Chat (:6667 -> :6697)"
        case .imaps: return "IMAPS — Mail (:1143 -> :993)"
        case .pop3s: return "POP3S — Mail (:1110 -> :995)"
        case .smtps: return "SMTPS — Mail (:1465 -> :465)"
        case .smtpStartTLS: return "SMTP STARTTLS — Mail (:1587 -> :587)"
        case .nntps: return "NNTPS — Usenet (:1119 -> :563)"
        }
    }

    /// Materializes a ``TLSBridgeForwardRule`` for this preset bound to `localHost`.
    public func makeRule(localHost: String = "0.0.0.0", enabled: Bool = true) -> TLSBridgeForwardRule {
        switch self {
        case .ircLibera:
            return TLSBridgeForwardRule(
                name: "Libera.Chat IRC",
                localHost: localHost,
                localPort: 6667,
                remoteHost: "irc.libera.chat",
                remotePort: 6697,
                startTLS: .none,
                enabled: enabled
            )
        case .imaps:
            return TLSBridgeForwardRule(
                name: "IMAPS Mail",
                localHost: localHost,
                localPort: 1143,
                remoteHost: "imap.gmail.com",
                remotePort: 993,
                startTLS: .none,
                enabled: enabled
            )
        case .pop3s:
            return TLSBridgeForwardRule(
                name: "POP3S Mail",
                localHost: localHost,
                localPort: 1110,
                remoteHost: "pop.gmail.com",
                remotePort: 995,
                startTLS: .none,
                enabled: enabled
            )
        case .smtps:
            return TLSBridgeForwardRule(
                name: "SMTPS Mail",
                localHost: localHost,
                localPort: 1465,
                remoteHost: "smtp.gmail.com",
                remotePort: 465,
                startTLS: .none,
                enabled: enabled
            )
        case .smtpStartTLS:
            return TLSBridgeForwardRule(
                name: "SMTP STARTTLS",
                localHost: localHost,
                localPort: 1587,
                remoteHost: "smtp.gmail.com",
                remotePort: 587,
                startTLS: .smtp,
                enabled: enabled
            )
        case .nntps:
            return TLSBridgeForwardRule(
                name: "Eternal-September Usenet",
                localHost: localHost,
                localPort: 1119,
                remoteHost: "news.eternal-september.org",
                remotePort: 563,
                startTLS: .none,
                enabled: enabled
            )
        }
    }

    /// Starter preset list populated on first launch of AfterTalkGUI (IRC enabled by
    /// default; mail and Usenet entries pre-populated and ready to enable).
    public static func defaultRules(
        localHost: String = RetroProxyDefaults.tlsBindHost,
        allowInsecureTLS: Bool = false
    ) -> [TLSBridgeForwardRule] {
        [ircLibera, imaps, pop3s, smtpStartTLS, nntps].map { preset in
            var rule = preset.makeRule(localHost: localHost, enabled: preset == .ircLibera)
            rule.allowInsecureTLS = allowInsecureTLS
            return rule
        }
    }
}

// MARK: - Live Connection Log Ring Buffer

/// Subsystem tag distinguishing HTTP proxy transactions from TLS bridge sessions
/// inside ``RetroProxyLogBuffer``.
public enum RetroProxyLogKind: String, Codable, Sendable, Equatable {
    /// Entry recorded by ``RetroHTTPProxyServer``.
    case httpProxy = "HTTP"
    /// Entry recorded by ``RetroTLSBridgeServer``.
    case tlsBridge = "TLS"
}

/// Immutable telemetry record representing one completed HTTP proxy transaction or
/// one TLS bridge session lifecycle event (open, close, or error).
public struct RetroProxyLogEntry: Identifiable, Sendable, Equatable {
    /// Monotonically increasing sequence identifier assigned by ``RetroProxyLogBuffer``.
    public let id: UInt64
    /// Wall-clock timestamp when the event was recorded.
    public let timestamp: Date
    /// Subsystem that produced the entry (HTTP proxy vs. TLS bridge).
    public let kind: RetroProxyLogKind
    /// Remote IP address of the Classic Mac or local client.
    public let clientAddress: String
    /// Request line (`GET http://...`) or TLS forwarding summary (`Libera.Chat IRC (...)`).
    public let summary: String
    /// HTTP status line (`200 OK`, `502 Bad Gateway`) or TLS state (`TLS Connected`, `Closed`).
    public let status: String
    /// Total payload bytes transferred for the request or bridged TCP session.
    public let bytesTransferred: UInt64
    /// `true` when the entry represents a transport failure, TLS error, or HTTP 5xx status.
    public let isError: Bool

    /// Creates a new immutable log entry.
    public init(
        id: UInt64,
        timestamp: Date = Date(),
        kind: RetroProxyLogKind,
        clientAddress: String,
        summary: String,
        status: String,
        bytesTransferred: UInt64 = 0,
        isError: Bool = false
    ) {
        self.id = id
        self.timestamp = timestamp
        self.kind = kind
        self.clientAddress = clientAddress
        self.summary = summary
        self.status = status
        self.bytesTransferred = bytesTransferred
        self.isError = isError
    }
}

/// Thread-safe bounded ring buffer retaining the most recent ``RetroProxyLogEntry``
/// records from both ``RetroHTTPProxyServer`` and ``RetroTLSBridgeServer``.
///
/// Oldest entries are evicted FIFO once `capacity` is reached so long-running daemon
/// sessions consume strictly bounded memory.
public final class RetroProxyLogBuffer: Sendable {
    private struct State {
        var entries: [RetroProxyLogEntry] = []
        var nextID: UInt64 = 1
    }

    private let state = Locked(State())
    private let capacity: Int
    private let onEntry: (@Sendable (RetroProxyLogEntry) -> Void)?

    /// Initializes a ring buffer retaining at most `capacity` entries (clamped to `>= 1`).
    ///
    /// - Parameters:
    ///   - capacity: Maximum number of entries retained in memory.
    ///   - onEntry: Optional callback invoked outside the lock whenever a new entry is appended.
    public init(capacity: Int = 200, onEntry: (@Sendable (RetroProxyLogEntry) -> Void)? = nil) {
        self.capacity = max(1, capacity)
        self.onEntry = onEntry
    }

    /// Appends a new event to the ring buffer, evicting the oldest entry if full, and
    /// notifies `onEntry` outside the lock to prevent re-entrancy deadlocks.
    @discardableResult
    public func append(
        kind: RetroProxyLogKind,
        clientAddress: String,
        summary: String,
        status: String,
        bytesTransferred: UInt64 = 0,
        isError: Bool = false,
        timestamp: Date = Date()
    ) -> RetroProxyLogEntry {
        let entry = state.withLock { state in
            let entry = RetroProxyLogEntry(
                id: state.nextID,
                timestamp: timestamp,
                kind: kind,
                clientAddress: clientAddress,
                // The client chooses the address in it, and the web server the status. A terminal would obey their control
                // characters.
                summary: summary.sanitizedForDisplay(),
                status: status.sanitizedForDisplay(),
                bytesTransferred: bytesTransferred,
                isError: isError
            )
            state.nextID &+= 1
            state.entries.append(entry)
            // Enforce bounded ring capacity by evicting oldest entries from the front.
            if state.entries.count > capacity {
                state.entries.removeFirst(state.entries.count - capacity)
            }
            return entry
        }

        // Invoke observer outside lock so CLI logging or UI callbacks cannot deadlock.
        onEntry?(entry)
        return entry
    }

    /// Returns a chronological snapshot (oldest to newest) of currently retained entries.
    public func snapshot() -> [RetroProxyLogEntry] {
        state.withLock { $0.entries }
    }

    /// Removes all retained log entries while preserving backing array capacity.
    public func clear() {
        state.withLock { $0.entries.removeAll(keepingCapacity: true) }
    }
}

// MARK: - Live Statistics Snapshots

/// Point-in-time runtime counters exported by ``RetroHTTPProxyServer/stats()``.
public struct RetroHTTPProxyStats: Sendable, Equatable {
    /// Number of currently open client TCP connections.
    public var activeConnections: Int
    /// Cumulative number of HTTP requests handled since start.
    public var totalRequests: UInt64
    /// Cumulative response body bytes delivered to Classic Mac clients.
    public var totalBytesTransferred: UInt64
    /// Actual bound TCP port (useful when configured with ephemeral port `0`).
    public var boundPort: UInt16

    /// Creates a new HTTP proxy statistics snapshot.
    public init(
        activeConnections: Int = 0,
        totalRequests: UInt64 = 0,
        totalBytesTransferred: UInt64 = 0,
        boundPort: UInt16 = 0
    ) {
        self.activeConnections = activeConnections
        self.totalRequests = totalRequests
        self.totalBytesTransferred = totalBytesTransferred
        self.boundPort = boundPort
    }
}

/// Point-in-time runtime counters exported by ``RetroTLSBridgeServer/stats()``.
public struct RetroTLSBridgeStats: Sendable, Equatable {
    /// Number of active local TCP listening sockets currently bound.
    public var activeListeners: Int
    /// Number of currently open bridged client-to-TLS sessions.
    public var activeSessions: Int
    /// Cumulative bridged sessions opened since start.
    public var totalSessions: UInt64
    /// Cumulative bidirectional bytes relayed across all bridged sessions.
    public var totalBytesTransferred: UInt64

    /// Creates a new TLS bridge statistics snapshot.
    public init(
        activeListeners: Int = 0,
        activeSessions: Int = 0,
        totalSessions: UInt64 = 0,
        totalBytesTransferred: UInt64 = 0
    ) {
        self.activeListeners = activeListeners
        self.activeSessions = activeSessions
        self.totalSessions = totalSessions
        self.totalBytesTransferred = totalBytesTransferred
    }
}
