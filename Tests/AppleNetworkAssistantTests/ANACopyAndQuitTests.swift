// ANACopyAndQuitTests.swift
// AppleNetworkAssistantTests
//
// Unit and end-to-end DDP/UDP loopback tests for authentic ANA 4.0 / ARD 1.x
// Copy Items (`0x28`/`0x0F`/`0x2A`/`0x02`/`0x2B`) and Quit Applications (`0x41`).

import Foundation
import Testing
import TestSupport
@testable import AppleNetworkAssistant
import AppleTalkCore
import ClassicMacFormats

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [ANACopyProgressUpdate] = []

    func record(_ update: ANACopyProgressUpdate) {
        lock.withLock { items.append(update) }
    }

    func snapshot() -> [ANACopyProgressUpdate] {
        lock.withLock { items }
    }
}

@Suite("ANA Copy Items & Quit Applications", .timeLimit(.minutes(1)))
struct ANACopyAndQuitTests {

    // MARK: - Wire Codec Tests

    @Test func sessionStartClassicAndExtendedRoundTrip() throws {
        let stats = ANACopyTransferStats(
            logicalBytes: 12_345,
            physicalBytes: 16_384,
            itemCount: 3,
            forkCount: 4,
            allocationBlockSize: 4096
        )
        let adminAddr = ANANetAddress.appleTalk(AppleTalkAddress(network: 100, node: 42, socket: 0x27))
        let start = ANACopySessionStart(
            sessionID: 0x1234,
            clientIndex: 0,
            windowMaxPacketIndex: 23,
            targetCount: 1,
            stats: stats,
            destination: .desktop,
            copyAndOpen: true,
            replaceMode: false,
            adminAddress: adminAddr,
            topLevelItemName: "SimpleText",
            sourceArchitecture: 2,
            transferMode: 2
        )

        // Classic 574 B format fits comfortably inside AppleTalk DDP's 582 B max payload.
        let classicWire = ANACopyWireCodec.encodeSessionStart(start, extended: false)
        #expect(classicWire.count == ANACopyConstants.classicStartPayloadSize)
        #expect(classicWire.count <= ANAConstants.maxDDPPayloadSize)
        #expect(ANAWireCodec.readBE16(classicWire, at: 0x00) == 0x003C)
        #expect(ANAWireCodec.readBE16(classicWire, at: 0x02) == 0x1234)
        #expect(ANAWireCodec.readBE32(classicWire, at: 0x36) == 0x6465_736B) // 'desk'
        #expect(classicWire[0x3A] == 1) // copyAndOpen

        let decodedClassic = try ANACopyWireCodec.decodeSessionStart(classicWire)
        #expect(decodedClassic.sessionID == 0x1234)
        #expect(decodedClassic.destination == .desktop)
        #expect(decodedClassic.copyAndOpen == true)
        #expect(decodedClassic.topLevelItemName == "SimpleText")
        #expect(decodedClassic.stats.logicalBytes == 12_345)
        #expect(decodedClassic.stats.itemCount == 3)
        #expect(decodedClassic.stats.forkCount == 4)
        #expect(decodedClassic.adminAddress == adminAddr)

        // Extended ARD 1.2 OS X 1098 B format preserves UTF-16 filename and package flag.
        let extWire = ANACopyWireCodec.encodeSessionStart(start, extended: true)
        #expect(extWire.count == ANACopyConstants.extendedStartPayloadSize)
        let decodedExt = try ANACopyWireCodec.decodeSessionStart(extWire)
        #expect(decodedExt.topLevelItemName == "SimpleText")
        #expect(decodedExt.destination == .desktop)
    }

