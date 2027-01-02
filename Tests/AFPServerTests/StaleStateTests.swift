// StaleStateTests.swift
// AFPServerTests
//
// What the file server remembers must not outlive the session, the file or the folder that it is about.

#if !os(WASI)

import ClassicMacFormats
import Foundation
import TestSupport
import Testing
@testable import AFPProtocol
@testable import AFPServer

@Suite("The file server forgets what is over", .timeLimit(.minutes(1)))
struct StaleStateTests {
    private func pascal(_ text: String) -> [UInt8] { [UInt8(text.utf8.count)] + Array(text.utf8) }

    /// Runs `body` with a guest that is connected over TCP to a server of `volume`.
    private func serving(
        _ volume: any AFPServerVolume, versions: [String] = ["AFP2.2"], body: (AFPClient, UInt16) async throws -> Void
    ) async throws {
        let server = try await AFPServerCore(
            config: AFPServerConfig.build(
                serverName: "Files", enableAppleTalk: false, enableTCP: true, tcpHost: "127.0.0.1", tcpPort: 0,
                enableBonjour: false, enableSLP: false, supportedVersions: versions, allowGuest: true,
                volumeAccess: [volume.volumeID: AFPVolumeAccess(guestReadOnly: false)]
            ),
            volumes: [volume]
        )
        let task = Task<Void, Never> { _ = try? await server.start() }
        await server.waitUntilListening()
        let port = try #require(await server.boundTCPPort)
        let client = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        let result: Result<Void, any Error>
        do {
            try await client.connect()
            try await client.loginGuest()
            result = .success(try await body(client, port))
        } catch { result = .failure(error) }
        await client.disconnect()
        await server.stop()
        task.cancel()
        try result.get()
    }

    @Test("A session's token ends with it, also without a logout and without open files")
    func sessionToken() async throws {
        let config = AFPServerConfig(serverName: "Files", allowGuest: true)
        let shared = AFPServerSharedState(users: [], volumes: [])
        let session = StubSession()
        await session.enqueue(Data([0x3F, 0, 0, 0] + pascal("AFP3.2") + pascal("No User Authent") + [3, 0, 0, 3, 0, 0]))
        await session.enqueue(Data([0x40, 0, 0, 0]))
        await AFPSessionHandler(session: session, id: 7, config: config, volumes: [], shared: shared).run()

        let answer = try #require(await session.responses.last)
        #expect(answer.errorCode == 0 && answer.payload.count == 20)
        #expect(shared.sessionTokenRecord(for: Data(answer.payload.dropFirst(4))) == nil)
    }

