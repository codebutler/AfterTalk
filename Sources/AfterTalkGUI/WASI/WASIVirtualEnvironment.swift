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
import AppleNetworkAssistant
import AppleTalkCore
import AppleTalkP2P
import ClassicMacArchives
import PAPProtocol
import SwiftImGui
import TimbuktuProtocol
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

    private struct PersistedNodeMeta: Codable {
        var id: UInt32
        var parentID: UInt32
        var name: String
        var isDirectory: Bool
        var creationDate: UInt32
        var modificationDate: UInt32
        var attributes: UInt16
        var finderInfoBase64: String
        var hasDataFork: Bool
        var hasResourceFork: Bool
    }

    private struct PersistedManifest: Codable {
        var version: Int = 1
        var nextNodeID: UInt32
        var nodes: [PersistedNodeMeta]
    }

    private var nodes: [UInt32: Node] = [:]
    private var nextNodeID: UInt32 = 16
    private let createdAtAFP: UInt32
    private let persistenceDirectory: URL?
    private var bulkSeeding = false

    init(name: String, volumeID: UInt16 = 1, isReadOnly: Bool = false, persistenceDirectory: String? = nil) {
        self.name = name
        self.volumeID = volumeID
        self.isReadOnly = isReadOnly
        self.persistenceDirectory = persistenceDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) }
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

    // MARK: - VFS Persistence Helpers

    func beginBulkSeed() {
        bulkSeeding = true
    }

    func endBulkSeedAndPersist() {
        bulkSeeding = false
        persistAllToDisk()
    }

    /// Loads previously persisted volume state from the WASI VFS (hydrated from IndexedDB).
    /// Returns `true` when an existing manifest was restored (so default welcome files are
    /// not re-seeded over user edits/deletions).
    func loadFromDisk() -> Bool {
        guard let dir = persistenceDirectory else { return false }
        let manifestURL = dir.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(PersistedManifest.self, from: data),
              !manifest.nodes.isEmpty else {
            return false
        }
        let forksDir = dir.appendingPathComponent("forks", isDirectory: true)
        var restored: [UInt32: Node] = [:]
        for meta in manifest.nodes {
            var fi = Data(base64Encoded: meta.finderInfoBase64) ?? Data(count: 32)
            if fi.count != 32 { fi = Data(count: 32) }
            let dataFork: Data
            if !meta.isDirectory && meta.hasDataFork {
                dataFork = (try? Data(contentsOf: forksDir.appendingPathComponent("\(meta.id).data"))) ?? Data()
            } else {
                dataFork = Data()
            }
            let rsrcFork: Data
            if !meta.isDirectory && meta.hasResourceFork {
                rsrcFork = (try? Data(contentsOf: forksDir.appendingPathComponent("\(meta.id).rsrc"))) ?? Data()
            } else {
                rsrcFork = Data()
            }
            restored[meta.id] = Node(
                id: meta.id,
                parentID: meta.parentID,
                name: meta.id == 2 ? name : meta.name,
                isDirectory: meta.isDirectory,
                creationDate: meta.creationDate,
                modificationDate: meta.modificationDate,
                attributes: meta.attributes,
                finderInfo: fi,
                dataFork: dataFork,
                resourceFork: rsrcFork
            )
        }
        guard restored[2] != nil else { return false }
        nodes = restored
        nextNodeID = max(manifest.nextNodeID, (restored.keys.max() ?? 15) + 1)
        return true
    }

    private func persistAllToDisk() {
        guard let dir = persistenceDirectory else { return }
        let forksDir = dir.appendingPathComponent("forks", isDirectory: true)
        try? FileManager.default.createDirectory(at: forksDir, withIntermediateDirectories: true)
        for node in nodes.values where !node.isDirectory {
            if !node.dataFork.isEmpty {
                try? node.dataFork.write(to: forksDir.appendingPathComponent("\(node.id).data"))
            }
            if !node.resourceFork.isEmpty {
                try? node.resourceFork.write(to: forksDir.appendingPathComponent("\(node.id).rsrc"))
            }
        }
        persistManifest()
    }

    private func persistManifest() {
        guard !bulkSeeding, let dir = persistenceDirectory else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sorted = nodes.values.sorted { $0.id < $1.id }.map { node in
            PersistedNodeMeta(
                id: node.id,
                parentID: node.parentID,
                name: node.name,
                isDirectory: node.isDirectory,
                creationDate: node.creationDate,
                modificationDate: node.modificationDate,
                attributes: node.attributes,
                finderInfoBase64: node.finderInfo.base64EncodedString(),
                hasDataFork: !node.dataFork.isEmpty,
                hasResourceFork: !node.resourceFork.isEmpty
            )
        }
        let manifest = PersistedManifest(nextNodeID: nextNodeID, nodes: sorted)
        if let encoded = try? JSONEncoder().encode(manifest) {
            try? encoded.write(to: dir.appendingPathComponent("manifest.json"))
        }
    }

    private func persistFork(nodeID: UInt32, resourceFork: Bool, data: Data) {
        guard !bulkSeeding, let dir = persistenceDirectory else { return }
        let forksDir = dir.appendingPathComponent("forks", isDirectory: true)
        try? FileManager.default.createDirectory(at: forksDir, withIntermediateDirectories: true)
        let ext = resourceFork ? "rsrc" : "data"
        let fileURL = forksDir.appendingPathComponent("\(nodeID).\(ext)")
        if data.isEmpty {
            try? FileManager.default.removeItem(at: fileURL)
        } else {
            try? data.write(to: fileURL)
        }
    }

    private func deleteForkFiles(nodeID: UInt32) {
        guard !bulkSeeding, let dir = persistenceDirectory else { return }
        let forksDir = dir.appendingPathComponent("forks", isDirectory: true)
        try? FileManager.default.removeItem(at: forksDir.appendingPathComponent("\(nodeID).data"))
        try? FileManager.default.removeItem(at: forksDir.appendingPathComponent("\(nodeID).rsrc"))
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
        persistManifest()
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
        if !dataFork.isEmpty { persistFork(nodeID: id, resourceFork: false, data: dataFork) }
        if !resourceFork.isEmpty { persistFork(nodeID: id, resourceFork: true, data: resourceFork) }
        persistManifest()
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

    private func resolveParentAndLeaf(directoryID: UInt32, rawPath: String) throws -> (parentID: UInt32, leafName: String) {
        let parts = rawPath.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        guard let leaf = parts.last, !leaf.isEmpty else { throw AFPVolumeError(.paramErr) }
        if parts.count == 1 {
            guard let parent = nodes[directoryID], parent.isDirectory else { throw AFPVolumeError.dirNotFound }
            return (parent.id, leaf)
        }
        let parentPath = parts.dropLast().joined(separator: "/")
        let parent = try resolveNode(directoryID: directoryID, path: parentPath)
        guard parent.isDirectory else { throw AFPVolumeError.dirNotFound }
        return (parent.id, leaf)
    }

    func createFile(directoryID: UInt32, name: String) async throws {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        let (targetParentID, leafName) = try resolveParentAndLeaf(directoryID: directoryID, rawPath: name)
        if findChild(parentID: targetParentID, name: leafName) != nil {
            throw AFPVolumeError.objectExists
        }
        let now = currentAFPTime()
        let id = nextNodeID
        nextNodeID += 1
        nodes[id] = Node(
            id: id,
            parentID: targetParentID,
            name: leafName,
            isDirectory: false,
            creationDate: now,
            modificationDate: now,
            attributes: 0,
            finderInfo: Data(count: 32),
            dataFork: Data(),
            resourceFork: Data()
        )
        persistManifest()
    }

    func createDirectory(directoryID: UInt32, name: String) async throws -> UInt32 {
        guard !isReadOnly else { throw AFPVolumeError.volLocked }
        let (targetParentID, leafName) = try resolveParentAndLeaf(directoryID: directoryID, rawPath: name)
        if findChild(parentID: targetParentID, name: leafName) != nil {
            throw AFPVolumeError.objectExists
        }
        let now = currentAFPTime()
        let id = nextNodeID
        nextNodeID += 1
        nodes[id] = Node(
            id: id,
            parentID: targetParentID,
            name: leafName,
            isDirectory: true,
            creationDate: now,
            modificationDate: now,
            attributes: 0,
            finderInfo: Data(count: 32),
            dataFork: Data(),
            resourceFork: Data()
        )
        persistManifest()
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
        deleteForkFiles(nodeID: node.id)
        persistManifest()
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
        persistManifest()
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
        persistManifest()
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
        persistManifest()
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
        persistFork(nodeID: nodeID, resourceFork: resourceFork, data: fork)
        persistManifest()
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
        persistFork(nodeID: nodeID, resourceFork: resourceFork, data: fork)
        persistManifest()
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

// MARK: - Real EtherTalk Phase 2 Virtual NIC (QueuedFrameDevice + AppleTalkNode)

/// Real EtherTalk Phase 2 `AFPTransport` backed by a dynamically bound DDP socket on
/// `WASIVirtualEnvironment.shared.node` (`AppleTalkNode` over `QueuedFrameDevice`).
///
/// Opening the socket asynchronously inside `connect()` lets `PlatformBridge.makeAFPTransport`
/// remain synchronous while still using `AppleTalkTransport(serverSLS:socket:)` — supporting
/// both intranode delivery (to AfterTalk's own `AFPServerCore`) and real EtherTalk Phase 2
/// sessions over the browser's JS L2 switch to live Classic Mac emulators (*Inside AppleTalk,
/// 2nd Ed.* Ch. 3, 4, 11, 13).
private actor WASINodeAFPTransport: AFPTransport {
    private let node: AppleTalkNode
    private let serverSLS: AppleTalkAddress
    private var socket: AppleTalkSocket?
    private var inner: AppleTalkTransport?
    private var attentionHandlers: [@Sendable (UInt16) -> Void] = []

    init(node: AppleTalkNode, serverSLS: AppleTalkAddress) {
        self.node = node
        self.serverSLS = serverSLS
    }

    var maximumWriteSize: Int {
        get async {
            if let inner { return await inner.maximumWriteSize }
            return 8 * 578
        }
    }

    func connect() async throws {
        if inner != nil { return }
        // Acquire node address (if still probing) and allocate a fresh dynamic DDP socket (128–254).
        let sock = try await node.openSocket()
        let transport = AppleTalkTransport(serverSLS: serverSLS, socket: sock)
        for handler in attentionHandlers {
            await transport.onAttention(handler)
        }
        do {
            try await transport.connect()
            self.socket = sock
            self.inner = transport
        } catch {
            await transport.closeAfterLateReplies()
            sock.closeNow()
            throw error
        }
    }

    func disconnect() async {
        await inner?.close()
        inner = nil
        socket?.closeNow()
        socket = nil
    }

    func getServerStatus() async throws -> Data {
        guard let inner else { throw AFPError.notConnected }
        return try await inner.getServerStatus()
    }

    func openSession() async throws {
        guard let inner else { throw AFPError.notConnected }
        try await inner.openSession()
    }

    func sendAFPCommand(_ commandData: Data) async throws -> Data {
        guard let inner else { throw AFPError.notConnected }
        return try await inner.sendAFPCommand(commandData)
    }

    func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        guard let inner else { throw AFPError.notConnected }
        return try await inner.sendAFPWrite(commandData, writeData: writeData)
    }

    func onAttention(_ handler: @escaping @Sendable (UInt16) -> Void) async {
        attentionHandlers.append(handler)
        await inner?.onAttention(handler)
    }
}

/// Multiplexed `AppleTalkDatagramIO` wrapper over `WASIVirtualEnvironment.shared.node`
/// so AppleTalk Tools (AEP Ping, NBP Lookup), PAP, and ANA diagnostics share the same
/// EtherTalk Phase 2 virtual NIC (`QueuedFrameDevice`) as `AFPServerCore` and `AFPClient`.
actor WASINodeSocketIO: AppleTalkDatagramIO, AppleTalkSelfAddressingIO, AppleTalkDeliveryFeedback, AppleTalkDirectReplying {
    private let node: AppleTalkNode
    private let preferredSocket: UInt8?
    private var socket: AppleTalkSocket?

    init(node: AppleTalkNode, preferredSocket: UInt8? = nil) {
        self.node = node
        self.preferredSocket = preferredSocket
    }

    func open(interface: String, promiscuous: Bool) async throws {
        _ = (interface, promiscuous)
        guard socket == nil else { return }
        if let preferred = preferredSocket,
           preferred != 0, preferred != 255, preferred != 1, preferred != 2, preferred != 4 {
            do {
                socket = try await node.openSocket(preferred, capacity: 256)
                return
            } catch AppleTalkNodeError.socketInUse {
                // Fall back to any free dynamic DDP socket.
            }
        }
        socket = try await node.openSocket(nil, capacity: 256)
    }

    func close() async {
        socket?.closeNow()
        socket = nil
    }

    func setLocalAddress(network: UInt16, node: UInt8) async throws {
        _ = (network, node)
    }

    func acquiredLocalAddress() async -> AppleTalkAddress? {
        socket?.boundAddress ?? node.address
    }

    func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        guard let socket else { throw AppleTalkIOError.deviceNotOpen }
        try await socket.sendDDP(
            destination: destination,
            sourceSocket: sourceSocket,
            protocolType: protocolType,
            payload: payload
        )
    }

    func sendDDPBatch(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payloads: [Data]
    ) async throws {
        guard let socket else { throw AppleTalkIOError.deviceNotOpen }
        try await socket.sendDDPBatch(
            destination: destination,
            sourceSocket: sourceSocket,
            protocolType: protocolType,
            payloads: payloads
        )
    }

    func sendDDPReplies(
        destination: AppleTalkAddress,
        protocolType: UInt8,
        payloads: [Data],
        replyingTo hardwareAddress: [UInt8]?
    ) async throws {
        guard let socket else { throw AppleTalkIOError.deviceNotOpen }
        try await socket.sendDDPReplies(
            destination: destination,
            protocolType: protocolType,
            payloads: payloads,
            replyingTo: hardwareAddress
        )
    }

    func deliveryFailed(to address: AppleTalkAddress) async {
        await socket?.deliveryFailed(to: address)
    }

    func readDDP() async throws -> AppleTalkDatagram? {
        guard let socket else { return nil }
        return try await socket.readDDP()
    }
}

