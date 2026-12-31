// RemoteAdminSecurityTests.swift
// AfterTalkDaemonTests
//
// Regression tests for the remote admin channel: handshake version 2, revocation, file transfer
// sandbox, signed HTTP requests, tunnel roles and flow control.

#if !os(WASI)

import AFPProtocol
import AppleTalkCore
import AppleTalkP2P
import Crypto
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import NIOConcurrencyHelpers
import NIOCore
import NIOEmbedded
import NIOPosix
import Shared
import Testing
import TestSupport
@testable import AfterTalkDaemon

@Suite("Remote admin: hostile and sensitive values")
struct RemoteAdminValueTests {
    @Test("Dates decode over the whole range of CBOR integers", arguments: [
        ([0x00], 0), ([0x20], -1), ([0x3B] + [UInt8](repeating: 0xFF, count: 8), -18_446_744_073_709_551_616),
    ] as [([UInt8], Double)])
    func dates(bytes: [UInt8], seconds: Double) throws {
        #expect(try CBORCodableDecoder().decode(Date.self, from: Data(bytes)).timeIntervalSince1970 == seconds)
    }

    @Test("Remote Packet Monitor packets carry no password")
    func packetMonitorMasksPasswords() throws {
        func pascal(_ string: String) -> [UInt8] { [UInt8(string.utf8.count)] + Array(string.utf8) }
        var login: [UInt8] = [18] + pascal("AFPVersion 2.1") + pascal("Cleartxt Passwrd") + pascal("alice")
        if login.count % 2 != 0 { login.append(0) }
        login += Array("sesame77".utf8)
        // ATP TReq, XO, with ASP Command (function 2) in the user bytes.
        let atp: [UInt8] = [0x60, 0x01, 0x12, 0x34, 2, 1, 0, 0] + login
        func decode(_ payload: Data) -> DecodedAppleTalkPacket {
            AppleTalkPacketDecoder.decodeDatagram(AppleTalkDatagram(
                sourceNet: 100, sourceNode: 2, sourceSocket: 251,
                destinationNet: 100, destinationNode: 1, destinationSocket: 250, protocolType: 3, payload: payload
            ))
        }
        let packet = decode(Data(atp))
        try #require(packet.rawPayload.range(of: Data("sesame77".utf8)) != nil)

        let item = TunneledPacketBatchItem(from: packet)
        #expect(item.rawPayload.range(of: Data("sesame77".utf8)) == nil)
        #expect(item.rawPayload.count == packet.rawPayload.count)
        #expect(item.summary.contains("alice"))
    }
}

/// Two connected in-memory transports. `sent` records what the first one sent.
private struct TransportPair {
    let client: StreamBackedAdminTransport
    let daemon: StreamBackedAdminTransport
    let sent: FrameLog

    /// - Parameter limit: largest frame the daemon can send, as on a WebRTC data channel.
    init(limit: Int = .max) {
        let (toDaemon, daemonIn) = AsyncStream.makeStream(of: Data.self)
        let (toClient, clientIn) = AsyncStream.makeStream(of: Data.self)
        let log = FrameLog()
        sent = log
        let close: @Sendable () async -> Void = {
            daemonIn.finish()
            clientIn.finish()
        }
        client = StreamBackedAdminTransport(
            incomingFrames: toClient,
            send: { frame in
                await log.append(frame)
                daemonIn.yield(frame)
            },
            closeHandler: close
        )
        daemon = StreamBackedAdminTransport(
            incomingFrames: toDaemon,
            send: { frame in
                guard frame.count <= limit else { throw DaemonError.operationFailed("Message too large") }
                clientIn.yield(frame)
            },
            closeHandler: close
        )
    }
}

private actor FrameLog {
    private(set) var frames: [Data] = []
    func append(_ frame: Data) { frames.append(frame) }
}

@Suite("Remote admin handshake v2", .serialized)
struct RemoteAdminHandshakeTests {
    private struct Rig {
        let daemonID: NodeIdentity
        let supervisor: DaemonSupervisor
        let dispatcher: RemoteAdminDispatcher