    @Test("A deleted application does not hide another copy of it")
    func applicationOfCreator() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let creator = ClassicMacFormats.FourCharCode("ttxt")
        try await serving(LocalFilesystemVolume(name: "Disk", volumeID: 1, rootPath: root)) { client, _ in
            let volume = try await client.openVolume(name: "Disk")
            let desktop = try await client.openDT(volumeID: volume)
            for (tag, name) in ["First", "Second", "Third"].enumerated() {
                try await client.createFile(volumeID: volume, directoryID: 2, name: name)
                try await client.addAPPL(
                    dtRefNum: desktop, directoryID: 2, creator: creator, applTag: UInt32(tag), path: name
                )
            }
            func names() async throws -> [String] {
                var names: [String] = []
                for index in 1...4 as ClosedRange<UInt16> {
                    guard let found = try await client.getAPPL(dtRefNum: desktop, creator: creator, index: index) else { break }
                    names.append(found.file.name)
                }
                return names
            }
            let all = try await names()
            #expect(all.count == 3)
            // The one that clients get when they ask only once.
            let first = try #require(try await client.getAPPL(dtRefNum: desktop, creator: creator)).file.name
            try FileManager.default.removeItem(at: root.appendingPathComponent(first))
            #expect(try await names() == all.filter { $0 != first })
            #expect(try await client.getAPPL(dtRefNum: desktop, creator: creator)?.file.name != first)
        }
    }

    @Test("FPSetDirParms refuses a file and FPSetFileParms a folder")
    func objectType() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let volume = LocalFilesystemVolume(name: "Disk", volumeID: 1, rootPath: root)
        _ = try await volume.createDirectory(directoryID: 2, name: "Folder")
        try await volume.createFile(directoryID: 2, name: "File")

        let session = StubSession()
        await session.enqueue(Data([18] + pascal("AFPVersion 2.1") + pascal("No User Authent")))
        await session.enqueue(Data([24, 0, 0, 0x20] + pascal("Disk")))
        for (command, name) in [(0x1D, "File"), (0x1E, "Folder"), (0x1E, "File"), (0x1D, "Folder"), (0x23, "File"), (0x23, "Folder")] {
            // Volume 1, folder 2, the modification date
            var request: [UInt8] = [UInt8(command), 0, 0, 1, 0, 0, 0, 2, 0, 8, 2] + pascal(name)
            if !request.count.isMultiple(of: 2) { request.append(0) }
            await session.enqueue(Data(request + [0x10, 0, 0, 0]))
        }
        await AFPSessionHandler(
            session: session, serverName: "Files", volumes: [volume],
            volumeAccess: [1: AFPVolumeAccess(guestAllowed: true, guestReadOnly: false)]
        ).run()
        let wrongKind = AFPResultCode.objectTypeErr.rawValue
        #expect(await session.responses.map(\.errorCode) == [0, 0, wrongKind, wrongKind, 0, 0, 0, 0])
    }

    @Test("Two users who extend the same resource fork keep each other's part")
    func sharedResourceFork() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let volume = LocalFilesystemVolume(name: "Disk", volumeID: 1, rootPath: root)
        try await volume.createFile(directoryID: 2, name: "File")
        for _ in 0..<100 {
            let first = try await volume.openFork(directoryID: 2, path: "File", resourceFork: true, accessMode: 3)
            let second = try await volume.openFork(directoryID: 2, path: "File", resourceFork: true, accessMode: 3)
            try await first.setLength(0)
            async let start = first.write(offset: 0, data: Data(count: 100))
            async let end = second.write(offset: 100, data: Data(count: 100))
            _ = try await (start, end)
            let length = try await first.getLength()
            try await first.close()
            try await second.close()
            try #require(length == 200)
        }
    }

    @Test("A file that a program replaced gets a new ID, and so does what was in a replaced folder", arguments: [false, true])
    func replacedItems(throughFile: Bool) async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let volume = LocalFilesystemVolume(name: "Disk", volumeID: 1, rootPath: root)
        let folder = try await volume.createDirectory(directoryID: 2, name: "Folder")
        try await volume.createFile(directoryID: folder, name: "Letter")
        let letter = try await volume.getFileDirParams(directoryID: folder, path: "Letter").nodeID
        // A program puts a file there, which a client deletes.
        try FileManager.default.removeItem(at: root.appendingPathComponent("Folder"))
        if throughFile {
            try Data().write(to: root.appendingPathComponent("Folder"))
            try await volume.delete(directoryID: 2, path: "Folder")
        }

        let newFolder = try await volume.createDirectory(directoryID: 2, name: "Folder")
        try await volume.createFile(directoryID: newFolder, name: "Letter")
        #expect(newFolder != folder)
        #expect(try await volume.getFileDirParams(directoryID: newFolder, path: "Letter").nodeID != letter)
    }

    @Test("A file with a shortened name is found in the folder that it was moved to")
    func movedFileOfBridgedVolume() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        // The bridge gets whole names from a server of AFP 3, and shortens them for older Macs.
        let longName = "Quarterly Report for the Whole Year 2026.txt"
        try Data("text".utf8).write(to: root.appendingPathComponent(longName))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Archive"), withIntermediateDirectories: true)
        try await serving(LocalFilesystemVolume(name: "Disk", volumeID: 1, rootPath: root), versions: ["AFP3.2"]) { _, port in
            let proxy = RemoteAFPProxyVolume(
                config: RemoteAFPProxyConfig(host: "127.0.0.1", port: port, remoteVolume: "Disk", displayName: "Disk"), volumeID: 1
            )
            let items = try await proxy.enumerate(directoryID: 2, path: "")
            let file = try #require(items.first { !$0.isDirectory })
            let archive = try #require(items.first { $0.isDirectory })
            let shortName = AFPLongNameMangler.mangledName(for: file.name, nodeID: file.nodeID)
            #expect(shortName.contains("#"))
            try await proxy.move(directoryID: 2, path: shortName, to: archive.nodeID, newName: nil)
            let moved = try await proxy.getFileDirParams(directoryID: archive.nodeID, path: shortName)
            #expect(moved.nodeID == file.nodeID && moved.name == longName)
            await proxy.disconnect()
        }
    }
}
#endif
