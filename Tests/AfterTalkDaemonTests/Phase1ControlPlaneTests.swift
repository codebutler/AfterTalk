// Phase1ControlPlaneTests.swift
// AfterTalkDaemonTests
//
// Tests for Phase 1:
// - Pure-Swift RFC 8949 CBOR Codable round-trip (raw Data bytes, deterministic ordering, enums)
// - Single-use `aftadmin1...` / `aftertalk://admin/...` key encoding/parsing
// - Constant-time HMAC-SHA256 + Ed25519 pairing verification & immediate single-use burn
// - Role-based access control (`admin` vs `read_only`) in `RemoteAdminDispatcher`
// - Live WebRTC `"admin"` DataChannel alongside `"ddp"` and `"ctrl"` over real DTLS 1.2 loopback

#if !os(WASI)

import Crypto
import Foundation
import HybridCrypto
import Testing
import AppleTalkP2P
@testable import AfterTalkDaemon

@Suite("Phase 1 CBOR, Pairing & WebRTC Admin Channel Tests")
struct Phase1ControlPlaneTests {

    @Test("RFC 8949 CBOR Codable round-trips Control Plane envelopes with native Major Type 2 Data")
    func cborRoundTripAndByteStrings() throws {
        let rawPayload = Data([0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0xFF, 0x42])
        let caps = DaemonHostCapabilities.currentHost(hostName: "Studio Pi", hostID: "host-1")
        let req = RemoteControlEnvelope.request(
            id: 42,
            request: .startService(
                kind: "retro_proxy",
                config: [
                    "bind_host": .string("127.0.0.1"),
                    "http_port": .int(8080),
                    "raw_blob": .bytes(rawPayload),
                    "enabled": .bool(true),
                ],
                serviceID: "proxy1"
            )
        )

        let frame = try AdminWireFraming.encodeControl(req)
        #expect(frame.first == AdminWireFrameKind.cborControl.rawValue)
        // Verify raw bytes appear literally inside Major Type 2 (not base64!)
        #expect(frame.contains(rawPayload))

        let decoded = try AdminWireFraming.decodeControl(frame)
        #expect(decoded == req)

        // Round-trip helloAck with capabilities
        let ack = RemoteControlEnvelope.response(
            id: 1,
            response: .helloAck(
                hostName: "Studio Pi",
                hostID: "host-1",
                role: .admin,
                protocolVersion: 1,
                capabilities: caps
            )
        )
        let ackFrame = try AdminWireFraming.encodeControl(ack)
        #expect(try AdminWireFraming.decodeControl(ackFrame) == ack)
    }

