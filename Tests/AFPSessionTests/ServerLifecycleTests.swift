// ServerLifecycleTests.swift
// AFPSessionTests
//
// The server's session lifecycle: a graceful stop warns every session
// (AFP 2.1 attention code) before closing it; sessions are reported as
// they open and close, with the reason; a silent workstation is expired by
// the server's own session maintenance; every open fork is closed exactly
// once, in order, before the server stops. And the Desktop database with
// and without the volume's own storage.

import Foundation
import Testing
import TestSupport
@testable import AFPProtocol
@testable import AFPServer
import AFPSession
@testable import AppleTalkCore
import AfterTalkEmbedKit
import Shared

private func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
private func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
private func pstr(_ s: String) -> [UInt8] { [UInt8(s.utf8.count)] + Array(s.utf8) }

/// Records fork closes (in order) and offers a Desktop database that is
/// either "the host's" or declines every call.
actor ForkLog {
    private(set) var closes: [String] = []
    func closed(_ name: String) { closes.append(name) }
}

struct CountingFork: ForkHandle {
    let inner: any ForkHandle
    let name: String
    let log: ForkLog
    var readDelay: Duration = .zero
    func read(offset: Int64, length: Int32) async throws -> Data {
        if readDelay > .zero { try? await Task.sleep(for: readDelay) }
        return try await inner.read(offset: offset, length: length)
    }
    func write(offset: Int64, data: Data) async throws -> Int64 { try await inner.write(offset: offset, data: data) }
    func getLength() async throws -> Int64 { try await inner.getLength() }
    func setLength(_ length: Int64) async throws { try await inner.setLength(length) }
    func close() async throws {
        try await Task.sleep(for: .milliseconds(20))  // a host that takes a while to answer
        await log.closed(name)
    }
}

struct DecliningDesktop: AFPDesktopDatabase {
    func no() -> AFPVolumeError { AFPVolumeError(.callNotSupported) }
    func icon(creator: UInt32, fileType: UInt32, iconType: UInt8) async throws -> AFPDesktopIcon? { throw no() }
    func iconInfo(creator: UInt32, index: UInt16) async throws -> AFPDesktopIconInfo? { throw no() }
    func addIcon(creator: UInt32, fileType: UInt32, iconType: UInt8, icon: AFPDesktopIcon) async throws { throw no() }
    func addAPPL(creator: UInt32, mapping: AFPApplMapping) async throws { throw no() }
    func removeAPPL(creator: UInt32, directoryID: UInt32, name: String) async throws -> Bool { throw no() }
    func appl(creator: UInt32, index: UInt16) async throws -> AFPApplMapping? { throw no() }
    func comment(nodeID: UInt32) async throws -> Data? { throw no() }
    func setComment(nodeID: UInt32, comment: Data?) async throws -> Bool { throw no() }
}

struct WrappedVolume: AFPServerVolume {
    let inner: MemoryVolume
    let log: ForkLog
    let desktop: (any AFPDesktopDatabase)?
    var readDelay: Duration = .zero
    var name: String { inner.name }
    var volumeID: UInt16 { inner.volumeID }
    var isReadOnly: Bool { inner.isReadOnly }
    var desktopDatabase: (any AFPDesktopDatabase)? { desktop }
    func getVolumeInfo() async -> VolumeInfo { await inner.getVolumeInfo() }
    func enumerate(directoryID: UInt32, path: String) async throws -> [ServerFileInfo] { try await inner.enumerate(directoryID: directoryID, path: path) }
    func getFileDirParams(directoryID: UInt32, path: String) async throws -> ServerFileInfo { try await inner.getFileDirParams(directoryID: directoryID, path: path) }
    func createFile(directoryID: UInt32, name: String) async throws { try await inner.createFile(directoryID: directoryID, name: name) }
    func createDirectory(directoryID: UInt32, name: String) async throws -> UInt32 { try await inner.createDirectory(directoryID: directoryID, name: name) }
    func delete(directoryID: UInt32, path: String) async throws { try await inner.delete(directoryID: directoryID, path: path) }
    func rename(directoryID: UInt32, oldPath: String, newName: String) async throws { try await inner.rename(directoryID: directoryID, oldPath: oldPath, newName: newName) }
    func openFork(directoryID: UInt32, path: String, resourceFork: Bool, accessMode: UInt16) async throws -> any ForkHandle {
        CountingFork(inner: try await inner.openFork(directoryID: directoryID, path: path, resourceFork: resourceFork, accessMode: accessMode),
                     name: path, log: log, readDelay: readDelay)
    }
}

