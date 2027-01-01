// A2BootTests.swift
// NetBootServerTests
//
// Comprehensive unit and loopback AppleTalk NBP + ATP + AFP 1.1/2.0 tests for
// Apple IIgs and Apple IIe Workstation Card diskless NetBoot (`a2boot`).
//
// Verified against:
// - *Inside AppleTalk, Second Edition* (1990), Ch. 7 (NBP), Ch. 9 (ATP), Ch. 13 (AFP 1.1/2.0, ProDOS Info, HasConfigInfo)
// - Netatalk `contrib/a2boot/a2boot.c` & `contrib/a2boot/meson.build`
// - Apple //e Workstation Card `NetBoot_LC.s` (Michael Guidero)

import Foundation
import Testing
import AppleTalkCore
import AFPServer
import NetBootServer
import Utilities

// MARK: - 1. Wire Protocol, NBP Names & Stage 0–2 Framing Unit Tests

@Suite("a2boot Wire Codec & Block Store Tests")
struct A2BootWireTests {

    @Test("NBP entity type strings and 32-byte NBP field limits match AppleShare / Netatalk a2boot")
    func testNBPEntityNames() {
        #expect(A2BootConstants.nbpTypeIIgs == "Apple //gs")
        #expect(A2BootConstants.nbpTypeIIe == "Apple //e Boot")
        #expect(A2BootConstants.nbpTypeProDOS16Image == "ProDOS16 Image")
        #expect(A2BootConstants.blockSize == 512)
        #expect(A2BootConstants.defaultSocket == 3)

        #expect(A2BootFileKind.proDOS16BootBlocks.rawValue == 0x01)
        #expect(A2BootFileKind.proDOS16BootBlocks.nbpType == "Apple //gs")
        #expect(A2BootFileKind.appleIIeBootBlocks.rawValue == 0x02)
        #expect(A2BootFileKind.appleIIeBootBlocks.nbpType == "Apple //e Boot")
        #expect(A2BootFileKind.proDOS16Image.rawValue == 0x03)
        #expect(A2BootFileKind.proDOS16Image.nbpType == "ProDOS16 Image")

        // Inside AppleTalk Ch. 7 p. 7-5: NBP entity type fields must be <= 32 bytes.
        for kind in A2BootFileKind.allCases {
            #expect(!kind.nbpType.utf8.isEmpty)
            #expect(kind.nbpType.utf8.count <= 32)
        }
    }

    @Test("ATP TReq user bytes encode 16-bit 6502 little-endian block numbers and never set EOM on TReq")
    func testRequestUserBytesAndATPFraming() throws {
        // Block 258 (0x0102) -> userBytes = [0x03, 0x02, 0x01, 0x00], offset = 258 * 512 = 132,096
        let req = A2BootRequest(kind: .proDOS16Image, blockNumber: 0x0102)
        #expect(req.userBytes == 0x0302_0100) // kind, block low byte, block high byte, 0
        #expect(req.fileOffset == 132_096)

        // ALO TReq (matches NetBoot_LC.s ATP flags = $00)
        let aloPkt = req.encodeATPPacket(transactionID: 0x1234, exactlyOnce: false, bitmap: 0x01)
        #expect(aloPkt.count == 8)
        #expect(aloPkt[0] == 0x40) // TReq, ALO, EOM MUST be 0!
        #expect(aloPkt[1] == 0x01) // bitmap bit 0
        #expect(aloPkt[2] == 0x12)
        #expect(aloPkt[3] == 0x34)
        #expect(Array(aloPkt[4..<8]) == [0x03, 0x02, 0x01, 0x00])

        // XO TReq (ctrl = 0x60, never 0x70!)
        let xoPkt = req.encodeATPPacket(transactionID: 0xABCD, exactlyOnce: true, bitmap: 0x01)
        #expect(xoPkt[0] == 0x60)

        let parsedHeader = try #require(ATPHeader(data: xoPkt))
        #expect(parsedHeader.isRequest)
        #expect(parsedHeader.isExactlyOnce)
        #expect(!parsedHeader.isEndOfMessage)
        #expect(parsedHeader.transactionID == 0xABCD)
        let roundTripped = A2BootRequest(atp: parsedHeader)
        #expect(roundTripped == req)
    }

    @Test("ATP TResp user bytes place status OK (0x00) / EOF (0x01) in byte 0 with 512B ProDOS block payload")
    func testResponseEncodingAndParsing() throws {
        // 1. Full 512-byte OK block
        let blockPayload = Data((0..<512).map { UInt8(($0 * 7 + 3) & 0xFF) })
        let okResp = A2BootResponse.block(blockPayload)
        let okPkt = okResp.encodeATPPacket(transactionID: 0x0042)
        #expect(okPkt.count == 520) // 8B ATP header + 512B block (<= 586B DDP max)
        #expect(okPkt[0] == 0x90)   // TResp | EOM
        #expect(okPkt[1] == 0x00)   // seq 0
        #expect(okPkt[2] == 0x00)
        #expect(okPkt[3] == 0x42)
        #expect(Array(okPkt[4..<8]) == [0x00, 0x00, 0x00, 0x00]) // TL_OK in byte 0
        let parsedOK = try #require(A2BootResponse.parse(atpPacket: okPkt))
        #expect(parsedOK.isEOF == false)
        #expect(parsedOK.payload == blockPayload)

        // 2. EOF with partial trailing bytes zero-padded to 512B
        let partial = Data([0xDE, 0xAD, 0xBE, 0xEF])
        let eofResp = A2BootResponse.eof(partialData: partial)
        let eofPkt = eofResp.encodeATPPacket(transactionID: 0x0043)
        #expect(eofPkt.count == 520)
        #expect(Array(eofPkt[4..<8]) == [0x01, 0x00, 0x00, 0x00]) // TL_EOF in byte 0 (NetBoot_LC.s: lda Status)
        let parsedEOF = try #require(A2BootResponse.parse(atpPacket: eofPkt))
        #expect(parsedEOF.isEOF == true)
        #expect(parsedEOF.payload.count == 512)
        #expect(Array(parsedEOF.payload.prefix(4)) == [0xDE, 0xAD, 0xBE, 0xEF])
        #expect(parsedEOF.payload.dropFirst(4).allSatisfy { $0 == 0 })

        // 3. Invalid boot kind returns TL_EOF + Pascal string "Bad request!"
        let badResp = A2BootResponse.badRequest(message: A2BootConstants.badRequestMessage)
        let badPkt = badResp.encodeATPPacket(transactionID: 0x0044)
        let parsedBad = try #require(A2BootResponse.parse(atpPacket: badPkt))
        #expect(parsedBad.isEOF == true)
        #expect(parsedBad.payload[0] == UInt8(A2BootConstants.badRequestMessage.utf8.count))
        let msgBytes = parsedBad.payload[1..<(1 + Int(parsedBad.payload[0]))]
        #expect(String(decoding: msgBytes, as: UTF8.self) == "Bad request!")
    }

