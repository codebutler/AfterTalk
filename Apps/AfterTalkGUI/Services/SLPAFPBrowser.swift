// SLPAFPBrowser.swift
// AfterTalkGUI
//
// Live SLPv1/SLPv2 (UDP port 427) AFP-over-TCP server discovery for Mac OS 8.5–9
// Personal File Sharing, AppleShare IP, Netatalk, and AfterTalk servers.
// Runs independently of AppleTalk Active/Inactive state on both macOS and Linux,
// and asynchronously probes each discovered endpoint with DSI GetStatus (FPGetSrvrInfo,
// no login) to enrich server name, ServerSignature, AFP versions, and UAM compatibility.

import Foundation
import Logging
import AFPProtocol
import AppleTalkCore
import SwiftImGui

/// An AFP-over-TCP server discovered via Service Location Protocol (SLPv1 `224.0.1.22:427`
/// per RFC 2165 or SLPv2 `239.255.255.253:427` per RFC 2608).
///
/// Enriched asynchronously via a login-free DSI `GetStatus` (`FPGetSrvrInfo`, AFP 2.2) probe
/// so the Chooser can display the authoritative server name, check UAM compatibility, and
/// deduplicate dual-advertised hosts against Bonjour (`_afpovertcp._tcp`) and AppleTalk NBP
/// using the 16-byte `ServerSignature`.
struct SLPAFPServer: Identifiable, Equatable, Sendable {
    let id: String
    let serviceName: String
    let host: String
    let port: UInt16
    let url: String
    let slpVersion: SLPVersion
    var serverName: String?
    var supportedUAMs: [String]
    var supportedAFPVersions: [String]
    var serverSignature: Data?
    var hasCompatibleUAM: Bool
    var incompatibilityReason: String?

    /// Display name for the Chooser: prefers the AFP server name from FPGetSrvrInfo
    /// when probed and non-empty, falling back to the SLP advertised name.
    var displayName: String {
        if let probed = serverName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !probed.isEmpty, probed != "Unknown" {
            return probed
        }
        return serviceName
    }

    var incompatibilityTooltip: String {
        if !supportedUAMs.isEmpty {
            let list = supportedUAMs.joined(separator: ", ")
            return "Unsupported authentication method (server advertises: \(list))."
        }
        if let reason = incompatibilityReason, !reason.isEmpty {
            return "Cannot connect: \(reason)."
        }
        return "Server requires an unsupported authentication method."
    }

    init(
        id: String? = nil,
        serviceName: String,
        host: String,
        port: UInt16 = SLPConstants.defaultAFPPort,
        url: String? = nil,
        slpVersion: SLPVersion = .v2,
        serverName: String? = nil,
        supportedUAMs: [String] = [],
        supportedAFPVersions: [String] = [],
        serverSignature: Data? = nil,
        hasCompatibleUAM: Bool = true,
        incompatibilityReason: String? = nil
    ) {
        self.id = id ?? "\(host.lowercased()):\(port)"
        self.serviceName = serviceName
        self.host = host
        self.port = port
        self.url = url ?? SLPServiceURL.afpOverTCPURL(host: host, port: port, name: serviceName)
        self.slpVersion = slpVersion
        self.serverName = serverName
        self.supportedUAMs = supportedUAMs
        self.supportedAFPVersions = supportedAFPVersions
        self.serverSignature = serverSignature
        self.hasCompatibleUAM = hasCompatibleUAM
        self.incompatibilityReason = incompatibilityReason
    }
}

private struct SLPProbeOutcome: Sendable {
    var serverName: String?
    var supportedUAMs: [String]
    var supportedAFPVersions: [String]
    var serverSignature: Data?
    var didParseServerInfo: Bool
}

