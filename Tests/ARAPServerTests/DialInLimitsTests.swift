// DialInLimitsTests.swift
// ARAPServerTests
//
// Regression tests for link timers, flow control, login limits and guest access of the
// Dial-In server. All peers are in-process.

import Foundation
import Synchronization
import Testing
import TestSupport
import AppleTalkCore
import AppleTalkRouter
import MacIPGateway
import Utilities
#if !os(WASI)
import NIOCore
import NIOPosix
#endif
@testable import ARAPServer

@Suite("Dial-In Limits")
struct DialInLimitsTests {

    // MARK: - Modem

    @Test("AT parameters of any length are clamped", arguments: [
        "ATS7=99999999999999999999999999\r", "ATX99999999999999999999999999\r", "AT%A2=99999999999999999999999999\r",
    ])
    func hugeModemParameter(command: String) {
        var modem = ATModemResponder(mode: .nullModemEmulator, advertisedBaudRate: 57_600)
        _ = modem.feed(Data(command.utf8))
        #expect(String(decoding: modem.feed(Data("AT\r".utf8)).bytesToSend, as: UTF8.self).contains("OK"))
    }

    // MARK: - MNP4

    /// An established link with 64-byte frames and a window of `window`.
    private func establishedLink(window: UInt8) -> MNP4LinkStateMachine {
        var parameters = MNP4LinkParameters.arapDefault
        parameters.maxInfoLength = 64
        parameters.windowSize = window
        var link = MNP4LinkStateMachine(localParameters: parameters)
        _ = link.handleIncoming(.linkRequest(parameters))
        _ = link.handleIncoming(.linkAcknowledgement(receiveSequence: 0, receiveCredit: window))
        return link
    }

    @Test("Frames beyond the peer's credit wait for an acknowledgement")
    func creditWindow() {
        var link = establishedLink(window: 4)
        #expect(link.enqueueUserData(Data(count: 64 * 6)).count == 4)
        #expect(link.unacknowledgedCount == 4)

        #expect(link.handleIncoming(.linkAcknowledgement(receiveSequence: 1, receiveCredit: 4)).framesToSend.count == 1)
        // A peer that closes its window gets nothing until it opens it again.
        #expect(link.handleIncoming(.linkAcknowledgement(receiveSequence: 5, receiveCredit: 0)).framesToSend.isEmpty)
        #expect(link.handleIncoming(.linkAcknowledgement(receiveSequence: 5, receiveCredit: 1)).framesToSend.count == 1)

        #expect(link.canQueue(1_000))
        _ = link.enqueueUserData(Data(count: 65_000))
        #expect(!link.canQueue(1_000))
        // Control messages have some room of their own, but not without end.
        #expect(link.canQueue(1_000, isControl: true))
        _ = link.enqueueUserData(Data(count: 66_000))
        #expect(!link.canQueue(1_000, isControl: true))
    }

    @Test("An N(R) outside the outstanding range acknowledges nothing")
    func strayAcknowledgement() {
        var link = establishedLink(window: 4)
        _ = link.enqueueUserData(Data(count: 64 * 3))
        for stray: UInt8 in [0, 4, 100, 200] {
            _ = link.handleIncoming(.linkAcknowledgement(receiveSequence: stray, receiveCredit: 4))
            #expect(link.unacknowledgedCount == 3)
        }
    }

    @Test("T401 is 2, 3 or 4 seconds by line speed", arguments: [
        (UInt32(57_600), 2_000), (38_400, 2_000), (28_800, 3_000), (19_200, 3_000), (9_600, 4_000),
    ])
    func retransmitInterval(speed: UInt32, milliseconds: Int) {
        #expect(MNP4Constants.ltRetransmitInterval(bitsPerSecond: speed) == milliseconds)
    }

