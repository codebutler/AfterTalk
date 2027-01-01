// SLPBrowser+WASI.swift
// AfterTalkGUI
//
// Browser/WebAssembly backend for `SLPAFPBrowser` performing SLPv1/v2 multicast
// discovery over `WASIVNetUDPSocket` (UDP :427) and login-free DSI `GetStatus`
// probing over `WASIVNetDSIFrameTransport`.

#if os(WASI)

import Foundation
import AFPProtocol
import AfterTalkClient
import AppleTalkCore

// MARK: - SLPAFPBrowser WASI Backend (Virtual UDP :427 + Virtual TCP DSI Probe)

extension SLPAFPBrowser {
    /// Periodically broadcasts SLPv1 (`224.0.1.22:427`) and SLPv2 (`239.255.255.253:427`)
    /// `SrvRqst` queries for `service:afpovertcp` and `afp` over `WASIVNetUDPSocket`.
    func start() {
        guard !isBrowsing else { return }
        generation &+= 1
        let gen = generation
        isBrowsing = true

        browseTask?.cancel()
        browseTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var xid: UInt16 = 1

            while !Task.isCancelled && self.generation == gen {
                let discovered = await Self.runVirtualSLPPoll(xid: xid)
                xid = xid == UInt16.max ? 1 : xid &+ 1
                guard !Task.isCancelled && self.generation == gen else { break }
                self.mergeDiscoveryResults(discovered, generation: gen)
                try? await Task.sleep(for: Self.pollInterval)
            }
        }
    }

    nonisolated private static func runVirtualSLPPoll(xid: UInt16) async -> [SLPDiscoveredServer] {
        guard let sock = try? WASIVNetUDPSocket.open(port: 0) else { return [] }
        defer { sock.close() }

        let queries: [(SLPPacket, String)] = [
            (
                SLPPacket(
                    version: .v2,
                    xid: xid,
                    isMulticast: true,
                    body: .srvRqst(SLPSrvRqst(serviceType: SLPConstants.afpOverTCPServiceType))
                ),
                SLPConstants.v2MulticastAddress
            ),
            (
                SLPPacket(
                    version: .v1,
                    xid: xid &+ 1,
                    isMulticast: true,
                    body: .srvRqst(SLPSrvRqst(serviceType: SLPConstants.afpLegacyServiceType))
                ),
                SLPConstants.v1MulticastAddress
            ),
        ]

        for (pkt, group) in queries {
            if let encoded = try? SLPCodec.encodeForUDP(pkt) {
                sock.send(to: group, port: SLPConstants.port, data: encoded)
            }
        }

        return await withTaskGroup(of: [SLPDiscoveredServer]?.self) { group in
            group.addTask {
                var found: [String: SLPDiscoveredServer] = [:]
                for await dg in sock.incoming {
                    guard let resp = try? SLPCodec.decode(dg.data) else { continue }
                    guard case .srvRply(let rply) = resp.body else { continue }
                    for entry in rply.entries {
                        guard let parsed = SLPServiceURL.parse(entry.url),
                              let host = parsed.host else { continue }
                        let port = parsed.port
                        // Skip our own virtual gateway host (`10.0.2.1`) in virtual LAN mode
                        // so AfterTalk doesn't clutter its own Chooser with itself.
                        if WASIVirtualEnvironment.isVirtualLANMode && host == "10.0.2.1" {
                            continue
                        }
                        let name = parsed.name ?? host
                        let server = SLPDiscoveredServer(
                            name: name,
                            host: host,
                            port: port,
                            url: entry.url,
                            serviceType: parsed.serviceType,
                            slpVersion: resp.version,
                            lifetime: entry.lifetime,
                            responderAddress: dg.sourceHost
                        )
                        found[server.id] = server
                    }
                }
                return Array(found.values)
            }
            group.addTask {
                try? await Task.sleep(for: SLPAFPBrowser.queryTimeout)
                sock.close()
                return nil
            }
            var result: [SLPDiscoveredServer] = []
            for await batch in group {
                if let batch { result = batch }
            }
            return result
        }
    }

    /// The browser's network has only computers of the page, so none is out of bounds.
    nonisolated static func isAddress(_ address: String, of host: String) async -> Bool { true }

    /// Probes an AFP-over-TCP endpoint (`host:port`) with a real login-free DSI `GetStatus`
    /// (`FPGetSrvrInfo`) over `WASIVNetDSIFrameTransport`.
    nonisolated static func probeEndpoint(host: String, port: UInt16) async -> SLPProbeOutcome {
        guard WASINetworkAddressGuard.rejectionMessage(for: host) == nil else {
            return SLPProbeOutcome(
                serverName: nil,
                supportedUAMs: [],
                supportedAFPVersions: [],
                serverSignature: nil,
                didParseServerInfo: false
            )
        }
        let transport = WASIVNetDSIFrameTransport(host: host, port: port)
        do {
            try await transport.connect()
            // A server that never answers must not keep its place in `ServerProbes`. Closing ends the wait.
            let deadline = Task {
                try await Task.sleep(for: probeTimeout)
                await transport.disconnect()
            }
            defer {
                deadline.cancel()
                Task { await transport.disconnect() }
            }
            try await transport.send(DSIPacketBuilder.getStatusPacket(requestID: 1))
            let frame = try await transport.recv()
            guard frame.count >= DSIHeader.size else {
                return SLPProbeOutcome(serverName: nil, supportedUAMs: [], supportedAFPVersions: [], serverSignature: nil, didParseServerInfo: false)
            }
            let payload = Data(frame.dropFirst(DSIHeader.size))
            let info = try AFPServerInfo(data: payload)
            return SLPProbeOutcome(
                serverName: info.utf8ServerName ?? info.serverName,
                supportedUAMs: info.uamList,
                supportedAFPVersions: info.afpVersions,
                serverSignature: info.serverSignature,
                didParseServerInfo: true
            )
        } catch {
            return SLPProbeOutcome(
                serverName: nil,
                supportedUAMs: [],
                supportedAFPVersions: [],
                serverSignature: nil,
                didParseServerInfo: false
            )
        }
    }
}

#endif
