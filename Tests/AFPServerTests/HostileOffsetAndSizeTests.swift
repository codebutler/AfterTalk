// HostileOffsetAndSizeTests.swift
// AFPServerTests
//
// Clients and servers that send numbers, or amounts of items, that no real Mac sends.

#if !os(WASI)

import AFPProtocol
import AppleTalkCore
import Foundation
import TestSupport
import Testing
import Utilities
@testable import AFPServer

private actor OneSession: AFPServerSession {
    nonisolated let sessionID: UInt8 = 1
    nonisolated let clientDescription = "test"
    nonisolated let sessionOrigin: AFPSessionOrigin = .localLAN
    nonisolated let supportsAFP3 = true
    nonisolated let maxReplyQuantum = 65_536
    nonisolated let transportKind: AFPTransportKind = .tcp
    private var queue: [AFPIncomingCommand] = []
    private(set) var responses: [AFPServerResponse] = []

    func enqueue(_ payload: Data, writeData: Data?) {
        queue.append(AFPIncomingCommand(commandCode: payload.first ?? 0, payload: payload, writeData: writeData))
    }
    func receiveCommand() async throws -> AFPIncomingCommand {
        guard !queue.isEmpty else { throw CancellationError() }
        return queue.removeFirst()
    }
    func sendResponse(_ response: AFPServerResponse) async throws { responses.append(response) }
    func requestWriteData(bufferSize: Int) async throws -> Data { Data() }
    func sendAttention(_ flags: UInt16) async throws {}
    func close() async {}
}

/// A guest who logged in with AFP 3.2 and opened volume 1.
private struct Guest {
    let session = OneSession()
    let handler: AFPSessionHandler

    init(volume: any AFPServerVolume, guestReadOnly: Bool) async throws {
        let config = AFPServerConfig(
            serverName: "Files", allowGuest: true, volumeAccess: [1: AFPVolumeAccess(guestReadOnly: guestReadOnly)]
        )
        let shared = AFPServerSharedState(users: [], volumes: [volume], volumeAccess: config.volumeAccess)
        handler = AFPSessionHandler(session: session, id: 1, config: config, volumes: [volume], shared: shared)
        var login = Data([0x12])
        for text in ["AFP3.2", "No User Authent"] { login += Data([UInt8(text.utf8.count)]) + Data(text.utf8) }
        try #require(try await send(login).errorCode == 0)
        let open = Data([0x18, 0, 0, 0x21, UInt8(volume.name.utf8.count)]) + Data(volume.name.utf8)
        try #require(try await send(open).errorCode == 0)
    }

    func send(_ payload: Data, _ writeData: Data? = nil) async throws -> AFPServerResponse {
        await session.enqueue(payload, writeData: writeData)
        await handler.runPending()
        return try #require(await session.responses.last)
    }

    func openFork(_ name: String, resource: Bool, mode: UInt8) async throws -> UInt16 {
        let reply = try await send(
            Data([0x1A, resource ? 0x80 : 0, 0, 1, 0, 0, 0, 2, 0, 0, 0, mode, 2, UInt8(name.utf8.count)]) + Data(name.utf8)
        )
        try #require(reply.errorCode == 0, "FPOpenFork: \(reply.errorCode)")
        return reply.payload.readUInt16(at: 2)
    }

    /// FPReadExt (0x3C).
    func read(_ fork: UInt16, at offset: Int64, count: Int64) async throws -> AFPServerResponse {
        try await send(request(0x3C, fork, offset, count))
    }

    /// FPWriteExt (0x3D).
    func write(_ fork: UInt16, at offset: Int64, _ data: Data) async throws -> AFPServerResponse {
        try await send(request(0x3D, fork, offset, Int64(data.count)), data)
    }

    private func request(_ command: UInt8, _ fork: UInt16, _ offset: Int64, _ count: Int64) -> Data {
        var request: [UInt8] = [command, 0, UInt8(fork >> 8), UInt8(fork & 0xFF)]
        for number in [offset, count] {
            for shift in stride(from: 56, through: 0, by: -8) { request.append(UInt8(truncatingIfNeeded: number >> shift)) }
        }
        return Data(request)
    }
}

