// AFPServerProber.swift
// AfterTalkClient
//
// Pure-Swift, SwiftImGui-free AFP server status prober (DSI GetStatus & ASP
// GetStatus / FPGetSrvrInfo) plus one-shot Bonjour (`_afpovertcp._tcp`) and
// SLP (UDP 427) discovery shared across GUI, CLI, and MCP frontends.
//
// Authoritative specifications:
// - *Inside AppleTalk, Second Edition* (1990), Ch. 11 (ASP `SPGetStatus` p. 11-29)
//   and Ch. 13 (`FPGetSrvrInfo` Fig. 13-17 pp. 13-96–13-98, 256 B `ICN#` volume icon+mask)
// - *Apple Filing Protocol Version 2.1–3.4*: `FPGetSrvrInfo` / DSI `GetStatus`
// - `docs/reverse-engineering/06-afp-appleshare.md`: ServerFlags, UAMs, TCP addresses
// - RFC 2165 / RFC 2608: Service Location Protocol (`service:afpovertcp://`)
// - RFC 6763: DNS-SD (`_afpovertcp._tcp`)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import AFPProtocol
public import AppleTalkCore
import Shared
#if os(macOS)
import Network
#endif

/// Structured result of an unauthenticated AFP `FPGetSrvrInfo` probe (over TCP/DSI or
/// AppleTalk/ASP).
///
/// Captures all metadata returned by `FPGetSrvrInfo` (*Inside AppleTalk, 2nd Ed.*, Ch. 13
/// pp. 13-96–13-98; AFP 2.1–3.4), including machine type, advertised AFP versions, UAM list,
/// `ServerFlags` bits, 16-byte `ServerSignature`, AFP 2.2+ network addresses, directory names,
/// and the optional 256-byte 32×32 1-bit custom server icon + mask (`ICN#`).
public struct AFPServerProbeResult: Codable, Equatable, Sendable {
    public let serverName: String
    public let utf8ServerName: String?
    public let machineType: String
    public let afpVersions: [String]
    public let supportedUAMs: [String]
    public let flags: UInt16
    public let supportsCopyFile: Bool
    public let supportsChangePassword: Bool
    public let supportsServerMessages: Bool
    public let supportsTCP: Bool
    public let supportsReconnect: Bool
    public let supportsUTF8ServerName: Bool
    public let hasCompatibleUAM: Bool
    public let incompatibilityReason: String?
    public let serverSignature: Data?
    public let signatureHex: String?
    public let tcpAddresses: [String]
    public let directoryNames: [String]
    /// Raw 256-byte Classic Mac `ICN#` custom server icon + mask (128 B 32×32 1-bit icon
    /// followed by 128 B 32×32 1-bit mask; *Inside AppleTalk* Ch. 13 Fig. 13-17), when present.
    public let volumeIconAndMask: Data?

    /// Preferred display name: AFP 3.x UTF-8 server name when non-empty, otherwise MacRoman `serverName`.
    public var preferredDisplayName: String? {
        if let utf8 = utf8ServerName {
            let trimmed = Self.trimASCIIWhitespace(utf8)
            if !trimmed.isEmpty { return trimmed }
        }
        let raw = Self.trimASCIIWhitespace(serverName)
        return raw.isEmpty ? nil : raw
    }

