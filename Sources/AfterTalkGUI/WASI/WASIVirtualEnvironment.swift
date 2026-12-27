// WASIVirtualEnvironment.swift
// AfterTalkGUI
//
// Live in-browser Classic Mac AppleTalk + AFP 2.2 virtual network and writable
// in-memory AFP volume ("Macintosh HD") executing the real `AFPServerCore` and
// `AFPClient` wire protocol inside WebAssembly.

#if os(WASI)
import Foundation
import AFPProtocol
import AFPServer
import AppleTalkCore
import ClassicMacArchives
import SwiftImGui
import Utilities

// MARK: - In-Memory AFP Fork & Volume

private final class InMemoryForkHandle: ForkHandle, @unchecked Sendable {
    private let volume: InMemoryAFPVolume
    private let nodeID: UInt32
    private let isResourceFork: Bool
    private let writable: Bool

    init(volume: InMemoryAFPVolume, nodeID: UInt32, isResourceFork: Bool, writable: Bool) {
        self.volume = volume
        self.nodeID = nodeID
        self.isResourceFork = isResourceFork
        self.writable = writable
    }

    func read(offset: Int64, length: Int32) async throws -> Data {
        try await volume.readFork(nodeID: nodeID, resourceFork: isResourceFork, offset: offset, length: length)
    }

    func write(offset: Int64, data: Data) async throws -> Int64 {
        guard writable else { throw AFPVolumeError.accessDenied }
        return try await volume.writeFork(nodeID: nodeID, resourceFork: isResourceFork, offset: offset, data: data)
    }

    func getLength() async throws -> Int64 {
        try await volume.forkLength(nodeID: nodeID, resourceFork: isResourceFork)
    }

    func setLength(_ length: Int64) async throws {
        guard writable else { throw AFPVolumeError.accessDenied }
        try await volume.setForkLength(nodeID: nodeID, resourceFork: isResourceFork, length: length)
    }

    func close() async throws {}
}

