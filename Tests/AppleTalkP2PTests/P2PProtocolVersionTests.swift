import Crypto
import Foundation
import Testing
@testable import AppleTalkP2P

/// The version check of `docs/P2P_PROTOCOL.md` §3.0. The live counterpart runs in browsers.
@Suite("P2P Protocol Version", .serialized)
struct P2PProtocolVersionTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func identity(_ byte: UInt8) throws -> NodeIdentity {
        try NodeIdentity(seed: Data(repeating: byte, count: 32))
    }

    private func poll(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<400 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    /// SHA-256 over a sample of every signaling and control format, per protocol version.
    ///
    /// If this fails, peers on the previous build cannot read what this one writes, or the other
    /// way round. Raise `P2PProtocol.version` (and `P2P_PROTOCOL_VERSION` in `p2p-crypto.mjs`) and
    /// add a line. Do not replace the digest of a version that has been deployed.
    private static let formatDigests = [
        3: "fd66a39311573b8cd34dbf44b9519a6a7525736ecb454e9419a2a1d29b10fb19",
    ]

    @Test("The wire formats are the ones of this protocol version")
    func formats() throws {
        let alice = try identity(7), bob = try identity(0x11)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        func json(_ value: some Encodable) throws -> String { String(decoding: try encoder.encode(value), as: UTF8.self) }

        // Also in `p2p-nostr.test.mjs`. Swift's signatures are randomised on Apple platforms, so
        // the browser's are verified here instead of being compared.
        func withSignature<T: Codable>(_ value: T, _ signature: String) throws -> T {
            var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
            object["signatureHex"] = signature
            return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: object))
        }
        let card = try withSignature(
            SignedDirectoryCard(
                identity: alice, displayName: "Alice é", zoneName: "Zone", note: "n", accessMode: "public",
                services: ["LaserWriter", "AppleShare"], powDifficulty: 0, now: now
            ),
            "3c79895b4a176922446c7dab4ce270be2d26241ed565aad428708524848aad9052af687c7601d05584d45ad86e072713ec863e1be938958614f2208f71e6fe04"
        )
        #expect(card.verify(now: now))
        let request = try withSignature(
            SignedInboxMessage(
                kind: .trustRequest, identity: alice, recipientPeerID: bob.peerID, displayName: "Alice é", zoneName: "Zone",
                note: "a|b", inviteToken: "tok", viaDirectory: true, powDifficulty: 8, now: now
            ),
            "595efd3c947c576c564193d2817417960550b6998cb8ebe68163dc417aced78d5f32155ded1be13932d8c14d44abc814c36d31446b32c04255b8da9370908b06"
        )
        #expect(request.verify(recipientPeerID: bob.peerID, now: now))
        let notice = try withSignature(
            P2PVersionNotice(identity: alice, recipientPeerID: bob.peerID, now: now),
            "af54c5eeadc6fed65d1e7df544aaf6751ca3c6c1b77f30f761c102a46a99179cfa6dff6398fad96777b5afadfddd2b287857a4bd696194e8c79647ef8ae87703"
        )
        #expect(notice.verify(recipientPeerID: bob.peerID, now: now))

        // A box sealed by the browser fixes the key derivation and layout of sealing.
        let box = try #require(Data(base64Encoded: "fTX+lk4fPoJzNMz2Gkm7Zmrw2uvaXPFJsVy3eZ4LbEW38hZuxTRRD0vQDTd5BrRhsjOLFEoewCEwrlzTf+ECD8y1"))
        #expect(try bob.unseal(box) == Data("sealed".utf8))

        let route = P2PRouteAdvertisement(networkStart: 1, networkEnd: 2, distance: 3, zones: ["Z"])
        let pairKey = try alice.derivePairwiseKey(peerEncryptionPublicKey: bob.encryptionPublicKey)
        var samples = try [
            json(card), json(request), json(notice),
            json(PairwiseSignalMessage(
                kind: .offer, fromPeerID: alice.peerID, sessionNonce: "n", sdp: "s", candidate: "c", mid: "0", now: now
            )),
            pairKey.withUnsafeBytes { Data($0).p2pHexString },
            TrysteroTopics.directoryTopicHash,
            TrysteroTopics.inboxTag(for: alice.peerID),
            TrysteroTopics.pairwiseTopicHash(alice.peerID, bob.peerID),
        ]
        samples += [TrustInboxKind.trustRequest, .trustAccepted, .trustRevoked, .publicHello].map(\.rawValue)
        samples += [PairwiseSignalMessage.Kind.offer, .answer, .candidate, .iceRestart, .bye].map(\.rawValue)
        samples += try [
            P2PControlMessage.hello(peerID: "p", displayName: "d", zoneName: "z", virtualNetwork: 1, localNode: 2),
            .routesSync(routes: [route]), .routesDelta(added: [route], removedStarts: [4]),
            .serviceCapabilities(allowAppleShare: true, allowPrinting: false), .keepalive, .goodbye,
        ].map(json)
        let digest = Data(SHA256.hash(data: Data(samples.joined(separator: "\n").utf8))).p2pHexString
        #expect(Self.formatDigests[P2PProtocol.version] == digest)
    }

    @Test("The message names the side that has to update")
    func messages() {
        #expect(P2PVersionProblem(peerVersion: P2PProtocol.version) == nil)
        #expect(P2PVersionProblem(peerVersion: P2PProtocol.version - 1) == .peerIsOutdated)
        #expect(P2PVersionProblem(peerVersion: P2PProtocol.version + 1) == .thisSideIsOutdated)
        #expect(P2PVersionProblem.peerIsOutdated.message.contains("This peer"))
        #expect(P2PVersionProblem.thisSideIsOutdated.message.contains("Your AfterTalk"))
    }

    @Test("A notice is valid only for its recipient, for five minutes and unchanged")
    func noticeVerification() throws {
        let alice = try identity(1), bob = try identity(2)
        let notice = try P2PVersionNotice(identity: alice, recipientPeerID: bob.peerID, version: 9, now: now)
        #expect(notice.verify(recipientPeerID: bob.peerID, now: now))
        #expect(!notice.verify(recipientPeerID: alice.peerID, now: now))
        #expect(!notice.verify(recipientPeerID: bob.peerID, now: now + 301))
        #expect(!notice.verify(recipientPeerID: bob.peerID, now: now - 301))
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(notice)) as? [String: Any])
        for (field, value) in [("version", 8), ("timestamp", Int64.min)] as [(String, Any)] {
            let original = object[field]
            object[field] = value
            let changed = try JSONDecoder().decode(P2PVersionNotice.self, from: JSONSerialization.data(withJSONObject: object))
            #expect(!changed.verify(recipientPeerID: bob.peerID, now: now))
            object[field] = original
        }
    }

    @Test("Notices are limited per peer and in total, and older peers get none")
    func limiter() {
        var limiter = P2PVersionNoticeLimiter()
        let start = ContinuousClock.now, newer = P2PProtocol.version + 1
        func allows(_ peerID: String, _ version: Int, after seconds: Int) -> Bool {
            limiter.allows(peerID: peerID, peerVersion: version, now: start + .seconds(seconds))
        }
        #expect(!allows("a", P2PProtocol.firstVersionWithNotices - 1, after: 0))
        #expect(allows("a", newer, after: 0))
        #expect(!allows("a", newer, after: 9))
        #expect(allows("a", newer, after: 10))
        let granted = (0..<100).count { allows("p\($0)", newer, after: 11) }
        #expect(granted == P2PVersionNoticeLimiter.maxPerWindow - 2)
        #expect(allows("b", newer, after: 72))
    }

    // MARK: - Between two nodes

    /// A node and a signaling client that plays a peer on another version.
    private struct Setup {
        let node: P2PManager
        let host: NodeIdentity
        let peer: NodeIdentity
        let client: InMemorySignalingClient

        func sendInbox(_ payload: some Encodable) async throws {
            let sealed = try NodeIdentity.seal(
                plaintext: JSONEncoder().encode(payload), toRecipientEncryptionKey: host.encryptionPublicKey
            )
            try await client.publish(
                topicTag: TrysteroTopics.inboxTag(for: host.peerID), content: sealed.base64EncodedString(), ephemeral: true
            )
        }

        func publishCard(version: Int) async throws {
            let card = try SignedDirectoryCard(
                identity: peer, displayName: "Peer", zoneName: "Z", note: "", accessMode: "public", services: [],
                powDifficulty: 0, version: version
            )
            try await client.publish(
                topicTag: TrysteroTopics.directoryTopicHash,
                content: String(decoding: try JSONEncoder().encode(card), as: UTF8.self), ephemeral: true
            )
        }

        func state() async -> PeerConnectionState? { await node.snapshot().connectionStates[peer.peerID] }

        /// The next version notice sent to the peer.
        func nextNotice() async throws -> P2PVersionNotice? {
            for await event in client.events where event.topicTag == TrysteroTopics.inboxTag(for: peer.peerID) {
                let plaintext = try peer.unseal(try #require(Data(base64Encoded: event.content)))
                if let notice = try? JSONDecoder().decode(P2PVersionNotice.self, from: plaintext) { return notice }
            }
            return nil
        }
    }

    private func setUp(trusted: Bool = false) async throws -> Setup {
        let host = try identity(120), peer = try identity(121)
        let hub = InMemorySignalingHub()
        let store = TrustStore(storageURL: nil)
        if trusted {
            _ = store.recordIncomingRequest(
                peerID: peer.peerID, encryptionPublicKeyHex: peer.encryptionPublicKey.p2pHexString, displayName: "Peer",
                zoneName: "Z", note: "", inviteToken: nil, privacyPolicy: .directoryAndCodes
            )
            store.approveIncoming(peerID: peer.peerID)
        }
        let node = P2PManager(
            identity: host, trustStore: store,
            config: P2PNodeConfig(displayName: "Node", zoneName: "Z", powDifficulty: 0),
            signaling: await hub.makeClient(), enableSTUN: false
        )
        await node.start()
        let client = await hub.makeClient()
        await client.start()
        await client.subscribe(topicTag: TrysteroTopics.inboxTag(for: peer.peerID), since: nil)
        return Setup(node: node, host: host, peer: peer, client: client)
    }

    /// Only what every version keeps, with a `kind` this one does not know.
    private struct FutureMessage: Encodable {
        var version = P2PProtocol.version + 1
        var kind = "future"
        let fromPeerID: String
        let fromEncryptionPublicKeyHex: String
    }

    @Test("A listed peer on another version is shown, and connecting to it fails with the reason",
          arguments: [P2PProtocol.version - 1, P2PProtocol.version + 1])
    func directory(version: Int) async throws {
        let setup = try await setUp()
        try await setup.publishCard(version: version)
        #expect(await poll { await setup.node.snapshot().directoryPeers.first?.protocolVersion == version })
        let expected = try #require(P2PVersionProblem(peerVersion: version))
        do {
            try await setup.node.connectPublicGuest(peerID: setup.peer.peerID)
            Issue.record("connected")
        } catch P2PIdentityError.incompatibleVersion(let problem) {
            #expect(problem == expected)
        }
        await #expect(throws: P2PIdentityError.self) {
            try await setup.node.sendTrustRequest(peerReference: setup.peer.peerCode)
        }
        #expect(await setup.node.snapshot().outgoingRequests.isEmpty)
        // Once the peer has updated, it can be reached.
        try await setup.publishCard(version: P2PProtocol.version)
        #expect(await poll { await setup.node.snapshot().directoryPeers.first?.versionProblem == nil })
        try await setup.node.connectPublicGuest(peerID: setup.peer.peerID)
        await setup.node.stop()
    }

    @Test("A request in another version is answered with a notice")
    func answersOtherVersion() async throws {
        let setup = try await setUp()
        try await setup.sendInbox(FutureMessage(
            fromPeerID: setup.peer.peerID, fromEncryptionPublicKeyHex: setup.peer.encryptionPublicKey.p2pHexString
        ))
        let notice = try #require(try await setup.nextNotice())
        #expect(notice.version == P2PProtocol.version)
        #expect(notice.verify(recipientPeerID: setup.peer.peerID))
        // The request was not authenticated, so it says nothing about the peer.
        #expect(await setup.state() == nil)
        await setup.node.stop()
    }

    @Test("A notice ends the wait of whoever sent the request, each time it is sent")
    func reportsNotice() async throws {
        let setup = try await setUp()
        var events = setup.node.notifications.makeAsyncIterator()
        // Signatures must differ, so each notice has its own second.
        func notice(_ version: Int, age: Double) throws -> P2PVersionNotice {
            try P2PVersionNotice(
                identity: setup.peer, recipientPeerID: setup.host.peerID, version: version, now: Date(timeIntervalSinceNow: -age)
            )
        }
        func nextProblem() async -> P2PVersionProblem? {
            while let event = await events.next() {
                if case .peerIncompatible(setup.peer.peerID, _, let problem) = event { return problem }
            }
            return nil
        }
        // Nobody asked: a stranger's notice is ignored.
        try await setup.sendInbox(try notice(P2PProtocol.version + 1, age: 90))
        // It must have arrived before the first request is made, or it counts as an answer to it.
        #expect(await poll { await setup.node.handledSignals[setup.peer.peerID]?.count == 1 })
        let first = try notice(P2PProtocol.version + 1, age: 60)
        for sent in [first, try notice(P2PProtocol.version + 1, age: 30)] {
            try await setup.node.sendTrustRequest(peerReference: setup.peer.peerCode)
            try await setup.sendInbox(sent)
            #expect(await nextProblem() == .thisSideIsOutdated)
            #expect(await setup.state() == .incompatible(.thisSideIsOutdated))
        }
        // A relay repeating the first one does not end the next attempt; a new notice does.
        try await setup.node.sendTrustRequest(peerReference: setup.peer.peerCode)
        try await setup.sendInbox(first)
        try await setup.sendInbox(try notice(P2PProtocol.version - 1, age: 0))
        #expect(await nextProblem() == .peerIsOutdated)
        await setup.node.stop()
    }

    @Test("Trusted peers on different versions show as incompatible until one updates")
    func trustedPeer() async throws {
        let setup = try await setUp(trusted: true)
        let key = try setup.peer.derivePairwiseKey(peerEncryptionPublicKey: setup.host.encryptionPublicKey)
        let topic = TrysteroTopics.pairwiseTopicHash(setup.host.peerID, setup.peer.peerID)
        func offer(version: Int) async throws {
            let signal = PairwiseSignalMessage(
                kind: .bye, fromPeerID: setup.peer.peerID, sessionNonce: "n", version: version
            )
            try await setup.client.publish(topicTag: topic, content: signal.encrypt(with: key), ephemeral: true)
        }
        try await offer(version: P2PProtocol.version + 1)
        #expect(try await setup.nextNotice()?.version == P2PProtocol.version)
        #expect(await setup.state() == .incompatible(.thisSideIsOutdated))
        try await offer(version: P2PProtocol.version)
        #expect(await poll { await setup.state() != .incompatible(.thisSideIsOutdated) })
        await setup.node.stop()
    }

    @Test("A signal of a later version is recognised even if its other fields changed")
    func futureSignal() throws {
        let json = #"{"version":99,"kind":"new","fromPeerID":"AA","timestamp":1,"sdp":{"changed":true}}"#
        let signal = try JSONDecoder().decode(PairwiseSignalMessage.self, from: Data(json.utf8))
        #expect(signal.version == 99)
        let old = #"{"kind":"bye","fromPeerID":"aa","sessionNonce":"n","timestamp":1}"#
        #expect(try JSONDecoder().decode(PairwiseSignalMessage.self, from: Data(old.utf8)).version == 1)
    }

    @Test("A manual pairing code of another version, or an unreadable one, is refused")
    func pairingCode() throws {
        // base64url without padding, as `encodeSignalCode` in `p2p-bridge.mjs` writes it.
        func code(_ version: String) throws -> P2PManualPairingCode {
            let json = #"{"peerId":"aa","sdp":"v=0 ???>>>"\#(version)}"#
            let body = Data(json.utf8).base64EncodedString()
                .replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
            return try #require(P2PManualPairingCode("aftertalk-offer:" + body))
        }
        try code(#","version":\#(P2PProtocol.version)"#).checkVersion()
        func problem(_ version: String) throws -> P2PVersionProblem? {
            do {
                try code(version).checkVersion()
            } catch P2PIdentityError.incompatibleVersion(let problem) {
                return problem
            }
            return nil
        }
        #expect(try problem("") == .peerIsOutdated)
        #expect(try problem(#","version":\#(P2PProtocol.version + 1)"#) == .thisSideIsOutdated)
        for unreadable in ["aftertalk-offer:", "aftertalk-answer:e30", "aftertalk-offer:%%%"] {
            let code = try #require(P2PManualPairingCode(unreadable))
            #expect(throws: P2PIdentityError.self) { try code.checkVersion() }
        }
        #expect(P2PManualPairingCode("aft1qqqq") == nil)
    }

    @Test("An error about a damaged invite link does not repeat its one-time token")
    func inviteTokenStaysSecret() {
        for reference in ["aftertalk://peer/aft1damaged?invite=SECRET", "aftertalk://?invite=SECRET", "aft1x?invite=SECRET"] {
            let error = #expect(throws: P2PIdentityError.self) { try NodeIdentity.parsePeerReference(reference) }
            #expect(error.map { "\($0) \($0.localizedDescription)" }?.contains("SECRET") == false)
        }
    }
}
