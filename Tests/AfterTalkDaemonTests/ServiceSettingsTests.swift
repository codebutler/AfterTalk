// ServiceSettingsTests.swift
// AfterTalkDaemonTests
//
// Router ports, pairing links, and the state of a service after a failed start.

import AppleTalkRouter
import Foundation
import Testing
@testable import AfterTalkDaemon

@Suite("Service settings and states")
struct ServiceSettingsTests {
    @Test("A router port that can't be used is an error, not left out", arguments: [
        DaemonValue.object(["kind": "ethertlak", "interface": "eth0"]), .object(["interface": "eth0"]),
        .object(["kind": "ethertalk"]), .int(3),
    ])
    func unusableRouterPort(port: DaemonValue) {
        func parse(_ ports: DaemonValue...) throws -> AppleTalkRouterConfig {
            try DaemonServiceConfigParser.parseRouter(["ports": .array(ports)])
        }
        let first: DaemonValue = ["kind": "ethertalk", "interface": "eth1", "network_range": "10-19", "zones": ["A"]]
        let second: DaemonValue = ["kind": "ethertalk", "interface": "eth2", "network_range": "20-29", "zones": ["B"]]
        #expect(throws: Never.self) { try parse(first, second) }
        #expect(throws: DaemonError.self) { try parse(first, second, port) }
    }

    @Test("Any host name survives a pairing link")
    func pairingLink() throws {
        let name = "R&D = 100% + more; done"
        let key = try AdminPairingKey(
            daemonID: Data(repeating: 7, count: 32), oneTimeSecret: Data(repeating: 9, count: 32), hostNameHint: name,
            relayHints: ["wss://relay.example/?a=1&b=2"]
        )
        let parsed = try AdminPairingKey.parse(key.encodedURI())
        #expect(parsed.hostNameHint == name)
        #expect(parsed.relayHints == key.relayHints)
    }

    @Test("A service that starts after a failed attempt no longer counts as failed")
    func failureIsForgotten() async throws {
        // The proxy and the TLS bridge can't both have one port.
        let config = DaemonConfig(hostName: "Retry", services: [DaemonServiceConfig(id: "web", kind: .retroProxy, enabled: true, config: [
            "enable_http": true, "http_port": 39_491, "bind_host": "127.0.0.1",
            "enable_tls_bridge": true, "tls_bind_host": "127.0.0.1", "tls_forwards": ["39491:127.0.0.1:9"],
        ])])
        let supervisor = DaemonSupervisor(config: config)
        _ = await supervisor.startConfiguredServices()
        #expect(await supervisor.listServiceSummaries().map(\.state) == [.failed])
        _ = try await supervisor.startService(
            kind: "retro_proxy", config: ["enable_http": true, "http_port": 39_491, "bind_host": "127.0.0.1"], serviceID: "web"
        )
        _ = try await supervisor.stopService(serviceID: "web")
        #expect(await supervisor.listServiceSummaries().map(\.state) == [.stopped])
        await supervisor.shutdown()
    }
}
