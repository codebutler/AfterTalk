// AFPClientAndFramingTests.swift
// AfterTalk Tests
//
// Tests for AFPClient (using mock AFPTransport), DSIFramer safety, and ATPResponseAssembler bounds

import AppleTalkCore
import Utilities
import Testing
import Foundation
@testable import AFPProtocol

/// Scriptable mock transport for testing AFPClient protocol behavior without a live network
actor MockAFPTransport: AFPTransport {
    private(set) var connectCount = 0
    private(set) var disconnectCount = 0
    private(set) var openSessionCount = 0
    private(set) var sentCommands: [Data] = []
    private(set) var sentWrites: [(command: Data, data: Data)] = []

    var statusResponse: Data
    var commandHandler: (@Sendable (Data) throws -> Data)?
    var writeHandler: (@Sendable (Data, Data) throws -> Data)?

    init(statusResponse: Data = MockAFPTransport.defaultServerInfoPayload()) {
        self.statusResponse = statusResponse
    }

    func connect() async throws {
        connectCount += 1
    }

    func disconnect() async {
        disconnectCount += 1
    }

    func getServerStatus() async throws -> Data {
        statusResponse
    }

    func openSession() async throws {
        openSessionCount += 1
    }

    func sendAFPCommand(_ commandData: Data) async throws -> Data {
        sentCommands.append(commandData)
        if let handler = commandHandler {
            return try handler(commandData)
        }
        return Data()
    }

    func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        sentWrites.append((commandData, writeData))
        if let handler = writeHandler {
            return try handler(commandData, writeData)
        }
        return Data([0x00, 0x00, 0x00, UInt8(truncatingIfNeeded: writeData.count)])
    }

    func setCommandHandler(_ handler: @escaping @Sendable (Data) throws -> Data) {
        self.commandHandler = handler
    }

    func setWriteHandler(_ handler: @escaping @Sendable (Data, Data) throws -> Data) {
        self.writeHandler = handler
    }

    /// Build a minimal valid FPGetSrvrInfo response advertising AFP2.2 and both Cleartxt + 2-Way Randnum
    static func defaultServerInfoPayload(
        versions: [String] = ["AFP2.2"],
        uams: [String] = ["Cleartxt Passwrd", "2-Way Randnum exchange"]
    ) -> Data {
        let serverName = "TestMac"
        var body = Data()
        let headerSize = 10 + 1 + serverName.utf8.count
        let machineOffset = headerSize

        var machineBuf = Data()
        machineBuf.append(UInt8("Mac".utf8.count))
        machineBuf.append(contentsOf: "Mac".utf8)

        let versionsOffset = machineOffset + machineBuf.count
        var versionsBuf = Data()
        versionsBuf.append(UInt8(versions.count))
        for v in versions {
            versionsBuf.append(UInt8(v.utf8.count))
            versionsBuf.append(contentsOf: v.utf8)
        }

        let uamsOffset = versionsOffset + versionsBuf.count
        var uamsBuf = Data()
        uamsBuf.append(UInt8(uams.count))
        for u in uams {
            uamsBuf.append(UInt8(u.utf8.count))
            uamsBuf.append(contentsOf: u.utf8)
        }

        func appendUInt16(_ val: UInt16) {
            body.append(UInt8((val >> 8) & 0xFF))
            body.append(UInt8(val & 0xFF))
        }

        appendUInt16(UInt16(machineOffset))
        appendUInt16(UInt16(versionsOffset))
        appendUInt16(UInt16(uamsOffset))
        appendUInt16(0)       // no icon
        appendUInt16(0x0001)  // flags
        body.append(UInt8(serverName.utf8.count))
        body.append(contentsOf: serverName.utf8)
        body.append(machineBuf)
        body.append(versionsBuf)
        body.append(uamsBuf)
        return body
    }
}

@Suite("AFPClient & Framing Regression Tests")
struct AFPClientAndFramingTests {

