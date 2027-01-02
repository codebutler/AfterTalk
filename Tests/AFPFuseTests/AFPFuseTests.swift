// AFPFuseTests.swift
// AFPFuseTests
//
// End-to-end FUSE 3 wire-protocol and filesystem tests running real FUSE 7.31
// kernel frames through AFPFuseFileSystem -> AFPClient -> AFPSessionHandler -> LocalAFPVolume.
// Runs headlessly on both macOS and Linux with zero libfuse3 or root requirements.

import Foundation
import Dispatch
#if os(Linux)
import Glibc

@_silgen_name("setxattr")
private func linuxSetXattr(
    _ path: UnsafePointer<CChar>,
    _ name: UnsafePointer<CChar>,
    _ value: UnsafeRawPointer?,
    _ size: Int,
    _ flags: Int32
) -> Int32

@_silgen_name("getxattr")
private func linuxGetXattr(
    _ path: UnsafePointer<CChar>,
    _ name: UnsafePointer<CChar>,
    _ value: UnsafeMutableRawPointer?,
    _ size: Int
) -> Int
#endif
import Testing
@testable import AFPFuse
import AFPProtocol
@testable import AFPServer
import AppleTalkCore
import ClassicMacFormats

// MARK: - In-Process AFPClient <-> AFPSessionHandler Loopback Harness

private actor InProcessServerSession: AFPServerSession {
    nonisolated let sessionID: UInt8 = 1
    nonisolated let clientDescription: String = "in-process-fuse-test"
    nonisolated let workstationAddress: AppleTalkAddress? = nil

    private var queue: [AFPIncomingCommand] = []
    private var responses: [AFPServerResponse] = []

    func enqueue(_ command: AFPIncomingCommand) {
        queue.append(command)
    }

    func popResponse() -> AFPServerResponse? {
        responses.isEmpty ? nil : responses.removeFirst()
    }

    func receiveCommand() async throws -> AFPIncomingCommand {
        guard !queue.isEmpty else { throw CancellationError() }
        return queue.removeFirst()
    }

    func sendResponse(_ response: AFPServerResponse) async throws {
        responses.append(response)
    }

    func requestWriteData(bufferSize: Int) async throws -> Data { Data() }
    func sendAttention(_ flags: UInt16) async throws {}
    func beginDrain(reply: Int32) async {}
    func close() async {}
}

private actor InProcessAFPTransport: AFPTransport {
    private let session: InProcessServerSession
    private let handler: AFPSessionHandler
    private let serverName: String
    private let version: String
    /// The AFP commands that arrived.
    private(set) var log: [UInt8] = []
    /// Most bytes one FPWrite stores, as on a server with a small ASP quantum.
    private var writeLimit = Int.max

    func setWriteLimit(_ limit: Int) { writeLimit = limit }

    /// Which of the coming uses of an AFP command the server refuses, counted from 1.
    private var failures: [UInt8: Set<Int>] = [:]
    private var uses: [UInt8: Int] = [:]
    var failuresLeft: Int { failures.values.reduce(0) { $0 + $1.count } }

    func fail(_ command: UInt8, occurrences: Set<Int>) {
        failures[command] = occurrences
        uses[command] = 0
    }

    init(volume: any AFPServerVolume, serverName: String = "FuseTestMac", version: String = "AFPVersion 2.1") {
        self.version = version
        let session = InProcessServerSession()
        self.session = session
        self.serverName = serverName
        let config = AFPServerConfig(
            serverName: serverName, interface: "", localNode: 0, supportedVersions: [version],
            volumeAccess: [volume.volumeID: AFPVolumeAccess(guestReadOnly: false)]
        )
        self.handler = AFPSessionHandler(
            session: session, id: 0, config: config,
            shared: AFPServerSharedState(users: [], volumes: [volume], volumeAccess: config.volumeAccess)
        )
    }

    func connect() async throws {}
    func disconnect() async {
        await handler.close()
    }

    func getServerStatus() async throws -> Data {
        let headerSize = 10
        let nameBytes = Data(serverName.utf8.prefix(31))
        let namePascal = Data([UInt8(nameBytes.count)]) + nameBytes
        let machineBytes = Data("Macintosh".utf8)
        let machinePascal = Data([UInt8(machineBytes.count)]) + machineBytes
        let verBytes = Data(version.utf8)
        let versionsData = Data([1, UInt8(verBytes.count)]) + verBytes
        let uamBytes = Data("No User Authent".utf8)
        let uamData = Data([1, UInt8(uamBytes.count)]) + uamBytes

        let machineOff = UInt16(headerSize + namePascal.count)
        let versionsOff = machineOff + UInt16(machinePascal.count)
        let uamOff = versionsOff + UInt16(versionsData.count)

        var out = Data()
        for v: UInt16 in [machineOff, versionsOff, uamOff, 0, 0] {
            out.append(UInt8(v >> 8))
            out.append(UInt8(v & 0xFF))
        }
        out.append(namePascal)
        out.append(machinePascal)
        out.append(versionsData)
        out.append(uamData)
        return out
    }

    func openSession() async throws {}

    func sendAFPCommand(_ commandData: Data) async throws -> Data {
        try await execute(commandData: commandData, writeData: nil)
    }

    func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        guard writeData.count > writeLimit, commandData.count >= 12 else {
            return try await execute(commandData: commandData, writeData: writeData)
        }
        // FPWrite: command, flag, fork (2), offset (4), ReqCount (4). The reply holds the
        // offset after the last byte written (Inside AppleTalk, 2nd Ed., page 13-93).
        var short = Data(commandData)
        short.replaceSubrange(8..<12, with: withUnsafeBytes(of: UInt32(writeLimit).bigEndian) { Data($0) })
        return try await execute(commandData: short, writeData: Data(writeData.prefix(writeLimit)))
    }

    private func execute(commandData: Data, writeData: Data?) async throws -> Data {
        guard let code = commandData.first else {
            throw AFPError.protocolError("Empty AFP command")
        }
        log.append(code)
        if failures[code] != nil {
            uses[code, default: 0] += 1
            if failures[code]?.remove(uses[code] ?? 0) != nil {
                throw AFPError.afpError(code: AFPResultCode.accessDenied.rawValue)
            }
        }
        await session.enqueue(AFPIncomingCommand(commandCode: code, payload: commandData, writeData: writeData))
        await handler.runPending()
        guard let resp = await session.popResponse() else {
            throw AFPError.protocolError("No AFP response produced")
        }
        if resp.errorCode != 0 {
            throw AFPError.afpError(code: resp.errorCode, payload: resp.payload)
        }
        return resp.payload
    }
}

private struct TestFuseRig {
    let transport: InProcessAFPTransport
    let tempDir: URL
    let client: AFPClient
    let fs: AFPFuseFileSystem
    let volumeID: UInt16

    static func create(
        readOnly: Bool = false, version: String = "AFPVersion 2.1", maxCachedItems: Int = 10_000
    ) async throws -> TestFuseRig {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("afpfuse-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let volume = LocalFilesystemVolume(name: "Macintosh HD", volumeID: 1, rootPath: dir, readOnly: readOnly)
        let transport = InProcessAFPTransport(volume: volume, version: version)
        let client = AFPClient(transport: transport)
        if readOnly {
            await client.setReadOnly(true)
        }
        try await client.connect()
        try await client.loginGuest()
        let volID = try await client.openVolume(name: "Macintosh HD")
        let fs = AFPFuseFileSystem(
            client: client,
            config: AFPFuseConfiguration(
                volumeID: volID, volumeName: "Macintosh HD", readOnly: readOnly, uid: 1000, gid: 1000,
                maxCachedItems: maxCachedItems)
        )
        return TestFuseRig(transport: transport, tempDir: dir, client: client, fs: fs, volumeID: volID)
    }

    func tearDown() async {
        await fs.closeAllOpenForks()
        try? await client.closeVolume(volumeID)
        await client.disconnect()
        try? FileManager.default.removeItem(at: tempDir)
    }
}

// MARK: - Request Frame Builders

private func makeRequest(opcode: FuseOpcode, unique: UInt64 = 1, nodeid: UInt64 = FuseProtocolConstants.rootNodeID, payload: Data = Data()) -> Data {
    FuseInHeader(len: UInt32(FuseInHeader.size + payload.count), opcode: opcode.rawValue, unique: unique, nodeid: nodeid)
        .encode(payload: payload)
}

private func cStringPayload(_ strings: String...) -> Data {
    var d = Data()
    for s in strings {
        d.append(contentsOf: s.utf8)
        d.append(0)
    }
    return d
}

private func decodeReply(_ raw: Data?) throws -> (header: FuseOutHeader, body: Data) {
    let data = try #require(raw)
    let hdr = try #require(FuseOutHeader.decode(from: data))
    #expect(Int(hdr.len) == data.count)
    let body = data.count > FuseOutHeader.size ? Data(data[FuseOutHeader.size...]) : Data()
    return (hdr, body)
}

// MARK: - Protocol & Utility Unit Tests

@Suite("AFPFuse Wire Protocol & Utilities")
struct FuseProtocolTests {
    @Test("FUSE ABI struct encoded sizes match Linux uapi/linux/fuse.h")
    func wireStructSizes() {
        #expect(FuseInHeader.size == 40)
        #expect(FuseOutHeader.size == 16)
        #expect(FuseInitOut().encode().count == 64)
        let attr = FuseAttr(ino: 1, size: 0, blocks: 0, atime: 0, mtime: 0, ctime: 0, mode: 0o100644, nlink: 1, uid: 0, gid: 0)
        #expect(attr.encode().count == 88)
        #expect(FuseAttrOut(attr: attr).encode().count == 104)
        #expect(FuseEntryOut(nodeid: 1, attr: attr).encode().count == 128)
        #expect(FuseOpenOut(fh: 1).encode().count == 16)
        #expect(FuseWriteOut(size: 12).encode().count == 8)
        #expect(FuseStatfsOut(blocks: 100, bfree: 50, bavail: 50).encode().count == 80)
    }

