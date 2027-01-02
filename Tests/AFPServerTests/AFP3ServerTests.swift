// AFP3ServerTests.swift
// AFPServerTests
//
// Comprehensive unit & end-to-end loopback tests for AFP 3.0 / 3.1 / 3.2
// (`AFPX03` / `AFP3.1` / `AFP3.2`) server support (Issue #201):
// - Per-transport `FPGetSrvrInfo` version & UTF-8 server name advertisement
//   (AFP 3.2/3.1/3.0 over TCP/DSI only; strictly AFP 1.1–2.2 over Classic ASP)
// - Server-side `FPLoginExt` (`0x3F`) & 3-stage `DHX2` UAM (plus `FPChangePassword` & P2P Guest bypass)
// - End-to-end loopback with AfterTalk's own `AFPClient` over TCP/DSI negotiating `AFP3.2` / `AFP3.1` + `DHX2`
// - UTF-8 path type 3 (`kFPUTF8Name`) with >31-char, Unicode accents, emoji, CJK, and NFC/NFD normalization
// - `FPEnumerateExt` (`0x42`) & `FPEnumerateExt2` (`0x44`), `UTF8Name` (`0x2000`), `ExtDataForkLen` (`0x0800`),
//   `ExtRsrcForkLen` (`0x4000`), `UnixPrivs` (`0x8000`), and 64-bit `FPGetVolParms` capacities (>4 GB)
// - 64-bit >2 GB / >4 GB fork I/O & locking (`FPReadExt` `0x3C`, `FPWriteExt` `0x3D`,
//   `FPByteRangeLockExt` `0x3B`, `FPSetForkParms` `0x1F`, `FPGetForkParms` `0x0E`)
// - `FPGetSessionToken` (`0x40`), `FPDisconnectOldSession` (`0x41`), `FPSyncDir` (`0x4E`),
//   `FPSyncFork` (`0x4F`), `FPZzzzz` (`0x7A`), and UTF-8 `FPMapID` / `FPMapName`
// - Simultaneous AFP 1.1 + AFP 2.1 + AFP 3.2 backwards compatibility on one `AFPServerCore`

#if !os(WASI)

import Foundation
import Testing
import TestSupport
@testable import AFPProtocol
@testable import AFPServer
import AppleTalkCore
import Utilities

@Suite("AFP 3.0 / 3.1 / 3.2 Server Tests (Issue #201)")
struct AFP3ServerTests {

    // MARK: - Test Helpers

    /// Lightweight sparse 64-bit in-memory volume for testing >2 GB / >4 GB offsets and capacities
    /// without allocating multi-gigabyte files on disk.
    private actor Sparse64Volume: AFPServerVolume {
        nonisolated let name: String
        nonisolated let volumeID: UInt16
        nonisolated let isReadOnly: Bool
        var freeBytesValue: UInt64
        let totalBytesValue: UInt64
        let blockSizeValue: UInt32
        let isWholeHostDisk: Bool

        private var fileLengths: [String: Int64] = ["huge.bin": 0]
        private var rsrcLengths: [String: Int64] = ["huge.bin": 0]
        private var chunks: [String: [(offset: Int64, data: Data)]] = [:]
        /// Called before each write. With it, forks collect small writes, as in the browser.
        private var beforeWrite: (@Sendable () async -> Void)?

        /// Forks that wait to be closed, while the volume doesn't answer.
        private var closing: [CheckedContinuation<Void, Never>]?

        private var failsNextWrite = false

        func failNextWrite() { failsNextWrite = true }
        func holdCloses() { closing = [] }
        func letCloses() { closing?.forEach { $0.resume() }; closing = nil }
        func waitToClose() async {
            if closing != nil { await withCheckedContinuation { closing?.append($0) } }
        }
        func collectWrites(beforeWrite: @escaping @Sendable () async -> Void) { self.beforeWrite = beforeWrite }

        init(
            name: String = "BigVol",
            volumeID: UInt16 = 1,
            isReadOnly: Bool = false,
            freeBytes: UInt64 = 5_000_000_000_000,   // 5 TB
            totalBytes: UInt64 = 10_000_000_000_000, // 10 TB
            blockSize: UInt32 = 4096,
            isWholeHostDisk: Bool = false
        ) {
            self.name = name
            self.volumeID = volumeID
            self.isReadOnly = isReadOnly
            self.freeBytesValue = freeBytes
            self.totalBytesValue = totalBytes
            self.blockSizeValue = blockSize
            self.isWholeHostDisk = isWholeHostDisk
        }

        func setFreeBytes(_ free: UInt64) { freeBytesValue = free }

        func getVolumeInfo() async throws -> VolumeInfo {
            var info = VolumeInfo()
            info.freeBytes = freeBytesValue
            info.totalBytes = totalBytesValue
            info.blockSize = blockSizeValue
            info.isWholeHostDisk = isWholeHostDisk
            return info
        }

        func enumerate(directoryID: UInt32, path: String) async throws -> [ServerFileInfo] {
            var list: [ServerFileInfo] = []
            for (idx, fileName) in fileLengths.keys.sorted().enumerated() {
                var item = ServerFileInfo()
                item.nodeID = UInt32(100 + idx)
                item.parentDirectoryID = 2
                item.isDirectory = false
                item.name = fileName
                item.dataForkLength = fileLengths[fileName] ?? 0
                item.resourceForkLength = rsrcLengths[fileName] ?? 0
                list.append(item)
            }
            return list
        }

        func getFileDirParams(directoryID: UInt32, path: String) async throws -> ServerFileInfo {
            if path.isEmpty && directoryID == 2 {
                var root = ServerFileInfo()
                root.nodeID = 2
                root.parentDirectoryID = 1
                root.isDirectory = true
                root.name = name
                root.offspringCount = UInt16(fileLengths.count)
                return root
            }
            guard let dataLen = fileLengths[path] else {
                throw AFPVolumeError.objectNotFound
            }
            var item = ServerFileInfo()
            item.nodeID = 100
            item.parentDirectoryID = 2
            item.isDirectory = false
            item.name = path
            item.dataForkLength = dataLen
            item.resourceForkLength = rsrcLengths[path] ?? 0
            return item
        }

        func createFile(directoryID: UInt32, name: String) async throws {
            fileLengths[name] = 0
            rsrcLengths[name] = 0
        }

        func createDirectory(directoryID: UInt32, name: String) async throws -> UInt32 { 3 }
        func delete(directoryID: UInt32, path: String) async throws {
            fileLengths.removeValue(forKey: path)
            rsrcLengths.removeValue(forKey: path)
        }
        func rename(directoryID: UInt32, oldPath: String, newName: String) async throws {}

        func openFork(directoryID: UInt32, path: String, resourceFork: Bool, accessMode: UInt16) async throws -> any ForkHandle {
            guard fileLengths[path] != nil else { throw AFPVolumeError.objectNotFound }
            let fork = SparseForkHandle(volume: self, key: path, isResourceFork: resourceFork)
            return beforeWrite == nil ? fork : WriteCoalescingForkHandle(fork, idleTime: .seconds(3600))
        }

        func readSparse(key: String, isResource: Bool, offset: Int64, length: Int32) -> Data {
            let totalLen = isResource ? (rsrcLengths[key] ?? 0) : (fileLengths[key] ?? 0)
            guard offset < totalLen, length > 0 else { return Data() }
            let avail = Int(min(Int64(length), totalLen - offset))
            var out = Data(count: avail)
            let storeKey = isResource ? "\(key)#rsrc" : key
            for chunk in chunks[storeKey] ?? [] {
                let cStart = chunk.offset
                let cEnd = chunk.offset + Int64(chunk.data.count)
                let reqEnd = offset + Int64(avail)
                let overlapStart = max(offset, cStart)
                let overlapEnd = min(reqEnd, cEnd)
                if overlapStart < overlapEnd {
                    let dstStart = Int(overlapStart - offset)
                    let srcStart = Int(overlapStart - cStart)
                    let count = Int(overlapEnd - overlapStart)
                    out.replaceSubrange(
                        dstStart..<(dstStart + count),
                        with: chunk.data[srcStart..<(srcStart + count)]
                    )
                }
            }
            return out
        }

        func writeSparse(key: String, isResource: Bool, offset: Int64, data: Data) async throws -> Int64 {
            await beforeWrite?()
            if failsNextWrite {
                failsNextWrite = false
                throw AFPVolumeError.diskFull
            }
            let storeKey = isResource ? "\(key)#rsrc" : key
            chunks[storeKey, default: []].append((offset: offset, data: data))
            let newEnd = offset + Int64(data.count)
            if isResource {
                rsrcLengths[key] = max(rsrcLengths[key] ?? 0, newEnd)
            } else {
                fileLengths[key] = max(fileLengths[key] ?? 0, newEnd)
            }
            return newEnd
        }

        func lengthSparse(key: String, isResource: Bool) -> Int64 {
            isResource ? (rsrcLengths[key] ?? 0) : (fileLengths[key] ?? 0)
        }

        func setLengthSparse(key: String, isResource: Bool, length: Int64) {
            if isResource {
                rsrcLengths[key] = length
            } else {
                fileLengths[key] = length
            }
        }
    }

    private struct SparseForkHandle: ForkHandle {
        let volume: Sparse64Volume
        let key: String
        let isResourceFork: Bool

        func read(offset: Int64, length: Int32) async throws -> Data {
            await volume.readSparse(key: key, isResource: isResourceFork, offset: offset, length: length)
        }

        func write(offset: Int64, data: Data) async throws -> Int64 {
            try await volume.writeSparse(key: key, isResource: isResourceFork, offset: offset, data: data)
        }

        func getLength() async throws -> Int64 {
            await volume.lengthSparse(key: key, isResource: isResourceFork)
        }

        func setLength(_ length: Int64) async throws {
            await volume.setLengthSparse(key: key, isResource: isResourceFork, length: length)
        }

        func close() async throws { await volume.waitToClose() }
    }

    private func send(
        _ payload: Data,
        writeData: Data? = nil,
        to handler: AFPSessionHandler,
        session: StubSession
    ) async -> AFPServerResponse {
        await session.enqueue(payload, writeData: writeData)
        await handler.runPending()
        return await session.responses.last!
    }

    private func pstr(_ s: String) -> [UInt8] {
        let encoded = Array(s.utf8)
        var out: [UInt8] = [UInt8(encoded.count)]
        out.append(contentsOf: encoded)
        return out
    }