    @Test func allDestinationFolderFourCCsAndCustomPaths() throws {
        let pairs: [(String, ANACopyDestination, UInt32)] = [
            ("apple-menu", .appleMenuItems, 0x616D_6E75),
            ("control-panels", .controlPanels, 0x6374_726C),
            ("desktop", .desktop, 0x6465_736B),
            ("documents", .documents, 0x646F_6373),
            ("extensions", .extensions, 0x6578_746E),
            ("fonts", .fonts, 0x666F_6E74),
            ("preferences", .preferences, 0x7072_6566),
            ("shutdown", .shutdownItems, 0x7368_6466),
            ("startup", .startupItems, 0x7374_7274),
            ("system", .systemFolder, 0x6D61_6373),
            ("top", .topOfDisk, 0x0000_0002),
        ]
        for (token, expected, fourCC) in pairs {
            let parsed = ANACopyDestination.parse(token)
            #expect(parsed == expected)
            #expect(parsed.wireFolderType == fourCC)
        }

        // Custom colon path: "Macintosh HD:Applications:Utilities"
        let custom = ANACopyDestination.parse("Macintosh HD:Applications:Utilities")
        #expect(custom.wireFolderType == 0)
        let start = ANACopySessionStart(
            sessionID: 7,
            stats: ANACopyTransferStats(logicalBytes: 10, physicalBytes: 4096, itemCount: 1, forkCount: 1),
            destination: custom,
            topLevelItemName: "App"
        )
        let wire = ANACopyWireCodec.encodeSessionStart(start)
        let decoded = try ANACopyWireCodec.decodeSessionStart(wire)
        #expect(decoded.destination == .customPath("Macintosh HD:Applications:Utilities"))
    }

    @Test func metadataPacketExactBinaryOffsetsAndForkOrder() throws {
        var fxBytes = Data(repeating: 0, count: 16)
        fxBytes[0] = 0xAA
        fxBytes[15] = 0x55
        let item = ANACopyItem(
            name: "TeachText",
            dataFork: Data(repeating: 0x41, count: 1024),
            resourceFork: Data(repeating: 0x52, count: 4096),
            fileType: ANACopyItem.fourCC("APPL"),
            creator: ANACopyItem.fourCC("ttxt"),
            finderFlags: 0x2000,
            extendedFinderInfo: fxBytes,
            creationDateMac: 3_000_000_000,
            modificationDateMac: 3_000_000_500,
            backupDateMac: 0,
            isLocked: true
        )
        let meta = ANACopyMetadataPacket(
            sessionID: 0x0042,
            windowID: 1,
            packetIndex: 0,
            maxPacketIndex: 0,
            item: item,
            macName: item.name,
            directoryDepth: 2
        )
        let wire = ANACopyWireCodec.encodeMetadataPacket(meta, extended: false, includeChecksum: true)
        #expect(wire.count == ANACopyConstants.classicMetadataPayloadSize)

        // Verify exact binary offsets from `ARD Agent` `FUN_000157f0` / `FUN_0002c0ac` / `FUN_0001a518`:
        #expect(ANAWireCodec.readBE16(wire, at: 0x00) == 4)         // sub=4
        #expect(wire[0x34] == 1)                                    // isFile = 1
        #expect(ANAWireCodec.readBE32(wire, at: 0x36) == 0x4150_504C) // 'APPL'
        #expect(ANAWireCodec.readBE32(wire, at: 0x3A) == 0x7474_7874) // 'ttxt'
        #expect(ANAWireCodec.readBE16(wire, at: 0x3E) == 0x2000)    // hasBundle
        #expect(ANAWireCodec.readBE32(wire, at: 0x46) == 4096)      // Resource Fork length @ +0x46!
        #expect(ANAWireCodec.readBE32(wire, at: 0x4A) == 1024)      // Data Fork length @ +0x4A!
        #expect(ANAWireCodec.readBE32(wire, at: 0x4E) == 3_000_000_000)
        #expect(ANAWireCodec.readBE32(wire, at: 0x52) == 3_000_000_500)
        #expect(wire[0x6A] == 0x01)                                 // locked bit
        #expect(ANAWireCodec.readBE16(wire, at: 0x6C) == 2)         // depth

        // Verify `FUN_00019afc` checksum verification round-trip.
        let embeddedSum = ANAWireCodec.readBE16(wire, at: 0x04)
        #expect(embeddedSum != 0)
        var zeroed = wire
        ANAWireCodec.writeBE16(&zeroed, at: 0x04, 0)
        #expect(ANACopyWireCodec.computeBlockChecksum(zeroed) == embeddedSum)

        let decoded = try ANACopyWireCodec.decodeMetadataPacket(wire)
        #expect(decoded.name == "TeachText")
        #expect(decoded.isDirectory == false)
        #expect(decoded.resourceForkLength == 4096)
        #expect(decoded.dataForkLength == 1024)
        #expect(decoded.directoryDepth == 2)
    }

