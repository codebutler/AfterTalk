// TwoStationLoopbackTests.swift
// AFPSessionTests
//
// The AFP client and the AFP server on one in-process Ethernet segment:
// two stations, each a LocalAppleTalkService over a QueuedFrameDevice, joined
// by a small switch. Exercises AARP, NBP, ATP, ASP and AFP end to end with no
// raw-socket privileges, the same way an embedder's virtual LAN does.

import Foundation
import Testing
@testable import AFPServer
import AFPProtocol
import AFPSession
import AppleTalkCore
import Shared

/// Forwards each frame to the station with that destination MAC, and
/// multicast/broadcast frames to every other station.
final class TestEthernetSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var ports: [(mac: [UInt8], device: QueuedFrameDevice)] = []

    func port(mac: [UInt8]) -> QueuedFrameDevice {
        let device = QueuedFrameDevice { [weak self] frame in self?.forward(frame, from: mac) }
        lock.withLock { ports.append((mac, device)) }
        return device
    }

    private func forward(_ frame: Data, from source: [UInt8]) {
        guard frame.count >= 14 else { return }
        let destination = Array(frame.prefix(6))
        let multicast = destination[0] & 0x01 != 0
        let targets = lock.withLock { ports.filter { $0.mac != source && (multicast || $0.mac == destination) } }
        for port in targets { port.device.deliver(frame) }
    }
}

/// An AFP volume held in memory: node 2 is the root; a path is one name
/// element relative to a directory ID, as the server passes them.
actor MemoryVolume: AFPServerVolume {
    struct Node {
        var id: UInt32
        var parent: UInt32
        var name: String
        var isDirectory: Bool
        var data = Data()
        var resource = Data()
    }

    nonisolated let name: String
    nonisolated let volumeID: UInt16
    nonisolated let isReadOnly: Bool
    private var nodes: [UInt32: Node]
    private var nextID: UInt32 = 3

    init(name: String, volumeID: UInt16, files: [String: Data], readOnly: Bool = false) {
        self.name = name
        self.volumeID = volumeID
        self.isReadOnly = readOnly
        nodes = [2: Node(id: 2, parent: 1, name: name, isDirectory: true)]
        for (fileName, data) in files {
            nodes[nextID] = Node(id: nextID, parent: 2, name: fileName, isDirectory: false, data: data)
            nextID += 1
        }
    }

    func contents(of name: String) -> Data? {
        nodes.values.first { $0.parent == 2 && $0.name == name }?.data
    }

    func names() -> [String] {
        nodes.values.filter { $0.parent == 2 }.map(\.name).sorted()
    }

    private func resolve(_ directoryID: UInt32, _ path: String) throws -> Node {
        guard var node = nodes[directoryID] else { throw AFPVolumeError.dirNotFound }
        if path.isEmpty || (directoryID == 2 && path == name) { return node }
        // One name element (it may contain `/`): the server never composes paths.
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
        info.dataForkLength = Int64(node.data.count)
        info.resourceForkLength = Int64(node.resource.count)
        info.offspringCount = UInt16(nodes.values.filter { $0.parent == node.id }.count)
        return info
    }

    func getVolumeInfo() async -> VolumeInfo {
        var info = VolumeInfo()
        info.totalBytes = 1 << 20
        info.freeBytes = 1 << 19
        return info
    }

    func enumerate(directoryID: UInt32, path: String) async throws -> [ServerFileInfo] {
        let directory = try resolve(directoryID, path)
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
        nodes[node.id]?.name = newName
    }

    func openFork(directoryID: UInt32, path: String, resourceFork: Bool, accessMode: UInt16) async throws -> any ForkHandle {
        MemoryFork(volume: self, nodeID: try resolve(directoryID, path).id, resource: resourceFork)
    }

    func fork(_ id: UInt32, resource: Bool) -> Data {
        resource ? nodes[id]?.resource ?? Data() : nodes[id]?.data ?? Data()
    }

    func setFork(_ id: UInt32, resource: Bool, _ data: Data) {
        if resource { nodes[id]?.resource = data } else { nodes[id]?.data = data }
    }
}

struct MemoryFork: ForkHandle {
    let volume: MemoryVolume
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

@Suite("Two stations on a queued-device LAN")
struct TwoStationLoopbackTests {
    @Test("Discover, log in as guest, list, read, write, rename, delete", .timeLimit(.minutes(1)))
    func clientServerRoundTrip() async throws {
        let lan = TestEthernetSwitch()
        let serverMac: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x00, 0x01]
        let clientMac: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x00, 0x02]

        // Server station
        let serverIO = LocalAppleTalkService(device: lan.port(mac: serverMac), mac: serverMac)
        let serverAddress = try await AppleTalkAddressAcquirer.acquire(interface: "lan", io: serverIO)
        let volume = MemoryVolume(name: "Shared", volumeID: 1, files: ["Read Me": Data("hello, world".utf8)])
        let config = AFPServerConfig(
            serverName: "Test Server", interface: "lan",
            localNode: serverAddress.node, network: serverAddress.network,
            volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
        )
        let server = try await AFPServerCore(config: config, volumes: [volume], ioFactory: { serverIO })
        let serverTask = Task { try await server.start() }
        defer { serverTask.cancel() }

        // Client station: NBP lookup, as the Chooser does
        let clientIO = LocalAppleTalkService(device: lan.port(mac: clientMac), mac: clientMac)
        let clientAddress = try await AppleTalkAddressAcquirer.acquire(interface: "lan", io: clientIO)
        try await clientIO.setLocalAddress(network: clientAddress.network, node: clientAddress.node)
        let lookup = NBPBuilder.lookupPacket(
            object: "=", type: "AFPServer", zone: "*", id: 7,
            address: AppleTalkAddress(network: clientAddress.network, node: clientAddress.node, socket: 0xFD)
        )
        var found: NBPTuple?
        for _ in 0..<5 where found == nil {
            try await clientIO.sendDDP(
                destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
                sourceSocket: 0xFD, protocolType: DDPConstants.protocolNBP, payload: lookup
            )
            let deadline = ContinuousClock.now + .seconds(1)
            while found == nil, let datagram = try await clientIO.readDDP(until: deadline) {
                guard datagram.protocolType == DDPConstants.protocolNBP else { continue }
                found = NBPParser.parseLookupReply(datagram.payload).first
            }
        }
        let tuple = try #require(found)
        #expect(tuple.object == "Test Server")
        #expect(tuple.node == serverAddress.node)

        // AFP session over ASP
        let transport = AppleTalkTransport(
            interface: "lan",
            serverSLS: AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket),
            ioFactory: { clientIO }
        )
        let session = AFPSession(config: AFPSessionConfig(transport: .etherTalk(interface: "lan")), transport: transport)
        try await session.connect()
        #expect(await session.serverName == "Test Server")
        try await session.loginGuest()
        #expect(try await session.listVolumes().map(\.name) == ["Shared"])
        try await session.openVolume("Shared")
        #expect(try await session.listDirectory().items.map(\.name) == ["Read Me"])
        #expect(try await session.download("Read Me").dataFork == Data("hello, world".utf8))

        let upload = Data((0..<5000).map { UInt8($0 & 0xFF) })  // spans several ATP packets
        try await session.upload(upload, to: "New File")
        #expect(await volume.contents(of: "New File") == upload)
        try await session.rename(from: "New File", to: "Renamed")
        #expect(await volume.names() == ["Read Me", "Renamed"])
        try await session.delete("Renamed")
        #expect(await volume.names() == ["Read Me"])

        await session.disconnect()
        await server.stop()
    }
}
