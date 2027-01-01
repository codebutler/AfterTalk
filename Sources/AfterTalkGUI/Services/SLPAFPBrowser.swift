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
import AfterTalkClient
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

/// What a server found with SLP has told about itself.
struct SLPProbeOutcome: Sendable {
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
    let logger = Logger(label: "com.codebutler.aftertalk.gui.slp")
    static let queryTimeout: Duration = .milliseconds(1200)
    static let pollInterval: Duration = .seconds(8)
    static let staleExpirySeconds: TimeInterval = 25
    static let probeTimeout: Duration = .seconds(3)
    static let maxServers = 250

    @State var isBrowsing: Bool = false
    @State var servers: [SLPAFPServer] = []

    /// Callback fired whenever the discovered SLP server list or browsing state changes.
    var onUpdate: (() -> Void)?

    var platformRuntime: AnyObject?
    var generation: UInt64 = 0
    var browseTask: Task<Void, Never>?
    var serversByID: [String: SLPAFPServer] = [:]
    var lastSeenByID: [String: Date] = [:]
    var probeTasks: [String: Task<Void, Never>] = [:]

    // MARK: - Lifecycle

    // Platform lifecycle lives in `Backends/SLPBrowser+Native.swift` and `WASI/Backends/SLPBrowser+WASI.swift`.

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

    func mergeDiscoveryResults(_ discovered: [SLPDiscoveredServer], generation gen: UInt64) {
        let now = Date()
        for entry in discovered {
            let id = entry.id
            guard serversByID[id] != nil || serversByID.count < Self.maxServers else { continue }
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
                startProbe(for: initial, namedBy: entry.responderAddress, generation: gen)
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

    /// Asks the server for its name and login methods.
    ///
    /// - Parameter responder: Who told about the server. Nobody may make this computer connect to other
    ///   hosts, so only servers that announce themselves are asked. The others are listed without that.
    private func startProbe(for server: SLPAFPServer, namedBy responder: String, generation gen: UInt64) {
        let id = server.id
        let host = server.host
        let port = server.port
        probeTasks[id]?.cancel()
        probeTasks[id] = Task { [weak self] in
            let found = await ServerProbes.shared.run { () -> SLPProbeOutcome? in
                guard await Self.isAddress(responder, of: host) else { return nil }
                return await Self.probeEndpoint(host: host, port: port)
            }
            guard !Task.isCancelled else { return }
            let outcome = found ?? SLPProbeOutcome(
                serverName: nil, supportedUAMs: [], supportedAFPVersions: [], serverSignature: nil,
                didParseServerInfo: false
            )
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

    func cancelAllProbeTasks() {
        for task in probeTasks.values {
            task.cancel()
        }
        probeTasks.removeAll()
    }

    func recomputePublished() {
        servers = serversByID.values.sorted { a, b in
            let cmp = a.displayName.localizedCaseInsensitiveCompare(b.displayName)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return a.id < b.id
        }
        onUpdate?()
    }

    // MARK: - Cross-Platform DSI GetStatus Probe

}
