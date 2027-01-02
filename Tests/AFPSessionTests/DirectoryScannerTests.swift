// DirectoryScannerTests.swift
// AFPSessionTests
//
// Regression tests for scanning a remote folder: names with "/", names and folder IDs from a
// broken or hostile server, and depth.

import Foundation
import Testing
import AFPProtocol
import AppleTalkCore
@testable import AFPServer
import AfterTalkEmbedKit
import Shared
import ClassicMacFormats
@testable import AFPSession

/// Client transport that passes each command to a server session in this process.
actor DirectTransport: AFPTransport {
    private let session = ScriptedSession()
    private let handler: AFPSessionHandler

    init(volume: any AFPServerVolume) {
        handler = AFPSessionHandler(session: session, serverName: "Scan", volumes: [volume],
            volumeAccess: [volume.volumeID: AFPVolumeAccess(guestReadOnly: false)])
    }

    func connect() async throws {}
    func disconnect() async { await handler.close() }
    func openSession() async throws {}

    /// Status block with "No User Authent" and AFP 2.1 (Inside AppleTalk, 2nd Ed., page 13-59).
    func getServerStatus() async throws -> Data {
        func list(_ text: String) -> Data { Data([1, UInt8(text.utf8.count)]) + Data(text.utf8) }
        let name = Data([4]) + Data("Scan".utf8), machine = Data([3]) + Data("Mac".utf8)
        let versions = list("AFPVersion 2.1"), uams = list("No User Authent")
        var out = Data()
        let machineOffset = 10 + name.count
        for offset in [machineOffset, machineOffset + machine.count, machineOffset + machine.count + versions.count, 0, 0] {
            out.append(contentsOf: [UInt8(offset >> 8), UInt8(offset & 0xFF)])
        }
        return out + name + machine + versions + uams
    }

    func sendAFPCommand(_ commandData: Data) async throws -> Data {
        try await run(commandData, nil)
    }

    func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        try await run(commandData, writeData)
    }

    /// One command at a time, so that the last reply is this command's.
    private var running: Task<AFPServerResponse?, Never>?

    private func run(_ command: Data, _ writeData: Data?) async throws -> Data {
        let task = Task { [previous = running, session, handler] in
            _ = await previous?.value
            await session.add(command, writeData: writeData)
            await handler.runPending()
            return await session.responses.last
        }
        running = task
        guard let reply = await task.value else { throw AFPError.protocolError("No reply") }
        guard reply.errorCode == 0 else { throw AFPError.afpError(code: reply.errorCode, payload: reply.payload) }
        return reply.payload
    }
}

@Suite("Directory scanner", .timeLimit(.minutes(1)))
struct DirectoryScannerTests {
    private func openSession(_ volume: any AFPServerVolume, readOnly: Bool = true) async throws -> AFPSession {
        let session = AFPSession(
            config: AFPSessionConfig(transport: .appleTalk(EtherTalkLink(interface: "test")), readOnly: readOnly),
            transport: DirectTransport(volume: volume)
        )
        try await session.connect()
        try await session.loginGuest()
        try await session.openVolume(volume.name)
        return session
    }

    @Test("A typed path names items with '/' in the name, in any folder")
    func typedPaths() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aft-typed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let inner = root.appendingPathComponent("In:Out/2026")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try Data("found".utf8).write(to: inner.appendingPathComponent("May 1:2"))
        let session = try await openSession(
            LocalFilesystemVolume(name: "Disk", volumeID: 1, rootPath: root, readOnly: false),
            readOnly: false
        )

        let item = try await session.locate(AFPPath("In:Out/2026/May 1:2"))
        #expect(item.name == "May 1/2")
        #expect(try await session.download(item.name, in: item.directoryID).dataFork == Data("found".utf8))
        try await session.rename(from: item.name, to: "June 1/2", in: item.directoryID)
        #expect(FileManager.default.fileExists(atPath: inner.appendingPathComponent("June 1:2").path))