    @Test("FuseDirentEncoder aligns entries to 8-byte boundaries")
    func direntAlignment() {
        var buf = Data()
        FuseDirentEncoder.appendDirent(to: &buf, ino: 1, off: 1, type: FuseProtocolConstants.dtDir, name: ".")
        #expect(buf.count == 32) // 24 + 1 -> padded to 32
        FuseDirentEncoder.appendDirent(to: &buf, ino: 2, off: 2, type: FuseProtocolConstants.dtReg, name: "ReadMe.txt")
        #expect(buf.count == 32 + 40) // 24 + 10 = 34 -> padded to 40
    }

    @Test("FuseMountSession.parseProcMounts filters fuse.aftertalk and decodes single-pass octal escapes")
    func parseProcMounts() {
        let sample = """
        /dev/sda1 / ext4 rw,relatime 0 0
        aft://192.168.1.10/Macintosh\\040HD /home/eric/AfterTalk/Macintosh\\040HD fuse.aftertalk rw,nosuid,nodev,relatime 0 0
        aft://65280.226.251/Archive /mnt/archive fuse.aftertalk ro,nosuid 0 0
        aft://10.0.0.1/Tab\\011LF\\012CR\\015Hash\\043Lit\\134040 /mnt/edge\\134case\\040dir fuse.aftertalk rw 0 0
        gvfsd-fuse /run/user/1000/gvfs fuse.gvfsd-fuse rw 0 0
        """
        let mounts = FuseMountSession.parseProcMounts(sample)
        #expect(mounts.count == 3)
        #expect(mounts[0].source == "aft://192.168.1.10/Macintosh HD")
        #expect(mounts[0].mountPoint == "/home/eric/AfterTalk/Macintosh HD")
        #expect(mounts[0].isReadOnly == false)
        #expect(mounts[1].source == "aft://65280.226.251/Archive")
        #expect(mounts[1].mountPoint == "/mnt/archive")
        #expect(mounts[1].isReadOnly == true)
        // Verify single-pass octal decoding: \134040 -> literal "\040" (not space), plus \011, \012, \015, \043
        #expect(mounts[2].source == "aft://10.0.0.1/Tab\tLF\nCR\rHash#Lit\\040")
        #expect(mounts[2].mountPoint == "/mnt/edge\\case dir")
    }

    @Test("AFPFuseItemCache maps FUSE root 1 <-> AFP root 2 and finds an item by each name that led to it")
    func itemCacheMapping() {
        var cache = AFPFuseItemCache()
        #expect(AFPFuseItemCache.afpDirectoryID(forFuseNodeID: 1) == 2)
        #expect(AFPFuseItemCache.afpDirectoryID(forFuseNodeID: 42) == 42)

        let root = AFPFuseItem.root(name: "Macintosh HD")
        #expect(root.fuseNodeID == 1)
        cache.upsert(root)

        let fileInfo = AFPFileInfo(nodeID: 17, parentDirectoryID: 2, isDirectory: false, name: "SimpleText")
        cache.upsert(AFPFuseItem(from: fileInfo), lookedUpAs: "simpletext")

        #expect(cache.get(fuseNodeID: 17)?.name == "SimpleText")
        #expect(cache.get(parentAFPDirID: 2, name: "SimpleText")?.afpNodeID == 17)
        #expect(cache.get(parentAFPDirID: 2, name: "simpletext")?.afpNodeID == 17)

        cache.remove(fuseNodeID: 17)
        #expect(cache.get(fuseNodeID: 17) == nil)
        #expect(cache.get(parentAFPDirID: 2, name: "SimpleText") == nil)
        #expect(cache.get(parentAFPDirID: 2, name: "simpletext") == nil)
    }
}

extension FuseProtocolTests {
    @Test("A node that the kernel holds stays in the cache until FORGET")
    func forgetReleasesNodes() {
        func item(_ id: UInt32) -> AFPFuseItem {
            AFPFuseItem(from: AFPFileInfo(nodeID: id, parentDirectoryID: 2, isDirectory: false, name: "f\(id)"))
        }
        var cache = AFPFuseItemCache()
        cache.upsert(item(17))
        cache.addKernelLookup(17)
        cache.addKernelLookup(17)
        let many = UInt32(AFPFuseItemCache.defaultMaxEntries)
        for id in 100..<(100 + many * 2) { cache.upsert(item(id)) }
        #expect(cache.get(fuseNodeID: 17) != nil)
        cache.forgetKernelLookups(17, count: 1)
        for id in 100_000..<(100_000 + many * 2) { cache.upsert(item(id)) }
        #expect(cache.get(fuseNodeID: 17) != nil)
        cache.forgetKernelLookups(17, count: 1)
        for id in 200_000..<(200_000 + many * 2) { cache.upsert(item(id)) }
        #expect(cache.get(fuseNodeID: 17) == nil)
        #expect(cache.count <= AFPFuseItemCache.defaultMaxEntries + 1)
    }

