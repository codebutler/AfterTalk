import Crypto
import Foundation
import HybridCrypto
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
        4: "012fc261a7e7d8449a2d261346ff3b482d5d5336d097993b87bad5eff72e7747",
    ]

    @Test("The wire formats are the ones of this protocol version")
    func formats() throws {
        let alice = try identity(7), bob = try identity(0x11)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        func json(_ value: some Encodable) throws -> String { String(decoding: try encoder.encode(value), as: UTF8.self) }

        // The layout of signed and sealed messages is fixed by the vectors in HybridCryptoTests, and
        // the same payloads are in `p2p-nostr.test.mjs`.
        let route = P2PRouteAdvertisement(networkStart: 1, networkEnd: 2, distance: 3, zones: ["Z"])
        var samples = try [
            json(DirectoryCard(
                displayName: "Alice é", zoneName: "Zone", note: "n", accessMode: "public",
                services: ["LaserWriter", "AppleShare"], now: now
            )),
            json(InboxMessage(
                kind: TrustInboxKind.trustRequest.rawValue, displayName: "Alice é", zoneName: "Zone", note: "a|b",
                inviteToken: "tok", viaDirectory: true, now: now
            )),
            json(InboxMessage(kind: InboxMessage.versionNotice, now: now)),
            json(PairwiseSignal(
                kind: .offer, sessionNonce: "n", sdp: "s", keyExchange: Data([1, 2, 3]), offerHash: Data([4]), now: now
            )),
            P2PMessageLabel.directory, P2PMessageLabel.inbox, P2PMessageLabel.signal,
            TrysteroTopics.directoryTopicHash,
            TrysteroTopics.inboxTag(for: alice.peerID),
            TrysteroTopics.keyCardTag(for: alice.peerID),
            TrysteroTopics.pairwiseTopicHash(alice.peerID, bob.peerID),
            alice.peerCode,
            P2PKeyAgreement.secrets(
                sharedSecret: SymmetricKey(data: Data(count: 32)), offerHash: Data(repeating: 1, count: 32),
                answerHash: Data(repeating: 2, count: 32)
            ).key(channel: "ddp", sender: .initiator).withUnsafeBytes { Data($0).p2pHexString },
        ]
        samples += [TrustInboxKind.trustRequest, .trustAccepted, .trustRevoked, .publicHello].map(\.rawValue)
        samples += [PairwiseSignal.Kind.offer, .answer, .bye].map(\.rawValue)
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
        let content = try InboxMessage(kind: InboxMessage.versionNotice, version: 9, now: now)
            .content(from: alice, to: bob.keys.publicKeys)
        #expect(InboxMessage.open(content, recipient: bob, minPowDifficulty: 30, now: now)?.message.version == 9)
        #expect(InboxMessage.open(content, recipient: alice, now: now) == nil)
        #expect(InboxMessage.open(content, recipient: bob, now: now + 301) == nil)
        #expect(InboxMessage.open(content, recipient: bob, now: now - 301) == nil)
    }

    @Test("Notices are limited per peer and in total")
    func limiter() {
        var limiter = P2PVersionNoticeLimiter()
        let start = ContinuousClock.now, newer = P2PProtocol.version + 1
        func allows(_ peerID: String, _ version: Int, after seconds: Int) -> Bool {
            limiter.allows(peerID: peerID, peerVersion: version, now: start + .seconds(seconds))
        }
        #expect(!allows("a", P2PProtocol.version, after: 0))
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

        func inboxContent(_ payload: some Encodable) throws -> String {
            let hostKeys = host.keys.publicKeys
            let frame = try SignedMessage.sign(
                JSONEncoder().encode(payload), label: P2PMessageLabel.inbox, sender: peer.keys, recipientID: hostKeys.id,
                includesKeys: true
            ).frame
            return try SealedMessage.seal(frame, label: P2PMessageLabel.inbox, to: hostKeys).base64EncodedString()
        }

        func sendInbox(_ payload: some Encodable) async throws { try await deliver(inboxContent(payload)) }

        func deliver(_ content: String) async throws {
            try await client.publish(
                topicTag: TrysteroTopics.inboxTag(for: host.peerID), content: content, ephemeral: true
            )
        }

        func publishCard(version: Int) async throws {
            let card = DirectoryCard(
                displayName: "Peer", zoneName: "Z", note: "", accessMode: "public", services: [], version: version
            )
            try await client.publish(
                topicTag: TrysteroTopics.directoryTopicHash, content: card.content(signedBy: peer, powDifficulty: 0),
                ephemeral: true
            )
        }

        func state() async -> PeerConnectionState? { await node.snapshot().connectionStates[peer.peerID] }

        /// The next version notice sent to the peer.
        func nextNotice() async -> InboxMessage? {
            for await event in client.events where event.topicTag == TrysteroTopics.inboxTag(for: peer.peerID) {
                guard let (message, sender, _) = InboxMessage.open(event.content, recipient: peer),
                      message.kind == InboxMessage.versionNotice else { continue }
                #expect(sender.peerID == host.peerID)
                return message
            }
            return nil
        }
    }

    private func setUp(trusted: Bool = false) async throws -> Setup {
        let host = try identity(120), peer = try identity(121)
        let hub = InMemorySignalingHub()
        let store = TrustStore(storageURL: nil)
        if trusted {
            store.rememberKeys(peer.keys.publicKeys)
            _ = store.recordIncomingRequest(
                peerID: peer.peerID, displayName: "Peer",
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
        var timestamp = Int64(Date().timeIntervalSince1970)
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

    @Test("A card or message with an impossible version number is ignored", arguments: [0, 65536, 1 << 40])
    func impossibleVersion(version: Int) throws {
        let (sender, recipient) = (try identity(1), try identity(2))
        func card(_ version: Int) throws -> String {
            try DirectoryCard(displayName: "P", zoneName: "Z", note: "", accessMode: "public", services: [], version: version)
                .content(signedBy: sender, powDifficulty: 0)
        }
        func isMessageRead(_ version: Int) throws -> Bool {
            let content = try InboxMessage(kind: InboxMessage.versionNotice, version: version)
                .content(from: sender, to: recipient.keys.publicKeys)
            return InboxMessage.open(content, recipient: recipient) != nil
        }
        #expect(DirectoryCard.open(try card(version)) == nil)
        #expect(DirectoryCard.open(try card(65535)) != nil)
        #expect(try !isMessageRead(version))
        #expect(try isMessageRead(65535))
    }

    @Test("A request in another version is answered with a notice")
    func answersOtherVersion() async throws {
        let setup = try await setUp()
        try await setup.sendInbox(FutureMessage())
        let notice = try #require(await setup.nextNotice())
        #expect(notice.version == P2PProtocol.version)
        // Nobody here wants anything from this peer, so its version is not worth showing.
        #expect(await setup.state() == nil)
        await setup.node.stop()
    }

    @Test("A notice ends the wait of whoever sent the request, each time it is sent")
    func reportsNotice() async throws {
        let setup = try await setUp()
        var events = setup.node.notifications.makeAsyncIterator()
        // Each notice has its own second, so that no two are the same message.
        func notice(_ version: Int, age: Double) -> InboxMessage {
            InboxMessage(kind: InboxMessage.versionNotice, version: version, now: Date(timeIntervalSinceNow: -age))
        }
        func nextProblem() async -> P2PVersionProblem? {
            while let event = await events.next() {
                if case .peerIncompatible(setup.peer.peerID, _, let problem) = event { return problem }
            }
            return nil
        }
        // Nobody asked: a stranger's notice is ignored.
        try await setup.sendInbox(notice(P2PProtocol.version + 1, age: 90))
        // It must have arrived before the first request is made, or it counts as an answer to it.
        #expect(await poll { await setup.node.handledSignals[setup.peer.peerID]?.count == 1 })
        let first = try setup.inboxContent(notice(P2PProtocol.version + 1, age: 60))
        for sent in [first, try setup.inboxContent(notice(P2PProtocol.version + 1, age: 30))] {
            try await setup.node.sendTrustRequest(peerReference: setup.peer.peerCode)
            try await setup.deliver(sent)
            #expect(await nextProblem() == .thisSideIsOutdated)
            #expect(await setup.state() == .incompatible(.thisSideIsOutdated))
        }
        // A relay repeating the first one does not end the next attempt; a new notice does.
        try await setup.node.sendTrustRequest(peerReference: setup.peer.peerCode)
        try await setup.deliver(first)
        try await setup.sendInbox(notice(P2PProtocol.version - 1, age: 0))
        #expect(await nextProblem() == .peerIsOutdated)
        await setup.node.stop()
    }

    @Test("Trusted peers on different versions show as incompatible until one updates")
    func trustedPeer() async throws {
        let setup = try await setUp(trusted: true)
        let topic = TrysteroTopics.pairwiseTopicHash(setup.host.peerID, setup.peer.peerID)
        func offer(version: Int) async throws {
            let hostKeys = setup.host.keys.publicKeys
            let signal = try PairwiseSignal(kind: .bye, sessionNonce: "n", version: version).signed(by: setup.peer, to: hostKeys)
            try await setup.client.publish(topicTag: topic, content: signal.content(to: hostKeys), ephemeral: true)
        }
        try await offer(version: P2PProtocol.version + 1)
        #expect(await setup.nextNotice()?.version == P2PProtocol.version)
        #expect(await setup.state() == .incompatible(.thisSideIsOutdated))
        try await offer(version: P2PProtocol.version)
        #expect(await poll { await setup.state() != .incompatible(.thisSideIsOutdated) })
        await setup.node.stop()
    }

    @Test("A signal of a later version is recognised even if its other fields changed")
    func futureSignal() throws {
        let json = #"{"version":99,"kind":"new","timestamp":1,"sdp":{"changed":true}}"#
        #expect(try JSONDecoder().decode(PairwiseSignal.self, from: Data(json.utf8)).version == 99)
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
        let current = #","version":\#(P2PProtocol.version)"#
        try code(current + #","message":"AQID""#).checkVersion()
        for incomplete in ["", #","message":"""#, #","message":"%""#] {
            #expect(throws: P2PIdentityError.self) { try code(current + incomplete).checkVersion() }
        }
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