/// Full writable in-memory `AFPServerVolume` supporting Classic Mac data forks,
/// resource forks, 32-byte FinderInfo, folders, rename, delete, and move.
actor InMemoryAFPVolume: AFPServerVolume {
    nonisolated let name: String
    nonisolated let volumeID: UInt16
    nonisolated let isReadOnly: Bool

    private struct Node {
        let id: UInt32
        var parentID: UInt32
        var name: String
        let isDirectory: Bool
        var creationDate: UInt32
        var modificationDate: UInt32
        var attributes: UInt16
        var finderInfo: Data
        var dataFork: Data
        var resourceFork: Data
    }

    private var nodes: [UInt32: Node] = [:]
    private var nextNodeID: UInt32 = 16
    private let createdAtAFP: UInt32

    init(name: String, volumeID: UInt16 = 1, isReadOnly: Bool = false) {
        self.name = name
        self.volumeID = volumeID
        self.isReadOnly = isReadOnly
        let afpNow = UInt32(max(0, Int64(Date().timeIntervalSince1970) - 946_684_800))
        self.createdAtAFP = afpNow
        // Node 2 is always the AFP volume root (parent 1)
        nodes[2] = Node(
            id: 2,
            parentID: 1,
            name: name,
            isDirectory: true,
            creationDate: afpNow,
            modificationDate: afpNow,
            attributes: 0,
            finderInfo: Data(count: 32),
            dataFork: Data(),
            resourceFork: Data()
        )
    }

    // MARK: - Seed Helpers

    @discardableResult
    func seedFolder(parentID: UInt32, name: String) -> UInt32 {
        let id = nextNodeID
        nextNodeID += 1
        nodes[id] = Node(
            id: id,
            parentID: parentID,
            name: name,
            isDirectory: true,
            creationDate: createdAtAFP,
            modificationDate: createdAtAFP,
            attributes: 0,
            finderInfo: Data(count: 32),
            dataFork: Data(),
            resourceFork: Data()
        )
        return id
    }

    @discardableResult
    func seedFile(
        parentID: UInt32,
        name: String,
        fileType: String = "TEXT",
        creator: String = "ttxt",
        finderFlags: UInt16 = 0,
        dataFork: Data = Data(),
        resourceFork: Data = Data()
    ) -> UInt32 {
        let id = nextNodeID
        nextNodeID += 1
        var fi = Data(count: 32)
        let typeBytes = Array(fileType.utf8.prefix(4))
        let creatorBytes = Array(creator.utf8.prefix(4))
        for i in 0..<min(4, typeBytes.count) { fi[i] = typeBytes[i] }
        for i in 0..<min(4, creatorBytes.count) { fi[4 + i] = creatorBytes[i] }
        fi[8] = UInt8((finderFlags >> 8) & 0xFF)
        fi[9] = UInt8(finderFlags & 0xFF)
        nodes[id] = Node(
            id: id,
            parentID: parentID,
            name: name,
            isDirectory: false,
            creationDate: createdAtAFP,
            modificationDate: createdAtAFP,
            attributes: 0,
            finderInfo: fi,
            dataFork: dataFork,
            resourceFork: resourceFork
        )
        return id
    }

    // MARK: - AFPServerVolume Conformance

    func getVolumeInfo() async throws -> VolumeInfo {
        var info = VolumeInfo()
        info.attributes = isReadOnly ? 0x0001 : 0x0000
        info.creationDate = createdAtAFP
        info.modificationDate = createdAtAFP
        let used = nodes.values.reduce(UInt64(0)) { $0 + UInt64($1.dataFork.count + $1.resourceFork.count) }
        info.totalBytes = 512 * 1024 * 1024 // 512 MB Classic Mac volume
        info.freeBytes = info.totalBytes > used ? (info.totalBytes - used) : 0
        info.blockSize = 4096
        return info
    }

    func enumerate(directoryID: UInt32, path: String) async throws -> [ServerFileInfo] {
        let target = try resolveNode(directoryID: directoryID, path: path)
        guard target.isDirectory else { throw AFPVolumeError(.objectTypeErr) }
        let children = nodes.values
            .filter { $0.parentID == target.id && $0.id != target.id }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return children.map { makeServerFileInfo($0) }
    }

    func getFileDirParams(directoryID: UInt32, path: String) async throws -> ServerFileInfo {
        let node = try resolveNode(directoryID: directoryID, path: path)
        return makeServerFileInfo(node)
    }

    func createFile(directoryID: UInt32, name: String) async throws {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        guard let parent = nodes[directoryID], parent.isDirectory else { throw AFPVolumeError.dirNotFound }
        guard !name.isEmpty else { throw AFPVolumeError(.paramErr) }
        if findChild(parentID: directoryID, name: name) != nil {
            throw AFPVolumeError.objectExists
        }
        let now = currentAFPTime()
        let id = nextNodeID
        nextNodeID += 1
        nodes[id] = Node(
            id: id,
            parentID: directoryID,
            name: name,
            isDirectory: false,
            creationDate: now,
            modificationDate: now,
            attributes: 0,
            finderInfo: Data(count: 32),
            dataFork: Data(),
            resourceFork: Data()
        )
    }

    func createDirectory(directoryID: UInt32, name: String) async throws -> UInt32 {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        guard let parent = nodes[directoryID], parent.isDirectory else { throw AFPVolumeError.dirNotFound }
        guard !name.isEmpty else { throw AFPVolumeError(.paramErr) }
        if findChild(parentID: directoryID, name: name) != nil {
            throw AFPVolumeError.objectExists
        }
        let now = currentAFPTime()
        let id = nextNodeID
        nextNodeID += 1
        nodes[id] = Node(
            id: id,
            parentID: directoryID,
            name: name,
            isDirectory: true,
            creationDate: now,
            modificationDate: now,
            attributes: 0,
            finderInfo: Data(count: 32),
            dataFork: Data(),
            resourceFork: Data()
        )
        return id
    }

    func delete(directoryID: UInt32, path: String) async throws {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        let node = try resolveNode(directoryID: directoryID, path: path)
        guard node.id != 2 else { throw AFPVolumeError.accessDenied }
        if node.isDirectory {
            let hasChildren = nodes.values.contains { $0.parentID == node.id }
            if hasChildren { throw AFPVolumeError.dirNotEmpty }
        }
        nodes.removeValue(forKey: node.id)
    }

    func rename(directoryID: UInt32, oldPath: String, newName: String) async throws {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        guard !newName.isEmpty else { throw AFPVolumeError(.paramErr) }
        let node = try resolveNode(directoryID: directoryID, path: oldPath)
        guard node.id != 2 else { throw AFPVolumeError(.cantRename) }
        if let conflict = findChild(parentID: node.parentID, name: newName), conflict.id != node.id {
            throw AFPVolumeError.objectExists
        }
        nodes[node.id]?.name = newName
        nodes[node.id]?.modificationDate = currentAFPTime()
    }

    func move(directoryID: UInt32, path: String, to destinationID: UInt32, newName: String?) async throws {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        let node = try resolveNode(directoryID: directoryID, path: path)
        guard let dest = nodes[destinationID], dest.isDirectory else { throw AFPVolumeError.dirNotFound }
        let finalName = (newName?.isEmpty == false) ? newName! : node.name
        if let conflict = findChild(parentID: destinationID, name: finalName), conflict.id != node.id {
            throw AFPVolumeError.objectExists
        }
        nodes[node.id]?.parentID = destinationID
        nodes[node.id]?.name = finalName
        nodes[node.id]?.modificationDate = currentAFPTime()
    }

    func setFileDirParams(directoryID: UInt32, path: String, params: SettableFileDirParams) async throws {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        let node = try resolveNode(directoryID: directoryID, path: path)
        guard var updated = nodes[node.id] else { throw AFPVolumeError.objectNotFound }
        if params.bitmap & SettableFileDirParams.attributesBit != 0 { updated.attributes = params.attributes }
        if params.bitmap & SettableFileDirParams.creationDateBit != 0 { updated.creationDate = params.creationDate }
        if params.bitmap & SettableFileDirParams.modificationDateBit != 0 { updated.modificationDate = params.modificationDate }
        if params.bitmap & SettableFileDirParams.finderInfoBit != 0, params.finderInfo.count == 32 {
            updated.finderInfo = params.finderInfo
        }
        nodes[node.id] = updated
    }

    func openFork(directoryID: UInt32, path: String, resourceFork: Bool, accessMode: UInt16) async throws -> any ForkHandle {
        let node = try resolveNode(directoryID: directoryID, path: path)
        guard !node.isDirectory else { throw AFPVolumeError(.objectTypeErr) }
        let wantsWrite = (accessMode & 0x0002) != 0
        if wantsWrite && isReadOnly { throw AFPVolumeError.volLocked }
        return InMemoryForkHandle(volume: self, nodeID: node.id, isResourceFork: resourceFork, writable: wantsWrite)
    }

    // MARK: - Fork Storage Ops

    func readFork(nodeID: UInt32, resourceFork: Bool, offset: Int64, length: Int32) throws -> Data {
        guard let node = nodes[nodeID] else { throw AFPVolumeError.objectNotFound }
        let fork = resourceFork ? node.resourceFork : node.dataFork
        let start = Int(max(0, offset))
        guard start < fork.count else { throw AFPVolumeError(.eofErr) }
        let end = min(fork.count, start + Int(max(0, length)))
        return fork.subdata(in: start..<end)
    }

    func writeFork(nodeID: UInt32, resourceFork: Bool, offset: Int64, data: Data) throws -> Int64 {
        guard var node = nodes[nodeID] else { throw AFPVolumeError.objectNotFound }
        var fork = resourceFork ? node.resourceFork : node.dataFork
        let start = Int(max(0, offset))
        let end = start + data.count
        if end > fork.count {
            fork.append(Data(count: end - fork.count))
        }
        fork.replaceSubrange(start..<end, with: data)
        if resourceFork { node.resourceFork = fork } else { node.dataFork = fork }
        node.modificationDate = currentAFPTime()
        nodes[nodeID] = node
        return Int64(end)
    }

    func forkLength(nodeID: UInt32, resourceFork: Bool) throws -> Int64 {
        guard let node = nodes[nodeID] else { throw AFPVolumeError.objectNotFound }
        return Int64(resourceFork ? node.resourceFork.count : node.dataFork.count)
    }

    func setForkLength(nodeID: UInt32, resourceFork: Bool, length: Int64) throws {
        guard var node = nodes[nodeID] else { throw AFPVolumeError.objectNotFound }
        let newLen = Int(max(0, length))
        var fork = resourceFork ? node.resourceFork : node.dataFork
        if newLen < fork.count {
            fork = fork.prefix(newLen)
        } else if newLen > fork.count {
            fork.append(Data(count: newLen - fork.count))
        }
        if resourceFork { node.resourceFork = fork } else { node.dataFork = fork }
        node.modificationDate = currentAFPTime()
        nodes[nodeID] = node
    }

    // MARK: - Internal Helpers

    private func resolveNode(directoryID: UInt32, path: String) throws -> Node {
        guard let base = nodes[directoryID] else { throw AFPVolumeError.dirNotFound }
        if path.isEmpty { return base }
        let parts = path.split(separator: "/").map(String.init)
        var current = base
        for part in parts {
            guard current.isDirectory else { throw AFPVolumeError.objectNotFound }
            guard let child = findChild(parentID: current.id, name: part) else {
                throw AFPVolumeError.objectNotFound
            }
            current = child
        }
        return current
    }

    private func findChild(parentID: UInt32, name: String) -> Node? {
        nodes.values.first {
            $0.parentID == parentID && $0.id != parentID
                && $0.name.compare(name, options: .caseInsensitive) == .orderedSame
        }
    }

    private func makeServerFileInfo(_ node: Node) -> ServerFileInfo {
        var info = ServerFileInfo()
        info.nodeID = node.id
        info.parentDirectoryID = node.parentID
        info.isDirectory = node.isDirectory
        info.name = node.name
        info.attributes = node.attributes
        info.creationDate = node.creationDate
        info.modificationDate = node.modificationDate
        info.finderInfo = node.finderInfo
        info.dataForkLength = Int64(node.dataFork.count)
        info.resourceForkLength = Int64(node.resourceFork.count)
        if node.isDirectory {
            info.offspringCount = UInt16(min(UInt16.max, UInt16(nodes.values.filter { $0.parentID == node.id && $0.id != node.id }.count)))
        }
        return info
    }

    private func currentAFPTime() -> UInt32 {
        UInt32(max(0, Int64(Date().timeIntervalSince1970) - 946_684_800))
    }
}

