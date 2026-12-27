// AFPServerProber.swift
// AfterTalkClient
//
// Pure-Swift, SwiftImGui-free AFP server status prober (DSI GetStatus & ASP
// GetStatus / FPGetSrvrInfo) plus one-shot Bonjour (`_afpovertcp._tcp`) and
// SLP (UDP 427) discovery shared across CLI and MCP frontends.
//
// Authoritative specifications:
// - Apple Filing Protocol Reference / AFP 2.1-3.4: FPGetSrvrInfo (DSI GetStatus)
// - RFC 2165 / RFC 2608: Service Location Protocol (`service:afpovertcp://`)
// - RFC 6763: DNS-SD (`_afpovertcp._tcp`)

#if !os(WASI)
public import Foundation
public import AFPProtocol
public import AppleTalkCore
import Shared
#if os(macOS)
import Network
#endif

/// Structured result of an unauthenticated AFP `FPGetSrvrInfo` probe.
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
    public let supportsReconnect: Bool
    public let supportsUTF8ServerName: Bool
    public let hasCompatibleUAM: Bool
    public let incompatibilityReason: String?
    public let serverSignature: Data?
    public let signatureHex: String?
    public let tcpAddresses: [String]

    /// Preferred display name: AFP 3.x UTF-8 server name when non-empty, otherwise MacRoman `serverName`.
    public var preferredDisplayName: String? {
        if let utf8 = utf8ServerName?.trimmingCharacters(in: .whitespacesAndNewlines), !utf8.isEmpty {
            return utf8
        }
        let raw = serverName.trimmingCharacters(in: .whitespacesAndNewlines)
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
        self.supportsReconnect = info.serverFlags.contains(.supportsReconnect)
        self.supportsUTF8ServerName = info.serverFlags.contains(.supportsUTF8ServerName)
        self.serverSignature = info.serverSignature
        self.signatureHex = info.serverSignature?.map { String(format: "%02x", $0) }.joined()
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

        let eval = AFPServerProber.evaluateUAMCompatibility(info.uamList, transportKind: transportKind)
        self.hasCompatibleUAM = eval.compatible
        self.incompatibilityReason = eval.reason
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

/// Unauthenticated AFP server probing and TCP-LAN discovery (Bonjour & SLP).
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

        let statusData = try await probeTask.value
        timeoutTask?.cancel()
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
}
#endif