    @Test("DSIFramer rejects invalid flags byte")
    func dsiFramerRejectsInvalidFlags() {
        var framer = DSIFramer()
        let packet = Data([
            0x02,       // Invalid flags (must be 0x00 or 0x01)
            0x02,       // DSICommand
            0x00, 0x01, // Request ID
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00
        ])

        #expect(throws: DSIFramer.FramingError.invalidHeader) {
            _ = try framer.feed(packet)
        }
    }

    @Test("DSIFramer rejects payload exceeding maximum size")
    func dsiFramerRejectsOversizedPayload() {
        var framer = DSIFramer()
        let packet = Data([
            0x01,       // Reply
            0x02,       // DSICommand
            0x00, 0x01, // Request ID
            0x00, 0x00, 0x00, 0x00,
            0x02, 0x00, 0x00, 0x00, // 32 MiB > 16 MiB cap
            0x00, 0x00, 0x00, 0x00
        ])

        #expect(throws: DSIFramer.FramingError.payloadTooLarge(0x0200_0000)) {
            _ = try framer.feed(packet)
        }
    }

    @Test("ATPResponseAssembler drops sequence numbers >= 8")
    func atpAssemblerDropsOutOfRangeSeq() {
        var assembler = ATPResponseAssembler()
        let assembled = assembler.addPacket(sequence: 8, data: Data([1, 2, 3]), isEOM: true)
        #expect(assembled == nil)
        #expect(!assembler.isComplete)
    }

    @Test("AFPClient moveAndRename encodes FPMoveAndRename (0x17) command")
    func clientMoveAndRenameEncodesCommand() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        try await client.connect()

        try await client.moveAndRename(
            volumeID: 1,
            sourceDirectoryID: 2,
            destDirectoryID: 10,
            sourcePath: "Old.txt",
            destPath: "",
            newName: "New.txt"
        )

        let commands = await transport.sentCommands
        #expect(commands.count == 1)
        #expect(commands[0].first == AFPCommand.moveAndRename.rawValue)
    }

    @Test("AFPClient setForkParams automatically uses resourceForkLen bitmap for resource forks")
    func clientSetForkParamsAutoDetectsResourceFork() async throws {
        let transport = MockAFPTransport()
        await transport.setCommandHandler { cmd in
            guard let opcode = cmd.first else { return Data() }
            if opcode == AFPCommand.openFork.rawValue {
                // bitmap(2) = 0x0400, forkRefNum(2) = 42, rsrcForkLen(4) = 128
                return Data([0x04, 0x00, 0x00, 0x2A, 0x00, 0x00, 0x00, 0x80])
            }
            return Data()
        }

        let client = AFPClient(transport: transport)
        try await client.connect()

        let forkRefNum = try await client.openFork(
            volumeID: 1,
            directoryID: 2,
            path: "IconFile",
            resourceFork: true,
            accessMode: .readWrite
        )
        #expect(forkRefNum == 42)

        try await client.setForkParams(forkRefNum, length: 0)

        let commands = await transport.sentCommands
        #expect(commands.count == 2)
        let setForkCmd = commands[1]
        // FPSetForkParms layout: cmd(1), pad(1), forkRefNum(2), bitmap(2), forkLen(4)
        #expect(setForkCmd[0] == AFPCommand.setForkParams.rawValue)
        let bitmap = UInt16(setForkCmd[4]) << 8 | UInt16(setForkCmd[5])
        #expect(bitmap == 0x0400) // Resource fork length bit (not 0x0200 data fork bit)
    }

    @Test("AFPClient enumerate rejects malformed entryLength < 2 with protocolError")
    func clientEnumerateHandlesMalformedEntryLength() async throws {
        let transport = MockAFPTransport()
        await transport.setCommandHandler { _ in
            // fileBitmap(2)=0, dirBitmap(2)=0, reqCount(2)=1, entryLen(1)=0 (malformed!)
            return Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00])
        }

        let client = AFPClient(transport: transport)
        try await client.connect()

        await #expect(throws: AFPError.self) {
            _ = try await client.enumerate(volumeID: 1, directoryID: 2)
        }
    }

    @Test("AFPBinaryDecoder parseOpenVolume respects bit order (name bit 8 before blockSize bit 11)")
    func parseOpenVolumeStrictBitOrder() throws {
        // Bitmap: volID (0x0020) | name (0x0100) | blockSize (0x0800) = 0x0920
        let bitmap: VolumeBitmap = [.volumeID, .name, .blockSize]
        var data = Data()
        data.append(contentsOf: [0x09, 0x20])  // Bitmap
        data.append(contentsOf: [0x00, 0x03])  // Volume ID = 3
        // Offset to volume name from start of reply parameters (after 2-byte bitmap):
        // volID(2) + nameOffset(2) + blockSize(4) = 8 bytes
        data.append(contentsOf: [0x00, 0x08])  // Name offset
        data.append(contentsOf: [0x00, 0x00, 0x10, 0x00])  // Block size = 4096
        // Pascal string "Disk" at offset 8
        data.append(0x04)
        data.append(contentsOf: "Disk".utf8)

        let vol = try AFPBinaryDecoder.parseOpenVolume(data, bitmap: bitmap)
        #expect(vol.volumeID == 3)
        #expect(vol.name == "Disk")
        #expect(vol.blockSize == 4096)
    }

    @Test("AFPClient setAttributes sends FPSetFileParms (30) with Set/Clear bit 15 for files")
    func clientSetFileAttributesWireFormat() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        try await client.connect()

        let lockBits: AFPFileInfo.FileAttributes = [.writeInhibit, .renameInhibit, .deleteInhibit]
        try await client.setAttributes(
            volumeID: 1,
            directoryID: 2,
            path: "Note", // 4 bytes (even): cmd(1)+pad(1)+vol(2)+dir(4)+bitmap(2)+pathType(1)+len(1)+"Note"(4) = 16 (even)
            isDirectory: false,
            attributes: lockBits,
            set: true
        )
        try await client.setAttributes(
            volumeID: 1,
            directoryID: 2,
            path: "Note",
            isDirectory: false,
            attributes: lockBits,
            set: false
        )

        let commands = await transport.sentCommands
        #expect(commands.count == 2)

        // Lock (set: true -> 0x8000 | 0x01A0 = 0x81A0)
        let lockCmd = commands[0]
        #expect(lockCmd.count == 18)
        #expect(lockCmd[0] == AFPCommand.setFileParams.rawValue)
        #expect(UInt16(lockCmd[8]) << 8 | UInt16(lockCmd[9]) == 0x0001)
        #expect(UInt16(lockCmd[16]) << 8 | UInt16(lockCmd[17]) == 0x81A0)

        // Unlock (set: false -> 0x01A0)
        let unlockCmd = commands[1]
        #expect(unlockCmd.count == 18)
        #expect(unlockCmd[0] == AFPCommand.setFileParams.rawValue)
        #expect(UInt16(unlockCmd[16]) << 8 | UInt16(unlockCmd[17]) == 0x01A0)
    }

    @Test("AFPClient setAttributes sends FPSetDirParms (29) with even-boundary padding for odd-length dir names")
    func clientSetDirAttributesWireFormat() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)
        try await client.connect()

        try await client.setAttributes(
            volumeID: 1,
            directoryID: 2,
            path: "Dir", // 3 bytes (odd): 12 + 3 = 15 -> padded with 1 zero byte to 16
            isDirectory: true,
            attributes: .invisible,
            set: true
        )

        let commands = await transport.sentCommands
        #expect(commands.count == 1)
        let cmd = commands[0]
        #expect(cmd.count == 18)
        #expect(cmd[0] == AFPCommand.setDirParams.rawValue)
        #expect(UInt16(cmd[8]) << 8 | UInt16(cmd[9]) == 0x0001)
        #expect(cmd[15] == 0x00) // even-boundary pad byte
        #expect(UInt16(cmd[16]) << 8 | UInt16(cmd[17]) == 0x8001)
    }
}