/// A server that lists new folders in every folder, for ever.
private actor EndlessVolume: AFPServerVolume {
    nonisolated let name = "Endless"
    nonisolated let volumeID: UInt16 = 1
    nonisolated let isReadOnly = true
    nonisolated let isRemoteAFP: Bool
    private var next: UInt32 = 100
    private(set) var listings = 0

    init(isRemoteAFP: Bool = false) { self.isRemoteAFP = isRemoteAFP }

    func getVolumeInfo() async -> VolumeInfo { VolumeInfo() }
    func enumerate(directoryID: UInt32, path: String) async throws -> [ServerFileInfo] {
        listings += 1
        return (0..<50).map { _ in
            next += 1
            var info = ServerFileInfo()
            info.nodeID = next
            info.parentDirectoryID = directoryID
            info.isDirectory = true
            info.name = "Folder \(next)"
            return info
        }
    }
    func getFileDirParams(directoryID: UInt32, path: String) async throws -> ServerFileInfo {
        guard path.isEmpty else { throw AFPVolumeError.objectNotFound }
        var info = ServerFileInfo()
        info.nodeID = directoryID
        info.parentDirectoryID = directoryID == 2 ? 1 : 2
        info.isDirectory = true
        info.name = name
        return info
    }
    func createFile(directoryID: UInt32, name: String) async throws {}
    func createDirectory(directoryID: UInt32, name: String) async throws -> UInt32 { 0 }
    func delete(directoryID: UInt32, path: String) async throws {}
    func rename(directoryID: UInt32, oldPath: String, newName: String) async throws {}
    func openFork(directoryID: UInt32, path: String, resourceFork: Bool, accessMode: UInt16) async throws -> any ForkHandle {
        throw AFPVolumeError.accessDenied
    }
}

@Suite("AFP: impossible offsets and endless folders", .timeLimit(.minutes(1)))
struct HostileOffsetAndSizeTests {
    /// Runs `body` with a bridged volume whose server speaks `versions` only and shares `volume`.
    private func bridging(
        _ volume: any AFPServerVolume, versions: [String], directoryLimit: AFPTreeLimit = AFPTreeLimit(),
        body: (RemoteAFPProxyVolume) async throws -> Void
    ) async throws {
        let upstream = try await AFPServerCore(
            config: AFPServerConfig.build(
                serverName: "NAS", enableAppleTalk: false, enableTCP: true, tcpHost: "127.0.0.1", tcpPort: 0,
                enableBonjour: false, enableSLP: false, supportedVersions: versions, allowGuest: true,
                volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
            ),
            volumes: [volume]
        )
        let task = Task<Void, Never> { _ = try? await upstream.start() }
        await upstream.waitUntilListening()
        let proxy = RemoteAFPProxyVolume(
            config: RemoteAFPProxyConfig(
                host: "127.0.0.1", port: try #require(await upstream.boundTCPPort), remoteVolume: volume.name, displayName: volume.name
            ),
            volumeID: 1, directoryLimit: directoryLimit
        )
        let result: Result<Void, any Error>
        do { result = .success(try await body(proxy)) } catch { result = .failure(error) }
        await proxy.disconnect()
        await upstream.stop()
        task.cancel()
        try result.get()
    }

    @Test("A read near the largest offset ends at the end of the file, also on a bridged volume", arguments: [false, true])
    func readNearInt64Max(bridged: Bool) async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("hello".utf8).write(to: root.appendingPathComponent("File"))
        let local = LocalFilesystemVolume(name: "Share", volumeID: 1, rootPath: root, readOnly: false)

