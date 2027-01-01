// EmbedClientOpsTests.swift
// AFPSessionTests
//
// The embed station's client ops (0x2F-0x3F) and the attention event
// (0x84), driven by record against AFP servers on the in-process LAN: every
// UAM, volumes by reference, paging, ranged reads and writes over several
// ASP quanta, the namespace ops, server messages and shutdown attention, a
// server that stops answering, hostile records and replies, and no password
// in any log line.

import Foundation
import Testing
import TestSupport
import Logging
@testable import AFPServer
@testable import AFPProtocol
import AFPSession
@testable import AppleTalkCore
import AfterTalkEmbedKit
import Shared

// MARK: - A volume with folders, dates, Finder info and resource forks

actor TreeVolume: AFPServerVolume {
    struct Node {
        var id: UInt32
        var parent: UInt32
        var name: String
        var isDirectory: Bool
        var data = Data()
        var resource = Data()
        var attributes: UInt16 = 0
        var created: UInt32 = 0
        var modified: UInt32 = 0
        var backup: UInt32 = 0
        var finderInfo = Data(count: 32)
    }

    nonisolated let name: String
    nonisolated let volumeID: UInt16
    nonisolated let isReadOnly: Bool
    private var nodes: [UInt32: Node]
    private var nextID: UInt32 = 3
    /// A lying server: the data fork length it reports for a node.
    var reportedLength: [UInt32: Int64] = [:]
    private(set) var resourceOpens = 0
    func report(_ id: UInt32, length: Int64) { reportedLength[id] = length }

    init(name: String, volumeID: UInt16, readOnly: Bool = false) {
        self.name = name
        self.volumeID = volumeID
        self.isReadOnly = readOnly
        nodes = [2: Node(id: 2, parent: 1, name: name, isDirectory: true)]
    }

    @discardableResult
    func add(_ path: String, data: Data = Data(), resource: Data = Data(), directory: Bool = false,
             created: UInt32 = 0, modified: UInt32 = 0, finderInfo: Data = Data(count: 32)) -> UInt32 {
        var parent: UInt32 = 2
        let parts = path.split(separator: "/").map(String.init)
        for (index, part) in parts.enumerated() {
            let last = index == parts.count - 1
            if let existing = nodes.values.first(where: { $0.parent == parent && $0.name == part }) {
                parent = existing.id
                continue
            }
            var node = Node(id: nextID, parent: parent, name: part, isDirectory: !last || directory)
            if last {
                node.data = data
                node.resource = resource
                node.created = created
                node.modified = modified
                node.finderInfo = finderInfo
            }
            nodes[nextID] = node
            parent = nextID
            nextID += 1
        }
        return parent
    }

    func node(_ path: String) -> Node? {
        var current: UInt32 = 2
        for part in path.split(separator: "/") {
            guard let child = nodes.values.first(where: { $0.parent == current && $0.name == part }) else { return nil }
            current = child.id
        }
        return nodes[current]
    }

    private func resolve(_ directoryID: UInt32, _ path: String) throws -> Node {
        guard var node = nodes[directoryID] else { throw AFPVolumeError.dirNotFound }
        if path.isEmpty { return node }
        // One name element: the server never composes paths.
        guard let child = nodes.values.first(where: { $0.parent == node.id && $0.name == path }) else {
            throw AFPVolumeError.objectNotFound
        }
        node = child
        return node
    }

    private func info(_ node: Node) -> ServerFileInfo {
        var info = ServerFileInfo()
        info.nodeID = node.id
        info.parentDirectoryID = node.parent
        info.isDirectory = node.isDirectory
        info.name = node.name
        info.attributes = node.attributes
        info.creationDate = node.created
        info.modificationDate = node.modified
        info.finderInfo = node.finderInfo
        info.dataForkLength = reportedLength[node.id] ?? Int64(node.data.count)
        info.resourceForkLength = Int64(node.resource.count)
        info.offspringCount = UInt16(nodes.values.filter { $0.parent == node.id }.count)
        return info
    }

    func getVolumeInfo() async -> VolumeInfo {
        var info = VolumeInfo()
        info.creationDate = 0x2A00_0000
        info.modificationDate = 0xF000_0001  // negative as a signed AFP date
        info.totalBytes = 1 << 24
        info.freeBytes = 1 << 23
        return info
    }

    func enumerate(directoryID: UInt32, path: String) async throws -> [ServerFileInfo] {
        let directory = try resolve(directoryID, path)
        guard directory.isDirectory else { throw AFPVolumeError(.objectTypeErr) }
        return nodes.values.filter { $0.parent == directory.id }.sorted { $0.id < $1.id }.map(info)
    }

    func getFileDirParams(directoryID: UInt32, path: String) async throws -> ServerFileInfo {
        info(try resolve(directoryID, path))
    }

    func createFile(directoryID: UInt32, name: String) async throws {
        let directory = try resolve(directoryID, "")
        if nodes.values.contains(where: { $0.parent == directory.id && $0.name == name }) { throw AFPVolumeError.objectExists }
        nodes[nextID] = Node(id: nextID, parent: directory.id, name: name, isDirectory: false)
        nextID += 1
    }

    func createDirectory(directoryID: UInt32, name: String) async throws -> UInt32 {
        let directory = try resolve(directoryID, "")
        if nodes.values.contains(where: { $0.parent == directory.id && $0.name == name }) { throw AFPVolumeError.objectExists }
        nodes[nextID] = Node(id: nextID, parent: directory.id, name: name, isDirectory: true)
        nextID += 1
        return nextID - 1
    }

    func delete(directoryID: UInt32, path: String) async throws {
        let node = try resolve(directoryID, path)
        if nodes.values.contains(where: { $0.parent == node.id }) { throw AFPVolumeError.dirNotEmpty }
        nodes[node.id] = nil
    }

    func rename(directoryID: UInt32, oldPath: String, newName: String) async throws {
        let node = try resolve(directoryID, oldPath)
        if nodes.values.contains(where: { $0.parent == node.parent && $0.name == newName }) { throw AFPVolumeError.objectExists }
        nodes[node.id]?.name = newName
    }

    func move(directoryID: UInt32, path: String, to destinationID: UInt32, newName: String?) async throws {
        let node = try resolve(directoryID, path)
        let destination = try resolve(destinationID, "")
        let name = newName ?? node.name
        if nodes.values.contains(where: { $0.parent == destination.id && $0.name == name }) { throw AFPVolumeError.objectExists }
        nodes[node.id]?.parent = destination.id
        nodes[node.id]?.name = name
    }

    func setFileDirParams(directoryID: UInt32, path: String, params: SettableFileDirParams) async throws {
        let node = try resolve(directoryID, path)
        if params.bitmap & SettableFileDirParams.attributesBit != 0 { nodes[node.id]?.attributes = params.attributes }
        if params.bitmap & SettableFileDirParams.creationDateBit != 0 { nodes[node.id]?.created = params.creationDate }
        if params.bitmap & SettableFileDirParams.modificationDateBit != 0 { nodes[node.id]?.modified = params.modificationDate }
        if params.bitmap & SettableFileDirParams.backupDateBit != 0 { nodes[node.id]?.backup = params.backupDate }
        if params.bitmap & SettableFileDirParams.finderInfoBit != 0 { nodes[node.id]?.finderInfo = params.finderInfo }
    }

    func openFork(directoryID: UInt32, path: String, resourceFork: Bool, accessMode: UInt16) async throws -> any ForkHandle {
        let node = try resolve(directoryID, path)
        guard !node.isDirectory else { throw AFPVolumeError(.objectTypeErr) }
        if resourceFork { resourceOpens += 1 }
        return TreeFork(volume: self, nodeID: node.id, resource: resourceFork)
    }

    func fork(_ id: UInt32, resource: Bool) -> Data {
        resource ? nodes[id]?.resource ?? Data() : nodes[id]?.data ?? Data()
    }

    func setFork(_ id: UInt32, resource: Bool, _ data: Data) {
        if resource { nodes[id]?.resource = data } else { nodes[id]?.data = data }
    }
}