@Suite("FPWriteExt replies")
struct WriteExtReplyTests {
    /// LastWritten is a signed 64-bit offset that the server chooses.
    @Test("An impossible LastWritten is an error", arguments: [Int64.min, -1, 0, 100, 105, Int64.max])
    func impossibleLastWritten(lastWritten: Int64) async throws {
        let transport = MockAFPTransport(statusResponse: MockAFPTransport.defaultServerInfoPayload(versions: ["AFP3.1"]))
        await transport.setWriteHandler { _, _ in
            withUnsafeBytes(of: lastWritten.bigEndian) { Data($0) }
        }
        let client = AFPClient(transport: transport)
        try await client.connect()
        await #expect(throws: AFPError.self) {
            _ = try await client.writeExt(forkRefNum: 1, offset: 100, data: Data([1, 2, 3, 4]))
        }
    }
}

@Suite("Folder listings without an end")
struct EndlessListingTests {
    @Test("The names of the items count too")
    func longNames() async throws {
        let transport = MockAFPTransport(statusResponse: MockAFPTransport.defaultServerInfoPayload(versions: ["AFP3.1"]))
        // Each reply has 250 files with UTF-8 names of 60,000 bytes: just under the 16 MB limit of one frame.
        let name = Data(repeating: 0x61, count: 60_000)
        let length = { (value: Int) in Data([UInt8(value >> 8), UInt8(value & 255)]) }
        let entry = Data([0, 0, 0, 6, 0, 0, 0, 0, 0, 0, 0, 0]) + length(name.count) + name
        var reply = Data([0x20, 0, 0x20, 0, 0, 250])
        for _ in 0..<250 { reply += length(entry.count + 2) + entry }
        let sent = reply
        await transport.setCommandHandler { _ in sent }
        let client = AFPClient(transport: transport)
        try await client.connect()
        await #expect(throws: AFPTreeLimit.Exceeded.self) {
            _ = try await client.enumerate(volumeID: 1, directoryID: 2)
        }
    }
}