// MARK: - Live Browser Virtual EtherTalk Phase 2 & AFP Environment

/// Owns AfterTalk's real `QueuedFrameDevice` (`RawFrameDevice`) and `AppleTalkNode`
/// inside WebAssembly, bridging live IEEE 802.3 LLC/SNAP EtherTalk Phase 2 frames
/// (`0x809B` DDP, `0x80F3` AARP, `09:00:07:ff:ff:ff` multicast) to and from the browser's
/// JS L2 learning Ethernet switch while running a real `AFPServerCore` (`"AfterTalk"` /
/// `"Macintosh HD"`) and live NBP discovery.
@MainActor
final class WASIVirtualEnvironment {
    static let shared = WASIVirtualEnvironment()

    /// Locally administered unicast Ethernet MAC assigned to `AfterTalkGUI.wasm` on the
    /// browser virtual L2 switch (`02:af:7a:xx:yy:zz`), persisted per browser profile so
    /// reloads keep a consistent virtual NIC address while distinct `?profile=...` tabs
    /// never collide on the shared L2 switch.
    nonisolated static let virtualMAC: [UInt8] = {
        let storageKey = "aftertalk.virtualMAC.v1"
        if let saved = WASIAssetRegistry.readStorage(storageKey) {
            let parts = saved.split(separator: ":")
            if parts.count == 6 {
                let bytes = parts.compactMap { UInt8($0, radix: 16) }
                if bytes.count == 6 && (bytes[0] & 0x03) == 0x02 {
                    return bytes
                }
            }
        }
        let generated: [UInt8] = [
            0x02, 0xAF, 0x7A,
            UInt8.random(in: 0x00...0xFF),
            UInt8.random(in: 0x00...0xFF),
            UInt8.random(in: 0x01...0xFE),
        ]
        let formatted = generated.map { String(format: "%02x", $0) }.joined(separator: ":")
        WASIAssetRegistry.writeStorage(storageKey, value: formatted)
        return generated
    }()

    /// Monotonic counters for Ethernet frames transmitted/received over the WASM L2 hooks.
    nonisolated(unsafe) static var ethTxCount: UInt64 = 0
    nonisolated(unsafe) static var ethRxCount: UInt64 = 0

    /// When `true` (browser desktop virtual LAN demo), AfterTalk registers as `"AfterTalk"`
    /// on the shared L2 switch and keeps Chooser front-and-center for live Classic Macs.
    /// When `false` (standalone `scripts/wasm/gui/`), AfterTalk auto-opens `Macintosh HD`
    /// alongside Chooser for immediate file-browser interaction.
    nonisolated(unsafe) static var isVirtualLANMode: Bool = false

    /// When `true` (default in virtual LAN demo mode unless `?nop2p=1` is passed),
    /// AfterTalk automatically starts `appState.p2pService` on boot so opening `/demo/`
    /// in two browser tabs auto-peers immediately via `BroadcastChannel` with zero clicks.
    nonisolated(unsafe) static var autoStartP2P: Bool = true

    /// Tracks whether the user explicitly stopped Peer Sharing during this session so
    /// boot-time auto-start never overrides an explicit Stop action.
    nonisolated(unsafe) static var userStoppedP2P: Bool = false