    #if os(Linux)
    @Test("With allow_other the kernel checks the mode bits")
    func allowOtherOptions() {
        #expect(FuseMountSession.accessOptions(readOnly: false, allowOther: false).isEmpty)
        #expect(FuseMountSession.accessOptions(readOnly: true, allowOther: true) == ["ro", "allow_other", "default_permissions"])
    }
    #endif
}

// MARK: - End-to-End FUSE-over-AFPServer Tests

@Suite("AFPFuse End-to-End Filesystem Tests")
struct AFPFuseEndToEndTests {
    @Test("INIT negotiation, STATFS, and root GETATTR")
    func initStatfsAndRootGetattr() async throws {
        let rig = try await TestFuseRig.create()
        defer { Task { await rig.tearDown() } }

        // FUSE_INIT
        var initPayload = Data()
        initPayload.appendLE32(7)
        initPayload.appendLE32(38)
        initPayload.appendLE32(131_072)
        initPayload.appendLE32(FuseProtocolConstants.initAsyncRead | FuseProtocolConstants.initDoReaddirplus | FuseProtocolConstants.initBigWrites)

        let (initHdr, initBody) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .`init`, unique: 10, payload: initPayload)))
        #expect(initHdr.error == 0)
        #expect(initHdr.unique == 10)
        #expect(initBody.count == FuseInitOut.size)
        #expect(initBody.readLE32(at: 0) == 7)
        #expect(initBody.readLE32(at: 4) == FuseProtocolConstants.kernelMinorVersion)

        // FUSE_GETATTR on root (ino = 1)
        let (attrHdr, attrBody) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .getattr, unique: 11, nodeid: 1)))
        #expect(attrHdr.error == 0)
        let rootAttr = try #require(FuseAttr.decode(from: attrBody, at: 16))
        #expect(rootAttr.ino == 1)
        #expect((rootAttr.mode & FuseProtocolConstants.sIfDir) == FuseProtocolConstants.sIfDir)
        #expect(rootAttr.uid == 1000)
        #expect(rootAttr.gid == 1000)

        // FUSE_STATFS
        let (statHdr, statBody) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .statfs, unique: 12, nodeid: 1)))
        #expect(statHdr.error == 0)
        #expect(statBody.count == FuseStatfsOut.size)
        #expect(statBody.readLE32(at: 44) == 31) // Classic Mac 31-char namelen

        // FUSE_FORGET returns nil (no reply)
        var forgetPayload = Data()
        forgetPayload.appendLE64(1)
        let forgetReply = await rig.fs.handleRequest(makeRequest(opcode: .forget, unique: 13, nodeid: 99, payload: forgetPayload))
        #expect(forgetReply == nil)
    }

    @Test("CREATE, WRITE, FLUSH, READ, SETATTR truncate, and OPENDIR/READDIR/READDIRPLUS")
    func fileLifecycleAndReaddir() async throws {
        let rig = try await TestFuseRig.create()
        defer { Task { await rig.tearDown() } }

        // CREATE "Notes.txt"
        var createPayload = Data()
        createPayload.appendLE32(FuseProtocolConstants.oRdWr)
        createPayload.appendLE32(0o100644)
        createPayload.appendLE32(0o022)
        createPayload.appendLE32(0)
        createPayload.append(cStringPayload("Notes.txt"))

        let (createHdr, createBody) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .create, unique: 20, nodeid: 1, payload: createPayload)))
        #expect(createHdr.error == 0)
        #expect(createBody.count == FuseEntryOut.size + FuseOpenOut.size)
        let fileNodeID = createBody.readLE64(at: 0)
        let createFH = createBody.readLE64(at: FuseEntryOut.size)
        #expect(fileNodeID >= 3)

        // WRITE "Hello Classic Mac!"
        let content = Data("Hello Classic Mac!".utf8)
        var writePayload = Data()
        writePayload.appendLE64(createFH)
        writePayload.appendLE64(0)
        writePayload.appendLE32(UInt32(content.count))
        writePayload.appendLE32(0)
        writePayload.appendLE64(0)
        writePayload.appendLE32(0)
        writePayload.appendLE32(0)
        writePayload.append(content)

        let (writeHdr, writeBody) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .write, unique: 21, nodeid: fileNodeID, payload: writePayload)))
        #expect(writeHdr.error == 0)
        #expect(writeBody.readLE32(at: 0) == UInt32(content.count))

        // FLUSH + RELEASE
        var flushPayload = Data(count: FuseFlushIn.size)
        flushPayload.replaceSubrange(0..<8, with: withUnsafeBytes(of: createFH.littleEndian) { Data($0) })
        let (flushHdr, _) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .flush, unique: 22, nodeid: fileNodeID, payload: flushPayload)))
        #expect(flushHdr.error == 0)

        let (relHdr, _) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .release, unique: 23, nodeid: fileNodeID, payload: flushPayload)))
        #expect(relHdr.error == 0)

        // OPEN (read-only) + READ
        var openPayload = Data()
        openPayload.appendLE32(FuseProtocolConstants.oRdOnly)
        openPayload.appendLE32(0)
        let (openHdr, openBody) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .open, unique: 24, nodeid: fileNodeID, payload: openPayload)))
        #expect(openHdr.error == 0)
        let readFH = openBody.readLE64(at: 0)

        var readPayload = Data()
        readPayload.appendLE64(readFH)
        readPayload.appendLE64(0)
        readPayload.appendLE32(4096)
        readPayload.appendLE32(0)
        readPayload.appendLE64(0)
        readPayload.appendLE32(0)
        readPayload.appendLE32(0)

        let (readHdr, readBody) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .read, unique: 25, nodeid: fileNodeID, payload: readPayload)))
        #expect(readHdr.error == 0)
        #expect(readBody == content)

        // Close read handle
        var relRead = Data(count: FuseReleaseIn.size)
        relRead.replaceSubrange(0..<8, with: withUnsafeBytes(of: readFH.littleEndian) { Data($0) })
        _ = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .release, unique: 26, nodeid: fileNodeID, payload: relRead)))

        // SETATTR truncate to 5 bytes ("Hello")
        var setattrPayload = Data(count: FuseSetattrIn.size)
        setattrPayload.replaceSubrange(0..<4, with: withUnsafeBytes(of: FuseProtocolConstants.fattrSize.littleEndian) { Data($0) })
        setattrPayload.replaceSubrange(16..<24, with: withUnsafeBytes(of: UInt64(5).littleEndian) { Data($0) })
        let (setHdr, setBody) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .setattr, unique: 27, nodeid: fileNodeID, payload: setattrPayload)))
        #expect(setHdr.error == 0)
        let truncAttr = try #require(FuseAttr.decode(from: setBody, at: 16))
        #expect(truncAttr.size == 5)

        // OPENDIR + READDIR on root
        let (odHdr, odBody) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .opendir, unique: 28, nodeid: 1)))
        #expect(odHdr.error == 0)
        let dirFH = odBody.readLE64(at: 0)

        var readdirPayload = Data()
        readdirPayload.appendLE64(dirFH)
        readdirPayload.appendLE64(0)
        readdirPayload.appendLE32(4096)
        readdirPayload.appendLE32(0)
        readdirPayload.appendLE64(0)
        readdirPayload.appendLE32(0)
        readdirPayload.appendLE32(0)

        let (rdHdr, rdBody) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .readdir, unique: 29, nodeid: 1, payload: readdirPayload)))
        #expect(rdHdr.error == 0)
        var names: [String] = []
        var cursor = 0
        while cursor + 24 <= rdBody.count {
            let namelen = Int(rdBody.readLE32(at: cursor + 16))
            let name = String(decoding: rdBody[(cursor + 24)..<(cursor + 24 + namelen)], as: UTF8.self)
            names.append(name)
            cursor += FuseDirentEncoder.encodedSize(nameByteCount: namelen)
        }
        #expect(names.contains("."))
        #expect(names.contains(".."))
        #expect(names.contains("Notes.txt"))

        // READDIRPLUS on root
        let (rdpHdr, rdpBody) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .readdirplus, unique: 30, nodeid: 1, payload: readdirPayload)))
        #expect(rdpHdr.error == 0)
        #expect(!rdpBody.isEmpty)

        var relDir = Data(count: FuseReleaseIn.size)
        relDir.replaceSubrange(0..<8, with: withUnsafeBytes(of: dirFH.littleEndian) { Data($0) })
        let (rldHdr, _) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .releasedir, unique: 31, nodeid: 1, payload: relDir)))
        #expect(rldHdr.error == 0)
    }

    private func createFile(_ rig: TestFuseRig, _ name: String) async throws -> (node: UInt64, handle: UInt64) {
        var payload = Data()
        for value: UInt32 in [FuseProtocolConstants.oRdWr, 0o100644, 0o022, 0] { payload.appendLE32(value) }
        payload.append(cStringPayload(name))
        let (header, body) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .create, payload: payload)))
        #expect(header.error == 0)
        return (body.readLE64(at: 0), body.readLE64(at: FuseEntryOut.size))
    }

    private func rename(_ rig: TestFuseRig, _ old: String, _ new: String) async throws -> Int32 {
        var payload = Data()
        payload.appendLE64(1)
        payload.append(cStringPayload(old, new))
        return try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .rename, payload: payload))).header.error
    }

    @Test("Data and resource fork are complete when the server stores less than asked per FPWrite")
    func shortWrites() async throws {
        let rig = try await TestFuseRig.create()
        defer { Task { await rig.tearDown() } }
        await rig.transport.setWriteLimit(1000)
        let content = Data((0..<10_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let file = try await createFile(rig, "Big")

        var write = Data()
        write.appendLE64(file.handle)
        write.appendLE64(0)
        write.appendLE32(UInt32(content.count))
        write.append(Data(count: 20))
        write.append(content)
        let (writeHeader, writeBody) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .write, nodeid: file.node, payload: write)))
        #expect(writeHeader.error == 0)
        #expect(writeBody.readLE32(at: 0) == UInt32(content.count))
        #expect(try Data(contentsOf: rig.tempDir.appendingPathComponent("Big")) == content)

        var set = Data()
        set.appendLE32(UInt32(content.count))
        set.appendLE32(0)
        set.append(cStringPayload(AFPFuseXattrName.resourceFork))
        set.append(content)
        #expect(try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .setxattr, nodeid: file.node, payload: set))).header.error == 0)
        var get = Data()
        get.appendLE32(20_000)
        get.appendLE32(0)
        get.append(cStringPayload(AFPFuseXattrName.resourceFork))
        #expect(try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .getxattr, nodeid: file.node, payload: get))).body == content)
    }

    @Test("SETXATTR with XATTR_CREATE or XATTR_REPLACE fails when the attribute is or is not there")
    func setxattrFlags() async throws {
        let rig = try await TestFuseRig.create()
        defer { Task { await rig.tearDown() } }
        let file = try await createFile(rig, "Note")
        func set(_ name: String, _ value: Data, flags: UInt32) async throws -> Int32 {
            var payload = Data()
            payload.appendLE32(UInt32(value.count))
            payload.appendLE32(flags)
            payload.append(cStringPayload(name))
            payload.append(value)
            return try decodeReply(
                await rig.fs.handleRequest(makeRequest(opcode: .setxattr, nodeid: file.node, payload: payload))
            ).header.error
        }
        let create: UInt32 = 1, replace: UInt32 = 2
        let fork = AFPFuseXattrName.resourceFork, info = AFPFuseXattrName.finderInfo
        #expect(try await set(fork, Data("a".utf8), flags: replace) == -FuseErrno.enodata.rawValue)
        #expect(try await set(fork, Data("a".utf8), flags: create) == 0)
        #expect(try await set(fork, Data("b".utf8), flags: create) == -FuseErrno.eexist.rawValue)
        #expect(try await set(fork, Data("b".utf8), flags: replace) == 0)
        #expect(try await set(fork, Data("b".utf8), flags: create | replace) == -FuseErrno.einval.rawValue)

        let type = Data("TEXTttxt".utf8) + Data(count: 24)
        #expect(try await set(info, type, flags: 0) == 0)
        #expect(try await set(info, type, flags: create) == -FuseErrno.eexist.rawValue)
        #expect(try await set(info, type, flags: replace) == 0)
        #expect(try await set("user.other", type, flags: create) == -FuseErrno.eopnotsupp.rawValue)
    }

    @Test("RENAME over a file replaces it, and one that fails leaves it")
    func renameOverFile() async throws {
        let rig = try await TestFuseRig.create()
        defer { Task { await rig.tearDown() } }
        let old = rig.tempDir.appendingPathComponent("Old"), new = rig.tempDir.appendingPathComponent("New")
        try Data("old".utf8).write(to: old)

        #expect(try await rename(rig, "Missing", "Old") == -FuseErrno.enoent.rawValue)
        #expect(try Data(contentsOf: old) == Data("old".utf8))

        try Data("new".utf8).write(to: new)
        #expect(try await rename(rig, "New", "Old") == 0)
        #expect(try Data(contentsOf: old) == Data("new".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: rig.tempDir.path).filter { !$0.hasPrefix(".") } == ["Old"])
    }

    @Test("READDIR with an offset behind the last entry returns an empty page")
    func readdirOffsets() async throws {
        let rig = try await TestFuseRig.create()
        defer { Task { await rig.tearDown() } }
        let handle = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .opendir))).body.readLE64(at: 0)
        for offset in [1000, UInt64(Int64.max), .max] {
            for opcode in [FuseOpcode.readdir, .readdirplus] {
                var payload = Data()
                payload.appendLE64(handle)
                payload.appendLE64(offset)
                payload.appendLE32(4096)
                payload.append(Data(count: 20))
                let (header, body) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: opcode, payload: payload)))
                #expect(header.error == 0)
                #expect(body.isEmpty)
            }
        }
    }

    @Test("MKDIR, RENAME, cross-directory RENAME2 move, UNLINK, RMDIR, and LOOKUP ENOENT")
    func directoryAndRenameOperations() async throws {
        let rig = try await TestFuseRig.create()
        defer { Task { await rig.tearDown() } }

        // MKDIR "FolderA"
        var mkdirPayload = Data()
        mkdirPayload.appendLE32(0o755)
        mkdirPayload.appendLE32(0o022)
        mkdirPayload.append(cStringPayload("FolderA"))
        let (mkHdr, mkBody) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .mkdir, unique: 40, nodeid: 1, payload: mkdirPayload)))
        #expect(mkHdr.error == 0)
        let folderID = mkBody.readLE64(at: 0)

        // CREATE "Draft.txt" at root, then close it
        var createPayload = Data()
        createPayload.appendLE32(FuseProtocolConstants.oRdWr)
        createPayload.appendLE32(0o100644)
        createPayload.appendLE32(0o022)
        createPayload.appendLE32(0)
        createPayload.append(cStringPayload("Draft.txt"))
        let (crHdr, crBody) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .create, unique: 41, nodeid: 1, payload: createPayload)))
        #expect(crHdr.error == 0)
        let fh = crBody.readLE64(at: FuseEntryOut.size)
        var rel = Data(count: FuseReleaseIn.size)
        rel.replaceSubrange(0..<8, with: withUnsafeBytes(of: fh.littleEndian) { Data($0) })
        _ = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .release, unique: 42, nodeid: crBody.readLE64(at: 0), payload: rel)))

        // RENAME "Draft.txt" -> "Final.txt" in root
        var ren1 = Data()
        ren1.appendLE64(1)
        ren1.append(cStringPayload("Draft.txt", "Final.txt"))
        let (ren1Hdr, _) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .rename, unique: 43, nodeid: 1, payload: ren1)))
        #expect(ren1Hdr.error == 0)

        // RENAME2 move "Final.txt" from root (1) -> FolderA (folderID) as "Moved.txt"
        var ren2 = Data()
        ren2.appendLE64(folderID)
        ren2.appendLE32(0)
        ren2.appendLE32(0)
        ren2.append(cStringPayload("Final.txt", "Moved.txt"))
        let (ren2Hdr, _) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .rename2, unique: 44, nodeid: 1, payload: ren2)))
        #expect(ren2Hdr.error == 0)

        // LOOKUP "Moved.txt" inside FolderA succeeds
        let (lkHdr, _) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .lookup, unique: 45, nodeid: folderID, payload: cStringPayload("Moved.txt"))))
        #expect(lkHdr.error == 0)

        // LOOKUP "Final.txt" at root returns -ENOENT
        let (missHdr, _) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .lookup, unique: 46, nodeid: 1, payload: cStringPayload("Final.txt"))))
        #expect(missHdr.error == -FuseErrno.enoent.rawValue)

        // UNLINK "Moved.txt" then RMDIR "FolderA"
        let (unHdr, _) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .unlink, unique: 47, nodeid: folderID, payload: cStringPayload("Moved.txt"))))
        #expect(unHdr.error == 0)

        let (rmHdr, _) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .rmdir, unique: 48, nodeid: 1, payload: cStringPayload("FolderA"))))
        #expect(rmHdr.error == 0)
    }

    @Test("Extended attributes roundtrip Classic Mac ResourceFork and FinderInfo")
    func resourceForkAndFinderInfoXattrs() async throws {
        let rig = try await TestFuseRig.create()
        defer { Task { await rig.tearDown() } }

        // Create "SimpleText"
        var createPayload = Data()
        createPayload.appendLE32(FuseProtocolConstants.oRdWr)
        createPayload.appendLE32(0o100644)
        createPayload.appendLE32(0o022)
        createPayload.appendLE32(0)
        createPayload.append(cStringPayload("SimpleText"))
        let (crHdr, crBody) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .create, unique: 60, nodeid: 1, payload: createPayload)))
        #expect(crHdr.error == 0)
        let nodeID = crBody.readLE64(at: 0)
        let fh = crBody.readLE64(at: FuseEntryOut.size)
        var rel = Data(count: FuseReleaseIn.size)
        rel.replaceSubrange(0..<8, with: withUnsafeBytes(of: fh.littleEndian) { Data($0) })
        _ = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .release, unique: 61, nodeid: nodeID, payload: rel)))

        // SETXATTR user.com.apple.ResourceFork
        let rsrcPayload = Data([0x00, 0x00, 0x01, 0x00, 0xDE, 0xAD, 0xBE, 0xEF])
        var setRsrc = Data()
        setRsrc.appendLE32(UInt32(rsrcPayload.count))
        setRsrc.appendLE32(0)
        setRsrc.append(cStringPayload(AFPFuseXattrName.resourceFork))
        setRsrc.append(rsrcPayload)
        let (srHdr, _) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .setxattr, unique: 62, nodeid: nodeID, payload: setRsrc)))
        #expect(srHdr.error == 0)

        // SETXATTR user.com.apple.FinderInfo (32 bytes: APPL / ttxt)
        var fiBytes = Data(repeating: 0, count: 32)
        fiBytes.replaceSubrange(0..<4, with: Data("APPL".utf8))
        fiBytes.replaceSubrange(4..<8, with: Data("ttxt".utf8))
        var setFI = Data()
        setFI.appendLE32(32)
        setFI.appendLE32(0)
        setFI.append(cStringPayload(AFPFuseXattrName.finderInfo))
        setFI.append(fiBytes)
        let (sfiHdr, _) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .setxattr, unique: 63, nodeid: nodeID, payload: setFI)))
        #expect(sfiHdr.error == 0)

        // LISTXATTR (size=0 query then full read)
        var listZero = Data()
        listZero.appendLE32(0)
        listZero.appendLE32(0)
        let (lzHdr, lzBody) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .listxattr, unique: 64, nodeid: nodeID, payload: listZero)))
        #expect(lzHdr.error == 0)
        let listLen = lzBody.readLE32(at: 0)
        #expect(listLen > 0)

        var listFull = Data()
        listFull.appendLE32(listLen)
        listFull.appendLE32(0)
        let (lfHdr, lfBody) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .listxattr, unique: 65, nodeid: nodeID, payload: listFull)))
        #expect(lfHdr.error == 0)
        let listedNames = String(decoding: lfBody, as: UTF8.self).split(separator: "\0").map(String.init)
        #expect(listedNames.contains(AFPFuseXattrName.resourceFork))
        #expect(listedNames.contains(AFPFuseXattrName.finderInfo))

        // GETXATTR ResourceFork & FinderInfo
        var getRsrc = Data()
        getRsrc.appendLE32(64)
        getRsrc.appendLE32(0)
        getRsrc.append(cStringPayload(AFPFuseXattrName.resourceFork))
        let (grHdr, grBody) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .getxattr, unique: 66, nodeid: nodeID, payload: getRsrc)))
        #expect(grHdr.error == 0)
        #expect(grBody == rsrcPayload)

        var getFI = Data()
        getFI.appendLE32(64)
        getFI.appendLE32(0)
        getFI.append(cStringPayload(AFPFuseXattrName.finderInfo))
        let (gfiHdr, gfiBody) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .getxattr, unique: 67, nodeid: nodeID, payload: getFI)))
        #expect(gfiHdr.error == 0)
        #expect(gfiBody == fiBytes)

        // A resource fork that is larger than the buffer is not read: nothing is opened on the server.
        var getSmallRsrc = Data()
        getSmallRsrc.appendLE32(UInt32(rsrcPayload.count - 1))
        getSmallRsrc.appendLE32(0)
        getSmallRsrc.append(cStringPayload(AFPFuseXattrName.resourceFork))
        let (smallRsrcHdr, _) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .getxattr, unique: 90, nodeid: nodeID, payload: getSmallRsrc)))
        #expect(smallRsrcHdr.error == -FuseErrno.erange.rawValue)

        // GETXATTR with undersized buffer returns -ERANGE
        var getSmall = Data()
        getSmall.appendLE32(4)
        getSmall.appendLE32(0)
        getSmall.append(cStringPayload(AFPFuseXattrName.finderInfo))
        let (erangeHdr, _) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .getxattr, unique: 68, nodeid: nodeID, payload: getSmall)))
        #expect(erangeHdr.error == -FuseErrno.erange.rawValue)

        // REMOVEXATTR ResourceFork clears it and subsequent GETXATTR returns -ENODATA
        let (rmxHdr, _) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .removexattr, unique: 69, nodeid: nodeID, payload: cStringPayload(AFPFuseXattrName.resourceFork))))
        #expect(rmxHdr.error == 0)
        let (goneHdr, _) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .getxattr, unique: 70, nodeid: nodeID, payload: getRsrc)))
        #expect(goneHdr.error == -FuseErrno.enodata.rawValue)
    }

    @Test("Read-only FUSE mount rejects all mutating operations with -EROFS")
    func readOnlyEnforcement() async throws {
        let rig = try await TestFuseRig.create(readOnly: true)
        defer { Task { await rig.tearDown() } }

        // ACCESS with W_OK -> -EROFS
        var accPayload = Data()
        accPayload.appendLE32(FuseProtocolConstants.wOK)
        accPayload.appendLE32(0)
        let (accHdr, _) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .access, unique: 80, nodeid: 1, payload: accPayload)))
        #expect(accHdr.error == -FuseErrno.erofs.rawValue)

        // MKDIR -> -EROFS
        var mkdirPayload = Data()
        mkdirPayload.appendLE32(0o755)
        mkdirPayload.appendLE32(0o022)
        mkdirPayload.append(cStringPayload("Nope"))
        let (mkHdr, _) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .mkdir, unique: 81, nodeid: 1, payload: mkdirPayload)))
        #expect(mkHdr.error == -FuseErrno.erofs.rawValue)

        // CREATE -> -EROFS
        var crPayload = Data()
        crPayload.appendLE32(FuseProtocolConstants.oRdWr)
        crPayload.appendLE32(0o100644)
        crPayload.appendLE32(0o022)
        crPayload.appendLE32(0)
        crPayload.append(cStringPayload("Nope.txt"))
        let (crHdr, _) = try decodeReply(await rig.fs.handleRequest(makeRequest(opcode: .create, unique: 82, nodeid: 1, payload: crPayload)))
        #expect(crHdr.error == -FuseErrno.erofs.rawValue)
    }

    @Test("Names over the AFP 2.x limit of 31 characters fail with ENAMETOOLONG")
    func longNames() async throws {
        let rig = try await TestFuseRig.create()
        let name = String(repeating: "n", count: 32)
        let (lookup, _) = try decodeReply(await rig.fs.handleRequest(
            makeRequest(opcode: .lookup, unique: 90, nodeid: 1, payload: cStringPayload(name))
        ))
        #expect(lookup.error == -FuseErrno.enametoolong.rawValue)

        var folder = Data()
        folder.appendLE32(0o755)
        folder.appendLE32(0o022)
        folder.append(cStringPayload(name))
        let (mkdir, _) = try decodeReply(await rig.fs.handleRequest(
            makeRequest(opcode: .mkdir, unique: 91, nodeid: 1, payload: folder)
        ))
        #expect(mkdir.error == -FuseErrno.enametoolong.rawValue)
    }

    #if os(Linux)
    @Test("Live Linux kernel /dev/fuse mount via fusermount3 exercises real VFS file/dir/xattr syscalls")
    func liveLinuxKernelFuseMount() async throws {
        guard FuseMountSession.isAvailable else {
            return
        }
        // Only run live kernel mount when explicitly enabled or /dev/fuse is accessible with CAP_SYS_ADMIN
        guard ProcessInfo.processInfo.environment["AFTERTALK_RUN_LIVE_FUSE_TEST"] == "1" else {
            return
        }

        let rig = try await TestFuseRig.create()
        let mountDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("afpfuse-mnt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: mountDir, withIntermediateDirectories: true)

        let session = FuseMountSession(
            mountPoint: mountDir.path,
            filesystem: rig.fs,
            fsName: "aft://loopback/MacintoshHD"
        )

        let mountTask = Task.detached {
            try await session.mountAndRun()
        }

        var cleanedUp = false
        defer {
            if !cleanedUp {
                DispatchQueue.global(qos: .userInitiated).async {
                    try? session.stop()
                }
            }
            mountTask.cancel()
            try? FileManager.default.removeItem(at: mountDir)
        }

        // Wait up to 3s for the kernel mount to appear in /proc/mounts
        var mounted = false
        for _ in 0..<30 {
            if FuseMountSession.listActiveMounts().contains(where: { $0.mountPoint == mountDir.path }) {
                mounted = true
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(mounted, "Expected \(mountDir.path) to appear in /proc/mounts")

        // Real VFS operations through Linux kernel fuse.ko!
        let fileURL = mountDir.appendingPathComponent("HelloLinux.txt")
        try Data("Mounted via pure-Swift FUSE 3!".utf8).write(to: fileURL)
        let readBack = try Data(contentsOf: fileURL)
        #expect(String(decoding: readBack, as: UTF8.self) == "Mounted via pure-Swift FUSE 3!")

        let subDir = mountDir.appendingPathComponent("ClassicFolder")
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: false)
        let movedURL = subDir.appendingPathComponent("Moved.txt")
        try FileManager.default.moveItem(at: fileURL, to: movedURL)
        let listed = try FileManager.default.contentsOfDirectory(atPath: subDir.path)
        #expect(listed == ["Moved.txt"])

        // Real kernel xattr syscalls for Classic Mac ResourceFork!
        let rsrcBytes: [UInt8] = [0xCA, 0xFE, 0xBA, 0xBE, 0x01, 0x02, 0x03, 0x04]
        let setRes = movedURL.path.withCString { p in
            AFPFuseXattrName.resourceFork.withCString { n in
                rsrcBytes.withUnsafeBytes { buf in
                    linuxSetXattr(p, n, buf.baseAddress, buf.count, 0)
                }
            }
        }
        #expect(setRes == 0)

        var outBuf = [UInt8](repeating: 0, count: 32)
        let gotLen = movedURL.path.withCString { p in
            AFPFuseXattrName.resourceFork.withCString { n in
                outBuf.withUnsafeMutableBytes { buf in
                    linuxGetXattr(p, n, buf.baseAddress, buf.count)
                }
            }
        }
        #expect(gotLen == rsrcBytes.count)
        #expect(Array(outBuf.prefix(rsrcBytes.count)) == rsrcBytes)

        // Cleanup & unmount cleanly off Swift's cooperative pool
        try FileManager.default.removeItem(at: movedURL)
        try FileManager.default.removeItem(at: subDir)

        cleanedUp = true
        try await session.stopAsync()
        _ = try? await mountTask.value
        await rig.tearDown()
    }
    #endif
}

// MARK: - Served forks when descriptors run out

private extension LocalForkHandle {
    /// Returns 0 if the fork reads as empty while the process can't open any file.
    ///
    /// All in one step on the fork's own queue, with the limit put back right after: once a second libdispatch opens
    /// `/proc/self/task/<id>/stat` for its busy threads, and ends the process with SIGILL when it can't. With task
    /// switches in between, a slow machine gave it the time to do so.
    func readWithoutDescriptors() async throws -> Int32 {
        var limit = rlimit(rlim_cur: 0, rlim_max: 0)
        #if canImport(Glibc)
        let resource = __rlimit_resource_t(RLIMIT_NOFILE.rawValue)
        #else
        let resource = RLIMIT_NOFILE
        #endif
        guard getrlimit(resource, &limit) == 0 else { return 2 }
        let usual = limit
        limit.rlim_cur = 0
        guard setrlimit(resource, &limit) == 0 else { return 3 }
        defer {
            limit = usual
            _ = setrlimit(resource, &limit)
        }
        guard open("/dev/null", O_RDONLY) < 0 else { return 3 }
        try openNow()
        let content = try await read(offset: 0, length: 16)
        let length = try await getLength()
        return content.isEmpty && length == 0 ? 0 : 4
    }
}

/// Here and not in AFPServerTests: a process being started briefly holds copies of the parent's
/// open files, and with them the locks that the volume store tests there take and release.
@Suite("Served forks without file descriptors")
struct LocalForkDescriptorTests {
    @Test("A resource fork that does not exist reads as empty without a file descriptor to spare")
    func missingResourceForkWithoutDescriptors() async throws {
        // The limit applies to the whole process, so the body runs in a child.
        await #expect(processExitsWith: .success) {
            let fork = LocalForkHandle(
                url: URL(fileURLWithPath: "/tmp/aftertalk-no-such-file-\(UUID().uuidString)"), readOnly: true, isResourceFork: true
            )
            // libdispatch opens its own descriptors at the first timer and crashes when it can't.
            try await Task.sleep(for: .milliseconds(1))
            exit(try await fork.readWithoutDescriptors())
        }
    }
}

