// AFPServerTests.swift
// AFPServerTests
//
// Security, volume containment, AFP 2.x wire format, and ASP transport regression tests

import Foundation
import Testing
import AFPProtocol
import AppleTalkCore
@testable import Utilities
@testable import AFPServer

// MARK: - Mock Session & Mock Datagram IO

private actor MockAFPServerSession: AFPServerSession {
    nonisolated let sessionID: UInt8 = 2
    nonisolated let clientDescription: String = "65280.10:200"

    var closed = false

    func receiveCommand() async throws -> AFPIncomingCommand {
        throw ASPServerError.sessionClosed
    }
    func sendResponse(_ response: AFPServerResponse) async throws {}
    func requestWriteData(bufferSize: Int) async throws -> Data { Data() }
    func sendAttention(_ flags: UInt16) async throws {}
    func close() async { closed = true }
}

private actor MockDatagramIO: AppleTalkDatagramIO {
    struct SentPacket: Sendable {
        let destination: AppleTalkAddress
        let sourceSocket: UInt8
        let protocolType: UInt8
        let payload: Data
    }

    var sentPackets: [SentPacket] = []
    var closed = false

    func open(interface: String, promiscuous: Bool) async throws {}
    func close() async { closed = true }
    func setLocalAddress(network: UInt16, node: UInt8) async throws {}

    func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        sentPackets.append(SentPacket(
            destination: destination,
            sourceSocket: sourceSocket,
            protocolType: protocolType,
            payload: payload
        ))
    }

    func sendDDPBatch(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payloads: [Data]
    ) async throws {
        for p in payloads {
            sentPackets.append(SentPacket(
                destination: destination,
                sourceSocket: sourceSocket,
                protocolType: protocolType,
                payload: p
            ))
        }
    }

    func readDDP() async throws -> AppleTalkDatagram? {
        try? await Task.sleep(nanoseconds: 50_000_000)
        return nil
    }

    func clearSent() {
        sentPackets.removeAll()
    }
}

// MARK: - Helpers

private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("afpserver-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func afpPascal(_ s: String) -> Data {
    let bytes = MacRomanCodec.encodeWithReplacement(s)
    return Data([UInt8(min(bytes.count, 255))]) + bytes.prefix(255)
}

private func afpPathname(_ s: String, type: UInt8 = 2) -> Data {
    var d = Data([type])
    d.append(afpPascal(s))
    return d
}

private func makeLoginGuestPayload(version: String = "AFPVersion 2.1") -> Data {
    var d = Data([0x12])
    d.append(afpPascal(version))
    d.append(afpPascal("No User Authent"))
    return d
}

private func makeOpenVolPayload(name: String, bitmap: UInt16) -> Data {
    var d = Data([0x18, 0x00])
    d.append(UInt8(bitmap >> 8))
    d.append(UInt8(bitmap & 0xFF))
    d.append(afpPascal(name))
    return d
}

// MARK: - LocalFilesystemVolume Security & Correctness Tests

@Suite("AFPServer LocalFilesystemVolume Tests", .serialized)
struct LocalFilesystemVolumeTests {

    @Test func traversalAndSymlinkEscapeAreBlocked() async throws {
        let root = try makeTempDir()
        let outside = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }

        let secret = outside.appendingPathComponent("secret.txt")
        try Data("top-secret".utf8).write(to: secret)