        init(authorized: [(NodeIdentity, AdminRole)] = [], configURL: URL? = nil) throws {
            daemonID = try NodeIdentity()
            var config = DaemonConfig(hostName: "Handshake Pi")
            config.remoteManagement.authorizedAdmins = try authorized.map { client, role in
                try RemoteAdminHandshakeTests.authorizedKey(for: client, role: role)
            }
            if let configURL { try DaemonConfigStore.save(config, to: configURL) }
            supervisor = DaemonSupervisor(config: config)
            dispatcher = RemoteAdminDispatcher(
                supervisor: supervisor, daemonIdentity: daemonID, config: config, configURL: configURL,
                revocationCheckInterval: .milliseconds(50)
            )
        }

        func serve(_ transport: StreamBackedAdminTransport, binding: String = AdminChannelBinding.none, as identity: NodeIdentity? = nil) -> Task<Void, Never> {
            Task { [dispatcher, daemonID] in
                await LocalAdminControlServer.runAdminSession(
                    transport: transport, dispatcher: dispatcher, daemonIdentity: identity ?? daemonID,
                    channelBinding: binding, handshakeTimeout: .seconds(5), onOpenTunnelChannel: nil
                )
            }
        }
    }

    /// The stored record that a real pairing makes.
    static func authorizedKey(for client: NodeIdentity, role: AdminRole) throws -> AuthorizedAdminKey {
        let daemon = try NodeIdentity()
        var config = DaemonConfig(hostName: "Pairing")
        let (key, pending, _) = try AdminPairingAuthority.generateInvite(daemonIdentity: daemon, hostName: "Pairing", role: role)
        config.remoteManagement.pendingInvites = [pending]
        let request = try AdminPairingAuthority.makePairingRequest(clientIdentity: client, clientLabel: "Test", pairingKey: key)
        return try AdminPairingAuthority.verifyAndConsumePairing(request: request, daemonIdentity: daemon, config: &config).authorizedKey
    }

    private func connect(
        _ pair: TransportPair, as client: NodeIdentity, to daemonKey: Data, expecting binding: String = AdminChannelBinding.none
    ) async throws -> (client: RemoteAdminClient, ack: AdminDirectHandshakeAck) {
        try await AdminClientHandshake.establish(
            over: pair.client, clientIdentity: client, daemonPublicKey: daemonKey,
            credential: .pairedIdentity, timeout: .seconds(5), isExpectedBinding: { $0 == binding }
        )
    }

    @Test("A paired key connects with its stored role")
    func pairedKeyConnects() async throws {
        let client = try NodeIdentity()
        let rig = try Rig(authorized: [(client, .readOnly)])
        let pair = TransportPair()
        let session = rig.serve(pair.daemon)
        let (rpc, ack) = try await connect(pair, as: client, to: rig.daemonID.signingPublicKey)
        guard case .accepted(_, _, _, let role, _) = ack else {
            Issue.record("Not accepted: \(ack)")
            return
        }
        #expect(role == .readOnly)
        await rpc.close()
        _ = await session.value
    }

    @Test("A folder listing is limited in size, and an answer that cannot be sent becomes an error")
    func largeAnswers() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aft-browse-\(UUID().uuidString)")
        let subfolder = folder.appendingPathComponent("zz-folder")
        try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let padding = String(repeating: "n", count: 100)
        for number in 0..<900 { try Data().write(to: folder.appendingPathComponent("\(padding)\(number)")) }

        var config = DaemonConfig(hostName: "Browse")
        config.remoteManagement.allowedBrowseRoots = [folder.path]
        let listing = try RemoteHostPathBrowser.browse(path: folder.path, config: config)
        #expect(listing.entries.first?.name == "zz-folder")
        #expect(listing.omittedEntries > 0)
        #expect(listing.entries.count + listing.omittedEntries == 901)
        let frame = try AdminWireFraming.encodeControl(.response(id: .max, response: .hostDirectory(listing)))
        #expect(frame.count <= 262_144)