struct TreeFork: ForkHandle {
    let volume: TreeVolume
    let nodeID: UInt32
    let resource: Bool

    func read(offset: Int64, length: Int32) async throws -> Data {
        let data = await volume.fork(nodeID, resource: resource)
        let start = min(Int(offset), data.count)
        return data.subdata(in: start..<min(data.count, start + Int(length)))
    }

    func write(offset: Int64, data: Data) async throws -> Int64 {
        var fork = await volume.fork(nodeID, resource: resource)
        let end = Int(offset) + data.count
        if fork.count < end { fork.append(Data(count: end - fork.count)) }
        fork.replaceSubrange(Int(offset)..<end, with: data)
        await volume.setFork(nodeID, resource: resource, fork)
        return Int64(end)
    }

    func getLength() async -> Int64 { Int64(await volume.fork(nodeID, resource: resource).count) }

    func setLength(_ length: Int64) async throws {
        var fork = await volume.fork(nodeID, resource: resource)
        if fork.count > Int(length) { fork = fork.prefix(Int(length)) } else { fork.append(Data(count: Int(length) - fork.count)) }
        await volume.setFork(nodeID, resource: resource, fork)
    }

    func close() async throws {}
}

// MARK: - A configured server, a gate, a driver that keeps every event

/// Passes frames while open; closed, the station behind it is silent and
/// deaf (a hung or unplugged server).
final class LinkGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = true
    var open: Bool {
        get { lock.withLock { isOpen } }
        set { lock.withLock { isOpen = newValue } }
    }
}

/// An AFP server on its node's socket 250 with a configuration of the
/// test's choosing (users, guest policy, volume access).
struct ConfiguredServer {
    let node: AppleTalkNode
    let core: AFPServerCore
    let task: Task<Void, any Error>
    let address: AppleTalkAddress
    let gate: LinkGate

    static func start(
        on lan: VirtualEthernet, last: UInt8, name: String, volumes: [any AFPServerVolume],
        configure: (inout AFPServerConfig) -> Void = { _ in }
    ) async throws -> ConfiguredServer {
        let mac: [UInt8] = [0x02, 0, 0, 0, 1, last]
        let gate = LinkGate()
        let device = QueuedFrameDevice { frame in if gate.open { lan.forward(frame, from: mac) } }
        lan.add(mac: mac) { frame in if gate.open { device.deliver(frame) } }
        var limits = AppleTalkNode.Limits()
        limits.aarpProbeIntervalSeconds = 0.005
        let node = AppleTalkNode(device: device, mac: mac, limits: limits)
        let local = try await node.start()
        let socket = try await node.openSocket(250, capacity: 256)
        var config = AFPServerConfig(serverName: name, interface: "node", localNode: local.node, network: local.network)
        for volume in volumes { config.volumeAccess[volume.volumeID] = AFPVolumeAccess(guestReadOnly: false) }
        configure(&config)
        let core = try await AFPServerCore(config: config, volumes: volumes, ioFactory: { socket })
        try socket.registerNBPName(object: name, type: "AFPServer", zone: "*")
        let task = Task { try await core.start() }
        return ConfiguredServer(node: node, core: core, task: task, address: socket.address, gate: gate)
    }

    func stop() async {
        await core.stop()
        task.cancel()
        node.close()
    }
}

/// Like `StationDriver`, keeping every event the station raises.
final class OpsDriver: @unchecked Sendable {
    let station: EmbedStation
    private let lock = NSLock()
    private var recorded: [EmbedRecord] = []
    private var responseWaiters: [UInt32: CheckedContinuation<[UInt8]?, Never>] = [:]

    init(lan: VirtualEthernet, last: UInt8, maxWholeRead: Int = EmbedStation.maxWholeRead) {
        let mac: [UInt8] = [0x02, 0, 0, 0, 2, last]
        let box = OpsDriverBox()
        var options = EmbedStation.Options()
        options.node.aarpProbeIntervalSeconds = 0.005
        options.maxWholeRead = maxWholeRead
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
        if event.op == EmbedOp.responseReady.rawValue {
            let reqID = event.id
            let waiter: CheckedContinuation<[UInt8]?, Never>? = lock.withLock {
                responseWaiters.removeValue(forKey: reqID)
            }
            if let waiter {
                waiter.resume(returning: station.takeResponse(reqID))
            }
            return
        }
        lock.withLock { recorded.append(event) }
    }

    var events: [EmbedRecord] { lock.withLock { recorded } }

    func waitForEvent(_ op: EmbedOp, count: Int = 1, within limit: Duration = .seconds(10)) async -> [EmbedRecord] {
        let end = ContinuousClock.now + limit
        while ContinuousClock.now < end {
            let matching = events.filter { $0.op == op.rawValue }
            if matching.count >= count { return matching }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return events.filter { $0.op == op.rawValue }
    }

    func call(_ op: EmbedOp, _ fill: (inout RecordWriter) -> Void = { _ in }) async throws -> EmbedRecord {
        var writer = RecordWriter()
        fill(&writer)
        return try await call(raw: EmbedRecord(op: op, payload: writer.buffer).encoded())
    }

    func call(raw bytes: [UInt8]) async throws -> EmbedRecord {
        let id = station.request(bytes)
        guard id > 0 else { return EmbedRecord(op: 0, status: id) }
        let reqID = UInt32(id)
        if let immediate = station.takeResponse(reqID) {
            return try #require(EmbedRecord(decoding: immediate))
        }
        let response: [UInt8]? = await withCheckedContinuation { cont in
            let immediate: [UInt8]? = lock.withLock {
                if let ready = station.takeResponse(reqID) {
                    return ready
                }
                responseWaiters[reqID] = cont
                return nil
            }
            if let immediate {
                cont.resume(returning: immediate)
                return
            }
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(25))
                guard let self else { return }
                let timedOut: CheckedContinuation<[UInt8]?, Never>? = self.lock.withLock {
                    self.responseWaiters.removeValue(forKey: reqID)
                }
                timedOut?.resume(returning: self.station.takeResponse(reqID))
            }
        }
        guard let response else { throw EmbedTestError.noResponse }
        return try #require(EmbedRecord(decoding: response))
    }

    /// `timeout`: milliseconds without a packet from the server after which the session is lost.
    func connect(_ server: AppleTalkAddress, timeout: UInt32? = nil) async throws -> UInt32 {
        let r = try await call(.clientConnect) {
            $0.u16(server.network); $0.u8(server.node); $0.u8(server.socket)
            // An interval that does not fit twice in 32 bits must not stop the module.
            if let timeout { $0.u32(timeout == .max ? timeout : timeout / 4); $0.u32(timeout) }
        }
        try #require(r.status == 0)
        var reader = RecordReader(r.payload)
        return try reader.u32()
    }

    func login(_ handle: UInt32, _ uam: UInt8, user: String = "", password: [UInt8] = []) async throws -> Int32 {
        try await call(.clientLogin) {
            $0.u32(handle); $0.u8(uam); $0.string(user); $0.u8(UInt8(password.count)); $0.bytes(password)
        }.status
    }

    /// Opens a volume by reference; returns its ID.
    func openVolume(_ handle: UInt32, _ name: String, password: [UInt8] = []) async throws -> UInt16 {
        let r = try await call(.clientOpenVolumeRef) {
            $0.u32(handle); $0.string(name); $0.u8(UInt8(password.count)); $0.bytes(password)
        }
        try #require(r.status == 0, "open \(name): \(r.status)")
        var reader = RecordReader(r.payload)
        return try reader.u16()
    }

    func state(of handle: UInt32) async throws -> UInt8? {
        var reader = RecordReader(try await call(.clientSessions).payload)
        for _ in 0..<(try reader.u16()) {
            let h = try reader.u32(), state = try reader.u8()
            _ = try reader.u16(); _ = try reader.u8(); _ = try reader.u8(); _ = try reader.string()
            if h == handle { return state }
        }
        return nil
    }
}