// MARK: - Mounted volume behavior

private typealias OpenFile = (node: UInt64, handle: UInt64)

private extension TestFuseRig {
    func request(_ opcode: FuseOpcode, node: UInt64 = 1, _ payload: Data) async throws -> (error: Int32, body: Data) {
        let reply = try decodeReply(await fs.handleRequest(makeRequest(opcode: opcode, nodeid: node, payload: payload)))
        return (reply.header.error, reply.body)
    }

    func create(_ name: String) async throws -> OpenFile {
        var payload = Data()
        for value: UInt32 in [2, 0o100644, 0o022, 0] { payload.appendLE32(value) }
        payload.append(cStringPayload(name))
        let (error, body) = try await request(.create, payload)
        try #require(error == 0)
        return (body.readLE64(at: 0), body.readLE64(at: FuseEntryOut.size))
    }

    func lookup(_ name: String) async throws -> (error: Int32, node: UInt64) {
        let (error, body) = try await request(.lookup, cStringPayload(name))
        return (error, error == 0 ? body.readLE64(at: 0) : 0)
    }

    func open(_ node: UInt64, flags: UInt32) async throws -> (error: Int32, handle: UInt64) {
        var payload = Data()
        payload.appendLE32(flags)
        payload.appendLE32(0)
        let (error, body) = try await request(.open, node: node, payload)
        return (error, error == 0 ? body.readLE64(at: 0) : 0)
    }