/// A server that gets newer software while the client waits for a listing: the client logs in again meanwhile.
private actor UpgradingTransport: AFPTransport {
    private var version = "AFP2.2"
    private var nextVersion = ""
    private var whileListing: (@Sendable () async throws -> Void)?

    func upgradeWhileListing(to version: String, then reconnect: @escaping @Sendable () async throws -> Void) {
        whileListing = reconnect
        nextVersion = version
    }

    func connect() async throws {}
    func disconnect() async {}
    func openSession() async throws {}
    func getServerStatus() async throws -> Data {
        MockAFPTransport.defaultServerInfoPayload(versions: [version])
    }
    func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data { Data() }

    func sendAFPCommand(_ commandData: Data) async throws -> Data {
        guard let reconnect = whileListing else {
            throw AFPError.afpError(code: AFPResultCode.objectNotFound.rawValue)
        }
        whileListing = nil
        version = nextVersion
        try await reconnect()
        // FPEnumerate (Inside AppleTalk, p. 13-73): only long names are asked for in the bitmaps, one file named "File".
        var reply = Data(FileBitmap.longName.rawValue.bigEndianBytes)
        reply.append(contentsOf: [0, 0, 0, 1])
        reply.append(contentsOf: [9, 0, 0, 2, 4] + Array("File".utf8))
        return reply
    }
}

@Suite("Folder listings during a reconnect")
struct ReconnectDuringListingTests {
    @Test("A reply is read in the format that was asked for, whatever the new connection speaks")
    func formatOfTheRequest() async throws {
        let transport = UpgradingTransport()
        let client = AFPClient(transport: transport)
        try await client.connect()
        await transport.upgradeWhileListing(to: "AFP3.1") { try await client.connect() }
        let files = try await client.enumerate(volumeID: 1, directoryID: 2)
        #expect(files.map(\.name) == ["File"])
    }
}