final class OpsDriverBox: @unchecked Sendable {
    weak var driver: OpsDriver?
}

/// One entry of a `clientEnumerate`/`clientGetInfo` response.
struct OpsEntry: Equatable {
    var nodeID: UInt32, parentID: UInt32, isDirectory: Bool, attributes: UInt16
    var created: Int32, modified: Int32, backup: Int32
    var finderInfo: [UInt8]
    var dataLength: UInt32, resourceLength: UInt32, offspring: UInt16
    var ownerID: UInt32, groupID: UInt32, accessRights: UInt32
    var name: String

    init(_ r: inout RecordReader) throws {
        nodeID = try r.u32(); parentID = try r.u32(); isDirectory = try r.u8() & 1 != 0; attributes = try r.u16()
        created = try r.i32(); modified = try r.i32(); backup = try r.i32()
        finderInfo = try (0..<32).map { _ in try r.u8() }
        dataLength = try r.u32(); resourceLength = try r.u32(); offspring = try r.u16()
        ownerID = try r.u32(); groupID = try r.u32(); accessRights = try r.u32()
        name = try r.string()
    }

    static func list(_ record: EmbedRecord) throws -> [OpsEntry] {
        var r = RecordReader(record.payload)
        return try (0..<Int(try r.u16())).map { _ in try OpsEntry(&r) }
    }
}

private extension RecordWriter {
    mutating func target(_ handle: UInt32, _ volume: UInt16, _ directory: UInt32, _ name: String) {
        u32(handle); u16(volume); u32(directory); string(name)
    }
}

private let afpEpoch: TimeInterval = 946_684_800
private func afpNow() -> Int32 { Int32(Date().timeIntervalSince1970 - afpEpoch) }

// MARK: - Tests

@Suite("Embed client ops", .timeLimit(.minutes(1)))
struct EmbedClientOpsTests {
    static let users = [AFPServerUser(username: "Alice", password: "Tr0ub4!x")]
    static let password = Array("Tr0ub4!x".utf8)

    static func passwordServer(_ lan: VirtualEthernet, last: UInt8 = 1, volume: TreeVolume) async throws -> ConfiguredServer {
        try await ConfiguredServer.start(on: lan, last: last, name: "Alpha", volumes: [volume]) {
            $0.supportedUAMs = AFPServerUAM.allNames
            $0.allowGuest = false
            $0.users = users
        }
    }

    @Test("Every UAM: a wrong password fails with UserNotAuth and leaves the handle open; the right one logs in")
    func logins() async throws {
        let lan = VirtualEthernet()
        let volume = TreeVolume(name: "Shared", volumeID: 1)
        let alpha = try await Self.passwordServer(lan, volume: volume)
        let c = OpsDriver(lan: lan, last: 3)
        defer { c.station.close() }

        for uam: UInt8 in [1, 2, 3] {
            let handle = try await c.connect(alpha.address)
            // Not "Tr0ub4!y": DES ignores each key byte's low bit, so for
            // Randnum Exchange that is the same password.
            let wrong = try await c.login(handle, uam, user: "Alice", password: Array("Wrong!!1".utf8))
            #expect(wrong == AFPResultCode.userNotAuth.rawValue, "UAM \(uam)")
            #expect(try await c.state(of: handle) == EmbedSessionState.open.rawValue)
            #expect(try await c.login(handle, uam, user: "Alice", password: Self.password) == 0, "UAM \(uam)")
            // The legacy ops see the login too.
            let volumes = try await c.call(.clientVolumes) { $0.u32(handle) }
            #expect(volumes.status == 0)
            #expect(try await c.call(.clientOpenVolume) { $0.u32(handle); $0.string("Shared") }.status == 0)
            #expect(try await c.call(.clientDisconnect) { $0.u32(handle) }.status == 0)
        }

        let handle = try await c.connect(alpha.address)
        // Guests are refused by this server: its answer passes through.
        #expect(try await c.login(handle, 0) == AFPResultCode.badUAM.rawValue)
        // Nine password bytes, an unknown UAM, an unencodable user name.
        #expect(try await c.login(handle, 1, user: "Alice", password: Array("123456789".utf8)) == AFPResultCode.paramErr.rawValue)
        #expect(try await c.login(handle, 7, user: "Alice", password: Self.password) == AFPResultCode.paramErr.rawValue)
        #expect(try await c.login(handle, 1, user: "\u{2603}", password: Self.password) == AFPResultCode.paramErr.rawValue)
        // Still usable: the right login works after all that.
        #expect(try await c.login(handle, 3, user: "Alice", password: Self.password) == 0)
        await alpha.stop()
    }

    @Test("A guest server: No User Authent logs in")
    func guestLogin() async throws {
        let lan = VirtualEthernet()
        let alpha = try await ConfiguredServer.start(on: lan, last: 1, name: "Alpha", volumes: [TreeVolume(name: "Shared", volumeID: 1)])
        let c = OpsDriver(lan: lan, last: 3)
        defer { c.station.close() }
        let handle = try await c.connect(alpha.address)
        #expect(try await c.login(handle, 0) == 0)
        #expect(try await c.openVolume(handle, "Shared") == 1)
        _ = try await c.connect(alpha.address, timeout: .max)
        await alpha.stop()
    }