        try await session.changeDirectory("In:Out/2026")
        #expect(await session.getCurrentPath() == "/Disk/In:Out/2026")
        #expect(try await session.locate("June 1:2").directoryID == session.directoryID)
        #expect(try await session.locate("/In:Out/2026").name == "2026")
        let parent = try await session.locate("..")
        #expect(try await session.listDirectory(parent.name, in: parent.directoryID).items.map(\.name) == ["2026"])
        try await session.changeDirectory("/")
        try await session.changeDirectory(named: "In/Out")
        #expect(await session.directoryPath.string == "/In:Out")
    }

    @Test("Folders with '/' in the name are entered, and the current folder does not change")
    func slashInFolderName() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aft-scan-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        // ":" in a host name is "/" on the Mac.
        let folder = root.appendingPathComponent("In:Out")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appendingPathComponent("Note"))
        let session = try await openSession(LocalFilesystemVolume(name: "Disk", volumeID: 1, rootPath: root, readOnly: true))
        let before = await session.getCurrentPath()
        let scan = try await DirectoryScanner.scan(session: session, remotePath: "/", localBasePath: "/dst")
        #expect(scan.files.map(\.dirPath) == [["In/Out"]])
        #expect(scan.files.map(\.localPath) == ["/dst/In:Out/Note"])
        #expect(scan.directoryComponents == [[], ["In/Out"]])
        #expect(scan.skippedDirs.isEmpty)
        #expect(await session.getCurrentPath() == before)
    }

    @Test("A folder that contains itself or is named '..' is skipped")
    func hostileListing() async throws {
        let host = StatusHost()
        // One listing for every folder: "Loop" and "..", both with ID 20.
        var listing = RecordWriter()
        listing.u16(2)
        for name in ["Loop", ".."] {
            listing.u32(20); listing.u32(2); listing.u8(1); listing.u16(0); listing.u32(0); listing.u32(0)
            listing.bytes([UInt8](repeating: 0, count: 32)); listing.u64(0); listing.u64(0); listing.u16(2)
            listing.string(name)
        }
        host.answer(.volumeEnumerate, listing.buffer)
        let session = try await openSession(
            HostVolume(name: "Shared", volumeID: 1, isReadOnly: true, hostsDesktop: true, canMove: true, host: host)
        )
        let scan = try await DirectoryScanner.scan(session: session, remotePath: "/", localBasePath: "/dst")
        #expect(scan.directories == ["/dst", "/dst/Loop"])
        #expect(!scan.skippedDirs.isEmpty)
        #expect(scan.directories.allSatisfy { !$0.contains("..") })
    }

    @Test("Folders below the depth limit are reported as skipped")
    func depthLimit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aft-deep-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let path = Array(repeating: "d", count: DirectoryScanner.maximumDepth + 3).joined(separator: "/")
        try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
        let session = try await openSession(LocalFilesystemVolume(name: "Disk", volumeID: 1, rootPath: root, readOnly: true))
        let scan = try await DirectoryScanner.scan(session: session, remotePath: "/", localBasePath: "/dst")
        #expect(scan.dirCount == DirectoryScanner.maximumDepth + 1)
        #expect(scan.skippedDirs.count == 1)
    }
}

/// One file whose size is given as 1000 bytes. Reads return at most 300 bytes and end at `available`.
private actor ShortReadVolume: AFPServerVolume {
    nonisolated let name = "Disk"
    nonisolated let volumeID: UInt16 = 1
    nonisolated let isReadOnly = true
    let available: Int
    init(available: Int) { self.available = available }

    struct Fork: ForkHandle {
        let available: Int
        func read(offset: Int64, length: Int32) async throws -> Data {
            Data((Int(offset)..<max(Int(offset), min(available, Int(offset) + min(300, Int(length))))).map { UInt8($0 & 0xFF) })
        }
        func write(offset: Int64, data: Data) async throws -> Int64 { throw AFPVolumeError.accessDenied }
        func getLength() async -> Int64 { 1000 }
        func setLength(_ length: Int64) async throws {}
        func close() async throws {}
    }

    func getVolumeInfo() async -> VolumeInfo { VolumeInfo() }
    func enumerate(directoryID: UInt32, path: String) async throws -> [ServerFileInfo] { [] }
    func getFileDirParams(directoryID: UInt32, path: String) async throws -> ServerFileInfo {
        var info = ServerFileInfo()
        info.nodeID = path.isEmpty ? 2 : 20
        info.parentDirectoryID = path.isEmpty ? 1 : 2
        info.isDirectory = path.isEmpty
        info.name = path.isEmpty ? name : path
        info.dataForkLength = path.isEmpty ? 0 : 1000
        return info
    }
    func createFile(directoryID: UInt32, name: String) async throws {}
    func createDirectory(directoryID: UInt32, name: String) async throws -> UInt32 { 0 }
    func delete(directoryID: UInt32, path: String) async throws {}
    func rename(directoryID: UInt32, oldPath: String, newName: String) async throws {}
    func openFork(directoryID: UInt32, path: String, resourceFork: Bool, accessMode: UInt16) async throws -> any ForkHandle {
        Fork(available: available)
    }
}