    /// Optional secondary `QueuedFrameDevice` tap used by the WASI ARAP `AppleTalkRouter`
    /// so dial-in AppleTalk packets bridge directly onto both the browser L2 switch and
    /// AfterTalk's own `AppleTalkNode` (`AFPServerCore`).
    nonisolated(unsafe) static var routerFrameTap: QueuedFrameDevice?

    /// Real `QueuedFrameDevice` (`RawFrameDevice`) transmitting EtherTalk frames via `aftertalk_eth_tx`.
    /// Capacity 1024 accommodates rapid multi-machine AppleTalk bursts and ANA 32-packet screen updates.
    nonisolated static let frameDevice: QueuedFrameDevice = QueuedFrameDevice(capacity: 1024) { frame in
        WASIVirtualEnvironment.ethTxCount &+= 1
        WASIVirtualEnvironment.routerFrameTap?.deliver(frame)
        frame.withUnsafeBytes { buf in
            aftertalk_eth_tx(buf.baseAddress, Int32(buf.count))
        }
    }

    /// Transmits an Ethernet frame originated by `routerFrameTap` both out to the browser's
    /// L2 switch (`aftertalk_eth_tx`) and directly into `frameDevice` (AfterTalk's own node).
    nonisolated static func transmitFromRouterTap(_ frame: Data) {
        ethTxCount &+= 1
        frameDevice.deliver(frame)
        frame.withUnsafeBytes { buf in
            aftertalk_eth_tx(buf.baseAddress, Int32(buf.count))
        }
    }

    /// Real multiplexed EtherTalk Phase 2 node (AARP, DDP, NBP socket 2, AEP socket 4, dynamic sockets).
    nonisolated static let node: AppleTalkNode = {
        var limits = AppleTalkNode.Limits()
        // 10 AARP Probes at 40 ms = 400 ms startup acquisition on the sub-ms in-browser L2 switch
        // (preserves the full 10-probe sequence from Inside AppleTalk Ch. 2 p. 2-15 while keeping
        // cold browser boot snappy).
        limits.aarpProbeIntervalSeconds = 0.04
        // 256-datagram per-socket queue ensures ANA 32-packet screen bursts never overflow in WASM.
        limits.socketQueue = 256
        return AppleTalkNode(device: frameDevice, mac: virtualMAC, limits: limits)
    }()

    private var serverCore: AFPServerCore?
    private var serverSocket: AppleTalkSocket?
    private var dsiTCPServer: WASIVNetDSIServer?
    private var slpResponder: WASISLPResponder?
    private var serverTasks: [Task<Void, Never>] = []
    private(set) weak var boundAppState: AppState?
    private var pendingMountedVolumeOpens: Set<String> = []
    private(set) var primaryVolume: InMemoryAFPVolume?
    private var booted = false
    private(set) var serverRunning = false
    private(set) var dsiTCPRunning = false
    private(set) var hostedServerName: String = "AfterTalk"
    private(set) var nbpRefreshToken: UInt64 = 0

    private init() {}

    /// Opens a fresh DDP socket (preferring classic AFP SLS socket 250) on `Self.node`.
    /// Because `ASPServer.stop()` closes its `AppleTalkDatagramIO`, each server start must
    /// open a new socket rather than reusing a previously closed one.
    func openServerSocket() async throws -> AppleTalkSocket {
        let sock: AppleTalkSocket
        do {
            sock = try await Self.node.openSocket(250, capacity: 256)
        } catch AppleTalkNodeError.socketInUse {
            sock = try await Self.node.openSocket(nil, capacity: 256)
        }
        serverSocket = sock
        return sock
    }

    func clearServerSocketIfCurrent(_ sock: AppleTalkSocket) {
        if serverSocket === sock {
            serverSocket = nil
        }
    }

    var activeServerSocketNumber: UInt8 {
        serverSocket?.number ?? 250
    }

    func syncActiveServerCore(_ core: AFPServerCore?, serverName: String) {
        serverCore = core
        hostedServerName = serverName
    }

    func markServerRunning(_ running: Bool) {
        serverRunning = running
    }

    /// Starts (or replaces) the virtual TCP/IP DSI (`10.0.2.1:<port>`) and SLPv1/v2 (`UDP :427`)
    /// frontends for `core` in virtual LAN demo mode.
    func startVirtualTCPServices(core: AFPServerCore, serverName: String, tcpPort: UInt16 = 548) async -> (dsiRunning: Bool, slpRunning: Bool) {
        await stopVirtualTCPServices()
        guard Self.isVirtualLANMode else { return (false, false) }
        var dsiOk = false
        var slpOk = false
        let dsiServer = WASIVNetDSIServer(core: core, port: tcpPort)
        if (try? await dsiServer.start()) != nil {
            self.dsiTCPServer = dsiServer
            self.dsiTCPRunning = true
            dsiOk = true
        }
        let slp = WASISLPResponder(serverName: serverName, host: "10.0.2.1", afpPort: tcpPort)
        if (try? await slp.start()) != nil {
            self.slpResponder = slp
            slpOk = true
        }
        return (dsiOk, slpOk)
    }

    /// Stops any active virtual TCP/IP DSI and SLPv1/v2 responders.
    func stopVirtualTCPServices() async {
        if let dsi = dsiTCPServer {
            await dsi.stop()
            dsiTCPServer = nil
        }
        dsiTCPRunning = false
        if let slp = slpResponder {
            await slp.stop()
            slpResponder = nil
        }
    }

    /// Delivers a raw Ethernet frame from the browser L2 switch into `frameDevice` (and the
    /// optional WASI ARAP router bridge tap when active).
    nonisolated static func receiveEthernetFrame(_ frame: Data) {
        ethRxCount &+= 1
        frameDevice.deliver(frame)
        routerFrameTap?.deliver(frame)
    }

    /// Triggers an immediate NBP `=:=@*` broadcast pass in `NBPBrowseService`.
    func triggerNBPRefresh() {
        nbpRefreshToken &+= 1
    }