    @Test("clientRead returns at most maxWholeRead whole; a larger data fork fails with -4")
    func wholeReadIsCapped() async throws {
        // Default production cap is 16 MiB (`EmbedStation.maxWholeRead`); exercise the exact
        // same multi-quantum streaming cap logic with a 64 KiB (~14 ASP quanta) cap so strict
        // cooperative-pool and TSan runs stay fast without transferring 72,580 in-process frames.
        #expect(EmbedStation.maxWholeRead == 16 * 1024 * 1024)
        let testCap = 64 * 1024
        let lan = VirtualEthernet()
        let volume = TreeVolume(name: "Shared", volumeID: 1)
        await volume.add("Small", data: Data("small".utf8))
        await volume.add("Huge", data: Data(count: testCap + 1))
        let alpha = try await ConfiguredServer.start(on: lan, last: 1, name: "Alpha", volumes: [volume])
        let c = OpsDriver(lan: lan, last: 3, maxWholeRead: testCap)
        defer { c.station.close() }
        let handle = try await c.connect(alpha.address)
        #expect(try await c.login(handle, 0) == 0)
        #expect(try await c.call(.clientOpenVolume) { $0.u32(handle); $0.string("Shared") }.status == 0)
        #expect(try await c.call(.clientRead) { $0.u32(handle); $0.string("Small") }.payload == Array("small".utf8))
        #expect(try await c.call(.clientRead) { $0.u32(handle); $0.string("Huge") }.status == EmbedStatus.failed.rawValue)
        // A lying server: reports 10 bytes, holds more than the cap.
        let liar = await volume.add("Liar", data: Data(count: testCap + 5000))
        await volume.report(liar, length: 10)
        #expect(try await c.call(.clientRead) { $0.u32(handle); $0.string("Liar") }.status == EmbedStatus.failed.rawValue)
        // A huge resource fork is never read for clientRead.
        await volume.add("Big Resource", data: Data("tiny".utf8), resource: Data(count: 256 * 1024))
        #expect(try await c.call(.clientRead) { $0.u32(handle); $0.string("Big Resource") }.payload == Array("tiny".utf8))
        #expect(await volume.resourceOpens == 0)
        await alpha.stop()
    }

    @Test("ATP assembly is bounded: at most eight packets per response, a bounded number of responses at once")
    func atpAssemblyIsBounded() async {
        var assembler = ATPResponseAssembler()
        #expect(assembler.addPacket(sequence: 200, data: Data(count: 578), isEOM: true) == nil)
        #expect(assembler.packetCount == 0)
        // Responses to transactions we never sent are ignored outright.
        let io = ScriptedDatagramIO()
        let dispatcher = AppleTalkPacketDispatcher(io: io, sourceSocket: 130)
        await dispatcher.setServerSessionSocket(AppleTalkAddress(network: 0xFF00, node: 5, socket: 250))
        await dispatcher.start()
        // 1000 unrequested first packets of multi-packet responses.
        for tid in UInt16(1)...1000 {
            io.deliver(AppleTalkDatagram(sourceNet: 0xFF00, sourceNode: 5, sourceSocket: 250, destinationNet: 0xFF00, destinationNode: 9,
                                         destinationSocket: 130, protocolType: 3,
                                         payload: Data([0x80, 0, UInt8(tid >> 8), UInt8(tid & 0xFF), 0, 0, 0, 0] + [UInt8](repeating: 1, count: 578))))
        }
        try? await Task.sleep(for: .milliseconds(500))
        #expect(await dispatcher.assemblerCount == 0)
        await dispatcher.stop()
    }

    @Test("Volumes by reference: parameters, raw dates, server time, volume password, close")
    func volumeByReference() async throws {
        let lan = VirtualEthernet()
        let open = TreeVolume(name: "Shared", volumeID: 1)
        let secret = TreeVolume(name: "Secret", volumeID: 2)
        let alpha = try await ConfiguredServer.start(on: lan, last: 1, name: "Alpha", volumes: [open, secret]) {
            $0.volumeAccess[2] = AFPVolumeAccess(password: Array("vpw".utf8))
        }
        let c = OpsDriver(lan: lan, last: 3)
        defer { c.station.close() }
        let handle = try await c.connect(alpha.address)
        #expect(try await c.login(handle, 0) == 0)

        let r = try await c.call(.clientOpenVolumeRef) { $0.u32(handle); $0.string("Shared"); $0.u8(0) }
        #expect(r.status == 0)
        var reader = RecordReader(r.payload)
        #expect(try reader.u16() == 1)                      // volume ID
        #expect(try reader.u16() & 0x0003 == 0)             // not read-only, no password
        #expect(try reader.u16() == 2)                      // signature: fixed directory IDs
        #expect(try reader.i32() == 0x2A00_0000)            // created, raw
        #expect(try reader.i32() == Int32(bitPattern: 0xF000_0001))  // modified: a negative AFP date
        #expect(try reader.i32() == Int32.min)              // backup: never
        #expect(try reader.u32() == 1 << 23)
        #expect(try reader.u32() == 1 << 24)
        let serverTime = try reader.i32()
        #expect(abs(Int(serverTime) - Int(afpNow())) < 30)
        #expect(reader.remaining == 0)

        let noPassword = try await c.call(.clientOpenVolumeRef) { $0.u32(handle); $0.string("Secret"); $0.u8(0) }
        #expect(noPassword.status == AFPResultCode.accessDenied.rawValue)
        let wrong = try await c.call(.clientOpenVolumeRef) { $0.u32(handle); $0.string("Secret"); $0.u8(2); $0.bytes(Array("no".utf8)) }
        #expect(wrong.status == AFPResultCode.accessDenied.rawValue)
        let right = try await c.call(.clientOpenVolumeRef) { $0.u32(handle); $0.string("Secret"); $0.u8(3); $0.bytes(Array("vpw".utf8)) }
        #expect(right.status == 0)
        var rightReader = RecordReader(right.payload)
        #expect(try rightReader.u16() == 2)
        #expect(try rightReader.u16() & 0x0002 != 0)        // has a password

        let tooLong = try await c.call(.clientOpenVolumeRef) { $0.u32(handle); $0.string("Secret"); $0.u8(9); $0.bytes([UInt8](repeating: 1, count: 9)) }
        #expect(tooLong.status == AFPResultCode.paramErr.rawValue)
        let missing = try await c.call(.clientOpenVolumeRef) { $0.u32(handle); $0.string("Nope"); $0.u8(0) }
        #expect(missing.status == AFPResultCode.objectNotFound.rawValue)

        #expect(try await c.call(.clientCloseVolume) { $0.u32(handle); $0.u16(1) }.status == 0)
        // A closed volume is no longer a reference the server knows.
        let after = try await c.call(.clientGetInfo) { $0.target(handle, 1, 2, "") }
        #expect(after.status == AFPResultCode.paramErr.rawValue)
        await alpha.stop()
    }