    @Test("T401 retransmits all frames and gives up with LD reason 4 after 32 retries")
    func retransmission() {
        var link = establishedLink(window: 4)
        _ = link.enqueueUserData(Data(count: 128))
        #expect(link.advanceTimers(milliseconds: 1_900, bitsPerSecond: 57_600).framesToSend.isEmpty)
        #expect(link.advanceTimers(milliseconds: 200, bitsPerSecond: 57_600).framesToSend.count == 2)

        // Progress restarts the retry count.
        _ = link.handleIncoming(.linkAcknowledgement(receiveSequence: 1, receiveCredit: 4))
        for _ in 0..<32 {
            #expect(link.advanceTimers(milliseconds: 2_100, bitsPerSecond: 57_600).framesToSend.count == 1)
        }
        let last = link.advanceTimers(milliseconds: 2_100, bitsPerSecond: 57_600)
        #expect(last.disconnectedReason == MNP4DisconnectReason.retryLimitExceeded.rawValue)
        #expect(link.state == .disconnected)
    }

    @Test("T403 ends a silent link with LD reason 5 after 180 seconds")
    func inactivity() {
        var link = establishedLink(window: 4)
        #expect(link.advanceTimers(milliseconds: 179_000, bitsPerSecond: 57_600).disconnectedReason == nil)
        _ = link.handleIncoming(.linkAcknowledgement(receiveSequence: 0, receiveCredit: 4))
        #expect(link.advanceTimers(milliseconds: 179_000, bitsPerSecond: 57_600).disconnectedReason == nil)
        let step = link.advanceTimers(milliseconds: 1_000, bitsPerSecond: 57_600)
        #expect(step.disconnectedReason == MNP4DisconnectReason.inactivityTimeout.rawValue)
        #expect(step.framesToSend.count == 1)
    }

    // MARK: - Byte streams

    @Test("DialInByteQueue keeps every byte and pauses the producer above its mark")
    func byteQueue() async {
        await confirmation("drained once") { drained in
            let queue = DialInByteQueue(highWaterBytes: 10) { drained() }
            #expect(queue.offer(Data(0..<8)))
            #expect(!queue.offer(Data(8..<16)))
            #expect(!queue.offer(Data(16..<24)))
            queue.finish()
            var received = Data()
            for await chunk in queue.stream() {
                received.append(chunk)
            }
            #expect(received == Data(0..<24))
        }
    }

    @Test("DialInByteQueue.send waits for the reader")
    func byteQueueSend() async {
        let queue = DialInByteQueue(highWaterBytes: 10)
        let sender = Task {
            for _ in 0..<100 { await queue.send(Data(count: 8)) }
            queue.finish()
        }
        var total = 0
        for await chunk in queue.stream() {
            total += chunk.count
        }
        await sender.value
        #expect(total == 800)
    }

    /// A line whose peer never reads: writes block until the stream is closed.
    private actor StalledStream: SerialByteStream {
        nonisolated let deviceDescription = "stalled"
        private var writers: [CheckedContinuation<Void, Never>] = []
        private var isClosed = false

        func open() async throws {}
        func write(_ data: Data) async throws {
            guard !isClosed else { return }
            await withCheckedContinuation { writers.append($0) }
        }
        func incomingBytes() async -> AsyncStream<Data> { AsyncStream { _ in } }
        func close() async {
            isClosed = true
            writers.forEach { $0.resume() }
            writers = []
        }
    }

    @Test("Stopping a session does not wait for a peer that stopped reading", .timeLimit(.minutes(1)))
    func stopWithStalledPeer() async throws {
        let start = ContinuousClock.now
        await StalledStream().close(afterWriting: Data([1]))
        #expect(ContinuousClock.now - start < .seconds(20))
    }

    /// A line that finishes each write only when told to, or after five seconds, so that a
    /// session that waits for its writes fails the test instead of hanging it.
    private actor GatedStream: SerialByteStream {
        nonisolated let deviceDescription = "gated"
        private(set) var writes: [Data] = []
        private var writers: [CheckedContinuation<Void, Never>] = []
        private var isOpen = false

        func open() async throws {}
        func write(_ data: Data) async throws {
            writes.append(data)
            guard !isOpen else { return }
            Task {
                try? await Task.sleep(for: .seconds(5))
                openGate()
            }
            await withCheckedContinuation { writers.append($0) }
        }
        func incomingBytes() async -> AsyncStream<Data> { AsyncStream { _ in } }
        /// Finish the blocked writes and let later ones through.
        func openGate() {
            isOpen = true
            writers.forEach { $0.resume() }
            writers = []
        }
        func close() async { openGate() }
    }