    func write(_ file: OpenFile, at offset: UInt64, _ data: Data) async throws -> Int32 {
        var payload = Data()
        payload.appendLE64(file.handle)
        payload.appendLE64(offset)
        payload.appendLE32(UInt32(data.count))
        payload.append(Data(count: 20))
        payload.append(data)
        return try await request(.write, node: file.node, payload).error
    }

    /// Everything but the size and the modification date stays as it is.
    func setAttributes(_ node: UInt64, valid: UInt32, size: UInt64 = 0, modified: Int64 = 0) async throws -> Int32 {
        var payload = Data()
        payload.appendLE32(valid)
        payload.appendLE32(0)
        for value in [0, size, 0, 0, UInt64(bitPattern: modified)] { payload.appendLE64(value) }
        payload.append(Data(count: 88 - payload.count))
        return try await request(.setattr, node: node, payload).error
    }
}

@Suite("Files on a mounted volume")
struct MountedVolumeTests {
    @Test("A date set while a file is open is set again after the server changed it", arguments: [false, true])
    func dateSetBeforeClose(writtenAfterwards: Bool) async throws {
        let rig = try await TestFuseRig.create()
        let file = try await rig.create("Copy")
        #expect(try await rig.write(file, at: 0, Data("hello".utf8)) == 0)
        #expect(try await rig.setAttributes(file.node, valid: FuseProtocolConstants.fattrMtime, modified: 1_000_000_000) == 0)
        if writtenAfterwards { #expect(try await rig.write(file, at: 5, Data("!".utf8)) == 0) }
        let before = await rig.transport.log.count
        // fuse_flush_in and fuse_release_in: 24 bytes, the handle first.
        var payload = Data()
        payload.appendLE64(file.handle)
        payload.append(Data(count: 16))
        #expect(try await rig.request(.flush, node: file.node, payload).error == 0)
        #expect(try await rig.request(.release, node: file.node, payload).error == 0)
        // FPFlushFork (11) and FPCloseFork (4) set the date to now, FPSetFileDirParms (35) to the wanted one
        // (Inside AppleTalk, 2nd Ed., Ch. 13).
        #expect(await Array(rig.transport.log.dropFirst(before)) == (writtenAfterwards ? [11, 4] : [11, 35, 4, 35]))
        await rig.tearDown()
    }

    @Test("A date before 1970 is kept")
    func datesBefore1970() async throws {
        let rig = try await TestFuseRig.create()
        let file = try await rig.create("Old")
        #expect(try await rig.setAttributes(file.node, valid: FuseProtocolConstants.fattrMtime, modified: -86_400) == 0)
        let (error, body) = try await rig.request(.getattr, node: file.node, Data(count: 16))
        #expect(error == 0)
        // fuse_attr_out: valid times (16 bytes), then ino, size, blocks, atime, mtime.
        #expect(Int64(bitPattern: body.readLE64(at: 16 + 32)) == -86_400)
        await rig.tearDown()
    }

    @Test("The length of a file being written is our own, whatever the server's catalog says")
    func lengthWhileWriting() async throws {
        let rig = try await TestFuseRig.create()
        let file = try await rig.create("Log")
        #expect(try await rig.write(file, at: 0, Data("hello".utf8)) == 0)
        // A Mac's catalog has the length from before the file was opened until the file is flushed or closed.
        let url = rig.tempDir.appendingPathComponent("Log")
        func setLengthOnServer(_ length: UInt64) throws {
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: length)
            try handle.close()
        }
        // fuse_attr_out: valid times (16 bytes), then ino, size.
        func length() async throws -> UInt64 { try await rig.request(.getattr, node: file.node, Data(count: 16)).body.readLE64(at: 24) }
        // A folder that was opened before the file grew.
        let folder = try await rig.request(.opendir, node: 1, Data()).body.readLE64(at: 0)
        #expect(try await rig.write(file, at: 5, Data(" world".utf8)) == 0)
        func lengthInFolder() async throws -> UInt64 {
            var read = Data()
            read.appendLE64(folder)
            read.appendLE64(0)
            read.appendLE32(4096)
            read.append(Data(count: 20))
            // "." and ".." take 160 bytes each: fuse_entry_out (128), fuse_dirent (24) and the name.
            return try await rig.request(.readdirplus, node: 1, read).body.readLE64(at: 320 + 48)
        }
        try setLengthOnServer(0)
        #expect(try await length() == 11)
        // fuse_entry_out: 40 bytes before the attributes.
        #expect(try await rig.request(.lookup, cStringPayload("Log")).body.readLE64(at: 48) == 11)

        // A flush brings the catalog up to date, so from then on it also has what others add.
        var flush = Data()
        flush.appendLE64(file.handle)
        flush.append(Data(count: 16))
        #expect(try await rig.request(.flush, node: file.node, flush).error == 0)
        #expect(try await lengthInFolder() == 11)
        try setLengthOnServer(9)
        #expect(try await length() == 9)
        #expect(try await rig.write(file, at: 9, Data("!".utf8)) == 0)
        try setLengthOnServer(0)
        #expect(try await length() == 10)

        var release = Data()
        release.appendLE64(file.handle)
        release.append(Data(count: 16))
        #expect(try await rig.request(.release, node: file.node, release).error == 0)
        try setLengthOnServer(3)
        #expect(try await length() == 3)
        await rig.tearDown()
    }