    @Test("A2BootBlockStore discovers Netatalk-escaped & standard Stage 0–2 boot files and slices blocks accurately")
    func testBlockStoreDiscoveryAndChunking() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-a2boot-store-\(UUID().uuidString)", isDirectory: true)
        let subDir = tmpDir.appendingPathComponent("a2boot", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let gsBlocks = Data((0..<1024).map { UInt8($0 & 0xFF) })           // 2 exact blocks
        let iieBlocks = Data((0..<1200).map { UInt8(($0 * 3) & 0xFF) })    // 2 full + 176B partial tail
        let p16Image = Data((0..<2560).map { UInt8(($0 * 5 + 1) & 0xFF) }) // 5 exact blocks

        try gsBlocks.write(to: subDir.appendingPathComponent("ProDOS16 Boot Blocks"))
        // Netatalk CAP/hex-escaped slash name from contrib/a2boot/meson.build
        try iieBlocks.write(to: subDir.appendingPathComponent("Apple :2f:2fe Boot Blocks"))
        try p16Image.write(to: subDir.appendingPathComponent("ProDOS16 Image"))

        let store = A2BootBlockStore.load(fromDirectory: tmpDir)
        #expect(store.registeredNBPTypes == ["Apple //gs", "Apple //e Boot", "ProDOS16 Image"])
        #expect(store.metadata.count == 3)
        #expect(store.metadata.first(where: { $0.kind == .proDOS16BootBlocks })?.blockCount == 2)
        #expect(store.metadata.first(where: { $0.kind == .appleIIeBootBlocks })?.blockCount == 3)
        #expect(store.metadata.first(where: { $0.kind == .proDOS16Image })?.blockCount == 5)

        // Exact-multiple file: block 0 OK, block 1 OK, block 2 EOF (empty)
        #expect(store.handle(request: A2BootRequest(kind: .proDOS16BootBlocks, blockNumber: 0)) == .block(gsBlocks.subdata(in: 0..<512)))
        #expect(store.handle(request: A2BootRequest(kind: .proDOS16BootBlocks, blockNumber: 1)) == .block(gsBlocks.subdata(in: 512..<1024)))
        #expect(store.handle(request: A2BootRequest(kind: .proDOS16BootBlocks, blockNumber: 2)) == .eof(partialData: Data()))

        // Non-multiple file: block 2 returns EOF with 176-byte tail
        #expect(store.handle(request: A2BootRequest(kind: .appleIIeBootBlocks, blockNumber: 2)) == .eof(partialData: iieBlocks.subdata(in: 1024..<1200)))

        // Unknown boot kind 0x09 returns badRequest
        let badReq = A2BootRequest(atp: ATPHeader(control: ATPPacketBuilder.requestControl, bitmapOrSeq: 1, transactionID: 1, userBytes: 0x0900_0000))
        #expect(store.handle(request: badReq) == .badRequest(message: A2BootConstants.badRequestMessage))
    }
}

// MARK: - 2. End-to-End Loopback AppleTalk NBP + ATP + Paired AFP Tests

@Suite("a2boot Loopback AppleTalk NBP & ATP Tests")
struct A2BootLoopbackTests {