    @Test func quitApplicationsWireCodec() throws {
        // Authentic ANA 4.0 Admin (`Network_Assistant.pef` `FUN_1003a7d8`) sends 0-byte 0x41 payload.
        let req = ANAQuitApplicationsWireCodec.encodeRequest(.allApplications)
        #expect(req.isEmpty)

        var okBody = Data()
        okBody.append(0x00)
        okBody.append(0x00)
        #expect(try ANAQuitApplicationsWireCodec.decodeReplyStatus(okBody) == .ok)

        var modalBody = Data()
        modalBody.append(0x00)
        modalBody.append(0x0E)
        let modalStatus = try ANAQuitApplicationsWireCodec.decodeReplyStatus(modalBody)
        #expect(ANAQuitApplicationsStatus(rawValue: modalStatus.rawValue) == .modalDialogOpen)
    }

    // MARK: - End-to-End Loopback Tests (DDP & UDP)

    @Test func dualForkPushOverAppleTalkDDPWithChecksumAndProgress() async throws {
        let lan = VirtualEthernet()
        let adminNode = lan.node(1)
        let macNode = lan.node(2)
        defer {
            adminNode.close()
            macNode.close()
        }
        _ = try await adminNode.start()
        _ = try await macNode.start()

        let agent = ANAMockClientAgent(
            node: macNode,
            configuration: ANAMockClientAgent.Configuration(
                computerName: "AfterTalk-922",
                password: "xyzzy",
                authProfile: .classicANA4
            )
        )
        let addr = try await agent.startDDP()
        defer { Task { await agent.stop() } }

        let endpoint = ANAClientEndpoint(
            name: "AfterTalk-922",
            nbpType: ANAConstants.primaryNBPType,
            zone: "*",
            address: addr,
            interface: "mock"
        )
        let session = try await ANAClient.connect(to: endpoint, using: adminNode, password: "xyzzy")
        defer { Task { await session.disconnect() } }

        // Build a multi-chunk dual-fork Classic Mac app (> 10 KB data + > 6 KB resource fork -> multi-window on 512B DDP!).
        var dataFork = Data(count: 13_500)
        for i in 0..<dataFork.count { dataFork[i] = UInt8((i * 7 + 3) & 0xFF) }
        var rsrcFork = Data(count: 6_200)
        for i in 0..<rsrcFork.count { rsrcFork[i] = UInt8((i * 13 + 9) & 0xFF) }

        let appItem = ANACopyItem(
            name: "ClassicDemoApp",
            dataFork: dataFork,
            resourceFork: rsrcFork,
            fileType: ANACopyItem.fourCC("APPL"),
            creator: ANACopyItem.fourCC("DEMO"),
            finderFlags: 0x2000,
            creationDateMac: 3_100_000_000,
            modificationDateMac: 3_100_000_123,
            isLocked: false
        )

        let recorder = ProgressRecorder()
        let result = try await session.copyItem(
            appItem,
            to: .desktop,
            conflictPolicy: .replace,
            copyAndOpen: true,
            includeChecksum: true,
            onProgress: { recorder.record($0) }
        )

        #expect(result.itemsCopied == 1)
        #expect(result.totalDataForkBytes == UInt64(dataFork.count))
        #expect(result.totalResourceForkBytes == UInt64(rsrcFork.count))
        #expect(result.openedAfterCopy == true)
        #expect(result.retransmittedPackets == 0)

        let progressEvents = recorder.snapshot()
        #expect(progressEvents.first?.phase == .connecting)
        #expect(progressEvents.last?.phase == .completed)
        #expect(progressEvents.last?.bytesTransferred == UInt64(dataFork.count + rsrcFork.count))

        let log = await agent.snapshotLog()
        #expect(log.copiedTransfers.count == 1)
        let received = try #require(log.copiedTransfers.first)
        #expect(received.destination == .desktop)
        #expect(received.copyAndOpen == true)
        #expect(received.items.count == 1)
        #expect(received.items[0].name == "ClassicDemoApp")
        #expect(received.items[0].dataFork == dataFork)
        #expect(received.items[0].resourceFork == rsrcFork)
        #expect(received.items[0].fileType == ANACopyItem.fourCC("APPL"))
        #expect(received.items[0].creator == ANACopyItem.fourCC("DEMO"))
        #expect(received.items[0].finderFlags == 0x2000)

        // Copy and Open should have made the app frontmost on the mock workstation!
        let desktop = await agent.currentDesktopState()
        #expect(desktop.frontmostApplication == "ClassicDemoApp")
    }