/// Cross-platform (macOS + Linux) live SLPv1/SLPv2 browser for the Chooser window.
///
/// Periodically queries both `service:afpovertcp` (RFC 2609) and `afp` (Mac OS 8.5–9 Network Browser /
/// Netatalk 2.x) over UDP port 427 via `SLPUserAgent`, expires unseen endpoints after `staleExpirySeconds`,
/// and probes each newly discovered `(host, port)` with DSI `GetStatus` to fetch UAM compatibility
/// and `ServerSignature` metadata.
@MainActor
final class SLPAFPBrowser {
    private let logger = Logger(label: "com.codebutler.aftertalk.gui.slp")
    private static let queryTimeout: Duration = .milliseconds(1200)
    private static let pollInterval: Duration = .seconds(8)
    private static let staleExpirySeconds: TimeInterval = 25
    private static let probeTimeout: Duration = .seconds(3)

    @State var isBrowsing: Bool = false
    @State var servers: [SLPAFPServer] = []

    /// Callback fired whenever the discovered SLP server list or browsing state changes.
    var onUpdate: (() -> Void)?

    private var generation: UInt64 = 0
    private var browseTask: Task<Void, Never>?
    private var serversByID: [String: SLPAFPServer] = [:]
    private var lastSeenByID: [String: Date] = [:]
    private var probeTasks: [String: Task<Void, Never>] = [:]
    private let userAgent = SLPUserAgent()

    // MARK: - Lifecycle