    private func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
    private func be32(_ v: UInt32) -> [UInt8] {
        [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }
    private func be64(_ v: UInt64) -> [UInt8] {
        [
            UInt8((v >> 56) & 0xFF), UInt8((v >> 48) & 0xFF),
            UInt8((v >> 40) & 0xFF), UInt8((v >> 32) & 0xFF),
            UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF),
            UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF),
        ]
    }
    private func be64Signed(_ v: Int64) -> [UInt8] { be64(UInt64(bitPattern: v)) }

    private func readBE16(_ data: Data, at offset: Int) -> UInt16 {
        guard offset >= 0, data.count - offset >= 2 else {
            Issue.record("Reply of \(data.count) bytes has no 16-bit field at \(offset)")
            return 0
        }
        let b = data.startIndex + offset
        return (UInt16(data[b]) << 8) | UInt16(data[b + 1])
    }

    private func readBE32(_ data: Data, at offset: Int) -> UInt32 {
        guard offset >= 0, data.count - offset >= 4 else {
            Issue.record("Reply of \(data.count) bytes has no 32-bit field at \(offset)")
            return 0
        }
        let b = data.startIndex + offset
        return (UInt32(data[b]) << 24) | (UInt32(data[b + 1]) << 16) | (UInt32(data[b + 2]) << 8) | UInt32(data[b + 3])
    }

    private func readBE64(_ data: Data, at offset: Int) -> UInt64 {
        (UInt64(readBE32(data, at: offset)) << 32) | UInt64(readBE32(data, at: offset + 4))
    }

    /// Encode an AFP 3.0+ Type 3 pathname (`kFPUTF8Name`: `0x03 | hint(4B) | len(2B) | utf8Bytes`).
    private func utf8Path(_ path: String, hint: UInt32 = 0x0800_0103) -> [UInt8] {
        let utf8 = Array(path.utf8)
        var out: [UInt8] = [0x03]
        out.append(contentsOf: be32(hint))
        out.append(contentsOf: be16(UInt16(utf8.count)))
        out.append(contentsOf: utf8)
        return out
    }

    /// Encode a raw byte sequence as an AFP 3.0+ Type 3 pathname (e.g., explicit NFD bytes).
    private func utf8PathBytes(_ raw: [UInt8], hint: UInt32 = 0x0800_0103) -> [UInt8] {
        var out: [UInt8] = [0x03]
        out.append(contentsOf: be32(hint))
        out.append(contentsOf: be16(UInt16(raw.count)))
        out.append(contentsOf: raw)
        return out
    }

    private func buildLoginExt(version: String, uam: String, user: String, userAuthInfo: [UInt8] = []) -> Data {
        var bytes: [UInt8] = [0x3F, 0x00, 0x00, 0x00] // cmd, pad, flags=0
        bytes.append(contentsOf: pstr(version))
        bytes.append(contentsOf: pstr(uam))
        let userUTF8 = Array(user.utf8)
        bytes.append(0x03)
        bytes.append(contentsOf: be16(UInt16(userUTF8.count)))
        bytes.append(contentsOf: userUTF8)
        // Empty directory service PathName
        bytes.append(contentsOf: [0x03, 0x00, 0x00])
        if !userAuthInfo.isEmpty {
            if bytes.count % 2 != 0 { bytes.append(0x00) }
            bytes.append(contentsOf: userAuthInfo)
        }
        return Data(bytes)
    }

    private func buildLoginCont(id: UInt16, payload: [UInt8]) -> Data {
        var bytes: [UInt8] = [0x13, 0x00]
        bytes.append(contentsOf: be16(id))
        bytes.append(contentsOf: payload)
        return Data(bytes)
    }

    private func buildOpenVol(bitmap: UInt16, name: String) -> Data {
        var bytes: [UInt8] = [0x18, 0x00]
        bytes.append(contentsOf: be16(bitmap))
        bytes.append(contentsOf: pstr(name))
        return Data(bytes)
    }

    private func buildGetVolParms(volID: UInt16, bitmap: UInt16) -> Data {
        var bytes: [UInt8] = [0x11, 0x00]
        bytes.append(contentsOf: be16(volID))
        bytes.append(contentsOf: be16(bitmap))
        return Data(bytes)
    }

    private func performDHX2LoginExt(
        version: String = "AFP3.2",
        user: String,
        password: String,
        handler: AFPSessionHandler,
        session: StubSession
    ) async throws -> AFPServerResponse {
        let stage1Resp = await send(buildLoginExt(version: version, uam: "DHX2", user: user), to: handler, session: session)
        guard stage1Resp.errorCode == AFPResultCode.authContinue.rawValue else {
            return stage1Resp
        }
        let challenge = try DHX2Auth.parseStage1Reply(stage1Resp.payload)
        var clientSession = try DHX2Auth.createSession(from: challenge)
        defer { clientSession.zeroFill() }
        let encNonce = try DHX2Auth.encryptClientNonce(for: clientSession)

        var stage2Body: [UInt8] = []
        stage2Body.append(contentsOf: clientSession.ma)
        stage2Body.append(contentsOf: encNonce)
        let stage2Resp = await send(buildLoginCont(id: challenge.id, payload: stage2Body), to: handler, session: session)
        guard stage2Resp.errorCode == AFPResultCode.authContinue.rawValue else {
            return stage2Resp
        }

        let (id2, serverNonce) = try DHX2Auth.processStage2Reply(stage2Resp.payload, session: clientSession)
        let pwdBytes = DHXConstants.encodePasswordBytes(password, useUTF8: true)
        let encCreds = try DHX2Auth.encryptCredentials(serverNonce: serverNonce, passwordBytes: pwdBytes, session: clientSession)
        return await send(buildLoginCont(id: id2, payload: encCreds), to: handler, session: session)
    }

    // MARK: - 1. Per-Transport FPGetSrvrInfo Advertisement & ASP Restriction

    @Test("FPGetSrvrInfo advertises AFP 3.2/3.1/3.0 + DHX2 + UTF8ServerName on TCP/DSI, and strictly AFP 1.1–2.2 on ASP")
    func perTransportGetSrvrInfo() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "Shared", volumeID: 1, rootPath: rootDir)
        let config = AFPServerConfig(
            serverName: "Mac Café 日本語",
            enableAppleTalk: false,
            enableTCP: true,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            enableSLP: false,
            supportedUAMs: AFPServerUAM.allNames,
            allowGuest: true,
            users: [AFPServerUser(username: "alice", password: "secret")]
        )
        let server = try await AFPServerCore(config: config, volumes: [volume])

        // DSI/TCP GetStatus advertises AFP3.2, AFP3.1, AFPX03 + classic versions, DHX2, and UTF8ServerName
        let dsiRaw = server.buildServerInfo(forTCP: true, tcpPort: 548)
        let dsiInfo = try AFPServerInfo(data: dsiRaw)
        #expect(dsiInfo.afpVersions == [
            "AFP3.2", "AFP3.1", "AFPX03", "AFP2.2", "AFPVersion 2.1", "AFPVersion 2.0", "AFPVersion 1.1"
        ])
        #expect(dsiInfo.uamList.contains("DHX2"))
        #expect(dsiInfo.uamList.contains("DHCAST128"))
        #expect(dsiInfo.uamList.contains("No User Authent"))
        #expect(dsiInfo.serverFlags.contains(.supportsTCP))
        #expect(dsiInfo.serverFlags.contains(.supportsServerSignature))
        #expect(dsiInfo.serverFlags.contains(.supportsUTF8ServerName))
        #expect(dsiInfo.utf8ServerName == "Mac Café 日本語")
        #expect(dsiInfo.serverSignature?.count == 16)
        #expect(dsiInfo.volumeIconAndMask?.count == 256)

        // ASP/AppleTalk GetStatus on the same server MUST NOT expose AFP 3.x or supportsUTF8ServerName
        let aspRaw = server.buildServerInfo(forTCP: false, tcpPort: 548)
        let aspInfo = try AFPServerInfo(data: aspRaw)
        #expect(aspInfo.afpVersions == ["AFP2.2", "AFPVersion 2.1", "AFPVersion 2.0", "AFPVersion 1.1"])
        #expect(!aspInfo.afpVersions.contains("AFP3.2"))
        #expect(!aspInfo.afpVersions.contains("AFP3.1"))
        #expect(!aspInfo.afpVersions.contains("AFPX03"))
        #expect(!aspInfo.serverFlags.contains(.supportsUTF8ServerName))

        // ASP session (supportsAFP3 == false) rejects AFP 3.x login with kFPBadVersNum (-5003)
        let aspSession = StubSession(supportsAFP3: false)
        let aspHandler = AFPSessionHandler(
            session: aspSession, id: 1, config: config, volumes: [volume],
            shared: AFPServerSharedState(users: config.users, volumes: [volume])
        )
        let aspExtResp = await send(buildLoginExt(version: "AFP3.2", uam: "No User Authent", user: ""), to: aspHandler, session: aspSession)
        #expect(aspExtResp.errorCode == AFPResultCode.badVersNum.rawValue)
    }

    // MARK: - 2. End-to-End Loopback with AfterTalk's Own AFPClient (AFP 3.2 + DHX2 & AFP 3.1 + Guest)

    @Test("End-to-end TCP/DSI loopback: AFPClient negotiates AFP3.2 with DHX2 & UTF-8 FPGetSrvrMsg, plus AFP3.1 Guest")
    func loopbackAFPClientAFP32DHX2AndGuest() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "OSXShare", volumeID: 1, rootPath: rootDir, readOnly: false)
        let config = AFPServerConfig(
            serverName: "OSX Server 日本語",
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            enableSLP: false,
            supportedVersions: ["AFP3.2", "AFP3.1", "AFPX03"],
            supportedUAMs: AFPServerUAM.allNames,
            allowGuest: true,
            users: [AFPServerUser(username: "alice", password: "super-secret-dhx2-password")],
            loginMessage: "Welcome to Mac OS X AFP 3.2 — 日本語!"
        )

        let server = try await AFPServerCore(config: config, volumes: [volume])
        let serverTask = Task { try? await server.start() }
        await server.waitUntilListening()
        defer {
            Task {
                await server.stop()
                serverTask.cancel()
            }
        }

        let port = try #require(await server.boundTCPPort)

        // A. AFPClient negotiates AFP3.2 + DHX2 via FPLoginExt
        let client1 = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await client1.connect()
        #expect(await client1.afpVersion == .afp32)
        let info = try #require(await client1.serverInfo)
        #expect(info.utf8ServerName == "OSX Server 日本語")
        #expect(info.uamList.contains("DHX2"))

        try await client1.login(username: "alice", password: "super-secret-dhx2-password")

        // Verify UTF-8 FPGetSrvrMsg (bitmap 0x0003) works end-to-end on AFP 3.2
        let greeting = try await client1.getServerMessage(type: .login)
        #expect(greeting == "Welcome to Mac OS X AFP 3.2 — 日本語!")

        // Verify volume open + file round-trip over AFP 3.2 session
        let volID = try await client1.openVolume(name: "OSXShare")
        try await client1.createFile(volumeID: volID, directoryID: 2, name: "hello.txt")
        let ref = try await client1.openFork(volumeID: volID, directoryID: 2, path: "hello.txt", resourceFork: false, accessMode: .readWrite)
        let payload = Data("Hello AFP 3.2 DHX2!".utf8)
        _ = try await client1.write(forkRefNum: ref, offset: 0, data: payload)
        let readBack = try await client1.read(forkRefNum: ref, offset: 0, length: Int32(payload.count))
        #expect(readBack == payload)
        try await client1.closeFork(ref)
        await client1.disconnect()

        // B. Wrong password via DHX2 must fail cleanly with kFPUserNotAuth (-5023)
        let badClient = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await badClient.connect()
        do {
            try await badClient.login(username: "alice", password: "wrong-password")
            Issue.record("Expected DHX2 login with wrong password to throw")
        } catch AFPError.afpError(let code, _) {
            #expect(code == AFPResultCode.userNotAuth.rawValue)
        } catch {
            // Authentication failure wrapper is also acceptable
        }
        await badClient.disconnect()

        // C. Guest login on AFP 3.1/3.2 works simultaneously
        let guestClient = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await guestClient.connect()
        #expect(await guestClient.afpVersion == .afp32)
        try await guestClient.loginGuest()
        let guestVols = try await guestClient.getVolumes()
        #expect(guestVols.map(\.name) == ["OSXShare"])
        await guestClient.disconnect()
    }

    // MARK: - 3. FPLoginExt, DHX2 Wrong-Password / Unknown-User, P2P Guest Bypass, & DHX2 FPChangePassword

    @Test("FPLoginExt enforces AFP 3.x version, P2P Guest bypass, DHX2 rejection, and 3-RT DHX2 FPChangePassword", arguments: ["bob", ""])
    func loginExtP2PBypassAndDHX2PasswordChange(nameInChange: String) async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "Vault", volumeID: 1, rootPath: rootDir)
        let store = InMemoryAFPUserStore(users: [AFPServerUser(username: "bob", password: "old-dhx2-password")])
        let config = AFPServerConfig(
            serverName: "AuthHost",
            enableAppleTalk: false,
            enableTCP: true,
            supportedUAMs: AFPServerUAM.allNames,
            allowGuest: false, // LAN guest disabled!
            users: [AFPServerUser(username: "bob", password: "old-dhx2-password")],
            userStore: store
        )

        // A. FPLoginExt rejects AFP 2.2 with kFPBadVersNum (-5003)
        let lanSession = StubSession(origin: .localLAN)
        let lanHandler = AFPSessionHandler(
            session: lanSession, id: 1, config: config, volumes: [volume],
            shared: AFPServerSharedState(users: config.users, volumes: [volume])
        )
        let badVer = await send(buildLoginExt(version: "AFP2.2", uam: "DHX2", user: "bob"), to: lanHandler, session: lanSession)
        #expect(badVer.errorCode == AFPResultCode.badVersNum.rawValue)

        // B. Local LAN Guest via FPLoginExt is rejected with kFPBadUAM (-5002) when allowGuest == false
        let lanGuest = await send(buildLoginExt(version: "AFP3.2", uam: "No User Authent", user: ""), to: lanHandler, session: lanSession)
        #expect(lanGuest.errorCode == AFPResultCode.badUAM.rawValue)

        // C. Verified P2P peer Guest bypass works identically over FPLoginExt!
        let p2pSession = StubSession(origin: .p2pTrusted(peerID: "peer-1", displayName: "Trusted Peer"))
        let p2pHandler = AFPSessionHandler(
            session: p2pSession, id: 2, config: config, volumes: [volume],
            shared: AFPServerSharedState(users: config.users, volumes: [volume])
        )
        let p2pGuest = await send(buildLoginExt(version: "AFP3.2", uam: "No User Authent", user: ""), to: p2pHandler, session: p2pSession)
        #expect(p2pGuest.errorCode == 0)

        // D. Unknown user & wrong password over DHX2 both fail with kFPUserNotAuth (-5023)
        let unknownResp = try await performDHX2LoginExt(user: "nobody", password: "any", handler: lanHandler, session: lanSession)
        #expect(unknownResp.errorCode == AFPResultCode.userNotAuth.rawValue)

        let wrongPwdResp = try await performDHX2LoginExt(user: "bob", password: "wrong", handler: lanHandler, session: lanSession)
        #expect(wrongPwdResp.errorCode == AFPResultCode.userNotAuth.rawValue)

        // E. Correct DHX2 login succeeds, then 3-round-trip DHX2 FPChangePassword updates password
        let okResp = try await performDHX2LoginExt(user: "bob", password: "old-dhx2-password", handler: lanHandler, session: lanSession)
        #expect(okResp.errorCode == 0)

        func buildChangePwd(authInfo: [UInt8]) -> Data {
            var bytes: [UInt8] = [0x24, 0x00]
            bytes.append(contentsOf: pstr("DHX2"))
            if bytes.count % 2 != 0 { bytes.append(0x00) }
            // AFP 3 clients leave the name empty and mean the user of the session.
            bytes.append(contentsOf: pstr(nameInChange))
            if bytes.count % 2 != 0 { bytes.append(0x00) }
            bytes.append(contentsOf: authInfo)
            return Data(bytes)
        }

        // RT 1: ID = 0
        let cp1 = await send(buildChangePwd(authInfo: [0x00, 0x00]), to: lanHandler, session: lanSession)
        #expect(cp1.errorCode == AFPResultCode.authContinue.rawValue)
        let cpChallenge = try DHX2Auth.parseStage1Reply(cp1.payload)
        var cpClient = try DHX2Auth.createSession(from: cpChallenge)
        defer { cpClient.zeroFill() }
        let cpEncNonce = try DHX2Auth.encryptClientNonce(for: cpClient)

        // RT 2: ID || Ma || encClientNonce
        var cp2Auth: [UInt8] = []
        cp2Auth.append(contentsOf: be16(cpChallenge.id))
        cp2Auth.append(contentsOf: cpClient.ma)
        cp2Auth.append(contentsOf: cpEncNonce)
        let cp2 = await send(buildChangePwd(authInfo: cp2Auth), to: lanHandler, session: lanSession)
        #expect(cp2.errorCode == AFPResultCode.authContinue.rawValue)
        let (cpID2, cpServerNonce) = try DHX2Auth.processStage2Reply(cp2.payload, session: cpClient)

        // RT 3: ID2 || CAST128-CBC(K, C2SIV, (serverNonce+1)[16] || newPwd[256] || oldPwd[256])
        var plain = [UInt8](repeating: 0, count: DHX2Auth.changePasswordStage3CiphertextLength)
        let noncePlus1 = BigUInt.incrementBigEndian128(cpServerNonce)
        for i in 0..<16 { plain[i] = noncePlus1[i] }
        let newPwdBytes = Array("brand-new-dhx2-password-2026".utf8)
        let oldPwdBytes = Array("old-dhx2-password".utf8)
        for i in 0..<newPwdBytes.count { plain[16 + i] = newPwdBytes[i] }
        for i in 0..<oldPwdBytes.count { plain[16 + 256 + i] = oldPwdBytes[i] }
        let cpCipher = try CAST128.encryptCBC(plain, key: cpClient.sessionKey, iv: DHXConstants.c2sIV)

        var cp3Auth: [UInt8] = []
        cp3Auth.append(contentsOf: be16(cpID2))
        cp3Auth.append(contentsOf: cpCipher)
        let cp3 = await send(buildChangePwd(authInfo: cp3Auth), to: lanHandler, session: lanSession)
        #expect(cp3.errorCode == 0)

        // Re-login with new password succeeds; old password fails
        let freshSession = StubSession()
        let freshHandler = AFPSessionHandler(
            session: freshSession, id: 3, config: config, volumes: [volume],
            shared: AFPServerSharedState(users: config.users, volumes: [volume])
        )
        let oldFail = try await performDHX2LoginExt(user: "bob", password: "old-dhx2-password", handler: freshHandler, session: freshSession)
        #expect(oldFail.errorCode == AFPResultCode.userNotAuth.rawValue)
        let newOk = try await performDHX2LoginExt(user: "bob", password: "brand-new-dhx2-password-2026", handler: freshHandler, session: freshSession)
        #expect(newOk.errorCode == 0)
    }

    // MARK: - 4. UTF-8 Path Type 3, Long/Unicode/CJK/Emoji Filenames, NFC/NFD Normalization, & FPEnumerateExt/Ext2

    @Test("UTF-8 long filenames, Unicode/CJK/emoji, NFC/NFD normalization, FPEnumerateExt & FPEnumerateExt2")
    func utf8LongNamesNormalizationAndEnumerateExt() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "UnicodeShare", volumeID: 1, rootPath: rootDir)
        let config = AFPServerConfig(serverName: "UTF8Host", enableAppleTalk: false, enableTCP: true, allowGuest: true, volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)])
        let session = StubSession()
        let handler = AFPSessionHandler(
            session: session, id: 1, config: config, volumes: [volume],
            shared: AFPServerSharedState(volumes: [volume], volumeAccess: config.volumeAccess)
        )

        // Login as AFP 3.2 Guest via FPLoginExt and open volume
        #expect(await send(buildLoginExt(version: "AFP3.2", uam: "No User Authent", user: ""), to: handler, session: session).errorCode == 0)
        let openVolResp = await send(buildOpenVol(bitmap: 0x0021, name: "UnicodeShare"), to: handler, session: session)
        #expect(openVolResp.errorCode == 0)
        // Verify kSupportsUnixPrivs (0x0020) and kSupportsUTF8Names (0x0040) are set in volume attributes
        let volAttrs = readBE16(openVolResp.payload, at: 2)
        #expect((volAttrs & 0x0040) != 0) // kSupportsUTF8Names
        #expect((volAttrs & 0x0020) != 0) // kSupportsUnixPrivs
        let volID = readBE16(openVolResp.payload, at: 4)

        // Create files with: (1) >31-char name, (2) CJK + emoji, (3) NFD decomposed accents
        let longName = "This is a very long Mac OS X filename exceeding 31 characters cleanly.txt"
        let unicodeName = "日本語レポート_🚀_2026.txt"
        let nfdName = "cafe\u{0301}_re\u{0301}sume\u{0301}.txt"
        let nfcName = "caf\u{00E9}_r\u{00E9}sum\u{00E9}.txt"

        func buildCreateFile(_ rawUTF8: [UInt8]) -> Data {
            var b: [UInt8] = [0x07, 0x00]
            b.append(contentsOf: be16(volID))
            b.append(contentsOf: be32(2))
            b.append(contentsOf: utf8PathBytes(rawUTF8))
            return Data(b)
        }

        #expect(await send(buildCreateFile(Array(longName.utf8)), to: handler, session: session).errorCode == 0)
        #expect(await send(buildCreateFile(Array(unicodeName.utf8)), to: handler, session: session).errorCode == 0)
        #expect(await send(buildCreateFile(Array(nfdName.utf8)), to: handler, session: session).errorCode == 0)

        // Look up the NFD-created file using NFC bytes via FPGetFileDirParms with UTF8Name (0x2000) + ExtDataForkLen (0x0800) + UnixPrivs (0x8000)
        var getParms: [UInt8] = [0x22, 0x00]
        getParms.append(contentsOf: be16(volID))
        getParms.append(contentsOf: be32(2))
        let fileBitmap: UInt16 = 0x0100 | 0x0800 | 0x2000 | 0x4000 | 0x8000 // NodeID, ExtDataLen, UTF8Name, ExtRsrcLen, UnixPrivs
        getParms.append(contentsOf: be16(fileBitmap))
        getParms.append(contentsOf: be16(0x2100))
        getParms.append(contentsOf: utf8PathBytes(Array(nfcName.utf8)))
        let parmsResp = await send(Data(getParms), to: handler, session: session)
        #expect(parmsResp.errorCode == 0)

        // Parse FPGetFileDirParms reply:
        // [0..1] fileBitmap, [2..3] dirBitmap, [4] fileDirFlag(0), [5] pad(0),
        // params start at byte 6:
        //   NodeID(4) + ExtDataForkLen(8) + UTF8NameSlot(6 = 2B offset + 4B zero pad)
        //   + ExtRsrcForkLen(8) + UnixPrivs(16) = 42 fixed parameter bytes.
        #expect(parmsResp.payload[4] == 0x00)
        let utf8SlotOffset = 6 + 4 + 8
        let utf8NameRelOffset = Int(readBE16(parmsResp.payload, at: utf8SlotOffset))
        // Verify 4 zero pad bytes follow UTF8NameOffset (bit 13 occupies a 6-byte slot in AFP 3.x)
        #expect(readBE32(parmsResp.payload, at: utf8SlotOffset + 2) == 0)
        #expect(utf8NameRelOffset == 4 + 8 + 6 + 8 + 16)
        // Verify ExtRsrcForkLen (8B) and UnixPrivs (16B) sit immediately after the 6-byte UTF8Name slot
        let extRsrcLen = readBE64(parmsResp.payload, at: utf8SlotOffset + 6)
        #expect(extRsrcLen == 0)
        let unixMode = readBE32(parmsResp.payload, at: utf8SlotOffset + 6 + 8 + 8)
        #expect(unixMode & 0o177600 == 0o100600)  // the rest depends on the umask
        let utf8Start = 6 + utf8NameRelOffset
        let hint = readBE32(parmsResp.payload, at: utf8Start)
        #expect(hint == 0x0800_0103)
        let utf8Len = Int(readBE16(parmsResp.payload, at: utf8Start + 4))
        let decodedName = String(decoding: parmsResp.payload[(utf8Start + 6)..<(utf8Start + 6 + utf8Len)], as: UTF8.self)
        #expect(decodedName == nfcName) // Canonical equality in Swift (NFD == NFC)

        // Enumerate via FPEnumerateExt (0x42) and FPEnumerateExt2 (0x44)
        func parseEnumerateExtNames(_ payload: Data) -> [String] {
            let count = Int(readBE16(payload, at: 4))
            var cursor = 6
            var names: [String] = []
            for _ in 0..<count {
                let structSize = Int(readBE16(payload, at: cursor))
                #expect(structSize >= 6)
                #expect(structSize % 2 == 0)
                let paramsBase = cursor + 4 // after structSize(2) + fileDirFlag(1) + pad(1)
                // Requested bitmap is 0x2000 (UTF8Name only), so first 2 bytes of params are UTF8Name offset
                let relOff = Int(readBE16(payload, at: paramsBase))
                let uStart = paramsBase + relOff
                let uLen = Int(readBE16(payload, at: uStart + 4))
                let s = String(decoding: payload[(uStart + 6)..<(uStart + 6 + uLen)], as: UTF8.self)
                names.append(s)
                cursor += structSize
            }
            return names
        }

        // FPEnumerateExt (0x42): 16-bit startIndex & maxReplySize
        var enumExt: [UInt8] = [0x42, 0x00]
        enumExt.append(contentsOf: be16(volID))
        enumExt.append(contentsOf: be32(2))
        enumExt.append(contentsOf: be16(0x2000)) // fileBitmap = UTF8Name
        enumExt.append(contentsOf: be16(0x2000)) // dirBitmap = UTF8Name
        enumExt.append(contentsOf: be16(10))     // reqCount
        enumExt.append(contentsOf: be16(1))      // startIndex (16-bit)
        enumExt.append(contentsOf: be16(4096))   // maxReplySize (16-bit)
        enumExt.append(contentsOf: utf8Path(""))
        let extResp = await send(Data(enumExt), to: handler, session: session)
        #expect(extResp.errorCode == 0)
        let extNames = parseEnumerateExtNames(extResp.payload)
        #expect(extNames.count == 3)
        #expect(extNames.contains(longName))
        #expect(extNames.contains(unicodeName))
        #expect(extNames.contains(nfcName))

        // FPEnumerateExt2 (0x44): 32-bit startIndex & maxReplySize (paginated starting at index 2)
        var enumExt2: [UInt8] = [0x44, 0x00]
        enumExt2.append(contentsOf: be16(volID))
        enumExt2.append(contentsOf: be32(2))
        enumExt2.append(contentsOf: be16(0x2000))
        enumExt2.append(contentsOf: be16(0x2000))
        enumExt2.append(contentsOf: be16(10))     // reqCount
        enumExt2.append(contentsOf: be32(2))      // startIndex = 2 (32-bit)
        enumExt2.append(contentsOf: be32(65536))  // maxReplySize (32-bit)
        enumExt2.append(contentsOf: utf8Path(""))
        let ext2Resp = await send(Data(enumExt2), to: handler, session: session)
        #expect(ext2Resp.errorCode == 0)
        let ext2Names = parseEnumerateExtNames(ext2Resp.payload)
        #expect(ext2Names.count == 2)

        // Rename long UTF-8 file using Type 3 newName, then delete via Type 3 path
        let renamedLong = "Renamed — 日本語 — Long Filename Over Thirty One Characters!.txt"
        var renameCmd: [UInt8] = [0x1C, 0x00]
        renameCmd.append(contentsOf: be16(volID))
        renameCmd.append(contentsOf: be32(2))
        renameCmd.append(contentsOf: utf8Path(longName))
        renameCmd.append(contentsOf: utf8Path(renamedLong))
        #expect(await send(Data(renameCmd), to: handler, session: session).errorCode == 0)

        var deleteCmd: [UInt8] = [0x08, 0x00]
        deleteCmd.append(contentsOf: be16(volID))
        deleteCmd.append(contentsOf: be32(2))
        deleteCmd.append(contentsOf: utf8Path(renamedLong))
        #expect(await send(Data(deleteCmd), to: handler, session: session).errorCode == 0)
    }

    // MARK: - 5. 64-Bit >2 GB / >4 GB Fork I/O, Locking, & Volume Capacity

    /// FPRead (*Inside AppleTalk* p. 13-123). AppleShare 3.7.4 on Mac OS 8.1 asks for 128 KiB at a
    /// time over TCP and takes a shorter reply without `kFPEOFErr` for a full one.
    @Test("FPRead answers with as much as the transport can carry", arguments: [131_072, 4_624])
    func readUsesTransportQuantum(quantum: Int) async throws {
        let volume = Sparse64Volume(name: "Vol", volumeID: 1, freeBytes: 1 << 30, totalBytes: 1 << 30, blockSize: 4096)
        let contents = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) })
        _ = try await volume.writeSparse(key: "huge.bin", isResource: false, offset: 0, data: contents)
        let config = AFPServerConfig(serverName: "Host", enableAppleTalk: false, enableTCP: true, allowGuest: true)
        let shared = AFPServerSharedState(volumes: [volume], volumeAccess: config.volumeAccess)
        let session = StubSession(maxReplyQuantum: quantum)
        let handler = AFPSessionHandler(session: session, id: 1, config: config, volumes: [volume], shared: shared)

        let login = Data([0x12] + pstr("AFP2.2") + pstr("No User Authent"))
        #expect(await send(login, to: handler, session: session).errorCode == 0)
        #expect(await send(buildOpenVol(bitmap: 0x0020, name: "Vol"), to: handler, session: session).errorCode == 0)
        let open: [UInt8] = [0x1A, 0x00] + be16(1) + be32(2) + be16(0) + be16(0x0001) + [0x02] + pstr("huge.bin")
        let opened = await send(Data(open), to: handler, session: session)
        #expect(opened.errorCode == 0)

        let read: [UInt8] = [0x1B, 0x00] + be16(readBE16(opened.payload, at: 2)) + be32(4_096) + be32(131_072) + [0, 0]
        let reply = await send(Data(read), to: handler, session: session)
        #expect(reply.errorCode == 0)
        #expect(reply.payload == contents.dropFirst(4_096).prefix(quantum))
    }

    /// FPGetVolParms. Mac OS 8.1 takes total minus free for the size of the shared files when a
    /// volume is copied by its icon; a shared folder knows only its whole host disk. With less
    /// than 2 GB free, the host's used space would also show in the 32-bit fields.
    @Test("AFP 2.2 clients do not see the whole host disk as used", arguments: ["AFP2.2", "AFP3.2"], [
        (free: UInt64(80) << 30, wholeHostDisk: true), (80 << 30, false), (1 << 30, true), (1 << 30, false),
    ])
    func usedSpaceForClassicMacs(version: String, disk: (free: UInt64, wholeHostDisk: Bool)) async throws {
        let (free, wholeHostDisk) = disk, total: UInt64 = 145 << 30
        let volume = Sparse64Volume(name: "Vol", freeBytes: free, totalBytes: total, isWholeHostDisk: wholeHostDisk)
        let config = AFPServerConfig(serverName: "Host", enableAppleTalk: false, enableTCP: true, allowGuest: true)
        let shared = AFPServerSharedState(volumes: [volume], volumeAccess: config.volumeAccess)
        let session = StubSession()
        let handler = AFPSessionHandler(session: session, id: 1, config: config, volumes: [volume], shared: shared)
        let login = version == "AFP2.2"
            ? Data([0x12] + pstr(version) + pstr("No User Authent"))
            : buildLoginExt(version: version, uam: "No User Authent", user: "")
        #expect(await send(login, to: handler, session: session).errorCode == 0)
        #expect(await send(buildOpenVol(bitmap: 0x0020, name: "Vol"), to: handler, session: session).errorCode == 0)

        let reply = await send(buildGetVolParms(volID: 1, bitmap: 0x0600), to: handler, session: session)
        #expect(reply.errorCode == 0)
        #expect(readBE64(reply.payload, at: 2) == free)
        let hidesUsed = version == "AFP2.2" && wholeHostDisk
        #expect(readBE64(reply.payload, at: 10) == (hidesUsed ? free : total))

        let reply32 = await send(buildGetVolParms(volID: 1, bitmap: 0x00C0), to: handler, session: session)
        #expect(reply32.errorCode == 0)
        let limit = UInt64(Int32.max)
        #expect(readBE32(reply32.payload, at: 2) == UInt32(min(free, limit)))
        #expect(readBE32(reply32.payload, at: 6) == UInt32(hidesUsed ? min(free, limit) : limit))

        // The Finder asks for the total once, then polls the free space, while other programs fill the disk.
        for now in [free - free / 8, 1 << 29] {
            await volume.setFreeBytes(now)
            let poll = await send(buildGetVolParms(volID: 1, bitmap: 0x0200), to: handler, session: session)
            let shown = hidesUsed && now >= limit ? free : now
            #expect(readBE64(poll.payload, at: 2) == shown)
        }
    }

    @Test("64-bit >4 GB FPWriteExt, FPReadExt, FPByteRangeLockExt, FPSetForkParms, FPGetForkParms, and FPGetVolParms")
    func sixtyFourBitExtCommandsAndVolumeCapacity() async throws {
        let sparseVol = Sparse64Volume(
            name: "TenTerabyteVol",
            volumeID: 1,
            freeBytes: 5_497_558_138_880,   // 5 TiB
            totalBytes: 10_995_116_277_760, // 10 TiB
            blockSize: 4096
        )
        let config = AFPServerConfig(serverName: "LargeFileHost", enableAppleTalk: false, enableTCP: true, allowGuest: true, volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)])
        let shared = AFPServerSharedState(volumes: [sparseVol], volumeAccess: config.volumeAccess)
        let session1 = StubSession(clientDescription: "client-1")
        let handler1 = AFPSessionHandler(session: session1, id: 1, config: config, volumes: [sparseVol], shared: shared)
        let session2 = StubSession(clientDescription: "client-2")
        let handler2 = AFPSessionHandler(session: session2, id: 2, config: config, volumes: [sparseVol], shared: shared)

        // Login both sessions on AFP 3.2 and open volume
        for (h, s) in [(handler1, session1), (handler2, session2)] {
            #expect(await send(buildLoginExt(version: "AFP3.2", uam: "No User Authent", user: ""), to: h, session: s).errorCode == 0)
            #expect(await send(buildOpenVol(bitmap: 0x0020, name: "TenTerabyteVol"), to: h, session: s).errorCode == 0)
        }

        // Verify FPGetVolParms 64-bit capacity fields (0x0E00 = ExtBytesFree + ExtBytesTotal + BlockSize)
        let volParmsResp = await send(buildGetVolParms(volID: 1, bitmap: 0x0E00), to: handler1, session: session1)
        #expect(volParmsResp.errorCode == 0)
        #expect(readBE64(volParmsResp.payload, at: 2) == 5_497_558_138_880)
        #expect(readBE64(volParmsResp.payload, at: 10) == 10_995_116_277_760)
        #expect(readBE32(volParmsResp.payload, at: 18) == 4096)

        // Open data fork of "huge.bin" on both sessions
        func buildOpenFork() -> Data {
            var b: [UInt8] = [0x1A, 0x00] // data fork
            b.append(contentsOf: be16(1))
            b.append(contentsOf: be32(2))
            b.append(contentsOf: be16(0x0800)) // ExtDataForkLen
            b.append(contentsOf: be16(0x0003)) // Read+Write
            b.append(contentsOf: utf8Path("huge.bin"))
            return Data(b)
        }
        let of1 = await send(buildOpenFork(), to: handler1, session: session1)
        #expect(of1.errorCode == 0)
        let forkRef1 = readBE16(of1.payload, at: 2)

        let of2 = await send(buildOpenFork(), to: handler2, session: session2)
        #expect(of2.errorCode == 0)
        let forkRef2 = readBE16(of2.payload, at: 2)

        // FPWriteExt (0x3D) at offset 5,000,000,000 (> 4 GiB!)
        let bigOffset: Int64 = 5_000_000_000
        let sample = Data("64-bit payload past 4 GiB boundary!".utf8)
        var writeExt: [UInt8] = [0x3D, 0x00]
        writeExt.append(contentsOf: be16(forkRef1))
        writeExt.append(contentsOf: be64Signed(bigOffset))
        writeExt.append(contentsOf: be64Signed(Int64(sample.count)))
        let writeResp = await send(Data(writeExt), writeData: sample, to: handler1, session: session1)
        #expect(writeResp.errorCode == 0)
        #expect(writeResp.payload.count == 8)
        #expect(readBE64(writeResp.payload, at: 0) == UInt64(bigOffset + Int64(sample.count)))

        // FPReadExt (0x3C) at offset 5,000,000,000
        var readExt: [UInt8] = [0x3C, 0x00]
        readExt.append(contentsOf: be16(forkRef1))
        readExt.append(contentsOf: be64Signed(bigOffset))
        readExt.append(contentsOf: be64Signed(Int64(sample.count)))
        let readResp = await send(Data(readExt), to: handler1, session: session1)
        #expect(readResp.errorCode == 0)
        #expect(readResp.payload == sample)

        // FPSetForkParms (0x1F) with 64-bit ExtDataForkLen (0x0800) = 6,000,000,000
        let sixGB: Int64 = 6_000_000_000
        var setFork: [UInt8] = [0x1F, 0x00]
        setFork.append(contentsOf: be16(forkRef1))
        setFork.append(contentsOf: be16(0x0800))
        setFork.append(contentsOf: be64Signed(sixGB))
        #expect(await send(Data(setFork), to: handler1, session: session1).errorCode == 0)

        // FPGetForkParms (0x0E) with 64-bit ExtDataForkLen (0x0800) returns exact 6,000,000,000
        var getFork: [UInt8] = [0x0E, 0x00]
        getFork.append(contentsOf: be16(forkRef1))
        getFork.append(contentsOf: be16(0x0800))
        let getForkResp = await send(Data(getFork), to: handler1, session: session1)
        #expect(getForkResp.errorCode == 0)
        #expect(readBE64(getForkResp.payload, at: 2) == UInt64(sixGB))

        // FPByteRangeLockExt (0x3B): lock [5,000,000,000, +4096], verify overlap/conflict, unlock, and lock-to-EOF (-1)
        func buildLockExt(flags: UInt8, ref: UInt16, offset: Int64, length: UInt64) -> Data {
            var b: [UInt8] = [0x3B, flags]
            b.append(contentsOf: be16(ref))
            b.append(contentsOf: be64Signed(offset))
            b.append(contentsOf: be64(length))
            return Data(b)
        }
        let lockResp = await send(buildLockExt(flags: 0x00, ref: forkRef1, offset: bigOffset, length: 4096), to: handler1, session: session1)
        #expect(lockResp.errorCode == 0)
        #expect(lockResp.payload.count == 8)
        #expect(readBE64(lockResp.payload, at: 0) == UInt64(bigOffset))

        // Same fork overlapping -> kFPRangeOverlap (-5021)
        let overlapResp = await send(buildLockExt(flags: 0x00, ref: forkRef1, offset: bigOffset + 100, length: 100), to: handler1, session: session1)
        #expect(overlapResp.errorCode == AFPResultCode.rangeOverlap.rawValue)

        // Other session conflicting -> kFPLockErr (-5013)
        let conflictResp = await send(buildLockExt(flags: 0x00, ref: forkRef2, offset: bigOffset + 100, length: 100), to: handler2, session: session2)
        #expect(conflictResp.errorCode == AFPResultCode.lockErr.rawValue)

        // Unlock exact range -> kFPNoErr (0-byte payload)
        let unlockResp = await send(buildLockExt(flags: 0x01, ref: forkRef1, offset: bigOffset, length: 4096), to: handler1, session: session1)
        #expect(unlockResp.errorCode == 0)
        #expect(unlockResp.payload.isEmpty)

        // Lock-to-EOF (length = 0xFFFFFFFFFFFFFFFF / -1) must not overflow Int64
        let eofLockResp = await send(buildLockExt(flags: 0x00, ref: forkRef1, offset: bigOffset, length: UInt64.max), to: handler1, session: session1)
        #expect(eofLockResp.errorCode == 0)
        #expect(readBE64(eofLockResp.payload, at: 0) == UInt64(bigOffset))
        let eofUnlockResp = await send(buildLockExt(flags: 0x01, ref: forkRef1, offset: bigOffset, length: UInt64.max), to: handler1, session: session1)
        #expect(eofUnlockResp.errorCode == 0)
    }

    private enum LockEnd: CaseIterable { case unlock, close, closeAfterFailure, session, sessionAfterFailure }

    @Test("Locked bytes are stored before the lock ends", arguments: LockEnd.allCases)
    private func lockOutlivesCollectedWrites(end: LockEnd) async throws {
        let volume = Sparse64Volume(name: "Vol")
        let config = AFPServerConfig(
            serverName: "Host", enableAppleTalk: false, enableTCP: true, allowGuest: true,
            volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
        )
        let shared = AFPServerSharedState(volumes: [volume], volumeAccess: config.volumeAccess)
        let sessions = [StubSession(clientDescription: "writer"), StubSession(clientDescription: "reader")]
        let handlers = sessions.enumerated().map { index, session in
            AFPSessionHandler(session: session, id: UInt32(index + 1), config: config, volumes: [volume], shared: shared)
        }
        @Sendable func send(_ payload: [UInt8], writeData: Data? = nil, by index: Int) async -> AFPServerResponse {
            await self.send(Data(payload), writeData: writeData, to: handlers[index], session: sessions[index])
        }
        @Sendable func lock(_ fork: UInt16, unlock: Bool = false, by index: Int) async -> Int32 {
            await send([0x3B, unlock ? 1 : 0] + be16(fork) + be64(0) + be64(3), by: index).errorCode
        }
        let results = Locked<[Int32]>([])
        let readerFork = Locked<UInt16>(0)
        await volume.collectWrites {
            let result = await lock(readerFork.withLock { $0 }, by: 1)
            results.withLock { $0.append(result) }
        }
        var forks: [UInt16] = []
        for index in 0...1 {
            #expect(await send([UInt8](buildLoginExt(version: "AFP3.2", uam: "No User Authent", user: "")), by: index).errorCode == 0)
            #expect(await send([UInt8](buildOpenVol(bitmap: 0x0020, name: "Vol")), by: index).errorCode == 0)
            let reply = await send([0x1A, 0] + be16(1) + be32(2) + be16(0) + be16(3) + utf8Path("huge.bin"), by: index)
            #expect(reply.errorCode == 0)
            forks.append(readBE16(reply.payload, at: 2))
        }
        readerFork.withLock { $0 = forks[1] }

        #expect(await lock(forks[0], by: 0) == 0)
        let write = [0x3D, 0] + be16(forks[0]) + be64(0) + be64(3)
        #expect(await send(write, writeData: Data("new".utf8), by: 0).errorCode == 0)
        #expect(results.withLock { $0 }.isEmpty)
        if end == .closeAfterFailure || end == .sessionAfterFailure { await volume.failNextWrite() }
        switch end {
        case .unlock: #expect(await lock(forks[0], unlock: true, by: 0) == 0)
        case .close, .closeAfterFailure: #expect(await send([0x04, 0] + be16(forks[0]), by: 0).errorCode == 0)
        case .session, .sessionAfterFailure: await handlers[0].closeForks()
        }
        // The other Mac asked while the bytes were on their way.
        #expect(!results.withLock { $0 }.isEmpty)
        #expect(results.withLock { $0 }.allSatisfy { $0 == AFPResultCode.lockErr.rawValue })
        #expect(await lock(forks[1], by: 1) == 0)
        #expect(await send([0x3C, 0] + be16(forks[1]) + be64(0) + be64(3), by: 1).payload == Data("new".utf8))
    }

    @Test("A volume that never answers a close holds no locks")
    func stalledClose() async throws {
        let volume = Sparse64Volume(name: "Vol")
        let config = AFPServerConfig(
            serverName: "Host", enableAppleTalk: false, enableTCP: true, allowGuest: true,
            volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
        )
        let shared = AFPServerSharedState(volumes: [volume], volumeAccess: config.volumeAccess)
        let session = StubSession()
        let handler = AFPSessionHandler(session: session, id: 1, config: config, volumes: [volume], shared: shared)
        #expect(await send(buildLoginExt(version: "AFP3.2", uam: "No User Authent", user: ""), to: handler, session: session).errorCode == 0)
        #expect(await send(buildOpenVol(bitmap: 0x0020, name: "Vol"), to: handler, session: session).errorCode == 0)
        for resourceFork: UInt8 in [0, 0x80] {
            let open = Data([0x1A, resourceFork] + be16(1) + be32(2) + be16(0) + be16(3) + utf8Path("huge.bin"))
            #expect(await send(open, to: handler, session: session).errorCode == 0)
        }
        let file = try await volume.getFileDirParams(directoryID: 2, path: "huge.bin")
        #expect(shared.byteRangeLocks.isOpen(volumeID: 1, item: file, encoding: config.macEncoding))

        await volume.holdCloses()
        let end = Task { await handler.closeForks() }
        #expect(await eventually { !shared.byteRangeLocks.isOpen(volumeID: 1, item: file, encoding: config.macEncoding) })
        await volume.letCloses()
        await end.value
    }

    // MARK: - 6. FPGetSessionToken, FPDisconnectOldSession, FPSyncDir/Fork, FPZzzzz, UTF-8 FPMapID/MapName, UnixPrivs

    @Test("FPGetSessionToken, FPDisconnectOldSession, FPSyncDir/Fork, FPZzzzz, UTF-8 FPMapID/MapName, and UnixPrivs")
    func sessionTokenSyncSleepMapAndUnixPrivs() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "Vol", volumeID: 1, rootPath: rootDir)
        let config = AFPServerConfig(
            serverName: "OSXHost",
            enableAppleTalk: false,
            enableTCP: true,
            supportedUAMs: AFPServerUAM.allNames,
            allowGuest: true,
            users: [AFPServerUser(username: "alice", password: "pw")],
            volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
        )
        let session = StubSession()
        let handler = AFPSessionHandler(
            session: session, id: 1, config: config, volumes: [volume],
            shared: AFPServerSharedState(users: config.users, volumes: [volume], volumeAccess: config.volumeAccess)
        )

        #expect(try await performDHX2LoginExt(version: "AFP3.2", user: "alice", password: "pw", handler: handler, session: session).errorCode == 0)
        #expect(await send(buildOpenVol(bitmap: 0x0020, name: "Vol"), to: handler, session: session).errorCode == 0)

        // FPGetSessionToken (0x40) with kLoginWithTimeAndID (type = 3)
        let clientID = Array("mac-osx-10.5-client-id".utf8)
        var tokenReq: [UInt8] = [0x40, 0x00]
        tokenReq.append(contentsOf: be16(3)) // kLoginWithTimeAndID
        tokenReq.append(contentsOf: be32(UInt32(clientID.count)))
        tokenReq.append(contentsOf: be32(0x1234_5678)) // timestamp
        tokenReq.append(contentsOf: clientID)
        let tokenResp = await send(Data(tokenReq), to: handler, session: session)
        #expect(tokenResp.errorCode == 0)
        let tokenLen = Int(readBE32(tokenResp.payload, at: 0))
        #expect(tokenLen == 16)
        let tokenBytes = Array(tokenResp.payload[4..<(4 + tokenLen)])

        // FPDisconnectOldSession (0x41) with the returned token succeeds cleanly
        var discReq: [UInt8] = [0x41, 0x00]
        discReq.append(contentsOf: be16(3))
        discReq.append(contentsOf: be32(UInt32(tokenBytes.count)))
        discReq.append(contentsOf: tokenBytes)
        #expect(await send(Data(discReq), to: handler, session: session).errorCode == 0)

        // FPSyncDir (0x4E) and FPZzzzz (0x7A)
        var syncDir: [UInt8] = [0x4E, 0x00]
        syncDir.append(contentsOf: be16(1))
        syncDir.append(contentsOf: be32(2))
        #expect(await send(Data(syncDir), to: handler, session: session).errorCode == 0)

        var zzz: [UInt8] = [0x7A, 0x00]
        zzz.append(contentsOf: be32(0))
        let zzzResp = await send(Data(zzz), to: handler, session: session)
        #expect(zzzResp.errorCode == 0)
        #expect(zzzResp.payload.count == 4)

        // FPMapName subfunction 1 (UTF-8 user -> UID) and FPMapID subfunction 3 (UID -> UTF-8 user)
        var mapName: [UInt8] = [0x16, 0x01]
        mapName.append(contentsOf: be16(5))
        mapName.append(contentsOf: Array("alice".utf8))
        let mapNameResp = await send(Data(mapName), to: handler, session: session)
        #expect(mapNameResp.errorCode == 0)
        let aliceUID = readBE32(mapNameResp.payload, at: 0)
        #expect(aliceUID == 2)

        var mapID: [UInt8] = [0x15, 0x03]
        mapID.append(contentsOf: be32(aliceUID))
        let mapIDResp = await send(Data(mapID), to: handler, session: session)
        #expect(mapIDResp.errorCode == 0)
        let mappedLen = Int(readBE16(mapIDResp.payload, at: 0))
        let mappedName = String(decoding: mapIDResp.payload[2..<(2 + mappedLen)], as: UTF8.self)
        #expect(mappedName == "alice")

        // Create file & call FPSetFileDirParms with UnixPrivs (bit 15 = 0x8000)
        var createCmd: [UInt8] = [0x07, 0x00]
        createCmd.append(contentsOf: be16(1))
        createCmd.append(contentsOf: be32(2))
        createCmd.append(contentsOf: utf8Path("unix.txt"))
        #expect(await send(Data(createCmd), to: handler, session: session).errorCode == 0)

        var setUnix: [UInt8] = [0x23, 0x00]
        setUnix.append(contentsOf: be16(1))
        setUnix.append(contentsOf: be32(2))
        setUnix.append(contentsOf: be16(0x8000)) // UnixPrivs
        setUnix.append(contentsOf: utf8Path("unix.txt"))
        if setUnix.count % 2 != 0 { setUnix.append(0x00) }
        setUnix.append(contentsOf: be32(2))          // UID
        setUnix.append(contentsOf: be32(0))          // GID
        setUnix.append(contentsOf: be32(0o100644))   // Permissions
        setUnix.append(contentsOf: be32(0x87070707)) // UA_Permissions
        #expect(await send(Data(setUnix), to: handler, session: session).errorCode == 0)
    }

    @Test("chmod on a client changes the file, and never lets others write to it")
    func unixPermissions() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("run.sh"), folder = root.appendingPathComponent("Folder")
        try Data("x".utf8).write(to: file)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let volume = LocalFilesystemVolume(name: "Vol", volumeID: 1, rootPath: root)

        func mode(_ name: String) throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(name).path)[.posixPermissions] as? Int
        }
        func chmod(_ name: String, _ permissions: UInt32) async throws {
            var params = SettableFileDirParams()
            params.bitmap = SettableFileDirParams.unixPrivsBit
            params.unixPermissions = permissions
            try await volume.setFileDirParams(directoryID: 2, path: name, params: params)
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        for (wanted, result): (UInt32, Int) in [(0o100755, 0o755), (0o100777, 0o755), (0o104711, 0o711), (0o100000, 0o600)] {
            try await chmod("run.sh", wanted)
            #expect(try mode("run.sh") == result)
            #expect(try await volume.getFileDirParams(directoryID: 2, path: "run.sh").unixMode == UInt16(result))
        }
        try await chmod("Folder", 0o040050)
        #expect(try mode("Folder") == 0o750)

        // What the host allows its group stays when the client asks for it too.
        try FileManager.default.setAttributes([.posixPermissions: 0o664], ofItemAtPath: file.path)
        try await chmod("run.sh", 0o100775)
        #expect(try mode("run.sh") == 0o775)

        // Clients don't see the sticky bit, so they can't mean to remove it.
        try FileManager.default.setAttributes([.posixPermissions: 0o1770], ofItemAtPath: folder.path)
        try await chmod("Folder", 0o040750)
        #expect(try mode("Folder") == 0o1750)

        // FPUnixPrivs: UID, GID, permissions, user access rights. Nobody can write to a read-only volume.
        let sent = AFPSessionHandler.unixPrivs16(isDirectory: false, permissions: 0o775, uid: 2, isReadOnlyVolume: false)
        #expect(readBE32(sent, at: 8) == 0o100775)
        let readOnly = AFPSessionHandler.unixPrivs16(isDirectory: true, permissions: 0o775, uid: 2, isReadOnlyVolume: true)
        #expect(readBE32(readOnly, at: 8) == 0o040555)
    }

    // MARK: - 7. 100% Backwards Compatibility: Simultaneous AFP 1.1, AFP 2.1, & AFP 3.2 Sessions on One Server

    @Test("Simultaneous AFP 1.1, AFP 2.1, and AFP 3.2 clients share the exact same server instance cleanly")
    func simultaneousAFP11AFP21AndAFP32BackwardsCompatibility() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "Shared", volumeID: 1, rootPath: rootDir)
        let config = AFPServerConfig(
            serverName: "MultiGenHost",
            enableAppleTalk: false,
            enableTCP: true,
            supportedUAMs: AFPServerUAM.allNames,
            allowGuest: true,
            users: [AFPServerUser(username: "alice", password: "secret")],
            volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
        )
        let shared = AFPServerSharedState(users: config.users, volumes: [volume], volumeAccess: config.volumeAccess)

        let s11 = StubSession(clientDescription: "afp11")
        let h11 = AFPSessionHandler(session: s11, id: 1, config: config, volumes: [volume], shared: shared)
        let s21 = StubSession(clientDescription: "afp21")
        let h21 = AFPSessionHandler(session: s21, id: 2, config: config, volumes: [volume], shared: shared)
        let s32 = StubSession(clientDescription: "afp32")
        let h32 = AFPSessionHandler(session: s32, id: 3, config: config, volumes: [volume], shared: shared)

        // Login AFP 1.1 Guest
        var login11: [UInt8] = [0x12]
        login11.append(contentsOf: pstr("AFPVersion 1.1"))
        login11.append(contentsOf: pstr("No User Authent"))
        #expect(await send(Data(login11), to: h11, session: s11).errorCode == 0)
        #expect(await send(buildOpenVol(bitmap: 0x0020, name: "Shared"), to: h11, session: s11).errorCode == 0)

        // Login AFP 2.1 Guest
        var login21: [UInt8] = [0x12]
        login21.append(contentsOf: pstr("AFPVersion 2.1"))
        login21.append(contentsOf: pstr("No User Authent"))
        #expect(await send(Data(login21), to: h21, session: s21).errorCode == 0)
        #expect(await send(buildOpenVol(bitmap: 0x0020, name: "Shared"), to: h21, session: s21).errorCode == 0)

        // Login AFP 3.2 DHX2 via FPLoginExt
        #expect(try await performDHX2LoginExt(version: "AFP3.2", user: "alice", password: "secret", handler: h32, session: s32).errorCode == 0)
        #expect(await send(buildOpenVol(bitmap: 0x0020, name: "Shared"), to: h32, session: s32).errorCode == 0)

        // AFP 3.2 creates "notes.txt" using Type 3 UTF-8 path
        var create32: [UInt8] = [0x07, 0x00]
        create32.append(contentsOf: be16(1))
        create32.append(contentsOf: be32(2))
        create32.append(contentsOf: utf8Path("notes.txt"))
        #expect(await send(Data(create32), to: h32, session: s32).errorCode == 0)

        // Query bit 0x2000 on "notes.txt" from ALL THREE sessions:
        // - AFP 1.1 -> kFPBitmapErr (-5004) (bit 13 did not exist in AFP 1.1)
        // - AFP 2.1 -> 6-byte ProDOSInfo (reply length = 4 + 2 + 6 = 12 bytes)
        // - AFP 3.2 -> 6-byte UTF8Name slot (2B offset + 4B zero pad) + 4B hint + 2B len + "notes.txt"
        //              (reply length = 4 + 2 + 6 + 4 + 2 + 9 = 27 bytes)
        var getLongName: [UInt8] = [0x22, 0x00]
        getLongName.append(contentsOf: be16(1))
        getLongName.append(contentsOf: be32(2))
        getLongName.append(contentsOf: be16(0x2000))
        getLongName.append(contentsOf: be16(0x0000))
        getLongName.append(0x02) // kFPLongName
        getLongName.append(contentsOf: pstr("notes.txt"))

        let r11 = await send(Data(getLongName), to: h11, session: s11)
        #expect(r11.errorCode == AFPResultCode.bitmapErr.rawValue)

        let r21 = await send(Data(getLongName), to: h21, session: s21)
        #expect(r21.errorCode == 0)
        #expect(r21.payload.count == 12) // 6-byte ProDOSInfo!

        let r32 = await send(Data(getLongName), to: h32, session: s32)
        #expect(r32.errorCode == 0)
        #expect(r32.payload.count == 27) // 6B slot (2B offset + 4B zero pad) + 4B hint + 2B len + 9B "notes.txt"
        #expect(readBE16(r32.payload, at: 6) == 6)
        #expect(readBE32(r32.payload, at: 8) == 0)
        let uStart = 6 + Int(readBE16(r32.payload, at: 6))
        #expect(readBE32(r32.payload, at: uStart) == 0x0800_0103)
        let uLen = Int(readBE16(r32.payload, at: uStart + 4))
        #expect(String(decoding: r32.payload[(uStart + 6)..<(uStart + 6 + uLen)], as: UTF8.self) == "notes.txt")

        // AFP 2.1 strictly rejects Type 3 UTF-8 paths with kFPParamErr (-5019)
        var badPath21: [UInt8] = [0x22, 0x00]
        badPath21.append(contentsOf: be16(1))
        badPath21.append(contentsOf: be32(2))
        badPath21.append(contentsOf: be16(0x0100))
        badPath21.append(contentsOf: be16(0x0000))
        badPath21.append(contentsOf: utf8Path("notes.txt"))
        #expect(await send(Data(badPath21), to: h21, session: s21).errorCode == AFPResultCode.paramErr.rawValue)

        // AFP 2.1 strictly rejects AFP 3.x commands (FPReadExt, FPEnumerateExt, FPGetSessionToken) with kFPCallNotSupported (-5024)
        var readExt21: [UInt8] = [0x3C, 0x00]
        readExt21.append(contentsOf: be16(1))
        readExt21.append(contentsOf: be64(0))
        readExt21.append(contentsOf: be64(10))
        #expect(await send(Data(readExt21), to: h21, session: s21).errorCode == AFPResultCode.callNotSupported.rawValue)

        let token21: [UInt8] = [0x40, 0x00, 0x00, 0x00]
        #expect(await send(Data(token21), to: h21, session: s21).errorCode == AFPResultCode.callNotSupported.rawValue)
    }

    // MARK: - 8. Live Third-Party AFP 3.2 Interop Regressions (GNOME gvfsd-afp & Netatalk afp_spectest)

    @Test("FPGetUserInfo (0x25) fixed 8-byte wire format, AFP 3.2 UUID bit (0x0004), and error validation")
    func getUserInfoFixed8ByteWireLayoutAndAFP32UUID() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "Vol", volumeID: 1, rootPath: rootDir)
        let config = AFPServerConfig(
            serverName: "InteropHost",
            enableAppleTalk: false,
            enableTCP: true,
            supportedUAMs: AFPServerUAM.allNames,
            allowGuest: true,
            users: [AFPServerUser(username: "alice", password: "secret")],
            volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
        )
        let shared = AFPServerSharedState(users: config.users, volumes: [volume], volumeAccess: config.volumeAccess)

        // 1. AFP 3.2 registered user: fixed 8-byte request [0x25, flags, uid(4), bitmap(2)]
        let s32 = StubSession(clientDescription: "gvfs-afp32")
        let h32 = AFPSessionHandler(session: s32, id: 1, config: config, volumes: [volume], shared: shared)
        #expect(try await performDHX2LoginExt(version: "AFP3.2", user: "alice", password: "secret", handler: h32, session: s32).errorCode == 0)

        // ThisUser == 0 must return kFPParamErr (-5019) per Inside AppleTalk p. 13-100 & Netatalk test75
        let noThisUser = Data([0x25, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01])
        #expect(await send(noThisUser, to: h32, session: s32).errorCode == AFPResultCode.paramErr.rawValue)

        // Invalid bitmap bits (0x00FF) must return kFPBitmapErr (-5004)
        let badBitmap = Data([0x25, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0xFF])
        #expect(await send(badBitmap, to: h32, session: s32).errorCode == AFPResultCode.bitmapErr.rawValue)

        // GNOME gvfsd-afp & macOS afpfs mount request: ThisUser=1, bitmap=0x0007 (UID | GID | 16B UUID)
        let req07 = Data([0x25, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x07])
        let resp07 = await send(req07, to: h32, session: s32)
        #expect(resp07.errorCode == 0)
        // Reply = bitmap(2) + uid(4) + gid(4) + uuid(16) = 26 bytes
        #expect(resp07.payload.count == 26)
        #expect(readBE16(resp07.payload, at: 0) == 0x0007)
        #expect(readBE32(resp07.payload, at: 2) == 2) // alice UID = 2
        #expect(readBE32(resp07.payload, at: 6) == 0) // PrimaryGroupID = 0 (matches FPGetFileDirParms/FPMapID)
        // Compatibility UUID ends with 32-bit UID
        #expect(readBE32(resp07.payload, at: 22) == 2)

        // 2. AFP 3.1 rejects bit 2 (0x0004 UUID) with kFPBitmapErr (-5004), accepts 0x0003 (10 bytes)
        let s31 = StubSession(clientDescription: "afp31")
        let h31 = AFPSessionHandler(session: s31, id: 2, config: config, volumes: [volume], shared: shared)
        #expect(try await performDHX2LoginExt(version: "AFP3.1", user: "alice", password: "secret", handler: h31, session: s31).errorCode == 0)
        #expect(await send(req07, to: h31, session: s31).errorCode == AFPResultCode.bitmapErr.rawValue)

        let req03 = Data([0x25, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03])
        let resp03 = await send(req03, to: h31, session: s31)
        #expect(resp03.errorCode == 0)
        #expect(resp03.payload.count == 10)
        #expect(readBE32(resp03.payload, at: 2) == 2)
        #expect(readBE32(resp03.payload, at: 6) == 0)
    }

    @Test("In-session FPGetSrvrInfo (0x0F), FPCloseVol validation, AFP 3.x 0xFFFF file bitmap rejection, 0-byte FPWrite, FPSetForkParms strict validation, FPDisconnectOldSession authorization, and FPZzzzz sleep")
    func spectestInteropRegressions() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "ShareName", volumeID: 1, rootPath: rootDir)
        let config = AFPServerConfig(
            serverName: "SpecHost",
            enableAppleTalk: false,
            enableTCP: true,
            supportedUAMs: AFPServerUAM.allNames,
            allowGuest: true,
            users: [AFPServerUser(username: "alice", password: "pw")],
            volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
        )
        let shared = AFPServerSharedState(users: config.users, volumes: [volume], volumeAccess: config.volumeAccess)

        let s1 = StubSession(clientDescription: "alice-1")
        let h1 = AFPSessionHandler(session: s1, id: 1, config: config, volumes: [volume], shared: shared)
        #expect(try await performDHX2LoginExt(version: "AFP3.2", user: "alice", password: "pw", handler: h1, session: s1).errorCode == 0)

        // 1. In-session FPGetSrvrInfo (0x0F) returns server status block
        let infoResp = await send(Data([0x0F]), to: h1, session: s1)
        #expect(infoResp.errorCode == 0)
        #expect(infoResp.payload.count >= 10)

        // 2. FPCloseVol on an unopened volume returns kFPParamErr (-5019), and double-close returns -5019
        let closeVol1 = Data([0x02, 0x00, 0x00, 0x01])
        #expect(await send(closeVol1, to: h1, session: s1).errorCode == AFPResultCode.paramErr.rawValue)
        #expect(await send(buildOpenVol(bitmap: 0x0021, name: "ShareName"), to: h1, session: s1).errorCode == 0)
        #expect(await send(closeVol1, to: h1, session: s1).errorCode == 0)
        #expect(await send(closeVol1, to: h1, session: s1).errorCode == AFPResultCode.paramErr.rawValue)

        // Re-open for subsequent file/fork checks
        #expect(await send(buildOpenVol(bitmap: 0x0021, name: "ShareName"), to: h1, session: s1).errorCode == 0)

        // 3. AFP 3.2 FPGetFileDirParms with fileBitmap = 0xFFFF rejects reserved bit 12 (0x1000) -> kFPBitmapErr (-5004)
        var createFile: [UInt8] = [0x07, 0x00]
        createFile.append(contentsOf: be16(1))
        createFile.append(contentsOf: be32(2))
        createFile.append(contentsOf: utf8Path("test.bin"))
        #expect(await send(Data(createFile), to: h1, session: s1).errorCode == 0)

        var badFileBmp: [UInt8] = [0x22, 0x00]
        badFileBmp.append(contentsOf: be16(1))
        badFileBmp.append(contentsOf: be32(2))
        badFileBmp.append(contentsOf: be16(0xFFFF))
        badFileBmp.append(contentsOf: be16(0x0000))
        badFileBmp.append(contentsOf: utf8Path("test.bin"))
        #expect(await send(Data(badFileBmp), to: h1, session: s1).errorCode == AFPResultCode.bitmapErr.rawValue)

        // 4. Open data fork, verify 0-byte classic FPWrite succeeds and returns LastWritten == offset
        var openData: [UInt8] = [0x1A, 0x00]
        openData.append(contentsOf: be16(1))
        openData.append(contentsOf: be32(2))
        openData.append(contentsOf: be16(0x0000))
        openData.append(contentsOf: be16(0x0003)) // read + write
        openData.append(contentsOf: utf8Path("test.bin"))
        let openDataResp = await send(Data(openData), to: h1, session: s1)
        #expect(openDataResp.errorCode == 0)
        let dataForkRef = readBE16(openDataResp.payload, at: 2)

        // 0-byte FPWrite at offset 2048 -> kFPNoErr + LastWritten = 2048
        var zeroWrite: [UInt8] = [0x21, 0x00]
        zeroWrite.append(contentsOf: be16(dataForkRef))
        zeroWrite.append(contentsOf: be32(2048))
        zeroWrite.append(contentsOf: be32(0))
        let zeroWriteResp = await send(Data(zeroWrite), to: h1, session: s1)
        #expect(zeroWriteResp.errorCode == 0)
        #expect(readBE32(zeroWriteResp.payload, at: 0) == 2048)

        // 5. FPSetForkParms strict validation:
        //    - Resource fork bitmap (0x0400) on data fork -> kFPBitmapErr (-5004)
        var wrongForkBmp: [UInt8] = [0x1F, 0x00]
        wrongForkBmp.append(contentsOf: be16(dataForkRef))
        wrongForkBmp.append(contentsOf: be16(0x0400))
        wrongForkBmp.append(contentsOf: be32(0))
        #expect(await send(Data(wrongForkBmp), to: h1, session: s1).errorCode == AFPResultCode.bitmapErr.rawValue)

        //    - Signed negative 32-bit length (0x80000000) -> kFPParamErr (-5019)
        var negLen: [UInt8] = [0x1F, 0x00]
        negLen.append(contentsOf: be16(dataForkRef))
        negLen.append(contentsOf: be16(0x0200))
        negLen.append(contentsOf: be32(0x8000_0000))
        #expect(await send(Data(negLen), to: h1, session: s1).errorCode == AFPResultCode.paramErr.rawValue)

        //    - Set size to 1024, acquire byte-range lock on [0, 1024) on fork1, open fork2 and attempt truncate -> kFPLockErr (-5013)
        var set1024: [UInt8] = [0x1F, 0x00]
        set1024.append(contentsOf: be16(dataForkRef))
        set1024.append(contentsOf: be16(0x0200))
        set1024.append(contentsOf: be32(1024))
        #expect(await send(Data(set1024), to: h1, session: s1).errorCode == 0)

        var lockReq: [UInt8] = [0x01, 0x00]
        lockReq.append(contentsOf: be16(dataForkRef))
        lockReq.append(contentsOf: be32(0))
        lockReq.append(contentsOf: be32(1024))
        #expect(await send(Data(lockReq), to: h1, session: s1).errorCode == 0)

        let openDataResp2 = await send(Data(openData), to: h1, session: s1)
        #expect(openDataResp2.errorCode == 0)
        let dataForkRef2 = readBE16(openDataResp2.payload, at: 2)

        var truncLocked: [UInt8] = [0x1F, 0x00]
        truncLocked.append(contentsOf: be16(dataForkRef2))
        truncLocked.append(contentsOf: be16(0x0200))
        truncLocked.append(contentsOf: be32(0))
        #expect(await send(Data(truncLocked), to: h1, session: s1).errorCode == AFPResultCode.lockErr.rawValue)

        // 6. FPDisconnectOldSession (0x41): Guest cannot disconnect registered user's token (-5014 kFPMiscErr),
        //    while a second session for the same user disconnects the prior session cleanly.
        var tokenReq: [UInt8] = [0x40, 0x00]
        tokenReq.append(contentsOf: be16(3))
        tokenReq.append(contentsOf: be32(4))
        tokenReq.append(contentsOf: be32(1))
        tokenReq.append(contentsOf: [0x61, 0x62, 0x63, 0x64])
        let tokResp = await send(Data(tokenReq), to: h1, session: s1)
        #expect(tokResp.errorCode == 0)
        let tokLen = Int(readBE32(tokResp.payload, at: 0))
        let tokBytes = Array(tokResp.payload[4..<(4 + tokLen)])

        var discReq: [UInt8] = [0x41, 0x00]
        discReq.append(contentsOf: be16(0))
        discReq.append(contentsOf: be32(UInt32(tokBytes.count)))
        discReq.append(contentsOf: tokBytes)

        // Guest session attempting to disconnect alice's session -> kFPMiscErr (-5014)
        let sGuest = StubSession(clientDescription: "guest-attacker")
        let hGuest = AFPSessionHandler(session: sGuest, id: 2, config: config, volumes: [volume], shared: shared)
        var guestLogin: [UInt8] = [0x12]
        guestLogin.append(contentsOf: pstr("AFP3.2"))
        guestLogin.append(contentsOf: pstr("No User Authent"))
        #expect(await send(Data(guestLogin), to: hGuest, session: sGuest).errorCode == 0)
        #expect(await send(Data(discReq), to: hGuest, session: sGuest).errorCode == AFPResultCode.miscErr.rawValue)
        // Token must still be intact after rejected cross-user attempt
        #expect(shared.sessionTokenRecord(for: Data(tokBytes))?.sessionID == 1)

        // Same user ("alice") on session 3 succeeds and invokes disconnect handler for session 1
        final class DisconnectedTracker: @unchecked Sendable {
            let lock = NSLock()
            var ids: [UInt32] = []
            func record(_ id: UInt32) { lock.withLock { ids.append(id) } }
        }
        let tracker = DisconnectedTracker()
        shared.setDisconnectSessionHandler { sid in tracker.record(sid) }

        let sAlice2 = StubSession(clientDescription: "alice-2")
        let hAlice2 = AFPSessionHandler(session: sAlice2, id: 3, config: config, volumes: [volume], shared: shared)
        #expect(try await performDHX2LoginExt(version: "AFP3.2", user: "alice", password: "pw", handler: hAlice2, session: sAlice2).errorCode == 0)
        #expect(await send(Data(discReq), to: hAlice2, session: sAlice2).errorCode == 0)
        #expect(tracker.ids == [1])

        // 7. FPZzzzz (0x7A) returns non-zero sleep hours (1h normal / 24h extended), and a client can say it woke up
        var zzzNormal: [UInt8] = [0x7A, 0x00]
        zzzNormal.append(contentsOf: be32(0))
        let zzzNormalResp = await send(Data(zzzNormal), to: hAlice2, session: sAlice2)
        #expect(zzzNormalResp.errorCode == 0)
        #expect(readBE32(zzzNormalResp.payload, at: 0) == 1)

        var zzzExtended: [UInt8] = [0x7A, 0x00]
        zzzExtended.append(contentsOf: be32(1))
        let zzzExtResp = await send(Data(zzzExtended), to: hAlice2, session: sAlice2)
        #expect(zzzExtResp.errorCode == 0)
        #expect(readBE32(zzzExtResp.payload, at: 0) == 24)
        #expect(await sAlice2.sleepMode == .seconds(24 * 3600))

        #expect(await send(Data([0x7A, 0x00] + be32(2)), to: hAlice2, session: sAlice2).errorCode == 0)
        #expect(await sAlice2.sleepMode == nil)
    }

    @Test("AFP 3.2 UTF8Name 6-byte slot preserves ExtRsrcForkLen & UnixPrivs alignment (Mac OS X 10.4.6 Tiger 0xE93F/0xA33F)")
    func utf8NameSixByteSlotPreservesExtRsrcForkLenAndUnixPrivs() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let volume = LocalFilesystemVolume(name: "TigerShare", volumeID: 1, rootPath: dir)
        let config = AFPServerConfig(
            serverName: "TigerTest",
            enableAppleTalk: false,
            enableTCP: true,
            supportedUAMs: AFPServerUAM.allNames,
            allowGuest: false,
            users: [AFPServerUser(username: "alice", password: "pw")]
        )
        let shared = AFPServerSharedState(users: config.users, volumes: [volume])
        let session = StubSession()
        let handler = AFPSessionHandler(session: session, id: 1, config: config, volumes: [volume], shared: shared)
        #expect(try await performDHX2LoginExt(version: "AFP3.2", user: "alice", password: "pw", handler: handler, session: session).errorCode == 0)
        #expect(await send(buildOpenVol(bitmap: 0x0020, name: "TigerShare"), to: handler, session: session).errorCode == 0)

        // Create a dual-fork file (31-byte data fork + 440-byte resource fork) and a subdirectory
        var createFile: [UInt8] = [0x07, 0x00]
        createFile.append(contentsOf: be16(1))
        createFile.append(contentsOf: be32(2))
        createFile.append(contentsOf: utf8Path("TigerDual.txt"))
        #expect(await send(Data(createFile), to: handler, session: session).errorCode == 0)

        let dataPayload = Data(repeating: 0x41, count: 31)
        let rsrcPayload = Data(repeating: 0x52, count: 440)
        for (isRsrc, payload) in [(false, dataPayload), (true, rsrcPayload)] {
            var openFork: [UInt8] = [0x1A, isRsrc ? 0x80 : 0x00]
            openFork.append(contentsOf: be16(1))
            openFork.append(contentsOf: be32(2))
            openFork.append(contentsOf: be16(0x0000))
            openFork.append(contentsOf: be16(0x0003))
            openFork.append(contentsOf: utf8Path("TigerDual.txt"))
            let openResp = await send(Data(openFork), to: handler, session: session)
            #expect(openResp.errorCode == 0)
            let ref = readBE16(openResp.payload, at: 2)

            var writeExt: [UInt8] = [0x3D, 0x00]
            writeExt.append(contentsOf: be16(ref))
            writeExt.append(contentsOf: be64(0))
            writeExt.append(contentsOf: be64(UInt64(payload.count)))
            let writeResp = await send(Data(writeExt), writeData: payload, to: handler, session: session)
            #expect(writeResp.errorCode == 0)

            var closeFork: [UInt8] = [0x04, 0x00]
            closeFork.append(contentsOf: be16(ref))
            #expect(await send(Data(closeFork), to: handler, session: session).errorCode == 0)
        }

        // Exact Mac OS X 10.4.6 Tiger afpfs.kext bitmaps: fileBitmap = 0xE93F, dirBitmap = 0xA33F
        // Verify FPGetFileDirParms on file:
        //   header(6) + Attr(2) + Parent(4) + CDate(4) + MDate(4) + BDate(4) + FinderInfo(32)
        //   + NodeID(4) + ExtDataForkLen(8) + UTF8NameSlot(6 = 2B offset + 4B zero pad)
        //   + ExtRsrcForkLen(8) + UnixPrivs(16) = 6 + 92 = 98 fixed bytes before UTF8Name payload
        var getFile: [UInt8] = [0x22, 0x00]
        getFile.append(contentsOf: be16(1))
        getFile.append(contentsOf: be32(2))
        getFile.append(contentsOf: be16(0xE93F))
        getFile.append(contentsOf: be16(0xA33F))
        getFile.append(contentsOf: utf8Path("TigerDual.txt"))
        let fileResp = await send(Data(getFile), to: handler, session: session)
        #expect(fileResp.errorCode == 0)
        #expect(readBE64(fileResp.payload, at: 6 + 54) == 31)          // ExtDataForkLen
        #expect(readBE16(fileResp.payload, at: 6 + 62) == 92)          // UTF8Name offset
        #expect(readBE32(fileResp.payload, at: 6 + 64) == 0)           // 4-byte zero pad
        #expect(readBE64(fileResp.payload, at: 6 + 68) == 440)         // ExtRsrcForkLen (uncorrupted!)
        #expect(readBE32(fileResp.payload, at: 6 + 76) == 2)           // UnixPrivs UID
        #expect(readBE32(fileResp.payload, at: 6 + 80) == 0)           // UnixPrivs GID
        #expect(readBE32(fileResp.payload, at: 6 + 84) & 0o177600 == 0o100600) // UnixPrivs mode, the rest depends on the umask
        #expect(readBE32(fileResp.payload, at: 6 + 88) == 0x8707_0707) // UnixPrivs UA_Permissions

        // Verify FPOpenFork + FPGetForkParms also emit the 6-byte UTF8Name slot before subsequent fields
        var openRsrc: [UInt8] = [0x1A, 0x80]
        openRsrc.append(contentsOf: be16(1))
        openRsrc.append(contentsOf: be32(2))
        openRsrc.append(contentsOf: be16(0x6000)) // UTF8Name (0x2000) + ExtRsrcForkLen (0x4000)
        openRsrc.append(contentsOf: be16(0x0001))
        openRsrc.append(contentsOf: utf8Path("TigerDual.txt"))
        let openRsrcResp = await send(Data(openRsrc), to: handler, session: session)
        #expect(openRsrcResp.errorCode == 0)
        let rsrcRef = readBE16(openRsrcResp.payload, at: 2)
        #expect(readBE16(openRsrcResp.payload, at: 4) == 14)   // 6B UTF8Name slot + 8B ExtRsrcForkLen
        #expect(readBE32(openRsrcResp.payload, at: 6) == 0)    // 4-byte zero pad
        #expect(readBE64(openRsrcResp.payload, at: 10) == 440) // ExtRsrcForkLen

        var getFork: [UInt8] = [0x0E, 0x00]
        getFork.append(contentsOf: be16(rsrcRef))
        getFork.append(contentsOf: be16(0x6000))
        let getForkResp = await send(Data(getFork), to: handler, session: session)
        #expect(getForkResp.errorCode == 0)
        #expect(readBE16(getForkResp.payload, at: 2) == 14)
        #expect(readBE32(getForkResp.payload, at: 4) == 0)
        #expect(readBE64(getForkResp.payload, at: 8) == 440)
    }
}

#endif // !os(WASI)