    /// Boots the real EtherTalk Phase 2 `AppleTalkNode` (`QueuedFrameDevice`), starts AfterTalk's
    /// live writable `AFPServerCore` (`Macintosh HD`) on DDP socket 250, registers its NBP name,
    /// and starts live `NBPBrowseService` discovery across the browser virtual LAN.
    func boot(appState: AppState) {
        boundAppState = appState
        guard !booted else { return }
        booted = true

        // Wire browser P2P fabric (`BroadcastChannel` multi-tab + WebRTC) into `P2PManager`.
        WASIP2PBridge.installHooks()

        // Wire browser virtual UDP (:387) into RFC 1504 AURP (`AURPTunnelService` & `AURPRouterPort`).
        AURPWireLinkRegistry.registerDefaultFactory { peerHost, peerPort, localPort in
            WASIAURPUDPWireLink(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
        }

        let volumeName = Self.isVirtualLANMode ? "AfterTalk Shared" : "Macintosh HD"
        let persistDir = Self.isVirtualLANMode ? "/home/aftertalk/.config/aftertalk/shared-volume" : nil
        let volume = InMemoryAFPVolume(name: volumeName, volumeID: 1, persistenceDirectory: persistDir)
        primaryVolume = volume
        let persistedSharingName = appState.fileSharingService.serverName.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultServerName = Self.isVirtualLANMode ? "AfterTalk" : "Macintosh Quadra 840AV"
        let serverName: String = {
            if Self.isVirtualLANMode,
               !persistedSharingName.isEmpty,
               persistedSharingName.lowercased() != "localhost",
               persistedSharingName != AFPServerConfig.Defaults.serverName {
                return persistedSharingName
            }
            return defaultServerName
        }()
        hostedServerName = serverName

        // Configure browser virtual TCP/IP defaults (`10.0.2.1/24`, Retro Proxy `:8080`,
        // MacIP pool `10.0.2.200–10.0.2.240`) so starting services works out of the box.
        if Self.isVirtualLANMode {
            appState.retroProxyService.httpBindHost = "10.0.2.1"
            appState.retroProxyService.httpPort = "8080"
            appState.macIPGatewayService.subnetCIDR = "10.0.2.0/24"
            appState.macIPGatewayService.gatewayIPOverride = "10.0.2.1"
            appState.macIPGatewayService.gatewayIPDisplay = "10.0.2.1"
            appState.macIPGatewayService.poolStart = "10.0.2.200"
            appState.macIPGatewayService.poolEnd = "10.0.2.240"
            appState.macIPGatewayService.dnsServer = "10.0.2.1"
        }

        // Ensure `"wasm0"` is active, configure browser WebSerial defaults, and start live NBP discovery.
        appState.refreshInterfaces()
        appState.appleTalkBrowsingMode = 1
        WASIWebSerialBridge.configureDefaults(appState: appState)

        // Initialize or migrate uncustomized P2P display names synchronously before the first
        // frame renders so Settings -> Peers and the public Nostr Peers Directory immediately
        // show a unique deterministic retro handle (e.g., "Cobalt Quadra A7F2") instead of
        // "localhost" or the legacy shared "AfterTalk Browser" default, while preserving any
        // custom user-edited display name.
        let p2p = appState.p2pService
        let hadPersistedP2P = UserDefaults.standard.data(forKey: "AfterTalkGUI.P2PPreferences.v1") != nil
        let resolvedFingerprint: String = {
            if let fp = p2p.identity?.fingerprint, !fp.isEmpty { return fp }
            if !p2p.snapshot.fingerprint.isEmpty { return p2p.snapshot.fingerprint }
            if let id = try? NodeIdentity.loadOrCreate(), !id.fingerprint.isEmpty { return id.fingerprint }
            return ""
        }()
        let trimmedP2PName = p2p.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedP2PName.isEmpty
            || trimmedP2PName.lowercased() == "localhost"
            || trimmedP2PName == "AfterTalk Browser"
        {
            p2p.displayName = NodeIdentity.defaultBrowserDisplayName(fingerprint: resolvedFingerprint)
            if hadPersistedP2P {
                p2p.persistPreferences()
            }
        }

        let bootTask = Task { @MainActor [weak self, weak appState] in
            guard let self, let appState else { return }
            let restoredFromDisk = await volume.loadFromDisk()
            if !restoredFromDisk {
                await volume.beginBulkSeed()
                await self.populateQuadraVolume(volume)
                await volume.endBulkSeedAndPersist()
            }

            do {
                // 1. Acquire a real conflict-free AppleTalk Phase 2 address (0xFF00..0xFFFE) via AARP Probes.
                let nodeAddr = try await Self.node.start()

                // 2. Bind DDP socket 250 (classic AFP Server Listening Socket) on our real AppleTalkNode.
                let sock = try await self.openServerSocket()

                // 3. Start real AFPServerCore (AFP 2.2 over ASP/ATP/DDP/EtherTalk Phase 2).
                let sharing = appState.fileSharingService
                let persistedBuiltin = sharing.volumes.first { $0.path.hasPrefix("memory://") }
                let defaultP2PAudience: AFPP2PAudience = persistedBuiltin?.p2pAudience
                    ?? (Self.isVirtualLANMode ? .publicReadOnly : .localLANOnly)
                let builtinReadOnly = persistedBuiltin?.isReadOnly ?? false
                var afpConfig = AFPServerConfig(
                    serverName: serverName,
                    interface: "wasm0",
                    localNode: nodeAddr.node,
                    network: nodeAddr.network,
                    supportedUAMs: AFPServerUAM.allNames,
                    allowGuest: sharing.allowGuest
                )
                afpConfig.machineType = "Macintosh"
                afpConfig.enableAppleTalk = true
                afpConfig.enableTCP = Self.isVirtualLANMode
                afpConfig.tcpPort = 548
                afpConfig.advertisedTCPAddresses = ["10.0.2.1"]
                afpConfig.volumeAccess = [
                    volume.volumeID: AFPVolumeAccess(
                        guestAllowed: sharing.allowGuest,
                        guestReadOnly: builtinReadOnly,
                        p2pAudience: defaultP2PAudience
                    ),
                ]
                if !Self.isVirtualLANMode {
                    afpConfig.loginMessage = "Welcome to \(serverName) — real AFP 2.2 over EtherTalk Phase 2 in WebAssembly!"
                }

                let core = try await AFPServerCore(
                    config: afpConfig,
                    volumes: [volume],
                    ioFactory: { sock }
                )
                self.serverCore = core

                // Sync live in-browser AFPServerCore with `appState.fileSharingService` so
                // Settings -> AppleShare shows the live server, built-in `AfterTalk Shared`
                // volume, active sessions, and supports adding real local folders via the
                // File System Access API (`window.showDirectoryPicker()`) live without restart.
                sharing.serverName = serverName
                sharing.selectedInterface = "wasm0"
                sharing.networkNumber = "\(nodeAddr.network)"
                sharing.localNode = "\(nodeAddr.node)"
                sharing.enableTCP = Self.isVirtualLANMode
                sharing.tcpPort = "548"
                sharing.enableBonjour = false
                sharing.enableSLP = Self.isVirtualLANMode
                sharing.serverCore = core
                sharing.boundInterface = "wasm0"
                sharing.boundAddress = "\(nodeAddr.network).\(nodeAddr.node).\(sock.number)"
                sharing.boundTCPAddress = Self.isVirtualLANMode ? "10.0.2.1" : ""
                sharing.boundTCPPort = Self.isVirtualLANMode ? 548 : 0
                sharing.slpActive = Self.isVirtualLANMode
                sharing.startedAt = Date()
                sharing.isStarting = false
                sharing.isRunning = true
                sharing.errorMessage = ""
                sharing.statusMessage = Self.isVirtualLANMode
                    ? "Sharing \"\(serverName)\" on wasm0 & TCP/IP (10.0.2.1)"
                    : "Sharing \"\(serverName)\" on wasm0"
                let builtinConfig = persistedBuiltin ?? SharedVolumeConfig(
                    name: volumeName,
                    path: "memory://\(volumeName)",
                    p2pAudience: defaultP2PAudience,
                    isReadOnly: builtinReadOnly
                )
                sharing.volumes = [builtinConfig]
                sharing.selectedVolumeIndex = 0
                sharing.liveVolumeIDs = [builtinConfig.id: volume.volumeID]
                sharing.liveVolumeMeta.reset([
                    volume.volumeID: (builtinConfig.name, builtinConfig.p2pAudience, builtinConfig.isReadOnly),
                ])

                await core.setSessionObserver { [weak sharing] _ in
                    Task { @MainActor [weak sharing] in
                        guard let sharing, let activeCore = sharing.serverCore else { return }
                        let sessions = await activeCore.sessions()
                        sharing.connectedSessions = sessions
                        sharing.connectedClients = sessions.count
                    }
                }

                // Advertise on the node's Names Information Socket (DDP socket 2) so both
                // AfterTalk's own Chooser and any Classic Mac on the L2 switch discover us via NBP!
                try sock.registerNBPName(object: serverName, type: "AFPServer", zone: "*")
                if !Self.isVirtualLANMode {
                    try? sock.registerNBPName(object: "LaserWriter 8500", type: "LaserWriter", zone: "*")
                }

                let runTask = Task<Void, Never> { [weak self, weak sharing] in
                    _ = try? await core.start()
                    await MainActor.run {
                        guard let self else { return }
                        self.clearServerSocketIfCurrent(sock)
                        if self.serverCore === core {
                            self.serverRunning = false
                            Task { await self.stopVirtualTCPServices() }
                        }
                        if let sharing, sharing.serverCore === core {
                            sharing.serverCore = nil
                            sharing.isRunning = false
                            sharing.isStarting = false
                            sharing.boundTCPAddress = ""
                            sharing.boundTCPPort = 0
                            sharing.slpActive = false
                            sharing.connectedSessions = []
                            sharing.connectedClients = 0
                            sharing.liveVolumeIDs.removeAll()
                            sharing.liveVolumeMeta.reset([:])
                            sharing.statusMessage = "AppleShare is off."
                        }
                    }
                }
                sharing.serverTask = runTask
                self.serverTasks.append(runTask)
                await core.waitUntilListening()
                self.serverRunning = true

                // 3b. In virtual LAN demo mode, automatically start Peer Sharing (`P2PService` /
                //     `BrowserP2PBridge`) unless disabled via `?nop2p=1` or an explicit user Stop.
                //     Starting before virtual TCP/IP setup lets `P2PService.start()` complete its
                //     initial snapshot update while `startVirtualTCPServices` awaits so `p2pRunning`
                //     is immediately `true` as soon as the demo reports ready.
                //     Note: `BrowserP2PBridge.start()` only opens the same-origin `BroadcastChannel`
                //     (zero external network traffic or ICE/TURN probes until a user explicitly
                //     creates or accepts a WebRTC offer/answer code).
                if Self.isVirtualLANMode && Self.autoStartP2P && !Self.userStoppedP2P {
                    let p2p = appState.p2pService
                    if !hadPersistedP2P {
                        p2p.zoneName = "AfterTalk"
                        if let pubIdx = PeerVisibility.allCases.firstIndex(of: .publicOpen) {
                            p2p.visibilityIndex = Int32(pubIdx)
                        }
                        p2p.start()
                    } else if p2p.isEnabled {
                        p2p.start()
                    }
                }

                // 3c. In virtual LAN mode, also expose AfterTalk's real AFPServerCore over
                //     virtual TCP/IP DSI (`10.0.2.1:548`) and advertise it via SLPv1/v2 (UDP :427).
                if Self.isVirtualLANMode {
                    let (dsiOk, slpOk) = await self.startVirtualTCPServices(core: core, serverName: serverName, tcpPort: 548)
                    sharing.boundTCPAddress = dsiOk ? "10.0.2.1" : ""
                    sharing.boundTCPPort = dsiOk ? 548 : 0
                    sharing.slpActive = slpOk
                }

                // 4. In virtual LAN demo mode, automatically start the default "AfterTalk LaserWriter"
                //    PAP virtual printer on our EtherTalk Phase 2 node so System 7.5.5 and Mac OS 8.1
                //    discover it immediately in Chooser -> LaserWriter 8 without extra setup.
                if Self.isVirtualLANMode {
                    let printing = appState.printSharingService
                    printing.printerName = PrintServerServiceConfiguration.Defaults.printerName
                    printing.selectedInterface = "wasm0"
                    printing.enableLaserWriter = true
                    printing.enableImageWriterII = false
                    printing.enableImageWriterLQ = false
                    printing.enableDeskWriter = false
                    printing.enableStyleWriter = false
                    printing.enableLPR = false
                    printing.destinationKind = PrintDestinationKind.savePDF.rawValue
                    if printing.outputDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        printing.outputDirectory = "/Downloads/AfterTalk Prints"
                    }
                    printing.start(availableInterfaces: ["wasm0"], useXPC: false)
                }

                // 5. Start live NBP + SLP discovery across the virtual EtherTalk & TCP/IP LAN.
                appState.startDiscovery()

                // 6. In standalone GUI mode, auto-mount Macintosh HD over real ASP/AFP so the
                //    browser opens straight to the live Platinum file browser.
                if !Self.isVirtualLANMode {
                    let serverSLS = AppleTalkAddress(
                        network: nodeAddr.network,
                        node: nodeAddr.node,
                        socket: sock.number
                    )
                    let clientTransport = WASINodeAFPTransport(node: Self.node, serverSLS: serverSLS)
                    await self.openInitialBrowserSession(
                        serverName: serverName,
                        volumeName: "Macintosh HD",
                        transport: clientTransport,
                        appState: appState
                    )
                }
            } catch {
                WASIAssetRegistry.log(4, "Virtual EtherTalk node / AFPServerCore boot failed: \(error)")
            }
        }
        serverTasks.append(bootTask)
    }

