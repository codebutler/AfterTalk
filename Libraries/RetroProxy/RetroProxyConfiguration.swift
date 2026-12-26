// RetroProxyConfiguration.swift
// RetroProxy
//
// Configuration models, built-in Classic Mac TLS bridge presets, runtime telemetry
// snapshots, and a bounded thread-safe connection log ring buffer shared across
// the Retro HTTP Proxy (RFC 9110 / RFC 9112) and Retro TLS Bridge (RFC 8446 /
// RFC 3207 / RFC 2595).

import Foundation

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

// MARK: - HTTP Proxy Configuration

/// Runtime configuration for ``RetroHTTPProxyServer`` (RFC 9110 / RFC 9112 forward
/// HTTP proxy with upstream TLS 1.2/1.3 termination per RFC 8446).
public struct RetroHTTPProxyConfiguration: Codable, Sendable, Equatable {
    /// Local interface address to bind the TCP listener (e.g. `"0.0.0.0"` for LAN /
    /// MacIPGateway clients or `"127.0.0.1"` for local emulator loopback).
    public var bindHost: String
    /// Local listening TCP port (default `8080`; `0` requests an OS-assigned ephemeral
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

    /// Creates a new ``RetroHTTPProxyConfiguration`` with vintage-browser defaults.
    public init(
        bindHost: String = "0.0.0.0",
        port: UInt16 = 8080,
        transformMode: RetroTransformMode = .passthrough,
        upgradeHTTPToHTTPS: Bool = true,
        waybackDate: String = "19991231",
        transcodeModernImages: Bool = true,
        maxImageWidth: Int = 640,
        allowInsecureUpstreamTLS: Bool = false,
        maxBodyBytes: Int = 32 * 1024 * 1024,
        connectTimeoutSeconds: Int = 20,
        waybackBaseURL: String = "https://web.archive.org"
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
    public static func defaultRules() -> [TLSBridgeForwardRule] {
        [
            TLSBridgePreset.ircLibera.makeRule(enabled: true),
            TLSBridgePreset.imaps.makeRule(enabled: false),
            TLSBridgePreset.pop3s.makeRule(enabled: false),
            TLSBridgePreset.smtpStartTLS.makeRule(enabled: false),
            TLSBridgePreset.nntps.makeRule(enabled: false),
        ]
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
public final class RetroProxyLogBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var entries: [RetroProxyLogEntry] = []
    private var nextID: UInt64 = 1
    private var onEntry: (@Sendable (RetroProxyLogEntry) -> Void)?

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
        lock.lock()
        let entry = RetroProxyLogEntry(
            id: nextID,
            timestamp: timestamp,
            kind: kind,
            clientAddress: clientAddress,
            summary: summary,
            status: status,
            bytesTransferred: bytesTransferred,
            isError: isError
        )
        nextID &+= 1
        entries.append(entry)
        // Enforce bounded ring capacity by evicting oldest entries from the front.
        if entries.count > capacity {
            entries.removeFirst(entries.count - capacity)
        }
        let callback = onEntry
        lock.unlock()

        // Invoke observer outside lock so CLI logging or UI callbacks cannot deadlock.
        callback?(entry)
        return entry
    }

    /// Returns a chronological snapshot (oldest to newest) of currently retained entries.
    public func snapshot() -> [RetroProxyLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    /// Removes all retained log entries while preserving backing array capacity.
    public func clear() {
        lock.lock()
        entries.removeAll(keepingCapacity: true)
        lock.unlock()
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