        let client = try NodeIdentity()
        // The configuration lists every admin, so with these it is larger than a frame may be.
        let others = try (0..<20).map { _ in (try NodeIdentity(), AdminRole.readOnly) }
        let rig = try Rig(authorized: [(client, .admin)] + others)
        let pair = TransportPair(limit: 1200)
        let session = rig.serve(pair.daemon)
        let (rpc, _) = try await connect(pair, as: client, to: rig.daemonID.signingPublicKey)
        let answer = try await rpc.call(.ping(nonce: 1))
        guard case .pong = answer else {
            Issue.record("Unexpected answer: \(answer)")
            return
        }
        let tooLarge = try await rpc.call(.getConfig)
        guard case .error(let code, _) = tooLarge else {
            Issue.record("Unexpected answer: \(tooLarge)")
            return
        }
        #expect(code == "too_large")
        await rpc.close()
        _ = await session.value
    }

    @Test("A request without an answer times out")
    func requestTimeout() async throws {
        let rpc = RemoteAdminClient(transport: TransportPair().client)
        await #expect(throws: DaemonError.self) { try await rpc.call(.ping(nonce: 1), timeout: .milliseconds(50)) }
        await rpc.close()
    }

    @Test("A client that names a paired admin but signs with its own key is refused")
    func claimedPeerIDGivesNoRole() async throws {
        let admin = try NodeIdentity()
        let attacker = try NodeIdentity()
        let rig = try Rig(authorized: [(admin, .admin)])
        let pair = TransportPair()
        let session = rig.serve(pair.daemon)

        let nonce = AdminHandshakeCrypto.randomNonce()
        try await pair.client.sendFrame(CBORCodableEncoder().encode(AdminHandshakeHello(
            version: AdminHandshakeHello.currentVersion, clientPublicKeyHex: attacker.peerID, clientNonce: nonce
        )))
        var frames = pair.client.incomingFrames.makeAsyncIterator()
        let challengeFrame = try #require(await frames.next())
        let challenge = try CBORCodableDecoder().decode(AdminHandshakeChallenge.self, from: challengeFrame)
        let transcript = AdminHandshakeCrypto.transcript(
            clientPublicKey: attacker.signingPublicKey, daemonPublicKey: rig.daemonID.signingPublicKey,
            clientNonce: nonce, daemonNonce: challenge.daemonNonce, channelBinding: challenge.channelBinding
        )
        try await pair.client.sendFrame(CBORCodableEncoder().encode(AdminDirectHandshake.auth(
            clientPeerID: admin.peerCode, clientPublicKeyHex: attacker.peerID, nonce: nonce,
            signature: attacker.sign(AdminHandshakeCrypto.authMessage(transcript))
        )))
        let answerFrame = try #require(await frames.next())
        let answer = try CBORCodableDecoder().decode(AdminDirectHandshakeAck.self, from: answerFrame)
        guard case .rejected = answer else {
            Issue.record("Accepted: \(answer)")
            return
        }
        _ = await session.value
    }

    @Test("A daemon with another key gets no credential from the client")
    func wrongDaemonKeyStopsClient() async throws {
        let expected = try NodeIdentity()
        let rig = try Rig()
        let (key, _, _) = try AdminPairingAuthority.generateInvite(daemonIdentity: expected, hostName: "Real", role: .admin)
        let pair = TransportPair()
        let session = rig.serve(pair.daemon)
        await #expect(throws: DaemonError.self) {
            _ = try await AdminClientHandshake.establish(
                over: pair.client, clientIdentity: try NodeIdentity(), daemonPublicKey: key.daemonPublicKeyBytes,
                credential: .pairingKey(key, clientLabel: "Test"), timeout: .seconds(5), isExpectedBinding: { _ in true }
            )
        }
        // Only the hello went out, so an impostor learns nothing about the invite.
        #expect(await pair.sent.frames.count == 1)
        _ = await session.value
    }

    @Test("A relayed handshake fails because the two channels have different names")
    func relayedChannelIsRefused() async throws {
        let client = try NodeIdentity()
        let rig = try Rig(authorized: [(client, .admin)])
        let pair = TransportPair()
        // The daemon sees the attacker's channel, the client sees another one.
        let session = rig.serve(pair.daemon, binding: AdminChannelBinding.webRTC(offerSDP: "attacker", answerSDP: "daemon"))
        await #expect(throws: DaemonError.self) {
            _ = try await connect(
                pair, as: client, to: rig.daemonID.signingPublicKey,
                expecting: AdminChannelBinding.webRTC(offerSDP: "client", answerSDP: "attacker")
            )
        }
        #expect(await pair.sent.frames.count == 1)
        _ = await session.value
    }

    @Test("The older handshake without a challenge is refused")
    func unsignedHandshakeIsRefused() async throws {
        let client = try NodeIdentity()
        let rig = try Rig(authorized: [(client, .admin)])
        let pair = TransportPair()
        let session = rig.serve(pair.daemon)
        let nonce = AdminHandshakeCrypto.randomNonce()
        try await pair.client.sendFrame(CBORCodableEncoder().encode(AdminDirectHandshake.auth(
            clientPeerID: client.peerCode, clientPublicKeyHex: client.peerID, nonce: nonce, signature: client.sign(nonce)
        )))
        var frames = pair.client.incomingFrames.makeAsyncIterator()
        let answerFrame = try #require(await frames.next())
        let answer = try CBORCodableDecoder().decode(AdminDirectHandshakeAck.self, from: answerFrame)
        guard case .rejected = answer else {
            Issue.record("Accepted: \(answer)")
            return
        }
        _ = await session.value
    }

    @Test("The one-time secret never leaves the client")
    func secretIsNotSent() async throws {
        let rig = try Rig()
        let invite = try await rig.dispatcher.createInvite(role: .admin, label: "Test")
        let key = try AdminPairingKey.parse(invite.adminKey)
        let pair = TransportPair()
        let session = rig.serve(pair.daemon)
        let (rpc, _) = try await AdminClientHandshake.establish(
            over: pair.client, clientIdentity: try NodeIdentity(), daemonPublicKey: key.daemonPublicKeyBytes,
            credential: .pairingKey(key, clientLabel: "Test"), timeout: .seconds(5),
            isExpectedBinding: { $0 == AdminChannelBinding.none }
        )
        for frame in await pair.sent.frames {
            #expect(frame.range(of: key.oneTimeSecret) == nil)
            #expect(frame.range(of: Data(key.oneTimeSecret.p2pHexString.utf8)) == nil)
            #expect(frame.range(of: Data(key.oneTimeSecret.base64EncodedString().utf8)) == nil)
        }
        await rpc.close()
        _ = await session.value
    }

    @Test("Revoking a key in daemon.json ends its open session", .timeLimit(.minutes(1)))
    func revocationEndsSession() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let configURL = dir.appendingPathComponent("daemon.json")
        let client = try NodeIdentity()
        let rig = try Rig(authorized: [(client, .admin)], configURL: configURL)
        let pair = TransportPair()
        let session = rig.serve(pair.daemon)
        let (rpc, _) = try await connect(pair, as: client, to: rig.daemonID.signingPublicKey)
        _ = try await rpc.call(.getStatus)

        try await DaemonConfigStore.update(at: configURL) { $0.remoteManagement.authorizedAdmins = [] }
        // Returns only when the daemon closes the session.
        _ = await session.value
        await #expect(throws: (any Error).self) { _ = try await rpc.call(.getStatus) }
        await rpc.close()
    }

    @Test("Switching Remote Management off in daemon.json ends open sessions and refuses new ones", .timeLimit(.minutes(1)))
    func switchingOffEndsSessions() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let configURL = dir.appendingPathComponent("daemon.json")
        let client = try NodeIdentity()
        let rig = try Rig(authorized: [(client, .admin)], configURL: configURL)
        let pair = TransportPair()
        let session = rig.serve(pair.daemon)
        let (rpc, _) = try await connect(pair, as: client, to: rig.daemonID.signingPublicKey)
        _ = try await rpc.call(.getStatus)

        try await DaemonConfigStore.update(at: configURL) { $0.remoteManagement.enabled = false }
        // Returns only when the daemon closes the session.
        _ = await session.value
        await rpc.close()
        let second = TransportPair()
        let refused = rig.serve(second.daemon)
        await #expect(throws: (any Error).self) {
            _ = try await connect(second, as: client, to: rig.daemonID.signingPublicKey)
        }
        await second.client.close()
        _ = await refused.value
    }

    @Test("An invite keeps what another process wrote to daemon.json")
    func inviteKeepsDiskEdits() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let configURL = dir.appendingPathComponent("daemon.json")
        let rig = try Rig(configURL: configURL)
        try await DaemonConfigStore.update(at: configURL) {
            $0.services = [DaemonServiceConfig(id: "added", kind: .timeServer)]
        }
        _ = try await rig.dispatcher.createInvite(role: .admin, label: "Test")
        let stored = try DaemonConfigStore.load(from: configURL)
        #expect(stored.services.map(\.id) == ["added"])
        #expect(stored.remoteManagement.pendingInvites.count == 1)
    }

    @Test("An SDP answer is authentic only with the sender's signature and the right offer")
    func signalSignature() throws {
        let daemon = try NodeIdentity()
        let client = try NodeIdentity()
        let answer = try P2PAdminSignalMessage(
            kind: "admin_answer", sessionID: "s1", identity: daemon, toPeerID: client.peerID,
            sdp: "v=0\r\na=fingerprint:sha-256 AA", answeredOfferSDP: "offer"
        )
        #expect(answer.isAuthentic)

        var fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(answer)) as? [String: Any])
        for (key, value) in [("sdp", "v=0\r\na=fingerprint:sha-256 BB"), ("from_peer_id", client.peerID), ("signature", ""), ("offer_sha256", "00")] {
            let original = fields[key]
            fields[key] = value
            let forged = try JSONDecoder().decode(P2PAdminSignalMessage.self, from: JSONSerialization.data(withJSONObject: fields))
            #expect(!forged.isAuthentic, "changed \(key)")
            fields[key] = original
        }
        fields["v"] = 1
        let old = try JSONDecoder().decode(P2PAdminSignalMessage.self, from: JSONSerialization.data(withJSONObject: fields))
        #expect(!old.isAuthentic)
    }
}