    /// Cleanly pauses live network services (sending P2P `bye` without flipping
    /// persisted `isEnabled` off) prior to single-tab handoff.
    func shutdownForHandoff(appState: AppState?) {
        appState?.p2pService.stop(persistStop: false)
        Task { @MainActor in
            await self.stopVirtualTCPServices()
        }
    }

    /// Creates a real EtherTalk Phase 2 `AFPTransport` targeting an arbitrary AppleTalk
    /// Server Listening Socket (SLS) on the browser virtual L2 switch.
    func makeAFPTransport(to address: AppleTalkAddress) -> any AFPTransport {
        WASINodeAFPTransport(node: Self.node, serverSLS: address)
    }

    /// Returns a real EtherTalk Phase 2 `AFPTransport` targeting the selected AppleTalk server
    /// (either AfterTalk's own `AFPServerCore` via intranode DDP or a live Classic Mac emulator
    /// across the browser's JS L2 learning switch).
    func makeTransport(for selection: ServerSelection) -> (any AFPTransport)? {
        switch selection.transport {
        case .etherTalk(_, let address):
            return WASINodeAFPTransport(node: Self.node, serverSLS: address)
        case .ltoUDP(_, _, let address), .tashTalk(_, let address):
            return WASINodeAFPTransport(node: Self.node, serverSLS: address)
        case .aurp(let peerHost, let peerPort, let localPort, let address):
            if WASINetworkAddressGuard.rejectionMessage(for: peerHost) != nil {
                return DSISession(frameTransport: WASIVNetDSIFrameTransport(host: peerHost, port: peerPort))
            }
            return AppleTalkTransport(
                interface: AURPConstants.interfaceString(
                    peerHost: peerHost,
                    peerPort: peerPort,
                    localPort: localPort
                ),
                serverSLS: address,
                localNode: 0,
                ioFactory: { @Sendable () -> any AppleTalkDatagramIO in
                    AURPTunnelService(
                        peerHost: peerHost,
                        peerPort: peerPort,
                        localPort: localPort,
                        link: WASIAURPUDPWireLink(
                            peerHost: peerHost,
                            peerPort: peerPort,
                            localPort: localPort
                        )
                    )
                }
            )
        case .tcp(let host, let port):
            let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectivePort: UInt16 = port == 0 ? 548 : port
            if WASINetworkAddressGuard.rejectionMessage(for: trimmedHost) != nil {
                return DSISession(frameTransport: WASIVNetDSIFrameTransport(host: trimmedHost, port: effectivePort))
            }
            if Self.isVirtualLANMode {
                let effectiveHost = trimmedHost.isEmpty ? "10.0.2.1" : trimmedHost
                return DSISession(frameTransport: WASIVNetDSIFrameTransport(host: effectiveHost, port: effectivePort))
            }
            if let addr = Self.node.address, let sock = serverSocket {
                return WASINodeAFPTransport(
                    node: Self.node,
                    serverSLS: AppleTalkAddress(network: addr.network, node: addr.node, socket: sock.number)
                )
            }
            return nil
        }
    }

    /// Creates a `WASINodeSocketIO` bound to AfterTalk's real virtual EtherTalk Phase 2 node.
    nonisolated static func makeNodeDatagramIO(preferredSocket: UInt8? = nil) -> any AppleTalkDatagramIO {
        WASINodeSocketIO(node: node, preferredSocket: preferredSocket)
    }