    @Test("Enumerate pages through 60 entries by start index, count and reply size")
    func enumeratePaging() async throws {
        let lan = VirtualEthernet()
        let volume = TreeVolume(name: "Shared", volumeID: 1)
        let folder = await volume.add("Many", directory: true)
        for index in 0..<60 { await volume.add("Many/File \(index < 10 ? "0" : "")\(index)", data: Data(count: index)) }
        let alpha = try await ConfiguredServer.start(on: lan, last: 1, name: "Alpha", volumes: [volume])
        let c = OpsDriver(lan: lan, last: 3)
        defer { c.station.close() }
        let handle = try await c.connect(alpha.address)
        #expect(try await c.login(handle, 0) == 0)
        let vol = try await c.openVolume(handle, "Shared")

        // The root lists the folder with its offspring and access rights.
        let root = try OpsEntry.list(try await c.call(.clientEnumerate) {
            $0.target(handle, vol, 2, ""); $0.u16(1); $0.u16(10); $0.u16(0)
        })
        #expect(root.count == 1)
        #expect(root.first?.isDirectory == true)
        #expect(root.first?.offspring == 60)
        #expect(root.first?.nodeID == folder)
        #expect(root.first?.parentID == 2)
        #expect(root.first?.accessRights == 0x8707_0707)

        // Pages limited by a 1000-byte reply: each holds fewer than asked.
        var names: [String] = []
        var start: UInt16 = 1
        var pages = 0
        while pages < 100 {
            let page = try await c.call(.clientEnumerate) {
                $0.target(handle, vol, 2, "Many"); $0.u16(start); $0.u16(25); $0.u16(1000)
            }
            if page.status == AFPResultCode.objectNotFound.rawValue { break }
            #expect(page.status == 0)
            let entries = try OpsEntry.list(page)
            #expect(!entries.isEmpty && entries.count < 25)
            #expect(entries.allSatisfy { $0.parentID == folder && !$0.isDirectory })
            names += entries.map(\.name)
            start += UInt16(entries.count)
            pages += 1
        }
        #expect(names == (0..<60).map { "File \($0 < 10 ? "0" : "")\($0)" })
        #expect(pages >= 4)

        // Count is honoured; the directory may be named by ID with "".
        let ten = try OpsEntry.list(try await c.call(.clientEnumerate) { $0.target(handle, vol, folder, ""); $0.u16(11); $0.u16(10); $0.u16(0) })
        #expect(ten.map(\.name) == (10..<20).map { "File \($0)" })
        #expect(ten.map(\.dataLength) == (10..<20).map { UInt32($0) })
        // Past the end, start 0, and a reply too small for one entry.
        #expect(try await c.call(.clientEnumerate) { $0.target(handle, vol, folder, ""); $0.u16(61); $0.u16(10); $0.u16(0) }.status
                == AFPResultCode.objectNotFound.rawValue)
        #expect(try await c.call(.clientEnumerate) { $0.target(handle, vol, folder, ""); $0.u16(0); $0.u16(10); $0.u16(0) }.status
                == AFPResultCode.paramErr.rawValue)
        #expect(try await c.call(.clientEnumerate) { $0.target(handle, vol, folder, ""); $0.u16(1); $0.u16(10); $0.u16(20) }.status
                == AFPResultCode.paramErr.rawValue)
        await alpha.stop()
    }

    @Test("Get info: fields, raw dates, Finder info, MacRoman names, name checks")
    func getInfo() async throws {
        let lan = VirtualEthernet()
        let volume = TreeVolume(name: "Shared", volumeID: 1)
        var finder = Data(count: 32)
        finder.replaceSubrange(0..<8, with: Array("TEXTttxt".utf8))
        let id = await volume.add("Caf\u{E9}", data: Data(count: 1234), resource: Data(count: 77),
                                  created: 0x1000, modified: 0xFFFF_FF00, finderInfo: finder)
        let alpha = try await ConfiguredServer.start(on: lan, last: 1, name: "Alpha", volumes: [volume])
        let c = OpsDriver(lan: lan, last: 3)
        defer { c.station.close() }
        let handle = try await c.connect(alpha.address)
        #expect(try await c.login(handle, 0) == 0)
        let vol = try await c.openVolume(handle, "Shared")

        let r = try await c.call(.clientGetInfo) { $0.target(handle, vol, 2, "Caf\u{E9}") }
        #expect(r.status == 0)
        var reader = RecordReader(r.payload)
        let entry = try OpsEntry(&reader)
        #expect(entry.nodeID == id && entry.parentID == 2 && !entry.isDirectory)
        #expect(entry.created == 0x1000)
        #expect(entry.modified == -256)
        #expect(entry.backup == Int32.min)
        #expect(entry.finderInfo == [UInt8](finder))
        #expect(entry.dataLength == 1234 && entry.resourceLength == 77)
        #expect(entry.name == "Caf\u{E9}")

        let rootRecord = try await c.call(.clientGetInfo) { $0.target(handle, vol, 2, "") }
        var rootReader = RecordReader(rootRecord.payload)
        let root = try OpsEntry(&rootReader)
        #expect(root.nodeID == 2 && root.parentID == 1 && root.isDirectory && root.name == "Shared")

        let snowman = try await c.call(.clientGetInfo) { $0.target(handle, vol, 2, "\u{2603}") }
        #expect(snowman.status == AFPResultCode.paramErr.rawValue)
        let long = try await c.call(.clientGetInfo) { $0.target(handle, vol, 2, String(repeating: "x", count: 32)) }
        #expect(long.status == AFPResultCode.paramErr.rawValue)
        let nul = try await c.call(.clientGetInfo) { $0.target(handle, vol, 2, "a\u{0}b") }
        #expect(nul.status == AFPResultCode.paramErr.rawValue)
        let missing = try await c.call(.clientGetInfo) { $0.target(handle, vol, 2, "Nope") }
        #expect(missing.status == AFPResultCode.objectNotFound.rawValue)
        await alpha.stop()
    }

    @Test("Ranged reads of both forks across several quanta, at odd offsets, at and past the end")
    func rangedReads() async throws {
        let lan = VirtualEthernet()
        let volume = TreeVolume(name: "Shared", volumeID: 1)
        let data = Data((0..<20_000).map { UInt8(($0 * 7 + 3) & 0xFF) })
        let resource = Data((0..<20_000).map { UInt8(($0 * 13 + 1) & 0xFF) })
        let exact = Data((0..<(2 * AFPWire.quantum)).map { UInt8($0 & 0xFF) })
        await volume.add("Doc", data: data, resource: resource)
        await volume.add("Exact", data: exact)
        let alpha = try await ConfiguredServer.start(on: lan, last: 1, name: "Alpha", volumes: [volume])
        let c = OpsDriver(lan: lan, last: 3)
        defer { c.station.close() }
        let handle = try await c.connect(alpha.address)
        #expect(try await c.login(handle, 0) == 0)
        let vol = try await c.openVolume(handle, "Shared")

        func open(_ name: String, resource: Bool) async throws -> (UInt16, UInt32) {
            let r = try await c.call(.clientForkOpen) { $0.target(handle, vol, 2, name); $0.u8(resource ? 1 : 0); $0.u16(1) }
            try #require(r.status == 0)
            var reader = RecordReader(r.payload)
            return (try reader.u16(), try reader.u32())
        }
        func read(_ fork: UInt16, _ offset: UInt32, _ length: UInt32) async throws -> EmbedRecord {
            try await c.call(.clientForkRead) { $0.u32(handle); $0.u16(fork); $0.u32(offset); $0.u32(length) }
        }

        let (dataFork, dataLength) = try await open("Doc", resource: false)
        #expect(dataLength == 20_000)
        #expect(try await read(dataFork, 7, 13_001).payload == Array(data[7..<13_008]))
        #expect(try await read(dataFork, 0, 20_000).payload == Array(data))
        let tail = try await read(dataFork, 19_990, 100)
        #expect(tail.status == 0 && tail.payload == Array(data[19_990...]))
        let atEnd = try await read(dataFork, 20_000, 10)
        #expect(atEnd.status == 0 && atEnd.payload.isEmpty)

        let (rsrcFork, rsrcLength) = try await open("Doc", resource: true)
        #expect(rsrcLength == 20_000)
        #expect(try await read(rsrcFork, 4_623, 9_999).payload == Array(resource[4_623..<14_622]))

        let (exactFork, _) = try await open("Exact", resource: false)
        #expect(try await read(exactFork, 0, 10_000).payload == Array(exact))

        // Limits: more than 1 MiB, past Int32.max, an unknown fork.
        #expect(try await read(dataFork, 0, (1 << 20) + 1).status == AFPResultCode.paramErr.rawValue)
        #expect(try await read(dataFork, UInt32(Int32.max) - 10, 100).status == AFPResultCode.paramErr.rawValue)
        #expect(try await read(dataFork, 0xFFFF_FFFF, 1).status == AFPResultCode.paramErr.rawValue)
        #expect(try await read(999, 0, 10).status == AFPResultCode.paramErr.rawValue)
        for fork in [dataFork, rsrcFork, exactFork] {
            #expect(try await c.call(.clientCloseFork) { $0.u32(handle); $0.u16(fork) }.status == 0)
        }
        await alpha.stop()
    }

    @Test("Writes larger than a quantum, set length on either fork, flush; a read-only fork refuses")
    func writes() async throws {
        let lan = VirtualEthernet()
        let volume = TreeVolume(name: "Shared", volumeID: 1)
        await volume.add("Old", data: Data("old".utf8))
        let alpha = try await ConfiguredServer.start(on: lan, last: 1, name: "Alpha", volumes: [volume])
        let c = OpsDriver(lan: lan, last: 3)
        defer { c.station.close() }
        let handle = try await c.connect(alpha.address)
        #expect(try await c.login(handle, 0) == 0)
        let vol = try await c.openVolume(handle, "Shared")

        #expect(try await c.call(.clientCreateFile) { $0.target(handle, vol, 2, "New") }.status == 0)
        #expect(try await c.call(.clientCreateFile) { $0.target(handle, vol, 2, "New") }.status == AFPResultCode.objectExists.rawValue)
        func open(_ name: String, resource: Bool, mode: UInt16) async throws -> UInt16 {
            let r = try await c.call(.clientForkOpen) { $0.target(handle, vol, 2, name); $0.u8(resource ? 1 : 0); $0.u16(mode) }
            try #require(r.status == 0)
            var reader = RecordReader(r.payload)
            return try reader.u16()
        }
        let payload = (0..<10_000).map { UInt8(($0 * 31) & 0xFF) }
        let fork = try await open("New", resource: false, mode: 3)
        let written = try await c.call(.clientForkWrite) { $0.u32(handle); $0.u16(fork); $0.u32(0); $0.bytes(payload) }
        #expect(written.status == 0)
        var reader = RecordReader(written.payload)
        #expect(try reader.u32() == 10_000)
        let patch = try await c.call(.clientForkWrite) { $0.u32(handle); $0.u16(fork); $0.u32(3); $0.bytes([9, 9, 9, 9, 9]) }
        var patchReader = RecordReader(patch.payload)
        #expect(try patchReader.u32() == 8)
        var expected = payload
        expected.replaceSubrange(3..<8, with: [9, 9, 9, 9, 9])
        #expect(await volume.node("New")?.data == Data(expected))
        #expect(try await c.call(.clientForkFlush) { $0.u32(handle); $0.u16(fork) }.status == 0)
        #expect(try await c.call(.clientForkSetLength) { $0.u32(handle); $0.u16(fork); $0.u32(4_000) }.status == 0)
        #expect(await volume.node("New")?.data.count == 4_000)
        #expect(try await c.call(.clientForkSetLength) { $0.u32(handle); $0.u16(fork); $0.u32(0x8000_0000) }.status
                == AFPResultCode.paramErr.rawValue)

        let rsrc = try await open("New", resource: true, mode: 3)
        let rsrcWrite = try await c.call(.clientForkWrite) { $0.u32(handle); $0.u16(rsrc); $0.u32(0); $0.bytes(payload.prefix(6_000)) }
        #expect(rsrcWrite.status == 0)
        #expect(try await c.call(.clientForkSetLength) { $0.u32(handle); $0.u16(rsrc); $0.u32(100) }.status == 0)
        #expect(await volume.node("New")?.resource == Data(payload.prefix(100)))
        #expect(await volume.node("New")?.data.count == 4_000)

        let readOnly = try await open("Old", resource: false, mode: 1)
        let refused = try await c.call(.clientForkWrite) { $0.u32(handle); $0.u16(readOnly); $0.u32(0); $0.bytes([1]) }
        #expect(refused.status == AFPResultCode.accessDenied.rawValue)
        #expect(await volume.node("Old")?.data == Data("old".utf8))
        let tooBig = try await c.call(.clientForkWrite) { $0.u32(handle); $0.u16(fork); $0.u32(0); $0.bytes([UInt8](repeating: 0, count: (1 << 20) + 1)) }
        #expect(tooBig.status == AFPResultCode.paramErr.rawValue)
        await alpha.stop()
    }

    @Test("Create, rename, move between folders, set info, delete")
    func namespace() async throws {
        let lan = VirtualEthernet()
        let volume = TreeVolume(name: "Shared", volumeID: 1)
        await volume.add("Doc", data: Data("doc".utf8))
        let alpha = try await ConfiguredServer.start(on: lan, last: 1, name: "Alpha", volumes: [volume])
        let c = OpsDriver(lan: lan, last: 3)
        defer { c.station.close() }
        let handle = try await c.connect(alpha.address)
        #expect(try await c.login(handle, 0) == 0)
        let vol = try await c.openVolume(handle, "Shared")

        func mkdir(_ directory: UInt32, _ name: String) async throws -> UInt32 {
            let r = try await c.call(.clientCreateDir) { $0.target(handle, vol, directory, name) }
            try #require(r.status == 0)
            var reader = RecordReader(r.payload)
            return try reader.u32()
        }
        let a = try await mkdir(2, "A")
        let b = try await mkdir(2, "B")
        #expect(a != b)
        #expect(try await c.call(.clientCreateFile) { $0.target(handle, vol, a, "Inside") }.status == 0)
        #expect(await volume.node("A/Inside") != nil)

        #expect(try await c.call(.clientRenameItem) { $0.target(handle, vol, 2, "Doc"); $0.string("Doc 2") }.status == 0)
        #expect(await volume.node("Doc 2") != nil)
        #expect(try await c.call(.clientRenameItem) { $0.target(handle, vol, 2, "Doc 2"); $0.string("") }.status
                == AFPResultCode.paramErr.rawValue)

        // Move keeping the name, then move and rename.
        #expect(try await c.call(.clientMove) { $0.target(handle, vol, 2, "Doc 2"); $0.u32(a); $0.string("") }.status == 0)
        #expect(await volume.node("A/Doc 2")?.data == Data("doc".utf8))
        #expect(try await c.call(.clientMove) { $0.target(handle, vol, a, "Doc 2"); $0.u32(b); $0.string("Moved") }.status == 0)
        #expect(await volume.node("B/Moved")?.data == Data("doc".utf8))
        #expect(await volume.node("A/Doc 2") == nil)

        // Set info: attributes, three dates, Finder info.
        var finder = [UInt8](repeating: 0, count: 32)
        finder.replaceSubrange(0..<8, with: Array("APPLMOSS".utf8))
        let set = try await c.call(.clientSetInfo) {
            $0.target(handle, vol, b, "Moved"); $0.u16(0x003D); $0.u16(0x0001)
            $0.i32(-5); $0.i32(123_456); $0.i32(7); $0.bytes(finder)
        }
        #expect(set.status == 0)
        let moved = await volume.node("B/Moved")
        #expect(moved?.created == UInt32(bitPattern: -5))
        #expect(moved?.modified == 123_456)
        #expect(moved?.backup == 7)
        #expect(moved?.attributes == 0x0001)
        #expect(moved.map { [UInt8]($0.finderInfo) } == finder)
        var infoReader = RecordReader(try await c.call(.clientGetInfo) { $0.target(handle, vol, b, "Moved") }.payload)
        let info = try OpsEntry(&infoReader)
        #expect(info.created == -5 && info.modified == 123_456 && info.finderInfo == finder)
        // Only settable bits, and at least one.
        for bitmap: UInt16 in [0, 0x0002, 0x0040] {
            let r = try await c.call(.clientSetInfo) {
                $0.target(handle, vol, b, "Moved"); $0.u16(bitmap); $0.u16(0); $0.i32(0); $0.i32(0); $0.i32(0); $0.bytes(finder)
            }
            #expect(r.status == AFPResultCode.paramErr.rawValue)
        }

        // Delete: a non-empty folder refuses, an empty one goes.
        #expect(try await c.call(.clientDeleteItem) { $0.target(handle, vol, 2, "A") }.status == AFPResultCode.dirNotEmpty.rawValue)
        #expect(try await c.call(.clientDeleteItem) { $0.target(handle, vol, a, "Inside") }.status == 0)
        #expect(try await c.call(.clientDeleteItem) { $0.target(handle, vol, 2, "A") }.status == 0)
        #expect(await volume.node("A") == nil)
        await alpha.stop()
    }

    @Test("Server message and shutdown attention: one event each, the message readable, then sessionLost")
    func attention() async throws {
        let lan = VirtualEthernet()
        let alpha = try await ConfiguredServer.start(on: lan, last: 1, name: "Alpha", volumes: [TreeVolume(name: "Shared", volumeID: 1)])
        let c = OpsDriver(lan: lan, last: 3)
        defer { c.station.close() }
        let handle = try await c.connect(alpha.address)
        #expect(try await c.login(handle, 0) == 0)

        #expect(await alpha.core.sendServerMessage("Lunch at noon") == 1)
        let first = await c.waitForEvent(.clientAttention)
        try #require(first.count == 1)
        var reader = RecordReader(first[0].payload)
        #expect(first[0].status == 0 && first[0].id == 0)
        #expect(try reader.u32() == handle)
        #expect(try reader.u16() == 0x2000)
        #expect(try reader.u16() == 0)
        #expect(try reader.u8() == EmbedAttentionFlags.serverMessage.rawValue)
        let message = try await c.call(.clientGetServerMessage) { $0.u32(handle) }
        var messageReader = RecordReader(message.payload)
        #expect(message.status == 0)
        #expect(try messageReader.string() == "Lunch at noon")

        let core = alpha.core
        let stopping = Task { await core.stop(grace: .seconds(2), message: "bye") }
        let second = await c.waitForEvent(.clientAttention, count: 2)
        try #require(second.count == 2)
        var shutdown = RecordReader(second[1].payload)
        #expect(try shutdown.u32() == handle)
        #expect(try shutdown.u16() == 0xA000)  // under a minute left: 0 minutes
        #expect(try shutdown.u16() == 0)
        #expect(try shutdown.u8() == (EmbedAttentionFlags.shutdown.rawValue | EmbedAttentionFlags.serverMessage.rawValue))
        var byeReader = RecordReader(try await c.call(.clientGetServerMessage) { $0.u32(handle) }.payload)
        #expect(try byeReader.string() == "bye")

        let lost = await c.waitForEvent(.sessionLost, within: .seconds(10))
        #expect(lost.count == 1)
        await stopping.value
        // Order: both attentions came before the loss; none after it.
        let order = c.events.map(\.op)
        #expect(order == [EmbedOp.clientAttention.rawValue, EmbedOp.clientAttention.rawValue, EmbedOp.sessionLost.rawValue])
        alpha.node.close()
    }

    @Test("Malformed records, unknown and released handles: defined statuses for every new op")
    func hostileRecords() async throws {
        let lan = VirtualEthernet()
        let alpha = try await ConfiguredServer.start(on: lan, last: 1, name: "Alpha", volumes: [TreeVolume(name: "Shared", volumeID: 1)])
        let c = OpsDriver(lan: lan, last: 3)
        defer { c.station.close() }
        let ops: [EmbedOp] = (0x2F...0x3F).compactMap { EmbedOp(rawValue: UInt16($0)) }
        #expect(ops.count == 17)
        for op in ops {
            #expect(try await c.call(op) { $0.u32(0xDEAD); $0.bytes([UInt8](repeating: 0, count: 64)) }.status
                    == EmbedStatus.noSession.rawValue, "op \(op)")
            #expect(try await c.call(op).status == EmbedStatus.malformed.rawValue, "op \(op)")
        }
        let handle = try await c.connect(alpha.address)
        #expect(try await c.login(handle, 0) == 0)
        let vol = try await c.openVolume(handle, "Shared")
        // Truncated payloads after a valid handle.
        for op in ops where op != .clientGetServerMessage {
            #expect(try await c.call(op) { $0.u32(handle); $0.u8(1) }.status == EmbedStatus.malformed.rawValue, "op \(op)")
        }
        // A length field that disagrees with the record.
        var bad = EmbedRecord(op: .clientGetInfo, payload: [1, 2, 3]).encoded()
        bad[0] = 99
        #expect(c.station.request(bad) == EmbedStatus.malformed.rawValue)
        #expect(c.station.request(EmbedRecord(op: 0x0090).encoded()) == EmbedStatus.unknownOp.rawValue)
        _ = vol
        #expect(try await c.call(.clientDisconnect) { $0.u32(handle) }.status == 0)
        #expect(try await c.call(.clientGetInfo) { $0.target(handle, 1, 2, "") }.status == EmbedStatus.noSession.rawValue)
        await alpha.stop()
    }

    @Test("A server that goes silent loses its session and fails its request; another session keeps working", .timeLimit(.minutes(1)))
    func hungServer() async throws {
        let lan = VirtualEthernet()
        let alpha = try await ConfiguredServer.start(on: lan, last: 1, name: "Alpha", volumes: [TreeVolume(name: "Shared", volumeID: 1)])
        let betaVolume = TreeVolume(name: "Shared", volumeID: 1)
        await betaVolume.add("B", data: Data("beta".utf8))
        let beta = try await ConfiguredServer.start(on: lan, last: 2, name: "Beta", volumes: [betaVolume])
        let c = OpsDriver(lan: lan, last: 3)
        defer { c.station.close() }
        let hA = try await c.connect(alpha.address, timeout: 6000)
        let hB = try await c.connect(beta.address)
        for handle in [hA, hB] { #expect(try await c.login(handle, 0) == 0) }
        let volA = try await c.openVolume(hA, "Shared")
        let volB = try await c.openVolume(hB, "Shared")

        alpha.gate.open = false
        let started = ContinuousClock.now
        async let hung = c.call(.clientGetInfo) { $0.target(hA, volA, 2, "") }
        // Beta answers while Alpha's request waits.
        let quick = ContinuousClock.now
        let info = try await c.call(.clientGetInfo) { $0.target(hB, volB, 2, "B") }
        #expect(info.status == 0)
        #expect(ContinuousClock.now - quick < .seconds(3))
        let result = try await hung
        // Commands are retried for as long as the session lives (Inside AppleTalk, 2nd Ed., Ch. 11).
        #expect(result.status == EmbedStatus.sessionLost.rawValue)
        #expect(ContinuousClock.now - started > .seconds(4))
        alpha.gate.open = true
        await alpha.stop()
        await beta.stop()
    }
}

