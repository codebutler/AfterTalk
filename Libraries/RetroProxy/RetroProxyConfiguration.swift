// RetroProxyConfiguration.swift
// RetroProxy
//
// Shared configuration types, presets, statistics, and thread-safe connection log
// ring buffer for the Retro HTTP Proxy and Retro TLS Bridge (mini stunnel).

import Foundation

// MARK: - HTTP Proxy Transform Mode

public enum RetroTransformMode: String, CaseIterable, Codable, Sendable, Equatable {
    /// Rewrite https:// links and redirects to http:// while keeping page markup intact.
    case passthrough = "passthrough"
    /// Strip modern JS/CSS/SVG bloat, simplify to HTML 3.2/4.0, and transcode modern images.
    case retro = "retro"
    /// Route requests transparently through the Internet Archive Wayback Machine for a target date.
    case wayback = "wayback"

    public var displayLabel: String {
        switch self {
        case .passthrough: return "Pass-through TLS Downgrade"
        case .retro: return "Retro / Readability"
        case .wayback: return "Wayback Machine"
        }
    }

    public var shortLabel: String {
        switch self {
        case .passthrough: return "TLS Downgrade"
        case .retro: return "Retro"
        case .wayback: return "Wayback"
        }
    }
}

// MARK: - HTTP Proxy Configuration

public struct RetroHTTPProxyConfiguration: Codable, Sendable, Equatable {
    /// Local interface/address to bind (e.g., "0.0.0.0" or "127.0.0.1").
    public var bindHost: String
    /// Local listening port (0 binds an ephemeral port for testing).
    public var port: UInt16
    /// Transformation mode applied to proxied responses.
    public var transformMode: RetroTransformMode
    /// When enabled, attempt HTTPS upstream (or transparently follow HTTP->HTTPS upgrades).
    public var upgradeHTTPToHTTPS: Bool
    /// Optional YYYYMMDD (or YYYYMMDDhhmmss) date pin for Wayback Machine mode.
    public var waybackDate: String
    /// Transcode modern image formats (WebP/AVIF/PNG) to JPEG/GIF in Retro mode when codecs are available.
    public var transcodeModernImages: Bool
    /// Optional maximum image width in pixels when transcoding images in Retro mode.
    public var maxImageWidth: Int
    /// Allow untrusted/self-signed upstream TLS certificates (for local testing/development).
    public var allowInsecureUpstreamTLS: Bool
    /// Maximum upstream response body size in bytes.
    public var maxBodyBytes: Int
    /// Upstream TCP/TLS connection timeout in seconds.
    public var connectTimeoutSeconds: Int
    /// Optional custom Wayback base URL (defaults to "https://web.archive.org"; overrideable in tests).
    public var waybackBaseURL: String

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

public enum STARTTLSProtocol: String, CaseIterable, Codable, Sendable, Equatable {
    /// Implicit TLS immediately on TCP connect (IRC :6697, IMAPS :993, POP3S :995, SMTPS :465, NNTPS :563).
    case none = "none"
    /// SMTP EHLO + STARTTLS upgrade (RFC 3207, typically port 587).
    case smtp = "smtp"
    /// IMAP CAPABILITY + STARTTLS upgrade (RFC 2595 / 3501, typically port 143).
    case imap = "imap"
    /// POP3 STLS upgrade (RFC 2595, typically port 110).
    case pop3 = "pop3"

    public var displayLabel: String {
        switch self {
        case .none: return "Implicit TLS"
        case .smtp: return "SMTP STARTTLS"
        case .imap: return "IMAP STARTTLS"
        case .pop3: return "POP3 STLS"
        }
    }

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

public struct TLSBridgeForwardRule: Identifiable, Codable, Sendable, Equatable {
    public var id: UUID
    public var name: String
    public var localHost: String
    public var localPort: UInt16
    public var remoteHost: String
    public var remotePort: UInt16
    public var startTLS: STARTTLSProtocol
    public var enabled: Bool
    public var allowInsecureTLS: Bool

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

    /// Parses CLI spec `localPort:remoteHost:remotePort[:none|smtp|imap|pop3]`.
    public static func parse(
        spec: String,
        localHost: String = "0.0.0.0",
        allowInsecureTLS: Bool = false
    ) -> TLSBridgeForwardRule? {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3 || parts.count == 4 else { return nil }
        guard let localPort = UInt16(parts[0]),
              !parts[1].isEmpty,
              let remotePort = UInt16(parts[2]), remotePort > 0 else {
            return nil
        }
        let startTLS: STARTTLSProtocol
        if parts.count == 4 && !parts[3].isEmpty {
            guard let parsed = STARTTLSProtocol(rawValue: parts[3].lowercased()) else {
                return nil
            }
            startTLS = parsed
        } else {
            startTLS = .none
        }
        return TLSBridgeForwardRule(
            name: "\(parts[1]):\(remotePort)",
            localHost: localHost,
            localPort: localPort,
            remoteHost: parts[1],
            remotePort: remotePort,
            startTLS: startTLS,
            enabled: true,
            allowInsecureTLS: allowInsecureTLS
        )
    }

    public var remoteEndpoint: String {
        "\(remoteHost):\(remotePort)"
    }
}

// MARK: - Built-in Retro TLS Bridge Presets

public enum TLSBridgePreset: String, CaseIterable, Sendable {
    case ircLibera = "irc"
    case imaps = "imaps"
    case pop3s = "pop3s"
    case smtps = "smtps"
    case smtpStartTLS = "smtp-starttls"
    case nntps = "nntps"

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

    /// Sensible default starter list for the GUI (IRC enabled, mail/news ready to toggle).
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

public enum RetroProxyLogKind: String, Codable, Sendable, Equatable {
    case httpProxy = "HTTP"
    case tlsBridge = "TLS"
}

public struct RetroProxyLogEntry: Identifiable, Sendable, Equatable {
    public let id: UInt64
    public let timestamp: Date
    public let kind: RetroProxyLogKind
    public let clientAddress: String
    public let summary: String
    public let status: String
    public let bytesTransferred: UInt64
    public let isError: Bool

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

/// Thread-safe ring buffer of recent proxy requests and TLS bridge sessions.
public final class RetroProxyLogBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var entries: [RetroProxyLogEntry] = []
    private var nextID: UInt64 = 1
    private var onEntry: (@Sendable (RetroProxyLogEntry) -> Void)?

    public init(capacity: Int = 200, onEntry: (@Sendable (RetroProxyLogEntry) -> Void)? = nil) {
        self.capacity = max(1, capacity)
        self.onEntry = onEntry
    }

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
        if entries.count > capacity {
            entries.removeFirst(entries.count - capacity)
        }
        let callback = onEntry
        lock.unlock()

        callback?(entry)
        return entry
    }

    public func snapshot() -> [RetroProxyLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    public func clear() {
        lock.lock()
        entries.removeAll(keepingCapacity: true)
        lock.unlock()
    }
}

// MARK: - Live Statistics Snapshots

public struct RetroHTTPProxyStats: Sendable, Equatable {
    public var activeConnections: Int
    public var totalRequests: UInt64
    public var totalBytesTransferred: UInt64
    public var boundPort: UInt16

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

public struct RetroTLSBridgeStats: Sendable, Equatable {
    public var activeListeners: Int
    public var activeSessions: Int
    public var totalSessions: UInt64
    public var totalBytesTransferred: UInt64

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
