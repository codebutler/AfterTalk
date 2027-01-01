// RemoteAdminSecurityTests.swift
// AfterTalkDaemonTests
//
// Regression tests for the remote admin channel: handshake version 3, encrypted records, revocation,
// file transfer sandbox, tunnel roles and flow control.

#if !os(WASI)

import AFPProtocol
import AppleTalkCore
import AppleTalkP2P
import Crypto
import Foundation
import HybridCrypto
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

@Suite("Remote admin: handshake vectors")
struct AdminHandshakeVectorTests {
    /// The same values as in `scripts/wasm/demo/admin-signin.test.mjs`, computed apart from both.
    @Test("The handshake hashes the same bytes as the browser")
    func hashes() {
        func filled(_ count: Int, _ value: UInt8) -> Data { Data(repeating: value, count: count) }
        let transcriptHash = AdminHandshakeCrypto.transcriptHash(hello: filled(3, 1), challenge: filled(4, 2))
        #expect(transcriptHash.p2pHexString == "828ed49193e64e895d9a7f3c242fd420d3e105ea56602e061c693edd643fe6e6")
        #expect(AdminPairingAuthority.pairingProof(
            secretHash: Data(SHA256.hash(data: filled(32, 5))), clientID: filled(32, 3), daemonID: filled(32, 4),
            transcriptHash: transcriptHash
        ).p2pHexString == "89fe002406ae54fe0c7a5944eeb6996524bfb729e6e71de8b98a3781674c233a")
        #expect(AdminPairingAuthority.offerProof(
            secretHash: Data(SHA256.hash(data: filled(32, 5))), clientID: filled(32, 3), daemonID: filled(32, 4), sdp: "v=0"
        ).p2pHexString == "97f2147d5f4d8f5ba7074e0a487effc2ad10834fd6d3e7c65b394869934b3ce8")
        #expect(P2PAdminSignalingConfig.topicTag(daemonPeerIDHex: String(repeating: "ab", count: 32))
            == "c6fbfef32a221bd138dca757f7b8686ea5c27b66bacdfd8085dabbfd3a0e57fc")
    }
}

/// Two connected in-memory transports. `sent` records what the first one sent.
private struct TransportPair {
    let client: StreamBackedAdminTransport
    let daemon: StreamBackedAdminTransport
    let sent: FrameLog

    /// - Parameters:
    ///   - limit: largest frame the daemon can send, as on a WebRTC data channel.
    ///   - tamper: What somebody in the middle makes of each frame of the client, by its number.
    init(limit: Int = .max, tamper: @escaping @Sendable (Int, Data) -> [Data] = { [$1] }) {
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
                let number = await log.append(frame)
                for changed in tamper(number, frame) { daemonIn.yield(changed) }
            },
            closeHandler: close
        )
        daemon = StreamBackedAdminTransport(
            incomingFrames: toDaemon,
            send: { frame in
                clientIn.yield(frame)
            },
            closeHandler: close,
            maximumFrameByteCount: limit
        )
    }
}

private actor FrameLog {
    private(set) var frames: [Data] = []
    /// Returns the number of the frame, from 0.
    @discardableResult
    func append(_ frame: Data) -> Int {
        frames.append(frame)
        return frames.count - 1
    }
}

