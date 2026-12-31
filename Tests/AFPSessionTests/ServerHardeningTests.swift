// ServerHardeningTests.swift
// AFPSessionTests
//
// The server's front door: nothing but login runs before login, only
// advertised UAMs are accepted, passwords are checked (uniformly, with a
// bound on attempts), and every name a client sends is validated once, at
// the request reader, by AFP's rules (no NUL, no `:`, 1-31 bytes): no
// volume ever sees an over-long, empty or `:` element, and `/` (an ordinary
// Mac name character) reaches it intact. The local-disk volume maps `/` to
// `:` itself and keeps every operation inside its root, symbolic links
// included.

import Foundation
import Testing
@testable import AFPProtocol
@testable import AFPServer
import Utilities

/// A volume that records every call and answers each with ObjectNotFound
/// (or a plain root for the root itself).
actor RecordingVolume: AFPServerVolume {
    nonisolated let name = "Shared"
    nonisolated let volumeID: UInt16 = 1
    nonisolated let isReadOnly = false
    private(set) var calls: [String] = []

    func getVolumeInfo() async -> VolumeInfo { calls.append("info"); var info = VolumeInfo(); info.freeBytes = 1 << 30; info.totalBytes = 1 << 31; return info }
    func enumerate(directoryID: UInt32, path: String) async throws -> [ServerFileInfo] { calls.append("enumerate \(path)"); return [] }
    func getFileDirParams(directoryID: UInt32, path: String) async throws -> ServerFileInfo {
        calls.append("get \(directoryID) \(path)")
        var info = ServerFileInfo()
        info.nodeID = 2; info.parentDirectoryID = 1; info.isDirectory = true; info.name = name
        if path.isEmpty && directoryID == 2 { return info }
        throw AFPVolumeError.objectNotFound
    }
    func createFile(directoryID: UInt32, name: String) async throws { calls.append("create \(name)") }
    func createDirectory(directoryID: UInt32, name: String) async throws -> UInt32 { calls.append("mkdir \(name)"); return 9 }
    func delete(directoryID: UInt32, path: String) async throws { calls.append("delete \(path)") }
    func rename(directoryID: UInt32, oldPath: String, newName: String) async throws { calls.append("rename \(oldPath) \(newName)") }
    func openFork(directoryID: UInt32, path: String, resourceFork: Bool, accessMode: UInt16) async throws -> any ForkHandle {
        calls.append("open \(path)")
        throw AFPVolumeError.objectNotFound
    }
    func move(directoryID: UInt32, path: String, to destinationID: UInt32, newName: String?) async throws { calls.append("move \(path)") }
}

/// A volume that accepts every call, with stable node IDs by name: a name
/// starting with "Dir" is a directory, any other a file. Records every name
/// it is handed.
actor SlashVolume: AFPServerVolume {
    static let file = "Q3/ report.txt"
    static let directory = "Dir/1"
    nonisolated let name = "Shared"
    nonisolated let volumeID: UInt16 = 1
    nonisolated let isReadOnly = false
    private(set) var names: [String] = []
    private var ids: [String: UInt32] = [:]

    private func id(_ name: String) -> UInt32 {
        if let id = ids[name] { return id }
        let id = UInt32(100 + ids.count)
        ids[name] = id
        return id
    }

    private func saw(_ names: String?...) { self.names += names.compactMap { $0 }.filter { !$0.isEmpty } }

    func getVolumeInfo() async -> VolumeInfo { var info = VolumeInfo(); info.freeBytes = 1 << 30; info.totalBytes = 1 << 31; return info }
    func enumerate(directoryID: UInt32, path: String) async throws -> [ServerFileInfo] {
        saw(path)
        return [try await getFileDirParams(directoryID: id(path), path: "Inside/1")]
    }
    func getFileDirParams(directoryID: UInt32, path: String) async throws -> ServerFileInfo {
        saw(path)
        var info = ServerFileInfo()
        if path.isEmpty {
            info.nodeID = directoryID; info.parentDirectoryID = directoryID == 2 ? 1 : 2; info.isDirectory = true; info.name = name
        } else {
            info.nodeID = id(path); info.parentDirectoryID = directoryID; info.isDirectory = path.hasPrefix("Dir"); info.name = path
        }
        return info
    }
    func createFile(directoryID: UInt32, name: String) async throws { saw(name) }
    func createDirectory(directoryID: UInt32, name: String) async throws -> UInt32 { saw(name); return id(name) }
    func delete(directoryID: UInt32, path: String) async throws { saw(path) }
    func rename(directoryID: UInt32, oldPath: String, newName: String) async throws { saw(oldPath, newName) }
    func openFork(directoryID: UInt32, path: String, resourceFork: Bool, accessMode: UInt16) async throws -> any ForkHandle {
        saw(path)
        return EmptyFork()
    }
    func setFileDirParams(directoryID: UInt32, path: String, params: SettableFileDirParams) async throws { saw(path) }
    func move(directoryID: UInt32, path: String, to destinationID: UInt32, newName: String?) async throws { saw(path, newName) }
}

