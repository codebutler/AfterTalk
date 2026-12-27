// ANAShareScreenTests.swift
// AppleNetworkAssistantTests
//
// Comprehensive pure-Swift unit and loopback integration tests for Apple Network Assistant 4.0 /
// ARD 1.0–1.2 Share Screen (`0x23 sub=4` / `sub=6` / `sub=7`, `ANATileFrameEncoder`, cross-packet
// tile splitting, Classic 8/16/32-bit scanline rects & planar CLUT, `ANASenderARQWindow` selective
// NACK retransmission, `ANAPNGDecoder`, `ANARGBAImage` scaling, and full UDP loopback against
// `ANAMockClientAgent`).

import Foundation
import Testing
@testable import AppleNetworkAssistant
import AppleTalkCore

@Suite("ANA Share Screen Protocol, Encoder & Loopback Tests")
struct ANAShareScreenTests {

    // MARK: - Helpers

    private static func makeColorPatternImage(width: Int, height: Int, seed: UInt8 = 0) throws -> ANARGBAImage {
        var rgba = [UInt8](repeating: 0xFF, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let quad = (x >= width / 2 ? 1 : 0) + (y >= height / 2 ? 2 : 0)
                switch quad {
                case 0: // Solid red-ish block (fast solid tile)
                    rgba[i] = 0xE0 &+ seed; rgba[i + 1] = 0x20; rgba[i + 2] = 0x20
                case 1: // Two-color checkerboard (1-bpp tile)
                    let odd = ((x + y) & 1) == 1
                    rgba[i] = odd ? 0xFF : 0x10; rgba[i + 1] = odd ? 0xFF : 0x40; rgba[i + 2] = odd ? 0xFF : 0xC0
                case 2: // 4-color stripes (2-bpp tile)
                    let band = (x / 8) % 4
                    rgba[i] = UInt8(band * 64); rgba[i + 1] = UInt8(240 - band * 50); rgba[i + 2] = 0x88
                default: // Smooth gradient (many colors -> 7-bit RLE / raw bit-15 RLE)
                    rgba[i] = UInt8((x * 255) / max(1, width - 1))
                    rgba[i + 1] = UInt8((y * 255) / max(1, height - 1))
                    rgba[i + 2] = UInt8(((x + y) * 127) / max(1, width + height - 2)) &+ seed
                }
                rgba[i + 3] = 0xFF
            }
        }
        return try ANARGBAImage(width: width, height: height, rgba: rgba)
    }

    // MARK: - 0x23 Share Screen Control Wire Layout Tests

    @Test("0x23 sub=4 Start Share Screen, sub=6 Remote Stop, and sub=7 Leave wire round-trip")
    func shareScreenControlHandshakeRoundTrip() throws {
        let bounds = ANAQuickDrawRect(x: 0, y: 0, width: 640, height: 480)
        let start = ANAScreenShareControl.startShareScreen(
            sessionID: 0x0142,
            clientIndex: 2,
            bounds: bounds,
            colorDepth: 16,
            isColor: true,
            fastNetwork: true,
            compressionFlag: false,
            scaleToFit: true,
            observerCount: 1,
            sharerAddress: .empty
        )
        let startWire = ANAWireCodec.encodeScreenControl(start)
        #expect(startWire.count == ANAConstants.screenControlPacketSize)
        #expect(ANAWireCodec.readBE16(startWire, at: 10) == 0x0142)
        #expect(ANAWireCodec.readBE16(startWire, at: 12) == 2)
        #expect(ANAWireCodec.readBE16(startWire, at: 14) == ANAScreenShareSubcommand.startShareScreen.rawValue)
        #expect(ANAWireCodec.readBE16(startWire, at: 36) == 16)
        #expect(ANAWireCodec.readBE16(startWire, at: 38) == 1)
        #expect(ANAWireCodec.readBE16(startWire, at: 40) == 1)

        let decodedStart = try ANAWireCodec.decodeScreenControl(startWire)
        #expect(decodedStart.subcommandRaw == 4)
        #expect(decodedStart.sessionID == 0x0142)
        #expect(decodedStart.clientIndex == 2)
        #expect(decodedStart.bounds == bounds)
        #expect(decodedStart.colorDepth == 16)
        #expect(decodedStart.isColor)
        #expect(decodedStart.peerAddress == .empty)

        let stop = ANAScreenShareControl.stopShareScreen(sessionID: 0x0142, clientIndex: 2)
        let decodedStop = try ANAWireCodec.decodeScreenControl(ANAWireCodec.encodeScreenControl(stop))
        #expect(decodedStop.subcommandRaw == ANAScreenShareSubcommand.remoteStop.rawValue)
        #expect(decodedStop.sessionID == 0x0142)

        let leave = ANAScreenShareControl.leaveShareScreen(sessionID: 0x0142, clientIndex: 2)
        let decodedLeave = try ANAWireCodec.decodeScreenControl(ANAWireCodec.encodeScreenControl(leave))
        #expect(decodedLeave.subcommandRaw == ANAScreenShareSubcommand.observerLeave.rawValue)
        #expect(decodedLeave.sessionID == 0x0142)
    }

    // MARK: - Tile Encoder / Decoder Round-Trips & Cross-Packet Splitting

    @Test("32x32 RGB555 tile encoder round-trips losslessly with ANAFramebuffer over UDP MTU (including split tiles & cache hits)")
    func tileEncoderUDPRoundTripAndDirtyDiffing() throws {
        let img1 = try Self.makeColorPatternImage(width: 160, height: 128)
        var encoder = ANATileFrameEncoder(
            sessionID: 0x0055,
            width: 160,
            height: 128,
            mode: .tile16Bit,
            maxDatagramPayload: ANAConstants.maxUDPPayloadSize
        )

        let frame1 = try encoder.encodeFrame(img1)
        #expect(frame1.dirtyRegionCount == 20) // (160/32) * (128/32) = 5 * 4
        #expect(!frame1.packets.isEmpty)

        var fb = try ANAFramebuffer(width: 160, height: 128)
        for pkt in frame1.packets {
            let wire = ANAWireCodec.encodeScreenPacket(pkt)
            #expect(wire.count <= ANAConstants.maxUDPPayloadSize)
            let decoded = try ANAWireCodec.decodeScreenPacket(wire)
            _ = try fb.apply(decoded)
        }

        // Verify every pixel matches exact RGB555 quantization.
        let expectedRGB555 = img1.toRGB555()
        for i in 0..<(160 * 128) {
            let (er, eg, eb) = ANAMacSystemPalette.unpackRGB555(expectedRGB555[i])
            let off = i * 4
            #expect(fb.rgba[off] == er)
            #expect(fb.rgba[off + 1] == eg)
            #expect(fb.rgba[off + 2] == eb)
        }

        // Unchanged second frame produces 0 dirty tiles and 0 packets.
        let frame2 = try encoder.encodeFrame(img1)
        #expect(frame2.dirtyRegionCount == 0)
        #expect(frame2.packets.isEmpty)

        // Modifying a single 32x32 tile encodes ONLY 1 dirty tile.
        var modifiedRGBA = img1.rgba
        modifiedRGBA[0] = 0x10; modifiedRGBA[1] = 0xF0; modifiedRGBA[2] = 0x30
        let img3 = try ANARGBAImage(width: 160, height: 128, rgba: modifiedRGBA)
        let frame3 = try encoder.encodeFrame(img3)
        #expect(frame3.dirtyRegionCount == 1)
        #expect(frame3.packets.count == 1)
        for pkt in frame3.packets {
            _ = try fb.apply(pkt)
        }
        let expected0 = ANAMacSystemPalette.unpackRGB555(ANAMacSystemPalette.packRGB555(r: 0x10, g: 0xF0, b: 0x30))
        #expect(fb.rgba[0] == expected0.r)
        #expect(fb.rgba[1] == expected0.g)
        #expect(fb.rgba[2] == expected0.b)
    }

    @Test("32x32 tile encoder fits cleanly inside 582-byte AppleTalk DDP MTU with cross-packet splitting")
    func tileEncoderDDPMTURoundTrip() throws {
        // High-entropy image exercises DDP 4-bpp quantization fallback and cross-packet splits.
        let img = try Self.makeColorPatternImage(width: 96, height: 96, seed: 7)
        var encoder = ANATileFrameEncoder(
            sessionID: 0x0077,
            width: 96,
            height: 96,
            mode: .tile16Bit,
            maxDatagramPayload: ANAConstants.maxDDPPayloadSize
        )

        let frame = try encoder.encodeFrame(img)
        #expect(frame.dirtyRegionCount == 9)
        #expect(!frame.packets.isEmpty)

        var fb = try ANAFramebuffer(width: 96, height: 96)
        var appliedTiles = 0
        for pkt in frame.packets {
            let wire = ANAWireCodec.encodeScreenPacket(pkt)
            #expect(wire.count <= ANAConstants.maxDDPPayloadSize)
            let decoded = try ANAWireCodec.decodeScreenPacket(wire)
            appliedTiles += try fb.apply(decoded)
        }
        #expect(appliedTiles == 9)
    }

    @Test("Classic 8-bit planar CLUT, 16-bit, and 32-bit scanline rect modes round-trip with ANAFramebuffer")
    func classicRectModesRoundTrip() throws {
        let img = try Self.makeColorPatternImage(width: 128, height: 64)

        // 1. Classic 8-bit planar CLUT (`sub=5` + `sub=2`).
        do {
            var enc8 = ANATileFrameEncoder(sessionID: 0x11, width: 128, height: 64, mode: .classic8Bit, dither8Bit: false)
            let f1 = try enc8.encodeFrame(img)
            #expect(f1.packets.count >= 3) // 2 planar CLUT chunks + >=1 rect packet
            var fb = try ANAFramebuffer(width: 128, height: 64)
            for pkt in f1.packets {
                let wire = ANAWireCodec.encodeScreenPacket(pkt)
                #expect(wire.count <= ANAConstants.maxUDPPayloadSize)
                _ = try fb.apply(try ANAWireCodec.decodeScreenPacket(wire))
            }
            // Spot-check top-left solid quadrant against Mac System Palette nearest entry.
            let expectedIdx = ANAMacSystemPalette.nearestIndex(r: img.rgba[0], g: img.rgba[1], b: img.rgba[2])
            let expectedRGB = ANAMacSystemPalette.entries[Int(expectedIdx)]
            #expect(fb.rgba[0] == expectedRGB.r)
            #expect(fb.rgba[1] == expectedRGB.g)
            #expect(fb.rgba[2] == expectedRGB.b)
        }

        // 2. Classic 16-bit RGB555 (`sub=5` depth init + `sub=2` `depthShift = -1`).
        do {
            var enc16 = ANATileFrameEncoder(sessionID: 0x12, width: 128, height: 64, mode: .classic16Bit)
            let f1 = try enc16.encodeFrame(img)
            // First packet must be 1-chunk `0x03 sub=5` depth setup (`PROC_1002.bin` `FUN_00009f20`).
            if case .clutUpdate(_, let seq, let idx, let last, let depth, _, _, let rgb) = f1.packets.first {
                #expect(seq == 1)
                #expect(idx == 0)
                #expect(last == 0)
                #expect(depth == 16)
                #expect(rgb.isEmpty)
            } else {
                Issue.record("Expected initial 0x03 sub=5 depth packet before Classic 16-bit scanlines")
            }
            var fb = try ANAFramebuffer(width: 128, height: 64)
            for pkt in f1.packets {
                _ = try fb.apply(try ANAWireCodec.decodeScreenPacket(ANAWireCodec.encodeScreenPacket(pkt)))
            }
            let expected0 = ANAMacSystemPalette.unpackRGB555(ANAMacSystemPalette.packRGB555(r: img.rgba[0], g: img.rgba[1], b: img.rgba[2]))
            #expect(fb.rgba[0] == expected0.r)
            #expect(fb.rgba[1] == expected0.g)
            #expect(fb.rgba[2] == expected0.b)
        }

        // 3. Classic 32-bit direct `0RGB` (`sub=5` depth init + `sub=2` `depthShift = -2`).
        do {
            var enc32 = ANATileFrameEncoder(sessionID: 0x13, width: 128, height: 64, mode: .classic32Bit)
            let f1 = try enc32.encodeFrame(img)
            if case .clutUpdate(_, _, _, _, let depth, _, _, _) = f1.packets.first {
                #expect(depth == 32)
            } else {
                Issue.record("Expected initial 0x03 sub=5 depth packet before Classic 32-bit scanlines")
            }
            var fb = try ANAFramebuffer(width: 128, height: 64)
            for pkt in f1.packets {
                _ = try fb.apply(try ANAWireCodec.decodeScreenPacket(ANAWireCodec.encodeScreenPacket(pkt)))
            }
            #expect(fb.rgba[0] == img.rgba[0])
            #expect(fb.rgba[1] == img.rgba[1])
            #expect(fb.rgba[2] == img.rgba[2])
        }

        // 4. Auto encoding resolution matches Classic `PROC_1002.bin` (`subType <= 0x0B`) vs OS X ARD.
        #expect(ANAShareScreenEncodingMode.auto.resolved(for: .classicANA3, clientDepth: 32) == .classic16Bit)
        #expect(ANAShareScreenEncodingMode.auto.resolved(for: .classicANA4, clientDepth: 16) == .classic16Bit)
        #expect(ANAShareScreenEncodingMode.auto.resolved(for: .classicANA4, clientDepth: 8) == .classic8Bit)
        #expect(ANAShareScreenEncodingMode.auto.resolved(for: .ard10CryptSHA1, clientDepth: 32) == .tile16Bit)
        #expect(ANAShareScreenEncodingMode.auto.resolved(for: .ard12DHEX, clientDepth: 32) == .tile16Bit)
    }

    // MARK: - Sender-Side Selective-Repeat ARQ (`0x05`)

    @Test("ANASenderARQWindow handles cumulative ACK, selective NACK retransmission as sub=0x0E, and probes")
    func senderARQWindowRetransmission() throws {
        var arq = ANASenderARQWindow(sessionID: 0x0032, clientIndex: 0, usesTileProtocol: true)

        for seq in UInt32(1)...5 {
            let pkt = ANAScreenPacket.tileStream(
                subType: 0x000D,
                sessionID: 0x0032,
                packetSeq: seq,
                cursor: ANAQuickDrawPoint(x: 100, y: 200),
                tileData: Data([0x80, 0x00, 0x7C, 0x00, 0xFF, 0xFF])
            )
            arq.recordSent(pkt)
        }
        #expect(arq.inFlightCount == 5)

        // Receiver NACKs seq 2 and 4 with windowTop = 5 -> missing bits d = 3 (5-3=2) and d = 1 (5-1=4).
        let nack = ANAARQPacket(
            sessionID: 0x0032,
            sequence: 5,
            status: .nack,
            missingBitmask: (1 << 3) | (1 << 1)
        )
        let action = arq.handleARQ(nack)
        #expect(action.retransmitPayloads.count == 2)
        let firstRetransmit = try ANAWireCodec.decodeScreenPacket(action.retransmitPayloads[0])
        let secondRetransmit = try ANAWireCodec.decodeScreenPacket(action.retransmitPayloads[1])
        if case .tileStream(let sub1, _, let seq1, let cur1, _, _, _) = firstRetransmit,
           case .tileStream(let sub2, _, let seq2, _, _, _, _) = secondRetransmit {
            #expect(sub1 == 0x000E)
            #expect(sub2 == 0x000E)
            #expect(seq1 == 2)
            #expect(seq2 == 4)
            #expect(cur1.h == ANAConstants.hiddenCursorSentinel)
        } else {
            Issue.record("Expected retransmit packets to decode as tileStream sub=0x0E")
        }

        // Cumulative ACK advances window and clears history.
        let ack = ANAARQPacket(sessionID: 0x0032, sequence: 5, status: .ack)
        _ = arq.handleARQ(ack)
        #expect(arq.inFlightCount == 0)
        #expect(arq.ackCount == 1)
        #expect(arq.nackCount == 1)
        #expect(arq.retransmitCount == 2)

        // Sync probe encodes as `0x03 sub=0x0F`.
        let probe = arq.makeSyncProbe()
        if case .arqProbe(let sid, _, let latest) = probe {
            #expect(sid == 0x0032)
            #expect(latest == 5)
        } else {
            Issue.record("Expected tile mode sync probe to be arqProbe")
        }
    }

    // MARK: - Scaling & Pure-Swift PNG Decoder Round-Trip

    @Test("ANARGBAImage scaling and pure-Swift ANAPNGDecoder round-trip cleanly")
    func scalingAndPNGDecoderRoundTrip() throws {
        let src = try Self.makeColorPatternImage(width: 160, height: 120)
        let scaled = try src.scaledToFit(maxWidth: 80, maxHeight: 60, preserveAspectRatio: true, letterbox: true)
        #expect(scaled.width == 80)
        #expect(scaled.height == 60)

        var fb = try ANAFramebuffer(width: 80, height: 60)
        try fb.replaceRGBA(scaled.rgba, width: 80, height: 60)
        guard let pngData = fb.toPNG() else {
            Issue.record("ANAFramebuffer.toPNG() returned nil")
            return
        }

        let decoded = try ANAPNGDecoder.decode(pngData)
        #expect(decoded.width == 80)
        #expect(decoded.height == 60)
        #expect(decoded.rgba == scaled.rgba)
    }

    // MARK: - Full UDP Loopback Integration Test (`ANAShareScreenSession` <-> `ANAMockClientAgent`)

    @Test("Full UDP loopback Share Screen handshake, tile streaming, ARQ ACK, and clean stop")
    func fullUDPLoopbackShareScreen() async throws {
        let agent = ANAMockClientAgent(
            configuration: ANAMockClientAgent.Configuration(
                computerName: "Share Target 922",
                username: "admin",
                password: "secret",
                authProfile: .classicANA4,
                screenWidth: 160,
                screenHeight: 128
            )
        )
        let port = try await agent.startUDP(bindHost: "127.0.0.1", port: 0)
        defer { Task { await agent.stop() } }

        let session = try await ANAClient.connectUDP(
            host: "127.0.0.1",
            port: port,
            name: "Share Target 922",
            username: "admin",
            password: "secret"
        )
        defer { Task { await session.disconnect() } }

        let image = try Self.makeColorPatternImage(width: 160, height: 128)
        let share = try await session.startShareScreen(
            options: ANAShareScreenOptions(mode: .tile16Bit, framesPerSecond: 5.0),
            sourceSize: (image.width, image.height)
        )
        #expect(share.targetWidth == 160)
        #expect(share.targetHeight == 128)
        #expect(share.encodingMode == .tile16Bit)

        let sentPackets = try await share.sendFrame(image, forceKeyFrame: true)
        #expect(sentPackets > 0)

        // Allow receiver to composite and send `0x05` ACK.
        try await Task.sleep(for: .milliseconds(100))

        // Verify mock client reports receiving shared screen and decoded pixels match!
        #expect(await agent.isReceivingSharedScreen())
        let receivedFB = await agent.receivedSharedScreenFramebuffer()
        #expect(receivedFB != nil)
        if let receivedFB {
            #expect(receivedFB.width == 160)
            #expect(receivedFB.height == 128)
            let expected0 = ANAMacSystemPalette.unpackRGB555(
                ANAMacSystemPalette.packRGB555(r: image.rgba[0], g: image.rgba[1], b: image.rgba[2])
            )
            #expect(receivedFB.rgba[0] == expected0.r)
            #expect(receivedFB.rgba[1] == expected0.g)
            #expect(receivedFB.rgba[2] == expected0.b)
        }

        await share.stop()
        try await Task.sleep(for: .milliseconds(50))

        let stats = await share.stats
        #expect(stats.framesSent == 1)
        #expect(stats.packetsSent == sentPackets)
        #expect(stats.acksReceived >= 1)
        #expect(!stats.isActive)

        let log = await agent.snapshotLog()
        #expect(log.shareScreenStartCount == 1)
        #expect(log.shareScreenStopCount == 1)
        #expect(log.shareScreenPacketsReceived >= sentPackets)
        #expect(!(await agent.isReceivingSharedScreen()))
    }
}