    public init(info: AFPServerInfo, transportKind: AFPVersionNegotiator.TransportType = .tcp) {
        self.serverName = info.serverName
        self.utf8ServerName = info.utf8ServerName
        self.machineType = info.machineType
        self.afpVersions = info.afpVersions
        self.supportedUAMs = info.uamList
        self.flags = info.serverFlags.rawValue
        self.supportsCopyFile = info.serverFlags.contains(.supportsCopyFile)
        self.supportsChangePassword = info.serverFlags.contains(.supportsChangeablePasswords)
        self.supportsServerMessages = info.serverFlags.contains(.supportsServerMessages)
        self.supportsTCP = info.serverFlags.contains(.supportsTCP)
        self.supportsReconnect = info.serverFlags.contains(.supportsReconnect)
        self.supportsUTF8ServerName = info.serverFlags.contains(.supportsUTF8ServerName)
        self.serverSignature = info.serverSignature
        self.signatureHex = info.serverSignature.map(Self.hexLowercase)
        self.tcpAddresses = info.networkAddresses.compactMap { addr in
            switch addr {
            case .ip(let host, let port):
                if let port { return "\(host):\(port)" }
                return host
            case .ipv6(let host, let port):
                if let port { return "[\(host)]:\(port)" }
                return "[\(host)]"
            case .dns(let name): return name
            case .unknown: return nil
            }
        }
        self.directoryNames = info.directoryNames
        self.volumeIconAndMask = info.volumeIconAndMask

        let eval = AFPServerProber.evaluateUAMCompatibility(info.uamList, transportKind: transportKind)
        self.hasCompatibleUAM = eval.compatible
        self.incompatibilityReason = eval.reason
    }

    /// Direct memberwise initializer for deterministic tests and demo fixtures.
    public init(
        serverName: String,
        utf8ServerName: String? = nil,
        machineType: String,
        afpVersions: [String],
        supportedUAMs: [String],
        flags: UInt16 = 0,
        supportsCopyFile: Bool = false,
        supportsChangePassword: Bool = false,
        supportsServerMessages: Bool = false,
        supportsTCP: Bool = false,
        supportsReconnect: Bool = false,
        supportsUTF8ServerName: Bool = false,
        hasCompatibleUAM: Bool = true,
        incompatibilityReason: String? = nil,
        serverSignature: Data? = nil,
        signatureHex: String? = nil,
        tcpAddresses: [String] = [],
        directoryNames: [String] = [],
        volumeIconAndMask: Data? = nil
    ) {
        self.serverName = serverName
        self.utf8ServerName = utf8ServerName
        self.machineType = machineType
        self.afpVersions = afpVersions
        self.supportedUAMs = supportedUAMs
        self.flags = flags
        self.supportsCopyFile = supportsCopyFile
        self.supportsChangePassword = supportsChangePassword
        self.supportsServerMessages = supportsServerMessages
        self.supportsTCP = supportsTCP
        self.supportsReconnect = supportsReconnect
        self.supportsUTF8ServerName = supportsUTF8ServerName
        self.hasCompatibleUAM = hasCompatibleUAM
        self.incompatibilityReason = incompatibilityReason
        self.serverSignature = serverSignature
        self.signatureHex = signatureHex ?? serverSignature.map(Self.hexLowercase)
        self.tcpAddresses = tcpAddresses
        self.directoryNames = directoryNames
        self.volumeIconAndMask = volumeIconAndMask
    }

    private static func trimASCIIWhitespace(_ text: String) -> String {
        var scalars = text.unicodeScalars[...]
        while let first = scalars.first, first == " " || first == "\t" || first == "\r" || first == "\n" {
            scalars.removeFirst()
        }
        while let last = scalars.last, last == " " || last == "\t" || last == "\r" || last == "\n" {
            scalars.removeLast()
        }
        return String(scalars)
    }