// MARK: - Real In-Memory AppleTalk Bus (DDP -> ATP -> ASP -> AFP 2.2)

/// Virtual EtherTalk LAN segment inside WebAssembly routing real DDP datagrams
/// between live `AFPServerCore` servers and `AFPClient` (`AppleTalkTransport`) sessions.
private actor InMemoryAppleTalkBus {
    private var mailboxes: [UInt64: InMemoryAppleTalkIO] = [:]
    private var nextID: UInt64 = 1

    func register(_ io: InMemoryAppleTalkIO) -> UInt64 {
        let id = nextID
        nextID += 1
        mailboxes[id] = io
        return id
    }

    func unregister(_ id: UInt64) {
        mailboxes.removeValue(forKey: id)
    }

    func deliver(_ datagram: AppleTalkDatagram, from senderID: UInt64) async {
        for (id, io) in mailboxes where id != senderID {
            await io.enqueueIfAddressed(datagram)
        }
    }
}

private actor InMemoryAppleTalkIO: AppleTalkDatagramIO, AppleTalkSelfAddressingIO {
    private let bus: InMemoryAppleTalkBus
    private var registrationID: UInt64?
    private var localNet: UInt16
    private var localNode: UInt8
    private var isOpen = false
    private var queue: [AppleTalkDatagram] = []
    private var waiter: CheckedContinuation<AppleTalkDatagram?, Never>?

    init(bus: InMemoryAppleTalkBus, network: UInt16, node: UInt8) {
        self.bus = bus
        self.localNet = network
        self.localNode = node
    }

    func open(interface: String, promiscuous: Bool) async throws {
        guard !isOpen else { return }
        isOpen = true
        registrationID = await bus.register(self)
    }

    func close() async {
        isOpen = false
        if let id = registrationID {
            registrationID = nil
            await bus.unregister(id)
        }
        if let w = waiter {
            waiter = nil
            w.resume(returning: nil)
        }
        queue.removeAll()
    }

    func setLocalAddress(network: UInt16, node: UInt8) async throws {
        self.localNet = network
        self.localNode = node
    }

    func acquiredLocalAddress() async -> AppleTalkAddress? {
        AppleTalkAddress(network: localNet, node: localNode, socket: 0)
    }

    func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        guard isOpen, let regID = registrationID else { return }
        let dg = AppleTalkDatagram(
            sourceNet: localNet,
            sourceNode: localNode,
            sourceSocket: sourceSocket,
            destinationNet: destination.network == 0 ? localNet : destination.network,
            destinationNode: destination.node,
            destinationSocket: destination.socket,
            protocolType: protocolType,
            payload: payload
        )
        await bus.deliver(dg, from: regID)
    }

    func sendDDPBatch(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payloads: [Data]
    ) async throws {
        for payload in payloads {
            try await sendDDP(
                destination: destination,
                sourceSocket: sourceSocket,
                protocolType: protocolType,
                payload: payload
            )
        }
    }

    func readDDP() async throws -> AppleTalkDatagram? {
        if !queue.isEmpty {
            return queue.removeFirst()
        }
        guard isOpen else { return nil }
        return await withCheckedContinuation { cont in
            if !queue.isEmpty {
                cont.resume(returning: queue.removeFirst())
            } else if !isOpen {
                cont.resume(returning: nil)
            } else {
                waiter = cont
            }
        }
    }

    func enqueueIfAddressed(_ dg: AppleTalkDatagram) {
        guard isOpen else { return }
        let matchesNode = (dg.destinationNode == 0xFF || dg.destinationNode == localNode)
        guard matchesNode else { return }
        if let w = waiter {
            waiter = nil
            w.resume(returning: dg)
        } else {
            if queue.count < 512 {
                queue.append(dg)
            }
        }
    }
}

// MARK: - Live Browser Virtual AppleTalk & AFP Environment

@MainActor
final class WASIVirtualEnvironment {
    static let shared = WASIVirtualEnvironment()