    @Test("ARAPSession has one write at a time and keeps the order of later sends", .timeLimit(.minutes(1)))
    func orderedWriter() async throws {
        let stream = GatedStream()
        let session = ARAPSession(stream: stream, configuration: ARAPSessionConfiguration(modemMode: .directRawMNP4))
        let first = Task { try await session.sendRawBytes(Data([0])) }
        while await stream.writes.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        // With a write in progress these return at once and leave their bytes to its sender.
        for byte: UInt8 in 1...5 { try await session.sendRawBytes(Data([byte])) }
        #expect(await stream.writes == [Data([0])])
        await stream.openGate()
        try await first.value
        #expect(await stream.writes == [Data([0]), Data([1, 2, 3, 4, 5])])
        await session.stop()
    }

    @Test("ARAPSession disconnects a peer that stopped reading once its queue is full", .timeLimit(.minutes(1)))
    func fullOutbox() async throws {
        let stream = GatedStream()
        let session = ARAPSession(stream: stream, configuration: ARAPSessionConfiguration(modemMode: .directRawMNP4))
        let first = Task { try? await session.sendRawBytes(Data([0])) }
        while await stream.writes.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        try await session.sendRawBytes(Data(count: ARAPSession.maxOutboxBytes))
        #expect(await session.snapshot().phase != .disconnected)
        try await session.sendRawBytes(Data([1]))
        #expect(await session.snapshot().phase == .disconnected)
        await first.value
    }

    // MARK: - Authentication

    @Test("Guests are allowed by default only without accounts, and the listener is local by default")
    func safeDefaults() throws {
        let user = ARAPUserAccount(username: "alice", password: "pw")
        #expect(ARAPAuthPolicy().allowGuest)
        #expect(!ARAPAuthPolicy(users: [user]).allowGuest)
        #expect(ARAPAuthPolicy(allowGuest: true, users: [user]).allowGuest)
        #expect(ARAPServerConfiguration().tcpBindHost == "127.0.0.1")
        let built = try ARAPServerConfiguration.build(enableTCP: true, users: [user])
        #expect(built.tcpBindHost == "127.0.0.1")
        #expect(!built.authPolicy.allowGuest)
    }