    private static func hexLowercase(_ data: Data) -> String {
        let digits: [UInt8] = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(data.count * 2)
        for byte in data {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}

/// Discovered Bonjour `_afpovertcp._tcp` AFP endpoint.
public struct BonjourDiscoveredAFPServer: Codable, Equatable, Sendable {
    public let serviceName: String
    public let domain: String
    public let host: String?
    public let port: UInt16
    public let probe: AFPServerProbeResult?

    public init(
        serviceName: String,
        domain: String,
        host: String?,
        port: UInt16,
        probe: AFPServerProbeResult? = nil
    ) {
        self.serviceName = serviceName
        self.domain = domain
        self.host = host
        self.port = port
        self.probe = probe
    }
}

/// Unauthenticated AFP server probing (AppleTalk ASP & TCP/DSI) and TCP-LAN discovery
/// (Bonjour & SLP).
public enum AFPServerProber {
    /// Evaluates whether an advertised UAM list includes any method supported by AfterTalk.
    public static func evaluateUAMCompatibility(
        _ supportedUAMs: [String],
        transportKind: AFPVersionNegotiator.TransportType = .tcp
    ) -> (compatible: Bool, reason: String?) {
        guard !supportedUAMs.isEmpty else {
            return (true, nil)
        }
        let preferred = AFPVersionNegotiator.preferredUAMs(for: transportKind)
        let supportsRegistered = preferred.contains {
            AFPVersionNegotiator.supportsUAM($0, serverUAMs: supportedUAMs)
        }
        let supportsGuest = AFPVersionNegotiator.supportsUAM("No User Authent", serverUAMs: supportedUAMs)
        if supportsRegistered || supportsGuest {
            return (true, nil)
        }
        return (false, "unsupported auth")
    }

    /// Probes an AppleTalk AFP server via unauthenticated ASP `SPGetStatus` / `FPGetSrvrInfo`
    /// (*Inside AppleTalk, 2nd Ed.*, Ch. 11 p. 11-29 & Ch. 13 pp. 13-96–13-98).
    ///
    /// Works identically across native EtherTalk/LToUDP/TashTalk/AURP/XPC and browser WASI
    /// virtual AppleTalk nodes via the caller-provided `ioFactory`.
    public static func probeAppleTalk(
        interface: String,
        serverSLS: AppleTalkAddress,
        sourceSocket: UInt8 = 244,
        localNode: UInt8 = 1,
        timeout: Duration = .seconds(3),
        ioFactory: @escaping @Sendable () throws -> any AppleTalkDatagramIO
    ) async throws -> AFPServerProbeResult {
        let transport = AppleTalkTransport(
            interface: interface,
            serverSLS: serverSLS,
            sourceSocket: sourceSocket,
            localNode: localNode,
            ioFactory: ioFactory
        )

        let probeTask = Task<Data, any Error> {
            try await transport.connect()
            do {
                let statusData = try await transport.getServerStatus()
                await transport.disconnect()
                return statusData
            } catch {
                await transport.disconnect()
                throw error
            }
        }

        let timeoutTask = Task {
            try? await Task.sleep(for: timeout)
            probeTask.cancel()
            await transport.disconnect()
        }

        do {
            let statusData = try await probeTask.value
            timeoutTask.cancel()
            let info = try AFPServerInfo(data: statusData)
            return AFPServerProbeResult(info: info, transportKind: .appleTalk)
        } catch {
            timeoutTask.cancel()
            throw error
        }
    }

    #if !os(WASI)
    /// Probes a TCP/DSI AFP server using DSI `GetStatus` (no login required), with optional bounded timeout.
    public static func probeTCP(
        host: String,
        port: UInt16 = 548,
        timeout: Duration? = nil
    ) async throws -> AFPServerProbeResult {
        let frameTransport = NIODSIFrameTransport(host: host, port: port)
        let session = DSISession(frameTransport: frameTransport)

        let probeTask = Task<Data, any Error> {
            try await session.connect()
            do {
                let statusData = try await session.getServerStatus()
                await session.disconnect()
                return statusData
            } catch {
                await session.disconnect()
                throw error
            }
        }

        let timeoutTask: Task<Void, Never>?
        if let timeout {
            timeoutTask = Task {
                try? await Task.sleep(for: timeout)
                probeTask.cancel()
                await session.disconnect()
            }
        } else {
            timeoutTask = nil
        }
        // Always cancel the timeout watchdog when `probeTask` exits early (e.g., ECONNREFUSED)
        // so it never fires later to call `session.disconnect()` unnecessarily.
        defer { timeoutTask?.cancel() }

        let statusData = try await probeTask.value
        let info = try AFPServerInfo(data: statusData)
        return AFPServerProbeResult(info: info, transportKind: .tcp)
    }

    /// Discovers AFP-over-TCP servers via SLP (RFC 2165 / RFC 2608, UDP 427).
    public static func discoverSLP(
        scope: String = SLPConstants.defaultScope,
        timeout: Duration = .seconds(2)
    ) async throws -> [SLPDiscoveredServer] {
        let ua = SLPUserAgent()
        return try await ua.discoverAFPServers(scopes: [scope], timeout: timeout)
    }

    /// Performs a bounded one-shot Bonjour (`_afpovertcp._tcp`) discovery scan on macOS.
    public static func discoverBonjour(
        timeout: Duration = .seconds(2),
        probeServers: Bool = true
    ) async -> [BonjourDiscoveredAFPServer] {
        #if os(macOS)
        let rawResults = await browseBonjourRaw(timeout: timeout)
        var servers: [BonjourDiscoveredAFPServer] = []
        for entry in rawResults {
            var probed: AFPServerProbeResult? = nil
            if probeServers, let host = entry.host {
                probed = try? await probeTCP(host: host, port: entry.port)
            }
            servers.append(BonjourDiscoveredAFPServer(
                serviceName: entry.serviceName,
                domain: entry.domain,
                host: entry.host,
                port: entry.port,
                probe: probed
            ))
        }
        return servers
        #else
        return []
        #endif
    }

    #if os(macOS)
    private struct RawBonjourEntry: Sendable {
        let serviceName: String
        let domain: String
        let host: String?
        let port: UInt16
    }

    private static func browseBonjourRaw(timeout: Duration) async -> [RawBonjourEntry] {
        let descriptor = NWBrowser.Descriptor.bonjour(type: "_afpovertcp._tcp", domain: nil)
        let parameters = NWParameters()
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: descriptor, using: parameters)
        let queue = DispatchQueue(label: "com.codebutler.aftertalk.bonjour.oneshot")

        let lock = NSLock()
        nonisolated(unsafe) var collected: [String: (name: String, domain: String, endpoint: NWEndpoint)] = [:]

        browser.browseResultsChangedHandler = { results, _ in
            lock.withLock {
                for result in results {
                    if case .service(let name, _, let domain, _) = result.endpoint {
                        collected["\(name)|\(domain)"] = (name, domain, result.endpoint)
                    }
                }
            }
        }
        browser.start(queue: queue)
        try? await Task.sleep(for: timeout)
        browser.cancel()

        let snapshot = lock.withLock { Array(collected.values) }
        var resolved: [RawBonjourEntry] = []
        for item in snapshot {
            let hostPort = await resolveBonjourEndpoint(item.endpoint, queue: queue)
            resolved.append(RawBonjourEntry(
                serviceName: item.name,
                domain: item.domain,
                host: hostPort?.host,
                port: hostPort?.port ?? 548
            ))
        }
        return resolved.sorted { $0.serviceName.localizedCaseInsensitiveCompare($1.serviceName) == .orderedAscending }
    }

    private static func resolveBonjourEndpoint(
        _ endpoint: NWEndpoint,
        queue: DispatchQueue
    ) async -> (host: String, port: UInt16)? {
        await withCheckedContinuation { continuation in
            let conn = NWConnection(to: endpoint, using: .tcp)
            let lock = NSLock()
            nonisolated(unsafe) var resumed = false
            let finish: @Sendable ((host: String, port: UInt16)?) -> Void = { value in
                let shouldResume = lock.withLock {
                    if resumed { return false }
                    resumed = true
                    return true
                }
                guard shouldResume else { return }
                conn.cancel()
                continuation.resume(returning: value)
            }

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let path = conn.currentPath,
                       let remote = path.remoteEndpoint,
                       case .hostPort(let host, let port) = remote {
                        let hostStr: String
                        switch host {
                        case .ipv4(let addr): hostStr = "\(addr)"
                        case .ipv6(let addr): hostStr = "\(addr)"
                        case .name(let name, _): hostStr = name
                        @unknown default: hostStr = "\(host)"
                        }
                        finish((hostStr, port.rawValue))
                    } else {
                        finish(nil)
                    }
                case .failed, .cancelled:
                    finish(nil)
                default:
                    break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + .seconds(2)) {
                finish(nil)
            }
        }
    }
    #endif
    #endif
}