// MARK: - Parsers and the dispatcher, without a server

@Suite("Embed client ops: hostile replies and attention retransmissions")
struct EmbedClientWireTests {
    /// An FPEnumerate reply holding `entries` (already length-prefixed).
    private func enumerateReply(count: UInt16, _ entries: [UInt8]) -> [UInt8] {
        [0x07, 0x7F, 0x1F, 0x7F, UInt8(count >> 8), UInt8(count & 0xFF)] + entries
    }

    @Test("Hostile FPEnumerate and FPGetFileDirParms replies are ParamErr or stop, never a trap")
    func hostileReplies() throws {
        // A well-formed file entry: flag, 64 bytes of parameters, a name.
        var params = [UInt8](repeating: 0, count: 64)
        params[50] = 0; params[51] = 64  // long name offset, after attributes … Finder info
        let good: [UInt8] = [70, 0x00] + params + [3] + Array("abc".utf8)
        #expect(good.count == 70)
        let parsed = try AFPWire.parseEnumerate(enumerateReply(count: 1, good))
        #expect(parsed.count == 1 && parsed[0].name == Array("abc".utf8))

        func rejects(_ reply: [UInt8]) -> Bool {
            do { _ = try AFPWire.parseEnumerate(reply); return false } catch { return true }
        }
        #expect(rejects(enumerateReply(count: 1, [0, 0])))                 // length 0
        #expect(rejects(enumerateReply(count: 1, [1, 0])))                 // length 1
        #expect(rejects(enumerateReply(count: 1, Array(good.prefix(40))))) // truncated
        var farName = good; farName[53] = 200                              // name offset past the entry
        #expect(rejects(enumerateReply(count: 1, farName)))
        var zeroName = good; zeroName[53] = 0                              // name offset 0
        #expect(rejects(enumerateReply(count: 1, zeroName)))
        var longName = good; longName[66] = 200                            // name longer than the entry
        #expect(rejects(enumerateReply(count: 1, longName)))
        #expect(rejects([0x00, 0x01, 0x1F, 0x7F, 0, 1] + good))           // not the bitmap asked for
        #expect(rejects([0x07]))
        // A count larger than what arrived stops at what arrived.
        #expect(try AFPWire.parseEnumerate(enumerateReply(count: 0xFFFF, good + good)).count == 2)

        // Random replies, with valid headers and without: no traps.
        var rng = SeededGenerator(seed: 0xA7F1)
        for round in 0..<5_000 {
            let size = Int(rng.next() % 300)
            var bytes = (0..<size).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
            if round % 2 == 0, bytes.count >= 6 { bytes.replaceSubrange(0..<4, with: [0x07, 0x7F, 0x1F, 0x7F]) }
            _ = try? AFPWire.parseEnumerate(bytes)
            _ = try? AFPWire.parseFileDirParams(bytes)
            _ = try? AFPWire.parseOpenVolume(bytes)
            _ = try? AFPWire.parseOpenFork(bytes, resource: round % 3 == 0)
            _ = try? AFPWire.parseServerMessage(bytes)
            _ = try? AFPWire.parseChallenge(bytes)
            _ = try? AFPWire.parseWriteEnd(bytes)
        }
    }

