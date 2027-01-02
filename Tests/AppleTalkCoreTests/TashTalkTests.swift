// TashTalkTests.swift
// AppleTalkCoreTests
//
// Comprehensive unit & end-to-end loopback tests for native TashTalk USB LocalTalk:
// - HDLC/SDLC CRC-16-CCITT FCS calculation, wire byte order, and residue (0xF0B8) verification
// - 256-bit TashTalk node-ID bitmap encoding (bits 0 and 255 always clear)
// - Host -> TashTalk command encoding (NOP, 1024-byte reset, TX, SetNodeIDs, SetFeatures)
// - TashTalk -> Host RX escape state machine (0x00 0xFF, 0xFD, 0xFE, 0xFA, 0xFC,
//   byte-by-byte fragmented delivery, CRC error recovery)
// - LLAP Short DDP (0x01) <-> Long DDP (0x02) round-trip
// - URI spec parsing & serial port directory discovery
// - Virtual in-memory serial stream loopback between two TashTalkService endpoints:
//   node acquisition + firmware ENQ/ACK collision avoidance, Short/Long DDP, AEP Ping, NBP

import Testing
import Foundation
import Dispatch
import Utilities
@testable import AppleTalkCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc

@_silgen_name("posix_openpt")
private func posix_openpt(_ flags: Int32) -> Int32

@_silgen_name("grantpt")
private func grantpt(_ fd: Int32) -> Int32

@_silgen_name("unlockpt")
private func unlockpt(_ fd: Int32) -> Int32

@_silgen_name("ptsname")
private func ptsname(_ fd: Int32) -> UnsafeMutablePointer<CChar>?
#endif

private let terminalNames = Locked(())

/// The path of a pseudo-terminal's other end. `ptsname(3)` returns the same memory each time, so one test could get the
/// terminal of another that runs beside it.
private func terminalPath(of master: Int32) -> String? {
    terminalNames.withLock { _ in ptsname(master).map { String(cString: $0) } }
}

@Suite("TashTalk USB LocalTalk Tests")
struct TashTalkTests {

    // MARK: - HDLC/SDLC LocalTalk FCS CRC-16

    @Test("LocalTalk FCS lookup table matches bitwise reflected CRC-16-CCITT (poly 0x8408)")
    func fcsLookupTableMatchesBitwise() {
        let samples: [Data] = [
            Data([0x2A, 0x2A, 0x81]), // LLAP ENQ for node 42
            Data([0xFF, 0x01, 0x01, 0x00, 0x05, 0x02, 0x20, 0x02]), // Short DDP
            Data([0x00, 0x00, 0x01, 0x00, 0x05, 0x00, 0x00, 0x00]), // Zeros
            Data("123456789".utf8), // Standard CRC-16/IBM-SDLC test vector -> 0x906E
        ]

        for sample in samples {
            // Bitwise reference (poly 0x8408, init 0xFFFF, final XOR 0xFFFF)
            var reg: UInt16 = 0xFFFF
            for byte in sample {
                reg ^= UInt16(byte)
                for _ in 0..<8 {
                    if (reg & 1) != 0 {
                        reg = (reg >> 1) ^ 0x8408
                    } else {
                        reg >>= 1
                    }
                }
            }
            let expectedFCS = reg ^ 0xFFFF
            #expect(LocalTalkFCS.compute(sample) == expectedFCS)

            let withFCS = LocalTalkFCS.appendFCS(to: sample)
            #expect(withFCS.count == sample.count + 2)
            #expect(withFCS[withFCS.count - 2] == UInt8(expectedFCS & 0xFF))
            #expect(withFCS[withFCS.count - 1] == UInt8(expectedFCS >> 8))

            // Feeding frame + FCS bytes yields SDLC residue 0xF0B8 (61624)
            var acc = LocalTalkFCS.Accumulator()
            acc.feed(withFCS)
            #expect(acc.register == LocalTalkFCS.validResidue)
            #expect(acc.register == 0xF0B8)
            #expect(LocalTalkFCS.verify(frameWithFCS: withFCS))

            // Flipping any single bit must invalidate the FCS
            var corrupted = withFCS
            corrupted[0] ^= 0x01
            #expect(!LocalTalkFCS.verify(frameWithFCS: corrupted))
        }

        // Standard CRC-16/X-25 / IBM-SDLC check value for "123456789" is 0x906E
        #expect(LocalTalkFCS.compute(Data("123456789".utf8)) == 0x906E)
    }