@Suite("Remote admin file access")
struct RemoteAdminFileAccessTests {
    @Test("A read_only client can download only from configured folders, and nobody gets the daemon's keys")
    func downloadPaths() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let configURL = dir.appendingPathComponent("daemon.json")
        let file = dir.appendingPathComponent("disk.img")
        let identity = dir.appendingPathComponent("daemon-identity.json")
        let link = dir.appendingPathComponent("innocent.txt")
        try Data("x".utf8).write(to: file)
        try Data("key".utf8).write(to: identity)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: identity)

        let open = DaemonConfig(hostName: "Pi")
        let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("notes.txt").path
        #expect(throws: DaemonError.self) {
            _ = try ChunkedFileTransfer.validateDownloadPath(home, config: open, configURL: configURL, role: .readOnly)
        }

        var restricted = open
        restricted.remoteManagement.allowedBrowseRoots = [dir.path]
        #expect(try ChunkedFileTransfer.validateDownloadPath(file.path, config: restricted, configURL: configURL, role: .readOnly).path == file.path)
        for path in [identity.path, link.path, configURL.path] {
            for role in [AdminRole.readOnly, .admin] {
                #expect(throws: DaemonError.self, "\(path)") {
                    _ = try ChunkedFileTransfer.validateDownloadPath(path, config: restricted, configURL: configURL, role: role)
                }
            }
        }
    }

    @Test("An upload that does not finish leaves the old file as it was")
    func unfinishedUploadKeepsOriginal() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("disk.img")
        try Data("original".utf8).write(to: target)

        let interrupted = StagedFileWriter(destination: target)
        try await interrupted.open()
        try await interrupted.write(Data("half".utf8))
        await interrupted.discard()

        let damaged = StagedFileWriter(destination: target)
        try await damaged.open()
        try await damaged.write(Data("wrong".utf8))
        await #expect(throws: (any Error).self) {
            _ = try await damaged.commit(expectedByteCount: 5, expectedSHA256: String(repeating: "0", count: 64))
        }
        await damaged.discard()

        #expect(try Data(contentsOf: target) == Data("original".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["disk.img"])
    }

    @Test("A remote client sees no passwords in the configuration")
    func configIsRedacted() {
        var config = DaemonConfig(hostName: "Pi")
        config.services = [DaemonServiceConfig(id: "afp", kind: .afpServer, config: [
            "auth_pass": .string("hunter2"),
            "auth_pass_secret": .string("vault.name"),
            "proxy_volumes": .array([
                .string("afp://user:hunter2@10.0.0.2/Share"),
                .object(["host": .string("10.0.0.3"), "password": .string("hunter2")]),
            ]),
        ])]
        let text = String(describing: config.redactedForRemoteClients())
        #expect(!text.contains("hunter2"))
        #expect(text.contains("vault.name"))
    }
}