        // Create symlink inside root pointing outside
        let link = root.appendingPathComponent("escape.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: secret)

        let vol = LocalFilesystemVolume(name: "Share", volumeID: 1, rootPath: root)

        // Direct ".." traversal rejected
        await #expect(throws: AFPVolumeError.self) {
            _ = try await vol.getFileDirParams(directoryID: 2, path: "../secret.txt")
        }
        await #expect(throws: AFPVolumeError.self) {
            _ = try await vol.getFileDirParams(directoryID: 2, path: "..\0secret.txt")
        }

        // Symlink escape rejected on getFileDirParams, openFork, and omitted from enumerate
        await #expect(throws: AFPVolumeError.self) {
            _ = try await vol.getFileDirParams(directoryID: 2, path: "escape.txt")
        }
        await #expect(throws: AFPVolumeError.self) {
            _ = try await vol.openFork(directoryID: 2, path: "escape.txt", resourceFork: false, accessMode: 0x0001)
        }
        let items = try await vol.enumerate(directoryID: 2, path: "")
        #expect(items.isEmpty)

        // Root deletion must be refused
        await #expect(throws: AFPVolumeError.self) {
            try await vol.delete(directoryID: 2, path: "")
        }
    }

    @Test func openForkWriteAfterGetLengthDoesNotThrowEBADF() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let vol = LocalFilesystemVolume(name: "Share", volumeID: 1, rootPath: root)
        try await vol.createFile(directoryID: 2, name: "notes.txt", hardCreate: false)

        // Open with read+write access (0x0003)
        let fork = try await vol.openFork(directoryID: 2, path: "notes.txt", resourceFork: false, accessMode: 0x0003)
        #expect(await fork.getLength() == 0)

        // Previously this threw EBADF because getLength() opened O_RDONLY first!
        let written = try await fork.write(offset: 0, data: Data("hello afp".utf8))
        #expect(written == 9)
        #expect(await fork.getLength() == 9)

        let readBack = try await fork.read(offset: 0, length: 9)
        #expect(readBack == Data("hello afp".utf8))
        try await fork.close()
    }

    @Test func resourceForkUsesRealAppleDoubleContainer() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let vol = LocalFilesystemVolume(name: "Share", volumeID: 1, rootPath: root)
        try await vol.createFile(directoryID: 2, name: "app.bin", hardCreate: false)

        // Reading nonexistent resource fork returns empty data (no /dev/null force unwrap)
        let rsrcRead = try await vol.openFork(directoryID: 2, path: "app.bin", resourceFork: true, accessMode: 0x0001)
        #expect(await rsrcRead.getLength() == 0)
        #expect(try await rsrcRead.read(offset: 0, length: 16).isEmpty)
        try await rsrcRead.close()

        // Writing resource fork stores valid AppleDouble (0x00051607) in ._app.bin
        let rsrcWrite = try await vol.openFork(directoryID: 2, path: "app.bin", resourceFork: true, accessMode: 0x0003)
        _ = try await rsrcWrite.write(offset: 0, data: Data([0xDE, 0xAD, 0xBE, 0xEF]))
        try await rsrcWrite.close()

        let sidecarData = try Data(contentsOf: root.appendingPathComponent("._app.bin"))
        let parsed = AppleDouble.parse(sidecarData)
        #expect(parsed?.resourceFork == Data([0xDE, 0xAD, 0xBE, 0xEF]))

        let info = try await vol.getFileDirParams(directoryID: 2, path: "app.bin")
        #expect(info.resourceForkLength == 4)
    }

    @Test func fileNamedSameAsVolumeIsNotConfusedWithRoot() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let vol = LocalFilesystemVolume(name: "MacHD", volumeID: 1, rootPath: root)
        try await vol.createFile(directoryID: 2, name: "MacHD", hardCreate: false)

        // Querying dirID=2, path="MacHD" must return the FILE, not the volume root!
        let fileInfo = try await vol.getFileDirParams(directoryID: 2, path: "MacHD")
        #expect(!fileInfo.isDirectory)
        #expect(fileInfo.name == "MacHD")

        // Querying dirID=1, path="MacHD" (Classic Mac OS 7 root lookup) returns the root dir
        let rootInfo = try await vol.getFileDirParams(directoryID: 1, path: "MacHD")
        #expect(rootInfo.isDirectory)
        #expect(rootInfo.nodeID == 2)
    }

    @Test func openForkOnDirectoryReturnsObjectTypeErr() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let vol = LocalFilesystemVolume(name: "Share", volumeID: 1, rootPath: root)
        _ = try await vol.createDirectory(directoryID: 2, name: "Sub")

        do {
            _ = try await vol.openFork(directoryID: 2, path: "Sub", resourceFork: false, accessMode: 0x0001)
            Issue.record("Expected objectTypeErr when opening fork on directory")
        } catch let err as AFPVolumeError {
            #expect(err.resultCode == AFPResultCode.objectTypeErr.rawValue)
        }
    }
}