    /// Serializes a JSON diagnostic snapshot for the browser desktop shell and automated tests.
    func statusJSON(appState: AppState?) -> String {
        func escape(_ s: String) -> String {
            var out = "\""
            for ch in s {
                switch ch {
                case "\"": out += "\\\""
                case "\\": out += "\\\\"
                case "\n": out += "\\n"
                case "\r": out += "\\r"
                case "\t": out += "\\t"
                default: out.append(ch)
                }
            }
            out += "\""
            return out
        }
        func encodeServers(_ list: [DiscoveredServer]) -> String {
            "[" + list.map { s in
                "{\"object\":\(escape(s.object)),\"type\":\(escape(s.type)),\"zone\":\(escape(s.zone)),\"network\":\(s.network),\"node\":\(s.node),\"socket\":\(s.socket)}"
            }.joined(separator: ",") + "]"
        }
        let macStr = Self.virtualMAC.map { String(format: "%02x", $0) }.joined(separator: ":")
        let addrJSON: String = {
            if let a = Self.node.address {
                return escape("\(a.network).\(a.node)")
            }
            return "null"
        }()
        let servers = appState?.discoveredServers ?? []
        let printers = appState?.discoveredPrinters ?? []
        let allEntries = appState?.nbpBrowser.allEntries ?? []
        let sessions = (appState?.browserSessions.filter(\.isOpen) ?? []).map { escape($0.volumeName) }
        let sessionDetails = (appState?.browserSessions.filter(\.isOpen) ?? []).map { s in
            let itemNames = s.items.map { escape($0.name) }.joined(separator: ",")
            let isFocused = (appState?._focusedSession === s)
            return "{"
                + "\"volumeName\":\(escape(s.volumeName)),"
                + "\"serverName\":\(escape(s.serverName)),"
                + "\"currentPath\":\(escape(s.currentPath)),"
                + "\"itemCount\":\(s.items.count),"
                + "\"items\":[\(itemNames)],"
                + "\"isFocused\":\(isFocused ? "true" : "false")"
                + "}"
        }
        let anaMachines = (appState?.anaService.machines ?? []).map { m in
            "{\"name\":\(escape(m.endpoint.name)),\"zone\":\(escape(m.endpoint.zone)),\"address\":\(escape(m.endpoint.addressString)),\"statusText\":\(escape(m.statusText)),\"isScreenLocked\":\(m.isScreenLocked ? "true" : "false")}"
        }
        let anaWindows = (appState?.anaService.remoteWindows ?? []).map { w in
            "{\"computerName\":\(escape(w.computerName)),\"isOpen\":\(w.isOpen ? "true" : "false"),\"isControlMode\":\(w.isControlMode ? "true" : "false"),\"frameCount\":\(w.frameCount),\"screenWidth\":\(w.screenWidth),\"screenHeight\":\(w.screenHeight),\"statusText\":\(escape(w.statusText))}"
        }
        let chooserService: String = switch appState?.selectedChooserService {
        case .printers: "printers"
        case .remoteControl: "remoteControl"
        default: "appleShare"
        }
        let sharedVolumes = (appState?.fileSharingService.volumes ?? []).map { vol in
            let vid = appState?.fileSharingService.liveVolumeIDs[vol.id] ?? 0
            return "{\"name\":\(escape(vol.name)),\"path\":\(escape(vol.path)),\"volumeID\":\(vid),\"isReadOnly\":\(vol.isReadOnly ? "true" : "false"),\"p2pAudience\":\(escape(vol.p2pAudience.rawValue))}"
        }
        let audioCtrl = appState?.anaService.audioController
        let webAudio = WASIWebAudioBridge.shared
        let anaAudioJSON: String = {
            guard let audioCtrl else { return "null" }
            return "{"
                + "\"isOpen\":\(audioCtrl.isOpen ? "true" : "false"),"
                + "\"isStreaming\":\(audioCtrl.isStreaming ? "true" : "false"),"
                + "\"mode\":\(escape(audioCtrl.selectedMode.rawValue)),"
                + "\"sourceIndex\":\(audioCtrl.sourceIndex),"
                + "\"codec\":\(escape(audioCtrl.selectedCompression.cliName)),"
                + "\"targetMachineName\":\(escape(audioCtrl.targetMachineName)),"
                + "\"packetsSent\":\(audioCtrl.packetsSent),"
                + "\"packetsReceived\":\(audioCtrl.packetsReceived),"
                + "\"txLevel\":\(Double(Int((audioCtrl.txLevel * 1000).rounded())) / 1000.0),"
                + "\"rxLevel\":\(Double(Int((audioCtrl.rxLevel * 1000).rounded())) / 1000.0),"
                + "\"statusLine\":\(escape(audioCtrl.statusLine)),"
                + "\"webAudio\":{"
                + "\"isCapturing\":\(webAudio.isCapturing ? "true" : "false"),"
                + "\"isPlaying\":\(webAudio.isPlaying ? "true" : "false"),"
                + "\"rxFrames\":\(webAudio.rxFrames),"
                + "\"rxSamples\":\(webAudio.rxSamples),"
                + "\"txFrames\":\(webAudio.txFrames),"
                + "\"txSamples\":\(webAudio.txSamples),"
                + "\"lastError\":\(escape(webAudio.lastError))"
                + "}"
                + "}"
        }()
        let retro = appState?.retroProxyService
        let macip = appState?.macIPGatewayService
        let p2p = appState?.p2pService
        let slpServers = (appState?.slpBrowser.servers ?? []).map { s in
            "{\"name\":\(escape(s.displayName)),\"host\":\(escape(s.host)),\"port\":\(s.port)}"
        }
        let printing = appState?.printSharingService
        let printJobsJSON = (printing?.receivedJobs ?? []).map { j in
            let outPathJSON = j.outputPath.map(escape) ?? "null"
            return "{"
                + "\"id\":\(escape(j.id.uuidString)),"
                + "\"title\":\(escape(j.title)),"
                + "\"fromAddress\":\(escape(j.fromAddress)),"
                + "\"byteCount\":\(j.byteCount),"
                + "\"format\":\(escape(j.format)),"
                + "\"detail\":\(escape(j.detail)),"
                + "\"outputPath\":\(outPathJSON),"
                + "\"printerType\":\(escape(j.printerType.rawValue))"
                + "}"
        }.joined(separator: ",")
        let printServerJSON = "{"
            + "\"isRunning\":\((printing?.isRunning ?? false) ? "true" : "false"),"
            + "\"isStarting\":\((printing?.isStarting ?? false) ? "true" : "false"),"
            + "\"printerName\":\(escape(printing?.printerName ?? "")),"
            + "\"boundAddress\":\(escape(printing?.boundAddress ?? "")),"
            + "\"enableLPR\":\((printing?.enableLPR ?? false) ? "true" : "false"),"
            + "\"boundLPRAddress\":\(escape(printing?.boundLPRAddress ?? "")),"
            + "\"boundLPRPort\":\(printing?.boundLPRPort ?? 0),"
            + "\"statusMessage\":\(escape(printing?.statusMessage ?? "")),"
            + "\"errorMessage\":\(escape(printing?.errorMessage ?? "")),"
            + "\"jobs\":[\(printJobsJSON)]"
            + "}"
        let mcpService = appState?.mcpService
        let webMCPJSON: String = {
            guard let mcp = mcpService else { return "null" }
            let recent = mcp.recentActivity.prefix(20).map { entry in
                "{\"clientName\":\(escape(entry.clientName)),\"operation\":\(escape(entry.operation)),\"detail\":\(escape(entry.detail)),\"succeeded\":\(entry.succeeded ? "true" : "false")}"
            }.joined(separator: ",")
            return "{"
                + "\"isListening\":\(mcp.isListening ? "true" : "false"),"
                + "\"browserSupported\":\(mcp.webMCPBrowserSupported ? "true" : "false"),"
                + "\"apiVariant\":\(escape(mcp.webMCPAPIVariant)),"
                + "\"registeredToolCount\":\(mcp.registeredToolCount),"
                + "\"statusMessage\":\(escape(mcp.statusMessage)),"
                + "\"showActivityWindow\":\((appState?.showMCPActivity ?? false) ? "true" : "false"),"
                + "\"activityCount\":\(mcp.recentActivity.count),"
                + "\"recentActivity\":[\(recent)]"
                + "}"
        }()
        let timeServerJSON: String = {
            guard let ts = appState?.timeServerService else { return "null" }
            return "{"
                + "\"isRunning\":\(ts.isRunning ? "true" : "false"),"
                + "\"isStarting\":\(ts.isStarting ? "true" : "false"),"
                + "\"timeLordRunning\":\(ts.timeLordRunning ? "true" : "false"),"
                + "\"timeLordAddress\":\(escape(ts.timeLordAddress)),"
                + "\"timeLordRequests\":\(ts.timeLordRequests),"
                + "\"sntpRunning\":\(ts.sntpRunning ? "true" : "false"),"
                + "\"sntpBoundPort\":\(ts.sntpBoundPort.map { String($0) } ?? "null"),"
                + "\"sntpRequests\":\(ts.sntpRequests),"
                + "\"statusMessage\":\(escape(ts.statusMessage)),"
                + "\"errorMessage\":\(escape(ts.errorMessage))"
                + "}"
        }()
        let ppcJSON: String = {
            guard let ppc = appState?.ppcService else { return "null" }
            let hostNames = ppc.hosts.map { escape($0.name) }.joined(separator: ",")
            return "{"
                + "\"isScanningHosts\":\(ppc.isScanningHosts ? "true" : "false"),"
                + "\"hosts\":[\(hostNames)],"
                + "\"statusMessage\":\(escape(ppc.statusMessage)),"
                + "\"errorMessage\":\(escape(ppc.errorMessage))"
                + "}"
        }()
        let timbuktuJSON: String = {
            guard let tb2 = appState?.timbuktuService else { return "null" }
            let hostNames = tb2.hosts.map { escape($0.endpoint.name) }.joined(separator: ",")
            return "{"
                + "\"isDiscovering\":\(tb2.isDiscovering ? "true" : "false"),"
                + "\"hosts\":[\(hostNames)],"
                + "\"lastError\":\(escape(tb2.lastError))"
                + "}"
        }()
        let p2pTrustedPeersJSON = (p2p?.snapshot.trustedPeers ?? []).map { peer in
            "{\"peerID\":\(escape(peer.peerID)),\"displayName\":\(escape(peer.displayName)),\"fingerprint\":\(escape(peer.fingerprint))}"
        }.joined(separator: ",")
        let p2pDirectoryPeersJSON = (p2p?.snapshot.directoryPeers ?? []).map { card in
            "{\"peerID\":\(escape(card.peerID)),\"displayName\":\(escape(card.displayName)),\"zoneName\":\(escape(card.zoneName)),\"accessMode\":\(escape(card.accessMode)),\"fingerprint\":\(escape(card.fingerprint))}"
        }.joined(separator: ",")
        let p2pIncomingRequestsJSON = (p2p?.snapshot.incomingRequests ?? []).map { req in
            "{\"peerID\":\(escape(req.peerID)),\"displayName\":\(escape(req.displayName)),\"note\":\(escape(req.note)),\"fingerprint\":\(escape(req.fingerprint))}"
        }.joined(separator: ",")
        let savedServerNames = (appState?.savedServerStore.servers ?? []).map { escape($0.name) }.joined(separator: ",")
        return "{"
            + "\"mac\":\(escape(macStr)),"
            + "\"nodeAddress\":\(addrJSON),"
            + "\"ethTxCount\":\(Self.ethTxCount),"
            + "\"ethRxCount\":\(Self.ethRxCount),"
            + "\"serverName\":\(escape(hostedServerName)),"
            + "\"serverRunning\":\(serverRunning ? "true" : "false"),"
            + "\"fsAccessSupported\":\(WASIFSAccessBridge.shared.isSupported ? "true" : "false"),"
            + "\"sharedVolumes\":[\(sharedVolumes.joined(separator: ","))],"
            + "\"dsiTCPRunning\":\(dsiTCPRunning ? "true" : "false"),"
            + "\"retroProxyRunning\":\((retro?.isHTTPRunning ?? false) ? "true" : "false"),"
            + "\"retroProxyPort\":\(retro?.httpBoundPort ?? 0),"
            + "\"retroProxyRequests\":\(retro?.httpTotalRequests ?? 0),"
            + "\"retroProxyError\":\(escape(retro?.httpErrorMessage ?? "")),"
            + "\"macIPRunning\":\((macip?.isRunning ?? false) ? "true" : "false"),"
            + "\"macIPGatewayIP\":\(escape(macip?.gatewayIPDisplay ?? "")),"
            + "\"macIPLeases\":\(macip?.leases.count ?? 0),"
            + "\"macIPError\":\(escape(macip?.errorMessage ?? "")),"
            + "\"p2pRunning\":\((p2p?.snapshot.isRunning ?? false) ? "true" : "false"),"
            + "\"p2pPeerID\":\(escape(p2p?.snapshot.peerID ?? p2p?.identity?.peerID ?? "")),"
            + "\"p2pPeerCode\":\(escape(p2p?.snapshot.peerCode ?? p2p?.identity?.peerCode ?? "")),"
            + "\"p2pFingerprint\":\(escape(p2p?.snapshot.fingerprint ?? p2p?.identity?.fingerprint ?? "")),"
            + "\"p2pVirtualNetwork\":\(p2p?.snapshot.virtualNetwork ?? p2p?.identity?.defaultVirtualNetwork ?? 0),"
            + "\"p2pDisplayName\":\(escape(p2p?.displayName ?? "")),"
            + "\"p2pZoneName\":\(escape(p2p?.zoneName ?? "")),"
            + "\"p2pVisibility\":\(escape(p2p?.visibility.rawValue ?? "")),"
            + "\"p2pTrustedPeerCount\":\((p2p?.snapshot.trustedPeers.count ?? 0)),"
            + "\"p2pTrustedPeers\":[\(p2pTrustedPeersJSON)],"
            + "\"p2pDirectoryPeerCount\":\((p2p?.snapshot.directoryPeers.count ?? 0)),"
            + "\"p2pDirectoryPeers\":[\(p2pDirectoryPeersJSON)],"
            + "\"p2pIncomingRequestCount\":\((p2p?.snapshot.incomingRequests.count ?? 0)),"
            + "\"p2pIncomingRequests\":[\(p2pIncomingRequestsJSON)],"
            + "\"p2pPeerCount\":\((p2p?.snapshot.connectionStates.count ?? 0)),"
            + "\"p2pRelayCount\":\((p2p?.snapshot.connectedRelayCount ?? 0)),"
            + "\"savedServersCount\":\((appState?.savedServerStore.servers.count ?? 0)),"
            + "\"savedServerNames\":[\(savedServerNames)],"
            + "\"currentSchemeIndex\":\(appState?.currentSchemeIndex ?? 0),"
            + "\"appearanceMode\":\(appState?.appearanceMode ?? 0),"
            + "\"slpServers\":[\(slpServers.joined(separator: ","))],"
            + "\"selectedChooserService\":\(escape(chooserService)),"
            + "\"webMCP\":\(webMCPJSON),"
            + "\"discoveredServers\":\(encodeServers(servers)),"
            + "\"discoveredPrinters\":\(encodeServers(printers)),"
            + "\"allNBPEntries\":\(encodeServers(allEntries)),"
            + "\"discoveredRemoteControl\":[\(anaMachines.joined(separator: ","))],"
            + "\"anaRemoteWindows\":[\(anaWindows.joined(separator: ","))],"
            + "\"anaAudio\":\(anaAudioJSON),"
            + "\"timeServer\":\(timeServerJSON),"
            + "\"ppc\":\(ppcJSON),"
            + "\"timbuktu\":\(timbuktuJSON),"
            + "\"printServer\":\(printServerJSON),"
            + "\"browserSessions\":[\(sessions.joined(separator: ","))],"
            + "\"browserSessionDetails\":[\(sessionDetails.joined(separator: ","))],"
            + "\"showServerAddressModal\":\((appState?.showServerAddressModal ?? false) ? "true" : "false"),"
            + "\"addressDraftHost\":\(escape(appState?.addressDraftHost ?? "")),"
            + "\"addressDraftError\":\(escape(appState?.addressDraftError ?? "")),"
            + "\"loginServerName\":\(appState?.loginServer.map { escape($0.name) } ?? "null"),"
            + "\"showErrorAlert\":\((appState?.showErrorAlert ?? false) ? "true" : "false"),"
            + "\"errorAlertTitle\":\(escape(appState?.errorAlertTitle ?? "")),"
            + "\"connectionError\":\(escape(appState?.connectionError ?? "")),"
            + "\"webSerial\":\(WASIWebSerialBridge.statusJSON(appState: appState))"
            + "}"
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

    // MARK: - Open / Focus Mounted AFP Volume in Platinum Finder

    /// Returns an already-open `BrowserSession` matching `(host, volume)` (preferring a window
    /// currently positioned at the volume root `directoryID == 2`), or `nil` if none is open.
    func findOpenBrowserSession(
        host: String,
        volume: String,
        appState: AppState
    ) -> BrowserSession? {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedVol = volume.trimmingCharacters(in: .whitespacesAndNewlines)

        let matches = appState.browserSessions.filter { session in
            guard session.isOpen else { return false }
            if !trimmedVol.isEmpty && !AppleTalkNameCodec.equalsCaseInsensitive(session.volumeName, trimmedVol) {
                return false
            }
            return sessionMatchesHost(session, host: trimmedHost, appState: appState)
        }
        return matches.first(where: { $0.currentDirectoryID == 2 }) ?? matches.first
    }

    /// Brings an existing `BrowserSession` window to the front inside AfterTalk's Platinum desktop.
    func focusBrowserSession(_ session: BrowserSession, appState: AppState) {
        session.isOpen = true
        appState._focusedSession = session
        appState._focusedWindow = .browser(session)
        SetWindowFocus.now("###browser_\(session.id)")
    }

    /// Opens (or focuses if already open) AfterTalk's Classic Mac OS 9 Platinum Finder / File Browser
    /// window for a mounted AFP share over the live EtherTalk Phase 2 or virtual TCP/IP DSI transport.
    func openMountedVolume(
        host: String,
        volume: String,
        username: String = "",
        password: String = "",
        isReadOnly: Bool? = nil,
        appState: AppState
    ) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedVolume = volume.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Focus an already-open Finder window for this (server, volume) if one exists.
        if let existing = findOpenBrowserSession(host: trimmedHost, volume: trimmedVolume, appState: appState) {
            focusBrowserSession(existing, appState: appState)
            return
        }

        // 2. Deduplicate rapid repeated double-clicks while the async AFP open is in flight.
        let dedupKey = "\(trimmedHost.lowercased())|\(trimmedVolume.lowercased())"
        guard !pendingMountedVolumeOpens.contains(dedupKey) else { return }
        pendingMountedVolumeOpens.insert(dedupKey)

        // Inherit read-only state from the synced YoreFS mount entry if not explicitly specified.
        let matchedMount = appState.fskitService.mountedVolumes.first { entry in
            AppleTalkNameCodec.equalsCaseInsensitive(entry.name, trimmedVolume)
                && (trimmedHost.isEmpty || AppleTalkNameCodec.equalsCaseInsensitive(entry.serverHost, trimmedHost))
        }
        let effectiveReadOnly = isReadOnly ?? matchedMount?.isReadOnly ?? false

        Task { @MainActor [weak self, weak appState] in
            guard let self, let appState else { return }
            defer { self.pendingMountedVolumeOpens.remove(dedupKey) }

            do {
                let resolved = try await self.resolveMountedAFPTarget(host: trimmedHost, appState: appState)

                // Re-check against the resolved friendly server name in case it was already open
                // under its NBP name while `host` was an AppleTalk address or IP.
                if let existing = self.findOpenBrowserSession(
                    host: resolved.serverName,
                    volume: trimmedVolume,
                    appState: appState
                ) {
                    self.focusBrowserSession(existing, appState: appState)
                    return
                }

                let client = AFPClient(transport: resolved.transport)
                await client.setReadOnly(effectiveReadOnly)
                do {
                    try await client.connect()
                    if !trimmedUser.isEmpty {
                        try await client.login(username: trimmedUser, password: password)
                    } else {
                        try await client.loginGuest()
                    }

                    let finalVolumeName: String
                    if !trimmedVolume.isEmpty {
                        finalVolumeName = trimmedVolume
                    } else {
                        let vols = try await client.getVolumes()
                        guard let first = vols.first else {
                            throw NSError(
                                domain: "AfterTalk.WASIMount",
                                code: -1,
                                userInfo: [
                                    NSLocalizedDescriptionKey: "No AFP volumes are available on '\(resolved.serverName)'.",
                                ]
                            )
                        }
                        finalVolumeName = first.name
                    }

                    let openedVolID = try await client.openVolume(name: finalVolumeName)
                    let session = BrowserSession(
                        client: client,
                        volumeID: openedVolID,
                        volumeName: finalVolumeName,
                        serverName: resolved.serverName,
                        ownsVolume: true,
                        isReadOnly: effectiveReadOnly
                    )
                    session.onError = { [weak appState] msg in
                        appState?.showError(title: "The operation could not be completed.", message: msg)
                    }
                    try await session.loadDirectory()

                    // Final duplicate guard before appending in case another flow opened the same share.
                    if let existing = self.findOpenBrowserSession(
                        host: resolved.serverName,
                        volume: finalVolumeName,
                        appState: appState
                    ) {
                        await session.close(closeVolume: true)
                        await client.disconnect()
                        self.focusBrowserSession(existing, appState: appState)
                        return
                    }

                    appState.browserSessions.append(session)
                    self.focusBrowserSession(session, appState: appState)
                } catch {
                    await client.disconnect()
                    throw error
                }
            } catch {
                let displayVol = trimmedVolume.isEmpty ? (trimmedHost.isEmpty ? self.hostedServerName : trimmedHost) : trimmedVolume
                WASIAssetRegistry.log(3, "Failed to open mounted volume '\(displayVol)': \(error)")
                appState.showError(
                    title: "The volume \"\(displayVol)\" could not be opened.",
                    message: error.localizedDescription
                )
            }
        }
    }

