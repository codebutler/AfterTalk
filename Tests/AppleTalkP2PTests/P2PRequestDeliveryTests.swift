// P2PRequestDeliveryTests.swift
// AppleTalkP2PTests
//
// Trust Requests that a relay refuses, answers that nobody asked for, and what a visited peer may use.

#if !os(WASI)

import AFPServer
import Foundation
import HybridCrypto
import NIOCore
import NIOPosix
import Synchronization
import Testing
@testable import AppleTalkP2P

/// Longest wait for something that normally takes milliseconds.
private let patience = Duration.seconds(30)

private func eventually(_ condition: () async -> Bool) async -> Bool {
    let end = ContinuousClock.now + patience
    while ContinuousClock.now < end {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}

/// A relay that is connected, but refuses stored events while `refuses` is set (NIP-01, `["OK", id, false, ...]`).
private final class ModeratedRelay: SignalingTransport, Sendable {
    let refuses = Mutex(false)
    private let client: InMemorySignalingClient

    init(_ hub: InMemorySignalingHub) { client = InMemorySignalingClient(hub: hub) }

    var events: AsyncStream<SignalingEvent> { client.events }
    func start() async { await client.start() }
    func stop() async { await client.stop() }
    func subscribe(topicTag: String, since: Int64?) async { await client.subscribe(topicTag: topicTag, since: since) }
    func unsubscribe(topicTag: String) async { await client.unsubscribe(topicTag: topicTag) }
    func connectedRelayCount() async -> Int { 1 }

    func publish(topicTag: String, content: String, ephemeral: Bool) async throws {
        if !ephemeral, refuses.withLock({ $0 }) { return }
        try await client.publish(topicTag: topicTag, content: content, ephemeral: ephemeral)
    }

    func publishConfirmed(topicTag: String, content: String) async throws -> Bool {
        if refuses.withLock({ $0 }) { return false }
        try await client.publish(topicTag: topicTag, content: content, ephemeral: false)
        return true
    }

    func publishReplacing(topicTag: String, content: String, nostrSecret: Data) async throws {
        try await client.publishReplacing(topicTag: topicTag, content: content, nostrSecret: nostrSecret)
    }
}

@Suite("P2P: requests, answers and visits", .timeLimit(.minutes(2)))
struct P2PRequestDeliveryTests {
    private let hub = InMemorySignalingHub()
    private let network = InMemoryPeerNetwork()

    private func node(
        _ identity: NodeIdentity, _ store: TrustStore, _ relay: ModeratedRelay, _ visibility: PeerVisibility = .unlisted
    ) -> P2PManager {
        P2PManager(
            identity: identity, trustStore: store,
            config: P2PNodeConfig(
                displayName: "Node", zoneName: "Zone", visibility: visibility, powDifficulty: 4,
                autoLANBridge: P2PAutoLANBridgeConfig(enabled: false)
            ),
            signaling: relay, inMemoryPeerNetwork: network, enableSTUN: false
        )
    }

    @Test("A Trust Request that the relay refuses still waits, and is sent again")
    func refusedRequest() async throws {
        let anna = try NodeIdentity(), ben = try NodeIdentity()
        let annasStore = TrustStore(storageURL: nil), bensStore = TrustStore(storageURL: nil)
        annasStore.rememberKeys(ben.keys.publicKeys)
        let relay = ModeratedRelay(hub)
        let annasNode = node(anna, annasStore, relay), bensNode = node(ben, bensStore, ModeratedRelay(hub))
        await annasNode.start()
        await bensNode.start()
        await annasNode.setNoticeRetryDelay(.zero)

        relay.refuses.withLock { $0 = true }
        _ = try await annasNode.sendTrustRequest(peerReference: ben.peerCode)
        #expect(annasStore.outgoingRequests.map(\.sentAt) == [nil])
        #expect(bensStore.incomingRequests.isEmpty)

        relay.refuses.withLock { $0 = false }
        await annasNode.sendWaitingRequests()
        #expect(annasStore.outgoingRequests.first?.sentAt != nil)
        #expect(await eventually { !bensStore.incomingRequests.isEmpty })
        await annasNode.stop()
        await bensNode.stop()
    }

    @Test("A late answer about a replaced request does not count for the new one")
    func replacedRequest() {
        let store = TrustStore(storageURL: nil), peer = "b0b"
        let first = store.recordOutgoingRequest(peerID: peer, displayName: "Bob", note: "Hi")
        store.cancelOutgoingRequest(peerID: peer)
        let second = store.recordOutgoingRequest(peerID: peer, displayName: "Bob", note: "Hello")
        store.markRequestSent(peerID: peer, attempt: first.attempt)
        #expect(store.outgoingRequests.first?.sentAt == nil)
        store.markRequestSent(peerID: peer, attempt: second.attempt)
        #expect(store.outgoingRequests.first?.sentAt != nil)
    }

    @Test("Connecting with a copied code is not a request for trust")
    func visitWithCode() {
        let store = TrustStore(storageURL: nil), peer = "b0b"
        _ = store.recordOutgoingRequest(peerID: peer, displayName: "Bob", isForVisit: true)
        #expect(store.markOutgoingAccepted(peerID: peer, displayName: "Bob", zoneName: "") == nil)
        let outcome = store.recordIncomingRequest(
            peerID: peer, displayName: "Bob", zoneName: "", note: "", inviteToken: nil, privacyPolicy: .directoryAndCodes
        )
        guard case .queued = outcome else { Issue.record("\(outcome)"); return }
        #expect(!store.isTrusted(peer))
    }

    @Test("An approval that nobody asked for does not undo Disconnect, and one that answers a request does")
    func unaskedApproval() async throws {
        let anna = try NodeIdentity(), ben = try NodeIdentity()
        let annasStore = TrustStore(storageURL: nil), bensStore = TrustStore(storageURL: nil)
        for (store, peer) in [(annasStore, ben), (bensStore, anna)] {
            store.rememberKeys(peer.keys.publicKeys)
            _ = store.recordOutgoingRequest(peerID: peer.peerID, displayName: "Peer")
            _ = store.markOutgoingAccepted(peerID: peer.peerID, displayName: "Peer", zoneName: "")
        }
        let annasNode = node(anna, annasStore, ModeratedRelay(hub)), bensNode = node(ben, bensStore, ModeratedRelay(hub))
        await annasNode.start()
        await bensNode.start()
        func isConnected() async -> Bool { await annasNode.snapshot().connectionStates[ben.peerID]?.isConnected == true }
        #expect(await eventually { await isConnected() })
        await annasNode.disconnectPeer(peerID: ben.peerID)
        #expect(await eventually { await !isConnected() })
        // Ben may still be sending his first offer. Anna answers it with a goodbye, and ending his link would end
        // the one that she opens below too: in-memory links of two nodes share one pair and one session nonce.
        await bensNode.stop()

        func approval() -> IncomingTrustMessage {
            IncomingTrustMessage(
                kind: .trustAccepted, fromPeerID: ben.peerID,
                displayName: "Peer", zoneName: "", note: "", inviteToken: nil, viaDirectory: false
            )
        }
        await annasNode.handleTrustMessage(approval())
        #expect(await annasNode.disconnectedPeers == [ben.peerID])
        #expect(await !isConnected())

        _ = annasStore.recordOutgoingRequest(peerID: ben.peerID, displayName: "Peer")
        await annasNode.handleTrustMessage(approval())
        #expect(await annasNode.disconnectedPeers.isEmpty)
        #expect(await eventually { await isConnected() })
        await annasNode.stop()
    }

    @Test("A Public peer that the user visits is a guest here only while this computer is Public too")
    func visitedPeer() async throws {
        let host = try NodeIdentity()
        let visitor = node(try NodeIdentity(), TrustStore(storageURL: nil), ModeratedRelay(hub))
        let access = visitor.makeAFPAccessResolver { _ in ("Games", .publicReadOnly, false) }
        func level() -> AFPShareAccessLevel? { access(1, .p2pPublicGuest(peerID: host.peerID, displayName: "Host"), nil, false) }
        #expect(level() == .hidden)
        await visitor.setVisibility(.publicOpen)
        #expect(level() == .readOnly)
        await visitor.setVisibility(.discoverable)
        #expect(level() == .hidden)
    }

    /// RFC 9110 §7.2: the Host header has the port unless it is the scheme's own, and brackets around an IPv6 address.
    @Test("A relay gets the host and port of its address", arguments: ["127.0.0.1", "[::1]"])
    func relayHostHeader(host: String) async throws {
        let (requests, continuation) = AsyncStream.makeStream(of: String.self)
        let server = ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(RequestRecorder(continuation: continuation))
                }
            }
        let address = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        // Some computers that run tests, such as containers, have no IPv6.
        guard let listener = try? await server.bind(host: address, port: 0).get() else {
            #expect(host == "[::1]")
            return
        }
        let port = try #require(listener.localAddress?.port)
        let pool = NostrRelayPool(relayURLs: ["ws://\(host):\(port)/"])
        await pool.start()
        var iterator = requests.makeAsyncIterator()
        let request = await iterator.next() ?? ""
        #expect(request.contains("Host: \(host):\(port)\r\n"), "\(request)")
        await pool.stop()
        try await listener.close()
    }
}

private final class RequestRecorder: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    let continuation: AsyncStream<String>.Continuation

    init(continuation: AsyncStream<String>.Continuation) { self.continuation = continuation }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        continuation.yield(String(buffer: unwrapInboundIn(data)))
    }
}

extension P2PManager {
    fileprivate func setNoticeRetryDelay(_ delay: Duration) { noticeRetryDelay = delay }
}

#endif