struct EmptyFork: ForkHandle {
    func read(offset: Int64, length: Int32) async throws -> Data { Data() }
    func write(offset: Int64, data: Data) async throws -> Int64 { offset + Int64(data.count) }
    func getLength() async -> Int64 { 0 }
    func setLength(_ length: Int64) async throws {}
    func close() async throws {}
}

/// Concatenated bytes (keeps the type checker fast on long concatenations).
func cat(_ parts: [UInt8]...) -> Data { Data(parts.joined()) }

/// Pascal string of raw bytes.
private func pstr(_ bytes: [UInt8]) -> [UInt8] { [UInt8(bytes.count)] + bytes }
private func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
private func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }

@Suite("Server hardening: login, names, containment", .timeLimit(.minutes(1)))
struct ServerHardeningTests {
    static let users = [AFPServerUser(username: "Alice", password: "secret")]

    private func run(
        config: AFPServerConfig, volumes: [any AFPServerVolume] = [], shared: AFPServerSharedState = AFPServerSharedState(),
        _ script: (ScriptedSession) async -> Void
    ) async -> [AFPServerResponse] {
        let session = ScriptedSession()
        await script(session)
        let handler = AFPSessionHandler(session: session, id: 1, config: config, volumes: volumes, shared: shared)
        await handler.run()
        return await session.responses
    }