    private func sessionMatchesHost(_ session: BrowserSession, host: String, appState: AppState) -> Bool {
        if host.isEmpty { return true }
        if AppleTalkNameCodec.equalsCaseInsensitive(session.serverName, host) {
            return true
        }
        // Strip optional `:type@zone` suffix if caller passed a full NBP entity string.
        let nbpObject: String = {
            var base = host
            if let atIdx = base.firstIndex(of: "@") { base = String(base[..<atIdx]) }
            if let colonIdx = base.firstIndex(of: ":") { base = String(base[..<colonIdx]) }
            return base
        }()
        if !nbpObject.isEmpty && AppleTalkNameCodec.equalsCaseInsensitive(session.serverName, nbpObject) {
            return true
        }
        // Treat localhost / 10.0.2.1 / local AppleTalk address as matching our hosted server name.
        if AppleTalkNameCodec.equalsCaseInsensitive(session.serverName, hostedServerName) {
            let lower = host.lowercased()
            if lower == "localhost" || lower == "10.0.2.1" || lower == "10.0.2.1:548" || lower == "aftertalk.internal" {
                return true
            }
            if let localAddr = Self.node.address {
                let netNode = "\(localAddr.network).\(localAddr.node)"
                if lower == netNode || lower == "\(netNode).\(activeServerSocketNumber)" {
                    return true
                }
            }
        }
        // Match numeric AppleTalk `net.node` or `net.node.sock` against cached NBP entries.
        let parts = host.split(separator: ".")
        if (parts.count == 2 || parts.count == 3),
           let net = UInt16(parts[0]),
           let nodeNum = UInt8(parts[1]) {
            let sockOpt = parts.count == 3 ? UInt8(parts[2]) : nil
            if let hit = appState.nbpBrowser.allEntries.first(where: {
                $0.network == net && $0.node == nodeNum && (sockOpt == nil || $0.socket == sockOpt)
            }) {
                if AppleTalkNameCodec.equalsCaseInsensitive(session.serverName, hit.object) {
                    return true
                }
            }
        }
        return false
    }