    // MARK: - 256-Bit Node ID Bitmap

    @Test("256-bit node-ID bitmap encodes LSB-first bits and always masks out 0x00 and 0xFF")
    func nodeBitmapEncoding() {
        var bitmap = TashTalkNodeBitmap(nodeIDs: [0, 1, 7, 8, 42, 127, 128, 254, 255])

        // 0x00 and 0xFF MUST never be set (protocol.md)
        #expect(!bitmap.contains(0))
        #expect(!bitmap.contains(255))

        for id: UInt8 in [1, 7, 8, 42, 127, 128, 254] {
            #expect(bitmap.contains(id))
        }

        let bytes = bitmap.bytes
        #expect(bytes.count == 32)
        // Byte 0: bits 1 and 7 set (bit 0 clear) -> 0b1000_0010 = 0x82
        #expect(bytes[0] == 0x82)
        // Byte 1: bit 0 set (node 8) -> 0x01
        #expect(bytes[1] == 0x01)
        // Byte 5: node 42 -> 42/8 = 5, 42%8 = 2 -> 0x04
        #expect(bytes[5] == 0x04)
        // Byte 15: node 127 -> 127/8 = 15, 127%8 = 7 -> 0x80
        #expect(bytes[15] == 0x80)
        // Byte 16: node 128 -> 128/8 = 16, 128%8 = 0 -> 0x01
        #expect(bytes[16] == 0x01)
        // Byte 31: node 254 -> bit 6 set (bit 7 / node 255 clear) -> 0x40
        #expect(bytes[31] == 0x40)

        // Command encoding: [0x02][32-byte bitmap]
        let cmd = TashTalkFrameCodec.encodeSetNodeIDs(bitmap)
        #expect(cmd.count == 33)
        #expect(cmd[0] == TashTalkConstants.cmdSetNodeIDs)
        #expect(Data(cmd.dropFirst()) == bytes)

        // Multi-node allValidNodes helper sets 1...254 minus excluded
        let allExcept = TashTalkNodeBitmap.allValidNodes(excluding: [42, 128])
        #expect(!allExcept.contains(0))
        #expect(!allExcept.contains(255))
        #expect(!allExcept.contains(42))
        #expect(!allExcept.contains(128))
        #expect(allExcept.contains(1))
        #expect(allExcept.contains(254))
        #expect(allExcept.nodeIDs.count == 252)

        bitmap.remove(42)
        #expect(!bitmap.contains(42))
    }

    // MARK: - Host -> TashTalk Command Encoding & Validation

    @Test("Host command encoding produces exact wire bytes and enforces LLAP length rules")
    func hostCommandEncoding() throws {
        // Reset sequence: 1024 x 0x00
        let reset = TashTalkFrameCodec.encodeResetSequence()
        #expect(reset.count == 1024)
        #expect(reset.allSatisfy { $0 == 0x00 })

        // Single NOP
        #expect(TashTalkFrameCodec.encodeNOP() == Data([0x00]))

        // Set Features (v2.1+): bits 7 & 6 only
        #expect(TashTalkFrameCodec.encodeSetFeatures(.crcCalculation) == Data([0x03, 0x80]))
        #expect(TashTalkFrameCodec.encodeSetFeatures([.crcCalculation, .crcChecking]) == Data([0x03, 0xC0]))
        #expect(TashTalkFrameCodec.encodeSetFeatures(TashTalkFeatures(rawValue: 0xFF)) == Data([0x03, 0xC0]))

        // Control frame TX: [0x01][dst][src][type][fcs1][fcs2]
        let enq = LLAPFrame.enq(node: 55)
        let txEnq = try TashTalkFrameCodec.encodeTransmit(enq)
        #expect(txEnq.count == 6)
        #expect(txEnq[0] == TashTalkConstants.cmdTransmitFrame)
        #expect(txEnq[1] == 55)
        #expect(txEnq[2] == 55)
        #expect(txEnq[3] == TashTalkConstants.lapENQ)
        #expect(LocalTalkFCS.verify(frameWithFCS: Data(txEnq.dropFirst())))

        // Invalid control frame with non-empty payload must throw
        let badControl = LLAPFrame(destinationNode: 1, sourceNode: 1, lapType: TashTalkConstants.lapENQ, payload: Data([0x01]))
        #expect(throws: TashTalkWireError.self) {
            _ = try TashTalkFrameCodec.encodeTransmit(badControl)
        }