extension DirectoryScannerTests {
    @Test("A download is complete or fails, however little each read returns")
    func shortReads() async throws {
        let whole = try await openSession(ShortReadVolume(available: 1000))
        #expect(try await whole.download("File").dataFork == Data((0..<1000).map { UInt8($0 & 0xFF) }))
        await whole.disconnect()
        let cut = try await openSession(ShortReadVolume(available: 700))
        await #expect(throws: AFPSessionError.self) { _ = try await cut.download("File") }
        await cut.disconnect()
    }

    @Test("Moving a file to another folder keeps its identity")
    func moveOnServer() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aft-move-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Target"), withIntermediateDirectories: true)
        try Data("text".utf8).write(to: root.appendingPathComponent("Letter"))
        let session = try await openSession(
            LocalFilesystemVolume(name: "Disk", volumeID: 1, rootPath: root, readOnly: false), readOnly: false
        )
        let target = try await session.getFileInfo("Target").nodeID
        let before = try await session.getFileInfo("Letter").nodeID
        try await session.move("Letter", from: 2, to: target, as: "Moved")
        #expect(try await session.getFileInfo("Moved", in: target).nodeID == before)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Letter").path))
        await session.disconnect()
    }
}

/// A server that invents new folders in every folder it is asked for.
private actor EndlessVolume: AFPServerVolume {
    nonisolated let name = "Disk"
    nonisolated let volumeID: UInt16 = 1
    nonisolated let isReadOnly = true
    private var next: UInt32 = 100
    private(set) var listings = 0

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
        var info = ServerFileInfo()
        info.nodeID = path.isEmpty ? directoryID : 20
        info.parentDirectoryID = path.isEmpty ? 1 : 2
        info.isDirectory = true
        info.name = path.isEmpty ? name : path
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

extension DirectoryScannerTests {
    @Test("A scan ends when the server lists new folders for ever", arguments: [
        AFPTreeLimit(items: 1000), AFPTreeLimit(pathBytes: 5_000),
    ])
    func endlessFolders(limit: AFPTreeLimit) async throws {
        let volume = EndlessVolume()
        let session = try await openSession(volume)
        await #expect(throws: AFPTreeLimit.Exceeded.self) {
            _ = try await DirectoryScanner.scan(session: session, remotePath: "/", localBasePath: "/dst", limit: limit)
        }
        #expect(await volume.listings <= 25)
    }
}

@Suite("The ._ file of a mounted volume", .timeLimit(.minutes(1)))
struct AppleDoubleHelperTests {
    @Test("A new type is seen although the date stays", arguments: [false, true])
    func newTypeWithSameDate(hadTypeBefore: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aft-sidecar-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("Note")
        try Data("x".utf8).write(to: file)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        func keepDate() throws {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        }
        let volume = LocalFilesystemVolume(name: "Disk", volumeID: 1, rootPath: root, readOnly: false)
        let session = AFPSession(
            config: AFPSessionConfig(transport: .appleTalk(EtherTalkLink(interface: "test"))), transport: DirectTransport(volume: volume)
        )
        try await session.connect()
        try await session.loginGuest()
        try await session.openVolume("Disk")
        let volumeID = try #require(await session.currentVolumeID)
        // Asks the server each time.
        let helper = AppleDoubleHelper(client: await session.afpClient, cacheTTL: 0)
        func type() async throws -> String? {
            let info = try await helper.getAppleDoubleFileInfo(volumeID: volumeID, directoryID: 2, filename: "Note")
            let data = try await helper.readAppleDouble(volumeID: volumeID, directoryID: 2, filename: "Note")
            #expect((info == nil) == (data == nil))
            return data.flatMap { AppleDouble.parse($0)?.finderInfo }.map { FinderInfo(data: $0).fileType.stringValue }
        }

        if hadTypeBefore { try await session.setTypeCreator("Note", type: "TEXT", creator: "ttxt") }
        try keepDate()
        #expect(try await type() == (hadTypeBefore ? "TEXT" : nil))
        try await session.setTypeCreator("Note", type: "PICT", creator: "ogle")
        try keepDate()
        #expect(try await type() == "PICT")
    }
}