    /// Resolves a mounted share's `host` specification (NBP name, `object:type@zone`, numeric
    /// AppleTalk `net.node[.sock]`, or virtual TCP/IP `host[:port]`) into a display server name
    /// and live `AFPTransport`, reusing the exact same transport factory as Chooser / `WASIMCPBridge`.
    private func resolveMountedAFPTarget(
        host: String,
        appState: AppState
    ) async throws -> (serverName: String, transport: any AFPTransport) {
        var spec = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if spec.lowercased().hasPrefix("afp://") {
            spec = String(spec.dropFirst(6))
            if let slashIdx = spec.firstIndex(of: "/") {
                spec = String(spec[..<slashIdx])
            }
        }

        // 1. Empty host or explicit self-host -> connect directly to our hosted AFPServerCore over EtherTalk.
        if spec.isEmpty
            || AppleTalkNameCodec.equalsCaseInsensitive(spec, hostedServerName)
            || spec.caseInsensitiveCompare("localhost") == .orderedSame {
            let localAddr = try await Self.node.start()
            let sls = AppleTalkAddress(network: localAddr.network, node: localAddr.node, socket: activeServerSocketNumber)
            return (hostedServerName, makeAFPTransport(to: sls))
        }

        // 2. Numeric AppleTalk address (`net.node` or `net.node.socket`).
        let dotParts = spec.split(separator: ".")
        if (dotParts.count == 2 || dotParts.count == 3),
           let net = UInt16(dotParts[0]),
           let nodeNum = UInt8(dotParts[1]) {
            let sock = dotParts.count == 3 ? (UInt8(dotParts[2]) ?? 250) : 250
            let addr = AppleTalkAddress(network: net, node: nodeNum, socket: sock)
            let friendlyName: String = {
                if let localAddr = Self.node.address,
                   localAddr.network == net && localAddr.node == nodeNum {
                    return hostedServerName
                }
                if let hit = appState.nbpBrowser.allEntries.first(where: {
                    $0.network == net && $0.node == nodeNum && $0.type.caseInsensitiveCompare("AFPServer") == .orderedSame
                }) ?? appState.nbpBrowser.allEntries.first(where: {
                    $0.network == net && $0.node == nodeNum
                }) {
                    return hit.object
                }
                return spec
            }()
            return (friendlyName, makeAFPTransport(to: addr))
        }

        // 3. IPv4 address (`a.b.c.d` or `a.b.c.d:port`) or `aftertalk.internal` -> virtual TCP/IP DSI.
        let (tcpHost, tcpPort): (String, UInt16) = {
            if let colonIdx = spec.lastIndex(of: ":"),
               !spec.contains("@"),
               let parsedPort = UInt16(spec[spec.index(after: colonIdx)...]) {
                return (String(spec[..<colonIdx]), parsedPort)
            }
            return (spec, 548)
        }()
        let ipv4Parts = tcpHost.split(separator: ".")
        let isIPv4 = ipv4Parts.count == 4 && ipv4Parts.allSatisfy { UInt8($0) != nil }
        if isIPv4 || tcpHost.caseInsensitiveCompare("aftertalk.internal") == .orderedSame {
            let displayName = (tcpHost == "10.0.2.1" || tcpHost.caseInsensitiveCompare("aftertalk.internal") == .orderedSame)
                ? hostedServerName
                : tcpHost
            let selection = ServerSelection(name: displayName, transport: .tcp(host: tcpHost, port: tcpPort))
            if let transport = makeTransport(for: selection) {
                return (displayName, transport)
            }
        }

        // 4. Parse optional `object:type@zone` NBP syntax.
        var objQuery = spec
        var typeQuery = "AFPServer"
        var zoneQuery = "*"
        if let atIdx = objQuery.firstIndex(of: "@") {
            zoneQuery = String(objQuery[objQuery.index(after: atIdx)...])
            objQuery = String(objQuery[..<atIdx])
        }
        if let colonIdx = objQuery.firstIndex(of: ":") {
            typeQuery = String(objQuery[objQuery.index(after: colonIdx)...])
            objQuery = String(objQuery[..<colonIdx])
        }

        if AppleTalkNameCodec.equalsCaseInsensitive(objQuery, hostedServerName) {
            let localAddr = try await Self.node.start()
            let sls = AppleTalkAddress(network: localAddr.network, node: localAddr.node, socket: activeServerSocketNumber)
            return (hostedServerName, makeAFPTransport(to: sls))
        }

        // 5. Cached NBP entries (instant for already-discovered Classic Macs on the L2 switch).
        if let hit = appState.nbpBrowser.allEntries.first(where: {
            AppleTalkNameCodec.equalsCaseInsensitive($0.object, objQuery)
                && (typeQuery == "=" || AppleTalkNameCodec.equalsCaseInsensitive($0.type, typeQuery))
        }) {
            let addr = AppleTalkAddress(network: hit.network, node: hit.node, socket: hit.socket)
            return (hit.object, makeAFPTransport(to: addr))
        }

        // 6. Live EtherTalk Phase 2 NBP lookup across the browser L2 switch.
        _ = try await Self.node.start()
        let tuples = try await Self.node.lookup(
            object: objQuery,
            type: typeQuery,
            zone: zoneQuery,
            timeout: .milliseconds(1800),
            interval: .milliseconds(400),
            limit: 16
        )
        if let first = tuples.first {
            let addr = AppleTalkAddress(network: first.network, node: first.node, socket: first.socket)
            return (first.object, makeAFPTransport(to: addr))
        }

        throw NSError(
            domain: "AfterTalk.WASIMount",
            code: -1,
            userInfo: [
                NSLocalizedDescriptionKey: "Could not resolve AFP server '\(spec)' on the virtual AppleTalk LAN.",
            ]
        )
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