    @Test("End-to-end NBP discovery and ALO + XO ATP Stage 0–2 boot-block fetch over LToUDP bus")
    func testLoopbackNBPAndATPBootFetch() async throws {
        let gsStage1 = Data((0..<1024).map { UInt8(($0 + 0x11) & 0xFF) })     // 2 blocks
        let iieBlocks = Data((0..<2048).map { UInt8(($0 * 3 + 7) & 0xFF) })  // 4 blocks
        let p16Image = Data((0..<3584).map { UInt8(($0 * 11 + 5) & 0xFF) })  // 7 blocks

        let preloaded = A2BootBlockStore(files: [
            .proDOS16BootBlocks: gsStage1,
            .appleIIeBootBlocks: iieBlocks,
            .proDOS16Image: p16Image,
        ])

        let bus = LToUDPPacketBus()
        let serverIO = LToUDPService(isServerNode: true, preferredNode: 190, probeCount: 1, probeInterval: .milliseconds(5), bus: bus)
        let clientIO = LToUDPService(isServerNode: false, preferredNode: 45, probeCount: 1, probeInterval: .milliseconds(5), bus: bus)

        let server = A2BootServer(
            io: serverIO,
            interface: "ltoudp://a2boot-test",
            ownsIO: true,
            configuration: A2BootConfiguration(
                isEnabled: true,
                appleTalkInterface: "ltoudp://a2boot-test",
                serverName: "Apple2BootSrv",
                zone: "*",
                socket: A2BootConstants.defaultSocket
            ),
            preloadedStore: preloaded
        )

        let srvAddr = try await server.start()
        #expect(srvAddr.socket == A2BootConstants.defaultSocket)

        try await clientIO.open(interface: "ltoudp://a2boot-test", promiscuous: true)
        let clientSocket: UInt8 = 0x42
        let clientAddr = AppleTalkAddress(network: srvAddr.network, node: 45, socket: clientSocket)
        try await clientIO.setLocalAddress(network: clientAddr.network, node: clientAddr.node)

        defer {
            Task {
                await server.stop()
                await clientIO.close()
            }
        }

        // 1. Verify NBP LkUp discovers all three Apple II boot entities on socket 3 with distinct enumerators.
        for (nbpID, targetType) in [(UInt8(1), "Apple //gs"), (UInt8(2), "Apple //e Boot"), (UInt8(3), "ProDOS16 Image")] {
            let lkup = NBPBuilder.lookupPacket(
                object: "=",
                type: targetType,
                zone: "*",
                id: nbpID,
                address: clientAddr
            )
            try await clientIO.sendDDP(
                destination: AppleTalkAddress(network: srvAddr.network, node: 0xFF, socket: NBPConstants.nisSocket),
                sourceSocket: clientSocket,
                protocolType: DDPConstants.protocolNBP,
                payload: lkup
            )
            var found: NBPTuple? = nil
            let deadline = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < deadline {
                if let dgm = try await clientIO.readDDP(),
                   dgm.protocolType == DDPConstants.protocolNBP,
                   let first = NBPParser.parseLookupReply(dgm.payload).first {
                    found = first
                    break
                }
                try await Task.sleep(for: .milliseconds(2))
            }
            let tuple = try #require(found, "Expected NBP LkUp-Reply for type '\(targetType)'")
            #expect(tuple.object == "Apple2BootSrv")
            #expect(tuple.type == targetType)
            #expect(tuple.socket == A2BootConstants.defaultSocket)
            #expect(tuple.node == srvAddr.node)
        }

        // 2. Fetch Apple IIgs Stage 1 (`ProDOS16 Boot Blocks`, ALO) -> byte-exact 1,024B
        let (fetchedGS1, gs1Count) = try await A2BootClient.fetchFile(
            io: clientIO,
            localSocket: clientSocket,
            server: srvAddr,
            kind: .proDOS16BootBlocks,
            exactlyOnce: false
        )
        #expect(gs1Count == 2)
        #expect(fetchedGS1 == gsStage1)

        // 3. Fetch Apple //e Boot Blocks (ALO, mirroring NetBoot_LC.s) -> byte-exact 2,048B
        let (fetchedIIe, iieCount) = try await A2BootClient.fetchFile(
            io: clientIO,
            localSocket: clientSocket,
            server: srvAddr,
            kind: .appleIIeBootBlocks,
            exactlyOnce: false
        )
        #expect(iieCount == 4)
        #expect(fetchedIIe == iieBlocks)

        // 4. Fetch Apple IIgs Stage 2 (`ProDOS16 Image`, XO + TRel) -> byte-exact 3,584B
        let (fetchedP16, p16Count) = try await A2BootClient.fetchFile(
            io: clientIO,
            localSocket: clientSocket,
            server: srvAddr,
            kind: .proDOS16Image,
            exactlyOnce: true
        )
        #expect(p16Count == 7)
        #expect(fetchedP16 == p16Image)

        // 5. Verify XO duplicate TReq replays cached TResp without double-counting blocksServed!
        let beforeSnap = await server.snapshot()
        #expect(beforeSnap.blocksServed == 13) // 2 + 4 + 7
        #expect(beforeSnap.completedBoots == 3)

        let dupTID: UInt16 = 0x55AA
        let xoReq = A2BootRequest(kind: .proDOS16BootBlocks, blockNumber: 0)
            .encodeATPPacket(transactionID: dupTID, exactlyOnce: true, bitmap: 0x01)
        // Send identical XO TReq twice without sending TRel in between
        for _ in 0..<2 {
            try await clientIO.sendDDP(
                destination: srvAddr,
                sourceSocket: clientSocket,
                protocolType: DDPConstants.protocolATP,
                payload: xoReq
            )
            var gotReply = false
            let deadline = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < deadline {
                if let dgm = try await clientIO.readDDP(),
                   dgm.protocolType == DDPConstants.protocolATP,
                   let parsed = A2BootResponse.parse(atpPacket: dgm.payload),
                   parsed.header.transactionID == dupTID {
                    #expect(!parsed.isEOF)
                    #expect(parsed.payload == gsStage1.subdata(in: 0..<512))
                    gotReply = true
                    break
                }
                try await Task.sleep(for: .milliseconds(2))
            }
            #expect(gotReply)
        }
        // Send TRel to free server RspCB
        let trel = ATPPacketBuilder.releasePacket(transactionID: dupTID)
        try await clientIO.sendDDP(
            destination: srvAddr,
            sourceSocket: clientSocket,
            protocolType: DDPConstants.protocolATP,
            payload: trel
        )
        try await Task.sleep(for: .milliseconds(25))

        let afterDupSnap = await server.snapshot()
        #expect(afterDupSnap.blocksServed == 14) // Incremented ONCE, not twice!
    }

    @Test("NetBootServerCoordinator shares one AppleTalk transport for a2boot + paired AFP 1.1/2.0 server")
    func testCoordinatorApple2StandaloneWithSharedMultiplexer() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-a2coord-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let gsBoot = Data((0..<1024).map { UInt8(($0 * 9 + 2) & 0xFF) })
        try gsBoot.write(to: tmpDir.appendingPathComponent("ProDOS16 Boot Blocks"))
        try Data("HELLO FROM PRODOS".utf8).write(to: tmpDir.appendingPathComponent("PRODOS"))

        let bus = LToUDPPacketBus()
        let serverIO = LToUDPService(isServerNode: true, preferredNode: 195, probeCount: 1, probeInterval: .milliseconds(5), bus: bus)
        let clientIO = LToUDPService(isServerNode: false, preferredNode: 52, probeCount: 1, probeInterval: .milliseconds(5), bus: bus)

        let config = try NetBootServerConfiguration.build(
            enablePowerPCNetBoot: false,
            imagesDirectoryPath: tmpDir.path,
            serverName: "Apple2Coord",
            enableApple2: true,
            apple2BootDirectoryPath: tmpDir.path,
            apple2Interface: "ltoudp://a2coord-test",
            apple2ServerName: "Apple2Coord",
            apple2EnableAFP: true,
            apple2AFPVolumeName: A2BootConstants.defaultAFPVolumeName,
            apple2AFPAllowGuest: true
        )

        let coordinator = NetBootServerCoordinator(
            configuration: config,
            appleTalkIOFactory: { iface in (serverIO, iface) }
        )

        let snap = try await coordinator.start()
        defer {
            Task {
                await coordinator.stop()
                await clientIO.close()
            }
        }

        // PowerPC subsystems must stay off in standalone Apple II mode!
        #expect(snap.tftp == nil)
        #expect(snap.bsdp == nil)
        #expect(snap.afpRunning == false)

        let a2Snap = try #require(snap.apple2)
        #expect(a2Snap.isRunning == true)
        #expect(a2Snap.afpRunning == true)
        #expect(a2Snap.registeredNBPTypes == ["Apple //gs"])

        try await clientIO.open(interface: "ltoudp://a2coord-test", promiscuous: true)
        let clientSock: UInt8 = 0x55
        try await clientIO.setLocalAddress(network: 0, node: 52)

