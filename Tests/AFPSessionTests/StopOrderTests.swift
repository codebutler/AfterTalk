// StopOrderTests.swift
// AFPSessionTests
//
// A stop ends each session in the order ASP needs (Inside AppleTalk 11-36:
// a workstation cancels everything pending on a session when CloseSess
// arrives, so a reply sent after it is lost): the command in progress
// finishes and its reply goes out first, then the forks close, then
// CloseSess. A volume that never answers holds the stop only for the reply
// timeout, and the client still gets a reply (ServerGoingDown) before
// CloseSess.

import Foundation
import Testing
import TestSupport
@testable import AFPProtocol
@testable import AFPServer
import AFPSession
@testable import AppleTalkCore

/// Opened once, from any task; waiters resume when it opens.
final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var arrivals = 0

    /// How many waits began.
    var waited: Int { lock.withLock { arrivals } }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow: Bool = lock.withLock {
                arrivals += 1
                if isOpen { return true }
                waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func open() {
        let waiting: [CheckedContinuation<Void, Never>] = lock.withLock {
            isOpen = true
            defer { waiters.removeAll() }
            return waiters
        }
        waiting.forEach { $0.resume() }
    }
}

/// A fork whose close waits for a gate (a host slow to answer, or one that
/// never does), then records it.
struct GatedFork: ForkHandle {
    let inner: any ForkHandle
    let gate: Gate
    let log: ForkLog
    let name: String
    func read(offset: Int64, length: Int32) async throws -> Data { try await inner.read(offset: offset, length: length) }
    func write(offset: Int64, data: Data) async throws -> Int64 { try await inner.write(offset: offset, data: data) }
    func getLength() async throws -> Int64 { try await inner.getLength() }
    func setLength(_ length: Int64) async throws { try await inner.setLength(length) }
    func close() async throws {
        await gate.wait()
        await log.closed(name)
    }
}

struct GatedVolume: AFPServerVolume {
    let inner: MemoryVolume
    let gate: Gate
    let log: ForkLog
    var name: String { inner.name }
    var volumeID: UInt16 { inner.volumeID }
    var isReadOnly: Bool { inner.isReadOnly }
    func getVolumeInfo() async throws -> VolumeInfo { await inner.getVolumeInfo() }
    func enumerate(directoryID: UInt32, path: String) async throws -> [ServerFileInfo] { try await inner.enumerate(directoryID: directoryID, path: path) }
    func getFileDirParams(directoryID: UInt32, path: String) async throws -> ServerFileInfo { try await inner.getFileDirParams(directoryID: directoryID, path: path) }
    func createFile(directoryID: UInt32, name: String) async throws { try await inner.createFile(directoryID: directoryID, name: name) }
    func createDirectory(directoryID: UInt32, name: String) async throws -> UInt32 { try await inner.createDirectory(directoryID: directoryID, name: name) }
    func delete(directoryID: UInt32, path: String) async throws { try await inner.delete(directoryID: directoryID, path: path) }
    func rename(directoryID: UInt32, oldPath: String, newName: String) async throws { try await inner.rename(directoryID: directoryID, oldPath: oldPath, newName: newName) }
    func openFork(directoryID: UInt32, path: String, resourceFork: Bool, accessMode: UInt16) async throws -> any ForkHandle {
        GatedFork(inner: try await inner.openFork(directoryID: directoryID, path: path, resourceFork: resourceFork, accessMode: accessMode),
                  gate: gate, log: log, name: path)
    }
}

/// What Alpha sent its client, in order: ATP responses and CloseSess requests.
final class WireOrder: @unchecked Sendable {
    enum Item: Equatable { case response(code: Int32), closeSess }
    private let lock = NSLock()
    private var items: [(Item, ContinuousClock.Instant)] = []
    private var recording = false
    func start() { lock.withLock { recording = true; items.removeAll() } }
    var all: [Item] { lock.withLock { items.map(\.0) } }
    func observe(_ frame: Data) {
        let bytes = [UInt8](frame)
        // SNAP DDP from Alpha (02:00:00:00:01:01), DDP type 3 (ATP).
        guard bytes.count >= 43, bytes[6...11].elementsEqual([2, 0, 0, 0, 0, 1]), bytes[34] == 3 else { return }
        let function = bytes[35] & 0xC0
        let item: Item
        if function == 0x80 {
            guard bytes[39] != 5 else { return }  // a Tickle echoed back
            let code = Int32(bitPattern: UInt32(bytes[39]) << 24 | UInt32(bytes[40]) << 16 | UInt32(bytes[41]) << 8 | UInt32(bytes[42]))
            item = .response(code: code)
        } else if function == 0x40, bytes[39] == 1 {
            item = .closeSess
        } else {
            return
        }
        lock.withLock { if recording { items.append((item, .now)) } }
    }
}

