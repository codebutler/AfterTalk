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
        #expect(req.userBytes.0 == 0x03)
        #expect(req.userBytes.1 == 0x02) // low byte
        #expect(req.userBytes.2 == 0x01) // high byte
        #expect(req.userBytes.3 == 0x00)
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

        let parsedHeader = try #require(A2BootATPHeader.parse(xoPkt))
        #expect(parsedHeader.isRequest)
        #expect(parsedHeader.isXO)
        #expect(!parsedHeader.isEOM)
        #expect(parsedHeader.transactionID == 0xABCD)
        let roundTripped = A2BootRequest(userBytes: parsedHeader.userBytes)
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
        let badReq = A2BootRequest(userBytes: (0x09, 0x00, 0x00, 0x00))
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
        let trel = A2BootATPHeader(
            controlInfo: A2BootATPHeader.funcTRel,
            bitmapOrSeq: 0,
            transactionID: dupTID,
            userBytes: (0, 0, 0, 0)
        ).encode()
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
}