    @Test func udpSelectiveNACKRetransmissionAndNestedFolderCopy() async throws {
        let agent = ANAMockClientAgent(
            configuration: ANAMockClientAgent.Configuration(
                computerName: "PowerMac G4",
                username: "admin",
                password: "secret",
                authProfile: .ard12DHEX
            )
        )
        // Drop packet 0 & packet 3 in window 2 (first data window) and packet 1 in window 3
        // to force authentic 0x02 sub=0x3D status=0x12 NACK selective bitmask retransmission!
        await agent.setCopyQuitConfig(ANAMockCopyQuitConfig(
            dropOncePackets: [
                ANAMockDropKey(windowID: 2, packetIndex: 0),
                ANAMockDropKey(windowID: 2, packetIndex: 3),
                ANAMockDropKey(windowID: 3, packetIndex: 1),
            ]
        ))
        let port = try await agent.startUDP(bindHost: "127.0.0.1", port: 0)
        defer { Task { await agent.stop() } }

        let session = try await ANAClient.connectUDP(
            host: "127.0.0.1",
            port: port,
            username: "admin",
            password: "secret"
        )
        defer { Task { await session.disconnect() } }

        var payloadA = Data(count: 7_500)
        for i in 0..<payloadA.count { payloadA[i] = UInt8((i * 5 + 1) & 0xFF) }
        var rsrcA = Data(count: 3_200)
        for i in 0..<rsrcA.count { rsrcA[i] = UInt8((i * 11 + 2) & 0xFF) }

        let folder = ANACopyItem(
            directoryName: "LabBundle",
            children: [
                ANACopyItem(
                    name: "Readme.txt",
                    dataFork: payloadA,
                    resourceFork: rsrcA,
                    fileType: ANACopyItem.fourCC("TEXT"),
                    creator: ANACopyItem.fourCC("ttxt")
                ),
                ANACopyItem(
                    directoryName: "Subfolder",
                    children: [
                        ANACopyItem(
                            name: "Notes",
                            dataFork: Data("Hello Mac OS 9!".utf8),
                            fileType: ANACopyItem.fourCC("TEXT"),
                            creator: ANACopyItem.fourCC("ttxt")
                        ),
                    ]
                ),
            ]
        )

        let res = try await session.copyItem(folder, to: .documents, conflictPolicy: .replace)
        #expect(res.itemsCopied == 4)
        // Windows: 1 = LabBundle dir meta, 2 = Readme meta (pkt 0 dropped -> 1 retx), 3 = Readme data (pkt 1 dropped -> 1 retx)...
        // Wait: window 2 is Readme meta (only pkt 0 exists), window 3 is Readme data (6 packets -> pkt 1 dropped)!
        #expect(res.retransmittedPackets >= 2)

        let log = await agent.snapshotLog()
        let xfer = try #require(log.copiedTransfers.first)
        #expect(xfer.destination == .documents)
        #expect(xfer.items.count == 1)
        #expect(xfer.items[0].name == "LabBundle")
        #expect(xfer.items[0].isDirectory == true)
        #expect(xfer.items[0].children.count == 2)
        #expect(xfer.items[0].children[0].dataFork == payloadA)
        #expect(xfer.items[0].children[0].resourceFork == rsrcA)
        #expect(xfer.items[0].children[1].name == "Subfolder")
        #expect(xfer.items[0].children[1].children.first?.dataFork == Data("Hello Mac OS 9!".utf8))
    }