    private func config(guest: Bool, users: [AFPServerUser] = users) -> AFPServerConfig {
        AFPServerConfig(serverName: "Test", interface: "", localNode: 1, supportedUAMs: AFPServerUAM.allNames, allowGuest: guest, users: users,
                        volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)])
    }

    private func cleartextLogin(_ user: String, _ password: String) -> Data {
        var bytes: [UInt8] = [0x12] + pstr(Array("AFPVersion 2.1".utf8)) + pstr(Array("Cleartxt Passwrd".utf8)) + pstr(Array(user.utf8))
        if bytes.count % 2 != 0 { bytes.append(0) }
        var pw = Array(password.utf8.prefix(8))
        while pw.count < 8 { pw.append(0) }
        return Data(bytes + pw)
    }

    @Test("Advertised UAMs follow the configuration exactly")
    func advertisedUAMs() {
        #expect(config(guest: false).advertisedUAMs == ["Cleartxt Passwrd", "Randnum Exchange", "2-Way Randnum exchange", "DHCAST128", "DHX2"])
        #expect(config(guest: true, users: []).advertisedUAMs == ["No User Authent"])
        #expect(config(guest: false, users: []).advertisedUAMs.isEmpty)
    }

    @Test("Guest refused when guests are off; an unadvertised UAM is BadUAM")
    func guestAndUAM() async {
        let codes = await run(config: config(guest: false)) { session in
            await session.add(AFPCommandBuilder.loginGuest(afpVersion: "AFPVersion 2.1"))
            await session.add(cat([0x12], pstr(Array("AFPVersion 2.1".utf8)), pstr(Array("Client Krb v2".utf8))))
        }.map(\.errorCode)
        #expect(codes == [AFPServerResultCode.badUAM.rawValue, AFPServerResultCode.badUAM.rawValue])
        let noUsers = await run(config: config(guest: true, users: [])) { session in
            await session.add(cleartextLogin("Alice", "secret"))
            await session.add(AFPCommandBuilder.loginGuest(afpVersion: "AFPVersion 2.1"))
        }.map(\.errorCode)
        #expect(noUsers == [AFPServerResultCode.badUAM.rawValue, 0])
    }

    @Test("Wrong password and unknown user fail alike; the attempt limit then refuses with ParamErr")
    func passwordsAndLimits() async {
        let codes = await run(config: config(guest: false)) { session in
            await session.add(cleartextLogin("Alice", "wrong"))
            await session.add(cleartextLogin("Mallory", "secret"))
            await session.add(cleartextLogin("alice", "secret"))  // user names are case-insensitive
            await session.add(AFPCommandBuilder.logout())
        }.map(\.errorCode)
        #expect(codes == [AFPServerResultCode.userNotAuth.rawValue, AFPServerResultCode.userNotAuth.rawValue, 0, 0])
        let limited = await run(config: config(guest: false)) { session in
            for _ in 0..<5 { await session.add(cleartextLogin("Alice", "nope")) }
            await session.add(cleartextLogin("Alice", "secret"))
        }.map(\.errorCode)
        #expect(limited == Array(repeating: AFPServerResultCode.userNotAuth.rawValue, count: 5) + [AFPServerResultCode.paramErr.rawValue])
    }

    @Test("Randnum and 2-Way Randnum logins against the configured user")
    func randnum() async throws {
        let session = ScriptedSession()
        let handler = AFPSessionHandler(session: session, id: 1, config: config(guest: false), volumes: [], shared: AFPServerSharedState())
        // Drive the handler one command at a time: LoginCont needs the challenge.
        func send(_ payload: Data) async -> AFPServerResponse {
            await session.add(payload)
            await handler.runPending()
            return await session.responses.last!
        }
        for (uam, shift) in [("Randnum Exchange", false), ("2-Way Randnum exchange", true)] {
            let challenge = await send(cat([0x12], pstr(Array("AFPVersion 2.1".utf8)), pstr(Array(uam.utf8)), pstr(Array("Alice".utf8))))
            #expect(challenge.errorCode == AFPServerResultCode.authContinue.rawValue)
            let id = Array(challenge.payload.prefix(2))
            let random = Data(challenge.payload.dropFirst(2).prefix(8))
            let key = AFPSessionHandler.desKey(Array("secret".utf8), shift: shift)
            let answer = try DESEncryptor.encrypt(random, key: key)
            let mine: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8]
            let reply = await send(cat([0x13, 0], id, [UInt8](answer), (shift ? mine : [])))
            #expect(reply.errorCode == 0)
            if shift { #expect(reply.payload == (try DESEncryptor.encrypt(Data(mine), key: key))) }
            #expect(await send(AFPCommandBuilder.logout()).errorCode == 0)
            // A wrong answer fails.
            let again = await send(cat([0x12], pstr(Array("AFPVersion 2.1".utf8)), pstr(Array(uam.utf8)), pstr(Array("Alice".utf8))))
            let wrong = await send(cat([0x13, 0], Array(again.payload.prefix(2)), [UInt8](repeating: 0, count: 8), (shift ? mine : [])))
            #expect(wrong.errorCode == AFPServerResultCode.userNotAuth.rawValue)
        }
    }

    @Test("Before login, every implemented command but FPLogin/FPLoginCont is UserNotAuth, with no volume call")
    func nothingBeforeLogin() async {
        let volume = RecordingVolume()
        let commands = AFPSessionHandler.implementedCommands.subtracting(AFPSessionHandler.preLoginCommands).sorted()
        let codes = await run(config: config(guest: true), volumes: [volume]) { session in
            for code in commands { await session.add(cat([code], [UInt8](repeating: 0, count: 40))) }
        }.map(\.errorCode)
        #expect(codes == Array(repeating: AFPServerResultCode.userNotAuth.rawValue, count: commands.count))
        #expect(await volume.calls.isEmpty)
    }

    /// Every command that takes a pathname or a name, as a function of the
    /// (path type + Pascal string) bytes in that field.
    static func commandsWithNames() -> [(String, ([UInt8]) -> Data)] {
        let ok = [UInt8(2)] + pstr(Array("x".utf8))
        let vol = be16(1), dir = be32(2)
        var all: [(String, ([UInt8]) -> Data)] = []
        func add(_ label: String, _ build: @escaping ([UInt8]) -> Data) { all.append((label, build)) }
        let list: [(String, ([UInt8]) -> Data)] = [
            ("CreateFile", { cat([0x07, 0], vol, dir, $0) }),
            ("CreateDir", { cat([0x06, 0], vol, dir, $0) }),
            ("Delete", { cat([0x08, 0], vol, dir, $0) }),
            ("Rename path", { cat([0x1C, 0], vol, dir, $0, ok) }),
            ("Rename new name", { cat([0x1C, 0], vol, dir, ok, $0) }),
            ("OpenFork", { cat([0x1A, 0], vol, dir, be16(0), be16(1), $0) }),
            ("Enumerate", { cat([0x09, 0], vol, dir, be16(0x7F), be16(0x7F), be16(10), be16(1), be16(4000), $0) }),
            ("GetFileDirParms", { cat([0x22, 0], vol, dir, be16(0x7F), be16(0x7F), $0) }),
            ("SetFileDirParms", { cat([0x23, 0], vol, dir, be16(0), $0, [0, 0]) }),
            ("MoveAndRename source", { cat([0x17, 0], vol, dir, dir, $0, ok, ok) }),
            ("MoveAndRename destination", { cat([0x17, 0], vol, dir, dir, ok, $0, ok) }),
            ("MoveAndRename new name", { cat([0x17, 0], vol, dir, dir, ok, ok, $0) }),
            ("CopyFile source", { cat([0x05, 0], vol, dir, vol, dir, $0, ok, ok) }),
            ("CopyFile destination", { cat([0x05, 0], vol, dir, vol, dir, ok, $0, ok) }),
            ("CopyFile new name", { cat([0x05, 0], vol, dir, vol, dir, ok, ok, $0) }),
            ("AddAPPL", { cat([0x35, 0], vol, dir, be32(0x41424344), be32(0), $0) }),
            ("RemoveAPPL", { cat([0x36, 0], vol, dir, be32(0x41424344), $0) }),
            ("AddComment", { cat([0x38, 0], vol, dir, $0, [0], pstr(Array("c".utf8))) }),
            ("RemoveComment", { cat([0x39, 0], vol, dir, $0) }),
            ("GetComment", { cat([0x3A, 0], vol, dir, $0) }),
        ]
        list.forEach { add($0.0, $0.1) }
        return all
    }

    @Test("Names are validated once, for every command: `:`, over-long, NUL, empty, ascent past the root")
    func badNamesNeverReachAVolume() async {
        let bad: [(String, [UInt8])] = [
            ("a:b", [2] + pstr(Array("a:b".utf8))),
            (":", [2] + pstr(Array(":".utf8))),
            ("32 bytes", [2] + pstr([UInt8](repeating: 0x61, count: 32))),
            ("13-byte short name", [1] + pstr([UInt8](repeating: 0x61, count: 13))),
            ("past the root", [2] + pstr([0, 0, 0x61])),
            ("bad path type", [3] + pstr(Array("a".utf8))),
        ]
        // New-name fields are single names: an embedded NUL is no separator there.
        let badNewName: [(String, [UInt8])] = [("NUL", [2] + pstr([0x61, 0, 0x62]))]
        for (label, build) in Self.commandsWithNames() {
            let cases = label.hasSuffix("new name") ? bad.filter { $0.0 != "past the root" } + badNewName : bad
            for (what, field) in cases {
                let volume = RecordingVolume()
                let responses = await run(config: config(guest: true), volumes: [volume]) { session in
                    await session.add(AFPCommandBuilder.loginGuest(afpVersion: "AFPVersion 2.1"))
                    await session.add(AFPCommandBuilder.openVolume(name: "Shared"))
                    await session.add(cat([0x30, 0], be16(1)))  // FPOpenDT
                    await session.add(build(field))
                }
                let calls = await volume.calls.filter { $0 != "info" && $0 != "get 2 " }
                #expect(responses.last?.errorCode == AFPServerResultCode.paramErr.rawValue, "\(label) with \(what): \(responses.last?.errorCode ?? 0)")
                #expect(calls.isEmpty, "\(label) with \(what) reached the volume: \(calls)")
            }
        }
        // FPRename with an empty new name.
        let volume = RecordingVolume()
        let responses = await run(config: config(guest: true), volumes: [volume]) { session in
            await session.add(AFPCommandBuilder.loginGuest(afpVersion: "AFPVersion 2.1"))
            await session.add(AFPCommandBuilder.openVolume(name: "Shared"))
            await session.add(cat([0x1C, 0], be16(1), be32(2), [2], pstr(Array("x".utf8)), [2, 0]))
        }
        #expect(responses.last?.errorCode == AFPServerResultCode.paramErr.rawValue)
        #expect(await volume.calls.filter { $0.hasPrefix("rename") }.isEmpty)
    }

    /// One row per name-taking command: the commands that set it up, then
    /// the command itself, every one expected to succeed.
    static func slashNameCommands() -> [(String, UInt8, [Data])] {
        let file = [UInt8(2)] + pstr(Array(SlashVolume.file.utf8))
        let dir = [UInt8(2)] + pstr(Array(SlashVolume.directory.utf8))
        let newName = [UInt8(2)] + pstr(Array("Notes 1/2".utf8))
        let vol = be16(1), root = be32(2), ref = be16(1)
        let addComment = cat([0x38, 0], ref, root, file, file.count % 2 == 0 ? [] : [0], pstr(Array("c".utf8)))
        return [
            ("CreateFile", 0x07, [cat([0x07, 0], vol, root, file)]),
            ("CreateDir", 0x06, [cat([0x06, 0], vol, root, dir)]),
            ("Delete", 0x08, [cat([0x08, 0], vol, root, file)]),
            ("Rename", 0x1C, [cat([0x1C, 0], vol, root, file, newName)]),
            ("OpenFork", 0x1A, [cat([0x1A, 0], vol, root, be16(0), be16(1), file)]),
            ("Enumerate", 0x09, [cat([0x09, 0], vol, root, be16(0x7F), be16(0x7F), be16(10), be16(1), be16(4000), dir)]),
            ("GetFileDirParms", 0x22, [cat([0x22, 0], vol, root, be16(0x7F), be16(0x7F), file)]),
            ("SetFileDirParms", 0x23, [cat([0x23, 0], vol, root, be16(0), file, [0, 0])]),
            ("MoveAndRename", 0x17, [cat([0x17, 0], vol, root, root, file, dir, newName)]),
            ("CopyFile", 0x05, [cat([0x05, 0], vol, root, vol, root, file, dir, newName)]),
            ("AddAPPL", 0x35, [cat([0x35, 0], ref, root, be32(0x41424344), be32(0), file)]),
            ("RemoveAPPL", 0x36, [cat([0x35, 0], ref, root, be32(0x41424344), be32(0), file), cat([0x36, 0], ref, root, be32(0x41424344), file)]),
            ("AddComment", 0x38, [addComment]),
            ("RemoveComment", 0x39, [addComment, cat([0x39, 0], ref, root, file)]),
            ("GetComment", 0x3A, [addComment, cat([0x3A, 0], ref, root, file)]),
        ]
    }

    @Test("A name with `/` (an ordinary Mac name character) succeeds for every name-taking command and reaches the volume intact")
    func slashNamesReachTheVolume() async {
        let rows = Self.slashNameCommands()
        // Every command that takes a name is covered.
        let covered = Set(rows.map(\.1))
        let nameCommands = Set(Self.commandsWithNames().map { $0.1([2, 1, 0x61])[0] })
        #expect(covered == nameCommands, "uncovered: \(nameCommands.subtracting(covered).sorted())")
        for (label, _, commands) in rows {
            let volume = SlashVolume()
            let responses = await run(config: config(guest: true), volumes: [volume]) { session in
                await session.add(AFPCommandBuilder.loginGuest(afpVersion: "AFPVersion 2.1"))
                await session.add(AFPCommandBuilder.openVolume(name: "Shared"))
                await session.add(cat([0x30, 0], be16(1)))  // FPOpenDT
                for command in commands { await session.add(command) }
            }
            #expect(responses.map(\.errorCode) == Array(repeating: 0, count: 3 + commands.count), "\(label): \(responses.map(\.errorCode))")
            let names = await volume.names
            #expect(names.contains(SlashVolume.file) || names.contains(SlashVolume.directory), "\(label): the volume saw \(names)")
            #expect(!names.contains { $0.contains(":") }, "\(label): \(names)")
        }
    }

    @Test("`.` and `..` are names on the wire, handed to the volume as one element (it decides what they mean)")
    func dotNamesAreNames() async {
        for dots in [".", ".."] {
            let volume = SlashVolume()
            let responses = await run(config: config(guest: true), volumes: [volume]) { session in
                await session.add(AFPCommandBuilder.loginGuest(afpVersion: "AFPVersion 2.1"))
                await session.add(AFPCommandBuilder.openVolume(name: "Shared"))
                await session.add(cat([0x07, 0], be16(1), be32(2), [2], pstr(Array(dots.utf8))))
            }
            #expect(responses.map(\.errorCode) == [0, 0, 0], "\(dots): \(responses.map(\.errorCode))")
            #expect(await volume.names == [dots])
        }
    }

    @Test("Volume access: guests refused, guests read-only, volume password")
    func volumeAccess() async {
        var cfg = config(guest: true)
        let open = (any AFPServerVolume).self
        _ = open
        let locked = MemoryVolume(name: "Locked", volumeID: 1, files: ["f": Data("x".utf8)])
        let shared = MemoryVolume(name: "Shared", volumeID: 2, files: ["f": Data("x".utf8)])
        let secret = MemoryVolume(name: "Secret", volumeID: 3, files: [:])
        cfg.volumeAccess = [
            1: AFPVolumeAccess(guestAllowed: false),
            2: AFPVolumeAccess(guestReadOnly: true),
            3: AFPVolumeAccess(password: Array("pw".utf8)),
        ]
        let codes = await run(config: cfg, volumes: [locked, shared, secret]) { session in
            await session.add(AFPCommandBuilder.loginGuest(afpVersion: "AFPVersion 2.1"))
            await session.add(AFPCommandBuilder.openVolume(name: "Locked"))
            await session.add(AFPCommandBuilder.openVolume(name: "Shared"))
            await session.add(AFPCommandBuilder.createFile(volumeID: 2, directoryID: 2, name: "New"))
            await session.add(AFPCommandBuilder.openVolume(name: "Secret"))
            await session.add(AFPCommandBuilder.openVolume(name: "Secret", password: "nope"))
            await session.add(AFPCommandBuilder.openVolume(name: "Secret", password: "pw"))
        }.map(\.errorCode)
        let denied = AFPServerResultCode.accessDenied.rawValue
        #expect(codes == [0, denied, 0, AFPServerResultCode.volLocked.rawValue, denied, denied, 0])
        #expect(await shared.names() == ["f"])
    }

    @Test("Volume sizes clamp to 2^31-1, keeping free space first")
    func volumeSizes() {
        let max = UInt32(Int32.max)
        #expect(AFPSessionHandler.volumeSizes(free: 100, total: 1000) == (100, 1000))
        #expect(AFPSessionHandler.volumeSizes(free: 1 << 30, total: 3 << 30) == (1 << 30, max))
        #expect(AFPSessionHandler.volumeSizes(free: 400 << 30, total: 500 << 30) == (max, max))
        #expect(AFPSessionHandler.volumeSizes(free: 1 << 20, total: 6 << 30) == (1 << 20, max))
        #expect(AFPSessionHandler.volumeSizes(free: 10, total: 5) == (10, 10))
    }
}