    #if os(Linux)
    @Test("A server's name can't change the options of fusermount")
    func mountOptions() {
        #expect(FuseMountSession.sanitizeMountOption("Mac\\,allow_other x") == "Mac__allow_other_x")
    }
    #endif

    @Test("fsync asks the server to write its buffers to disk")
    func fsync() async throws {
        let rig = try await TestFuseRig.create()
        let file = try await rig.create("A")
        #expect(try await rig.write(file, at: 0, Data("x".utf8)) == 0)
        // struct fuse_fsync_in: 16 bytes, shorter than fuse_flush_in.
        var payload = Data()
        payload.appendLE64(file.handle)
        payload.appendLE64(0)
        let before = await rig.transport.log.count
        #expect(try await rig.request(.fsync, node: file.node, payload).error == 0)
        // FPFlushFork (Inside AppleTalk, 2nd Ed., Ch. 13).
        #expect(await rig.transport.log.dropFirst(before).contains(11))
        await rig.tearDown()
    }

    @Test("A file can be read and written at the same time", arguments: [(0, 1), (1, 0), (0, 2)] as [(UInt32, UInt32)])
    func readerAndWriter(first: UInt32, second: UInt32) async throws {
        let rig = try await TestFuseRig.create()
        try Data("log\n".utf8).write(to: rig.tempDir.appendingPathComponent("log"))
        let node = try await rig.lookup("log").node
        #expect(try await rig.open(node, flags: first).error == 0)
        #expect(try await rig.open(node, flags: second).error == 0)
        await rig.tearDown()
    }