        func check(_ volume: any AFPServerVolume) async throws {
            let guest = try await Guest(volume: volume, guestReadOnly: true)
            let fork = try await guest.openFork("File", resource: false, mode: 1)
            #expect(try await guest.read(fork, at: 0, count: 5).payload == Data("hello".utf8))
            let offsets: [Int64] = [Int64.max, Int64.max - 1, Int64.max - 5]
            for offset in offsets {
                #expect(try await guest.read(fork, at: offset, count: 5).errorCode == AFPResultCode.eofErr.rawValue)
                #expect(try await guest.read(fork, at: offset, count: .max).errorCode == AFPResultCode.eofErr.rawValue)
            }
            #expect(try await guest.read(fork, at: 1, count: 4).payload == Data("ello".utf8))
        }
        if bridged {
            try await bridging(local, versions: ["AFP3.2", "AFP3.1", "AFPX03"]) { try await check($0) }
        } else {
            try await check(local)
        }
    }

    @Test("A write near the largest offset is refused", arguments: [false, true])
    func writeNearInt64Max(resource: Bool) async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("hello".utf8).write(to: root.appendingPathComponent("File"))
        let guest = try await Guest(volume: LocalFilesystemVolume(name: "Share", volumeID: 1, rootPath: root), guestReadOnly: false)
        let fork = try await guest.openFork("File", resource: resource, mode: 3)
        #expect(try await guest.write(fork, at: 0, Data([1])).errorCode == 0)
        let offsets: [Int64] = [Int64.max, Int64.max - 1, Int64.max - 10]
        for offset in offsets {
            #expect(try await guest.write(fork, at: offset, Data([1])).errorCode != 0)
        }
        #expect(try await guest.write(fork, at: .max - 1, Data([1, 2, 3])).errorCode == AFPResultCode.paramErr.rawValue)
        #expect(try await guest.read(fork, at: 0, count: 1).payload == Data([1]))
    }

    #if os(Linux)
    @Test("A resource fork write past 4 GB leaves nothing on the disk")
    func resourceForkLimit() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let volume = LocalFilesystemVolume(name: "Share", volumeID: 1, rootPath: root, quotaMegabytes: 4200)
        try await volume.createFile(directoryID: 2, name: "File")
        let fork = try await volume.openFork(directoryID: 2, path: "File", resourceFork: true, accessMode: 3)
        _ = try await fork.write(offset: 0, data: Data([1, 2, 3]))
        let offsets: [Int64] = [0xFFFF_FFFF, 0x1_0000_0000, 0x1_0010_0000]
        for offset in offsets {
            let error = await #expect(throws: AFPVolumeError.self) {
                _ = try await fork.write(offset: offset, data: Data(count: 1 << 16))
            }
            #expect(error?.resultCode == AFPResultCode.diskFull.rawValue)
        }
        #expect(try await fork.getLength() == 3)
        try await fork.close()
        for name in try FileManager.default.contentsOfDirectory(atPath: root.path) {
            let size = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(name).path)[.size] as? NSNumber
            #expect(try #require(size).intValue < 1000, "\(name)")
        }
    }
    #endif

    @Test("Searching the volume of another server ends when that server lists folders for ever")
    func endlessSearch() async throws {
        let volume = EndlessVolume(isRemoteAFP: true)
        let cache = AFPCatalogCache(remoteLimit: AFPTreeLimit(items: 1000))
        for walk in 1...2 {
            await #expect(throws: AFPTreeLimit.Exceeded.self) {
                _ = try await cache.snapshot(of: volume, encoding: .macRoman) { 0 }
            }
            #expect(await volume.listings == walk * 21)
        }
    }

    @Test("A bridged volume remembers a limited number of folders and goes on working")
    func rememberedFolders() async throws {
        try await bridging(
            EndlessVolume(), versions: ["AFP3.2", "AFP3.1", "AFPX03"], directoryLimit: AFPTreeLimit(items: 120)
        ) { proxy in
            for _ in 0..<10 {
                let items = try await proxy.enumerate(directoryID: 2, path: "")
                #expect(items.count == 50)
                let inner = try await proxy.enumerate(directoryID: try #require(items.last).nodeID, path: "")
                #expect(inner.count == 50)
                // The root is there from the start.
                #expect(await proxy.rememberedItems <= 121)
            }
        }
    }

    @Test("Folders can be made and deleted on a bridged volume for ever")
    func newFolders() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let volume = LocalFilesystemVolume(name: "Share", volumeID: 1, rootPath: root)
        try await bridging(volume, versions: ["AFP3.2"], directoryLimit: AFPTreeLimit(items: 2)) { proxy in
            for number in 0..<7 {
                let id = try await proxy.createDirectory(directoryID: 2, name: "Folder \(number)")
                try await proxy.createFile(directoryID: id, name: "File")
                #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("Folder \(number)/File").path))
                try await proxy.delete(directoryID: id, path: "File")
                if number.isMultiple(of: 2) { try await proxy.delete(directoryID: id, path: "") }
            }
            let left = try await proxy.enumerate(directoryID: 2, path: "").map(\.name).sorted()
            #expect(left == ["Folder 1", "Folder 3", "Folder 5"])
        }
    }

    @Test("A folder that is listed again does not count again")
    func knownFolders() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["A", "B", "C"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: false)
        }
        let volume = LocalFilesystemVolume(name: "Share", volumeID: 1, rootPath: root)
        try await bridging(volume, versions: ["AFP3.2"], directoryLimit: AFPTreeLimit(items: 3)) { proxy in
            for _ in 0..<5 {
                let count = try await proxy.enumerate(directoryID: 2, path: "").count
                #expect(count == 3)
                #expect(await proxy.rememberedItems == 4)
            }
        }
    }
}

#endif