@Suite("Local volume containment")
struct LocalVolumeContainmentTests {
    @Test("Traversal by `..`, by `/`, and by symbolic links out of the share is refused; nothing outside changes")
    func containment() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("containment-\(UUID().uuidString)")
        let share = base.appendingPathComponent("share"), outside = base.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try Data("victim".utf8).write(to: outside.appendingPathComponent("victim"))
        try Data("inside".utf8).write(to: share.appendingPathComponent("inside"))
        try FileManager.default.createSymbolicLink(at: share.appendingPathComponent("out"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: share.appendingPathComponent("victimlink"), withDestinationURL: outside.appendingPathComponent("victim"))
        try FileManager.default.createSymbolicLink(at: share.appendingPathComponent("innerlink"), withDestinationURL: share.appendingPathComponent("inside"))
        let volume = LocalFilesystemVolume(name: "Share", volumeID: 1, rootPath: share)

        func refused(_ body: () async throws -> Void) async -> Bool {
            do { try await body(); return false } catch { return true }
        }
        // `.` and `..` are refused as whole elements, at every entry point.
        for dots in [".", ".."] {
            #expect(await refused { try await volume.createFile(directoryID: 2, name: dots) })
            #expect(await refused { _ = try await volume.createDirectory(directoryID: 2, name: dots) })
            #expect(await refused { try await volume.rename(directoryID: 2, oldPath: "inside", newName: dots) })
            #expect(await refused { try await volume.rename(directoryID: 2, oldPath: dots, newName: "x") })
            #expect(await refused { try await volume.move(directoryID: 2, path: "inside", to: 2, newName: dots) })
            #expect(await refused { try await volume.move(directoryID: 2, path: dots, to: 2, newName: nil) })
            #expect(await refused { try await volume.delete(directoryID: 2, path: dots) })
            #expect(await refused { _ = try await volume.getFileDirParams(directoryID: 2, path: dots) })
            #expect(await refused { _ = try await volume.openFork(directoryID: 2, path: dots, resourceFork: false, accessMode: 3) })
            #expect(await refused { _ = try await volume.enumerate(directoryID: 2, path: dots) })
        }
        // A `/` in a name is a Mac name character, never a separator: these
        // name files inside the share (that do not exist), not paths.
        #expect(await refused { try await volume.delete(directoryID: 2, path: "out/victim") })
        #expect(await refused { try await volume.delete(directoryID: 2, path: "../outside/victim") })
        #expect(await refused { _ = try await volume.openFork(directoryID: 2, path: "out/victim", resourceFork: false, accessMode: 3) })
        #expect(await refused { _ = try await volume.getFileDirParams(directoryID: 2, path: "victimlink") })
        #expect(await refused { _ = try await volume.openFork(directoryID: 2, path: "victimlink", resourceFork: false, accessMode: 3) })
        #expect(await refused { _ = try await volume.enumerate(directoryID: 2, path: "out") })
        // A name `:` would mean the host's `/` is refused.
        #expect(await refused { try await volume.createFile(directoryID: 2, name: "out:new") })
        // "../escape" and "out/new" are single names: created in the share
        // as `..:escape` and `out:new`, nothing outside it.
        try await volume.createFile(directoryID: 2, name: "../escape")
        try await volume.createFile(directoryID: 2, name: "out/new")
        #expect(FileManager.default.fileExists(atPath: share.appendingPathComponent("..:escape").path))
        #expect(FileManager.default.fileExists(atPath: share.appendingPathComponent("out:new").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path) == ["victim"])
        try FileManager.default.removeItem(at: share.appendingPathComponent("..:escape"))
        try FileManager.default.removeItem(at: share.appendingPathComponent("out:new"))
        // A link whose target is inside the share is followed.
        do {
            #expect(try await volume.getFileDirParams(directoryID: 2, path: "innerlink").dataForkLength == 6)
        } catch {
            Issue.record("innerlink: \(error)")
        }
        // Links leading out are not even listed.
        let names = try await volume.enumerate(directoryID: 2, path: "").map(\.name).sorted()
        #expect(names == ["innerlink", "inside"])
        // Nothing outside changed or appeared.
        #expect(try Data(contentsOf: outside.appendingPathComponent("victim")) == Data("victim".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path) == ["victim"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: base.path).sorted() == ["outside", "share"])
    }