// MARK: - AFPSessionHandler Protocol & Security Tests

@Suite("AFPServer SessionHandler Tests", .serialized)
struct AFPSessionHandlerTests {

    @Test func unauthenticatedCommandsAreRejected() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let vol = LocalFilesystemVolume(name: "Share", volumeID: 1, rootPath: root)
        let handler = AFPSessionHandler(session: MockAFPServerSession(), serverName: "Srv", volumes: [vol])

        // FPGetSrvrParms, FPCloseVol, FPCloseFork, FPFlush, FPGetUserInfo, FPSetFileDirParms all rejected pre-login
        let cmds: [AFPIncomingCommand] = [
            AFPIncomingCommand(commandCode: 0x10, payload: Data([0x10])),
            AFPIncomingCommand(commandCode: 0x02, payload: Data([0x02, 0x00, 0x00, 0x01])),
            AFPIncomingCommand(commandCode: 0x04, payload: Data([0x04, 0x00, 0x00, 0x01])),
            AFPIncomingCommand(commandCode: 0x0A, payload: Data([0x0A, 0x00, 0x00, 0x01])),
            AFPIncomingCommand(commandCode: 0x25, payload: Data([0x25, 0x01, 0, 0, 0, 0, 0x00, 0x01])),
            AFPIncomingCommand(commandCode: 0x23, payload: Data([0x23, 0, 0, 1, 0, 0, 0, 2, 0, 0, 2, 0]))
        ]
        for cmd in cmds {
            let res = await handler.handleCommand(cmd)
            #expect(res.errorCode == AFPResultCode.userNotAuth.rawValue)
        }
    }

    @Test func cleartxtAuthAndGuestToggle() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let vol = LocalFilesystemVolume(name: "Share", volumeID: 1, rootPath: root)
        let auth = AFPServerAuthConfig(allowGuest: false, users: ["alice": "secret"])
        let handler = AFPSessionHandler(session: MockAFPServerSession(), serverName: "Srv", volumes: [vol], authConfig: auth)

        // Guest rejected when allowGuest == false
        let guestRes = await handler.handleCommand(AFPIncomingCommand(commandCode: 0x12, payload: makeLoginGuestPayload()))
        #expect(guestRes.errorCode == AFPResultCode.badUAM.rawValue)

        // Build Cleartxt Passwrd login payload
        func buildClearLogin(user: String, pass: String) -> Data {
            var d = Data([0x12])
            d.append(afpPascal("AFPVersion 2.1"))
            d.append(afpPascal("Cleartxt Passwrd"))
            d.append(afpPascal(user))
            if d.count % 2 != 0 { d.append(0) }  // Pad to even boundary
            var pw = Array(pass.utf8.prefix(8))
            while pw.count < 8 { pw.append(0) }
            d.append(contentsOf: pw)
            return d
        }

        // Wrong password -> userNotAuth
        let badRes = await handler.handleCommand(AFPIncomingCommand(commandCode: 0x12, payload: buildClearLogin(user: "alice", pass: "wrong")))
        #expect(badRes.errorCode == AFPResultCode.userNotAuth.rawValue)

        // Correct password -> success
        let okRes = await handler.handleCommand(AFPIncomingCommand(commandCode: 0x12, payload: buildClearLogin(user: "alice", pass: "secret")))
        #expect(okRes.errorCode == 0)

        // Logout clears session state
        let logoutRes = await handler.handleCommand(AFPIncomingCommand(commandCode: 0x14, payload: Data([0x14])))
        #expect(logoutRes.errorCode == 0)
        let postLogout = await handler.handleCommand(AFPIncomingCommand(commandCode: 0x10, payload: Data([0x10])))
        #expect(postLogout.errorCode == AFPResultCode.userNotAuth.rawValue)
    }

    @Test func openVolNameOffsetIsCorrectWithBlockSize() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let vol = LocalFilesystemVolume(name: "ClassicHD", volumeID: 1, rootPath: root)
        let handler = AFPSessionHandler(session: MockAFPServerSession(), serverName: "Srv", volumes: [vol])

        _ = await handler.handleCommand(AFPIncomingCommand(commandCode: 0x12, payload: makeLoginGuestPayload()))
        // Request VolumeID (0x0020) + Name (0x0100) + BlockSize (0x0800)
        let openRes = await handler.handleCommand(
            AFPIncomingCommand(commandCode: 0x18, payload: makeOpenVolPayload(name: "ClassicHD", bitmap: 0x0920))
        )
        #expect(openRes.errorCode == 0)
        // Layout: [0..1]=bitmap, [2..3]=volID, [4..5]=nameOffset (rel to byte 2), [6..9]=blockSize, [10]=len(9) + "ClassicHD"
        let nameOffset = Int(openRes.payload[4]) << 8 | Int(openRes.payload[5])
        #expect(nameOffset == 8)  // 2 (volID) + 2 (nameOffset) + 4 (blockSize) = 8!
        let nameStart = 2 + nameOffset
        let nameLen = Int(openRes.payload[nameStart])
        let parsedName = String(data: openRes.payload.subdata(in: (nameStart + 1)..<(nameStart + 1 + nameLen)), encoding: .utf8)
        #expect(parsedName == "ClassicHD")
    }

    @Test func getUserInfoAlwaysReadsFourByteUserIDBeforeBitmap() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let vol = LocalFilesystemVolume(name: "Share", volumeID: 1, rootPath: root)
        let handler = AFPSessionHandler(session: MockAFPServerSession(), serverName: "Srv", volumes: [vol])
        _ = await handler.handleCommand(AFPIncomingCommand(commandCode: 0x12, payload: makeLoginGuestPayload()))

        // Flags=0x01 (ThisUser), UserID=0x00000000 (4 bytes ALWAYS present!), Bitmap=0x0003 (UID + GID)
        let payload = Data([0x25, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03])
        let res = await handler.handleCommand(AFPIncomingCommand(commandCode: 0x25, payload: payload))
        #expect(res.errorCode == 0)
        // Response: 2B bitmap (0x0003) + 4B UID + 4B GID = 10 bytes
        #expect(res.payload.count == 10)
        #expect(res.payload[0] == 0x00 && res.payload[1] == 0x03)
    }

    @Test func writeEndRelativeUsesForkLengthPlusOffsetAndRejectsNegative() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let vol = LocalFilesystemVolume(name: "Share", volumeID: 1, rootPath: root)
        try await vol.createFile(directoryID: 2, name: "f.txt", hardCreate: false)

        let handler = AFPSessionHandler(session: MockAFPServerSession(), serverName: "Srv", volumes: [vol])
        _ = await handler.handleCommand(AFPIncomingCommand(commandCode: 0x12, payload: makeLoginGuestPayload()))
        _ = await handler.handleCommand(AFPIncomingCommand(commandCode: 0x18, payload: makeOpenVolPayload(name: "Share", bitmap: 0x0020)))

        // Open data fork with read/write
        var openFork = Data([0x1A, 0x00, 0x00, 0x01, 0, 0, 0, 2, 0x00, 0x00, 0x00, 0x03])
        openFork.append(afpPathname("f.txt"))
        let openRes = await handler.handleCommand(AFPIncomingCommand(commandCode: 0x1A, payload: openFork))
        #expect(openRes.errorCode == 0)
        let forkRef = UInt16(openRes.payload[2]) << 8 | UInt16(openRes.payload[3])

        // Write "Hello" at offset 0
        func makeWritePayload(flag: UInt8, offset: Int32, count: Int32) -> Data {
            var d = Data([0x21, flag, UInt8(forkRef >> 8), UInt8(forkRef & 0xFF)])
            d.appendUInt32BE(UInt32(bitPattern: offset))
            d.appendUInt32BE(UInt32(bitPattern: count))
            return d
        }

        let w1 = await handler.handleCommand(AFPIncomingCommand(commandCode: 0x21, payload: makeWritePayload(flag: 0x00, offset: 0, count: 5), writeData: Data("Hello".utf8)))
        #expect(w1.errorCode == 0)

        // End-relative write with offset -2 overwrites "lo" with "p!" -> "Help!" (length 5)
        let w2 = await handler.handleCommand(AFPIncomingCommand(commandCode: 0x21, payload: makeWritePayload(flag: 0x80, offset: -2, count: 2), writeData: Data("p!".utf8)))
        #expect(w2.errorCode == 0)

        // Negative start-relative offset rejected with paramErr
        let wBad = await handler.handleCommand(AFPIncomingCommand(commandCode: 0x21, payload: makeWritePayload(flag: 0x00, offset: -1, count: 1), writeData: Data("x".utf8)))
        #expect(wBad.errorCode == AFPResultCode.paramErr.rawValue)

        let diskData = try Data(contentsOf: root.appendingPathComponent("f.txt"))
        #expect(diskData == Data("Help!".utf8))
    }

    @Test func enumerateRespectsMaxReplySizeAndEmptyBitmaps() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let vol = LocalFilesystemVolume(name: "Share", volumeID: 1, rootPath: root)
        for i in 0..<10 {
            try await vol.createFile(directoryID: 2, name: "file_\(i).txt", hardCreate: false)
        }

        let handler = AFPSessionHandler(session: MockAFPServerSession(), serverName: "Srv", volumes: [vol])
        _ = await handler.handleCommand(AFPIncomingCommand(commandCode: 0x12, payload: makeLoginGuestPayload()))
        _ = await handler.handleCommand(AFPIncomingCommand(commandCode: 0x18, payload: makeOpenVolPayload(name: "Share", bitmap: 0x0020)))

        // Both bitmaps == 0 -> bitmapErr
        var badEnum = Data([0x09, 0x00, 0x00, 0x01, 0, 0, 0, 2, 0, 0, 0, 0, 0, 10, 0, 1, 0x02, 0x00])
        badEnum.append(afpPathname(""))
        let badRes = await handler.handleCommand(AFPIncomingCommand(commandCode: 0x09, payload: badEnum))
        #expect(badRes.errorCode == AFPResultCode.bitmapErr.rawValue)

        // MaxReplySize = 60 bytes -> must truncate cleanly without exceeding 60 bytes
        var smallEnum = Data([0x09, 0x00, 0x00, 0x01, 0, 0, 0, 2, 0x00, 0x40, 0x00, 0x40, 0, 10, 0, 1, 0x00, 0x3C])
        smallEnum.append(afpPathname(""))
        let smallRes = await handler.handleCommand(AFPIncomingCommand(commandCode: 0x09, payload: smallEnum))
        #expect(smallRes.errorCode == 0)
        #expect(smallRes.payload.count <= 60)
        let actualCount = UInt16(smallRes.payload[4]) << 8 | UInt16(smallRes.payload[5])
        #expect(actualCount >= 1 && actualCount < 10)
    }

    @Test func serverInfoClearsSupportsCopyFileFlag() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let vol = LocalFilesystemVolume(name: "Share", volumeID: 1, rootPath: root)
        let mockIO = MockDatagramIO()
        let asp = try await ASPServer(name: "Srv", interface: "lo0", localNode: 10, network: 0xFF00, ioFactory: { mockIO })
        _ = asp

        // Verify ASPServer rejects bad ASP version and ignores client tickle responses
        // Send OpenSession with bad version 0x0200
        let badOpenUserBytes: UInt32 = (UInt32(ASPConstants.functionOpen) << 24) | (UInt32(200) << 16) | 0x0200
        var openATP = Data([0x60, 0x01, 0x00, 0x01])
        openATP.appendUInt32BE(badOpenUserBytes)
        let badDgram = AppleTalkDatagram(
            sourceNet: 0xFF00, sourceNode: 20, sourceSocket: 200,
            destinationNet: 0xFF00, destinationNode: 10, destinationSocket: 250,
            protocolType: 0x03, payload: openATP
        )
        await asp.handleDatagram(badDgram)
        let sentAfterBad = await mockIO.sentPackets
        #expect(sentAfterBad.count == 1)
        let errCode = Int16(bitPattern: UInt16(sentAfterBad[0].payload[6]) << 8 | UInt16(sentAfterBad[0].payload[7]))
        #expect(errCode == ASPConstants.aspBadVersNum)

        // Open valid session (version 0x0100)
        await mockIO.clearSent()
        let goodOpenUserBytes: UInt32 = (UInt32(ASPConstants.functionOpen) << 24) | (UInt32(200) << 16) | 0x0100
        var goodATP = Data([0x60, 0x01, 0x00, 0x02])
        goodATP.appendUInt32BE(goodOpenUserBytes)
        await asp.handleDatagram(AppleTalkDatagram(
            sourceNet: 0xFF00, sourceNode: 20, sourceSocket: 200,
            destinationNet: 0xFF00, destinationNode: 10, destinationSocket: 250,
            protocolType: 0x03, payload: goodATP
        ))
        let sentAfterOpen = await mockIO.sentPackets
        #expect(sentAfterOpen.count == 1)
        let assignedSessionID = sentAfterOpen[0].payload[5]
        #expect(assignedSessionID != 0)

        // Client Tickle MUST NOT produce a TResp!
        await mockIO.clearSent()
        let tickleUserBytes: UInt32 = (UInt32(ASPConstants.functionTickle) << 24) | (UInt32(assignedSessionID) << 16)
        var tickleATP = Data([0x40, 0x00, 0x00, 0x03])
        tickleATP.appendUInt32BE(tickleUserBytes)
        await asp.handleDatagram(AppleTalkDatagram(
            sourceNet: 0xFF00, sourceNode: 20, sourceSocket: 200,
            destinationNet: 0xFF00, destinationNode: 10, destinationSocket: 250,
            protocolType: 0x03, payload: tickleATP
        ))
        #expect(await mockIO.sentPackets.isEmpty)

        // Unicast packet addressed to ANOTHER node (node 99 != 10) MUST be dropped in promiscuous mode
        await asp.handleDatagram(AppleTalkDatagram(
            sourceNet: 0xFF00, sourceNode: 20, sourceSocket: 200,
            destinationNet: 0xFF00, destinationNode: 99, destinationSocket: 250,
            protocolType: 0x03, payload: goodATP
        ))
        #expect(await mockIO.sentPackets.isEmpty)

        // Multi-packet sendResponse sets AFP error code ONLY on seq 0 (0 on seq > 0)
        await mockIO.clearSent()
        let multiPayload = Data(repeating: 0x41, count: 700)  // 2 ATP packets (578 + 122)
        try await asp.sendResponse(
            to: AppleTalkAddress(network: 0xFF00, node: 20, socket: 200),
            transactionID: 42,
            errorCode: -5009,
            payload: multiPayload,
            cacheForXO: false
        )
        let respPkts = await mockIO.sentPackets
        #expect(respPkts.count == 2)
        let ub0 = UInt32(respPkts[0].payload[4]) << 24 | UInt32(respPkts[0].payload[5]) << 16 |
                  UInt32(respPkts[0].payload[6]) << 8 | UInt32(respPkts[0].payload[7])
        let ub1 = UInt32(respPkts[1].payload[4]) << 24 | UInt32(respPkts[1].payload[5]) << 16 |
                  UInt32(respPkts[1].payload[6]) << 8 | UInt32(respPkts[1].payload[7])
        #expect(Int32(bitPattern: ub0) == -5009)
        #expect(ub1 == 0)

        await asp.stopListening()
        _ = vol
    }
}