    private let bus = InMemoryAppleTalkBus()
    private var serverCores: [AFPServerCore] = []
    private var serverAddresses: [String: AppleTalkAddress] = [:]
    private var serverTasks: [Task<Void, Never>] = []
    private var primaryVolume: InMemoryAFPVolume?
    private var nextClientNode: UInt8 = 120
    private var booted = false

    private init() {}

    /// Boots two live in-process Classic Mac AFP 2.2 servers (`Macintosh Quadra 840AV` and
    /// `Power Mac G4 (AGP)`) on a real in-memory DDP/ATP/ASP AppleTalk bus, seeds the Chooser,
    /// and automatically mounts `Macintosh HD` so the browser opens to a live Platinum desktop.
    func boot(appState: AppState) {
        guard !booted else { return }
        booted = true

        let quadraVolume = InMemoryAFPVolume(name: "Macintosh HD", volumeID: 1)
        primaryVolume = quadraVolume
        let g4Volume = InMemoryAFPVolume(name: "Mac OS 9.2", volumeID: 1)

        let quadraAddr = AppleTalkAddress(network: 65280, node: 42, socket: 250)
        let g4Addr = AppleTalkAddress(network: 65280, node: 88, socket: 250)
        serverAddresses["Macintosh Quadra 840AV"] = quadraAddr
        serverAddresses["Power Mac G4 (AGP)"] = g4Addr

        // Seed Chooser discovered AppleTalk servers & printer
        let now = Date()
        appState.discoveredServers = [
            DiscoveredServer(
                object: "Macintosh Quadra 840AV",
                type: "AFPServer",
                zone: "Browser LAN",
                network: quadraAddr.network,
                node: quadraAddr.node,
                socket: quadraAddr.socket,
                interface: "wasm0",
                lastSeen: now,
                isUnavailable: false
            ),
            DiscoveredServer(
                object: "Power Mac G4 (AGP)",
                type: "AFPServer",
                zone: "Browser LAN",
                network: g4Addr.network,
                node: g4Addr.node,
                socket: g4Addr.socket,
                interface: "wasm0",
                lastSeen: now,
                isUnavailable: false
            ),
        ]
        appState.discoveredPrinters = [
            DiscoveredServer(
                object: "LaserWriter 8500",
                type: "LaserWriter",
                zone: "Browser LAN",
                network: 65280,
                node: 91,
                socket: 132,
                interface: "wasm0",
                lastSeen: now,
                isUnavailable: false
            ),
        ]

        let virtualBus = self.bus
        let bootTask = Task { @MainActor [weak self, weak appState] in
            guard let self, let appState else { return }
            await self.populateQuadraVolume(quadraVolume)
            await self.populateG4Volume(g4Volume)

            var quadraConfig = AFPServerConfig(serverName: "Macintosh Quadra 840AV")
            quadraConfig.machineType = "Macintosh"
            quadraConfig.interface = "wasm0"
            quadraConfig.network = quadraAddr.network
            quadraConfig.localNode = quadraAddr.node
            quadraConfig.enableAppleTalk = true
            quadraConfig.enableTCP = false
            quadraConfig.allowGuest = true
            quadraConfig.loginMessage = "Welcome to Macintosh Quadra 840AV — running real AFP 2.2 over AppleTalk inside WebAssembly!"

            var g4Config = AFPServerConfig(serverName: "Power Mac G4 (AGP)")
            g4Config.machineType = "PowerMac"
            g4Config.interface = "wasm0"
            g4Config.network = g4Addr.network
            g4Config.localNode = g4Addr.node
            g4Config.enableAppleTalk = true
            g4Config.enableTCP = false
            g4Config.allowGuest = true
            g4Config.loginMessage = "Welcome to Power Mac G4 (AGP Graphics) — Mac OS 9.2.2"

            do {
                let quadraCore = try await AFPServerCore(
                    config: quadraConfig,
                    volumes: [quadraVolume],
                    ioFactory: { InMemoryAppleTalkIO(bus: virtualBus, network: quadraAddr.network, node: quadraAddr.node) }
                )
                let g4Core = try await AFPServerCore(
                    config: g4Config,
                    volumes: [g4Volume],
                    ioFactory: { InMemoryAppleTalkIO(bus: virtualBus, network: g4Addr.network, node: g4Addr.node) }
                )
                self.serverCores = [quadraCore, g4Core]

                let t1 = Task<Void, Never> { _ = try? await quadraCore.start() }
                let t2 = Task<Void, Never> { _ = try? await g4Core.start() }
                self.serverTasks.append(contentsOf: [t1, t2])

                await quadraCore.waitUntilListening()
                await g4Core.waitUntilListening()

                let clientTransport = self.makeAppleTalkTransport(to: quadraAddr)
                await self.openInitialBrowserSession(
                    serverName: "Macintosh Quadra 840AV",
                    volumeName: "Macintosh HD",
                    transport: clientTransport,
                    appState: appState
                )
            } catch {
                WASIAssetRegistry.log(4, "Virtual AFPServerCore boot failed: \(error)")
            }
        }
        serverTasks.append(bootTask)
    }

    private func makeAppleTalkTransport(to serverSLS: AppleTalkAddress) -> AppleTalkTransport {
        let clientNode = nextClientNode
        nextClientNode = nextClientNode >= 240 ? 120 : (nextClientNode + 1)
        let virtualBus = self.bus
        return AppleTalkTransport(
            interface: "wasm0",
            serverSLS: serverSLS,
            localNode: clientNode,
            ioFactory: { @Sendable () -> any AppleTalkDatagramIO in
                InMemoryAppleTalkIO(bus: virtualBus, network: serverSLS.network, node: clientNode)
            }
        )
    }

    /// Returns a real AppleTalk/ASP/AFP 2.2 client transport for any virtual browser server.
    func makeTransport(for selection: ServerSelection) -> (any AFPTransport)? {
        if let addr = serverAddresses[selection.name] {
            return makeAppleTalkTransport(to: addr)
        }
        if let addr = serverAddresses["Macintosh Quadra 840AV"] {
            return makeAppleTalkTransport(to: addr)
        }
        return nil
    }