    @Test("Names: MacRoman, 1-31 bytes, no NUL, nothing replaced")
    func names() throws {
        #expect(try AFPWire.name("Caf\u{E9}") == [0x43, 0x61, 0x66, 0x8E])
        #expect(throws: (any Error).self) { try AFPWire.name("") }
        #expect(try AFPWire.name("", minimum: 0) == [])
        #expect(throws: (any Error).self) { try AFPWire.name("\u{2603}") }
        #expect(throws: (any Error).self) { try AFPWire.name(String(repeating: "a", count: 32)) }
        #expect(throws: (any Error).self) { try AFPWire.name("a\u{0}") }
    }

    @Test("Login blocks follow AFP 2.1: no pad after FPLogin's command, the password at an even offset")
    func loginLayout() {
        let block = AFPWire.login(version: "AFPVersion 2.1", uam: "Cleartxt Passwrd", user: Array("Al".utf8), password: [1, 2])
        // 1 + 15 + 17 + 3 = 36: even, so no pad before the password.
        #expect(block.prefix(2) == [0x12, 14])
        #expect(block.count == 44)
        #expect(Array(block.suffix(8)) == [1, 2, 0, 0, 0, 0, 0, 0])
        let odd = AFPWire.login(version: "AFPVersion 2.1", uam: "Cleartxt Passwrd", user: Array("Bob".utf8), password: [7])
        #expect(odd.count == 46 && odd[37] == 0 && odd[38] == 7)
        #expect(AFPWire.loginCont(id: 0x1234, answer: [UInt8](repeating: 9, count: 8), clientRandom: nil).prefix(4) == [0x13, 0, 0x12, 0x34])
        #expect(AFPWire.desKey([0x81, 0x41], shift: true) == [0x02, 0x82, 0, 0, 0, 0, 0, 0])
    }