@Suite("Signed admin HTTP requests")
struct SignedAdminHTTPTests {
    @Test("The server stops cleanly while it still reads a refused upload", .timeLimit(.minutes(1)))
    func stopDuringUpload() async throws {
        let daemonID = try NodeIdentity()
        let config = DaemonConfig(hostName: "Stop Pi")
        for _ in 0..<10 {
            let server = LANWebSocketServer(
                dispatcher: RemoteAdminDispatcher(
                    supervisor: DaemonSupervisor(config: config), daemonIdentity: daemonID, config: config
                ),
                daemonIdentity: daemonID,
                config: RemoteLANFallbackConfig(enabled: true, bindHost: "127.0.0.1", port: 0, tlsMode: .behindReverseProxy, serveBrowserAdminGUI: false)
            )
            let info = try await server.start()
            let client = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .connect(host: "127.0.0.1", port: Int(info.port)).get()
            // The body never comes, so the server is still waiting for it when it stops.
            let request = "PUT /api/v1/transfers/1?path=/x HTTP/1.1\r\nHost: x\r\nContent-Length: 1000\r\n\r\n"
            try await client.writeAndFlush(ByteBuffer(string: request))
            try await Task.sleep(for: .microseconds(Int.random(in: 0...400)))
            await server.stop()
            // The server closes its connections when it stops.
            try await client.closeFuture.get()
        }
    }