    @Test("Copies started at the same time on one session all arrive")
    func simultaneousCopies() async throws {
        let agent = ANAMockClientAgent(
            configuration: ANAMockClientAgent.Configuration(computerName: "BusyMac", password: "xyzzy", authProfile: .classicANA4)
        )
        let port = try await agent.startUDP(bindHost: "127.0.0.1", port: 0)
        defer { Task { await agent.stop() } }
        let session = try await ANAClient.connectUDP(host: "127.0.0.1", port: port, name: "BusyMac", password: "xyzzy")
        defer { Task { await session.disconnect() } }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for number in 1...4 {
                group.addTask {
                    let item = ANACopyItem(name: "File \(number)", dataFork: Data(repeating: UInt8(number), count: 9_000))
                    let result = try await session.copyItem(item, to: .desktop)
                    #expect(result.itemsCopied == 1)
                }
            }
            try await group.waitForAll()
        }
        let copied = await agent.snapshotLog().copiedTransfers.flatMap(\.items)
        #expect(Set(copied.map(\.name)) == ["File 1", "File 2", "File 3", "File 4"])
        #expect(copied.allSatisfy { $0.dataFork.count == 9_000 && Set($0.dataFork).count == 1 })
    }

    @Test("Files with long names in one folder all arrive under names that a Mac can store")
    func longNames() async throws {
        let agent = ANAMockClientAgent(
            configuration: ANAMockClientAgent.Configuration(computerName: "Mac", password: "xyzzy", authProfile: .classicANA4)
        )
        let port = try await agent.startUDP(bindHost: "127.0.0.1", port: 0)
        defer { Task { await agent.stop() } }
        let session = try await ANAClient.connectUDP(host: "127.0.0.1", port: port, name: "Mac", password: "xyzzy")
        defer { Task { await session.disconnect() } }
        let folder = ANACopyItem(directoryName: "Reports", children: (1...3).map {
            ANACopyItem(name: "Quarterly report for the board of directors \($0).txt", dataFork: Data([UInt8($0)]))
        })
        _ = try await session.copyItem(folder, to: .desktop)
        let files = try #require(await agent.snapshotLog().copiedTransfers.first?.items.first?.children)
        #expect(Set(files.map(\.name)).count == 3)
        #expect(files.allSatisfy { $0.name.count == 31 && $0.name.hasSuffix(".txt") })
    }

    @Test func conflictPolicyCancelAskAndReplace() async throws {
        let agent = ANAMockClientAgent(
            configuration: ANAMockClientAgent.Configuration(
                computerName: "ConflictMac",
                password: "xyzzy",
                authProfile: .classicANA4
            )
        )
        await agent.setCopyQuitConfig(ANAMockCopyQuitConfig(existingItemNames: ["ExistingDoc"]))
        let port = try await agent.startUDP(bindHost: "127.0.0.1", port: 0)
        defer { Task { await agent.stop() } }

        let session = try await ANAClient.connectUDP(host: "127.0.0.1", port: port, name: "QuitMac", password: "xyzzy")
        defer { Task { await session.disconnect() } }

        let item = ANACopyItem(name: "ExistingDoc", dataFork: Data("new content".utf8))

        // 1. `.cancel` should abort via 0x0F sub=3 and throw remoteError(-5).
        do {
            _ = try await session.copyItem(item, to: .desktop, conflictPolicy: .cancel)
            Issue.record("Expected itemAlreadyExists (-5) error on .cancel policy")
        } catch let err as ANAClientError {
            if case .remoteError(let code, _) = err {
                #expect(code.rawValue == ANACopyErrorCode.itemAlreadyExists.rawValue)
            } else {
                Issue.record("Unexpected error: \(err)")
            }
        }
        let afterCancelLog = await agent.snapshotLog()
        #expect(afterCancelLog.abortedCopyTransferCount == 1)
        #expect(afterCancelLog.copiedTransfers.isEmpty)

        // 2. `.ask` returning `.replace` should proceed and succeed with replacedExisting = true.
        let replacedRes = try await session.copyItem(
            item,
            to: .desktop,
            conflictPolicy: .ask,
            conflictHandler: { name in
                #expect(name == "ExistingDoc")
                return .replace
            }
        )
        #expect(replacedRes.replacedExisting == true)
        #expect(replacedRes.itemsCopied == 1)
    }

    @Test func quitApplicationsSuccessAndErrorModes() async throws {
        let agent = ANAMockClientAgent(
            configuration: ANAMockClientAgent.Configuration(
                computerName: "QuitMac",
                password: "xyzzy",
                authProfile: .classicANA4
            )
        )
        let port = try await agent.startUDP(bindHost: "127.0.0.1", port: 0)
        defer { Task { await agent.stop() } }

        let session = try await ANAClient.connectUDP(host: "127.0.0.1", port: port, name: "QuitMac", password: "xyzzy")
        defer { Task { await session.disconnect() } }

        // Launch an app first so we verify Quit Applications returns frontmost to Finder.
        _ = try await session.openApplication("SimpleText")
        let before = await agent.currentDesktopState()
        #expect(before.frontmostApplication == "SimpleText")

        let quitResult = try await session.quitApplications()
        #expect(quitResult.statusCode == 0)
        #expect(quitResult.computerName == "QuitMac")

        let after = await agent.currentDesktopState()
        #expect(after.frontmostApplication == "Finder")
        let log = await agent.snapshotLog()
        #expect(log.quitApplicationsCount == 1)

        // Inject modal-dialog-open (0x000E) error and verify authentic status mapping.
        await agent.setCopyQuitConfig(ANAMockCopyQuitConfig(
            forcedQuitStatus: ANAStatusCode(rawValue: ANAQuitApplicationsStatus.modalDialogOpen.rawValue)
        ))
        do {
            _ = try await session.quitApplications()
            Issue.record("Expected modalDialogOpen error")
        } catch let err as ANAClientError {
            if case .remoteError(let code, let detail) = err {
                #expect(code.rawValue == 0x000E)
                #expect(detail.lowercased().contains("modal dialog"))
            } else {
                Issue.record("Unexpected error: \(err)")
            }
        }
    }

    @Test("A folder's files are read when they are sent, and links that could loop are left out", .timeLimit(.minutes(1)))
    func localFolder() async throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("ana-folder-\(UUID().uuidString)")
        try files.createDirectory(at: folder.appendingPathComponent("Sub"), withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        try Data("one".utf8).write(to: folder.appendingPathComponent("One"))
        try files.createSymbolicLink(at: folder.appendingPathComponent("Sub/Loop"), withDestinationURL: folder)
        try files.createSymbolicLink(at: folder.appendingPathComponent("Gone"), withDestinationURL: folder.appendingPathComponent("missing"))
        try files.createSymbolicLink(at: folder.appendingPathComponent("Link"), withDestinationURL: folder.appendingPathComponent("One"))
        #expect(mkfifo(folder.appendingPathComponent("Pipe").path, 0o600) == 0)
        // Only an AppleDouble file belongs to another one. A Mac can have files of its own with such a name.
        try Data([0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00]).write(to: folder.appendingPathComponent("._One"))
        try Data("real".utf8).write(to: folder.appendingPathComponent("._Real"))

        let item = try ANACopyItem.load(fromLocalPath: folder.path)
        #expect(Set(item.children.map(\.name)) == ["One", "Link", "Sub", "._Real"])
        #expect(item.children.first { $0.name == "Sub" }?.children.isEmpty == true)
        let one = try #require(item.children.first { $0.name == "One" })
        #expect(one.dataFork.isEmpty && one.dataForkSize == 3)
        #expect(try await one.loadedDataFork() == Data("one".utf8))
        let link = try #require(item.children.first { $0.name == "Link" })
        #expect(try await link.loadedDataFork() == Data("one".utf8))

        // The workstation was told three bytes, so other content must not be sent.
        try Data("longer".utf8).write(to: folder.appendingPathComponent("One"))
        await #expect(throws: ANAClientError.self) { _ = try await one.loadedDataFork() }
    }

    #if os(Linux)
    @Test("A tool that hangs is ended, and only a successful one gives output", .timeLimit(.minutes(1)))
    func toolTimeout() async {
        let (slow, fine, failed) = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: (
                    ANAHostScreenCapture.runCommandStdout("/bin/sleep", args: ["50"], timeout: 0.2),
                    ANAHostScreenCapture.runCommandStdout("/bin/echo", args: ["hi"]),
                    ANAHostScreenCapture.runCommandStdout("/bin/sh", args: ["-c", "echo hi; exit 3"])
                ))
            }
        }
        #expect(slow == nil)
        #expect(fine == Data("hi\n".utf8))
        #expect(failed == nil)
    }
    #endif

    @Test func localFileLoaderReadsAppleDoubleSidecar() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ana-copy-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fileURL = tmpDir.appendingPathComponent("SampleDoc")
        let sidecarURL = tmpDir.appendingPathComponent("._SampleDoc")

        let dataFork = Data("Classic Mac dual-fork text".utf8)
        let rsrcFork = Data(repeating: 0xAB, count: 256)
        var finderData = Data(repeating: 0, count: 32)
        ANAWireCodec.writeBE32(&finderData, at: 0, ANACopyItem.fourCC("TEXT"))
        ANAWireCodec.writeBE32(&finderData, at: 4, ANACopyItem.fourCC("ttxt"))
        ANAWireCodec.writeBE16(&finderData, at: 8, 0x0100)

        try dataFork.write(to: fileURL)
        let adBytes = AppleDouble.build(finderInfo: finderData, resourceFork: rsrcFork)
        try adBytes.write(to: sidecarURL)

        let loaded = try ANACopyItem.load(fromLocalPath: fileURL.path)
        #expect(loaded.name == "SampleDoc")
        #expect(loaded.dataFork == dataFork)
        #expect(loaded.resourceFork == rsrcFork)
        #expect(loaded.fileType == ANACopyItem.fourCC("TEXT"))
        #expect(loaded.creator == ANACopyItem.fourCC("ttxt"))
        #expect(loaded.finderFlags == 0x0100)
    }
}