    @Test("An Attention retransmitted with the same TID is answered twice and reported once; a forged one is dropped")
    func attentionRetransmissions() async throws {
        let io = ScriptedDatagramIO()
        let dispatcher = AppleTalkPacketDispatcher(io: io, sourceSocket: 130)
        await dispatcher.setSessionID(7)
        await dispatcher.setServerSessionSocket(AppleTalkAddress(network: 0xFF00, node: 5, socket: 250))
        await dispatcher.registerBackgroundHandler(AttentionHandler())
        let codes = CodeLog()
        await dispatcher.onAttention { codes.add($0) }
        await dispatcher.start()
        defer { Task { await dispatcher.stop() } }
        func attention(tid: UInt16, session: UInt8 = 7, node: UInt8 = 5, socket: UInt8 = 250, code: UInt16 = 0x8005) -> AppleTalkDatagram {
            AppleTalkDatagram(sourceNet: 0xFF00, sourceNode: node, sourceSocket: socket, destinationNet: 0xFF00, destinationNode: 9,
                              destinationSocket: 130, protocolType: 3,
                              payload: Data([0x40, 0x01, UInt8(tid >> 8), UInt8(tid & 0xFF), 8, session, UInt8(code >> 8), UInt8(code & 0xFF)]))
        }
        io.deliver(attention(tid: 0x1111))
        io.deliver(attention(tid: 0x1111))
        io.deliver(attention(tid: 0x2222, session: 8))          // another session
        io.deliver(attention(tid: 0x3333, node: 6))             // forged from a different node
        io.deliver(attention(tid: 0x4444, socket: 251, code: 0x2000)) // valid server ephemeral socket (Inside AppleTalk Ch. 9 p. 9-17)
        let end = ContinuousClock.now + .seconds(10)
        while io.sent.count < 3, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(100))
        try #require(io.sent.count == 3)
        // First two replies go back to socket 250; third goes back to the server's ephemeral socket 251.
        #expect(io.sent[0].0 == AppleTalkAddress(network: 0xFF00, node: 5, socket: 250))
        #expect(io.sent[1].0 == AppleTalkAddress(network: 0xFF00, node: 5, socket: 250))
        #expect(io.sent[2].0 == AppleTalkAddress(network: 0xFF00, node: 5, socket: 251))
        // Each reply is an ATP response (function TResp) with zero user bytes.
        #expect(io.sent.allSatisfy { $0.1.count == 8 && $0.1[0] & 0xC0 == 0x80 && $0.1[4...7].allSatisfy { $0 == 0 } })
        #expect(codes.all == [0x8005, 0x2000])
    }
}

final class CodeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var codes: [UInt16] = []
    func add(_ code: UInt16) { lock.withLock { codes.append(code) } }
    var all: [UInt16] { lock.withLock { codes } }
}

struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state >> 11 ^ state
    }
}
