// ConcurrentSessionTests.swift
// AFPSessionTests
//
// Several AFP roles on one AppleTalk node at once, over the in-process LAN:
// a server, NBP lookups and client sessions to several servers (two to one
// of them, one to the node's own server), with requests in flight on all of
// them. Then session loss (server close, silence) and spoofed session
// requests from a third station. Finally the embed station's handle ABI.

import Foundation
import Testing
@testable import AFPServer
@testable import AFPProtocol
import AFPSession
@testable import AppleTalkCore
import AfterTalkEmbedKit
import Shared

/// A switch whose ports are closures, so a raw node and an embed station
/// can share a segment.
final class ClosureSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var ports: [(mac: [UInt8], deliver: @Sendable (Data) -> Void)] = []
    private var taps: [@Sendable (Data) -> Void] = []

    /// Sees every frame, whatever its destination.
    func tap(_ observe: @escaping @Sendable (Data) -> Void) {
        lock.withLock { taps.append(observe) }
    }

    func add(mac: [UInt8], deliver: @escaping @Sendable (Data) -> Void) {
        lock.withLock { ports.append((mac, deliver)) }
    }

    func forward(_ frame: Data, from source: [UInt8]) {
        guard frame.count >= 14 else { return }
        let destination = Array(frame.prefix(6))
        let multicast = destination[0] & 0x01 != 0
        let (targets, observers) = lock.withLock { (ports.filter { $0.mac != source && (multicast || $0.mac == destination) }, taps) }
        for observe in observers { observe(frame) }
        for port in targets { port.deliver(frame) }
    }

    func node(_ last: UInt8) -> AppleTalkNode {
        let mac: [UInt8] = [0x02, 0, 0, 0, 1, last]
        let device = QueuedFrameDevice { [weak self] frame in self?.forward(frame, from: mac) }
        add(mac: mac) { device.deliver($0) }
        var limits = AppleTalkNode.Limits()
        limits.aarpProbeIntervalSeconds = 0.005
        return AppleTalkNode(device: device, mac: mac, limits: limits)
    }
}

/// An AFP server on its node's socket 250.
struct NodeServer {
    let node: AppleTalkNode
    let core: AFPServerCore
    let task: Task<Void, any Error>
    let volume: MemoryVolume
    let address: AppleTalkAddress

    static func start(
        _ node: AppleTalkNode,
        name: String,
        files: [String: Data],
        timing: ASPServerTiming = .standard
    ) async throws -> NodeServer {
        let local = try await node.start()
        let socket = try await node.openSocket(250, capacity: 256)
        let volume = MemoryVolume(name: "Shared", volumeID: 1, files: files)
        let config = AFPServerConfig(serverName: name, interface: "node", localNode: local.node, network: local.network, sessionTiming: timing,
                                     volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)])
        let core = try await AFPServerCore(config: config, volumes: [volume], ioFactory: { socket })
        try socket.registerNBPName(object: name, type: "AFPServer", zone: "*")
        let task = Task { try await core.start() }
        await core.waitUntilListening()
        return NodeServer(node: node, core: core, task: task, volume: volume, address: socket.address)
    }

    func stop() async {
        await core.stop()
        task.cancel()
    }
}

/// Records the loss reported for a session.
final class LossProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var reported: [ASPSessionLoss] = []
    var losses: [ASPSessionLoss] { lock.withLock { reported } }
    func record(_ loss: ASPSessionLoss) { lock.withLock { reported.append(loss) } }

    func wait(within limit: Duration) async -> ASPSessionLoss? {
        let end = ContinuousClock.now + limit
        while ContinuousClock.now < end {
            if let first = losses.first { return first }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return losses.first
    }
}

struct NodeClient {
    let session: AFPSession
    let transport: AppleTalkTransport
    let socket: AppleTalkSocket
    let probe = LossProbe()

    static func open(
        on node: AppleTalkNode, to server: AppleTalkAddress, timing: ASPSessionTiming = .standard
    ) async throws -> NodeClient {
        let socket = try await node.openSocket()
        let transport = AppleTalkTransport(serverSLS: server, socket: socket, timing: timing)
        let client = NodeClient(
            session: AFPSession(config: AFPSessionConfig(transport: .etherTalk(interface: "node")), transport: transport),
            transport: transport, socket: socket
        )
        let probe = client.probe
        await transport.onSessionLoss { probe.record($0) }
        try await client.session.connect()
        try await client.session.loginGuest()
        try await client.session.openVolume("Shared")
        return client
    }

    func close() async {
        await session.disconnect()
        await transport.close()
        socket.closeNow()
    }
}

/// An IO that never delivers anything.
struct NullDatagramIO: AppleTalkDatagramIO {
    func open(interface: String, promiscuous: Bool) async throws {}
    func close() async {}
    func setLocalAddress(network: UInt16, node: UInt8) async throws {}
    func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {}
    func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {}
    func readDDP() async throws -> AppleTalkDatagram? { nil }
}

/// Thread-safe "last value" box for frames a tap saw.
final class FrameLog: @unchecked Sendable {
    private let lock = NSLock()
    private var value: [UInt8]?
    var last: [UInt8]? { lock.withLock { value } }
    func set(_ bytes: [UInt8]) { lock.withLock { value = bytes } }
    func clear() { lock.withLock { value = nil } }
}

/// An EtherTalk frame (802.3 + SNAP + long DDP header) as any station may
/// forge it: any source MAC, any DDP source address.
func forgedFrame(
    src: [UInt8], dst: [UInt8], from: (UInt16, UInt8, UInt8), to: (UInt16, UInt8, UInt8), type: UInt8, payload: [UInt8]
) -> Data {
    let length = 13 + payload.count
    let ddp: [UInt8] = [UInt8(length >> 8), UInt8(length & 0xFF), 0, 0,
                        UInt8(to.0 >> 8), UInt8(to.0 & 0xFF), UInt8(from.0 >> 8), UInt8(from.0 & 0xFF),
                        to.1, from.1, to.2, from.2, type] + payload
    let llc: [UInt8] = [0xAA, 0xAA, 0x03, 0x08, 0x00, 0x07, 0x80, 0x9B]
    let size = llc.count + ddp.count
    return Data(dst + src + [UInt8(size >> 8), UInt8(size & 0xFF)] + llc + ddp)
}