    @Test("Uploads need a signature by an admin, for this daemon, used once")
    func uploadAuthorization() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let admin = try NodeIdentity()
        let reader = try NodeIdentity()
        let daemonID = try NodeIdentity()
        var config = DaemonConfig(hostName: "HTTP Pi")
        config.remoteManagement.allowedBrowseRoots = [dir.path]
        config.remoteManagement.authorizedAdmins = [
            try RemoteAdminHandshakeTests.authorizedKey(for: admin, role: .admin),
            try RemoteAdminHandshakeTests.authorizedKey(for: reader, role: .readOnly),
        ]
        let supervisor = DaemonSupervisor(config: config)
        let server = LANWebSocketServer(
            dispatcher: RemoteAdminDispatcher(supervisor: supervisor, daemonIdentity: daemonID, config: config),
            daemonIdentity: daemonID,
            config: RemoteLANFallbackConfig(enabled: true, bindHost: "127.0.0.1", port: 0, tlsMode: .behindReverseProxy, serveBrowserAdminGUI: false),
            tlsDirectory: dir
        )
        let info = try await server.start()
        let target = dir.appendingPathComponent("up.bin")
        let body = Data("payload".utf8)
        let digest = AdminPairingAuthority.sha256Hex(body)
        let uri = "/api/v1/transfers/t1?path=\(target.path)"

        func put(_ headers: [(String, String)], body: Data) async throws -> Int {
            var request = URLRequest(url: try #require(URL(string: info.httpBaseURL + uri)))
            request.httpMethod = "PUT"
            request.httpBody = body
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            let (_, response) = try await URLSession.shared.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode ?? 0
        }
        func sign(_ client: NodeIdentity, for daemon: NodeIdentity) throws -> [(String, String)] {
            try LANHTTPAuth.makeHeaders(
                method: "PUT", uri: uri, clientIdentity: client, daemonPeerID: daemon.peerCode, bodySHA256Hex: digest
            )
        }

        #expect(try await put([], body: body) == 401)
        #expect(try await put(sign(reader, for: daemonID), body: body) == 403)
        #expect(try await put(sign(admin, for: NodeIdentity()), body: body) == 401)
        #expect(try await put(sign(admin, for: daemonID), body: Data("changed".utf8)) == 400)
        #expect(!FileManager.default.fileExists(atPath: target.path))

        let headers = try sign(admin, for: daemonID)
        #expect(try await put(headers, body: body) == 200)
        #expect(try Data(contentsOf: target) == body)
        try FileManager.default.removeItem(at: target)
        #expect(try await put(headers, body: body) == 401)
        #expect(!FileManager.default.fileExists(atPath: target.path))

        await server.stop()
        await supervisor.shutdown()
    }

