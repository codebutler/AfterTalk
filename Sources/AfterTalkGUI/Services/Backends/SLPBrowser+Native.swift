// SLPBrowser+Native.swift
// AfterTalkGUI
//
// Native macOS/Linux backend for `SLPAFPBrowser` (matched by `WASI/Backends/SLPBrowser+WASI.swift`).

#if !os(WASI)

import AppleNetworkAssistant
import Foundation
import AfterTalkClient
import AppleTalkCore
import Logging

// MARK: - SLPAFPBrowser Native Backend

/// The running search of `SLPAFPBrowser`.
private final class SLPAFPNativeState {
    let userAgent = SLPUserAgent()
}

extension SLPAFPBrowser {
    private var nativeState: SLPAFPNativeState {
        if let existing = platformRuntime as? SLPAFPNativeState { return existing }
        let created = SLPAFPNativeState()
        platformRuntime = created
        return created
    }

    var userAgent: SLPUserAgent {
        nativeState.userAgent
    }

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

    /// Whether `host`, the name or address in an announcement, is the computer at `address`.
    nonisolated static func isAddress(_ address: String, of host: String) async -> Bool {
        if address == host || address.hasPrefix("127.") { return true }
        guard let wanted = try? await ANAUDPSocket.resolveIPv4Async(address) else { return false }
        return (try? await ANAUDPSocket.resolveIPv4Async(host)) == wanted
    }

    nonisolated static func probeEndpoint(host: String, port: UInt16) async -> SLPProbeOutcome {
        guard let probed = try? await AFPServerProber.probeTCP(host: host, port: port, timeout: probeTimeout) else {
            return SLPProbeOutcome(
                serverName: nil,
                supportedUAMs: [],
                supportedAFPVersions: [],
                serverSignature: nil,
                didParseServerInfo: false
            )
        }
        return SLPProbeOutcome(
            serverName: probed.preferredDisplayName,
            supportedUAMs: probed.supportedUAMs,
            supportedAFPVersions: probed.afpVersions,
            serverSignature: probed.serverSignature,
            didParseServerInfo: true
        )
    }
}

#endif