    @Test("A Mac name with `/` is exactly one host file whose name has `:`, and lists back with `/`")
    func slashMapsToColon() async throws {
        let share = FileManager.default.temporaryDirectory.appendingPathComponent("slash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: share) }
        // A host file with `:` is presented to the Mac with `/`.
        try Data("q3".utf8).write(to: share.appendingPathComponent("Q3: report.txt"))
        let volume = LocalFilesystemVolume(name: "Share", volumeID: 1, rootPath: share)
        #expect(try await volume.enumerate(directoryID: 2, path: "").map(\.name) == ["Q3/ report.txt"])
        let listed = try await volume.getFileDirParams(directoryID: 2, path: "Q3/ report.txt")
        #expect(listed.name == "Q3/ report.txt" && listed.dataForkLength == 2)
        let fork = try await volume.openFork(directoryID: 2, path: "Q3/ report.txt", resourceFork: false, accessMode: 1)
        #expect(try await fork.read(offset: 0, length: 10) == Data("q3".utf8))
        try await fork.close()
        // A Mac file named with `/` is created, written and renamed as one
        // host file with `:`.
        try await volume.createFile(directoryID: 2, name: "Notes 1/2")
        let notes = try await volume.openFork(directoryID: 2, path: "Notes 1/2", resourceFork: false, accessMode: 3)
        _ = try await notes.write(offset: 0, data: Data("half".utf8))
        try await notes.close()
        #expect(try FileManager.default.contentsOfDirectory(atPath: share.path).sorted() == ["Notes 1:2", "Q3: report.txt"])
        #expect(try Data(contentsOf: share.appendingPathComponent("Notes 1:2")) == Data("half".utf8))
        let folder = try await volume.createDirectory(directoryID: 2, name: "A/B")
        try await volume.move(directoryID: 2, path: "Notes 1/2", to: folder, newName: "3/4")
        #expect(FileManager.default.fileExists(atPath: share.appendingPathComponent("A:B/3:4").path))
        try await volume.rename(directoryID: folder, oldPath: "3/4", newName: "5/6")
        #expect(try await volume.enumerate(directoryID: folder, path: "").map(\.name) == ["5/6"])
        try await volume.delete(directoryID: folder, path: "5/6")
        #expect(try FileManager.default.contentsOfDirectory(atPath: share.appendingPathComponent("A:B").path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: share.path).sorted() == ["A:B", "Q3: report.txt"])
    }
}