    @Test("Frames beyond the limit are not queued")
    func inboundBudget() {
        let budget = AdminInboundBudget(limit: 100)
        #expect(budget.admit(60))
        #expect(!budget.admit(60))
        budget.release(60)
        #expect(budget.admit(60))
        budget.sessionAuthenticated()
        #expect(budget.admit(1024 * 1024))
    }
}

@Suite("Admin tunnel roles and flow control")
struct AdminTunnelTests {
    private struct Pair {
        let client: BinaryTunnelMultiplexer
        let daemon: BinaryTunnelMultiplexer

        init(role: AdminRole, supervisor: DaemonSupervisor) async {
            let handler = DaemonProtocolTunnelHandler(supervisor: supervisor)
            let (toDaemon, daemonIn) = AsyncStream.makeStream(of: Data.self)
            let (toClient, clientIn) = AsyncStream.makeStream(of: Data.self)
            let client = BinaryTunnelMultiplexer(isClient: true, sendRawFrame: { daemonIn.yield($0) })
            let daemon = BinaryTunnelMultiplexer(isClient: false, sendRawFrame: { clientIn.yield($0) })
            await daemon.setOpenHandler { channel, request in
                await handler.accept(channel: channel, request: request, role: role)
            }
            Task { for await frame in toDaemon { await daemon.handleIncomingFrame(frame) } }
            Task { for await frame in toClient { await client.handleIncomingFrame(frame) } }
            self.client = client
            self.daemon = daemon
        }
    }

    @Test("A read_only session opens no tunnel that can change or control something")
    func readOnlyTunnels() async throws {
        let supervisor = DaemonSupervisor(config: DaemonConfig(hostName: "Pi"))
        let pair = await Pair(role: .readOnly, supervisor: supervisor)
        let target: [String: DaemonValue] = ["host": .string("127.0.0.1"), "port": .int(9)]
        let cases: [(BinaryTunnelChannelKind, [String: DaemonValue])] = [
            (.afp, target.merging(["mode": .string("raw_dsi")]) { $1 }),
            (.ddp, [:]), (.timbuktu, target), (.eppc, target), (.anaUDP, target),
        ]
        for (kind, params) in cases {
            do {
                _ = try await pair.client.openChannel(kind: kind, params: params)
                Issue.record("\(kind) was opened")
            } catch {
                #expect("\(error)".contains("admin") || error.localizedDescription.contains("admin"), "\(kind): \(error)")
            }
        }
        await pair.client.closeAll()
        await pair.daemon.closeAll()
        await supervisor.shutdown()
    }