    /// Handles a file dragged & dropped onto the browser canvas (or selected via Upload button).
    func handleDroppedFile(name: String, data: Data, appState: AppState) {
        let format = ClassicMacArchiveFormat.detect(filename: name)
        if format == .diskImage {
            // Write to WASI /tmp or parse in memory via DiskImageSession
            let tempPath = "/tmp/\(UUID().uuidString)-\(name)"
            let url = URL(fileURLWithPath: tempPath)
            try? FileManager.default.createDirectory(atPath: "/tmp", withIntermediateDirectories: true)
            if (try? data.write(to: url)) != nil {
                appState.openLocalDiskImage(url: url)
                return
            }
        }

        // Upload straight into the focused browser session (or primary Macintosh HD)
        guard let volume = primaryVolume else { return }
        let targetSession = appState.focusedSession ?? appState.browserSessions.first
        let targetDirID = targetSession?.currentDirectoryID ?? 2

        Task { @MainActor in
            var fileType = "TEXT"
            var creator = "ttxt"
            var dataFork = data
            var rsrcFork = Data()
            var finalName = name

            if format == .macBinary, let decoded = try? MacBinary.decode(data) {
                finalName = decoded.filename.isEmpty ? name : decoded.filename
                fileType = decoded.fileType.stringValue
                creator = decoded.creator.stringValue
                dataFork = decoded.dataFork
                rsrcFork = decoded.resourceFork
            } else if format == .binHex, let decoded = try? BinHex4.decode(data) {
                finalName = decoded.filename.isEmpty ? name : decoded.filename
                fileType = decoded.fileType.stringValue
                creator = decoded.creator.stringValue
                dataFork = decoded.dataFork
                rsrcFork = decoded.resourceFork
            } else if name.lowercased().hasSuffix(".pict") || name.lowercased().hasSuffix(".pct") {
                fileType = "PICT"
                creator = "ttxt"
            }

            await volume.seedFile(
                parentID: targetDirID,
                name: finalName,
                fileType: fileType,
                creator: creator,
                dataFork: dataFork,
                resourceFork: rsrcFork
            )
            targetSession?.refresh()
        }
    }

