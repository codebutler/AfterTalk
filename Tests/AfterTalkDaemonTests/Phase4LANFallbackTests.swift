// Phase4LANFallbackTests.swift
// AfterTalkDaemonTests
//
// End-to-end tests for Phase 4 air-gapped LAN HTTPS/WSS fallback,
// SHA-256 TLS certificate pinning, streaming HTTP `/api/v1/transfers/{id}`,
// and `RemoteAFPMountForwarder` loopback mount proxying.

#if !os(WASI)

import Foundation
import Testing
import Crypto
import AFPProtocol
import AFPServer
import AppleTalkP2P
@testable import AfterTalkDaemon

@Suite("Phase 4 Air-Gapped LAN Fallback & Mount Forwarding Tests")
struct Phase4LANFallbackTests {

    @Test("SelfSignedTLSIdentity persists across restarts with stable SHA-256 fingerprint")
    func selfSignedTLSIdentityPersistence() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-p4-tls-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let certURL = dir.appendingPathComponent("cert.pem")
        let keyURL = dir.appendingPathComponent("key.pem")
        let id1 = try SelfSignedTLSIdentity.loadOrCreate(
            certPath: certURL,
            keyPath: keyURL,
            commonName: "Studio Pi"
        )
        let id2 = try SelfSignedTLSIdentity.loadOrCreate(
            certPath: certURL,
            keyPath: keyURL,
            commonName: "Studio Pi"
        )

        #expect(id1.sha256Fingerprint == id2.sha256Fingerprint)
        #expect(id1.certificateDER == id2.certificateDER)
        #expect(id1.shortFingerprint.count == 9)
        _ = try id1.makeServerTLSConfiguration()