    @Test("PPP without authentication requires guest access")
    func noAuthenticationNeedsGuest() async throws {
        #expect(throws: ARAPServerError.guestAccessRequired) {
            try ARAPServerConfiguration.build(enableTCP: true, allowGuest: false, pppAuthMode: .none)
        }
        let server = ARAPServer(configuration: ARAPServerConfiguration(
            tcpPort: 0, authPolicy: ARAPAuthPolicy(allowGuest: false), pppAuthMode: .none
        ))
        await #expect(throws: ARAPServerError.guestAccessRequired) { try await server.start() }
    }

    /// Start a PPP session and return the authentication protocol of its first LCP request.
    private func proposedAuthentication(
        policy: ARAPAuthPolicy,
        mode: PPPAuthMode
    ) async throws -> LCPAuthProtocol? {
        let (serverEnd, clientEnd) = VirtualSerialEndpoint.makePair(label: "ppp-auth")
        let session = PPPSession(
            stream: serverEnd,
            configuration: PPPSessionConfiguration(authPolicy: policy, authMode: mode, modemMode: .directRawMNP4),
            networkBridge: MockPPPNetworkBridge()
        )
        let peer = TestPPPClientPeer(endpoint: clientEnd)
        try await peer.open()
        try await session.start()
        try await peer.beginCall()
        let frame = try #require(await peer.nextFrame())
        let request = try #require(PPPControlPacket.decode(frame.information))
        let options = try #require(PPPConfigOption.decodeList(request.data))
        await session.stop(sendTerminate: false)
        return options.first { $0.type == LCPOptionType.authenticationProtocol.rawValue }
            .flatMap { LCPAuthProtocol.decode(value: $0.value) }
    }

    @Test("Automatic PPP authentication asks for a login once accounts exist")
    func automaticAuthentication() async throws {
        let user = ARAPUserAccount(username: "alice", password: "pw")
        #expect(try await proposedAuthentication(policy: ARAPAuthPolicy(), mode: .auto) == nil)
        #expect(try await proposedAuthentication(policy: ARAPAuthPolicy(allowGuest: true, users: [user]), mode: .auto) == .chapMD5)
        #expect(try await proposedAuthentication(policy: ARAPAuthPolicy(users: [user]), mode: .none) == .chapMD5)
    }

    /// Dials in over PPP with PAP and returns whether the login was accepted.
    private func logIn(password: String, throttle: LoginThrottle, caller: String) async throws -> Bool {
        let (serverEnd, clientEnd) = VirtualSerialEndpoint.makePair(label: caller)
        let session = PPPSession(
            stream: serverEnd,
            configuration: PPPSessionConfiguration(
                authPolicy: ARAPAuthPolicy(users: [ARAPUserAccount(username: "alice", password: "pw")]),
                authMode: .pap, modemMode: .directRawMNP4
            ),
            networkBridge: MockPPPNetworkBridge(),
            loginThrottle: throttle
        )
        let peer = TestPPPClientPeer(endpoint: clientEnd)
        try await peer.open()
        try await session.start()
        try await peer.sendFrame(
            protocolID: PPPProtocol.lcp,
            information: PPPControlPacket(code: .configureRequest, identifier: 1, data: Data()).encode()
        )
        while let frame = await peer.nextFrame() {
            if frame.protocolID == PPPProtocol.pap, let answer = PAPPacket.decode(frame.information) {
                await session.stop(sendTerminate: false)
                if case .authenticateAck = answer { return true }
                return false
            }
            guard let packet = PPPControlPacket.decode(frame.information), packet.code == .configureRequest else { continue }
            try await peer.sendFrame(
                protocolID: PPPProtocol.lcp,
                information: PPPControlPacket(code: .configureAck, identifier: packet.identifier, data: packet.data).encode()
            )
            try await peer.sendFrame(
                protocolID: PPPProtocol.pap,
                information: PAPPacket.authenticateRequest(identifier: 1, peerID: "alice", password: password).encode()
            )
        }
        return false
    }

    @Test("Many other clients do not end the lockout of one")
    func throttleCapacity() {
        let throttle = LoginThrottle()
        for _ in 0..<LoginThrottle.maxFailuresPerClient { throttle.failed("locked") }
        for number in 0..<LoginThrottle.maxClients + 100 { throttle.failed("client \(number)") }
        #expect(throttle.isLockedOut("locked"))
    }

    @Test("A caller that keeps guessing passwords is locked out over new connections, others are not", .timeLimit(.minutes(1)))
    func loginThrottle() async throws {
        let throttle = LoginThrottle()
        #expect(try await logIn(password: "pw", throttle: throttle, caller: "a"))
        for _ in 0..<LoginThrottle.maxFailuresPerClient {
            #expect(try await !logIn(password: "guess", throttle: throttle, caller: "a"))
        }
        #expect(try await !logIn(password: "pw", throttle: throttle, caller: "a"))
        #expect(try await logIn(password: "pw", throttle: throttle, caller: "b"))
    }

    // MARK: - PPP keepalive

    @Test("A PPP caller is disconnected when the time limit is reached", .timeLimit(.minutes(1)))
    func pppTimeLimit() async throws {
        let echoes = try await runPPPCaller(echoInterval: 30_000, timeLimit: 1)
        #expect(echoes == 0)
    }

    @Test("The time limit counts from the moment the caller is connected", .timeLimit(.minutes(1)))
    func pppTimeLimitStart() async throws {
        let connected = Mutex<ContinuousClock.Instant?>(nil)
        _ = try await runPPPCaller(echoInterval: 30_000, timeLimit: 2, wait: .milliseconds(2_500), onConnected: { _ in
            connected.withLock { $0 = .now }
        })
        let start = try #require(connected.withLock { $0 })
        #expect(ContinuousClock.now - start >= .milliseconds(1_500))
    }

    @Test("Packets are split to the size a PPP caller asked for", .timeLimit(.minutes(1)))
    func pppPacketSize() async throws {
        let sizes = Mutex<[Int]>([])
        let packet = IPv4Packet(
            identification: 9, ttl: 64, protocolNumber: 17, source: IPv4Address(10, 0, 0, 1),
            destination: IPv4Address(10, 0, 0, 2), payload: Data(count: 1_300)
        )
        _ = try await runPPPCaller(echoInterval: 30_000, timeLimit: 1, mru: 576, onIPv4: { data in
            sizes.withLock { $0.append(data.count) }
        }) { session in
            await session.sendOutboundIPv4(packet.serialize())
        }
        let received = sizes.withLock { $0 }
        #expect(received.count == 3)
        #expect(received.allSatisfy { $0 <= 576 })
        #expect(received.reduce(0) { $0 + $1 - 20 } == 1_300)
    }

    @Test("A silent PPP caller is probed with Echo-Request and disconnected", .timeLimit(.minutes(1)))
    func pppKeepalive() async throws {
        #expect(try await runPPPCaller(echoInterval: 100) == 4)
    }

    /// Connects a caller that stops answering once it is active, and returns how many Echo-Requests it got before
    /// it was disconnected.
    private func runPPPCaller(
        echoInterval: Int, timeLimit: UInt32 = 0, mru: UInt16? = nil, wait: Duration = .zero,
        onIPv4: (Data) -> Void = { _ in }, onConnected: (PPPSession) async -> Void = { _ in }
    ) async throws -> Int {
        let (serverEnd, clientEnd) = VirtualSerialEndpoint.makePair(label: "ppp-echo")
        let bridge = MockPPPNetworkBridge()
        let session = PPPSession(
            stream: serverEnd,
            configuration: PPPSessionConfiguration(
                authPolicy: ARAPAuthPolicy(),
                authMode: .auto,
                modemMode: .directRawMNP4,
                restartTimerMilliseconds: 30_000,
                echoIntervalMilliseconds: echoInterval,
                maxConnectTimeSeconds: timeLimit
            ),
            networkBridge: bridge
        )
        let peer = TestPPPClientPeer(endpoint: clientEnd)
        try await peer.open()
        try await session.start()

        try await Task.sleep(for: wait)

        // Acknowledge every server request and send our own; stop answering once active.
        try await peer.sendFrame(
            protocolID: PPPProtocol.lcp,
            information: PPPControlPacket(
                code: .configureRequest, identifier: 1,
                data: PPPConfigOption.encodeList(mru.map { [LCPOptionCodec.mru($0)] } ?? [])
            ).encode()
        )
        var echoes = 0
        var ipcpRequested = false
        while let frame = await peer.nextFrame() {
            if frame.protocolID == PPPProtocol.ipv4 { onIPv4(frame.information) }
            guard let packet = PPPControlPacket.decode(frame.information) else { continue }
            if packet.code == .echoRequest {
                echoes += 1
            } else if frame.protocolID == PPPProtocol.ipcp, packet.code == .configureAck {
                // The answer leaves just before the session counts as open, and packets sent in between are dropped.
                while ![.active, .disconnected].contains(await session.snapshot().phase) {
                    try await Task.sleep(for: .milliseconds(1))
                }
                await onConnected(session)
            } else if packet.code == .configureRequest {
                try await peer.sendFrame(
                    protocolID: frame.protocolID,
                    information: PPPControlPacket(code: .configureAck, identifier: packet.identifier, data: packet.data).encode()
                )
                if frame.protocolID == PPPProtocol.ipcp, !ipcpRequested {
                    ipcpRequested = true
                    try await peer.sendFrame(
                        protocolID: PPPProtocol.ipcp,
                        information: PPPControlPacket(code: .configureRequest, identifier: 2, data: Data()).encode()
                    )
                }
            }
        }
        await session.waitForCompletion()
        #expect(await bridge.activeLeaseCount() == 0)
        return echoes
    }

    // MARK: - Address checks

    private actor PacketBox {
        var datagrams: [DDPDatagram] = []
        func append(_ datagram: DDPDatagram) { datagrams.append(datagram) }
    }

    @Test("DDP with another node's source address is dropped")
    func ddpSourceCheck() async throws {
        let port = ARAPRouterPort(network: 600, zone: "Dial-In")
        let (stream, continuation) = AsyncStream.makeStream(of: IncomingRouterPacket.self)
        _ = try await port.open(
            onPacket: { continuation.yield($0) },
            onExteriorEvent: { _ in },
            exportRoutesAndZones: { ([], [:]) }
        )
        let assignment = try #require(await port.registerSession(sessionID: "s", preferredNode: 40) { _ in })
        func send(network: UInt16, node: UInt8, tag: UInt8) async {
            await port.forwardInboundDDP(DDPDatagram(
                source: AppleTalkAddress(network: network, node: node, socket: 100),
                destination: AppleTalkAddress(network: 700, node: 5, socket: 4),
                protocolType: 4,
                payload: Data([tag])
            ), fromSessionID: "s")
        }
        await send(network: 600, node: assignment.clientAddress.node &+ 1, tag: 1)
        await send(network: 601, node: assignment.clientAddress.node, tag: 2)
        await send(network: 0, node: 0, tag: 3)
        await send(network: 600, node: assignment.clientAddress.node, tag: 4)
        continuation.finish()

        var tags: [UInt8] = []
        for await packet in stream {
            #expect(packet.datagram.source.node == assignment.clientAddress.node)
            tags += packet.datagram.payload
        }
        #expect(tags == [3, 4])
        await port.close()
    }

    @Test("A running server moves its port between routers, and callers keep their node numbers")
    func movesBetweenRouters() async throws {
        func hasPort(_ router: AppleTalkRouter) async -> Bool {
            await router.snapshot().ports.contains { $0.id == "arap:601" }
        }
        let server = ARAPServer(configuration: ARAPServerConfiguration(tcpPort: 0, network: 601))
        try await server.start()
        let node = try #require(await server.routerPort.registerSession(sessionID: "s", preferredNode: 40) { _ in })
            .clientAddress.node

        let shared = AppleTalkRouter(config: AppleTalkRouterConfig(ports: []), ports: [])
        try await shared.start()
        await server.attachRouter(shared)
        #expect(await hasPort(shared))
        await server.attachRouter(shared)
        #expect(await server.snapshot().isRunning)

        await server.attachRouter(nil)
        #expect(await !hasPort(shared))
        let again = try #require(await server.routerPort.registerSession(sessionID: "t", preferredNode: node) { _ in })
        #expect(again.clientAddress.node != node, "the first caller still has it")

        await server.attachRouter(shared)
        #expect(await hasPort(shared))
        await server.stop()
        #expect(await !hasPort(shared))
        await shared.stop()
    }

    @Test("A router whose cable has the dial-in network number is not joined", arguments: [false, true])
    func routerWithSameNetwork(runsFirst: Bool) async throws {
        let cable = ARAPRouterPort(id: "cable", network: 602, zone: "LAN")
        let other = AppleTalkRouter(config: AppleTalkRouterConfig(ports: [cable.config]), ports: [cable])
        try await other.start()
        let free = AppleTalkRouter(config: AppleTalkRouterConfig(ports: []), ports: [])
        try await free.start()

        let server = ARAPServer(
            configuration: ARAPServerConfiguration(tcpPort: 0, network: 602), router: runsFirst ? other : nil
        )
        try await server.start()
        let node = try #require(await server.routerPort.registerSession(sessionID: "s", preferredNode: 40) { _ in })
            .clientAddress.node
        if !runsFirst { await server.attachRouter(other) }
        #expect(await server.snapshot().isRunning)
        #expect(await server.snapshot().routerProblem?.contains("port cable") == true)
        #expect(await other.snapshot().ports.map(\.id) == ["cable"])
        let again = try #require(await server.routerPort.registerSession(sessionID: "t", preferredNode: node) { _ in })
        #expect(again.clientAddress.node != node, "the first caller still has it")

        await server.attachRouter(free)
        #expect(await server.snapshot().routerProblem == nil)
        #expect(await free.snapshot().ports.contains { $0.id == "arap:602" && $0.isSeeded })

        // A second server with the same number does not push the first one out.
        let second = ARAPServer(configuration: ARAPServerConfiguration(tcpPort: 0, network: 602), router: free)
        try await second.start()
        #expect(await second.snapshot().routerProblem != nil)
        await second.stop()
        #expect(await free.snapshot().ports.contains { $0.id == "arap:602" && $0.isSeeded })
        await server.stop()
        await free.stop()
        await other.stop()
    }

    #if !os(WASI)
    // MARK: - Sockets

    @Test("A TCP caller cannot send more than an idle session takes, and no byte is lost", .timeLimit(.minutes(1)))
    func socketBackPressure() async throws {
        let (accepted, acceptedContinuation) = AsyncStream.makeStream(of: NIOChannelSerialStream.self)
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                let stream = NIOChannelSerialStream(channel: channel)
                acceptedContinuation.yield(stream)
                return channel.pipeline.addHandler(ARAPTCPInboundHandler(stream: stream))
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let port = try #require(listener.localAddress?.port)
        let caller = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connect(host: "127.0.0.1", port: port).get()

        // Far more than the socket buffers of both ends hold. 251 does not divide any buffer
        // size, so a lost or repeated part breaks the pattern.
        let total = 64 * 1_048_576
        // Built and compared in large pieces: one byte at a time takes half a minute on GitHub's Macs,
        // and for all that time the other tests have one thread less.
        let pattern = Data((0..<(251 * 4_096)).map { UInt8($0 % 251) })
        var pieces = ByteBuffer()
        while pieces.readableBytes < total { pieces.writeBytes(pattern.prefix(total - pieces.readableBytes)) }
        let bytes = pieces
        let isSent = Flag()
        let sending = Task {
            try await caller.writeAndFlush(bytes).get()
            isSent.set()
        }
        try await Task.sleep(for: .seconds(1))
        #expect(!isSent.value)

        var iterator = accepted.makeAsyncIterator()
        let stream = try #require(await iterator.next())
        var received = 0
        var isIntact = true
        for await chunk in await stream.incomingBytes() {
            let chunk = Data(chunk)
            var checked = 0
            while checked < chunk.count {
                let phase = (received + checked) % 251
                let length = min(chunk.count - checked, pattern.count - phase)
                isIntact = isIntact && chunk[checked..<(checked + length)] == pattern[phase..<(phase + length)]
                checked += length
            }
            received += chunk.count
            if received >= total { break }
        }
        try await sending.value
        #expect(received == total)
        #expect(isIntact)
        await stream.close()
        try? await caller.close()
        try await listener.close()
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var isSet = false
        var value: Bool { lock.withLock { isSet } }
        func set() { lock.withLock { isSet = true } }
    }

    // MARK: - Gateway ports

    @Test("PPP clients reach a port of this computer only when it is configured", .timeLimit(.minutes(1)))
    func additionalHostPorts() async throws {
        final class Receiver: ChannelInboundHandler, Sendable {
            typealias InboundIn = AddressedEnvelope<ByteBuffer>
            let continuation: AsyncStream<[UInt8]>.Continuation
            init(_ continuation: AsyncStream<[UInt8]>.Continuation) { self.continuation = continuation }
            func channelRead(context: ChannelHandlerContext, data: NIOAny) {
                continuation.yield(Array(unwrapInboundIn(data).data.readableBytesView))
            }
        }
        let (packets, continuation) = AsyncStream.makeStream(of: [UInt8].self)
        let service = try await DatagramBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { $0.pipeline.addHandler(Receiver(continuation)) }
            .bind(host: "127.0.0.1", port: 0).get()
        let port = UInt16(try #require(service.localAddress?.port))

        // The first server lacks the port, so only the packet of the second one arrives.
        for (tag, ports) in [(UInt8(1), []), (2, [port])] {
            let configuration = try ARAPServerConfiguration.build(
                protocolMode: .ppp, enableTCP: true, pppAdditionalHostPorts: ports
            )
            #expect(configuration.pppAdditionalHostPorts == ports)
            let server = ARAPServer(configuration: configuration)
            let bridge = await server.pppNATBridge
            await bridge.start()
            let lease = try #require(await bridge.allocateIPv4(sessionID: "s", requestedIP: nil) { _ in })
            let datagram = UDPPacket(sourcePort: 5_000, destinationPort: port, payload: Data([tag]))
            await bridge.forwardInboundIPv4(IPv4Packet(
                identification: 1, ttl: 64, protocolNumber: IPProtocol.udp.rawValue,
                source: lease.clientIP, destination: lease.gatewayIP,
                payload: datagram.serialize(sourceIP: lease.clientIP, destinationIP: lease.gatewayIP)
            ).serialize(), fromSessionID: "s")
            try await Task.sleep(for: .milliseconds(200))
            if tag == 2 {
                var iterator = packets.makeAsyncIterator()
                #expect(await iterator.next() == [2])
            }
            await bridge.stop()
        }
        try await service.close()
    }

    // MARK: - Server limits

    @Test("When all TCP slots are taken, an idle modem session makes room", .timeLimit(.minutes(1)))
    func sessionLimit() async throws {
        let server = ARAPServer(configuration: ARAPServerConfiguration(tcpPort: 0, maxSessions: 2))
        try await server.start()
        var clients: [VirtualSerialEndpoint] = []
        for index in 0..<3 {
            let (serverEnd, clientEnd) = VirtualSerialEndpoint.makePair(label: "limit-\(index)")
            clients.append(clientEnd)
            try await server.acceptStream(serverEnd, isTCP: true)
        }
        #expect(await server.snapshot().clients.count <= 2)
        #expect(await server.snapshot().totalSessionsServed == 0, "Nobody has called yet")
        await server.stop()
    }

    @Test("A session counts when someone calls, not when the serial port opens", .timeLimit(.minutes(1)))
    func servedSessions() async throws {
        let server = ARAPServer(configuration: ARAPServerConfiguration(protocolMode: .ppp, tcpPort: 0))
        try await server.start()
        let (serverEnd, clientEnd) = VirtualSerialEndpoint.makePair(label: "count")
        try await clientEnd.open()
        try await server.acceptStream(serverEnd)
        #expect(await server.snapshot().totalSessionsServed == 0)
        try await clientEnd.write(Data("ATDT1\r".utf8))
        #expect(await eventually(within: .seconds(30)) { await server.snapshot().totalSessionsServed == 1 })
        try await Task.sleep(for: .milliseconds(200))
        #expect(await server.snapshot().totalSessionsServed == 1)
        await server.stop()
    }

    @Test("A caller that connects but never logs in is disconnected", .timeLimit(.minutes(1)))
    func loginDeadline() async throws {
        let server = ARAPServer(configuration: ARAPServerConfiguration(
            protocolMode: .ppp, tcpPort: 0, loginTimeoutSeconds: 1
        ))
        try await server.start()
        let (serverEnd, clientEnd) = VirtualSerialEndpoint.makePair(label: "login")
        try await clientEnd.open()
        let handle = try await server.acceptStream(serverEnd, isTCP: true)
        try await clientEnd.write(Data("ATDT1\r".utf8))
        await handle.waitForCompletion()
        await server.stop()
    }

    private actor UnopenableStream: SerialByteStream {
        nonisolated let deviceDescription = "missing"
        func open() async throws { throw SerialPortError.notOpen }
        func write(_ data: Data) async throws {}
        func incomingBytes() async -> AsyncStream<Data> { AsyncStream { $0.finish() } }
        func close() async {}
    }

    @Test("A server that is stopped while it starts does not hang", .timeLimit(.minutes(1)))
    func stoppedWhileStarting() async {
        for attempt in 0..<300 {
            let server = ARAPServer(configuration: ARAPServerConfiguration(protocolMode: .arap, tcpPort: 0))
            let start = Task { try await server.start() }
            try? await Task.sleep(for: .microseconds(attempt % 30 * 20))
            await server.stop()
            _ = await start.result
            // The start can also come after the stop.
            await server.stop()
            #expect(await !server.snapshot().isRunning)
        }
    }

    @Test("A serial port that can't be opened is reported, and not called active", .timeLimit(.minutes(2)))
    func missingSerialPort() async throws {
        let server = ARAPServer(configuration: ARAPServerConfiguration(
            serialDevicePath: "/dev/no-such-modem", tcpPort: 0
        ))
        try await server.start()
        #expect(await eventually(within: .seconds(60)) { await server.snapshot().serialProblem != nil })
        #expect(await !server.snapshot().serialActive)
        await server.stop()
        #expect(await server.snapshot().serialProblem == nil)
    }

    @Test("A device that does not open leaves no session behind")
    func failedStart() async throws {
        let server = ARAPServer(configuration: ARAPServerConfiguration(tcpPort: 0))
        try await server.start()
        await #expect(throws: (any Error).self) { try await server.acceptStream(UnopenableStream()) }
        let snapshot = await server.snapshot()
        #expect(snapshot.totalSessionsServed == 0)
        #expect(snapshot.clients.isEmpty)
        await server.stop()
    }
    #endif
}