    @Test("Files over 2 GB need AFP 3", arguments: ["AFPVersion 2.1", "AFP3.2"])
    func bigFiles(version: String) async throws {
        let rig = try await TestFuseRig.create(version: version)
        let isAFP3 = version == "AFP3.2"
        let file = try await rig.create("Big")
        let tooBig = -Int32(EFBIG)
        #expect(try await rig.setAttributes(file.node, valid: FuseProtocolConstants.fattrSize, size: 3 << 30) == (isAFP3 ? 0 : tooBig))
        #expect(try await rig.write(file, at: 3 << 30, Data("x".utf8)) == (isAFP3 ? 0 : tooBig))
        #expect(try await rig.setAttributes(file.node, valid: FuseProtocolConstants.fattrSize, size: .max) == tooBig)
        await rig.tearDown()
    }

    @Test("Moving a file to another folder can change the case of its name")
    func moveChangingCase() async throws {
        let rig = try await TestFuseRig.create()
        let folder = rig.tempDir.appendingPathComponent("dir")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("x".utf8).write(to: rig.tempDir.appendingPathComponent("readme"))
        let node = try await rig.lookup("dir").node
        _ = try await rig.lookup("readme")
        var payload = Data()
        payload.appendLE64(node)
        payload.append(cStringPayload("readme", "README"))
        #expect(try await rig.request(.rename, payload).error == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") } == ["README"])
        await rig.tearDown()
    }

    @Test("A name that the Mac can't store is refused and touches no other file")
    func unencodableNameIsRefused() async throws {
        let rig = try await TestFuseRig.create()
        try Data("keep".utf8).write(to: rig.tempDir.appendingPathComponent("??.txt"))
        let (error, _) = try await rig.lookup("\u{6771}\u{4EAC}.txt")
        #expect(error != 0)
        var payload = Data()
        for value: UInt32 in [2, 0o100644, 0o022, 0] { payload.appendLE32(value) }
        payload.append(cStringPayload("\u{6771}\u{4EAC}.txt"))
        #expect(try await rig.request(.create, payload).error == -FuseErrno.eilseq.rawValue)
        #expect(try Data(contentsOf: rig.tempDir.appendingPathComponent("??.txt")) == Data("keep".utf8))
        await rig.tearDown()
    }

    @Test("Files whose names the Mac can't show stay apart and can be opened")
    func unencodableNamesOnTheServer() async throws {
        let rig = try await TestFuseRig.create()
        let names = ["\u{6F22}\u{5B57}.txt", "\u{4E2D}\u{6587}.txt", "caf\u{E9}.txt"]
        for name in names {
            try Data(name.utf8).write(to: rig.tempDir.appendingPathComponent(name))
        }
        let listed = try await rig.client.enumerate(volumeID: rig.volumeID, directoryID: 2)
        #expect(Set(listed.map(\.name)).count == names.count)
        for item in listed {
            let found = try await rig.client.getFileDirParams(volumeID: rig.volumeID, directoryID: 2, path: item.name)
            #expect(found.nodeID == item.nodeID)
        }
        await rig.tearDown()
    }

    @Test("The root folder keeps its Finder info and creation date")
    func rootFinderInfo() async throws {
        let rig = try await TestFuseRig.create()
        var info = Data(count: 32)
        info[8] = 0x04
        info[1] = 0x28
        try await rig.client.setFileDirParams(volumeID: rig.volumeID, directoryID: 2, path: "", finderInfo: FinderInfo(data: info))
        let first = try await rig.client.getFileDirParams(volumeID: rig.volumeID, directoryID: 2, path: "")
        #expect(first.finderInfo?.data == info)
        // A new server on the same folder, as after a restart.
        let volume = LocalFilesystemVolume(name: "Macintosh HD", volumeID: 1, rootPath: rig.tempDir, readOnly: false)
        #expect(try await volume.getFileDirParams(directoryID: 2, path: "").finderInfo == info)
        try await Task.sleep(for: .milliseconds(1_100))
        let second = try await rig.client.getFileDirParams(volumeID: rig.volumeID, directoryID: 2, path: "")
        #expect(second.creationDate == first.creationDate)
        #expect(second.modificationDate == first.modificationDate)
        await rig.tearDown()
    }

    @Test("Every file of a folder larger than the item cache can be used")
    func bigDirectory() async throws {
        let rig = try await TestFuseRig.create(version: "AFP3.2", maxCachedItems: 200)
        let count = 1100
        for index in 0..<count {
            _ = FileManager.default.createFile(atPath: rig.tempDir.path + "/f\(index)", contents: nil)
        }
        let handle = try await rig.request(.opendir, Data(count: 8)).body.readLE64(at: 0)
        var nodes: [UInt64] = []
        var offset: UInt64 = 0
        while true {
            var payload = Data()
            payload.appendLE64(handle)
            payload.appendLE64(offset)
            payload.appendLE32(65_536)
            payload.append(Data(count: 20))
            let page = try await rig.request(.readdirplus, payload).body
            if page.isEmpty { break }
            var at = 0
            while at < page.count {
                if page.readLE64(at: at) != 0 { nodes.append(page.readLE64(at: at)) }
                offset = page.readLE64(at: at + 136)
                at += FuseDirentEncoder.encodedPlusSize(nameByteCount: Int(page.readLE32(at: at + 144)))
            }
        }
        #expect(nodes.count >= count)
        var missing = 0
        for node in nodes where try await rig.request(.getattr, node: node, Data(count: 16)).error != 0 { missing += 1 }
        #expect(missing == 0)
        await rig.tearDown()
    }
}

@Suite("Replacing a file by renaming another one over it")
struct ReplaceByRenameTests {
    /// AFP command codes (Inside AppleTalk, 2nd Ed., Ch. 13).
    private static let moveAndRename: UInt8 = 23, rename: UInt8 = 28, delete: UInt8 = 8