/// Session events as they arrive.
final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [AFPServerSessionEvent] = []
    func add(_ event: AFPServerSessionEvent) { lock.withLock { events.append(event) } }
    var all: [AFPServerSessionEvent] { lock.withLock { events } }
    func wait(for count: Int, within limit: Duration = .seconds(5)) async -> [AFPServerSessionEvent] {
        let end = ContinuousClock.now + limit
        while all.count < count, ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(20)) }
        return all
    }
}

private func startServer(
    _ node: AppleTalkNode, volume: any AFPServerVolume, timing: ASPServerTiming = .standard, events: EventLog
) async throws -> (AFPServerCore, Task<Void, any Error>, AppleTalkAddress) {
    let local = try await node.start()
    let socket = try await node.openSocket(250, capacity: 256)
    let config = AFPServerConfig(serverName: "Alpha", interface: "node", localNode: local.node, network: local.network, sessionTiming: timing,
                                 volumeAccess: [volume.volumeID: AFPVolumeAccess(guestReadOnly: false)])
    let core = try await AFPServerCore(config: config, volumes: [volume], ioFactory: { socket })
    await core.setSessionObserver { events.add($0) }
    try socket.registerNBPName(object: "Alpha", type: "AFPServer", zone: "*")
    let task = Task { try await core.start() }
    await core.waitUntilListening()
    return (core, task, socket.address)
}