    @Test("Single-use aftadmin1... pairing verifies its HMAC proof and burns immediately on use")
    func singleUseAdminPairingAndBurn() throws {
        let daemonID = try NodeIdentity()
        let clientID = try NodeIdentity()
        var cfg = DaemonConfig(hostName: "Studio Pi")

        let (pairingKey, pendingInvite, created) = try AdminPairingAuthority.generateInvite(
            daemonIdentity: daemonID,
            hostName: "Studio Pi",
            role: .admin,
            label: "MacBook Pro"
        )
        cfg.remoteManagement.pendingInvites.append(pendingInvite)

        // Key parses cleanly both as raw aftadmin1... and as aftertalk://admin/... URI.
        let parsedFromKey = try AdminPairingKey.parse(created.adminKey)
        let parsedFromURI = try AdminPairingKey.parse(created.adminURI)
        #expect(parsedFromKey.daemonID == daemonID.keys.publicKeys.id)
        #expect(parsedFromKey.oneTimeSecret == pairingKey.oneTimeSecret)
        #expect(parsedFromURI == pairingKey)
        #expect(parsedFromURI.hostNameHint == "Studio Pi")

        // Plaintext secret is NEVER stored in pendingInvite.
        #expect(pendingInvite.secretHashHex == AdminPairingAuthority.sha256Hex(pairingKey.oneTimeSecret))

        // First use succeeds, burns the invite, and records client in authorizedAdmins.
        let transcriptHash = Data(repeating: 5, count: 32)
        let proof = AdminPairingAuthority.pairingProof(
            secretHash: Data(SHA256.hash(data: parsedFromKey.oneTimeSecret)), clientID: clientID.keys.publicKeys.id,
            daemonID: parsedFromKey.daemonID, transcriptHash: transcriptHash
        )
        func pair(as client: NodeIdentity, transcriptHash: Data) throws -> AdminPairingResult {
            try AdminPairingAuthority.verifyAndConsumePairing(
                clientID: client.keys.publicKeys.id, clientLabel: "Test MacBook", pairingProof: proof,
                transcriptHash: transcriptHash, daemonIdentity: daemonID, config: &cfg
            )
        }
        // The proof is for one client and one connection.
        #expect(throws: DaemonError.self) { try pair(as: NodeIdentity(), transcriptHash: transcriptHash) }
        #expect(throws: DaemonError.self) { try pair(as: clientID, transcriptHash: Data(count: 32)) }
        #expect(cfg.remoteManagement.pendingInvites.count == 1)
        let result = try pair(as: clientID, transcriptHash: transcriptHash)
        #expect(result.role == .admin)
        #expect(cfg.remoteManagement.pendingInvites.isEmpty)
        #expect(cfg.remoteManagement.authorizedAdmins.count == 1)
        #expect(AdminPairingAuthority.roleForClient(peerID: clientID.peerCode, in: cfg) == .admin)

        // Second use (replay) MUST fail because the single-use key was burned.
        #expect(throws: DaemonError.self) {
            _ = try pair(as: clientID, transcriptHash: transcriptHash)
        }
    }

    @Test("RemoteAdminDispatcher enforces read_only vs admin roles and sandboxes browseHostPath")
    func dispatcherRoleEnforcementAndPathSandbox() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-p1-\(UUID().uuidString)", isDirectory: true)
        let allowedDir = dir.appendingPathComponent("shares", isDirectory: true)
        try FileManager.default.createDirectory(at: allowedDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var cfg = DaemonConfig(hostName: "Sandbox Pi")
        cfg.remoteManagement.allowedBrowseRoots = [allowedDir.path]
        let daemonID = try NodeIdentity()
        let supervisor = DaemonSupervisor(config: cfg)
        let dispatcher = RemoteAdminDispatcher(supervisor: supervisor, daemonIdentity: daemonID, config: cfg)

        // Read-only client can browse allowed root and get status...
        let browseOK = await dispatcher.handle(request: .browseHostPath(path: allowedDir.path), role: .readOnly)
        if case .hostDirectory(let listing) = browseOK {
            #expect(listing.path == allowedDir.resolvingSymlinksInPath().standardizedFileURL.path)
        } else {
            Issue.record("Expected hostDirectory, got \(browseOK)")
        }

        // ...but nothing when no folders are configured...
        let open = RemoteAdminDispatcher(
            supervisor: supervisor, daemonIdentity: daemonID, config: DaemonConfig(hostName: "Open Pi")
        )
        if case .error(let code, _) = await open.handle(request: .browseHostPath(path: nil), role: .readOnly) {
            #expect(code == "unauthorized")
        } else {
            Issue.record("A read-only client could browse without configured folders")
        }

        // ...cannot escape allowed root...
        let browseEscape = await dispatcher.handle(request: .browseHostPath(path: "/etc"), role: .admin)
        if case .error = browseEscape {
            // expected
        } else {
            Issue.record("Expected unauthorized error escaping allowedBrowseRoots")
        }

        // ...and cannot mutate services when read_only!
        let mutDenied = await dispatcher.handle(
            request: .startService(kind: "retro_proxy", config: [:], serviceID: "p1"),
            role: .readOnly
        )
        if case .error(let code, _) = mutDenied {
            #expect(code == "forbidden")
        } else {
            Issue.record("Expected forbidden error for read_only mutation")
        }

        await supervisor.shutdown()
    }

    @Test("Real WebRTCDataChannelTransport carries CBOR RPC over 'admin' DataChannel alongside 'ddp' and 'ctrl'")
    func liveWebRTCAdminDataChannelCBOR() async throws {
        let daemonID = try NodeIdentity()
        let clientID = try NodeIdentity()
        let nonce = UUID().uuidString

        let offerer = WebRTCDataChannelTransport(
            localPeerID: clientID.peerID,
            remotePeerID: daemonID.peerID,
            sessionNonce: nonce,
            enableSTUN: false,
            bindAddress: "127.0.0.1"
        )
        let answerer = WebRTCDataChannelTransport(
            localPeerID: daemonID.peerID,
            remotePeerID: clientID.peerID,
            sessionNonce: nonce,
            enableSTUN: false,
            bindAddress: "127.0.0.1"
        )

        let secrets = SessionSecrets(sharedSecret: SymmetricKey(size: .bits256), transcriptHash: Data())
        await offerer.secure(with: secrets, as: .initiator)
        await answerer.secure(with: secrets, as: .responder)

        let cfg = DaemonConfig(hostName: "WebRTC Studio Pi")
        let supervisor = DaemonSupervisor(config: cfg)
        let dispatcher = RemoteAdminDispatcher(supervisor: supervisor, daemonIdentity: daemonID, config: cfg)
        var serverTask: Task<Void, Never>? = nil
        var rpcClient: RemoteAdminClient? = nil

        do {
            // Offerer includes ordered/reliable `"admin"` alongside `"ddp"` and `"ctrl"`.
            let offerSDP = try await offerer.createOfferSDP(gatherTimeoutMs: 1200, includeAdminChannel: true)
            let answerSDP = try await answerer.acceptOfferAndCreateAnswerSDP(offerSDP, gatherTimeoutMs: 1200)
            try await offerer.applyAnswerSDP(answerSDP)

            // Wait up to 4s for the `"admin"` DataChannel to open over real DTLS 1.2 + SCTP/DCEP.
            var opened = false
            for _ in 0..<80 {
                let offerOpen = await offerer.isAdminChannelOpen()
                let answerOpen = await answerer.isAdminChannelOpen()
                if offerOpen && answerOpen {
                    opened = true
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(opened)

            // Run real RemoteAdminDispatcher <-> RemoteAdminClient CBOR RPC over the WebRTC `"admin"` channel!
            serverTask = Task {
                await dispatcher.serve(transport: PeerAdminChannelAdapter(link: answerer), authenticatedRole: .admin)
            }
            let client = RemoteAdminClient(transport: PeerAdminChannelAdapter(link: offerer))
            rpcClient = client
            await client.start()

            let helloResp = try await client.call(.hello(clientName: "Test Client", clientPeerID: clientID.peerCode, protocolVersion: 1))
            if case .helloAck(let hostName, _, let role, let protoVer, _) = helloResp {
                #expect(hostName == "WebRTC Studio Pi")
                #expect(role == .admin)
                #expect(protoVer == 1)
            } else {
                Issue.record("Unexpected hello response: \(helloResp)")
            }

            let pingResp = try await client.call(.ping(nonce: 0x1234_5678))
            if case .pong(let echoed, _) = pingResp {
                #expect(echoed == 0x1234_5678)
            } else {
                Issue.record("Unexpected pong response: \(pingResp)")
            }

            // Verify `"ddp"` channel still works simultaneously with zero interference!
            let ddpPayload = Data([0x01, 0x02, 0x03, 0x04])
            try await offerer.sendDDP(ddpPayload)
            var ddpIter = answerer.incomingDDP.makeAsyncIterator()
            let receivedDDP = await ddpIter.next()
            #expect(receivedDDP == ddpPayload)

            // Explicitly await teardown on BOTH sides before test exit so libdatachannel
            // deletes every DataChannel and PeerConnection handle prior to process exit.
            await client.close()
            await offerer.close()
            await answerer.close()
            serverTask?.cancel()
            _ = await serverTask?.value
            await supervisor.shutdown()
        } catch {
            if let rpcClient { await rpcClient.close() }
            await offerer.close()
            await answerer.close()
            serverTask?.cancel()
            _ = await serverTask?.value
            await supervisor.shutdown()
            throw error
        }
    }
}

#endif