    /// Reads an item's data fork from the live AFP server and triggers a real browser file download.
    func downloadItem(_ item: AFPFileInfo, from session: BrowserSession) {
        guard !item.isDirectory else { return }
        let client = session.client
        let volumeID = session.volumeID
        let dirID = session.directoryID(for: item)
        let name = item.name
        let length = Int32(clamping: min(item.dataForkLength, 32 * 1024 * 1024))
        Task { @MainActor in
            do {
                let ref = try await client.openFork(
                    volumeID: volumeID,
                    directoryID: dirID,
                    path: name,
                    resourceFork: false,
                    accessMode: .readOnly
                )
                let data: Data
                if length > 0 {
                    data = try await client.read(forkRefNum: ref, offset: 0, length: length)
                } else {
                    data = Data()
                }
                try? await client.closeFork(ref)
                WASIAssetRegistry.downloadFile(name: name, data: data)
            } catch {
                session.onError?("Download failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Initial Session & Sample Classic Mac Content

    private func openInitialBrowserSession(
        serverName: String,
        volumeName: String,
        transport: any AFPTransport,
        appState: AppState
    ) async {
        let client = AFPClient(transport: transport)
        do {
            try await client.connect()
            try await client.loginGuest()
            let openedVolID = try await client.openVolume(name: volumeName)
            let session = BrowserSession(
                client: client,
                volumeID: openedVolID,
                volumeName: volumeName,
                serverName: serverName,
                ownsVolume: true,
                isReadOnly: false
            )
            session.onError = { [weak appState] msg in
                appState?.showError(title: "Error", message: msg)
            }
            appState.browserSessions.append(session)
            session.refresh()
        } catch {
            WASIAssetRegistry.log(4, "Failed to open initial browser session: \(error)")
        }
    }

    private func populateQuadraVolume(_ volume: InMemoryAFPVolume) async {
        let (readMeText, readMeStyl) = Self.buildWelcomeSimpleText()
        let readMeRsrc = Self.buildResourceFork(entries: [
            (type: "styl", id: 128, name: "", data: readMeStyl),
        ])
        await volume.seedFile(
            parentID: 2,
            name: "Read Me First",
            fileType: "TEXT",
            creator: "ttxt",
            dataFork: readMeText,
            resourceFork: readMeRsrc
        )

        let mediaFolder = await volume.seedFolder(parentID: 2, name: "Classic Media")
        let archivesFolder = await volume.seedFolder(parentID: 2, name: "Archives & Disks")
        let scriptsFolder = await volume.seedFolder(parentID: 2, name: "AppleScripts")

        // 1. Standalone PICT v2 file (512-byte header + QuickDraw PICT v2 opcodes)
        let pictResource = Self.buildDemoPICTResource()
        var pictFile = Data(count: 512)
        pictFile.append(pictResource)
        await volume.seedFile(
            parentID: mediaFolder,
            name: "Platinum Banner.pict",
            fileType: "PICT",
            creator: "ttxt",
            dataFork: pictFile
        )

        // 2. Classic Mac System 7/9 Sound Suitcase ('sfil' with playable Format 1 'snd ')
        let soundData = Self.buildDemoSoundResource()
        let soundRsrc = Self.buildResourceFork(entries: [
            (type: "snd ", id: 128, name: "Platinum Chime", data: soundData),
        ])
        await volume.seedFile(
            parentID: mediaFolder,
            name: "Platinum Chime",
            fileType: "sfil",
            creator: "movr",
            dataFork: Data(),
            resourceFork: soundRsrc
        )

        // 3. Rich multi-type Classic Mac Resource Fork file ('Scrapbook File')
        let scrapbookRsrc = Self.buildRichScrapbookResourceFork(
            pict: pictResource,
            sound: soundData,
            styl: readMeStyl,
            text: readMeText
        )
        await volume.seedFile(
            parentID: mediaFolder,
            name: "Scrapbook File",
            fileType: "APPL",
            creator: "AFTK",
            dataFork: Data("AfterTalk Classic Scrapbook Container\r".utf8),
            resourceFork: scrapbookRsrc
        )

        // 4. Real MacBinary III and BinHex 4.0 sample files
        let sampleMacFile = ClassicMacFile(
            filename: "Classic Note",
            fileType: FourCharCode("TEXT"),
            creator: FourCharCode("ttxt"),
            dataFork: Data("This file was encoded with AfterTalk's pure-Swift MacBinary / BinHex codec inside WebAssembly!\r".utf8),
            resourceFork: soundRsrc
        )
        let macBinData = MacBinary.encode(sampleMacFile, version: .v3)
        await volume.seedFile(
            parentID: archivesFolder,
            name: "Classic Note.bin",
            fileType: "BINA",
            creator: "dosa",
            dataFork: macBinData
        )
        let binHexData = BinHex4.encode(sampleMacFile)
        await volume.seedFile(
            parentID: archivesFolder,
            name: "Classic Note.hqx",
            fileType: "TEXT",
            creator: "BnHq",
            dataFork: binHexData
        )

        // 5. Classic AppleScript sample
        let scriptSource = """
        -- Classic Mac OS 9 AppleScript running inside AfterTalk Web
        set greeting to "Hello from Mac OS 9 Platinum in WebAssembly!"
        set itemsList to {"Macintosh Quadra 840AV", "Power Mac G4", "LaserWriter 8500"}
        return greeting & " (" & (count of itemsList) & " AppleTalk devices online)"
        """
        await volume.seedFile(
            parentID: scriptsFolder,
            name: "Hello Classic Mac.applescript",
            fileType: "TEXT",
            creator: "ToyS",
            dataFork: Data(scriptSource.utf8)
        )
    }

    private func populateG4Volume(_ volume: InMemoryAFPVolume) async {
        let note = """
        Power Mac G4 (AGP Graphics) — Mac OS 9.2.2
        ==========================================
        Served live over AfterTalk's real AFP 2.2 server core inside WebAssembly!
        """
        await volume.seedFile(
            parentID: 2,
            name: "System Read Me.txt",
            fileType: "TEXT",
            creator: "ttxt",
            dataFork: Data(note.utf8)
        )
        let apps = await volume.seedFolder(parentID: 2, name: "Applications (Mac OS 9)")
        await volume.seedFile(
            parentID: apps,
            name: "SimpleText",
            fileType: "APPL",
            creator: "ttxt",
            dataFork: Data("SimpleText 1.4".utf8),
            resourceFork: Self.buildRichScrapbookResourceFork(
                pict: Self.buildDemoPICTResource(),
                sound: Self.buildDemoSoundResource(),
                styl: Self.buildWelcomeSimpleText().styl,
                text: Self.buildWelcomeSimpleText().text
            )
        )
    }

    // MARK: - Spec-Authentic Classic Mac Binary Builders

    private static func appendU16(_ d: inout Data, _ v: UInt16) {
        d.append(UInt8((v >> 8) & 0xFF))
        d.append(UInt8(v & 0xFF))
    }

    private static func appendU32(_ d: inout Data, _ v: UInt32) {
        d.append(UInt8((v >> 24) & 0xFF))
        d.append(UInt8((v >> 16) & 0xFF))
        d.append(UInt8((v >> 8) & 0xFF))
        d.append(UInt8(v & 0xFF))
    }

    /// Builds a Format 1 stdSH 22,255 Hz 8-bit unsigned PCM `'snd '` resource (damped C5 major chime).
    private static func buildDemoSoundResource() -> Data {
        let sampleRate = 22254.545454545456
        let sampleRateFixed: UInt32 = 0x56EE8BA3
        let count = Int(sampleRate * 0.85)
        var samples = [UInt8](repeating: 0x80, count: count)
        let freqs = [523.25, 659.25, 783.99, 1046.50]
        for i in 0..<count {
            let t = Double(i) / sampleRate
            let attack = min(1.0, t / 0.015)
            let decay = exp(-t * 3.8)
            var v = 0.0
            for (idx, f) in freqs.enumerated() {
                let weight = idx == 0 ? 0.35 : (idx == 3 ? 0.15 : 0.25)
                v += sin(2.0 * .pi * f * t) * weight
            }
            if t >= 0.35 {
                let t2 = t - 0.35
                let env2 = min(1.0, t2 / 0.012) * exp(-t2 * 5.0) * 0.72
                v += (sin(2.0 * .pi * 783.99 * t2) * 0.55 + sin(2.0 * .pi * 1174.66 * t2) * 0.45) * env2
            }
            let scaled = max(-1.0, min(1.0, v * attack * decay))
            let u = Int((scaled * 120.0).rounded()) + 128
            samples[i] = UInt8(max(0, min(255, u)))
        }

        var d = Data()
        appendU16(&d, 1)          // Format 1
        appendU16(&d, 1)          // 1 synthesizer
        appendU16(&d, 5)          // sampledSynth
        appendU32(&d, 0x0080)     // mono
        appendU16(&d, 1)          // 1 command
        appendU16(&d, 0x8051)     // dataOffsetFlag | bufferCmd
        appendU16(&d, 0)
        appendU32(&d, 20)         // SoundHeader offset
        appendU32(&d, 0)          // samplePtr
        appendU32(&d, UInt32(samples.count))
        appendU32(&d, sampleRateFixed)
        appendU32(&d, 0)          // loopStart
        appendU32(&d, 0)          // loopEnd
        d.append(0x00)            // stdSH
        d.append(60)              // baseFrequency
        d.append(contentsOf: samples)
        return d
    }

    /// Builds a 320x200 QuickDraw PICT v2 resource with Platinum gradient, 6-color Apple stripes, and vector frame.
    private static func buildDemoPICTResource() -> Data {
        let w = 320
        let h = 200
        func appendRect(_ d: inout Data, top: Int16, left: Int16, bottom: Int16, right: Int16) {
            appendU16(&d, UInt16(bitPattern: top))
            appendU16(&d, UInt16(bitPattern: left))
            appendU16(&d, UInt16(bitPattern: bottom))
            appendU16(&d, UInt16(bitPattern: right))
        }

        var d = Data()
        appendU16(&d, 0)
        appendRect(&d, top: 0, left: 0, bottom: Int16(h), right: Int16(w))
        appendU16(&d, 0x0011)
        appendU16(&d, 0x02FF)
        appendU16(&d, 0x0C00)
        appendU16(&d, 0xFFFE)
        d.append(Data(count: 22))

        appendU16(&d, 0x009A) // DirectBitsRect
        appendU32(&d, 0x000000FF)
        appendU16(&d, UInt16(0x8000 | (w * 4)))
        appendRect(&d, top: 0, left: 0, bottom: Int16(h), right: Int16(w))
        appendU16(&d, 0)
        appendU16(&d, 1) // uncompressed
        appendU32(&d, 0)
        appendU32(&d, 0x00480000)
        appendU32(&d, 0x00480000)
        appendU16(&d, 16)
        appendU16(&d, 32)
        appendU16(&d, 3)
        appendU16(&d, 8)
        appendU32(&d, 0)
        appendU32(&d, 0)
        appendU32(&d, 0)
        appendRect(&d, top: 0, left: 0, bottom: Int16(h), right: Int16(w))
        appendRect(&d, top: 0, left: 0, bottom: Int16(h), right: Int16(w))
        appendU16(&d, 0)

        let rainbow: [(UInt8, UInt8, UInt8)] = [
            (97, 187, 70),
            (253, 184, 39),
            (245, 130, 31),
            (224, 58, 62),
            (150, 61, 151),
            (0, 157, 220),
        ]
        var pixels = Data(capacity: w * h * 4)
        for y in 0..<h {
            let fy = Double(y) / Double(h - 1)
            for x in 0..<w {
                let fx = Double(x) / Double(w - 1)
                var r = UInt8(max(0, min(255, Int(228 - fy * 62 + fx * 18))))
                var g = UInt8(max(0, min(255, Int(232 - fy * 52))))
                var b = UInt8(max(0, min(255, Int(248 - fy * 18))))
                if y >= 54 && y < 126 && x >= 24 && x < w - 24 {
                    let idx = min(5, (y - 54) / 12)
                    (r, g, b) = rainbow[idx]
                }
                pixels.append(0xFF)
                pixels.append(r)
                pixels.append(g)
                pixels.append(b)
            }
        }
        d.append(pixels)

        appendU16(&d, 0x001A)
        appendU16(&d, 0x2200); appendU16(&d, 0x2200); appendU16(&d, 0x4400)
        appendU16(&d, 0x0007); appendU16(&d, 2); appendU16(&d, 2)
        appendU16(&d, 0x0030)
        appendRect(&d, top: 6, left: 6, bottom: Int16(h - 6), right: Int16(w - 6))
        appendU16(&d, 0x0030)
        appendRect(&d, top: 52, left: 22, bottom: 128, right: Int16(w - 22))
        appendU16(&d, 0x00FF) // OpEndPic
        return d
    }

    private static func buildWelcomeSimpleText() -> (text: Data, styl: Data) {
        struct Span {
            let text: String
            let fontID: Int16
            let face: UInt8
            let size: Int16
            let r: UInt16
            let g: UInt16
            let b: UInt16
        }
        let spans: [Span] = [
            Span(text: "Welcome to AfterTalk in WebAssembly\r", fontID: 0, face: 0x11, size: 20, r: 0x2222, g: 0x2222, b: 0x6666),
            Span(text: "Real Swift + Dear ImGui + Mac OS 9 Platinum on WebGL2\r\r", fontID: 21, face: 0x06, size: 13, r: 0x9999, g: 0x1111, b: 0x2222),
            Span(text: "You are interacting with the real ", fontID: 3, face: 0x00, size: 12, r: 0, g: 0, b: 0),
            Span(text: "AfterTalk", fontID: 3, face: 0x01, size: 12, r: 0x0000, g: 0x4444, b: 0xAAAA),
            Span(text: " desktop app compiled to ", fontID: 3, face: 0x00, size: 12, r: 0, g: 0, b: 0),
            Span(text: "wasm32-unknown-wasip1", fontID: 4, face: 0x01, size: 12, r: 0x7777, g: 0x2222, b: 0x8888),
            Span(text: " and speaking live ", fontID: 3, face: 0x00, size: 12, r: 0, g: 0, b: 0),
            Span(text: "AFP 2.2", fontID: 3, face: 0x01, size: 12, r: 0x0000, g: 0x6666, b: 0x2222),
            Span(text: " to an in-browser Classic Mac server.\r\r", fontID: 3, face: 0x00, size: 12, r: 0, g: 0, b: 0),
            Span(text: "Try these interactive features:\r", fontID: 0, face: 0x04, size: 14, r: 0, g: 0, b: 0),
            Span(text: "  • Open 'Classic Media' to preview QuickDraw PICT v2, play 'snd ' audio via Web Audio API, and inspect multi-type Resource Forks.\r", fontID: 3, face: 0x00, size: 12, r: 0x1111, g: 0x1111, b: 0x1111),
            Span(text: "  • Create folders, rename files, switch between Icon & List views, or open Get Info.\r", fontID: 3, face: 0x00, size: 12, r: 0x1111, g: 0x1111, b: 0x1111),
            Span(text: "  • Drag & drop any .dsk, .img, .sit, .hqx, or .bin file onto the canvas!\r", fontID: 3, face: 0x00, size: 12, r: 0x1111, g: 0x1111, b: 0x1111),
            Span(text: "  • Switch Light/Dark Platinum and classic Appearance color schemes from the AfterTalk menu or Settings.\r", fontID: 3, face: 0x00, size: 12, r: 0x1111, g: 0x1111, b: 0x1111),
        ]

        var textData = Data()
        var stylData = Data()
        appendU16(&stylData, UInt16(spans.count))
        for span in spans {
            let startOffset = Int32(textData.count)
            textData.append(MacRomanCodec.encodeWithReplacement(span.text))
            appendU32(&stylData, UInt32(bitPattern: startOffset))
            appendU16(&stylData, UInt16(bitPattern: span.size + 4))
            appendU16(&stylData, UInt16(bitPattern: span.size))
            appendU16(&stylData, UInt16(bitPattern: span.fontID))
            stylData.append(span.face)
            stylData.append(0)
            appendU16(&stylData, UInt16(bitPattern: span.size))
            appendU16(&stylData, span.r)
            appendU16(&stylData, span.g)
            appendU16(&stylData, span.b)
        }
        return (textData, stylData)
    }

    private static func buildRichScrapbookResourceFork(pict: Data, sound: Data, styl: Data, text: Data) -> Data {
        // 32x32 8-bit Classic Mac icon (icl8) + 1-bit mask (ICN#)
        var icl8 = Data(count: 1024)
        var icnSharp = Data(count: 256)
        for y in 0..<32 {
            for x in 0..<32 {
                let inPage = x >= 5 && x <= 26 && y >= 2 && y <= 29
                let inFold = x >= 20 && y <= 8 && (x - 20) > (y - 2)
                if inPage && !inFold {
                    let onBorder = (x == 5 || x == 26 || y == 2 || y == 29)
                        || (x >= 20 && y == 8) || (x == 20 && y <= 8)
                    icl8[y * 32 + x] = onBorder ? 255 : (y >= 11 && y <= 24 && (y % 3 == 0) && x >= 9 && x <= 22 ? 247 : 0)
                    let byteIdx = y * 4 + (x / 8)
                    let bit: UInt8 = 0x80 >> (x % 8)
                    icnSharp[128 + byteIdx] |= bit
                    if onBorder { icnSharp[byteIdx] |= bit }
                }
            }
        }

        var strList = Data()
        appendU16(&strList, 3)
        for s in ["Macintosh Quadra 840AV", "AfterTalk WebAssembly", "Mac OS 9 Platinum"] {
            let b = Array(s.utf8)
            strList.append(UInt8(b.count))
            strList.append(contentsOf: b)
        }

        var vers = Data()
        vers.append(contentsOf: [0x01, 0x00, 0x80, 0x00, 0x00, 0x00])
        let shortVer = "1.0"
        vers.append(UInt8(shortVer.utf8.count))
        vers.append(contentsOf: shortVer.utf8)
        let longVer = "AfterTalk 1.0 (WebAssembly Platinum Edition)"
        vers.append(UInt8(longVer.utf8.count))
        vers.append(contentsOf: longVer.utf8)

        return buildResourceFork(entries: [
            (type: "snd ", id: 128, name: "Platinum Chime", data: sound),
            (type: "PICT", id: 128, name: "Platinum Banner", data: pict),
            (type: "ICN#", id: 128, name: "App Icon", data: icnSharp),
            (type: "icl8", id: 128, name: "App Color Icon", data: icl8),
            (type: "styl", id: 128, name: "Welcome Style", data: styl),
            (type: "TEXT", id: 128, name: "Welcome Text", data: text),
            (type: "STR#", id: 128, name: "Strings", data: strList),
            (type: "vers", id: 1, name: "Version", data: vers),
        ])
    }

    /// Serializes a spec-compliant Classic Mac Resource Fork (Inside Macintosh: More Macintosh Toolbox, Ch. 1).
    private static func buildResourceFork(entries: [(type: String, id: Int16, name: String, data: Data)]) -> Data {
        var grouped: [String: [(id: Int16, name: String, data: Data)]] = [:]
        var typeOrder: [String] = []
        for e in entries {
            if grouped[e.type] == nil { typeOrder.append(e.type) }
            grouped[e.type, default: []].append((e.id, e.name, e.data))
        }

        var dataSection = Data()
        var nameList = Data()
        var refLists: [String: Data] = [:]

        for type in typeOrder {
            var refList = Data()
            for item in grouped[type] ?? [] {
                let dataOffset = dataSection.count
                appendU32(&dataSection, UInt32(item.data.count))
                dataSection.append(item.data)

                let nameOffset: UInt16
                if item.name.isEmpty {
                    nameOffset = 0xFFFF
                } else {
                    nameOffset = UInt16(nameList.count)
                    let bytes = Array(item.name.utf8.prefix(255))
                    nameList.append(UInt8(bytes.count))
                    nameList.append(contentsOf: bytes)
                }

                appendU16(&refList, UInt16(bitPattern: item.id))
                appendU16(&refList, nameOffset)
                // 1 byte attrs (0) + 3-byte big-endian offset into resource data section
                refList.append(0)
                refList.append(UInt8((dataOffset >> 16) & 0xFF))
                refList.append(UInt8((dataOffset >> 8) & 0xFF))
                refList.append(UInt8(dataOffset & 0xFF))
                appendU32(&refList, 0) // reserved handle
            }
            refLists[type] = refList
        }

        // Resource Map layout: 28-byte map header + 2-byte (typeCount - 1) + typeList + refLists + nameList
        let typeListOffset: UInt16 = 28
        let typeListBytes = 2 + typeOrder.count * 8
        var refListSection = Data()
        var typeList = Data()
        appendU16(&typeList, UInt16(max(0, typeOrder.count - 1)))
        for type in typeOrder {
            let items = grouped[type] ?? []
            let typeBytes = Array(type.utf8.prefix(4))
            for i in 0..<4 { typeList.append(i < typeBytes.count ? typeBytes[i] : 0x20) }
            appendU16(&typeList, UInt16(max(0, items.count - 1)))
            appendU16(&typeList, UInt16(typeListBytes + refListSection.count))
            if let rl = refLists[type] {
                refListSection.append(rl)
            }
        }
        let nameListOffset = UInt16(Int(typeListOffset) + typeList.count + refListSection.count)

        var map = Data()
        map.append(Data(count: 16)) // copy of header (zeroed)
        appendU32(&map, 0)          // next resource map handle
        appendU16(&map, 0)          // file ref number
        appendU16(&map, 0)          // resource file attributes
        appendU16(&map, typeListOffset)
        appendU16(&map, nameListOffset)
        map.append(typeList)
        map.append(refListSection)
        map.append(nameList)

        let dataOffset: UInt32 = 256
        let mapOffset: UInt32 = dataOffset + UInt32(dataSection.count)
        var fork = Data()
        appendU32(&fork, dataOffset)
        appendU32(&fork, mapOffset)
        appendU32(&fork, UInt32(dataSection.count))
        appendU32(&fork, UInt32(map.count))
        fork.append(Data(count: 256 - 16)) // system/app reserved padding
        fork.append(dataSection)
        fork.append(map)
        return fork
    }
}
#endif
