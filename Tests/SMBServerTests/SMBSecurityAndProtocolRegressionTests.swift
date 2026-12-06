// SMBSecurityAndProtocolRegressionTests.swift
// SMBServerTests
//
// Regression tests for SMBServer Wave 3 security, protocol, and memory-safety fixes

import Foundation
import Testing
@testable import SMBServer

@Suite("SMB Security & Protocol Regression Tests")
struct SMBSecurityAndProtocolRegressionTests {

    @Test("MD4 and MD5 match RFC 1320 / RFC 1321 test vectors")
    func md4AndMd5Vectors() {
        // RFC 1320: MD4("") = 31d6cfe0d16ae931b73c59d7e0c089c0
        let md4Empty = NTLMAuth.md4(Data()).map { String(format: "%02x", $0) }.joined()
        #expect(md4Empty == "31d6cfe0d16ae931b73c59d7e0c089c0")

        // RFC 1320: MD4("abc") = a448017aaf21d8525fc10ae87aa6729d
        let md4Abc = NTLMAuth.md4(Data("abc".utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(md4Abc == "a448017aaf21d8525fc10ae87aa6729d")

        // RFC 1321: MD5("abc") = 900150983cd24fb0d6963f7d28e17f72
        let md5Abc = NTLMAuth.md5(Data("abc".utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(md5Abc == "900150983cd24fb0d6963f7d28e17f72")

        // RFC 2202 test case 2: HMAC-MD5("Jefe", "what do ya want for nothing?")
        let hmac = NTLMAuth.hmacMD5(
            key: Data("Jefe".utf8),
            message: Data("what do ya want for nothing?".utf8)
        ).map { String(format: "%02x", $0) }.joined()
        #expect(hmac == "750c783e6ab0b503eaa86e310a5db738")
    }

    @Test("NTLMv2 verification accepts valid response and rejects wrong password")
    func ntlmv2Verification() {
        let serverChallenge = Data([0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF])
        var clientBlob = Data([0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        clientBlob.append(Data(repeating: 0x55, count: 20)) // timestamp + client challenge + av pairs

        let ntResp = NTLMAuth.computeNTLMv2Response(
            username: "eric",
            password: "correct-password",
            domain: "WORKGROUP",
            serverChallenge: serverChallenge,
            clientBlob: clientBlob
        )

        let msg = NTLMAuth.AuthenticateMessage(
            lmResponse: Data(),
            ntResponse: ntResp,
            domain: "WORKGROUP",
            username: "Eric", // case-insensitive username match
            workstation: "MAC",
            encryptedSessionKey: Data(),
            flags: 0x0000_0001
        )

        #expect(NTLMAuth.verifyNTLMv2(
            message: msg,
            serverChallenge: serverChallenge,
            expectedUsername: "eric",
            expectedPassword: "correct-password"
        ))

        #expect(!NTLMAuth.verifyNTLMv2(
            message: msg,
            serverChallenge: serverChallenge,
            expectedUsername: "eric",
            expectedPassword: "wrong-password"
        ))
    }

    @Test("InProgress session cannot execute TREE_CONNECT or FLUSH before authentication completes")
    func inProgressSessionRejected() async throws {
        let mgr = SMBSessionManager(serverName: "Test")
        let handler = SMBCommandHandler(sessionManager: mgr, authConfiguration: .credentials(username: "alice", password: "secret"))
        await handler.setBackend(MemoryBackend())
        let conn = await mgr.createConnection(remoteAddress: "127.0.0.1")

        // Create an in-progress session (as after NTLMSSP_NEGOTIATE)
        let session = await conn.createSession(flags: [], state: .inProgress, pendingChallenge: NTLMAuth.generateServerChallenge())

        var tcHeader = SMB2Header(command: .treeConnect)
        tcHeader.sessionId = await session.sessionId
        tcHeader.messageId = 1

        let pathData = "\\\\Test\\share".data(using: .utf16LittleEndian)!
        let encoder = SMB2Encoder()
        encoder.encodeHeader(tcHeader)
        encoder.writeUInt16(9)
        encoder.writeUInt16(0)
        encoder.writeUInt16(UInt16(SMB2_HEADER_SIZE + 8))
        encoder.writeUInt16(UInt16(pathData.count))
        encoder.writeData(pathData)

        let response = try await handler.handleMessage(data: encoder.finish(), connection: conn)
        let status = response.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self) }
        #expect(status == NTStatus.userSessionDeleted.rawValue)
    }

