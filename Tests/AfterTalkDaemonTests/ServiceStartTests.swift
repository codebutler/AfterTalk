// ServiceStartTests.swift
// AfterTalkDaemonTests
//
// Files and settings a service refuses to start with.

import AppleTalkRouter
import Foundation
import Testing
@testable import AfterTalkDaemon

@Suite("Starting services")
struct ServiceStartTests {
    @Test("A TLS certificate that can't be used is reported, not replaced")
    func damagedCertificate() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tls-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let cert = folder.appendingPathComponent("cert.pem"), key = folder.appendingPathComponent("key.pem")
        func load() throws -> String {
            try SelfSignedTLSIdentity.loadOrCreate(certPath: cert, keyPath: key, commonName: "Test").sha256Fingerprint
        }

        let fingerprint = try load()
        #expect(try load() == fingerprint)
        let mode = try FileManager.default.attributesOfItem(atPath: key.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)

        let saved = try Data(contentsOf: key)
        try FileManager.default.removeItem(at: key)
        #expect(throws: DaemonError.self) { try load() }
        try saved.write(to: key)
        try Data("damaged".utf8).write(to: cert)
        #expect(throws: DaemonError.self) { try load() }
        // A key alone is left when making the pair was interrupted.
        try FileManager.default.removeItem(at: cert)
        let renewed = try load()
        #expect(renewed != fingerprint)
    }

    @Test("Print settings that name no known output are refused", arguments: [
        ["output_mode": "pfd"], ["output_mode": "cups"], ["output_mode": "cups", "cups_printer": ""],
    ])
    func unknownPrintOutput(settings: [String: String]) {
        #expect(throws: DaemonError.self) {
            try DaemonServiceConfigParser.parsePrintServer(settings.mapValues { .string($0) }, kind: "print_server")
        }
    }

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
