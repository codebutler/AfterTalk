// AFPServerHardeningTests.swift
// AFPServerTests
//
// Regression tests for crashes, wrong-object access and fork synchronization in the AFP server.

#if !os(WASI)

import Foundation
import Testing
import TestSupport
@testable import AFPProtocol
@testable import AFPServer
import ClassicMacFormats
import Utilities

@Suite("AFP server hardening")
struct AFPServerHardeningTests {

    private func write(_ text: String, _ url: URL) throws { try Data(text.utf8).write(to: url) }

    private func expectError(
        _ code: AFPResultCode, sourceLocation: SourceLocation = #_sourceLocation, _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            Issue.record("expected \(code)", sourceLocation: sourceLocation)
        } catch let error as AFPVolumeError {
            #expect(error.resultCode == code.rawValue, sourceLocation: sourceLocation)
        } catch let error as AFPError {
            #expect(error.resultCode == code.rawValue, sourceLocation: sourceLocation)
        } catch {
            Issue.record("unexpected error \(error)", sourceLocation: sourceLocation)
        }
    }

    // MARK: - Volume

    @Test("A one-character file name in the share root can be listed, looked up, renamed and deleted")
    func oneCharacterName() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("x", root.appendingPathComponent("a"))
        let volume = LocalFilesystemVolume(name: "V", volumeID: 1, rootPath: root)
        #expect(try await volume.enumerate(directoryID: 2, path: "").map(\.name) == ["a"])
        #expect(try await volume.getFileDirParams(directoryID: 2, path: "a").parentDirectoryID == 2)
        try await volume.rename(directoryID: 2, oldPath: "a", newName: "b")
        try await volume.delete(directoryID: 2, path: "b")
        #expect(try await volume.enumerate(directoryID: 2, path: "").isEmpty)
    }

    @Test("A private folder in the share can be neither seen nor opened")
    func privateFolder() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let clients = root.appendingPathComponent("Clients")
        try FileManager.default.createDirectory(at: clients, withIntermediateDirectories: true)
        try write("private", clients.appendingPathComponent("disk"))
        try write("public", root.appendingPathComponent("Clients list"))
        let volume = LocalFilesystemVolume(name: "V", volumeID: 1, rootPath: root, privatePaths: [clients.path])
        #expect(try await volume.enumerate(directoryID: 2, path: "").map(\.name) == ["Clients list"])
        #expect(try await volume.getFileDirParams(directoryID: 2, path: "").offspringCount == 1)
        for path in ["Clients", "CLIENTS", "Clients:disk", "clients:disk"] {
            await #expect(throws: (any Error).self) { _ = try await volume.getFileDirParams(directoryID: 2, path: path) }
            await #expect(throws: (any Error).self) {
                _ = try await volume.openFork(directoryID: 2, path: path, resourceFork: false, accessMode: 1)
            }
        }
        await #expect(throws: (any Error).self) { try await volume.delete(directoryID: 2, path: "Clients") }
        #expect(FileManager.default.fileExists(atPath: clients.appendingPathComponent("disk").path))
    }

    @Test("An unknown or stale directory ID is an error, never the share root")
    func staleDirectoryID() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let doc = root.appendingPathComponent("doc")
        try write("precious", doc)
        let volume = LocalFilesystemVolume(name: "V", volumeID: 1, rootPath: root)
        let stale = try await volume.createDirectory(directoryID: 2, name: "sub")
        try await volume.delete(directoryID: 2, path: "sub")
        for id in [stale, 99_999, 0] as [UInt32] {
            await expectError(.objectNotFound) { try await volume.delete(directoryID: id, path: "doc") }
            await expectError(.objectNotFound) { try await volume.rename(directoryID: id, oldPath: "doc", newName: "x") }
            await expectError(.objectNotFound) { _ = try await volume.getFileDirParams(directoryID: id, path: "doc") }
            await expectError(.objectNotFound) {
                _ = try await volume.openFork(directoryID: id, path: "doc", resourceFork: false, accessMode: 3)
            }
            await expectError(.dirNotFound) { _ = try await volume.enumerate(directoryID: id, path: "") }
        }
        #expect(try String(contentsOf: doc, encoding: .utf8) == "precious")
    }

    @Test("A folder cannot be opened as a fork")
    func directoryFork() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let volume = LocalFilesystemVolume(name: "V", volumeID: 1, rootPath: root)
        _ = try await volume.createDirectory(directoryID: 2, name: "folder")
        for resource in [false, true] {
            await expectError(.objectTypeErr) {
                _ = try await volume.openFork(directoryID: 2, path: "folder", resourceFork: resource, accessMode: 1)
            }
        }
    }

    @Test("Dates outside the AFP range are clamped", arguments: [-2_082_844_800.0, 4_000_000_000.0])
    func extremeDates(seconds: Double) async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("old file")
        try write("x", file)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: seconds)], ofItemAtPath: file.path
        )
        let volume = LocalFilesystemVolume(name: "V", volumeID: 1, rootPath: root)
        let item = try #require(try await volume.enumerate(directoryID: 2, path: "").first)
        #expect(Int32(bitPattern: item.modificationDate) == (seconds < 0 ? Int32.min : Int32.max))
    }

    @Test("A folder with more than 65,535 items reports 65,535")
    func hugeFolder() async throws {
        try await onOwnThreads {
            let root = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: root) }
            let big = root.appendingPathComponent("big")
            try FileManager.default.createDirectory(at: big, withIntermediateDirectories: false)
            for index in 0..<65_537 {
                #expect(FileManager.default.createFile(atPath: big.path + "/\(index)", contents: nil))
            }
            let volume = LocalFilesystemVolume(name: "V", volumeID: 1, rootPath: root)
            #expect(try await volume.getFileDirParams(directoryID: 2, path: "big").offspringCount == UInt16.max)
        }
    }

    @Test("A folder named like the volume is itself, not the root")
    func folderNamedLikeVolume() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let volume = LocalFilesystemVolume(name: "Public", volumeID: 1, rootPath: root)
        #expect(try await volume.getFileDirParams(directoryID: 2, path: "Public").nodeID == 2)
        let id = try await volume.createDirectory(directoryID: 2, name: "Public")
        #expect(try await volume.getFileDirParams(directoryID: 2, path: "Public").nodeID == id)
        await expectError(.objectNotFound) { _ = try await volume.getFileDirParams(directoryID: id, path: "Public") }
    }

    @Test("IDs and metadata below a renamed folder follow it")
    func renameSubtree() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let volume = LocalFilesystemVolume(name: "V", volumeID: 1, rootPath: root)
        let outer = try await volume.createDirectory(directoryID: 2, name: "A")
        let inner = try await volume.createDirectory(directoryID: outer, name: "B")
        try await volume.createFile(directoryID: inner, name: "f")
        var params = SettableFileDirParams()
        params.bitmap = SettableFileDirParams.backupDateBit
        params.backupDate = 1234
        try await volume.setFileDirParams(directoryID: inner, path: "f", params: params)
        try await volume.rename(directoryID: 2, oldPath: "A", newName: "C")
        #expect(try await volume.getFileDirParams(directoryID: inner, path: "f").backupDate == 1234)
        #expect(try await volume.getFileDirParams(directoryID: 2, path: "C").nodeID == outer)
    }

    @Test("A folder holding something hidden is not empty; orphaned AppleDouble files do not count")
    func hiddenContents() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let volume = LocalFilesystemVolume(name: "V", volumeID: 1, rootPath: root)
        _ = try await volume.createDirectory(directoryID: 2, name: "d")
        let hidden = root.appendingPathComponent("d/.keep")
        try write("x", hidden)
        try write("x", root.appendingPathComponent("d/._gone"))
        await expectError(.dirNotEmpty) { try await volume.delete(directoryID: 2, path: "d") }
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("d/._gone").path))
        try FileManager.default.removeItem(at: hidden)
        try await volume.delete(directoryID: 2, path: "d")
    }

    // MARK: - Resource forks and FinderInfo on disk

    #if !os(macOS)
    @Test("A resource fork is stored as AppleDouble, grows and shrinks in place, and keeps FinderInfo")
    func appleDoubleFork() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let volume = LocalFilesystemVolume(name: "V", volumeID: 1, rootPath: root)
        try await volume.createFile(directoryID: 2, name: "file")
        let fork = try await volume.openFork(directoryID: 2, path: "file", resourceFork: true, accessMode: 3)
        #expect(try await fork.write(offset: 0, data: Data("resources".utf8)) == 9)
        // FinderInfo set while the fork is open must not detach the open handle.
        var params = SettableFileDirParams()
        params.bitmap = SettableFileDirParams.finderInfoBit
        params.finderInfo = Data("TEXTttxt".utf8) + Data(count: 24)
        try await volume.setFileDirParams(directoryID: 2, path: "file", params: params)
        #expect(try await fork.write(offset: 9, data: Data("!".utf8)) == 10)
        #expect(try await fork.getLength() == 10)
        #expect(try await fork.read(offset: 5, length: 100) == Data("rces!".utf8))
        try await fork.close()

        let sidecar = root.appendingPathComponent("._file")
        var parsed = try #require(AppleDouble.parse(try Data(contentsOf: sidecar)))
        #expect(parsed.resourceFork == Data("resources!".utf8))
        #expect(parsed.finderInfo == params.finderInfo)

        // A new server (nothing cached) still knows Type and Creator.
        let restarted = LocalFilesystemVolume(name: "V", volumeID: 1, rootPath: root)
        let info = try await restarted.getFileDirParams(directoryID: 2, path: "file")
        #expect(info.finderInfo == params.finderInfo)
        #expect(info.resourceForkLength == 10)
        let again = try await restarted.openFork(directoryID: 2, path: "file", resourceFork: true, accessMode: 3)
        try await again.setLength(3)
        try await again.close()
        parsed = try #require(AppleDouble.parse(try Data(contentsOf: sidecar)))
        #expect(parsed.resourceFork == Data("res".utf8))
        #expect(parsed.finderInfo == params.finderInfo)

        try await restarted.rename(directoryID: 2, oldPath: "file", newName: "other")
        #expect(try await restarted.getFileDirParams(directoryID: 2, path: "other").resourceForkLength == 3)
        #expect(!FileManager.default.fileExists(atPath: sidecar.path))
    }

    @Test("A sidecar written by another program is read as AppleDouble; a bare fork from an older AfterTalk is converted")
    func existingSidecars() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let info = Data("APPLWILD".utf8) + Data(count: 24)
        for name in ["foreign", "legacy"] { try write("data", root.appendingPathComponent(name)) }
        try AppleDouble.build(finderInfo: info, resourceFork: Data("fork".utf8))
            .write(to: root.appendingPathComponent("._foreign"))
        try write("bare fork contents, longer than a header", root.appendingPathComponent("._legacy"))

        let volume = LocalFilesystemVolume(name: "V", volumeID: 1, rootPath: root)
        let foreign = try await volume.getFileDirParams(directoryID: 2, path: "foreign")
        #expect(foreign.finderInfo == info)
        #expect(foreign.resourceForkLength == 4)
        #expect(try await volume.getFileDirParams(directoryID: 2, path: "legacy").resourceForkLength == 40)
        let fork = try await volume.openFork(directoryID: 2, path: "legacy", resourceFork: true, accessMode: 3)
        #expect(try await fork.read(offset: 0, length: 4) == Data("bare".utf8))
        #expect(try await fork.write(offset: 0, data: Data("BARE".utf8)) == 4)
        try await fork.close()
        let parsed = try #require(AppleDouble.parse(try Data(contentsOf: root.appendingPathComponent("._legacy"))))
        #expect(parsed.resourceFork == Data("BARE fork contents, longer than a header".utf8))
    }
    #endif

    // MARK: - Open and lock table

    private func key(_ node: UInt32 = 20) -> AFPByteRangeLockTable.ForkKey {
        .init(volumeID: 1, directoryID: node, foldedPath: [], isResourceFork: false)
    }

    /// *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-37, Table 13-1: for each current (deny, access)
    /// pair and each new deny mode, the new access modes that succeed. Modes are 0 none, 1 read,
    /// 2 write, 3 read-write; deny likewise. New deny order: read-write, write, read, none.
    @Test("Table 13-1: access and deny modes")
    func denyModeTable() {
        let all: Set<UInt16> = [0, 1, 2, 3], none: Set<UInt16> = [0], r: Set<UInt16> = [0, 1], w: Set<UInt16> = [0, 2]
        let x: Set<UInt16> = []
        let table: [(deny: UInt16, access: UInt16, allowed: [Set<UInt16>])] = [
            (3, 0, [none, none, none, none]), (3, 1, [x, none, x, none]), (3, 3, [x, x, x, none]), (3, 2, [x, x, none, none]),
            (2, 0, [r, r, r, r]), (2, 1, [x, r, x, r]), (2, 3, [x, x, x, r]), (2, 2, [x, x, r, r]),
            (1, 0, [w, w, w, w]), (1, 1, [x, w, x, w]), (1, 3, [x, x, x, w]), (1, 2, [x, x, w, w]),
            (0, 0, [all, all, all, all]), (0, 1, [x, all, x, all]), (0, 3, [x, x, x, all]), (0, 2, [x, x, all, all]),
        ]
        for row in table {
            for (newDeny, allowed) in zip([3, 2, 1, 0] as [UInt16], row.allowed) {
                for newAccess in all {
                    let locks = AFPByteRangeLockTable()
                    #expect(locks.open(forkKey: key(), sessionID: 1, forkRef: 1, accessMode: row.deny << 4 | row.access))
                    #expect(
                        locks.open(forkKey: key(), sessionID: 2, forkRef: 1, accessMode: newDeny << 4 | newAccess)
                            == allowed.contains(newAccess),
                        "current deny \(row.deny) access \(row.access), new deny \(newDeny) access \(newAccess)"
                    )
                }
            }
        }
    }

    @Test("One session cannot exhaust the server-wide byte-range lock table")
    func perSessionLockCap() {
        let locks = AFPByteRangeLockTable()
        // Session 1 takes its whole per-session allowance with non-overlapping one-byte ranges.
        for i in 0..<AFPByteRangeLockTable.maxLocksPerSession {
            #expect(locks.acquire(forkKey: key(), sessionID: 1, forkRef: 1, start: Int64(i), length: 1) == .noError)
        }
        // One more for session 1 is refused, even though the server-wide table is far from full.
        #expect(
            locks.acquire(
                forkKey: key(), sessionID: 1, forkRef: 1,
                start: Int64(AFPByteRangeLockTable.maxLocksPerSession), length: 1
            ) == .noMoreLocks
        )
        // A different session can still acquire locks.
        #expect(locks.acquire(forkKey: key(), sessionID: 2, forkRef: 1, start: 10_000_000, length: 1) == .noError)
    }

    @Test("Closing a fork, a session or a volume releases its deny modes")
    func releaseOpens() {
        let locks = AFPByteRangeLockTable()
        func exclusive(_ session: UInt32) -> Bool { locks.open(forkKey: key(), sessionID: session, forkRef: 7, accessMode: 0x33) }
        #expect(exclusive(1)); #expect(!exclusive(2))
        locks.release(sessionID: 1, forkRef: 7)
        #expect(exclusive(2)); locks.release(sessionID: 2)
        #expect(exclusive(3)); locks.release(volumeID: 1)
        #expect(exclusive(4))
        #expect(locks.open(forkKey: key(21), sessionID: 5, forkRef: 1, accessMode: 0x33))
    }

    // MARK: - Over TCP

    private func withServer(
        configure: (inout AFPServerConfig) -> Void = { _ in }, _ body: (UInt16, URL) async throws -> Void
    ) async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(String(repeating: "0", count: 100), root.appendingPathComponent("db file"))
        var config = AFPServerConfig(
            serverName: "Hardening", enableAppleTalk: false, enableTCP: true, tcpHost: "127.0.0.1", tcpPort: 0,
            advertisedTCPAddresses: ["127.0.0.1"], enableBonjour: false, enableSLP: false
        )
        config.volumeAccess[1] = AFPVolumeAccess(guestReadOnly: false)
        configure(&config)
        let server = try await AFPServerCore(
            config: config, volumes: [LocalFilesystemVolume(name: "Share", volumeID: 1, rootPath: root)]
        )
        let task = Task { try? await server.start() }
        await server.waitUntilListening()
        do {
            try await body(try #require(await server.boundTCPPort), root)
        } catch {
            await server.stop(); task.cancel()
            throw error
        }
        await server.stop()
        task.cancel()
    }

    private func guest(_ port: UInt16) async throws -> (AFPClient, UInt16) {
        let client = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await client.connect()
        try await client.loginGuest()
        return (client, try await client.openVolume(name: "Share"))
    }

    @Test("Deny modes and byte-range locks hold between two clients; an open file cannot be deleted")
    func synchronizationOverTCP() async throws {
        try await withServer { port, root in
            let (a, volumeA) = try await guest(port), (b, volumeB) = try await guest(port)
            let shared = try await a.openFork(volumeID: volumeA, directoryID: 2, path: "db file", resourceFork: false, accessMode: .readWrite)
            // FPByteRangeLock (1): flags, OForkRefNum, Offset, Length (p. 13-60).
            _ = try await a.command([1, 0, UInt8(shared >> 8), UInt8(shared & 0xFF)] + [0, 0, 0, 10, 0, 0, 0, 20])

            let other = try await b.openFork(volumeID: volumeB, directoryID: 2, path: "db file", resourceFork: false, accessMode: .readWrite)
            await expectError(.lockErr) { _ = try await b.write(forkRefNum: other, offset: 0, data: Data(repeating: 1, count: 11)) }
            #expect(try Data(contentsOf: root.appendingPathComponent("db file")).allSatisfy { $0 == 0x30 })
            #expect(try await b.write(forkRefNum: other, offset: 0, data: Data(repeating: 0x31, count: 10)) == 10)
            #expect(try await a.write(forkRefNum: shared, offset: 10, data: Data(repeating: 0x32, count: 5)) == 15)
            await expectError(.lockErr) { _ = try await b.readExt(forkRefNum: other, offset: 12, length: 5) }

            await expectError(.fileBusy) { try await b.delete(volumeID: volumeB, directoryID: 2, path: "db file") }
            // Renaming is allowed, and the locks stay with the file.
            try await b.rename(volumeID: volumeB, directoryID: 2, oldPath: "db file", newName: "moved")
            await expectError(.lockErr) { _ = try await b.write(forkRefNum: other, offset: 12, data: Data([1])) }

            await a.disconnect()
            for _ in 0..<100 where (try? await b.write(forkRefNum: other, offset: 12, data: Data([0x33]))) == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(try Data(contentsOf: root.appendingPathComponent("moved"))[12] == 0x33)
            try await b.closeFork(other)
            try await b.delete(volumeID: volumeB, directoryID: 2, path: "moved")
            await b.disconnect()
        }
    }

    @Test("A read-only guest cannot delete")
    func readOnlyGuest() async throws {
        try await withServer(configure: { $0.volumeAccess[1] = AFPVolumeAccess(guestReadOnly: true) }) { port, _ in
            let (client, volume) = try await guest(port)
            do {
                try await client.delete(volumeID: volume, directoryID: 2, path: "db file")
                Issue.record("a guest deleted a file")
            } catch is AFPError {}
            await client.disconnect()
        }
    }

    @Test("Cleartext is not offered on TCP unless named, and the client does not fall back to it")
    func cleartext() async throws {
        let cleartext = AFPServerUAM.cleartext.rawValue
        let users = [AFPServerUser(username: "alex", password: "secret")]
        var config = AFPServerConfig(serverName: "S")
        config.users = users
        config.supportedUAMs = AFPServerUAM.allNames
        #expect(!config.advertisedUAMs(for: .localLAN, transport: .tcp).contains(cleartext))
        #expect(config.advertisedUAMs(for: .localLAN, transport: .etherTalk).contains(cleartext))
        config.transportUAMPolicy = try #require(.preset(named: "all"))
        #expect(config.advertisedUAMs(for: .localLAN, transport: .tcp).contains(cleartext))

        try await withServer(configure: {
            $0.users = users
            $0.transportUAMPolicy = AFPTransportUAMPolicy(tcpUAMs: [cleartext])
        }) { port, _ in
            let client = AFPClient(host: "127.0.0.1", port: port)
            try await client.connect()
            do {
                try await client.login(username: "alex", password: "secret")
                Issue.record("the password was sent in the clear")
            } catch AFPError.cleartextPasswordRequired {}
            try await client.login(username: "alex", password: "secret", allowCleartext: true)
            try await client.reconnect(username: "alex", password: "secret")
            await client.disconnect()
            try await client.connect()
            try await client.login(method: .cleartext, user: Array("alex".utf8), password: Array("secret".utf8))
            try await client.reconnect(username: "alex", password: "secret")
            await client.disconnect()
        }
    }

    @Test("Changing a password does not fall back to cleartext after an encrypted login")
    func changePasswordCleartext() async throws {
        let store = InMemoryAFPUserStore(users: [AFPServerUser(username: "alex", password: "secret")])
        try await withServer(configure: {
            $0.userStore = store
            // DHX2 has no password change in this client, so cleartext is all that is left.
            $0.transportUAMPolicy = AFPTransportUAMPolicy(tcpUAMs: [AFPServerUAM.dhx2.rawValue, AFPServerUAM.cleartext.rawValue])
        }) { port, _ in
            let client = AFPClient(host: "127.0.0.1", port: port)
            try await client.connect()
            try await client.login(username: "alex", password: "secret")
            do {
                try await client.changePassword(username: "alex", oldPassword: "secret", newPassword: "newer")
                Issue.record("the passwords were sent in the clear")
            } catch AFPError.cleartextPasswordRequired {}
            await client.disconnect()
        }
    }

    @Test("Logging out closes the user's forks, and their deny modes with them")
    func logoutCloses() async throws {
        try await withServer { port, _ in
            let (a, volumeA) = try await guest(port), (b, volumeB) = try await guest(port)
            let mode: ForkAccessMode = [.read, .write, .denyRead, .denyWrite]
            let ref = try await a.openFork(volumeID: volumeA, directoryID: 2, path: "db file", resourceFork: false, accessMode: mode)
            await expectError(.denyConflict) {
                _ = try await b.openFork(volumeID: volumeB, directoryID: 2, path: "db file", resourceFork: false, accessMode: .read)
            }
            _ = try await a.command([20, 0])  // FPLogout
            _ = try await b.openFork(volumeID: volumeB, directoryID: 2, path: "db file", resourceFork: false, accessMode: .read)
            try await a.loginGuest()
            await expectError(.paramErr) { _ = try await a.readExt(forkRefNum: ref, offset: 0, length: 1) }
            await a.disconnect(); await b.disconnect()
        }
    }

    @Test("Guessing a volume password locks the client out")
    func volumePasswordThrottle() async throws {
        try await withServer(configure: { $0.volumeAccess[1] = AFPVolumeAccess(password: Array("right".utf8)) }) { port, _ in
            let client = AFPClient(host: "127.0.0.1", port: port)
            try await client.connect()
            try await client.loginGuest()
            for _ in 0..<LoginThrottle.maxFailuresPerClient {
                await #expect(throws: AFPError.self) { try await client.openVolume(name: "Share", password: "wrong") }
            }
            await #expect(throws: AFPError.self) { try await client.openVolume(name: "Share", password: "right") }
            await client.disconnect()
        }
    }

    @Test("Many pipelined writes to one fork arrive in order")
    func requestOrder() async throws {
        try await withServer { port, root in
            let transport = NIODSIFrameTransport(host: "127.0.0.1", port: port)
            try await transport.connect()
            func send(_ command: DSICommand, _ id: UInt16, _ afp: Data, body: Data = Data()) async throws {
                var frame = DSIPacketBuilder.requestHeader(
                    command: command, requestID: id, writeOffset: command == .write ? UInt32(afp.count) : 0,
                    payloadLength: UInt32(afp.count + body.count)
                )
                frame.append(afp); frame.append(body)
                try await transport.send(frame)
            }
            func reply(_ id: UInt16) async throws -> (error: Int32, payload: Data) {
                while true {
                    let frame = try await transport.recv()
                    let header = try DSIHeader(data: frame)
                    if header.isReply && header.requestID == id {
                        return (Int32(bitPattern: header.errorCode), Data(frame.dropFirst(DSIHeader.size)))
                    }
                }
            }
            try await send(.openSession, 1, Data()); _ = try await reply(1)
            try await send(.command, 2, AFPCommandBuilder.loginGuest(afpVersion: "AFP2.2")); #expect(try await reply(2).error == 0)
            var openVolume = Data([0x18, 0, 0, 0x20, 5]); openVolume.append(contentsOf: Array("Share".utf8))
            try await send(.command, 3, openVolume); #expect(try await reply(3).error == 0)
            var open = Data([0x1A, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0, 3, 2, 7]); open.append(contentsOf: Array("db file".utf8))
            try await send(.command, 4, open)
            let opened = try await reply(4)
            #expect(opened.error == 0)
            let ref = opened.payload.readUInt16(at: 2)
            // Each write covers the same byte: the last one sent must win. More of them than the
            // server holds unanswered, so reading also has to resume.
            for value in 0..<200 as Range<UInt16> {
                var write = Data([0x21, 0]); write.append(contentsOf: [UInt8(ref >> 8), UInt8(ref & 0xFF)])
                write.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 1])
                try await send(.write, 10 + value, write, body: Data([UInt8(value)]))
            }
            for value in 0..<200 as Range<UInt16> { #expect(try await reply(10 + value).error == 0) }
            #expect(try Data(contentsOf: root.appendingPathComponent("db file"))[0] == 199)
            await transport.disconnect()
        }
    }
}

#endif // !os(WASI)