        // Invalid data frame with mismatched LLAP length field must throw
        let badDataLen = LLAPFrame(
            destinationNode: 2,
            sourceNode: 1,
            lapType: TashTalkConstants.lapDDPShort,
            payload: Data([0x00, 0x10, 0x02, 0x20, 0x04]) // claims length 16, actual 5
        )
        #expect(throws: TashTalkWireError.self) {
            _ = try TashTalkFrameCodec.encodeTransmit(badDataLen)
        }
    }

    // MARK: - TashTalk -> Host RX Escape State Machine

    @Test("RXDecoder handles literal zero (0x00 0xFF), fragmented byte-by-byte delivery, and all error escapes")
    func rxEscapeStateMachine() throws {
        // Build a Long DDP frame guaranteed to contain many 0x00 bytes (net 0, checksum 0, payload with 0x00)
        let ddpPayload = Data([0x00, 0x01, 0x00, 0xFF, 0xFD, 0xFE, 0xFA, 0xFC, 0x00])
        let frame1 = LLAPFrame.fromDDP(
            destination: AppleTalkAddress(network: 0, node: 42, socket: 4),
            source: AppleTalkAddress(network: 0, node: 10, socket: 0x20),
            nextHopNode: 42,
            protocolType: DDPConstants.protocolAEP,
            payload: ddpPayload,
            preferShortDDP: false
        )
        let frame2 = LLAPFrame.enq(node: 99)

        let escaped1 = try TashTalkFrameCodec.encodeEscapedRXFrame(frame1)
        let escaped2 = try TashTalkFrameCodec.encodeEscapedRXFrame(frame2)

        // Verify escaped1 actually contains 0x00 0xFF sequences and ends with 0x00 0xFD
        #expect(escaped1.suffix(2) == Data([0x00, 0xFD]))
        var sawLiteralZeroEscape = false
        for i in 0..<(escaped1.count - 1) {
            if escaped1[i] == 0x00 && escaped1[i + 1] == 0xFF {
                sawLiteralZeroEscape = true
                break
            }
        }
        #expect(sawLiteralZeroEscape)

        // Construct a nasty combined UART stream with:
        // 1. Valid frame1
        // 2. Partial garbage + Framing Error (0x00 0xFE)
        // 3. Partial garbage + Frame Aborted (0x00 0xFA)
        // 4. Partial garbage + Firmware CRC Failed (0x00 0xFC)
        // 5. Frame with corrupted FCS + Frame Done (0x00 0xFD) -> local CRC error
        // 6. Valid frame2
        var badFCSWithCRC = try frame2.encodeWithFCS()
        badFCSWithCRC[badFCSWithCRC.count - 1] ^= 0xFF
        let escapedBadFCS = TashTalkFrameCodec.encodeEscapedRXBytes(badFCSWithCRC)

        var stream = Data()
        stream.append(escaped1)
        stream.append(Data([0xAA, 0xBB, 0x00, 0xFE])) // framing error
        stream.append(Data([0xCC, 0x00, 0xFF, 0xDD, 0x00, 0xFA])) // aborted
        stream.append(Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x00, 0xFC])) // firmware CRC fail
        stream.append(escapedBadFCS) // local CRC fail
        stream.append(escaped2)

        // Feed ONE BYTE AT A TIME to test arbitrary UART fragmentation!
        var decoder = TashTalkFrameCodec.RXDecoder()
        var events: [TashTalkFrameCodec.RXEvent] = []
        for byte in stream {
            events.append(contentsOf: decoder.feed([byte]))
        }

        #expect(events.count == 6)
        #expect(events[0] == .frame(frame1))
        #expect(events[1] == .framingError)
        #expect(events[2] == .frameAborted)
        if case .crcError = events[3] { } else { Issue.record("Expected firmware .crcError at index 3, got \(events[3])") }
        if case .crcError = events[4] { } else { Issue.record("Expected local .crcError at index 4, got \(events[4])") }
        #expect(events[5] == .frame(frame2))

        #expect(decoder.framesReceived == 2)
        #expect(decoder.framingErrors == 1)
        #expect(decoder.abortedFrames == 1)
        #expect(decoder.crcErrors == 2)
    }

    // MARK: - Short & Long DDP Conversion

    @Test("LLAP Short DDP (0x01) and Long DDP (0x02) encode and decode cleanly")
    func shortAndLongDDPConversion() throws {
        let payload = Data("Hello Classic Mac".utf8)

        // Short DDP (unrouted local network 0)
        let shortFrame = LLAPFrame.fromDDP(
            destination: AppleTalkAddress(network: 0, node: 88, socket: 250),
            source: AppleTalkAddress(network: 0, node: 12, socket: 0x30),
            nextHopNode: 88,
            protocolType: DDPConstants.protocolATP,
            payload: payload,
            preferShortDDP: true
        )
        #expect(shortFrame.lapType == TashTalkConstants.lapDDPShort)
        #expect(shortFrame.payload.count == 5 + payload.count)
        let wireShort = try shortFrame.encodeWithFCS()
        let decodedShort = try #require(LLAPFrame.decodeVerified(frameWithFCS: wireShort))
        let ddpShort = try #require(decodedShort.toDDPDatagram(localNetwork: 300))
        #expect(ddpShort.isShortHeader)
        #expect(ddpShort.source == AppleTalkAddress(network: 300, node: 12, socket: 0x30))
        #expect(ddpShort.destination == AppleTalkAddress(network: 300, node: 88, socket: 250))
        #expect(ddpShort.protocolType == DDPConstants.protocolATP)
        #expect(ddpShort.payload == payload)

        // Long DDP (routed networks 100 -> 300)
        let longFrame = LLAPFrame.fromDDP(
            destination: AppleTalkAddress(network: 300, node: 88, socket: 250),
            source: AppleTalkAddress(network: 100, node: 12, socket: 0x30),
            nextHopNode: 128, // router node
            protocolType: DDPConstants.protocolATP,
            payload: payload,
            hopCount: 1,
            preferShortDDP: true // must still use Long DDP because networks != 0!
        )
        #expect(longFrame.lapType == TashTalkConstants.lapDDPLong)
        #expect(longFrame.destinationNode == 128)
        let wireLong = try longFrame.encodeWithFCS()
        let decodedLong = try #require(LLAPFrame.decodeVerified(frameWithFCS: wireLong))
        let ddpLong = try #require(decodedLong.toDDPDatagram(localNetwork: 300))
        #expect(!ddpLong.isShortHeader)
        #expect(ddpLong.source == AppleTalkAddress(network: 100, node: 12, socket: 0x30))
        #expect(ddpLong.destination == AppleTalkAddress(network: 300, node: 88, socket: 250))
        #expect(ddpLong.hopCount == 1)
        #expect(ddpLong.payload == payload)
    }

    // MARK: - URI Parsing & Serial Port Discovery

    @Test("TashTalkConstants spec parser & serial device directory scanner")
    func specParsingAndDiscovery() throws {
        #expect(TashTalkConstants.parseSpec("tashtalk:///dev/cu.usbserial-FT1234") == "/dev/cu.usbserial-FT1234")
        #expect(TashTalkConstants.parseSpec("tashtalk:/dev/ttyUSB0") == "/dev/ttyUSB0")
        #expect(TashTalkConstants.parseSpec("/dev/cu.usbmodem14101") == "/dev/cu.usbmodem14101")
        #expect(TashTalkConstants.parseSpec("en0") == nil)
        #expect(TashTalkConstants.isTashTalkInterface("tashtalk:///dev/ttyUSB0"))
        #expect(TashTalkConstants.isTashTalkInterface("/dev/cu.usbserial-123"))
        #expect(TashTalkConstants.isTashTalkInterface("/dev/ttyACM0"))
        #expect(!TashTalkConstants.isTashTalkInterface("en0"))
        #expect(TashTalkConstants.shortDeviceName(for: "tashtalk:///dev/cu.usbserial-FT1234") == "cu.usbserial-FT1234")

        // Deterministic fake /dev scan
        #if !os(WASI)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-serial-scan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeFiles = [
            "cu.usbserial-FT999",
            "cu.usbserial-A100",
            "cu.usbmodem14101",
            "cu.Bluetooth-Incoming-Port",
            "ttyUSB0",
            "ttyUSB1",
            "ttyACM0",
            "ttyS0",
        ]
        for f in fakeFiles {
            _ = FileManager.default.createFile(atPath: tempDir.appendingPathComponent(f).path, contents: nil)
        }

        let discovered = SerialPortDiscovery.scanDirectory(at: tempDir.path)
        #if os(macOS)
        #expect(discovered.map(\.name) == ["cu.usbserial-A100", "cu.usbserial-FT999", "cu.usbmodem14101"])
        #elseif os(Linux)
        #expect(discovered.map(\.name) == ["ttyUSB0", "ttyUSB1", "ttyACM0"])
        #endif
        #endif
    }

    // MARK: - Virtual Serial Loopback: Node Acquisition, DDP, AEP Ping & NBP

    @Test("VirtualTashTalkBus node acquisition, firmware ENQ/ACK collision avoidance, and multi-node bitmap")
    func virtualLoopbackNodeAcquisitionAndBitmap() async throws {
        let bus = VirtualTashTalkBus()
        let portA = bus.attachPort(name: "mac-plus")
        let portB = bus.attachPort(name: "se30")

        let nodeA = TashTalkService(
            preferredNode: 42,
            probeCount: 3,
            probeInterval: .milliseconds(5),
            serialStream: portA
        )
        try await nodeA.open(interface: "tashtalk://virtual-a", promiscuous: true)
        defer { Task { await nodeA.close() } }

        let addrA = try #require(await nodeA.acquiredLocalAddress())
        #expect(addrA.node == 42)
        // Verify node A programmed bit 42 into TashTalk's 256-bit bitmap
        let bitmapA = try #require(await bus.nodeBitmap(for: portA.id))
        #expect(bitmapA.contains(42))
        #expect(!bitmapA.contains(0))
        #expect(!bitmapA.contains(255))

        // Node B requests the SAME preferred node 42 -> portA's simulated PIC auto-replies lapACK -> B picks a new node!
        let nodeB = TashTalkService(
            preferredNode: 42,
            probeCount: 3,
            probeInterval: .milliseconds(5),
            serialStream: portB
        )
        try await nodeB.open(interface: "tashtalk://virtual-b", promiscuous: true)
        defer { Task { await nodeB.close() } }

        let addrB = try #require(await nodeB.acquiredLocalAddress())
        #expect(addrB.node != 42)
        #expect((1...127).contains(addrB.node))

        // Update claimed nodes dynamically for multi-node / bridging mode
        try await nodeA.setClaimedNodeIDs([100, 101, 255])
        let updatedBitmap = try #require(await bus.nodeBitmap(for: portA.id))
        #expect(updatedBitmap.contains(42))
        #expect(updatedBitmap.contains(100))
        #expect(updatedBitmap.contains(101))
        #expect(!updatedBitmap.contains(255))
    }

    @Test("Two TashTalkService endpoints exchange Short/Long DDP, AEP Ping, and NBP over byte-fragmented virtual serial")
    func virtualLoopbackDDPAEPAndNBP() async throws {
        // Use rxChunkSize = 1 to stress-test single-byte UART framing delivery end-to-end!
        let bus = VirtualTashTalkBus(rxChunkSize: 1)
        let portA = bus.attachPort(name: "nodeA")
        let portB = bus.attachPort(name: "nodeB")

        let nodeA = TashTalkService(
            preferredNode: 15,
            probeCount: 2,
            probeInterval: .milliseconds(5),
            preferShortDDP: true,
            serialStream: portA
        )
        let nodeB = TashTalkService(
            isServerNode: true,
            preferredNode: 140,
            probeCount: 2,
            probeInterval: .milliseconds(5),
            serialStream: portB
        )

        try await nodeA.open(interface: "tashtalk://a", promiscuous: true)
        try await nodeB.open(interface: "tashtalk://b", promiscuous: true)
        defer {
            Task {
                await nodeA.close()
                await nodeB.close()
            }
        }

        let addrA = try #require(await nodeA.acquiredLocalAddress())
        let addrB = try #require(await nodeB.acquiredLocalAddress())
        #expect(addrA.node == 15)
        #expect(addrB.node == 140)

        // 1. Short DDP A -> B
        let shortPayload = Data("ShortDDP over TashTalk".utf8)
        try await nodeA.sendDDP(
            destination: AppleTalkAddress(network: 0, node: addrB.node, socket: 0x40),
            sourceSocket: 0x30,
            protocolType: DDPConstants.protocolATP,
            payload: shortPayload
        )
        let rxShort = try #require(await readUntilMatch(from: nodeB) { $0.destinationSocket == 0x40 })
        #expect(rxShort.sourceNode == 15)
        #expect(rxShort.destinationNode == 140)
        #expect(rxShort.payload == shortPayload)

        // 2. Long DDP B -> A
        let longPayload = Data("LongDDP over TashTalk".utf8)
        try await nodeB.sendDDP(
            destination: AppleTalkAddress(network: 0, node: addrA.node, socket: 0x31),
            sourceSocket: 0x41,
            protocolType: DDPConstants.protocolATP,
            payload: longPayload
        )
        let rxLong = try #require(await readUntilMatch(from: nodeA) { $0.destinationSocket == 0x31 })
        #expect(rxLong.sourceNode == 140)
        #expect(rxLong.destinationNode == 15)
        #expect(rxLong.payload == longPayload)

        // 3. Always-on AEP Echo Ping: A pings B on socket 4, B's built-in AEP responder replies!
        let pingClient = AEPPingClient(io: nodeA)
        let pingConfig = AEPPingConfiguration(
            count: 2,
            interval: .milliseconds(20),
            timeout: .seconds(1),
            payloadSize: 16,
            sourceSocket: 0x55
        )
        let pingResult = try await pingClient.ping(
            target: AppleTalkAddress(network: 0, node: addrB.node, socket: DDPConstants.aepSocket),
            configuration: pingConfig
        )
        #expect(pingResult.replies.count == 2)
        #expect(pingResult.replies.allSatisfy { $0.responder?.node == addrB.node })

        // 4. NBP Broadcast Lookup A -> B, Reply B -> A
        let lookupPkt = NBPBuilder.lookupPacket(
            object: "=",
            type: "AFPServer",
            zone: "*",
            id: 7,
            address: AppleTalkAddress(network: 0, node: addrA.node, socket: 0x20)
        )
        try await nodeA.sendDDP(
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
            sourceSocket: 0x20,
            protocolType: DDPConstants.protocolNBP,
            payload: lookupPkt
        )
        let rxNBP = try #require(await readUntilMatch(from: nodeB) { $0.protocolType == DDPConstants.protocolNBP })
        let parsedReq = try #require(NBPParser.parseLookupRequest(rxNBP.payload))
        #expect(parsedReq.tuple.type == "AFPServer")

        let replyTuple = NBPTuple(
            network: 0,
            node: addrB.node,
            socket: 254,
            object: "Macintosh SE",
            type: "AFPServer",
            zone: "*"
        )
        let nbpReply = NBPBuilder.lookupReplyPacket(id: parsedReq.id, tuples: [replyTuple])
        let replyDest = AppleTalkAddress(
            network: parsedReq.tuple.network,
            node: parsedReq.tuple.node,
            socket: parsedReq.tuple.socket
        )
        try await nodeB.sendDDP(
            destination: replyDest,
            sourceSocket: NBPConstants.nisSocket,
            protocolType: DDPConstants.protocolNBP,
            payload: nbpReply
        )
        let rxReply = try #require(await readUntilMatch(from: nodeA) { $0.protocolType == DDPConstants.protocolNBP })
        let tuples = NBPParser.parseLookupReply(rxReply.payload)
        #expect(tuples.count == 1)
        let firstTuple = try #require(tuples.first)
        #expect(firstTuple.object == "Macintosh SE")
        #expect(firstTuple.node == 140)
    }

    private func readUntilMatch(
        from service: TashTalkService,
        maxAttempts: Int = 40,
        predicate: (AppleTalkDatagram) -> Bool
    ) async throws -> AppleTalkDatagram? {
        for _ in 0..<maxAttempts {
            if let d = try await service.readDDP(), predicate(d) {
                return d
            }
        }
        return nil
    }

    #if !os(WASI) && (canImport(Darwin) || canImport(Glibc))
    #if os(Linux)
    @Test("A closed serial port is free for the next open")
    func closedPortIsFree() async throws {
        for _ in 0..<100 {
            // A pseudo-terminal stays exclusive until its other end closes, so each round needs its own.
            let master = posix_openpt(O_RDWR | O_NOCTTY)
            try #require(master >= 0 && grantpt(master) == 0 && unlockpt(master) == 0)
            defer { close(master) }
            let path = try #require(terminalPath(of: master))
            let port = POSIXSerialPort(path: path)
            try await port.open()
            await port.close()
            let stillOpen = try FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd").contains {
                (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/fd/\($0)")) == path
            }
            #expect(!stillOpen)
        }
    }
    #endif

    @Test("Two nodes on one adapter get different IDs and hear each other", .timeLimit(.minutes(1)))
    func sharedAdapter() async throws {
        let master = posix_openpt(O_RDWR | O_NOCTTY)
        try #require(master >= 0 && grantpt(master) == 0 && unlockpt(master) == 0)
        // Takes what the nodes send, as an adapter does. Opening alone sends 1,024 bytes, more than a
        // pseudo-terminal of macOS holds, and the port waits until all of them are taken.
        _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK)
        let adapter = DispatchSource.makeReadSource(fileDescriptor: master, queue: DispatchQueue(label: "tests.tashtalk.adapter"))
        adapter.setEventHandler {
            var bytes = [UInt8](repeating: 0, count: 4096)
            while read(master, &bytes, bytes.count) > 0 {}
        }
        adapter.setCancelHandler { close(master) }
        adapter.resume()
        defer { adapter.cancel() }
        let path = try #require(terminalPath(of: master))
        func service() -> TashTalkService {
            TashTalkService(devicePath: path, preferredNode: 33, probeCount: 2, probeInterval: .milliseconds(20))
        }
        func payload(from service: TashTalkService) async throws -> Data {
            while true {
                try Task.checkCancellation()
                // Each node also asks for a router.
                if let datagram = try await service.readDDP(), datagram.protocolType == 99 { return datagram.payload }
            }
        }

        // At the same time, so that they probe for the same node ID.
        let first = service(), second = service()
        async let opening: Void = first.open(interface: path, promiscuous: true)
        try await second.open(interface: path, promiscuous: true)
        try await opening
        let a = try #require(await first.acquiredLocalAddress()), b = try #require(await second.acquiredLocalAddress())
        #expect(a.node != b.node)

        let toFirst = AppleTalkAddress(network: 0, node: a.node, socket: 99)
        try await second.sendDDP(destination: toFirst, sourceSocket: 98, protocolType: 99, payload: Data("to one".utf8))
        #expect(try await payload(from: first) == Data("to one".utf8))
        let everybody = AppleTalkAddress(network: 0, node: 255, socket: 98)
        try await first.sendDDP(destination: everybody, sourceSocket: 99, protocolType: 99, payload: Data("to all".utf8))
        #expect(try await payload(from: second) == Data("to all".utf8))

        // The adapter stays open for the other one. A third finds the other's node ID taken.
        await first.close()
        let third = service()
        try await third.open(interface: path, promiscuous: true)
        #expect(await third.acquiredLocalAddress()?.node != b.node)
        try await third.sendDDP(
            destination: AppleTalkAddress(network: 0, node: b.node, socket: 98), sourceSocket: 99, protocolType: 99,
            payload: Data("still here".utf8)
        )
        #expect(try await payload(from: second) == Data("still here".utf8))
        await second.close()
        await third.close()
        #expect(await third.currentLinkState() == .disconnected)
    }


    @Test("An adapter that stops taking data counts as unplugged, and all its links can be closed", .timeLimit(.minutes(1)))
    func stuckAdapter() async throws {
        let master = posix_openpt(O_RDWR | O_NOCTTY)
        try #require(master >= 0 && grantpt(master) == 0 && unlockpt(master) == 0)
        _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK)
        let adapter = DispatchSource.makeReadSource(fileDescriptor: master, queue: DispatchQueue(label: "tests.tashtalk.stuck"))
        adapter.setEventHandler {
            var bytes = [UInt8](repeating: 0, count: 4096)
            while read(master, &bytes, bytes.count) > 0 {}
        }
        adapter.setCancelHandler { close(master) }
        adapter.resume()
        defer { adapter.resume(); adapter.cancel() }
        let path = try #require(terminalPath(of: master))
        let configuration = SerialPortConfiguration(writeStallLimit: .milliseconds(400))
        // It is not looked for again before the test ends.
        let policy = TashTalkHotplugPolicy(initialRetryDelay: .seconds(600), maxRetryDelay: .seconds(600))
        let first = TashTalkConnection(name: "first", configuration: configuration, hotplugPolicy: policy)
        let second = TashTalkConnection(name: "second", configuration: configuration, hotplugPolicy: policy)
        try await first.open(device: path) { _ in }
        try await second.open(device: path) { _ in }

        adapter.suspend()
        let frame = LLAPFrame.fromDDP(
            destination: AppleTalkAddress(network: 0, node: 255, socket: 2), source: AppleTalkAddress(network: 0, node: 5, socket: 2),
            nextHopNode: 255, protocolType: 2, payload: Data(count: 500)
        )
        // More than a pseudo-terminal holds. Once the adapter is given up, frames are lost at once.
        for _ in 0..<400 { try await first.transmit(frame) }
        #expect(await first.state == .reconnecting(attempt: 1))
        await first.close()
        await second.close()
        #expect(await second.state == .disconnected)
    }

    @Test("POSIXSerialPort keeps PTY open across empty non-blocking reads (VMIN=1, VTIME=0 regression)")
    func posixSerialPortSurvivesIdleReadsAcrossChunksOnPTY() async throws {
        // Open a real POSIX pseudo-terminal pair (matching QEMU -chardev pty,id=serial0).
        // Regression test: with VMIN=0, VTIME=0 under O_NONBLOCK, Darwin termios returns 0
        // instead of -1/EAGAIN on empty reads, causing drainReadableBytes() to treat the
        // first drained chunk as EOF and close the serial port immediately.
        let masterFD = posix_openpt(O_RDWR | O_NOCTTY)
        try #require(masterFD >= 0)
        var masterClosed = false
        defer {
            if !masterClosed {
                #if canImport(Darwin)
                _ = Darwin.close(masterFD)
                #else
                _ = Glibc.close(masterFD)
                #endif
            }
        }
        try #require(grantpt(masterFD) == 0)
        try #require(unlockpt(masterFD) == 0)
        let slavePath = try #require(terminalPath(of: masterFD))

        let port = POSIXSerialPort(
            path: slavePath,
            configuration: SerialPortConfiguration.arap(baudRate: 57_600, hardwareFlowControl: false)
        )
        try await port.open()
        defer { Task { await port.close() } }

        let stream = await port.incomingBytes()
        var iterator = stream.makeAsyncIterator()

        let ptyQueue = DispatchQueue(label: "com.codebutler.aftertalk.tests.tashtalk.pty")
        @Sendable func writeMaster(_ data: Data) async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                ptyQueue.async {
                    _ = data.withUnsafeBytes { raw in
                        #if canImport(Darwin)
                        Darwin.write(masterFD, raw.baseAddress!, raw.count)
                        #else
                        Glibc.write(masterFD, raw.baseAddress!, raw.count)
                        #endif
                    }
                    continuation.resume()
                }
            }
        }
        @Sendable func readMaster(expectedCount: Int) async -> Data {
            await withCheckedContinuation { (continuation: CheckedContinuation<Data, Never>) in
                ptyQueue.async {
                    var readBuf = [UInt8](repeating: 0, count: 64)
                    var collected = Data()
                    for _ in 0..<20 where collected.count < expectedCount {
                        #if canImport(Darwin)
                        let n = Darwin.read(masterFD, &readBuf, readBuf.count)
                        #else
                        let n = Glibc.read(masterFD, &readBuf, readBuf.count)
                        #endif
                        if n > 0 {
                            collected.append(contentsOf: readBuf[0..<n])
                        }
                    }
                    continuation.resume(returning: collected)
                }
            }
        }

        // 1. Write chunk 1 from master -> slave; wait so slave drains to empty buffer.
        let chunk1 = Data("AT\r".utf8)
        await writeMaster(chunk1)
        let rx1 = try #require(await iterator.next())
        #expect(rx1 == chunk1)

        // Pause briefly so any second non-blocking read() in drainReadableBytes() runs on empty PTY.
        try await Task.sleep(for: .milliseconds(80))

        // 2. Write chunk 2; port MUST still be open and deliver chunk 2 intact.
        let chunk2 = Data("ATDT5551212\r".utf8)
        await writeMaster(chunk2)
        let rx2 = try #require(await iterator.next())
        #expect(rx2 == chunk2)

        // 3. Verify outbound write from POSIXSerialPort -> masterFD succeeds.
        let reply = Data("\r\nCONNECT 57600\r\n".utf8)
        try await port.write(reply)
        let collected = await readMaster(expectedCount: reply.count)
        #expect(collected == reply)

        // 4. Closing masterFD MUST produce genuine EOF and end the AsyncStream cleanly.
        #if canImport(Darwin)
        _ = Darwin.close(masterFD)
        #else
        _ = Glibc.close(masterFD)
        #endif
        masterClosed = true

        let eof = await iterator.next()
        #expect(eof == nil)
        await port.close()
    }
    #endif
}