    @Test("A tunnel port outside 1 to 65535 is an error, not another port")
    func tunnelPortRange() async throws {
        let supervisor = DaemonSupervisor(config: DaemonConfig(hostName: "Pi"))
        let pair = await Pair(role: .admin, supervisor: supervisor)
        for port in [0, 70_000, -1] {
            await #expect(throws: (any Error).self, "\(port)") {
                _ = try await pair.client.openChannel(kind: .timbuktu, params: ["host": .string("127.0.0.1"), "port": .int(port)])
            }
        }
        await pair.client.closeAll()
        await pair.daemon.closeAll()
        await supervisor.shutdown()
    }

    @Test("A read_only AFP tunnel passes reads and stops writes")
    func readOnlyAFPCommands() {
        // FPOpenFork: command, flag, volume (2), directory (4), bitmap (2), access mode (2), path.
        func openFork(mode: UInt8) -> Data {
            Data([26, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0, mode, 2, 1, 0x41])
        }
        #expect(ReadOnlyAFPCommands.permits(openFork(mode: 1)))
        #expect(!ReadOnlyAFPCommands.permits(openFork(mode: 2)))
        #expect(!ReadOnlyAFPCommands.permits(openFork(mode: 3)))
        #expect(!ReadOnlyAFPCommands.permits(Data([26, 0])))
        for code: UInt8 in [9, 17, 18, 27, 34] { #expect(ReadOnlyAFPCommands.permits(Data([code, 0]))) }
        // Create, delete, rename, move, write, set parameters, change password, unknown.
        for code: UInt8 in [5, 6, 7, 8, 23, 28, 29, 30, 31, 32, 33, 35, 36, 42, 50, 53, 56, 57, 61, 200] {
            #expect(!ReadOnlyAFPCommands.permits(Data([code, 0])), "\(code)")
        }
        #expect(!ReadOnlyAFPCommands.permits(Data()))
    }

    @Test("Credit is granted when data is read, and a peer that ignores the window is cut off")
    func creditFollowsConsumption() async {
        let grants = FrameLog()
        let window = 64 * 1024
        let inbox = BinaryTunnelInbox(windowBytes: UInt32(window)) { await grants.append(Data(count: Int($0))) }
        let chunk = Data(count: 16 * 1024)
        for _ in 0..<4 { #expect(await inbox.push(chunk)) }
        #expect(await grants.frames.isEmpty)
        while await inbox.next() != nil {
            if await grants.frames.map(\.count).reduce(0, +) >= window { break }
        }
        #expect(await grants.frames.map(\.count).reduce(0, +) == window)

        var accepted = 0
        while accepted < 1000, await inbox.push(chunk) { accepted += 1 }
        #expect(accepted * chunk.count <= 2 * window)
    }
}

@Suite("Remote admin: browser files")
struct RemoteAdminAssetTests {
    @Test("Browser files are served in pieces, and only those in the folder")
    func assets() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("aft-assets-\(UUID().uuidString)")
        let folder = base.appendingPathComponent("admin"), sibling = base.appendingPathComponent("admin-private")
        for url in [folder, sibling] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: base) }
        let program = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try program.write(to: folder.appendingPathComponent("app.wasm"))
        try Data("no".utf8).write(to: sibling.appendingPathComponent("secret.txt"))

        let config = DaemonConfig(hostName: "Assets")
        let identity = try NodeIdentity()
        let server = LANWebSocketServer(
            dispatcher: RemoteAdminDispatcher(
                supervisor: DaemonSupervisor(config: config), daemonIdentity: identity, config: config
            ),
            daemonIdentity: identity,
            config: RemoteLANFallbackConfig(enabled: true, bindHost: "127.0.0.1", port: 0, tlsMode: .behindReverseProxy),
            adminAssetsDirectory: folder
        )
        let info = try await server.start()
        func get(_ path: String) async throws -> (Data, HTTPURLResponse) {
            let (data, response) = try await URLSession.shared.data(from: #require(URL(string: info.httpBaseURL + path)))
            return (data, try #require(response as? HTTPURLResponse))
        }
        let (body, response) = try await get("/admin/app.wasm")
        #expect(body == program)
        #expect(response.value(forHTTPHeaderField: "Content-Type") == "application/wasm")
        for path in ["/admin/missing.js", "/admin/", "/admin/%2e%2e/admin-private/secret.txt"] {
            #expect(try await get(path).1.statusCode == 404, "\(path)")
        }
        await server.stop()
    }

    @Test("Connections over the limit are closed")
    func connectionLimit() {
        let tracker = AdminConnectionTracker()
        let closed = NIOLockedValueBox<[Int]>([])
        let channels = (0...AdminConnectionTracker.maximumConnections).map { number in
            let channel = EmbeddedChannel()
            channel.closeFuture.whenComplete { _ in closed.withLockedValue { $0.append(number) } }
            return channel
        }
        for channel in channels {
            tracker.add(channel)
            channel.embeddedEventLoop.run()
        }
        #expect(closed.withLockedValue { $0 } == [AdminConnectionTracker.maximumConnections])
        for channel in channels.dropLast() { _ = try? channel.finish() }
    }
}

#endif