@Suite("Remote admin handshake v3", .serialized)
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

        func serve(_ transport: StreamBackedAdminTransport, requiring clientID: String? = nil) -> Task<Void, Never> {
            Task { [dispatcher, daemonID] in
                await LocalAdminControlServer.runAdminSession(
                    transport: transport, dispatcher: dispatcher, daemonIdentity: daemonID,
                    requiredClientID: clientID, handshakeTimeout: .seconds(5), onOpenTunnelChannel: nil
                )
            }
        }
    }

    /// The stored record that a pairing makes.
    static func authorizedKey(for client: NodeIdentity, role: AdminRole) throws -> AuthorizedAdminKey {
        AuthorizedAdminKey(peerID: client.peerCode, fingerprint: client.fingerprint, label: "Test", role: role)
    }

    private func connect(
        _ pair: TransportPair, as client: NodeIdentity, to daemon: NodeIdentity,
        credential: AdminClientHandshake.Credential = .pairedIdentity
    ) async throws -> (client: RemoteAdminClient, ack: AdminHandshakeAck) {
        try await AdminClientHandshake.establish(
            over: pair.client, clientIdentity: client, daemonID: daemon.keys.publicKeys.id, credential: credential,
            timeout: .seconds(5)
        )
    }

    /// Runs frames 1 to 4 like a client that sends whatever `proof` makes of the transcript.
    private func handshake(
        over pair: TransportPair, proof: (Data) throws -> AdminHandshakeProof
    ) async throws -> AdminHandshakeAck {
        let oneTimeKey = try XWingPrivateKey()
        let hello = try CBORCodableEncoder().encode(AdminHandshakeHello(version: 3, keyExchange: oneTimeKey.publicKey))
        try await pair.client.sendFrame(hello)
        var frames = pair.client.incomingFrames.makeAsyncIterator()
        let challengeFrame = try #require(await frames.next())
        let challenge = try CBORCodableDecoder().decode(AdminHandshakeChallenge.self, from: challengeFrame)
        let transcriptHash = AdminHandshakeCrypto.transcriptHash(hello: hello, challenge: challengeFrame)
        let keys = AdminHandshakeCrypto.keys(
            sharedSecret: try oneTimeKey.decapsulate(challenge.keyExchange), transcriptHash: transcriptHash, sender: .initiator
        )
        var sealer = RecordSealer(key: keys.send)
        var opener = RecordOpener(key: keys.receive, order: .strict)
        try await pair.client.sendFrame(sealer.seal(CBORCodableEncoder().encode(proof(transcriptHash))))
        let answer = try #require(await frames.next())
        return try CBORCodableDecoder().decode(AdminHandshakeAck.self, from: opener.open(answer))
    }

    private func isRejected(_ ack: AdminHandshakeAck) -> Bool {
        if case .rejected = ack { return true }
        return false
    }

    @Test("A paired key connects with its stored role")
    func pairedKeyConnects() async throws {
        let client = try NodeIdentity()
        let rig = try Rig(authorized: [(client, .readOnly)])
        let pair = TransportPair()
        let session = rig.serve(pair.daemon)
        let (rpc, ack) = try await connect(pair, as: client, to: rig.daemonID)
        guard case .accepted(_, _, _, let role, _) = ack else {
            Issue.record("Not accepted: \(ack)")
            return
        }
        #expect(role == .readOnly)
        await rpc.close()
        _ = await session.value
    }

    /// A connection as seen by the dispatcher, which notes when it is closed.
    private func open(
        _ count: Int, from origin: RemoteAdminDispatcher.HandshakeOrigin, at rig: Rig, closed: FrameLog
    ) async -> [UUID] {
        var ids: [UUID] = []
        for number in 0..<count {
            ids.append(await rig.dispatcher.beginHandshake(from: origin) { await closed.append(Data("\(origin) \(number)".utf8)) })
        }
        return ids
    }

    @Test("Connections that never sign in make room for new ones, first from the address that has most")
    func idleHandshakes() async throws {
        let rig = try Rig()
        let closed = FrameLog()
        _ = await open(3, from: .network("192.0.2.9"), at: rig, closed: closed)
        // More than one address may have.
        _ = await open(20, from: .network("192.0.2.1"), at: rig, closed: closed)
        // More than there are places.
        for host in 10..<40 { _ = await open(1, from: .network("192.0.2.\(host)"), at: rig, closed: closed) }
        _ = await open(1, from: .p2p, at: rig, closed: closed)
        _ = await open(1, from: .local, at: rig, closed: closed)
        for _ in 0..<200 where await closed.frames.count < 21 { try await Task.sleep(for: .milliseconds(10)) }
        let names = await closed.frames.map { String(decoding: $0, as: UTF8.self) }
        #expect(names.count == 21)
        #expect(names.count { $0.contains("192.0.2.1\"") } >= 18)
        #expect(!names.contains { $0.contains("p2p") || $0.contains("local") })
    }

    @Test("One idle client over the network does not keep others out", .timeLimit(.minutes(1)))
    func idleHandshakesOverP2P() async throws {
        let client = try NodeIdentity()
        let rig = try Rig(authorized: [(client, .admin)])
        let idle = (0..<40).map { _ in TransportPair() }
        let waiting = idle.map { rig.serve($0.daemon) }
        try await Task.sleep(for: .milliseconds(200))
        let pair = TransportPair()
        let session = rig.serve(pair.daemon, requiring: client.peerID)
        let (rpc, _) = try await connect(pair, as: client, to: rig.daemonID)
        await rpc.close()
        _ = await session.value
        for pair in idle { await pair.client.close() }
        for task in waiting { _ = await task.value }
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
        // The configuration lists every admin, so with these it is larger than a frame may be. The
        // handshake needs 8 KB.
        let others = try (0..<60).map { _ in (try NodeIdentity(), AdminRole.readOnly) }
        let rig = try Rig(authorized: [(client, .admin)] + others)
        let pair = TransportPair(limit: 8192)
        let session = rig.serve(pair.daemon)
        let (rpc, _) = try await connect(pair, as: client, to: rig.daemonID)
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

    @Test("A client that shows a paired admin's keys but cannot sign with them is refused")
    func foreignKeysGiveNoRole() async throws {
        let admin = try NodeIdentity(), attacker = try NodeIdentity()
        let rig = try Rig(authorized: [(admin, .admin)])
        func attempt(_ proof: (Data) throws -> AdminHandshakeProof) async throws -> AdminHandshakeAck {
            let pair = TransportPair()
            let session = rig.serve(pair.daemon)
            let ack = try await handshake(over: pair, proof: proof)
            await pair.client.close()
            _ = await session.value
            return ack
        }
        func proof(of keys: NodeIdentity, signedBy signer: NodeIdentity, _ message: Data, context: String = AdminHandshakeCrypto.clientLabel) throws -> AdminHandshakeProof {
            AdminHandshakeProof(
                clientKeys: keys.keys.publicKeys.bundle, clientLabel: "", pairingProof: nil,
                signature: try signer.keys.sign(message, context: context)
            )
        }
        #expect(isRejected(try await attempt { try proof(of: admin, signedBy: attacker, $0) }))
        #expect(isRejected(try await attempt { try proof(of: attacker, signedBy: attacker, $0) }))
        // The admin's signature for another connection, or for another purpose.
        #expect(isRejected(try await attempt { _ in try proof(of: admin, signedBy: admin, Data(count: 32)) }))
        #expect(isRejected(try await attempt { try proof(of: admin, signedBy: admin, $0, context: AdminHandshakeCrypto.daemonLabel) }))
        #expect(!isRejected(try await attempt { try proof(of: admin, signedBy: admin, $0) }))
    }

    @Test("A host with other keys learns nothing from the client")
    func wrongDaemonKeyStopsClient() async throws {
        let expected = try NodeIdentity()
        let rig = try Rig()
        let (key, _, _) = try AdminPairingAuthority.generateInvite(daemonIdentity: expected, hostName: "Real", role: .admin)
        let pair = TransportPair()
        let session = rig.serve(pair.daemon)
        await #expect(throws: DaemonError.self) {
            _ = try await connect(pair, as: NodeIdentity(), to: expected, credential: .pairingKey(key, clientLabel: "Test"))
        }
        // Only the hello went out, so an impostor learns nothing about the client or the invite.
        #expect(await pair.sent.frames.count == 1)
        _ = await session.value
    }

    @Test("A host that shows the daemon's keys but cannot sign with them is refused")
    func forgedChallenge() async throws {
        let daemon = try NodeIdentity(), impostor = try NodeIdentity()
        let pair = TransportPair()
        let host = Task {
            var frames = pair.daemon.incomingFrames.makeAsyncIterator()
            let hello = try #require(await frames.next())
            let request = try CBORCodableDecoder().decode(AdminHandshakeHello.self, from: hello)
            let (ciphertext, _) = try XWing.encapsulate(to: request.keyExchange)
            let message = AdminHandshakeCrypto.challengeMessage(
                hello: hello, daemonID: daemon.keys.publicKeys.id, keyExchange: ciphertext
            )
            try await pair.daemon.sendFrame(CBORCodableEncoder().encode(AdminHandshakeChallenge(
                version: 3, daemonKeys: daemon.keys.publicKeys.bundle, keyExchange: ciphertext,
                signature: impostor.keys.sign(message, context: AdminHandshakeCrypto.daemonLabel)
            )))
        }
        await #expect(throws: DaemonError.self) { _ = try await connect(pair, as: NodeIdentity(), to: daemon) }
        #expect(await pair.sent.frames.count == 1)
        try await host.value
    }

    @Test("Everything after the first two frames is encrypted, and names the client nowhere")
    func framesAreEncrypted() async throws {
        let client = try NodeIdentity()
        let rig = try Rig(authorized: [(client, .admin)])
        let pair = TransportPair()
        let session = rig.serve(pair.daemon)
        let (rpc, _) = try await connect(pair, as: client, to: rig.daemonID)
        let request = DaemonRequest.browseHostPath(path: "/a-path-that-stands-out")
        _ = try await rpc.call(request)
        await rpc.close()
        _ = await session.value
        for frame in await pair.sent.frames {
            #expect(frame.range(of: client.keys.publicKeys.signingKey.prefix(32)) == nil)
            #expect(frame.range(of: Data("stands-out".utf8)) == nil)
        }
    }

    /// Frames 0 and 1 are the handshake; 2 and later are requests.
    @Test("An altered, repeated or removed frame ends the session", arguments: [
        { [$1.dropLast() + [$1.last! ^ 1]] }, { [$1, $1] }, { _, _ in [] },
    ] as [@Sendable (Int, Data) -> [Data]])
    func tamperedRecords(change: @escaping @Sendable (Int, Data) -> [Data]) async throws {
        let client = try NodeIdentity()
        let rig = try Rig(authorized: [(client, .admin)])
        let pair = TransportPair { number, frame in number == 3 ? change(number, frame) : [frame] }
        let session = rig.serve(pair.daemon)
        let (rpc, _) = try await connect(pair, as: client, to: rig.daemonID)
        guard case .pong = try await rpc.call(.ping(nonce: 1)) else {
            Issue.record("No answer")
            return
        }
        // At the latest, the request after the changed one is refused.
        _ = try? await rpc.call(.ping(nonce: 2), timeout: .milliseconds(300))
        await #expect(throws: (any Error).self) { _ = try await rpc.call(.ping(nonce: 3), timeout: .milliseconds(300)) }
        // Returns only when the daemon ends the session.
        _ = await session.value
        await rpc.close()
    }

    @Test("A client other than the one that signed the offer, and another handshake version, are refused")
    func otherClientsAreRefused() async throws {
        let client = try NodeIdentity()
        let rig = try Rig(authorized: [(client, .admin)])
        let pair = TransportPair()
        let session = rig.serve(pair.daemon, requiring: try NodeIdentity().peerID)
        await #expect(throws: DaemonError.self) { _ = try await connect(pair, as: client, to: rig.daemonID) }
        _ = await session.value

        for hello in [
            AdminHandshakeHello(version: 2, keyExchange: try XWingPrivateKey().publicKey),
            AdminHandshakeHello(version: 3, keyExchange: Data(count: 32)),
        ] {
            let old = TransportPair()
            let refused = rig.serve(old.daemon)
            try await old.client.sendFrame(CBORCodableEncoder().encode(hello))
            var frames = old.client.incomingFrames.makeAsyncIterator()
            let answer = try #require(await frames.next())
            #expect(isRejected(try CBORCodableDecoder().decode(AdminHandshakeAck.self, from: answer)))
            _ = await refused.value
        }
    }

    @Test("Many tasks can send at once, and their frames arrive in the order of their numbers")
    func concurrentSends() async throws {
        let client = try NodeIdentity()
        let rig = try Rig(authorized: [(client, .admin)])
        let pair = TransportPair()
        let session = rig.serve(pair.daemon)
        let (rpc, _) = try await connect(pair, as: client, to: rig.daemonID)
        let answered = try await withThrowingTaskGroup(of: UInt64?.self) { group in
            for nonce in 0..<200 {
                group.addTask {
                    guard case .pong(let echoed, _) = try await rpc.call(.ping(nonce: UInt64(nonce))) else { return nil }
                    return echoed
                }
            }
            return try await group.reduce(into: Set<UInt64>()) { if let nonce = $1 { $0.insert(nonce) } }
        }
        #expect(answered.count == 200)
        await rpc.close()
        _ = await session.value
    }

    @Test("The one-time secret never leaves the client")
    func secretIsNotSent() async throws {
        let rig = try Rig()
        let invite = try await rig.dispatcher.createInvite(role: .admin, label: "Test")
        let key = try AdminPairingKey.parse(invite.adminKey)
        let pair = TransportPair()
        let session = rig.serve(pair.daemon)
        let client = try NodeIdentity()
        let (rpc, _) = try await connect(pair, as: client, to: rig.daemonID, credential: .pairingKey(key, clientLabel: "Test"))
        for frame in await pair.sent.frames {
            #expect(frame.range(of: key.oneTimeSecret) == nil)
            #expect(frame.range(of: Data(key.oneTimeSecret.p2pHexString.utf8)) == nil)
            #expect(frame.range(of: Data(key.oneTimeSecret.base64EncodedString().utf8)) == nil)
        }
        await rpc.close()
        _ = await session.value

        // The invite works once; from now on the client's keys do.
        let again = TransportPair()
        let refused = rig.serve(again.daemon)
        await #expect(throws: DaemonError.self) {
            _ = try await connect(again, as: NodeIdentity(), to: rig.daemonID, credential: .pairingKey(key, clientLabel: "Test"))
        }
        _ = await refused.value
        #expect(await rig.dispatcher.roleForPeer(client.peerID) == .admin)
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
        let (rpc, _) = try await connect(pair, as: client, to: rig.daemonID)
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
        let (rpc, _) = try await connect(pair, as: client, to: rig.daemonID)
        _ = try await rpc.call(.getStatus)

        try await DaemonConfigStore.update(at: configURL) { $0.remoteManagement.enabled = false }
        // Returns only when the daemon closes the session.
        _ = await session.value
        await rpc.close()
        let second = TransportPair()
        let refused = rig.serve(second.daemon)
        await #expect(throws: (any Error).self) {
            _ = try await connect(second, as: client, to: rig.daemonID)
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

    @Test("An offer or answer counts only from its sender, to its recipient, and for five minutes")
    func signalChecks() throws {
        let daemon = try NodeIdentity(), client = try NodeIdentity(), eve = try NodeIdentity()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let offer = try AdminSignal(kind: .offer, sdp: "v=0", now: now).content(from: client, to: daemon.keys.publicKeys)
        let opened = try #require(AdminSignal.open(offer.content, recipient: daemon, now: now))
        #expect(opened.sender.peerID == client.peerID)
        #expect(opened.hash == offer.hash)
        #expect(AdminSignal.open(offer.content, recipient: eve, now: now) == nil)
        #expect(AdminSignal.open(offer.content, recipient: daemon, now: now + 301) == nil)
        #expect(AdminSignal.open(offer.content, recipient: daemon, now: now - 301) == nil)

        // The answer comes without keys, because the client knows the daemon's.
        let answer = try AdminSignal(kind: .answer, sdp: "v=0", offerHash: offer.hash, now: now)
            .content(from: daemon, to: client.keys.publicKeys).content
        let read = try #require(AdminSignal.open(answer, recipient: client, sender: daemon.keys.publicKeys, now: now))
        #expect(read.signal.offerHash == offer.hash)
        #expect(AdminSignal.open(answer, recipient: client, sender: eve.keys.publicKeys, now: now) == nil)
        #expect(AdminSignal.open(answer, recipient: client, now: now) == nil)
        let huge = try AdminSignal(kind: .offer, sdp: String(repeating: "x", count: 70_000), now: now)
            .content(from: client, to: daemon.keys.publicKeys).content
        #expect(AdminSignal.open(huge, recipient: daemon, now: now) == nil)
    }

    @Test("An unknown client has to show that it holds an open invite")
    func offerProof() throws {
        let daemon = try NodeIdentity(), client = Data(repeating: 3, count: 32)
        let daemonID = daemon.keys.publicKeys.id
        var config = DaemonConfig(hostName: "Pi")
        let (key, invite, _) = try AdminPairingAuthority.generateInvite(daemonIdentity: daemon, hostName: "Pi")
        func isAccepted(_ secret: Data, client signer: Data = client, sdp: String = "v=0", now: Date = Date()) -> Bool {
            AdminPairingAuthority.roleOfInvite(
                AdminPairingAuthority.offerProof(
                    secretHash: Data(SHA256.hash(data: secret)), clientID: signer, daemonID: daemonID, sdp: sdp
                ), clientID: client, daemonID: daemonID, sdp: "v=0", in: config, now: now
            ) == invite.role
        }
        #expect(!isAccepted(key.oneTimeSecret))
        config.remoteManagement.pendingInvites = [invite]
        #expect(isAccepted(key.oneTimeSecret))
        #expect(!isAccepted(Data(count: 32)))
        #expect(!isAccepted(key.oneTimeSecret, client: Data(count: 32)))
        #expect(!isAccepted(key.oneTimeSecret, sdp: "v=1"))
        #expect(!isAccepted(key.oneTimeSecret, now: invite.expiresAt + 1))
        config.remoteManagement.enabled = false
        #expect(!isAccepted(key.oneTimeSecret))
    }

    @Test("An offer counts once")
    func offerLog() {
        var log = AdminOfferLog()
        let start = ContinuousClock.now
        let results = [(1, 0), (1, 600), (2, 600), (1, 602)].map { offer, seconds in
            log.record(Data([UInt8(offer)]), now: start + .seconds(seconds))
        }
        #expect(results == [true, false, true, true])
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
            "turn_server": .string("turn:pat:hunter2@relay.example:3478"),
            "nested": .object(["turn_server": .string("pat:hunter2@relay.example"), "url": .string("turn:pat:hunter2@r.example")]),
            "proxy_volumes": .array([
                .string("afp://user:hunter2@10.0.0.2/Share"),
                .string("afp://10.0.0.2/Share?volpass=hunter2"),
                .object(["host": .string("10.0.0.3"), "password": .string("hunter2")]),
            ]),
        ])]
        let text = String(describing: config.redactedForRemoteClients())
        #expect(!text.contains("hunter2"))
        #expect(text.contains("vault.name"))
        #expect(text.contains("turn:pat:redacted@relay.example:3478"))
    }
}