    /// The names and contents of the volume, without what the server keeps for itself.
    private func files(_ rig: TestFuseRig) throws -> [String: String] {
        var result: [String: String] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: rig.tempDir.path)
        where !path.split(separator: "/").contains(where: { $0.hasPrefix(".") }) {
            var isDirectory: ObjCBool = false
            let file = rig.tempDir.appendingPathComponent(path)
            _ = FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory)
            if !isDirectory.boolValue { result[path] = String(decoding: try Data(contentsOf: file), as: UTF8.self) }
        }
        return result
    }

    private func rig() async throws -> TestFuseRig {
        let rig = try await TestFuseRig.create()
        for folder in ["Here", "There", "Here/Sub", "There/Sub"] {
            try FileManager.default.createDirectory(
                at: rig.tempDir.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try Data("old".utf8).write(to: rig.tempDir.appendingPathComponent("Here/Letter"))
        try Data("new".utf8).write(to: rig.tempDir.appendingPathComponent("Here/Draft"))
        try Data("far".utf8).write(to: rig.tempDir.appendingPathComponent("There/Draft"))
        return rig
    }

    private func move(_ rig: TestFuseRig, _ name: String, from: String, to newName: String) async throws -> Int32 {
        var payload = Data()
        payload.appendLE64(try await rig.lookup("Here").node)
        payload.append(cStringPayload(name, newName))
        return try await rig.request(.rename, node: try await rig.lookup(from).node, payload).error
    }

    @Test("It takes the name and leaves no temporary file", arguments: ["Here", "There"])
    func replaces(from: String) async throws {
        let rig = try await rig()
        var expected = try files(rig)
        #expect(try await move(rig, "Draft", from: from, to: "Letter") == 0)
        expected["Here/Letter"] = expected.removeValue(forKey: "\(from)/Draft")
        #expect(try files(rig) == expected)
        await rig.tearDown()
    }

    @Test("When a step fails, both files keep their names and contents", arguments: [
        ("Here", rename, 1), ("Here", rename, 2), ("Here", delete, 1),
        ("There", rename, 1), ("There", moveAndRename, 1), ("There", delete, 1),
    ])
    func failedStep(from: String, command: UInt8, occurrence: Int) async throws {
        let rig = try await rig()
        let before = try files(rig)
        await rig.transport.fail(command, occurrences: [occurrence])
        #expect(try await move(rig, "Draft", from: from, to: "Letter") != 0)
        #expect(await rig.transport.failuresLeft == 0)
        #expect(try files(rig) == before)
        await rig.tearDown()
    }

    @Test("When even the way back fails, the old file is still there under its temporary name")
    func failedRestore() async throws {
        let rig = try await rig()
        await rig.transport.fail(Self.rename, occurrences: [2, 3])
        #expect(try await move(rig, "Draft", from: "Here", to: "Letter") != 0)
        let after = try files(rig)
        #expect(after["Here/Draft"] == "new")
        #expect(after["Here/Letter"] == nil)
        #expect(after.first { $0.key.hasPrefix("Here/AfterTalk-") && $0.key.hasSuffix(".tmp") }?.value == "old")
        await rig.tearDown()
    }

    @Test("A folder is replaced only when it is empty", arguments: [true, false])
    func folders(isEmpty: Bool) async throws {
        let rig = try await rig()
        if !isEmpty { try Data("kept".utf8).write(to: rig.tempDir.appendingPathComponent("Here/Sub/Inside")) }
        try Data("moved".utf8).write(to: rig.tempDir.appendingPathComponent("There/Sub/Other"))
        var expected = try files(rig)
        #expect((try await move(rig, "Sub", from: "There", to: "Sub") == 0) == isEmpty)
        if isEmpty { expected["Here/Sub/Other"] = expected.removeValue(forKey: "There/Sub/Other") }
        #expect(try files(rig) == expected)
        await rig.tearDown()
    }
}

@Suite("Unmounting")
struct UnmountTests {
    private struct Busy: Error {}

    @Test("A volume in use is detached")
    func busyVolumeIsDetached() throws {
        var mounted = true
        var calls: [Bool] = []
        try FuseMountSession.unmountOrDetach(isMounted: { mounted }) { lazy in
            calls.append(lazy)
            guard lazy else { throw Busy() }
            mounted = false
        }
        #expect(calls == [false, true])
    }

    @Test("A volume that stays mounted is reported, one that is already gone is not")
    func result() throws {
        #expect(throws: Busy.self) {
            try FuseMountSession.unmountOrDetach(isMounted: { true }) { _ in throw Busy() }
        }
        try FuseMountSession.unmountOrDetach(isMounted: { false }) { _ in throw Busy() }
    }
}

/// An upstream server that knows only real names, as servers without "#ID" name mangling do.
private struct PlainVolume: AFPServerVolume {
    let inner: LocalFilesystemVolume
    var name: String { inner.name }
    var volumeID: UInt16 { inner.volumeID }
    var isReadOnly: Bool { false }

    private func checked(_ path: String) throws -> String {
        if path.contains("#") { throw AFPVolumeError.objectNotFound }
        return path
    }

    func getVolumeInfo() async throws -> VolumeInfo { try await inner.getVolumeInfo() }
    func enumerate(directoryID: UInt32, path: String) async throws -> [ServerFileInfo] {
        try await inner.enumerate(directoryID: directoryID, path: checked(path))
    }
    func getFileDirParams(directoryID: UInt32, path: String) async throws -> ServerFileInfo {
        try await inner.getFileDirParams(directoryID: directoryID, path: checked(path))
    }
    func createFile(directoryID: UInt32, name: String) async throws {
        try await inner.createFile(directoryID: directoryID, name: name)
    }
    func createDirectory(directoryID: UInt32, name: String) async throws -> UInt32 {
        try await inner.createDirectory(directoryID: directoryID, name: name)
    }
    func delete(directoryID: UInt32, path: String) async throws {
        try await inner.delete(directoryID: directoryID, path: checked(path))
    }
    func rename(directoryID: UInt32, oldPath: String, newName: String) async throws {
        try await inner.rename(directoryID: directoryID, oldPath: checked(oldPath), newName: newName)
    }
    func openFork(directoryID: UInt32, path: String, resourceFork: Bool, accessMode: UInt16) async throws -> any ForkHandle {
        try await inner.openFork(directoryID: directoryID, path: checked(path), resourceFork: resourceFork, accessMode: accessMode)
    }
}

@Suite("A shared volume of another server")
struct SharedRemoteVolumeTests {
    @Test("Files with long or foreign names can be opened, renamed and deleted")
    func longNames() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("proxy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["this file has a very long name with more than 30 characters.txt", "\u{6771}\u{4EAC}.txt"] {
            try Data("x".utf8).write(to: folder.appendingPathComponent(name))
        }
        let upstream = PlainVolume(inner: LocalFilesystemVolume(name: "V", volumeID: 1, rootPath: folder, readOnly: false))
        /// A server that was just started. The second one has not listed the folder yet.
        func connect() async throws -> (AFPClient, UInt16) {
            let proxy = RemoteAFPProxyVolume(
                config: RemoteAFPProxyConfig(host: "x", remoteVolume: "V"), volumeID: 1,
                clientFactory: { _ in AFPClient(transport: InProcessAFPTransport(volume: upstream, version: "AFP3.2")) }
            )
            let client = AFPClient(transport: InProcessAFPTransport(volume: proxy))
            try await client.connect()
            try await client.loginGuest()
            return (client, try await client.openVolume(name: "V"))
        }
        let (client, volume) = try await connect()
        let items = try await client.enumerate(volumeID: volume, directoryID: 2)
        #expect(items.count == 2)
        for (index, item) in items.enumerated() {
            let fork = try await client.openFork(
                volumeID: volume, directoryID: 2, path: item.name, resourceFork: false, accessMode: .readOnly
            )
            try await client.closeFork(fork)
            try await client.rename(volumeID: volume, directoryID: 2, oldPath: item.name, newName: "Short \(index)")
        }
        #expect(try await Set(client.enumerate(volumeID: volume, directoryID: 2).map(\.name)) == ["Short 0", "Short 1"])
        try await client.delete(volumeID: volume, directoryID: 2, path: "Short 0")
        #expect(try await client.enumerate(volumeID: volume, directoryID: 2).map(\.name) == ["Short 1"])
    }

    @Test("A file that is really named like a stand-in name is not taken for the other file")
    func literalStandInName() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("proxy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let foreign = "\u{6771}\u{4EAC}.txt"
        try Data("x".utf8).write(to: folder.appendingPathComponent(foreign))
        let upstream = LocalFilesystemVolume(name: "V", volumeID: 1, rootPath: folder, readOnly: false)
        let nodeID = try #require(try await upstream.enumerate(directoryID: 2, path: "").first).nodeID
        let standIn = AFPLongNameMangler.mangledName(for: foreign, nodeID: nodeID)
        try Data("y".utf8).write(to: folder.appendingPathComponent(standIn))
        let proxy = RemoteAFPProxyVolume(
            config: RemoteAFPProxyConfig(host: "x", remoteVolume: "V"), volumeID: 1,
            clientFactory: { _ in AFPClient(transport: InProcessAFPTransport(volume: upstream, version: "AFP3.2")) }
        )
        #expect(try await Set(proxy.enumerate(directoryID: 2, path: "").map(\.name)) == [foreign, standIn])
        try await proxy.delete(directoryID: 2, path: standIn)
        #expect(try await proxy.enumerate(directoryID: 2, path: "").map(\.name) == [foreign])
    }
}