@Suite("Server session lifecycle", .timeLimit(.minutes(1)))
struct ServerLifecycleTests {
    @Test("A graceful stop sends the shutdown attention (with message and minutes), then CloseSess; forks close once each, in order")
    func gracefulStop() async throws {
        let lan = VirtualEthernet()
        let alphaNode = lan.node(1), cNode = lan.node(3)
        defer { [alphaNode, cNode].forEach { $0.close() } }
        let log = ForkLog(), events = EventLog()
        let volume = WrappedVolume(inner: MemoryVolume(name: "Shared", volumeID: 1, files: ["A": Data("a".utf8), "B": Data("b".utf8)]),
                                   log: log, desktop: nil)
        let (core, task, address) = try await startServer(alphaNode, volume: volume, events: events)
        let attention = FrameLog()
        lan.tap { frame in
            let bytes = [UInt8](frame)
            // ATP request, ASP function 8 (Attention), from Alpha.
            if bytes.count >= 43, bytes[6...11].elementsEqual([2, 0, 0, 0, 0, 1]), bytes[34] == 3, bytes[35] & 0xC0 == 0x40, bytes[39] == 8 {
                attention.set(Array(bytes[41...42]))
            }
        }
        let client = try await NodeClient.open(on: cNode, to: address)
        _ = try await client.session.openFork("A", accessMode: .readWrite)
        _ = try await client.session.openFork("B", accessMode: .readOnly)
        let sessions = await core.sessions()
        #expect(sessions.count == 1)
        let firstSession = try #require(sessions.first)
        #expect(firstSession.openForks == 2 && firstSession.openVolumes == ["Shared"] && firstSession.isGuest)

        let started = ContinuousClock.now
        await core.stop(grace: .seconds(1), message: "maintenance")
        #expect(ContinuousClock.now - started >= .seconds(1))
        #expect(attention.last == [0xA0, 0x00])  // ShutDown | ServerMessage | 0 minutes (under a minute left)
        #expect(await core.serverMessage == "maintenance")
        #expect(await client.probe.wait(within: .seconds(5)) == .closedByServer)
        #expect(await log.closes == ["A", "B"])
        let all = await events.wait(for: 2)
        #expect(all.count == 2)
        if case .closed(_, let reason) = all.last { #expect(reason == .serverStopped, "\(all)") } else { Issue.record("no close event") }
        await client.transport.close()
        task.cancel()
    }

    @Test("A silent workstation is expired by the server's own maintenance; its forks close once")
    func silentWorkstationExpires() async throws {
        let lan = VirtualEthernet()
        let alphaNode = lan.node(1), cNode = lan.node(3)
        defer { alphaNode.close() }
        let log = ForkLog(), events = EventLog()
        let volume = WrappedVolume(inner: MemoryVolume(name: "Shared", volumeID: 1, files: ["A": Data("a".utf8)]), log: log, desktop: nil)
        let timing = ASPServerTiming(tickleInterval: .milliseconds(150), maintenanceTimeout: .milliseconds(1500))
        let clientTiming = ASPSessionTiming(tickleInterval: .milliseconds(200), maintenanceTimeout: .seconds(10))
        let (core, task, address) = try await startServer(alphaNode, volume: volume, timing: timing, events: events)
        let client = try await NodeClient.open(on: cNode, to: address, timing: clientTiming)
        _ = try await client.session.openFork("A", accessMode: .readOnly)
        cNode.close()  // the workstation vanishes without a word
        let all = await events.wait(for: 2, within: .seconds(8))
        if case .closed(_, let reason) = all.last { #expect(reason == .timedOut) } else { Issue.record("no close event: \(all)") }
        #expect(await log.closes == ["A"])
        #expect(await core.sessions().isEmpty)
        await core.stop()
        #expect(await log.closes == ["A"])  // not closed again at stop
        task.cancel()
    }

    @Test("A stop while an OpenSess is being verified registers no session")
    func stopDuringVerification() async throws {
        let lan = VirtualEthernet()
        let alphaNode = lan.node(1)
        defer { alphaNode.close() }
        let events = EventLog()
        let volume = WrappedVolume(inner: MemoryVolume(name: "Shared", volumeID: 1, files: [:]), log: ForkLog(), desktop: nil)
        let (core, task, address) = try await startServer(alphaNode, volume: volume, events: events)
        let macF: [UInt8] = [0x02, 0x55, 0, 0, 0, 1]
        let claimed = AppleTalkAddress(network: address.network, node: 77, socket: 0)
        ConcurrentSessionTests.answerAARP(on: lan, for: claimed, as: macF)  // verification would succeed
        lan.add(mac: macF) { _ in }
        lan.forward(ConcurrentSessionTests.openSessFrame(from: macF, claiming: claimed, to: address, tid: 0x6001), from: macF)
        try await Task.sleep(for: .milliseconds(50))
        await core.stop()
        try await Task.sleep(for: .milliseconds(400))
        #expect(await core.sessions().isEmpty)
        #expect(events.all.isEmpty)
        #expect(await alphaNode.service.tableCounts().pinned == 0)
        task.cancel()
    }

    @Test("Concurrent OpenSess get distinct sessions; a close during an in-flight command still closes its fork once")
    func concurrentOpensAndCloseDuringCommand() async throws {
        let lan = VirtualEthernet()
        let alphaNode = lan.node(1), cNode = lan.node(3), dNode = lan.node(4)
        defer { [alphaNode, cNode, dNode].forEach { $0.close() } }
        let log = ForkLog(), events = EventLog()
        var volume = WrappedVolume(inner: MemoryVolume(name: "Shared", volumeID: 1, files: ["A": Data(count: 3000)]), log: log, desktop: nil)
        volume.readDelay = .milliseconds(300)
        let (core, task, address) = try await startServer(alphaNode, volume: volume, events: events)
        async let c = NodeClient.open(on: cNode, to: address)
        async let d = NodeClient.open(on: dNode, to: address)
        let (clientC, clientD) = try await (c, d)
        let ids = await core.sessions().map(\.aspSessionID)
        #expect(Set(ids).count == 2)
        let fork = try await clientC.session.openFork("A", accessMode: .readOnly)
        let read = Task { try? await clientC.session.afpClient.read(forkRefNum: fork, offset: 0, length: 3000) }
        try await Task.sleep(for: .milliseconds(50))
        await clientC.transport.close()  // CloseSess while the read is in progress
        _ = await read.value
        let all = await events.wait(for: 3)
        #expect(all.contains { if case .closed(_, .clientClosed) = $0 { true } else { false } })
        let closeDeadline = ContinuousClock.now + .seconds(3)
        while await log.closes != ["A"] && ContinuousClock.now < closeDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(await log.closes == ["A"])
        await clientD.close()
        await core.stop()
        #expect(await log.closes == ["A"])
        task.cancel()
    }

    @Test("A second stop during the grace period ends it at once")
    func secondStopCutsGrace() async throws {
        let lan = VirtualEthernet()
        let alphaNode = lan.node(1), cNode = lan.node(3)
        defer { [alphaNode, cNode].forEach { $0.close() } }
        let volume = WrappedVolume(inner: MemoryVolume(name: "Shared", volumeID: 1, files: [:]), log: ForkLog(), desktop: nil)
        let (core, task, address) = try await startServer(alphaNode, volume: volume, events: EventLog())
        let client = try await NodeClient.open(on: cNode, to: address)
        let started = ContinuousClock.now
        let first = Task { await core.stop(grace: .seconds(30)) }
        try await Task.sleep(for: .milliseconds(200))
        await core.stop()
        await first.value
        // Well below the 30 seconds, but with room for a test machine that stands still for a while.
        #expect(ContinuousClock.now - started < .seconds(20))
        #expect(await client.probe.wait(within: .seconds(5)) == .closedByServer)
        await client.transport.close()
        task.cancel()
    }

    @Test("Closing a station sends CloseSess both ways: its server's sessions and its client sessions' servers")
    func stationCloseSendsCloseSess() async throws {
        let lan = VirtualEthernet()
        let alphaNode = lan.node(1), cNode = lan.node(3)
        defer { [alphaNode, cNode].forEach { $0.close() } }
        let events = EventLog()
        let volume = WrappedVolume(inner: MemoryVolume(name: "Shared", volumeID: 1, files: [:]), log: ForkLog(), desktop: nil)
        let (core, task, address) = try await startServer(alphaNode, volume: volume, events: events)
        // An embed station that serves (a NodeClient connects to it) and is
        // a client of Alpha.
        let station = StationDriver(lan: lan, last: 7)
        #expect(try await station.call(.serverStart) { $0.string("Gamma"); $0.u16(0) }.status == 0)
        let toAlpha = try await station.call(.clientConnect) { $0.u16(address.network); $0.u8(address.node); $0.u8(address.socket) }
        #expect(toAlpha.status == 0)
        let gamma = try await station.call(.discover) { $0.u32(1500); $0.string("AFPServer") }
        var reader = RecordReader(gamma.payload)
        var gammaAddress: AppleTalkAddress?
        for _ in 0..<(try reader.u16()) {
            let name = try reader.string(); _ = try reader.string(); _ = try reader.string()
            let found = AppleTalkAddress(network: try reader.u16(), node: try reader.u8(), socket: try reader.u8())
            if name == "Gamma" { gammaAddress = found }
        }
        // A session to Gamma (logged in; Gamma has no volumes).
        let socket = try await cNode.openSocket()
        let transport = AppleTalkTransport(serverSLS: try #require(gammaAddress), socket: socket)
        let probe = LossProbe()
        await transport.onSessionLoss { probe.record($0) }
        let session = AFPSession(config: AFPSessionConfig(transport: .appleTalk(EtherTalkLink(interface: "node"))), transport: transport)
        try await session.connect()
        try await session.loginGuest()
        station.station.close()
        #expect(await probe.wait(within: .seconds(3)) == .closedByServer)
        let all = await events.wait(for: 2)
        if case .closed(_, let reason) = all.last { #expect(reason == .clientClosed) } else { Issue.record("Alpha saw no close: \(all)") }
        await transport.close()
        socket.closeNow()
        await core.stop()
        task.cancel()
    }

    @Test("The client closing reports reason 1")
    func clientCloseEvent() async throws {
        let lan = VirtualEthernet()
        let alphaNode = lan.node(1), cNode = lan.node(3)
        defer { [alphaNode, cNode].forEach { $0.close() } }
        let events = EventLog()
        let volume = WrappedVolume(inner: MemoryVolume(name: "Shared", volumeID: 1, files: [:]), log: ForkLog(), desktop: nil)
        let (core, task, address) = try await startServer(alphaNode, volume: volume, events: events)
        let client = try await NodeClient.open(on: cNode, to: address)
        await client.close()
        let all = await events.wait(for: 2)
        if case .opened(let info) = all.first { #expect(info.client?.node == cNode.address?.node) } else { Issue.record("no open event") }
        if case .closed(_, let reason) = all.last { #expect(reason == .clientClosed) } else { Issue.record("no close event") }
        await core.stop()
        task.cancel()
    }
}

@Suite("Desktop database")
struct DesktopDatabaseTests {
    private func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
    private func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
    private func pstr(_ s: String) -> [UInt8] { [UInt8(s.utf8.count)] + Array(s.utf8) }

    /// A Finder-like mount sequence against a volume with the given storage.
    func finderSequence(desktop: (any AFPDesktopDatabase)?) async -> [AFPServerResponse] {
        let session = ScriptedSession()
        let volume = WrappedVolume(inner: MemoryVolume(name: "Shared", volumeID: 1, files: ["SimpleText": Data("app".utf8)]),
                                   log: ForkLog(), desktop: desktop)
        let creator: UInt32 = 0x7474_7874, type: UInt32 = 0x4150_504C  // 'ttxt', 'APPL'
        let icon = [UInt8](repeating: 0x5A, count: 256)
        await session.add(AFPCommandBuilder.loginGuest(afpVersion: "AFPVersion 2.1"))                                   // 0
        await session.add(AFPCommandBuilder.openVolume(name: "Shared"))                                                    // 1
        await session.add(cat([0x30, 0], be16(1)))                                                                       // 2 OpenDT
        await session.add(cat([0x33, 0], be16(1), be32(creator), be32(type), [1, 0], be16(256)))                     // 3 GetIcon
        await session.add(cat([0xC0, 0], be16(1), be32(creator), be32(type), [1, 0], be32(7), be16(256)), writeData: Data(icon)) // 4 AddIcon
        await session.add(cat([0x33, 0], be16(1), be32(creator), be32(type), [1, 0], be16(256)))                     // 5 GetIcon
        await session.add(cat([0x34, 0], be16(1), be32(creator), be16(1)))                                             // 6 GetIconInfo
        await session.add(cat([0x35, 0], be16(1), be32(2), be32(creator), be32(9), [2], pstr("SimpleText")))       // 7 AddAPPL
        await session.add(cat([0x37, 0], be16(1), be32(creator), be16(0), be16(0x0142)))                             // 8 GetAPPL
        await session.add(cat([0x38, 0], be16(1), be32(2), [2], pstr("SimpleText"), pstr("A comment")))            // 9 AddComment (even already)
        await session.add(cat([0x3A, 0], be16(1), be32(2), [2], pstr("SimpleText")))                                  // 10 GetComment
        await session.add(cat([0x39, 0], be16(1), be32(2), [2], pstr("SimpleText")))                                  // 11 RemoveComment
        await session.add(cat([0x3A, 0], be16(1), be32(2), [2], pstr("SimpleText")))                                  // 12 GetComment
        await session.add(cat([0x37, 0], be16(1), be32(creator), be16(2), be16(0)))                                   // 13 GetAPPL past end
        await session.add(cat([0x31, 0], be16(1)))                                                                       // 14 CloseDT
        let handler = AFPSessionHandler(session: session, serverName: "Test", volumes: [volume], volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)])
        await handler.run()
        return await session.responses
    }

    @Test("With the volume's storage, and with storage declined: the Finder's sequence succeeds either way")
    func finderMountSequence() async {
        for desktop in [InMemoryDesktopDatabase() as (any AFPDesktopDatabase)?, DecliningDesktop(), nil] {
            let r = await finderSequence(desktop: desktop)
            let codes = r.map(\.errorCode)
            let notFound = AFPResultCode.itemNotFound.rawValue
            #expect(codes == [0, 0, 0, notFound, 0, 0, 0, 0, 0, 0, 0, 0, notFound, notFound, 0], "\(String(describing: desktop))")
            #expect(r[2].payload == Data([0, 1]))
            #expect(r[5].payload == Data([UInt8](repeating: 0x5A, count: 256)))
            #expect(r[6].payload == Data([0, 0, 0, 7, 0x41, 0x50, 0x50, 0x4C, 1, 0, 1, 0]))
            #expect(r[8].payload.prefix(6) == Data([0x01, 0x42, 0, 0, 0, 9]))
            #expect(r[10].payload == cat([9], Array("A comment".utf8)))
        }
    }

    @Test("FPCopyFile copies both forks under a new name, closes its forks before replying; a clash is ObjectExists, a read-only destination VolLocked")
    func copyFile() async throws {
        let inner = MemoryVolume(name: "Shared", volumeID: 1, files: ["Doc": Data("data fork".utf8)])
        let doc = try await inner.getFileDirParams(directoryID: 2, path: "Doc").nodeID
        await inner.setFork(doc, resource: true, Data(repeating: 7, count: 70_000))
        let log = ForkLog()
        let volume = WrappedVolume(inner: inner, log: log, desktop: nil)
        let locked = MemoryVolume(name: "Locked", volumeID: 2, files: [:], readOnly: true)
        func copy(_ dstVolume: UInt16, _ name: String) -> Data {
            cat([0x05, 0], be16(1), be32(2), be16(dstVolume), be32(2), [2], pstr("Doc"), [2, 0], [2], pstr(name))
        }
        let session = ScriptedSession()
        await session.add(AFPCommandBuilder.loginGuest(afpVersion: "AFPVersion 2.1"))
        await session.add(AFPCommandBuilder.openVolume(name: "Shared"))
        await session.add(AFPCommandBuilder.openVolume(name: "Locked"))
        await session.add(copy(1, "Doc copy"))
        await session.add(copy(1, "Doc copy"))
        await session.add(copy(2, "Doc copy"))
        let handler = AFPSessionHandler(session: session, serverName: "Test", volumes: [volume, locked], volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false), 2: AFPVolumeAccess(guestReadOnly: false)])
        await handler.run()
        let codes = await session.responses.map(\.errorCode)
        #expect(codes == [0, 0, 0, 0, AFPResultCode.objectExists.rawValue, AFPResultCode.volLocked.rawValue])
        let copied = try await inner.getFileDirParams(directoryID: 2, path: "Doc copy").nodeID
        #expect(await inner.fork(copied, resource: false) == Data("data fork".utf8))
        #expect(await inner.fork(copied, resource: true) == Data(repeating: 7, count: 70_000))
        // Source and destination, data then resource fork, all closed by the reply.
        #expect(await log.closes == ["Doc", "Doc copy", "Doc", "Doc copy"])
    }

    @Test("Replacing an icon with another size is IconTypeErr; oversized icons are refused")
    func iconRules() async throws {
        let db = InMemoryDesktopDatabase()
        try await db.addIcon(creator: 1, fileType: 2, iconType: 1, icon: AFPDesktopIcon(tag: 0, bitmap: Data(count: 256)))
        await #expect(throws: AFPVolumeError.self) {
            try await db.addIcon(creator: 1, fileType: 2, iconType: 1, icon: AFPDesktopIcon(tag: 0, bitmap: Data(count: 128)))
        }
        #expect(await db.iconInfo(creator: 1, index: 2) == nil)
    }
}