private func startAlpha(
    _ node: AppleTalkNode, volume: any AFPServerVolume, events: EventLog
) async throws -> (AFPServerCore, Task<Void, any Error>, AppleTalkAddress) {
    let local = try await node.start()
    let socket = try await node.openSocket(250, capacity: 256)
    let config = AFPServerConfig(serverName: "Alpha", interface: "node", localNode: local.node, network: local.network,
                                 volumeAccess: [volume.volumeID: AFPVolumeAccess(guestReadOnly: false)])
    let core = try await AFPServerCore(config: config, volumes: [volume], ioFactory: { socket })
    await core.setSessionObserver { events.add($0) }
    let task = Task { try await core.start() }
    await core.waitUntilListening()
    return (core, task, socket.address)
}

@Suite("Stop order: replies before CloseSess", .timeLimit(.minutes(1)))
struct StopOrderTests {
    @Test("A fork close in progress when the stop begins: the client gets its success reply, then CloseSess")
    func inFlightCloseIsAnswered() async throws {
        let lan = VirtualEthernet()
        let alphaNode = lan.node(1), cNode = lan.node(3)
        defer { [alphaNode, cNode].forEach { $0.close() } }
        let gate = Gate(), log = ForkLog(), events = EventLog(), wire = WireOrder()
        lan.tap { wire.observe($0) }
        let volume = GatedVolume(inner: MemoryVolume(name: "Shared", volumeID: 1, files: ["A": Data("a".utf8), "B": Data("b".utf8)]), gate: gate, log: log)
        let (core, task, address) = try await startAlpha(alphaNode, volume: volume, events: events)
        let client = try await NodeClient.open(on: cNode, to: address)
        let refA = try await client.session.openFork("A", accessMode: .readWrite)
        _ = try await client.session.openFork("B", accessMode: .readOnly)

        let session = client.session
        let closing = Task { try await session.closeFork(refA) }
        while gate.waited == 0 { try await Task.sleep(for: .milliseconds(5)) }  // the host has the close
        wire.start()
        let stopping = Task { await core.stop(replyTimeout: .seconds(5)) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(wire.all.isEmpty, "Alpha sent \(wire.all) before the host answered")
        gate.open()  // the host commits the close
        try await closing.value  // FPCloseFork succeeded: its reply reached the client
        await stopping.value
        #expect(await client.probe.wait(within: .seconds(5)) == .closedByServer)
        // On the wire: the close's reply (NoErr), then CloseSess.
        let order = wire.all
        #expect(order.first == .response(code: 0), "\(order)")
        #expect(order.contains(.closeSess), "\(order)")
        if let reply = order.firstIndex(of: .response(code: 0)), let close = order.firstIndex(of: .closeSess) {
            #expect(reply < close, "\(order)")
        }
        // A then the session's remaining fork B, each once.
        #expect(await log.closes == ["A", "B"])
        let all = await events.wait(for: 2)
        if case .closed(_, let reason) = all.last { #expect(reason == .serverStopped) } else { Issue.record("no close event: \(all)") }
        await client.transport.close()
        task.cancel()
    }

    @Test("A volume that never answers: the client gets ServerGoingDown within the bound, then CloseSess; the stop ends")
    func neverAnsweredGetsAnError() async throws {
        let lan = VirtualEthernet()
        let alphaNode = lan.node(1), cNode = lan.node(3)
        defer { [alphaNode, cNode].forEach { $0.close() } }
        let gate = Gate(), log = ForkLog(), events = EventLog(), wire = WireOrder()
        lan.tap { wire.observe($0) }
        let volume = GatedVolume(inner: MemoryVolume(name: "Shared", volumeID: 1, files: ["A": Data("a".utf8)]), gate: gate, log: log)
        let (core, task, address) = try await startAlpha(alphaNode, volume: volume, events: events)
        let client = try await NodeClient.open(on: cNode, to: address)
        let ref = try await client.session.openFork("A", accessMode: .readWrite)
        let session = client.session
        let closing = Task { () -> Int32? in
            do {
                try await session.closeFork(ref)
                return nil
            } catch AFPError.afpError(let code, _) {
                return code
            } catch {
                return 1
            }
        }
        while gate.waited == 0 { try await Task.sleep(for: .milliseconds(5)) }
        wire.start()
        let started = ContinuousClock.now
        await core.stop(replyTimeout: .milliseconds(300))
        let took = ContinuousClock.now - started
        #expect(took < .seconds(8), "the stop took \(took)")
        #expect(await closing.value == AFPServerResultCode.serverGoingDown.rawValue)
        #expect(await client.probe.wait(within: .seconds(5)) == .closedByServer)
        let order = wire.all
        if let reply = order.firstIndex(of: .response(code: AFPServerResultCode.serverGoingDown.rawValue)),
           let close = order.firstIndex(of: .closeSess) {
            #expect(reply < close, "\(order)")
        } else {
            Issue.record("expected a ServerGoingDown reply and CloseSess: \(order)")
        }
        let all = await events.wait(for: 2)
        if case .closed(_, let reason) = all.last { #expect(reason == .serverStopped) } else { Issue.record("no close event: \(all)") }
        gate.open()  // the host answers at last: nothing more is sent
        try await Task.sleep(for: .milliseconds(100))
        #expect(wire.all.filter { if case .response = $0 { true } else { false } }.count == 1, "\(wire.all)")
        await client.transport.close()
        task.cancel()
    }

    @Test("Commands that arrive after the stop began are answered ServerGoingDown")
    func lateCommandsGoingDown() async throws {
        let lan = VirtualEthernet()
        let alphaNode = lan.node(1), cNode = lan.node(3), dNode = lan.node(4)
        defer { [alphaNode, cNode, dNode].forEach { $0.close() } }
        let gate = Gate(), log = ForkLog(), events = EventLog()
        let volume = GatedVolume(inner: MemoryVolume(name: "Shared", volumeID: 1, files: ["A": Data("a".utf8)]), gate: gate, log: log)
        let (core, task, address) = try await startAlpha(alphaNode, volume: volume, events: events)
        // Two sessions: one holds the stop (its fork close waits for the
        // host), the other sends a command once the stop began.
        let holder = try await NodeClient.open(on: cNode, to: address)
        let late = try await NodeClient.open(on: dNode, to: address)
        let ref = try await holder.session.openFork("A", accessMode: .readWrite)
        let holderSession = holder.session
        let closing = Task { try await holderSession.closeFork(ref) }
        while gate.waited == 0 { try await Task.sleep(for: .milliseconds(5)) }
        // The late session also opened a fork: its close is held too, so its
        // drain waits until the gate opens, and a command sent meanwhile
        // arrives after the stop began.
        let lateRef = try await late.session.openFork("A", accessMode: .readOnly)
        _ = lateRef
        let stopping = Task { await core.stop(replyTimeout: .seconds(5)) }
        try await Task.sleep(for: .milliseconds(200))
        var code: Int32?
        do {
            _ = try await late.session.getVolumeStats()
        } catch AFPError.afpError(let c, _) {
            code = c
        }
        #expect(code == AFPServerResultCode.serverGoingDown.rawValue)
        gate.open()
        try await closing.value
        await stopping.value
        await holder.transport.close()
        await late.transport.close()
        task.cancel()
    }

    @Test("Shutdown attention minutes: AppleShare 4.0.2 nearest-minute rounding (seconds + 30) / 60")
    func attentionMinutes() {
        #expect(AFPAttention.shutdown(in: .zero, withMessage: false) == 0x8000)
        #expect(AFPAttention.shutdown(in: .seconds(5), withMessage: true) == 0xA000)
        #expect(AFPAttention.shutdown(in: .seconds(29), withMessage: false) == 0x8000)
        #expect(AFPAttention.shutdown(in: .seconds(30), withMessage: false) == 0x8001)
        #expect(AFPAttention.shutdown(in: .seconds(59), withMessage: false) == 0x8001)
        #expect(AFPAttention.shutdown(in: .seconds(60), withMessage: false) == 0x8001)
        #expect(AFPAttention.shutdown(in: .seconds(89), withMessage: false) == 0x8001)
        #expect(AFPAttention.shutdown(in: .seconds(90), withMessage: false) == 0x8002)
        #expect(AFPAttention.shutdown(in: .seconds(119), withMessage: false) == 0x8002)
        #expect(AFPAttention.shutdown(in: .seconds(10 * 24 * 3600), withMessage: false) == 0x8FFE)
    }
}