/// An IO whose reads return the datagrams a test delivers.
final class ScriptedDatagramIO: AppleTalkDatagramIO, @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [AppleTalkDatagram] = []
    private var sentLog: [(AppleTalkAddress, Data)] = []
    /// Read under the lock: tests poll this while the client under test is still sending.
    var sent: [(AppleTalkAddress, Data)] { lock.withLock { sentLog } }
    func deliver(_ datagram: AppleTalkDatagram) { lock.withLock { queue.append(datagram) } }
    func open(interface: String, promiscuous: Bool) async throws {}
    func close() async {}
    func setLocalAddress(network: UInt16, node: UInt8) async throws {}
    func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {
        lock.withLock { sentLog.append((destination, payload)) }
    }
    func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {
        for payload in payloads { try await sendDDP(destination: destination, sourceSocket: sourceSocket, protocolType: protocolType, payload: payload) }
    }
    func readDDP() async throws -> AppleTalkDatagram? {
        while true {
            if let next: AppleTalkDatagram = lock.withLock({ queue.isEmpty ? nil : queue.removeFirst() }) { return next }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// Runs `body` with a named deadline, so a hang names the step that parked
/// (and what the nodes looked like) instead of tripping the suite's limit.
struct StepDeadlineExceeded: Error, CustomStringConvertible {
    let description: String
}

func step<T: Sendable>(
    _ label: String, within limit: Duration = .seconds(20), nodes: [AppleTalkNode] = [],
    _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T?.self) { group in
        group.addTask { try await body() }
        group.addTask { try await Task.sleep(for: limit); return nil }
        defer { group.cancelAll() }
        if let first = try await group.next(), let value = first { return value }
        let state = nodes.map { "\($0.address.map { "\($0.network).\($0.node)" } ?? "-") sockets \($0.boundSockets) \($0.statistics)" }
        throw StepDeadlineExceeded(description: "step '\(label)' still running after \(limit); nodes: \(state.joined(separator: "; "))")
    }
}

/// An ATP request carrying an ASP function and session ID, as a third
/// station would forge it.
func forgedASPRequest(function: UInt8, sessionID: UInt8, tid: UInt16) -> Data {
    Data([0x40, 0x01, UInt8(tid >> 8), UInt8(tid & 0xFF), function, sessionID, 0, 0])
}

@Suite("Concurrent roles on one node", .timeLimit(.minutes(3)))
struct ConcurrentSessionTests {
    let big = Data((0..<9000).map { UInt8(($0 * 7) & 0xFF) })

    @Test("Server + lookups + four sessions (two to one server, one to itself) at once")
    func concurrentRoles() async throws {
        let lan = ClosureSwitch()
        let big = self.big
        let alpha = try await step("start Alpha") { try await NodeServer.start(lan.node(1), name: "Alpha", files: ["A": big]) }
        let beta = try await step("start Beta") { try await NodeServer.start(lan.node(2), name: "Beta", files: ["B": Data("beta".utf8)]) }
        let cNode = lan.node(3)
        let gamma = try await step("start Gamma") { try await NodeServer.start(cNode, name: "Gamma", files: ["G": Data("gamma".utf8)]) }
        defer { [alpha, beta, gamma].forEach { $0.node.close() } }
        let nodes = [alpha.node, beta.node, cNode]

        let found = try await step("lookup", nodes: nodes) {
            try await cNode.lookup(type: "AFPServer", timeout: .milliseconds(1500), interval: .milliseconds(200))
        }
        #expect(found.map(\.object) == ["Alpha", "Beta", "Gamma"])

        let (alpha1, alpha2, beta1, gamma1) = try await step("open four sessions", nodes: nodes) {
            async let a1 = NodeClient.open(on: cNode, to: alpha.address)
            async let a2 = NodeClient.open(on: cNode, to: alpha.address)
            async let b1 = NodeClient.open(on: cNode, to: beta.address)
            async let g1 = NodeClient.open(on: cNode, to: gamma.address)
            return try await (a1, a2, b1, g1)
        }
        #expect(Set([alpha1.socket.number, alpha2.socket.number, beta1.socket.number, gamma1.socket.number]).count == 4)

        // Requests in flight on every session at once, several rounds.
        for round in 0..<3 {
            let (fileA, fileB, fileG, listing) = try await step("round \(round)", nodes: nodes) {
                async let readA1 = alpha1.session.download("A")
                async let writeA2: Void = alpha2.session.upload(Data("round \(round)".utf8), to: "from-a2-\(round)")
                async let readB = beta1.session.download("B")
                async let readG = gamma1.session.download("G")
                async let listA2 = alpha1.session.listDirectory()
                let (fileA, _, fileB, fileG, listing) = try await (readA1, writeA2, readB, readG, listA2)
                return (fileA.dataFork, fileB.dataFork, fileG.dataFork, listing.items.map(\.name))
            }
            #expect(fileA == big)
            #expect(fileB == Data("beta".utf8))
            #expect(fileG == Data("gamma".utf8))
            #expect(listing.contains("A"))
        }
        #expect(await alpha.volume.contents(of: "from-a2-2") == Data("round 2".utf8))

        // Lookups while sessions are busy.
        let (again, busy) = try await step("lookup while busy", nodes: nodes) {
            async let busy = alpha1.session.download("A")
            let again = try await cNode.lookup(type: "AFPServer", timeout: .milliseconds(1500), interval: .milliseconds(200))
            return (again.count, try await busy.dataFork)
        }
        #expect(again == 3)
        #expect(busy == big)

        // Closing one session to Alpha leaves the other, Beta and Gamma alone.
        try await step("close alpha1", nodes: nodes) { await alpha1.close() }
        let after = try await step("reads after close", nodes: nodes) {
            [try await alpha2.session.download("A").dataFork, try await beta1.session.download("B").dataFork,
             try await gamma1.session.download("G").dataFork]
        }
        #expect(after == [big, Data("beta".utf8), Data("gamma".utf8)])
        #expect([alpha2, beta1, gamma1].allSatisfy { $0.probe.losses.isEmpty })

        try await step("teardown", nodes: nodes) {
            await alpha2.close()
            await beta1.close()
            await gamma1.close()
            await alpha.stop(); await beta.stop(); await gamma.stop()
        }
    }

    @Test("A server stopping closes its sessions (CloseSess); others are unaffected")
    func serverCloseIsSessionLoss() async throws {
        let lan = ClosureSwitch()
        let alpha = try await NodeServer.start(lan.node(1), name: "Alpha", files: ["A": Data("a".utf8)])
        let beta = try await NodeServer.start(lan.node(2), name: "Beta", files: ["B": Data("b".utf8)])
        let cNode = lan.node(3)
        defer { [alpha.node, beta.node, cNode].forEach { $0.close() } }
        let toAlpha = try await NodeClient.open(on: cNode, to: alpha.address)
        let toBeta = try await NodeClient.open(on: cNode, to: beta.address)

        await beta.stop()
        #expect(await toBeta.probe.wait(within: .seconds(5)) == .closedByServer)
        #expect(toAlpha.probe.losses.isEmpty)
        #expect(try await toAlpha.session.download("A").dataFork == Data("a".utf8))
        await toAlpha.close()
        await toBeta.transport.close()
        await alpha.stop()
    }

    @Test("Silence past the maintenance timeout loses the session; forged tickles from a third station don't extend it")
    func silenceTimesOut() async throws {
        let lan = ClosureSwitch()
        // Per Inside AppleTalk Ch. 11 p. 11-9 & .XPP (0xaa0..0xae2), inbound Tickles produce NO
        // ATP TResp; each peer's periodic outbound Tickle keeps the OTHER peer's maintenance timer
        // alive. Give the server matching 150ms tickle cadence for this 1s maintenance timeout test.
        let serverTiming = ASPServerTiming(tickleInterval: .milliseconds(150), maintenanceTimeout: .seconds(1))
        let alpha = try await NodeServer.start(lan.node(1), name: "Alpha", files: ["A": Data("a".utf8)], timing: serverTiming)
        let cNode = lan.node(3)
        let dNode = lan.node(4)
        defer { [cNode, dNode].forEach { $0.close() } }
        let timing = ASPSessionTiming(tickleInterval: .milliseconds(150), maintenanceTimeout: .seconds(1))
        let client = try await NodeClient.open(on: cNode, to: alpha.address, timing: timing)
        // Tickles keep an idle session with a live server open.
        try await Task.sleep(for: .milliseconds(1200))
        #expect(client.probe.losses.isEmpty)

        // The server's node vanishes. A third station keeps sending tickles
        // for every session ID to the client's session socket.
        alpha.node.close()
        let forger = try await dNode.openSocket()
        let spam = Task {
            var tid: UInt16 = 1
            while !Task.isCancelled {
                for id in UInt8(1)...255 {
                    try? await forger.sendDDP(destination: client.socket.address, sourceSocket: 0, protocolType: 3,
                                              payload: forgedASPRequest(function: 5, sessionID: id, tid: tid))
                    tid &+= 1
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        defer { spam.cancel() }
        #expect(await client.probe.wait(within: .seconds(6)) == .timedOut)
        await client.transport.close()
    }

    @Test("A forged CloseSess from a third station leaves the session open")
    func forgedCloseSessIsIgnored() async throws {
        let lan = ClosureSwitch()
        let alpha = try await NodeServer.start(lan.node(1), name: "Alpha", files: ["A": Data("a".utf8)])
        let cNode = lan.node(3), dNode = lan.node(4)
        defer { [alpha.node, cNode, dNode].forEach { $0.close() } }
        let client = try await NodeClient.open(on: cNode, to: alpha.address)
        let forger = try await dNode.openSocket()
        for id in UInt8(1)...255 {
            try await forger.sendDDP(destination: client.socket.address, sourceSocket: 0, protocolType: 3,
                                     payload: forgedASPRequest(function: 1, sessionID: id, tid: UInt16(id)))
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(client.probe.losses.isEmpty)
        #expect(try await client.session.download("A").dataFork == Data("a".utf8))
        // The genuine one still works.
        await alpha.stop()
        #expect(await client.probe.wait(within: .seconds(5)) == .closedByServer)
        await client.transport.close()
    }

    @Test("Session sender checks: network 0 equals the learned network; other networks, nodes and sockets don't")
    func senderAddressRule() async {
        let dispatcher = AppleTalkPacketDispatcher(io: NullDatagramIO(), sourceSocket: 130)
        await dispatcher.setServerSessionSocket(AppleTalkAddress(network: 0xFF00, node: 5, socket: 250))
        func from(_ network: UInt16, _ node: UInt8, _ socket: UInt8) -> AppleTalkDatagram {
            AppleTalkDatagram(sourceNet: network, sourceNode: node, sourceSocket: socket, destinationNet: 0xFF00,
                              destinationNode: 9, destinationSocket: 130, protocolType: 3, payload: Data())
        }
        #expect(await dispatcher.isFromServerSessionSocket(from(0xFF00, 5, 250)))
        #expect(await dispatcher.isFromServerSessionSocket(from(0, 5, 250)))
        #expect(await !dispatcher.isFromServerSessionSocket(from(0x1234, 5, 250)))
        #expect(await !dispatcher.isFromServerSessionSocket(from(0xFF00, 6, 250)))
        #expect(await !dispatcher.isFromServerSessionSocket(from(0xFF00, 5, 251)))
        #expect(await dispatcher.isFromServerNode(from(0, 5, 3)))
        #expect(await !dispatcher.isFromServerNode(from(0x1234, 5, 250)))
        // Node 0: a short-header transport's unknown sender matches (the
        // node drops source node 0 from its wire; see AppleTalkNodeTests).
        #expect(await dispatcher.isFromServerNode(from(0, 0, 250)))
        #expect(await dispatcher.isFromServerSessionSocket(from(0, 0, 250)))
        #expect(await !dispatcher.isFromServerSessionSocket(from(0, 0, 251)))
    }

    @Test("Forged frames claiming the client's address don't move the session's traffic")
    func forgedSourceFramesDoNotRedirectASession() async throws {
        let lan = ClosureSwitch()
        let alpha = try await NodeServer.start(lan.node(1), name: "Alpha", files: ["A": big])
        let cNode = lan.node(3)
        defer { [alpha.node, cNode].forEach { $0.close() } }
        let client = try await NodeClient.open(on: cNode, to: alpha.address)
        let c = try #require(cNode.address)
        let macD: [UInt8] = [0xB2, 0xC2, 0x99, 0xDD, 0xC5, 0x14]
        let alphaMac: [UInt8] = [0x02, 0, 0, 0, 1, 1]
        let toD = LossProbe()  // reused as a thread-safe counter of ATP frames at D
        let dsReply = LossProbe()  // the reply to D's own GetStatus
        lan.add(mac: macD) { frame in
            // ATP for C at D's MAC, other than the reply to D's own forged
            // GetStatus (tid 0x1234): a reply goes to the MAC its request
            // came from, as NBP and AEP replies do.
            if frame.count > 38, frame[17...21].elementsEqual([0x08, 0x00, 0x07, 0x80, 0x9B]), frame[22 + 12] == 3 {
                if frame[37] == 0x12 && frame[38] == 0x34 { dsReply.record(.timedOut) } else { toD.record(.timedOut) }
            }
        }
        func frame(to dst: [UInt8], ddpTo: (UInt16, UInt8, UInt8), type: UInt8, payload: [UInt8]) -> Data {
            let length = 13 + payload.count
            let ddp: [UInt8] = [UInt8(length >> 8), UInt8(length & 0xFF), 0, 0,
                                UInt8(ddpTo.0 >> 8), UInt8(ddpTo.0 & 0xFF), UInt8(c.network >> 8), UInt8(c.network & 0xFF),
                                ddpTo.1, c.node, ddpTo.2, client.socket.number, type] + payload
            let llc: [UInt8] = [0xAA, 0xAA, 0x03, 0x08, 0x00, 0x07, 0x80, 0x9B]
            let size = llc.count + ddp.count
            return Data(dst + macD + [UInt8(size >> 8), UInt8(size & 0xFF)] + llc + ddp)
        }
        // A broadcast NBP lookup and a unicast GetStatus, both "from" C.
        let lookup: [UInt8] = [0x21, 0x33, UInt8(c.network >> 8), UInt8(c.network & 0xFF), c.node, client.socket.number, 0,
                               1, 0x3D, 9] + Array("AFPServer".utf8) + [1, 0x2A]
        lan.forward(frame(to: [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF], ddpTo: (0, 0xFF, 2), type: 2, payload: lookup), from: macD)
        lan.forward(frame(to: alphaMac, ddpTo: (alpha.address.network, alpha.address.node, 250), type: 3,
                          payload: [0x40, 0x01, 0x12, 0x34, 3, 0, 0, 0]), from: macD)
        let dsDeadline = ContinuousClock.now + .seconds(5)
        while dsReply.losses.isEmpty && ContinuousClock.now < dsDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        // The session's traffic still reaches C; the response to the GetStatus D
        // forged goes back to D's MAC (the frame it came from), never C's.
        #expect(try await client.session.download("A").dataFork == big)
        #expect(toD.losses.isEmpty, "\(toD.losses.count) ATP datagrams for C reached D's MAC")
        #expect(dsReply.losses.count == 1, "the GetStatus reply goes to the MAC the request came from")
        await client.close()
        await alpha.stop()
    }

    @Test("Session traffic is bound to the workstation's hardware address: forged commands, replays and OpenSess from another MAC get nothing")
    func sessionsAreBoundToTheirHardwareAddress() async throws {
        let lan = ClosureSwitch()
        let big = self.big
        let alpha = try await NodeServer.start(lan.node(1), name: "Alpha", files: ["A": big])
        let cNode = lan.node(3)
        defer { [alpha.node, cNode].forEach { $0.close() } }
        let client = try await NodeClient.open(on: cNode, to: alpha.address)
        let c = try #require(cNode.address)
        let macC: [UInt8] = [0x02, 0, 0, 0, 1, 3]
        let macD: [UInt8] = [0xB2, 0xC2, 0x99, 0xDD, 0xC5, 0x14]
        let alphaMac: [UInt8] = [0x02, 0, 0, 0, 1, 1]
        // C's last ASP command as it went on the wire (its ATP part).
        let sniffed = FrameLog()
        lan.tap { frame in
            let bytes = [UInt8](frame)
            if bytes.count > 43, Array(bytes[6..<12]) == macC, bytes[34] == 3, bytes[35] & 0xC0 == 0x40, bytes[39] == 2 {
                sniffed.set(Array(bytes[35...]))
            }
        }
        let atpAtD = LossProbe()
        let lastAtD = FrameLog()
        lan.add(mac: macD) { frame in
            let bytes = [UInt8](frame)
            if bytes.count > 34, bytes[34] == 3 { atpAtD.record(.timedOut); lastAtD.set(Array(bytes[35...])) }
        }
        #expect(try await client.session.download("A").dataFork == big)
        let command = try #require(sniffed.last)
        let sessionID = command[5]
        let fromC = (c.network, c.node, client.socket.number)
        let toSSS = (alpha.address.network, alpha.address.node, alpha.address.socket)

        // 1. A forged command naming C's session, from D's MAC.
        let forgedCommand: [UInt8] = [0x60, 0xFF, 0x77, 0x01, 2, sessionID, 0x7F, 0x00, 0x10]
        lan.forward(forgedFrame(src: macD, dst: alphaMac, from: fromC, to: toSSS, type: 3, payload: forgedCommand), from: macD)
        // 2. A replay of C's own last command (same TID: an XO retransmission).
        lan.forward(forgedFrame(src: macD, dst: alphaMac, from: fromC, to: toSSS, type: 3, payload: command), from: macD)
        // 3. A forged tickle for C's session.
        lan.forward(forgedFrame(src: macD, dst: alphaMac, from: fromC, to: toSSS, type: 3,
                                payload: [0x40, 0x01, 0x22, 0x22, 5, sessionID, 0, 0]), from: macD)
        try await Task.sleep(for: .milliseconds(200))
        #expect(atpAtD.losses.isEmpty, "D got \(atpAtD.losses.count) ATP datagram(s)")

        // 4. A forged OpenSess claiming C's address from D's MAC: C answers
        // the server's AARP Request from its own MAC, so it is refused.
        lan.forward(forgedFrame(src: macD, dst: alphaMac, from: (c.network, c.node, 0x80), to: toSSS, type: 3,
                                payload: [0x60, 0x01, 0x33, 0x33, 4, 0x80, 0x01, 0x00]), from: macD)
        let refusalDeadline = ContinuousClock.now + .seconds(10)
        while atpAtD.losses.isEmpty && ContinuousClock.now < refusalDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        // D gets exactly the refusal of its own OpenSess (aspServerBusy, -1071).
        #expect(atpAtD.losses.count == 1, "D got \(atpAtD.losses.count) ATP datagram(s) after its OpenSess")
        #expect(lastAtD.last.map { Array($0[2...7]) } == [0x33, 0x33, 0, 0, 0xFB, 0xD1])
        #expect(await alpha.core.sessions().count == 1)

        // C's session is unaffected.
        #expect(try await client.session.download("A").dataFork == big)
        #expect(client.probe.losses.isEmpty)
        await client.close()
        await alpha.stop()
    }

    /// A station that answers AARP Requests for `address` with `mac`, as a
    /// forger would (or a Mac would for its own address).
    static func answerAARP(on lan: ClosureSwitch, for address: AppleTalkAddress, as mac: [UInt8], while active: FrameLog? = nil) {
        lan.tap { frame in
            if let active, active.last == nil { return }
            let bytes = [UInt8](frame)
            // AARP (SNAP 00 00 00 80 F3) Request (function 1) for `address`.
            guard bytes.count >= 50, bytes[17...21].elementsEqual([0, 0, 0, 0x80, 0xF3]), bytes[28] == 0, bytes[29] == 1,
                  bytes[47] == UInt8(address.network >> 8), bytes[48] == UInt8(address.network & 0xFF),
                  bytes[49] == address.node else { return }
            let requesterMac = Array(bytes[30..<36])
            let requesterProto = Array(bytes[36..<40])
            let reply = AARPHelper.buildResponse(
                sourceMac: MacAddress(bytes: mac), sourceProto: [0, UInt8(address.network >> 8), UInt8(address.network & 0xFF), address.node],
                targetMac: MacAddress(bytes: requesterMac), targetProto: requesterProto
            )
            let out = EtherTalkFramer.buildAARPFrame(destination: MacAddress(bytes: requesterMac), source: MacAddress(bytes: mac), payload: reply)
            Task { lan.forward(out, from: mac) }
        }
    }

    static func openSessFrame(from mac: [UInt8], claiming address: AppleTalkAddress, to server: AppleTalkAddress, tid: UInt16) -> Data {
        forgedFrame(src: mac, dst: [0x02, 0, 0, 0, 1, 1], from: (address.network, address.node, 0x80),
                    to: (server.network, server.node, server.socket), type: 3,
                    payload: [0x60, 0x01, UInt8(tid >> 8), UInt8(tid & 0xFF), 4, 0x80, 0x01, 0x00])
    }

    @Test("Binding verification fails closed: no answer or conflicting answers are refused")
    func bindingVerificationFailsClosed() async throws {
        let lan = ClosureSwitch()
        let alpha = try await NodeServer.start(lan.node(1), name: "Alpha", files: ["A": Data("a".utf8)])
        let cNode = lan.node(3)
        defer { [alpha.node, cNode].forEach { $0.close() } }
        let macD: [UInt8] = [0xB2, 0xC2, 0x99, 0xDD, 0xC5, 0x14]
        let atD = LossProbe(), lastAtD = FrameLog()
        lan.add(mac: macD) { frame in
            let bytes = [UInt8](frame)
            if bytes.count > 34, bytes[34] == 3 { atD.record(.timedOut); lastAtD.set(Array(bytes[35...])) }
        }
        let refusal: [UInt8] = [0, 0, 0xFB, 0xD1]
        let a = alpha.address

        // 1. Nobody answers AARP for the claimed (unused) address: refused.
        // Pick a node guaranteed distinct from Alpha's randomly-acquired node so Alpha
        // never drops the frame as a self-echo (1-in-253 random collision flake).
        let unusedNode: UInt8 = (a.node == 200) ? 201 : 200
        let unused = AppleTalkAddress(network: a.network, node: unusedNode, socket: 0)
        lan.forward(Self.openSessFrame(from: macD, claiming: unused, to: a, tid: 0x1001), from: macD)
        let refusal1Deadline = ContinuousClock.now + .seconds(10)
        while lastAtD.last == nil && ContinuousClock.now < refusal1Deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(lastAtD.last.map { Array($0[4...7]) } == refusal)

        // 2. C is genuine and answers for itself; D answers for C's address
        // too, with its own MAC: conflicting answers, refused.
        let client = try await NodeClient.open(on: cNode, to: a)
        let c = try #require(cNode.address)
        await alpha.node.invalidateMapping(for: c)  // no trusted shortcut: ask
        let forging = FrameLog()
        forging.set([1])
        Self.answerAARP(on: lan, for: c, as: macD, while: forging)
        lastAtD.clear()
        lan.forward(Self.openSessFrame(from: macD, claiming: c, to: a, tid: 0x1002), from: macD)
        let refusal2Deadline = ContinuousClock.now + .seconds(10)
        while lastAtD.last == nil && ContinuousClock.now < refusal2Deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(lastAtD.last.map { Array($0[2...7]) } == [0x10, 0x02] + refusal)
        #expect(await alpha.core.sessions().count == 1)

        // (A forger answering alone for an address whose trusted owner went
        // silent is a genuine MAC change by the rule in
        // `suspectKeepsTrustedMac`: indistinguishable, so accepted.)
        await client.close()
        await alpha.stop()
    }

    @Test("Resolutions never create trust; a forger answering one too gets nothing and its OpenSess is refused")
    func trustNeedsAFullUncontestedWindow() async throws {
        let lan = ClosureSwitch()
        let alpha = try await NodeServer.start(lan.node(1), name: "Alpha", files: [:])
        let cNode = lan.node(3)
        defer { [alpha.node, cNode].forEach { $0.close() } }
        _ = try await cNode.start()
        let c = try #require(cNode.address)
        let macC: [UInt8] = [0x02, 0, 0, 0, 1, 3]
        let macD: [UInt8] = [0xB2, 0xC2, 0x99, 0xDD, 0xC5, 0x14]
        let service = alpha.node.service
        // A resolution (sending) never creates trust, even uncontested.
        await service.invalidateMapping(for: c)
        #expect(await service.linkTarget(for: c) == .hardware(macC))
        try await Task.sleep(for: .milliseconds(450))
        #expect(await !service.isTrustedBinding(c, expected: macC))

        // A second node, E, resolved while D answers for it too.
        let eNode = lan.node(5)
        defer { eNode.close() }
        _ = try await eNode.start()
        let e = try #require(eNode.address)
        let forging = FrameLog()
        forging.set([1])
        Self.answerAARP(on: lan, for: e, as: macD, while: forging)
        await service.invalidateMapping(for: e)
        _ = await service.linkTarget(for: e)
        try await Task.sleep(for: .milliseconds(450))
        #expect(await !service.isTrustedBinding(e, expected: macD))
        #expect(await !service.isTrustedBinding(e, expected: [0x02, 0, 0, 0, 1, 5]))
        // So D's OpenSess for E's address is verified afresh, and refused.
        let atD = FrameLog()
        lan.add(mac: macD) { frame in
            let bytes = [UInt8](frame)
            if bytes.count > 42, bytes[34] == 3 { atD.set(Array(bytes[35...])) }
        }
        lan.forward(Self.openSessFrame(from: macD, claiming: e, to: alpha.address, tid: 0x2001), from: macD)
        let refusalDeadline = ContinuousClock.now + .seconds(10)
        while atD.last == nil && ContinuousClock.now < refusalDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(atD.last.map { Array($0[2...7]) } == [0x20, 0x01, 0, 0, 0xFB, 0xD1])
        #expect(await alpha.core.sessions().isEmpty)
        await alpha.stop()
    }

    @Test("A live trusted MAC is never replaced: refused while the owner answers or is silent, a gleaned packet changes nothing; accepted after age-out")
    func suspectKeepsTrustedMac() async throws {
        let lan = ClosureSwitch()
        let alpha = try await NodeServer.start(lan.node(1), name: "Alpha", files: [:])
        let cNode = lan.node(3)
        defer { [alpha.node, cNode].forEach { $0.close() } }
        _ = try await cNode.start()
        let c = try #require(cNode.address)
        let macC: [UInt8] = [0x02, 0, 0, 0, 1, 3]
        let macD: [UInt8] = [0xB2, 0xC2, 0x99, 0xDD, 0xC5, 0x14]
        let service = alpha.node.service
        #expect(await service.verifyBinding(c, expected: macC))
        #expect(await service.trustedHardwareAddress(for: c) == macC)
        // D makes the entry suspect (as its Probes/Requests would), then
        // claims C's address and answers for it while C is alive.
        await service.invalidateMapping(for: c)
        let forging = FrameLog()
        forging.set([1])
        Self.answerAARP(on: lan, for: c, as: macD, while: forging)
        let atD = FrameLog()
        lan.add(mac: macD) { frame in
            let bytes = [UInt8](frame)
            if bytes.count > 42, bytes[34] == 3 { atD.set(Array(bytes[35...])) }
        }
        lan.forward(Self.openSessFrame(from: macD, claiming: c, to: alpha.address, tid: 0x5001), from: macD)
        let refusalDeadline = ContinuousClock.now + .seconds(10)
        while atD.last == nil && ContinuousClock.now < refusalDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(atD.last.map { Array($0[2...7]) } == [0x50, 0x01, 0, 0, 0xFB, 0xD1])
        #expect(await service.trustedHardwareAddress(for: c) == macC)
        #expect(await alpha.core.sessions().isEmpty)
        // C goes silent; D alone answers a full window: still refused while
        // C's binding is live.
        cNode.close()
        #expect(await !service.verifyBinding(c, expected: macD))
        #expect(await service.trustedHardwareAddress(for: c) == macC)
        // A data packet from D's MAC claiming C's address (gleaned at most)
        // never displaces it either.
        lan.forward(forgedFrame(src: macD, dst: [0x02, 0, 0, 0, 1, 1], from: (c.network, c.node, 0x80),
                                to: (alpha.address.network, alpha.address.node, 4), type: 4, payload: [1, 9]), from: macD)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await service.trustedHardwareAddress(for: c) == macC)
        #expect(await !service.verifyBinding(c, expected: macD))
        // Once the binding has aged out, D alone answering is trusted.
        await service.setTrustLifetimeForTesting(.milliseconds(200))
        try await Task.sleep(for: .milliseconds(250))
        #expect(await service.verifyBinding(c, expected: macD))
        #expect(await service.trustedHardwareAddress(for: c) == macD)
        await alpha.stop()
    }

    @Test("A flood of mapping-table entries never evicts a live trusted binding; the untrusted table stays capped")
    func trustedBindingsSurviveTablePressure() async throws {
        let lan = ClosureSwitch()
        let alpha = try await NodeServer.start(lan.node(1), name: "Alpha", files: ["A": Data("a".utf8)])
        let cNode = lan.node(3)
        defer { [alpha.node, cNode].forEach { $0.close() } }
        let client = try await NodeClient.open(on: cNode, to: alpha.address)
        let c = try #require(cNode.address)
        let macC: [UInt8] = [0x02, 0, 0, 0, 1, 3]
        let macD: [UInt8] = [0xB2, 0xC2, 0x99, 0xDD, 0xC5, 0x14]
        let service = alpha.node.service
        #expect(await service.trustedHardwareAddress(for: c) == macC)
        // 1500 AARP Requests from forged stations, each gleanable.
        for i in 0..<1500 {
            let mac: [UInt8] = [0x02, 0x77, 0, 0, UInt8(i >> 8), UInt8(i & 0xFF)]
            let net = UInt16(0x1000 + i / 250), node = UInt8(1 + i % 250)
            let request = AARPHelper.buildRequest(
                sourceMac: MacAddress(bytes: mac), sourceProto: [0, UInt8(net >> 8), UInt8(net & 0xFF), node],
                targetProto: [0, UInt8(c.network >> 8), UInt8(c.network & 0xFF), 254]
            )
            lan.forward(EtherTalkFramer.buildAARPFrame(destination: EtherTalkConstants.broadcastMac, source: MacAddress(bytes: mac), payload: request), from: mac)
        }
        try await Task.sleep(for: .milliseconds(300))
        let counts = await service.tableCounts()
        #expect(counts.entries <= AARPCache.capacity)
        #expect(await service.trustedHardwareAddress(for: c) == macC)
        let forging = FrameLog()
        forging.set([1])
        Self.answerAARP(on: lan, for: c, as: macD, while: forging)
        #expect(await !service.verifyBinding(c, expected: macD))
        #expect(try await client.session.download("A").dataFork == Data("a".utf8))
        forging.clear()
        await client.close()
        await alpha.stop()
    }

    @Test("Binding tiers: pinned bindings survive any flood, unbound ones are LRU with a per-MAC cap, a new one is never refused")
    func bindingTiers() {
        let cache = AARPCache()
        let pinnedAddress = AppleTalkAddress(network: 0x6000, node: 1, socket: 0)
        let macA = MacAddress(bytes: [2, 0xA, 0, 0, 0, 1])
        // A pin never creates trust: only a verified binding can be pinned.
        #expect(!cache.pin(pinnedAddress, mac: macA))
        cache.confirmAnswered(pinnedAddress, mac: macA)
        #expect(cache.pin(pinnedAddress, mac: macA))
        // A flood of consistent answers from 2000 forged MAC/address pairs.
        for i in 0..<2000 {
            cache.confirmAnswered(AppleTalkAddress(network: UInt16(i / 200), node: UInt8(1 + i % 200), socket: 0),
                                  mac: MacAddress(bytes: [2, 0x77, 0, 0, UInt8(i >> 8), UInt8(i & 0xFF)]))
        }
        #expect(cache.trustedCount == AARPCache.trustedCapacity)
        #expect(cache.trustedMac(for: pinnedAddress) == macA)
        #expect(!cache.confirmAnswered(pinnedAddress, mac: MacAddress(bytes: [2, 0xD, 0, 0, 0, 1])))
        // A genuine newcomer is still verified (never refused).
        let genuine = AppleTalkAddress(network: 0x6000, node: 2, socket: 0)
        #expect(cache.confirmAnswered(genuine, mac: MacAddress(bytes: [2, 0xB, 0, 0, 0, 2])))
        #expect(cache.trustedMac(for: genuine) != nil)
        // One MAC holds at most `trustedPerMac` unbound bindings.
        let forger = MacAddress(bytes: [2, 0xF, 0, 0, 0, 1])
        for node in UInt8(1)...10 { cache.confirmAnswered(AppleTalkAddress(network: 0x6100, node: node, socket: 0), mac: forger) }
        let held = (UInt8(1)...10).filter { cache.trustedMac(for: AppleTalkAddress(network: 0x6100, node: $0, socket: 0)) == forger }
        #expect(held == [7, 8, 9, 10])
        // LRU: the least recently heard goes first; a renewed one stays.
        let lru = AARPCache()
        let start = ContinuousClock.now
        for i in 0..<AARPCache.trustedCapacity {
            lru.confirmAnswered(AppleTalkAddress(network: 1, node: UInt8(i % 250), socket: UInt8(i / 250)),
                                mac: MacAddress(bytes: [2, 0, 0, 0, UInt8(i >> 8), UInt8(i & 0xFF)]), now: start + .milliseconds(i))
        }
        let first = AppleTalkAddress(network: 1, node: 0, socket: 0), second = AppleTalkAddress(network: 1, node: 1, socket: 0)
        lru.trustedOwnerHeard(first, mac: MacAddress(bytes: [2, 0, 0, 0, 0, 0]), now: start + .seconds(1))
        lru.confirmAnswered(AppleTalkAddress(network: 2, node: 1, socket: 0), mac: MacAddress(bytes: [2, 1, 1, 1, 1, 1]), now: start + .seconds(2))
        #expect(lru.trustedMac(for: first, now: start + .seconds(2)) != nil)
        #expect(lru.trustedMac(for: second, now: start + .seconds(2)) == nil)
        // Unpinned when the session ends: an unbound binding until age-out.
        cache.unpin(pinnedAddress)
        #expect(cache.pinnedCount == 0)
        #expect(cache.trustedMac(for: pinnedAddress) == macA)
    }

    @Test("A session's binding is pinned while it lives and unpinned when it ends")
    func sessionPinsItsBinding() async throws {
        let lan = ClosureSwitch()
        let alpha = try await NodeServer.start(lan.node(1), name: "Alpha", files: ["A": Data("a".utf8)])
        let cNode = lan.node(3)
        defer { [alpha.node, cNode].forEach { $0.close() } }
        let client = try await NodeClient.open(on: cNode, to: alpha.address)
        #expect(await alpha.node.service.tableCounts().pinned == 1)
        #expect(await cNode.service.tableCounts().pinned == 1)  // the client pins its server
        await client.close()
        let unpinDeadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < unpinDeadline {
            let alphaPinned = await alpha.node.service.tableCounts().pinned
            let clientPinned = await cNode.service.tableCounts().pinned
            if alphaPinned == 0 && clientPinned == 0 { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(await alpha.node.service.tableCounts().pinned == 0)
        #expect(await cNode.service.tableCounts().pinned == 0)
        await alpha.stop()
    }

    @Test("A clean session close does not free the binding early")
    func cleanCloseKeepsBinding() async throws {
        let lan = ClosureSwitch()
        let alpha = try await NodeServer.start(lan.node(1), name: "Alpha", files: ["A": Data("a".utf8)])
        let cNode = lan.node(3)
        defer { [alpha.node, cNode].forEach { $0.close() } }
        let client = try await NodeClient.open(on: cNode, to: alpha.address)
        let c = try #require(cNode.address)
        let macC: [UInt8] = [0x02, 0, 0, 0, 1, 3]
        let macD: [UInt8] = [0xB2, 0xC2, 0x99, 0xDD, 0xC5, 0x14]
        #expect(await alpha.node.service.trustedHardwareAddress(for: c) == macC)
        await client.close()  // FPLogout + CloseSess from the bound MAC
        cNode.close()
        let unpinDeadline = ContinuousClock.now + .seconds(2)
        while await alpha.node.service.tableCounts().pinned > 0 && ContinuousClock.now < unpinDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        let forging = FrameLog()
        forging.set([1])
        Self.answerAARP(on: lan, for: c, as: macD, while: forging)
        #expect(await !alpha.node.service.verifyBinding(c, expected: macD))
        #expect(await alpha.node.service.trustedHardwareAddress(for: c) == macC)
        await alpha.stop()
    }

    @Test("A flood of forged OpenSess from many MACs cannot keep a genuine client out; one MAC holds one slot")
    func verificationQueueIsFair() async throws {
        let lan = ClosureSwitch()
        let alpha = try await NodeServer.start(lan.node(1), name: "Alpha", files: ["A": Data("a".utf8)])
        let cNode = lan.node(3)
        defer { [alpha.node, cNode].forEach { $0.close() } }
        let a = alpha.address
        let alphaMac: [UInt8] = [0x02, 0, 0, 0, 1, 1]
        let aarpRequests = LossProbe()
        lan.tap { frame in
            let bytes = [UInt8](frame)
            if bytes.count >= 50, Array(bytes[6..<12]) == alphaMac, bytes[17...21].elementsEqual([0, 0, 0, 0x80, 0xF3]),
               bytes[29] == 1, bytes[49] >= 100 { aarpRequests.record(.timedOut) }
        }
        // One forging MAC, ten OpenSess claiming ten unused addresses (avoiding Alpha's random node).
        let macF: [UInt8] = [0xB2, 0, 0, 0, 0xF0, 0x01]
        let unusedSingleNodes = (UInt8(100)...UInt8(140)).filter { $0 != a.node }.prefix(10)
        for (i, node) in unusedSingleNodes.enumerated() {
            lan.forward(Self.openSessFrame(from: macF, claiming: AppleTalkAddress(network: a.network, node: node, socket: 0),
                                           to: a, tid: UInt16(0x3000 + i)), from: macF)
        }
        let verifyDeadline = ContinuousClock.now + .seconds(10)
        while aarpRequests.losses.isEmpty && ContinuousClock.now < verifyDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        try await Task.sleep(for: .milliseconds(150))
        #expect(aarpRequests.losses.count == 1, "one forging MAC caused \(aarpRequests.losses.count) verifications")

        // Twenty forging MACs, each claiming an unused address, while C connects.
        let floodNodes = Array((UInt8(110)...UInt8(160)).filter { $0 != a.node }.prefix(20))
        let flood = Task {
            for round in 0..<3 {
                for (i, node) in floodNodes.enumerated() {
                    let mac: [UInt8] = [0xB2, 0, 0, 1, UInt8(round), UInt8(i)]
                    lan.forward(Self.openSessFrame(from: mac, claiming: AppleTalkAddress(network: a.network, node: node, socket: 0),
                                                   to: a, tid: UInt16(0x4000 + round * 32 + i)), from: mac)
                }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
        let started = ContinuousClock.now
        let client = try await NodeClient.open(on: cNode, to: a)
        let took = ContinuousClock.now - started
        flood.cancel()
        #expect(try await client.session.download("A").dataFork == Data("a".utf8))
        #expect(took < .seconds(10), "connected after \(took)")
        await client.close()
        await alpha.stop()
    }

    @Test("The client takes the OpenSess reply only from the hardware address it sent the request to")
    func clientIgnoresForgedOpenSessReply() async throws {
        let lan = ClosureSwitch()
        let alpha = try await NodeServer.start(lan.node(1), name: "Alpha", files: ["A": Data("alpha".utf8)])
        let cNode = lan.node(3)
        defer { [alpha.node, cNode].forEach { $0.close() } }
        let macC: [UInt8] = [0x02, 0, 0, 0, 1, 3]
        let macD: [UInt8] = [0xB2, 0xC2, 0x99, 0xDD, 0xC5, 0x14]
        let a = alpha.address
        // D sees C's OpenSess and answers first, posing as Alpha.
        lan.tap { frame in
            let bytes = [UInt8](frame)
            guard bytes.count >= 43, Array(bytes[6..<12]) == macC, bytes[34] == 3, bytes[35] & 0xC0 == 0x40, bytes[39] == 4 else { return }
            let reply: [UInt8] = [0x90, 0x00, bytes[37], bytes[38], 0x99, 0x77, 0, 0]
            let out = forgedFrame(src: macD, dst: macC, from: (a.network, a.node, a.socket),
                                  to: (UInt16(bytes[28]) << 8 | UInt16(bytes[29]), bytes[31], bytes[33]), type: 3, payload: reply)
            lan.forward(out, from: macD)
        }
        let client = try await NodeClient.open(on: cNode, to: a)
        #expect(try await client.session.download("A").dataFork == Data("alpha".utf8))
        await client.close()
        await alpha.stop()
    }

    @Test("A multi-packet response keeps only the packets from the bound hardware address")
    func multiPacketResponseFromBoundLinkOnly() async throws {
        let io = ScriptedDatagramIO()
        let dispatcher = AppleTalkPacketDispatcher(io: io, sourceSocket: 130)
        await dispatcher.setServerSessionSocket(AppleTalkAddress(network: 0xFF00, node: 5, socket: 250))
        await dispatcher.bindServerLink(.hardware([2, 0, 0, 0, 0, 5]))
        await dispatcher.start()
        defer { Task { await dispatcher.stop() } }
        func packet(seq: UInt8, eom: Bool, byte: UInt8, link: [UInt8]) -> AppleTalkDatagram {
            AppleTalkDatagram(sourceNet: 0xFF00, sourceNode: 5, sourceSocket: 250, destinationNet: 0xFF00, destinationNode: 9,
                              destinationSocket: 130, protocolType: 3,
                              payload: Data([eom ? 0x90 : 0x80, seq, 0, 9, 0, 0, 0, 0] + [UInt8](repeating: byte, count: 578)),
                              linkSource: link)
        }
        let good: [UInt8] = [2, 0, 0, 0, 0, 5], bad: [UInt8] = [0xB2, 0, 0, 0, 0, 0xDD]
        await dispatcher.beginTransaction(9, bitmap: 0xFF)
        io.deliver(packet(seq: 0, eom: false, byte: 1, link: good))
        io.deliver(packet(seq: 1, eom: true, byte: 0xEE, link: bad))
        io.deliver(packet(seq: 1, eom: true, byte: 2, link: good))
        let response = await dispatcher.waitForResponse(transactionID: 9, timeoutSeconds: 1)
        #expect(response?.payload == Data([UInt8](repeating: 1, count: 578) + [UInt8](repeating: 2, count: 578)))
        #expect(await dispatcher.foreignServerLinkDrops == 1)
    }

    @Test("The client drops responses claiming its server's node from another hardware address")
    func clientBindsServerHardwareAddress() async throws {
        let io = ScriptedDatagramIO()
        let dispatcher = AppleTalkPacketDispatcher(io: io, sourceSocket: 130)
        await dispatcher.setServerSessionSocket(AppleTalkAddress(network: 0xFF00, node: 5, socket: 250))
        await dispatcher.bindServerLink(.hardware([2, 0, 0, 0, 0, 5]))
        await dispatcher.start()
        defer { Task { await dispatcher.stop() } }
        func response(tid: UInt16, link: [UInt8]) -> AppleTalkDatagram {
            AppleTalkDatagram(sourceNet: 0xFF00, sourceNode: 5, sourceSocket: 250, destinationNet: 0xFF00, destinationNode: 9,
                              destinationSocket: 130, protocolType: 3,
                              payload: Data([0x90, 0, UInt8(tid >> 8), UInt8(tid & 0xFF), 0, 0, 0, 0, 0xAB]), linkSource: link)
        }
        await dispatcher.beginTransaction(7, bitmap: 0xFF)
        await dispatcher.beginTransaction(8, bitmap: 0xFF)
        io.deliver(response(tid: 7, link: [0xB2, 0, 0, 0, 0, 0xDD]))
        #expect(await dispatcher.waitForResponse(transactionID: 7, timeoutSeconds: 0.3) == nil)
        #expect(await dispatcher.foreignServerLinkDrops == 1)
        io.deliver(response(tid: 8, link: [2, 0, 0, 0, 0, 5]))
        #expect(await dispatcher.waitForResponse(transactionID: 8, timeoutSeconds: 1)?.payload == Data([0xAB]))
    }

    @Test("A forged CloseSess sent to the server for a client's session is ignored")
    func forgedCloseSessToServerIsIgnored() async throws {
        let lan = ClosureSwitch()
        let alpha = try await NodeServer.start(lan.node(1), name: "Alpha", files: ["A": Data("a".utf8)])
        let cNode = lan.node(3), dNode = lan.node(4)
        defer { [alpha.node, cNode, dNode].forEach { $0.close() } }
        let client = try await NodeClient.open(on: cNode, to: alpha.address)
        let forger = try await dNode.openSocket()
        for id in UInt8(1)...255 {
            try await forger.sendDDP(destination: alpha.address, sourceSocket: 0, protocolType: 3,
                                     payload: forgedASPRequest(function: 1, sessionID: id, tid: UInt16(id)))
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(try await client.session.download("A").dataFork == Data("a".utf8))
        await client.close()
        await alpha.stop()
    }
}

// MARK: - The embed station's session handles

/// Drives an EmbedStation from the test like a host: frames through the
/// switch, requests by record, responses taken on their event.
final class StationDriver: @unchecked Sendable {
    let station: EmbedStation
    private let lock = NSLock()
    private var events: [EmbedRecord] = []

    init(lan: ClosureSwitch, last: UInt8, options: EmbedStation.Options = .init()) {
        let mac: [UInt8] = [0x02, 0, 0, 0, 2, last]
        let box = StationBox()
        station = EmbedStation(mac: mac, host: EmbedHost(
            sendFrame: { lan.forward(Data($0), from: mac) },
            event: { [box] bytes in box.driver?.record(bytes) },
            volumeCall: { _ in }
        ), options: options)
        box.driver = self
        let station = self.station
        lan.add(mac: mac) { station.receiveFrame(Array($0)) }
    }

    private func record(_ bytes: [UInt8]) {
        guard let event = EmbedRecord(decoding: bytes) else { return }
        lock.withLock { events.append(event) }
    }

    var lossEvents: [EmbedRecord] { lock.withLock { events.filter { $0.op == EmbedOp.sessionLost.rawValue } } }

    func call(_ op: EmbedOp, _ fill: (inout RecordWriter) -> Void = { _ in }) async throws -> EmbedRecord {
        var writer = RecordWriter()
        fill(&writer)
        let id = station.request(EmbedRecord(op: op, payload: writer.buffer).encoded())
        #expect(id > 0)
        let end = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < end {
            if let bytes = station.takeResponse(UInt32(id)) { return try #require(EmbedRecord(decoding: bytes)) }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw EmbedTestError.noResponse
    }
}

final class StationBox: @unchecked Sendable {
    weak var driver: StationDriver?
}

enum EmbedTestError: Error { case noResponse }

@Suite("Embed station session handles", .timeLimit(.minutes(1)))
struct EmbedSessionHandleTests {
    @Test func handlesLossAndStaleHandles() async throws {
        let lan = ClosureSwitch()
        let alpha = try await NodeServer.start(lan.node(1), name: "Alpha", files: ["A": Data("alpha".utf8)])
        let beta = try await NodeServer.start(lan.node(2), name: "Beta", files: ["B": Data("beta".utf8)])
        defer { alpha.node.close(); beta.node.close() }
        let c = StationDriver(lan: lan, last: 3)
        defer { c.station.close() }

        func connect(_ server: AppleTalkAddress) async throws -> UInt32 {
            let r = try await c.call(.clientConnect) { $0.u16(server.network); $0.u8(server.node); $0.u8(server.socket) }
            #expect(r.status == 0)
            var reader = RecordReader(r.payload)
            return try reader.u32()
        }
        let hA = try await connect(alpha.address)
        let hB = try await connect(beta.address)
        #expect(hA != hB)
        for handle in [hA, hB] {
            #expect(try await c.call(.clientLoginGuest) { $0.u32(handle) }.status == 0)
            #expect(try await c.call(.clientOpenVolume) { $0.u32(handle); $0.string("Shared") }.status == 0)
        }
        // Concurrent reads on both handles.
        async let readA = c.call(.clientRead) { $0.u32(hA); $0.string("A") }
        async let readB = c.call(.clientRead) { $0.u32(hB); $0.string("B") }
        let (ra, rb) = try await (readA, readB)
        #expect(ra.payload == Array("alpha".utf8))
        #expect(rb.payload == Array("beta".utf8))

        // Listing.
        let listing = try await c.call(.clientSessions)
        var reader = RecordReader(listing.payload)
        #expect(try reader.u16() == 2)
        #expect(try reader.u32() == hA)
        #expect(try reader.u8() == EmbedSessionState.open.rawValue)
        _ = try reader.u16(); _ = try reader.u8(); _ = try reader.u8()
        #expect(try reader.string() == "Alpha")

        // Unknown handle: a defined status, never a trap.
        #expect(try await c.call(.clientRead) { $0.u32(0xDEAD); $0.string("A") }.status == EmbedStatus.noSession.rawValue)
        #expect(try await c.call(.clientRead) { _ in }.status == EmbedStatus.malformed.rawValue)

        // Beta stops: one loss event naming hB; hA is unaffected.
        await beta.stop()
        let end = ContinuousClock.now + .seconds(5)
        while c.lossEvents.isEmpty, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
        let loss = try #require(c.lossEvents.first)
        var lossReader = RecordReader(loss.payload)
        #expect(try lossReader.u32() == hB)
        #expect(try lossReader.u8() == EmbedSessionLoss.closedByServer.rawValue)
        #expect(loss.status == EmbedStatus.sessionLost.rawValue)
        #expect(try await c.call(.clientRead) { $0.u32(hB); $0.string("B") }.status == EmbedStatus.sessionLost.rawValue)
        #expect(try await c.call(.clientRead) { $0.u32(hA); $0.string("A") }.payload == Array("alpha".utf8))

        // Releasing the lost handle; it is then unknown.
        #expect(try await c.call(.clientDisconnect) { $0.u32(hB) }.status == 0)
        #expect(try await c.call(.clientRead) { $0.u32(hB); $0.string("B") }.status == EmbedStatus.noSession.rawValue)
        #expect(try await c.call(.clientDisconnect) { $0.u32(hB) }.status == EmbedStatus.noSession.rawValue)
        #expect(try await c.call(.clientDisconnect) { $0.u32(hA) }.status == 0)
        #expect(c.lossEvents.count == 1)
        await alpha.stop()
    }

    @Test func serverAndClientOnOneStation() async throws {
        let lan = ClosureSwitch()
        let alpha = try await NodeServer.start(lan.node(1), name: "Alpha", files: ["A": Data("alpha".utf8)])
        defer { alpha.node.close() }
        let c = StationDriver(lan: lan, last: 3)
        defer { c.station.close() }
        let start = try await c.call(.serverStart) { $0.string("Gamma"); $0.u16(0) }
        #expect(start.status == 0)
        let found = try await c.call(.discover) { $0.u32(500); $0.string("AFPServer") }
        var reader = RecordReader(found.payload)
        let count = try reader.u16()
        var names: [String] = []
        for _ in 0..<count {
            names.append(try reader.string()); _ = try reader.string(); _ = try reader.string()
            _ = try reader.u16(); _ = try reader.u8(); _ = try reader.u8()
        }
        #expect(names == ["Alpha", "Gamma"])
        let connected = try await c.call(.clientConnect) { $0.u16(alpha.address.network); $0.u8(alpha.address.node); $0.u8(alpha.address.socket) }
        #expect(connected.status == 0)
        #expect(try await c.call(.serverStop).status == 0)
        #expect(c.lossEvents.isEmpty)
        let info = try await c.call(.clientServerInfo) { $0.u16(alpha.address.network); $0.u8(alpha.address.node); $0.u8(alpha.address.socket) }
        var infoReader = RecordReader(info.payload)
        #expect(try infoReader.string() == "Alpha")
        await alpha.stop()
    }
}