        let summary = SelfSignedTLSIdentity.summarizeCertificateDER(id1.certificateDER)
        #expect(summary.sha256Fingerprint == id1.sha256Fingerprint)
        #expect(summary.subjectCommonName == "Studio Pi")
        #expect(summary.issuerCommonName == "Studio Pi")
        #expect(summary.publicKeyAlgorithm == "ECDSA P-256")
        #expect(summary.isSelfSigned == true)
        #expect(summary.validFrom != nil)
        #expect(summary.validUntil != nil)
        #expect(summary.serialNumber != nil)
    }

    @Test("Air-gapped LAN WSS /ws runs CBOR pairing + RPC, rejects wrong TLS pin, streams HTTP /api/v1/transfers, and forwards AFP mounts")
    func lanWSSStreamingAndMountForwarding() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-p4-lan-\(UUID().uuidString)", isDirectory: true)
        let shareDir = dir.appendingPathComponent("Share", isDirectory: true)
        try FileManager.default.createDirectory(at: shareDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("Air-gapped LAN Classic Mac file!".utf8).write(to: shareDir.appendingPathComponent("welcome.txt"))

        var cfg = DaemonConfig(hostName: "AirGapped Pi")
        cfg.remoteManagement.allowedBrowseRoots = [dir.path]
        let daemonID = try NodeIdentity()
        let clientID = try NodeIdentity()
        let supervisor = DaemonSupervisor(config: cfg)

        // Start a live AFPServerCore behind the daemon on an ephemeral TCP port.
        let afpStatus = try await supervisor.startService(
            kind: "afp_server",
            config: [
                "server_name": .string("AirGapped AFP"),
                "enable_tcp": .bool(true),
                "enable_appletalk": .bool(false),
                "tcp_host": .string("127.0.0.1"),
                "tcp_port": .int(0),
                "allow_guest": .bool(true),
                "volumes": .array([.object(["local_path": .string(shareDir.path), "name": .string("Share")])]),
            ],
            serviceID: "afp-lan"
        )
        let afpPort = UInt16(afpStatus["config"]?["tcp_port"]?.intValue ?? 0)
        #expect(afpPort > 0)

        let dispatcher = RemoteAdminDispatcher(supervisor: supervisor, daemonIdentity: daemonID, config: cfg)
        let tunnelHandler = DaemonProtocolTunnelHandler(supervisor: supervisor)

        let lanCfg = RemoteLANFallbackConfig(
            enabled: true,
            bindHost: "127.0.0.1",
            port: 0,
            tlsMode: .autoSelfSigned,
            serveBrowserAdminGUI: false
        )
        let lanServer = LANWebSocketServer(
            dispatcher: dispatcher,
            daemonIdentity: daemonID,
            config: lanCfg,
            tlsDirectory: dir,
            onOpenTunnelChannel: { ch, req, role in
                await tunnelHandler.accept(channel: ch, request: req, role: role)
            }
        )
        let info = try await lanServer.start()
        #expect(info.tlsEnabled == true)
        #expect(info.webSocketURL.hasPrefix("wss://127.0.0.1:"))
        let pinnedFP = try #require(info.tlsSHA256Fingerprint)

        // 0. Native TOFU certificate probe MUST observe the exact SHA-256 fingerprint and X.509 metadata before pairing.
        let probedInfo = try await LANWebSocketClientConnector.probeServerCertificateInfo(
            webSocketURL: info.webSocketURL
        )
        #expect(probedInfo.sha256Fingerprint == pinnedFP)
        #expect(probedInfo.subjectCommonName == "AirGapped Pi")
        #expect(probedInfo.publicKeyAlgorithm == "ECDSA P-256")
        #expect(probedInfo.isSelfSigned == true)
        let probedFP = try await LANWebSocketClientConnector.probeServerCertificateFingerprint(
            webSocketURL: info.webSocketURL
        )
        #expect(probedFP == pinnedFP)

        let invite = try await dispatcher.createInvite(role: .admin, label: "AirGap Client")

        // 1. Wrong TLS fingerprint pin MUST be rejected!
        var wrongPinRejected = false
        do {
            let (badClient, _) = try await LANWebSocketClientConnector.connectAndPair(
                webSocketURL: info.webSocketURL,
                clientIdentity: clientID,
                clientLabel: "Bad Pin",
                pairingKey: try AdminPairingKey.parse(invite.adminKey),
                expectedTLSFingerprint: "00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00:00"
            )
            await badClient.close()
        } catch {
            wrongPinRejected = true
        }
        #expect(wrongPinRejected)

        // 2. Correct TLS fingerprint pin pairs via single-use aftadmin1... and runs CBOR getStatus!
        let (wsClient, ack) = try await LANWebSocketClientConnector.connectAndPair(
            webSocketURL: info.webSocketURL,
            clientIdentity: clientID,
            clientLabel: "AirGap Client",
            pairingKey: try AdminPairingKey.parse(invite.adminKey),
            expectedTLSFingerprint: pinnedFP
        )
        if case .accepted(let hostName, _, _, let role, _) = ack {
            #expect(hostName == "AirGapped Pi")
            #expect(role == .admin)
        } else {
            Issue.record("Expected accepted handshake over wss:// /ws")
        }

        let statusResp = try await wsClient.call(.getStatus)
        if case .status(let st) = statusResp {
            #expect(st.hostName == "AirGapped Pi")
            #expect(st.services.count == 1)
        } else {
            Issue.record("Expected status response over wss:// /ws")
        }

        // 3. Streaming HTTPS PUT + GET `/api/v1/transfers/{id}` with SHA-256 verification!
        let samplePayload = Data((0..<(200 * 1024)).map { UInt8(($0 * 37) & 0xFF) })
        let expectedSHA = Data(SHA256.hash(data: samplePayload)).map { String(format: "%02x", $0) }.joined()
        let srcLocal = dir.appendingPathComponent("upload-src.img")
        let dstRemote = shareDir.appendingPathComponent("uploaded-via-https.img")
        let dstLocal = dir.appendingPathComponent("download-dst.img")
        try samplePayload.write(to: srcLocal)

        let upReceipt = try await LANHTTPTransferClient.upload(
            baseURL: info.httpBaseURL,
            transferID: "tx-up-1",
            localURL: srcLocal,
            remotePath: dstRemote.path,
            clientIdentity: clientID,
            daemonPeerID: daemonID.peerCode,
            expectedTLSFingerprint: pinnedFP
        )
        #expect(upReceipt.byteCount == UInt64(samplePayload.count))
        #expect(upReceipt.sha256Hex == expectedSHA)

        let downReceipt = try await LANHTTPTransferClient.download(
            baseURL: info.httpBaseURL,
            transferID: "tx-down-1",
            remotePath: dstRemote.path,
            localURL: dstLocal,
            clientIdentity: clientID,
            daemonPeerID: daemonID.peerCode,
            expectedTLSFingerprint: pinnedFP
        )
        #expect(downReceipt.byteCount == UInt64(samplePayload.count))
        #expect(downReceipt.sha256Hex == expectedSHA)
        #expect(try Data(contentsOf: dstLocal) == samplePayload)

        // 4. RemoteAFPMountForwarder: plain native DSITransport connecting to 127.0.0.1:<proxyPort>
        //    reaches the remote daemon's AFP server over the encrypted WSS Plane 2 tunnel!
        let mux = await wsClient.makeBinaryTunnelMultiplexer()
        let forwarder = RemoteAFPMountForwarder(
            mux: mux,
            remoteHost: "127.0.0.1",
            remotePort: afpPort
        )
        let proxyPort = try await forwarder.start()
        #expect(proxyPort > 0)
        #expect(await forwarder.localMountURL(volume: "Share") == "afp://127.0.0.1:\(proxyPort)/Share")

        let nativeDSI = DSITransport(host: "127.0.0.1", port: proxyPort)
        let afpClient = AFPClient(transport: nativeDSI)
        try await afpClient.connect()
        #expect(await afpClient.serverInfo?.serverName == "AirGapped AFP")
        try await afpClient.loginGuest()
        let volID = try await afpClient.openVolume(name: "Share")
        let items = try await afpClient.enumerate(volumeID: volID, directoryID: 2)
        #expect(items.contains(where: { $0.name == "welcome.txt" }))
        #expect(items.contains(where: { $0.name == "uploaded-via-https.img" }))
        try await afpClient.closeVolume(volID)
        await afpClient.disconnect()

        await forwarder.stop()
        await mux.closeAll()
        await wsClient.close()
        await lanServer.stop()
        await supervisor.shutdown()
    }
}

#endif