    /// Begin periodic SLPv1/SLPv2 multicast discovery on UDP port 427 (independent of AppleTalk Active state).
    func start() {
        guard browseTask == nil else { return }

        generation &+= 1
        let gen = generation
        serversByID = [:]
        lastSeenByID = [:]
        cancelAllProbeTasks()
        isBrowsing = true
        recomputePublished()

        let ua = userAgent
        browseTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.generation == gen else { return }
                let discovered: [SLPDiscoveredServer]
                do {
                    discovered = try await ua.discoverAFPServers(
                        timeout: Self.queryTimeout,
                        retries: 2,
                        fetchMissingNames: true
                    )
                } catch is CancellationError {
                    return
                } catch {
                    self.logger.debug("SLP discovery cycle failed: \(error.localizedDescription)")
                    discovered = []
                }

                guard !Task.isCancelled, self.generation == gen else { return }
                self.mergeDiscoveryResults(discovered, generation: gen)

                do {
                    try await Task.sleep(for: Self.pollInterval)
                } catch {
                    return
                }
            }
        }
    }

    /// Stop periodic SLP queries and cancel any in-flight DSI `GetStatus` probe tasks.
    func stop() {
        generation &+= 1
        browseTask?.cancel()
        browseTask = nil
        cancelAllProbeTasks()
        isBrowsing = false
    }

    /// Clear all cached SLP results and notify observers.
    func clearResults() {
        cancelAllProbeTasks()
        serversByID = [:]
        lastSeenByID = [:]
        servers = []
        onUpdate?()
    }

    /// Populate deterministic demo SLP AFP servers for automated UI screenshot capture.
    func seedDemo(servers demoServers: [SLPAFPServer]) {
        stop()
        serversByID = [:]
        lastSeenByID = [:]
        let now = Date()
        for srv in demoServers {
            serversByID[srv.id] = srv
            lastSeenByID[srv.id] = now
        }
        isBrowsing = true
        recomputePublished()
    }

    // MARK: - Discovery Result Merging & Probing

    private func mergeDiscoveryResults(_ discovered: [SLPDiscoveredServer], generation gen: UInt64) {
        let now = Date()
        for entry in discovered {
            let id = entry.id
            lastSeenByID[id] = now

            if var existing = serversByID[id] {
                if existing.serverName == nil && entry.name != existing.serviceName && entry.name != entry.host {
                    existing = SLPAFPServer(
                        id: existing.id,
                        serviceName: entry.name,
                        host: existing.host,
                        port: existing.port,
                        url: entry.url,
                        slpVersion: entry.slpVersion,
                        serverName: existing.serverName,
                        supportedUAMs: existing.supportedUAMs,
                        supportedAFPVersions: existing.supportedAFPVersions,
                        serverSignature: existing.serverSignature,
                        hasCompatibleUAM: existing.hasCompatibleUAM,
                        incompatibilityReason: existing.incompatibilityReason
                    )
                    serversByID[id] = existing
                }
            } else {
                let initial = SLPAFPServer(
                    id: id,
                    serviceName: entry.name,
                    host: entry.host,
                    port: entry.port,
                    url: entry.url,
                    slpVersion: entry.slpVersion
                )
                serversByID[id] = initial
                startProbe(for: initial, generation: gen)
            }
        }

        // Expire servers not seen recently
        for (id, seen) in Array(lastSeenByID) where now.timeIntervalSince(seen) > Self.staleExpirySeconds {
            probeTasks.removeValue(forKey: id)?.cancel()
            serversByID.removeValue(forKey: id)
            lastSeenByID.removeValue(forKey: id)
        }

        recomputePublished()
    }

    private func startProbe(for server: SLPAFPServer, generation gen: UInt64) {
        let id = server.id
        let host = server.host
        let port = server.port
        probeTasks[id]?.cancel()
        probeTasks[id] = Task { [weak self] in
            let outcome = await Self.probeEndpoint(host: host, port: port)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.generation == gen else { return }
                self.probeTasks.removeValue(forKey: id)
                guard var current = self.serversByID[id] else { return }

                if outcome.didParseServerInfo {
                    if let probedName = outcome.serverName, !probedName.isEmpty, probedName != "Unknown" {
                        current.serverName = probedName
                    }
                    current.supportedUAMs = outcome.supportedUAMs
                    current.supportedAFPVersions = outcome.supportedAFPVersions
                    current.serverSignature = outcome.serverSignature

                    let compat = BonjourAFPServer.evaluateUAMCompatibility(supportedUAMs: outcome.supportedUAMs)
                    current.hasCompatibleUAM = compat.compatible
                    current.incompatibilityReason = compat.reason
                }

                self.serversByID[id] = current
                self.recomputePublished()
            }
        }
    }

    private func cancelAllProbeTasks() {
        for task in probeTasks.values {
            task.cancel()
        }
        probeTasks.removeAll()
    }

    private func recomputePublished() {
        servers = serversByID.values.sorted { a, b in
            let cmp = a.displayName.localizedCaseInsensitiveCompare(b.displayName)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return a.id < b.id
        }
        onUpdate?()
    }

    // MARK: - Cross-Platform DSI GetStatus Probe

    /// Open a short-lived DSI/TCP connection to `host:port`, request `FPGetSrvrInfo` via `DSIGetStatus`
    /// without logging in, and extract server name, AFP versions, UAM list, and 16-byte `ServerSignature`.
    private nonisolated static func probeEndpoint(host: String, port: UInt16) async -> SLPProbeOutcome {
        var outcome = SLPProbeOutcome(
            serverName: nil,
            supportedUAMs: [],
            supportedAFPVersions: [],
            serverSignature: nil,
            didParseServerInfo: false
        )

        let transport = DSITransport(host: host, port: port)
        let probeTask = Task<Data?, Never> {
            do {
                try await transport.connect()
                let payload = try await transport.getServerStatus()
                await transport.disconnect()
                return payload
            } catch {
                await transport.disconnect()
                return nil
            }
        }
        let timeoutTask = Task {
            try? await Task.sleep(for: probeTimeout)
            probeTask.cancel()
            await transport.disconnect()
        }
        let payload = await probeTask.value
        timeoutTask.cancel()

        guard let payload, let info = try? AFPServerInfo(data: payload) else {
            return outcome
        }

        let preferredName: String? = {
            if let utf8 = info.utf8ServerName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !utf8.isEmpty {
                return utf8
            }
            let raw = info.serverName.trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.isEmpty ? nil : raw
        }()

        outcome.serverName = preferredName
        outcome.supportedUAMs = info.uamList
        outcome.supportedAFPVersions = info.afpVersions
        outcome.serverSignature = info.serverSignature
        outcome.didParseServerInfo = true
        return outcome
    }
}