        // Single wildcard NBP lookup `=:=@*` on the shared multiplexer must return BOTH
        // `Apple //gs` (socket 3) AND `AFPServer` (socket 250) from the same node!
        let lkup = NBPBuilder.lookupPacket(
            object: "=",
            type: "=",
            zone: "*",
            id: 9,
            address: AppleTalkAddress(network: 0, node: 52, socket: clientSock)
        )
        try await clientIO.sendDDP(
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
            sourceSocket: clientSock,
            protocolType: DDPConstants.protocolNBP,
            payload: lkup
        )

        var discovered: [NBPTuple] = []
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if let dgm = try await clientIO.readDDP(),
               dgm.protocolType == DDPConstants.protocolNBP {
                let tuples = NBPParser.parseLookupReply(dgm.payload)
                if !tuples.isEmpty {
                    discovered.append(contentsOf: tuples)
                    if discovered.contains(where: { $0.type == "Apple //gs" })
                        && discovered.contains(where: { $0.type == "AFPServer" }) {
                        break
                    }
                }
            }
            try await Task.sleep(for: .milliseconds(2))
        }

        let gsTuple = try #require(discovered.first(where: { $0.type == "Apple //gs" }))
        let afpTuple = try #require(discovered.first(where: { $0.type == "AFPServer" }))
        #expect(gsTuple.socket == A2BootConstants.defaultSocket)
        #expect(afpTuple.socket == 250)
        #expect(gsTuple.node == afpTuple.node)

        // Fetch ProDOS16 Boot Blocks via ATP from the discovered socket 3!
        let (downloaded, blocks) = try await A2BootClient.fetchFile(
            io: clientIO,
            localSocket: clientSock,
            server: AppleTalkAddress(network: gsTuple.network, node: gsTuple.node, socket: gsTuple.socket),
            kind: .proDOS16BootBlocks
        )
        #expect(blocks == 2)
        #expect(downloaded == gsBoot)
    }
    // MARK: - 3. Apple II AFP Credential Policy Tests (Issue #572)

    /// Send an ASP `SPGetStatus` (function 3) request over ATP and parse the advertised UAM list
    /// from the `FPGetSrvrInfo` reply (*Inside AppleTalk* Ch. 11 p. 11-26, Ch. 13 Fig. 13-11).
    private func fetchASPAdvertisedUAMs(
        clientIO: LToUDPService,
        clientSocket: UInt8,
        serverAddress: AppleTalkAddress,
        tid: UInt16
    ) async throws -> [String] {
        let getStatusReq = ATPPacketBuilder.requestPacket(
            transactionID: tid,
            userBytes: ATPHeader.userBytes(3, 0, 0, 0), // SPGetStatus = 3
            payload: Data(),
            exactlyOnce: false,
            bitmap: 0xFF
        )
        try await clientIO.sendDDP(
            destination: serverAddress,
            sourceSocket: clientSocket,
            protocolType: DDPConstants.protocolATP,
            payload: getStatusReq
        )

        var packetsBySeq: [UInt8: Data] = [:]
        var eomSeq: UInt8? = nil
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if let dgm = try await clientIO.readDDP(),
               dgm.protocolType == DDPConstants.protocolATP,
               let hdr = ATPHeader(data: dgm.payload),
               hdr.isResponse,
               hdr.transactionID == tid {
                packetsBySeq[hdr.bitmapOrSeq] = hdr.payload
                if hdr.isEndOfMessage { eomSeq = hdr.bitmapOrSeq }
                if let last = eomSeq, (0...last).allSatisfy({ packetsBySeq[$0] != nil }) {
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(2))
        }

        let lastSeq = try #require(eomSeq, "Expected ASP SPGetStatus reply from Apple II AFP server")
        var statusBlock = Data()
        for seq in 0...lastSeq {
            statusBlock.append(try #require(packetsBySeq[seq]))
        }
        // FPGetSrvrInfo header: 0..1 machineTypeOff, 2..3 afpVersionsOff, 4..5 uamsOff
        try #require(statusBlock.count >= 10)
        let uamsOffset = Int(UInt16(statusBlock[4]) << 8 | UInt16(statusBlock[5]))
        try #require(uamsOffset < statusBlock.count)
        let count = Int(statusBlock[uamsOffset])
        var cursor = uamsOffset + 1
        var uams: [String] = []
        for _ in 0..<count {
            try #require(cursor < statusBlock.count)
            let len = Int(statusBlock[cursor])
            cursor += 1
            try #require(cursor + len <= statusBlock.count)
            uams.append(String(decoding: statusBlock[cursor..<(cursor + len)], as: UTF8.self))
            cursor += len
        }
        return uams
    }

    @Test("Guest-enabled Apple II NetBoot with no custom credentials serves strictly No User Authent (no default netboot user)")
    func testApple2AFPGuestOnlyDoesNotRegisterDefaultFallback() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-a2guest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try Data(repeating: 0x55, count: 512).write(to: tmpDir.appendingPathComponent("ProDOS16 Boot Blocks"))

        let config = try NetBootServerConfiguration.build(
            enablePowerPCNetBoot: false,
            imagesDirectoryPath: tmpDir.path,
            serverName: "A2GuestOnly",
            enableApple2: true,
            apple2BootDirectoryPath: tmpDir.path,
            apple2Interface: "ltoudp://a2guest-test",
            apple2ServerName: "A2GuestOnly",
            apple2EnableAFP: true,
            apple2AFPVolumeName: A2BootConstants.defaultAFPVolumeName,
            apple2AFPAllowGuest: true
        )
        #expect(config.hasExplicitAFPCredentials == false)
        #expect(config.resolvedApple2AFPCredentials == nil)

        let bus = LToUDPPacketBus()
        let serverIO = LToUDPService(isServerNode: true, preferredNode: 196, probeCount: 1, probeInterval: .milliseconds(5), bus: bus)
        let clientIO = LToUDPService(isServerNode: false, preferredNode: 53, probeCount: 1, probeInterval: .milliseconds(5), bus: bus)

        let coordinator = NetBootServerCoordinator(
            configuration: config,
            appleTalkIOFactory: { iface in (serverIO, iface) }
        )
        let snap = try await coordinator.start()
        defer {
            Task {
                await coordinator.stop()
                await clientIO.close()
            }
        }

        let a2Snap = try #require(snap.apple2)
        #expect(a2Snap.afpRunning == true)

        try await clientIO.open(interface: "ltoudp://a2guest-test", promiscuous: true)
        try await clientIO.setLocalAddress(network: 0, node: 53)
        let uams = try await fetchASPAdvertisedUAMs(
            clientIO: clientIO,
            clientSocket: 0x56,
            serverAddress: AppleTalkAddress(network: 0, node: 196, socket: 250),
            tid: 0x1001
        )
        #expect(uams == ["No User Authent"])
    }

    @Test("Guest-disabled Apple II NetBoot without explicit non-default credentials fails with apple2AFPCredentialsRequired")
    func testApple2AFPGuestDisabledWithoutExplicitCredentialsThrows() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-a2nocred-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let invalidConfigs: [NetBootServerConfiguration] = [
            // 1. Default PowerPC fallback credentials (netboot/netboot)
            try NetBootServerConfiguration.build(
                enablePowerPCNetBoot: false,
                imagesDirectoryPath: tmpDir.path,
                enableApple2: true,
                apple2BootDirectoryPath: tmpDir.path,
                apple2Interface: "ltoudp://a2nocred-1",
                apple2EnableAFP: true,
                apple2AFPAllowGuest: false
            ),
            // 2. Explicit built-in default netboot/netboot on Apple II fields
            try NetBootServerConfiguration.build(
                enablePowerPCNetBoot: false,
                imagesDirectoryPath: tmpDir.path,
                enableApple2: true,
                apple2BootDirectoryPath: tmpDir.path,
                apple2Interface: "ltoudp://a2nocred-2",
                apple2EnableAFP: true,
                apple2AFPAllowGuest: false,
                apple2AFPUsername: NetBootServerDefaults.afpUsername,
                apple2AFPPassword: NetBootServerDefaults.afpPassword
            ),
            // 3. Custom Apple II username with missing password
            try NetBootServerConfiguration.build(
                enablePowerPCNetBoot: false,
                imagesDirectoryPath: tmpDir.path,
                enableApple2: true,
                apple2BootDirectoryPath: tmpDir.path,
                apple2Interface: "ltoudp://a2nocred-3",
                apple2EnableAFP: true,
                apple2AFPAllowGuest: false,
                apple2AFPUsername: "iigsuser",
                apple2AFPPassword: nil
            ),
            // 4. Custom top-level username with missing password
            try NetBootServerConfiguration.build(
                enablePowerPCNetBoot: false,
                imagesDirectoryPath: tmpDir.path,
                afpUsername: "iigsuser",
                afpPassword: nil,
                enableApple2: true,
                apple2BootDirectoryPath: tmpDir.path,
                apple2Interface: "ltoudp://a2nocred-4",
                apple2EnableAFP: true,
                apple2AFPAllowGuest: false
            ),
        ]

        for cfg in invalidConfigs {
            #expect(cfg.hasExplicitAFPCredentials == false)
            let bus = LToUDPPacketBus()
            let serverIO = LToUDPService(isServerNode: true, preferredNode: 197, probeCount: 1, probeInterval: .milliseconds(5), bus: bus)
            let coordinator = NetBootServerCoordinator(
                configuration: cfg,
                appleTalkIOFactory: { iface in (serverIO, iface) }
            )
            await #expect(throws: NetBootConfigError.apple2AFPCredentialsRequired) {
                _ = try await coordinator.start()
            }
        }
    }

    @Test("Guest-disabled Apple II NetBoot succeeds with explicit custom non-default credentials and omits Guest UAM")
    func testApple2AFPGuestDisabledWithExplicitCustomCredentialsSucceeds() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-a2auth-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try Data(repeating: 0xAA, count: 512).write(to: tmpDir.appendingPathComponent("ProDOS16 Boot Blocks"))

        let config = try NetBootServerConfiguration.build(
            enablePowerPCNetBoot: false,
            imagesDirectoryPath: tmpDir.path,
            serverName: "A2AuthOnly",
            enableApple2: true,
            apple2BootDirectoryPath: tmpDir.path,
            apple2Interface: "ltoudp://a2auth-test",
            apple2ServerName: "A2AuthOnly",
            apple2EnableAFP: true,
            apple2AFPVolumeName: A2BootConstants.defaultAFPVolumeName,
            apple2AFPAllowGuest: false,
            apple2AFPUsername: "iigsuser",
            apple2AFPPassword: "secret12"
        )
        #expect(config.hasExplicitAFPCredentials == true)
        #expect(config.resolvedApple2AFPCredentials?.username == "iigsuser")
        #expect(config.resolvedApple2AFPCredentials?.password == "secret12")

        let bus = LToUDPPacketBus()
        let serverIO = LToUDPService(isServerNode: true, preferredNode: 198, probeCount: 1, probeInterval: .milliseconds(5), bus: bus)
        let clientIO = LToUDPService(isServerNode: false, preferredNode: 54, probeCount: 1, probeInterval: .milliseconds(5), bus: bus)

        let coordinator = NetBootServerCoordinator(
            configuration: config,
            appleTalkIOFactory: { iface in (serverIO, iface) }
        )
        let snap = try await coordinator.start()
        defer {
            Task {
                await coordinator.stop()
                await clientIO.close()
            }
        }

        let a2Snap = try #require(snap.apple2)
        #expect(a2Snap.afpRunning == true)

        try await clientIO.open(interface: "ltoudp://a2auth-test", promiscuous: true)
        try await clientIO.setLocalAddress(network: 0, node: 54)
        let uams = try await fetchASPAdvertisedUAMs(
            clientIO: clientIO,
            clientSocket: 0x57,
            serverAddress: AppleTalkAddress(network: 0, node: 198, socket: 250),
            tid: 0x1002
        )
        #expect(uams == ["Randnum Exchange", "Cleartxt Passwrd"])
        #expect(!uams.contains("No User Authent"))
    }

    @Test("Case-folded usernames, 8-byte NUL-padded defaults, and non-MacRoman usernames are validated accurately")
    func testApple2AFPCaseFoldedDefaultsAndMacRomanValidation() async throws {
        // 1. Built-in default detection mirrors AFP FastRelString (case-insensitive, diacritic-sensitive)
        //    + 8-byte truncation/NUL padding
        #expect(NetBootServerDefaults.isBuiltInDefaultAFPCredentials(username: "netboot", password: "netboot"))
        #expect(NetBootServerDefaults.isBuiltInDefaultAFPCredentials(username: "NetBoot", password: "netboot"))
        #expect(NetBootServerDefaults.isBuiltInDefaultAFPCredentials(username: "nEtBoOt", password: "netboot"))
        #expect(NetBootServerDefaults.isBuiltInDefaultAFPCredentials(username: "NETBOOT", password: "netboot\0extra"))
        #expect(!NetBootServerDefaults.isBuiltInDefaultAFPCredentials(username: "nétboot", password: "netboot"))
        #expect(!NetBootServerDefaults.isBuiltInDefaultAFPCredentials(username: "NetBoot", password: "custom99"))
        #expect(!NetBootServerDefaults.isBuiltInDefaultAFPCredentials(username: "iigsuser", password: "netboot"))

        // 2. MacRoman username validation accepts accented MacRoman chars and rejects CJK / emoji
        #expect(NetBootServerDefaults.isValidApple2AFPUsername("iigsuser"))
        #expect(NetBootServerDefaults.isValidApple2AFPUsername("René"))
        #expect(NetBootServerDefaults.isValidApple2AFPUsername("café"))
        #expect(!NetBootServerDefaults.isValidApple2AFPUsername("ユーザー"))
        #expect(!NetBootServerDefaults.isValidApple2AFPUsername("gs🍎"))
        #expect(!NetBootServerDefaults.isValidApple2AFPUsername(""))

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-a2macroman-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Case-folded built-in default must fail startup when Guest is disabled
        let foldedDefault = try NetBootServerConfiguration.build(
            enablePowerPCNetBoot: false,
            imagesDirectoryPath: tmpDir.path,
            enableApple2: true,
            apple2BootDirectoryPath: tmpDir.path,
            apple2Interface: "ltoudp://a2fold-test",
            apple2EnableAFP: true,
            apple2AFPAllowGuest: false,
            apple2AFPUsername: "NetBoot",
            apple2AFPPassword: "netboot\0ignored"
        )
        #expect(foldedDefault.hasExplicitAFPCredentials == false)
        let foldedCoord = NetBootServerCoordinator(
            configuration: foldedDefault,
            appleTalkIOFactory: { iface in
                (LToUDPService(isServerNode: true, preferredNode: 199, probeCount: 1, probeInterval: .milliseconds(5), bus: LToUDPPacketBus()), iface)
            }
        )
        await #expect(throws: NetBootConfigError.apple2AFPCredentialsRequired) {
            _ = try await foldedCoord.start()
        }

        // Non-MacRoman username must fail fast with invalidApple2AFPUsername
        let japaneseCfg = try NetBootServerConfiguration.build(
            enablePowerPCNetBoot: false,
            imagesDirectoryPath: tmpDir.path,
            enableApple2: true,
            apple2BootDirectoryPath: tmpDir.path,
            apple2Interface: "ltoudp://a2jp-test",
            apple2EnableAFP: true,
            apple2AFPAllowGuest: false,
            apple2AFPUsername: "ユーザー",
            apple2AFPPassword: "secret12"
        )
        #expect(japaneseCfg.resolvedApple2AFPCredentials == nil)
        let jpCoord = NetBootServerCoordinator(
            configuration: japaneseCfg,
            appleTalkIOFactory: { iface in
                (LToUDPService(isServerNode: true, preferredNode: 200, probeCount: 1, probeInterval: .milliseconds(5), bus: LToUDPPacketBus()), iface)
            }
        )
        await #expect(throws: NetBootConfigError.invalidApple2AFPUsername("ユーザー")) {
            _ = try await jpCoord.start()
        }

        // Valid accented MacRoman username ("René") passes validation and resolves cleanly
        let accentedCfg = try NetBootServerConfiguration.build(
            enablePowerPCNetBoot: false,
            imagesDirectoryPath: tmpDir.path,
            enableApple2: true,
            apple2BootDirectoryPath: tmpDir.path,
            apple2Interface: "ltoudp://a2accent-test",
            apple2EnableAFP: true,
            apple2AFPAllowGuest: false,
            apple2AFPUsername: "René",
            apple2AFPPassword: "secret12"
        )
        #expect(accentedCfg.hasExplicitAFPCredentials == true)
        #expect(accentedCfg.resolvedApple2AFPCredentials?.username == "René")
        try accentedCfg.validateApple2AFPCredentials()
    }

    @Test("CLI credential resolution isolates PowerPC and Apple II passwords and preserves explicit empty PowerPC password")
    func testCLICredentialResolutionIsolationAndEmptyPowerPCPassword() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-clicreds-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // 1. AFTERTALK_APPLE2_PASSWORD + explicit --afp-user without --a2-afp-user pairs cleanly for Apple II
        //    and stays completely out of PowerPC's password.
        let envA2Only = NetBootServerConfiguration.resolveCLICredentials(
            wantsPowerPC: true,
            enableApple2: true,
            afpUser: "bootuser",
            afpPasswordStdin: false,
            a2AfpUser: nil,
            a2AfpPasswordStdin: false,
            stdinPassword: nil,
            environment: ["AFTERTALK_PASSWORD": "ppcpass1", "AFTERTALK_APPLE2_PASSWORD": "a2pass99"]
        )
        let cfg1 = try NetBootServerConfiguration.build(
            enablePowerPCNetBoot: true,
            imagesDirectoryPath: tmpDir.path,
            afpUsername: envA2Only.ppcUsername,
            afpPassword: envA2Only.ppcPassword,
            enableApple2: true,
            apple2BootDirectoryPath: tmpDir.path,
            apple2AFPAllowGuest: false,
            apple2AFPUsername: envA2Only.apple2Username,
            apple2AFPPassword: envA2Only.apple2Password
        )
        #expect(cfg1.effectiveAFPUsername == "bootuser")
        #expect(cfg1.effectiveAFPPassword == "ppcpass1")
        #expect(cfg1.resolvedApple2AFPCredentials?.username == "bootuser")
        #expect(cfg1.resolvedApple2AFPCredentials?.password == "a2pass99")

        // Standalone Apple II with --afp-user bootuser + AFTERTALK_APPLE2_PASSWORD (no AFTERTALK_PASSWORD)
        let standaloneA2Env = NetBootServerConfiguration.resolveCLICredentials(
            wantsPowerPC: false,
            enableApple2: true,
            afpUser: "bootuser",
            afpPasswordStdin: false,
            a2AfpUser: nil,
            a2AfpPasswordStdin: false,
            stdinPassword: nil,
            environment: ["AFTERTALK_APPLE2_PASSWORD": "a2only77"]
        )
        #expect(standaloneA2Env.ppcPassword == nil)
        let cfg1b = try NetBootServerConfiguration.build(
            enablePowerPCNetBoot: false,
            imagesDirectoryPath: tmpDir.path,
            afpUsername: standaloneA2Env.ppcUsername,
            afpPassword: standaloneA2Env.ppcPassword,
            enableApple2: true,
            apple2BootDirectoryPath: tmpDir.path,
            apple2AFPAllowGuest: false,
            apple2AFPUsername: standaloneA2Env.apple2Username,
            apple2AFPPassword: standaloneA2Env.apple2Password
        )
        #expect(cfg1b.resolvedApple2AFPCredentials?.username == "bootuser")
        #expect(cfg1b.resolvedApple2AFPCredentials?.password == "a2only77")
        try cfg1b.validateApple2AFPCredentials()

        // 2. --a2-afp-password-stdin NEVER leaks into PowerPC BSDP (PowerPC keeps AFTERTALK_PASSWORD)
        let stdinA2 = NetBootServerConfiguration.resolveCLICredentials(
            wantsPowerPC: true,
            enableApple2: true,
            afpUser: "ppcuser",
            afpPasswordStdin: false,
            a2AfpUser: "iigsuser",
            a2AfpPasswordStdin: true,
            stdinPassword: "a2stdin1",
            environment: ["AFTERTALK_PASSWORD": "ppcenv22"]
        )
        let cfg2 = try NetBootServerConfiguration.build(
            enablePowerPCNetBoot: true,
            imagesDirectoryPath: tmpDir.path,
            afpUsername: stdinA2.ppcUsername,
            afpPassword: stdinA2.ppcPassword,
            enableApple2: true,
            apple2BootDirectoryPath: tmpDir.path,
            apple2AFPAllowGuest: false,
            apple2AFPUsername: stdinA2.apple2Username,
            apple2AFPPassword: stdinA2.apple2Password
        )
        #expect(cfg2.effectiveAFPUsername == "ppcuser")
        #expect(cfg2.effectiveAFPPassword == "ppcenv22")
        #expect(cfg2.resolvedApple2AFPCredentials?.username == "iigsuser")
        #expect(cfg2.resolvedApple2AFPCredentials?.password == "a2stdin1")

        // 3. Explicit empty AFTERTALK_PASSWORD="" with custom --afp-user preserves "" for PowerPC
        //    while Apple II still rejects non-guest mode (requires non-empty password).
        let emptyPPCPw = NetBootServerConfiguration.resolveCLICredentials(
            wantsPowerPC: true,
            enableApple2: true,
            afpUser: "customppc",
            afpPasswordStdin: false,
            a2AfpUser: nil,
            a2AfpPasswordStdin: false,
            stdinPassword: nil,
            environment: ["AFTERTALK_PASSWORD": ""]
        )
        let cfg3 = try NetBootServerConfiguration.build(
            enablePowerPCNetBoot: true,
            imagesDirectoryPath: tmpDir.path,
            afpUsername: emptyPPCPw.ppcUsername,
            afpPassword: emptyPPCPw.ppcPassword,
            enableApple2: true,
            apple2BootDirectoryPath: tmpDir.path,
            apple2AFPAllowGuest: false,
            apple2AFPUsername: emptyPPCPw.apple2Username,
            apple2AFPPassword: emptyPPCPw.apple2Password
        )
        #expect(cfg3.effectiveAFPUsername == "customppc")
        #expect(cfg3.effectiveAFPPassword == "")
        #expect(cfg3.hasExplicitAFPCredentials == false)
        #expect(throws: NetBootConfigError.apple2AFPCredentialsRequired) {
            try cfg3.validateApple2AFPCredentials()
        }

        // 4. Omitted AFTERTALK_PASSWORD (nil) with custom --afp-user still uses PowerPC default
        //    but does NOT count as explicit Apple II credentials.
        let omittedPPCPw = NetBootServerConfiguration.resolveCLICredentials(
            wantsPowerPC: true,
            enableApple2: true,
            afpUser: "customppc",
            afpPasswordStdin: false,
            a2AfpUser: nil,
            a2AfpPasswordStdin: false,
            stdinPassword: nil,
            environment: [:]
        )
        let cfg4 = try NetBootServerConfiguration.build(
            enablePowerPCNetBoot: true,
            imagesDirectoryPath: tmpDir.path,
            afpUsername: omittedPPCPw.ppcUsername,
            afpPassword: omittedPPCPw.ppcPassword,
            enableApple2: true,
            apple2BootDirectoryPath: tmpDir.path,
            apple2AFPAllowGuest: false,
            apple2AFPUsername: omittedPPCPw.apple2Username,
            apple2AFPPassword: omittedPPCPw.apple2Password
        )
        #expect(cfg4.effectiveAFPUsername == "customppc")
        #expect(cfg4.effectiveAFPPassword == NetBootServerDefaults.afpPassword)
        #expect(cfg4.hasExplicitAFPCredentials == false)
    }

    /// Simulates a macOS `XPCDDPDatagramIO`-style single-socket transport over an in-memory bus:
    /// binds one fixed DDP socket per handle, delivers unicast packets for that socket plus NBP
    /// broadcasts (rewriting destination socket to its bound socket, matching `XPCDDPDatagramIO`).
    private actor SingleSocketXPCStyleIO: AppleTalkSelfAddressingIO {
        private let inner: LToUDPService
        private let boundSocket: UInt8

        nonisolated var isSingleSocketBound: Bool { true }

        init(bus: LToUDPPacketBus, preferredNode: UInt8, socket: UInt8) {
            self.inner = LToUDPService(
                isServerNode: true,
                preferredNode: preferredNode,
                probeCount: 1,
                probeInterval: .milliseconds(5),
                bus: bus
            )
            self.boundSocket = socket
        }

        func acquiredLocalAddress() async -> AppleTalkAddress? {
            guard let addr = await inner.acquiredLocalAddress() else { return nil }
            return AppleTalkAddress(network: addr.network, node: addr.node, socket: boundSocket)
        }

        func localZoneName() async -> String? { nil }

        func open(interface: String, promiscuous: Bool) async throws {
            try await inner.open(interface: interface, promiscuous: promiscuous)
        }

        func close() async {
            await inner.close()
        }

        func setLocalAddress(network: UInt16, node: UInt8) async throws {
            try await inner.setLocalAddress(network: network, node: node)
        }

        func sendDDP(
            destination: AppleTalkAddress,
            sourceSocket: UInt8,
            protocolType: UInt8,
            payload: Data
        ) async throws {
            try await inner.sendDDP(
                destination: destination,
                sourceSocket: boundSocket,
                protocolType: protocolType,
                payload: payload
            )
        }

        func sendDDPBatch(
            destination: AppleTalkAddress,
            sourceSocket: UInt8,
            protocolType: UInt8,
            payloads: [Data]
        ) async throws {
            try await inner.sendDDPBatch(
                destination: destination,
                sourceSocket: boundSocket,
                protocolType: protocolType,
                payloads: payloads
            )
        }

        func readDDP() async throws -> AppleTalkDatagram? {
            guard let dgm = try await inner.readDDP() else { return nil }
            guard let own = await acquiredLocalAddress() else { return nil }
            guard AppleTalkSocketHost.acceptsSingleSocket(dgm, at: own) else {
                return nil
            }
            return AppleTalkDatagram(
                sourceNet: dgm.sourceNet,
                sourceNode: dgm.sourceNode,
                sourceSocket: dgm.sourceSocket,
                destinationNet: own.network,
                destinationNode: own.node,
                destinationSocket: boundSocket,
                protocolType: dgm.protocolType,
                payload: dgm.payload
            )
        }
    }

    @Test("NetBootServerCoordinator starts both a2boot and Apple II AFP volume over single-socket XPC-style handles")
    func testCoordinatorApple2SingleSocketPerSocketHandlesStartBothA2BootAndAFP() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-a2xpc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let gsBoot = Data((0..<1024).map { UInt8(($0 * 5 + 1) & 0xFF) })
        try gsBoot.write(to: tmpDir.appendingPathComponent("ProDOS16 Boot Blocks"))
        try Data("PRODOS STARTUP".utf8).write(to: tmpDir.appendingPathComponent("PRODOS"))

        let bus = LToUDPPacketBus()
        let clientIO = LToUDPService(isServerNode: false, preferredNode: 55, probeCount: 1, probeInterval: .milliseconds(5), bus: bus)

        let config = try NetBootServerConfiguration.build(
            enablePowerPCNetBoot: false,
            imagesDirectoryPath: tmpDir.path,
            serverName: "Apple2XPC",
            enableApple2: true,
            apple2BootDirectoryPath: tmpDir.path,
            apple2Interface: "ltoudp://a2xpc-test",
            apple2ServerName: "Apple2XPC",
            apple2EnableAFP: true,
            apple2AFPVolumeName: A2BootConstants.defaultAFPVolumeName,
            apple2AFPAllowGuest: true
        )

        final class RecordedSockets: @unchecked Sendable {
            private let lock = PlatformLock()
            private var values: [UInt8] = []
            func append(_ socket: UInt8) { lock.withLock { values.append(socket) } }
            func snapshot() -> [UInt8] { lock.withLock { values } }
        }
        let requestedSockets = RecordedSockets()
        let coordinator = NetBootServerCoordinator(
            configuration: config,
            appleTalkSocketIOFactory: { iface, socket in
                requestedSockets.append(socket)
                let node: UInt8 = socket == 250 ? 197 : 196
                return (SingleSocketXPCStyleIO(bus: bus, preferredNode: node, socket: socket), iface)
            }
        )

        let snap = try await coordinator.start()
        defer {
            Task {
                await coordinator.stop()
                await clientIO.close()
            }
        }

        let socketsSeen = requestedSockets.snapshot()
        #expect(socketsSeen == [A2BootConstants.defaultSocket, 250])

        let a2Snap = try #require(snap.apple2)
        #expect(a2Snap.isRunning == true)
        #expect(a2Snap.afpRunning == true)
        #expect(a2Snap.registeredNBPTypes == ["Apple //gs"])

        try await clientIO.open(interface: "ltoudp://a2xpc-test", promiscuous: true)
        let clientSock: UInt8 = 0x56
        try await clientIO.setLocalAddress(network: 0, node: 55)

        let lkup = NBPBuilder.lookupPacket(
            object: "=",
            type: "=",
            zone: "*",
            id: 11,
            address: AppleTalkAddress(network: 0, node: 55, socket: clientSock)
        )
        try await clientIO.sendDDP(
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
            sourceSocket: clientSock,
            protocolType: DDPConstants.protocolNBP,
            payload: lkup
        )

        var discovered: [NBPTuple] = []
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if let dgm = try await clientIO.readDDP(),
               dgm.protocolType == DDPConstants.protocolNBP {
                let tuples = NBPParser.parseLookupReply(dgm.payload)
                if !tuples.isEmpty {
                    discovered.append(contentsOf: tuples)
                    if discovered.contains(where: { $0.type == "Apple //gs" })
                        && discovered.contains(where: { $0.type == "AFPServer" }) {
                        break
                    }
                }
            }
            try await Task.sleep(for: .milliseconds(2))
        }

        let gsTuple = try #require(discovered.first(where: { $0.type == "Apple //gs" }))
        let afpTuple = try #require(discovered.first(where: { $0.type == "AFPServer" }))
        #expect(gsTuple.socket == A2BootConstants.defaultSocket)
        #expect(afpTuple.socket == 250)
    }

    @Test("NetBootServerCoordinator fails clearly instead of silently skipping Apple II AFP when single-socket factory cannot open a second handle")
    func testCoordinatorApple2SingleSocketDuplicateHandleFailsClearly() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-a2xpc-dup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let bus = LToUDPPacketBus()
        let singleHandle = SingleSocketXPCStyleIO(bus: bus, preferredNode: 198, socket: A2BootConstants.defaultSocket)

        let config = try NetBootServerConfiguration.build(
            enablePowerPCNetBoot: false,
            imagesDirectoryPath: tmpDir.path,
            serverName: "Apple2Dup",
            enableApple2: true,
            apple2BootDirectoryPath: tmpDir.path,
            apple2Interface: "ltoudp://a2xpc-dup",
            apple2ServerName: "Apple2Dup",
            apple2EnableAFP: true,
            apple2AFPVolumeName: A2BootConstants.defaultAFPVolumeName,
            apple2AFPAllowGuest: true
        )

        let coordinator = NetBootServerCoordinator(
            configuration: config,
            appleTalkIOFactory: { iface in (singleHandle, iface) }
        )

        await #expect(throws: NetBootConfigError.self) {
            _ = try await coordinator.start()
        }
        await coordinator.stop()
    }
}