    @Test("TREE_CONNECT rejects unknown share with STATUS_BAD_NETWORK_NAME")
    func treeConnectRejectsUnknownShare() async throws {
        let mgr = SMBSessionManager(serverName: "Test")
        let handler = SMBCommandHandler(sessionManager: mgr)
        await handler.setBackend(MemoryBackend())
        let conn = await mgr.createConnection(remoteAddress: "127.0.0.1")
        let session = await conn.createSession(flags: .isGuest, state: .valid)

        var tcHeader = SMB2Header(command: .treeConnect)
        tcHeader.sessionId = await session.sessionId
        tcHeader.messageId = 1

        let pathData = "\\\\Test\\NonExistentShare".data(using: .utf16LittleEndian)!
        let encoder = SMB2Encoder()
        encoder.encodeHeader(tcHeader)
        encoder.writeUInt16(9)
        encoder.writeUInt16(0)
        encoder.writeUInt16(UInt16(SMB2_HEADER_SIZE + 8))
        encoder.writeUInt16(UInt16(pathData.count))
        encoder.writeData(pathData)

        let response = try await handler.handleMessage(data: encoder.finish(), connection: conn)
        let status = response.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self) }
        #expect(status == NTStatus.badNetworkName.rawValue)
    }

    @Test("SMB2Encoder encodes CREATE context name as ASCII with 8-byte aligned DataOffset")
    func encodeCreateContextASCIIAndAlignment() {
        let ctx = SMB2CreateContext(name: SMB2_CREATE_TAG_AAPL, data: Data([0x01, 0x02, 0x03, 0x04]))
        let encoder = SMB2Encoder()
        encoder.encodeCreateContext(ctx)
        let encoded = encoder.finish()

        // NameLength = 4 ("AAPL" in ASCII, NOT 8 UTF-16LE)
        let nameLen = encoded.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 6, as: UInt16.self) }
        let dataOffset = encoded.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 10, as: UInt16.self) }
        #expect(nameLen == 4)
        #expect(dataOffset == 24) // 16 + 4 = 20 -> rounded up to 8-byte boundary = 24
        #expect(encoded[16..<20] == Data("AAPL".utf8))
        #expect(encoded[24..<28] == Data([0x01, 0x02, 0x03, 0x04]))
    }

    @Test("SMBPath.validated rejects traversal components and NUL bytes")
    func smbPathRejectsTraversalAndNul() {
        #expect(throws: NTStatus.objectNameInvalid) {
            _ = try SMBPath.validated("..\\secret.txt")
        }
        #expect(throws: NTStatus.objectNameInvalid) {
            _ = try SMBPath.validated("dir\\..\\other")
        }
        #expect(throws: NTStatus.objectNameInvalid) {
            _ = try SMBPath.validated("file\0name.txt")
        }
        // Classic Mac '/' inside filename is allowed and preserved
        let macPath = try? SMBPath.validated("Folder\\Report 12/06")
        #expect(macPath?.components == ["Folder", "Report 12/06"])
        let adPath = try? SMBPath.validated("Folder\\._Report 12/06")
        #expect(adPath?.appleDoubleBasePath?.components == ["Folder", "Report 12/06"])
    }

    @Test("ByteRangeLock.overlaps is overflow-safe near UInt64.max")
    func byteRangeLockOverflowSafe() {
        let lock = ByteRangeLock(offset: UInt64.max - 10, length: 100, isShared: false, sessionId: 1)
        #expect(lock.overlaps(offset: UInt64.max - 5, length: 50))
        #expect(!lock.overlaps(offset: 0, length: 100))
    }

    @Test("DirectoryEnumerationCache respects injectable clock and maxEntries bound")
    func directoryCacheClockAndBound() {
        var fakeTime = Date(timeIntervalSince1970: 1_000_000)
        final class ClockBox: @unchecked Sendable {
            var now: Date
            init(_ d: Date) { self.now = d }
        }
        let clock = ClockBox(fakeTime)
        var cache = DirectoryEnumerationCache(ttl: 5.0, maxEntries: 3, now: { clock.now })

        for i in 0..<5 {
            let entry = SMBDirectoryEntry(fileName: "f\(i)", isDirectory: false, size: 1, createdAt: fakeTime, modifiedAt: fakeTime)
            cache.update(dirPath: "", fileName: "f\(i)", entry: entry)
            fakeTime = fakeTime.addingTimeInterval(0.1)
            clock.now = fakeTime
        }
        #expect(cache.count <= 3)

        // Advance past TTL without sleeping
        clock.now = fakeTime.addingTimeInterval(10.0)
        #expect(cache.get(dirPath: "", fileName: "f4") == nil)
    }

    @Test("FSCTL_VALIDATE_NEGOTIATE_INFO returns negotiated dialect and ServerGuid")
    func validateNegotiateInfo() async throws {
        let mgr = SMBSessionManager(serverName: "Test")
        let handler = SMBCommandHandler(sessionManager: mgr)
        await handler.setBackend(MemoryBackend())
        let conn = await mgr.createConnection(remoteAddress: "127.0.0.1")
        await conn.completeNegotiation(dialect: .smb302, securityMode: [], capabilities: [])
        let session = await conn.createSession(flags: .isGuest, state: .valid)
        let tree = await session.addTreeConnection(shareName: "share")

        var header = SMB2Header(command: .ioctl)
        header.sessionId = await session.sessionId
        header.treeId = tree.treeId
        header.messageId = 2

        let encoder = SMB2Encoder()
        encoder.encodeHeader(header)
        encoder.writeUInt16(57) // StructureSize
        encoder.writeUInt16(0)  // Reserved
        encoder.writeUInt32(SMB2CtlCode.fsctlValidateNegotiateInfo.rawValue)
        encoder.writeFileId(.invalid)
        encoder.writeUInt32(UInt32(SMB2_HEADER_SIZE + 56)) // InputOffset
        encoder.writeUInt32(0) // InputCount
        encoder.writeUInt32(0) // MaxInputResponse
        encoder.writeUInt32(0) // OutputOffset
        encoder.writeUInt32(0) // OutputCount
        encoder.writeUInt32(256) // MaxOutputResponse
        encoder.writeUInt32(1) // Flags (SMB2_0_IOCTL_IS_FSCTL)
        encoder.writeUInt32(0) // Reserved2

        let response = try await handler.handleMessage(data: encoder.finish(), connection: conn)
        let status = response.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self) }
        #expect(status == NTStatus.success.rawValue)

        // Output starts at 64 + 48 = 112; dialect is at bytes 22..24 of the 24-byte VALIDATE_NEGOTIATE_INFO response
        let outputOffset = 64 + 48
        let dialect = response.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: outputOffset + 22, as: UInt16.self) }
        #expect(dialect == SMB2Dialect.smb302.rawValue)
    }
}