@Suite("Admin HTTP server")
struct AdminHTTPTests {
    @Test("The server stops cleanly while it still waits for a request", .timeLimit(.minutes(1)))
    func stopDuringRequest() async throws {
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
            let request = "PUT /x HTTP/1.1\r\nHost: x\r\nContent-Length: 1000\r\n\r\n"
            try await client.writeAndFlush(ByteBuffer(string: request))
            try await Task.sleep(for: .microseconds(Int.random(in: 0...400)))
            await server.stop()
            // The server closes its connections when it stops.
            try await client.closeFuture.get()
        }
    }

    @Test("Frames beyond the limit are not queued")
    func inboundBudget() {
        let budget = AdminInboundBudget(limit: 100 + AdminInboundBudget.frameOverhead)
        #expect(budget.admit(60))
        #expect(!budget.admit(60))
        #expect(!budget.admit(0))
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
            (.afp, target), (.ddp, [:]), (.timbuktu, target), (.eppc, target), (.anaUDP, target),
            (.packetMonitor, [:]),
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

    @Test("A client that has not signed in cannot make the daemon collect a large WebSocket frame")
    func largeUnauthenticatedFrame() async throws {
        let config = DaemonConfig(hostName: "Frames")
        let identity = try NodeIdentity()
        let server = LANWebSocketServer(
            dispatcher: RemoteAdminDispatcher(
                supervisor: DaemonSupervisor(config: config), daemonIdentity: identity, config: config
            ),
            daemonIdentity: identity,
            config: RemoteLANFallbackConfig(enabled: true, bindHost: "127.0.0.1", port: 0, tlsMode: .behindReverseProxy)
        )
        let info = try await server.start()
        let port = try #require(URL(string: info.httpBaseURL)?.port)
        let client = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connect(host: "127.0.0.1", port: port).get()
        try await client.writeAndFlush(ByteBuffer(string: "GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"))
        // RFC 6455 section 5.2: a final binary frame of 8 MiB with a mask of zeros, never completed.
        var frame = ByteBuffer(bytes: [0x82, 0xFF])
        frame.writeInteger(UInt64(8 << 20))
        frame.writeInteger(UInt32(0))
        frame.writeRepeatingByte(0, count: 200_000)
        try? await client.writeAndFlush(frame)
        // The time limit of the handshake would end the connection only after 15 seconds.
        let start = ContinuousClock.now
        try await client.closeFuture.get()
        #expect(ContinuousClock.now - start < .seconds(10))
        await server.stop()
    }

    @Test("Connections over the limit take the place of the oldest")
    func connectionLimit() {
        let tracker = AdminConnectionTracker()
        let closed = NIOLockedValueBox<[Int]>([])
        let channels = (0...AdminConnectionTracker.maximumConnections).map { number in
            let channel = EmbeddedChannel()
            channel.closeFuture.whenComplete { _ in closed.withLockedValue { $0.append(number) } }
            return channel
        }
        for channel in channels { tracker.add(channel) }
        for channel in channels { channel.embeddedEventLoop.run() }
        #expect(closed.withLockedValue { $0 } == [0])
        for channel in channels.dropFirst() { _ = try? channel.finish() }
    }
}

#endif
