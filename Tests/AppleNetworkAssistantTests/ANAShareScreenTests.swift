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
import TestSupport
@testable import AppleNetworkAssistant
import AppleTalkCore
import Utilities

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

    @Test("Pure-Swift MacIconParser.encodePNG -> ANAPNGDecoder.decode preserves exact RGBA pixels across multi-block images")
    func pureSwiftPNGEncodeDecodeRoundTrip() throws {
        // 1. Small 1x1 pixel with non-trivial alpha
        let px1: [UInt8] = [0x12, 0x34, 0x56, 0x78]
        let png1 = try #require(MacIconParser.encodePNG(rgba: Data(px1), width: 1, height: 1))
        let dec1 = try ANAPNGDecoder.decode(png1)
        #expect(dec1.width == 1)
        #expect(dec1.height == 1)
        #expect(dec1.rgba == px1)

        // 2. Large 200x160 RGBA image (128,160 scanline bytes > 65,535 -> spans multiple RFC 1951 stored blocks)
        let w = 200
        let h = 160
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let off = (y * w + x) * 4
                rgba[off] = UInt8((x * 3 + y) & 0xFF)
                rgba[off + 1] = UInt8((y * 5 + 17) & 0xFF)
                rgba[off + 2] = UInt8(((x ^ y) * 7) & 0xFF)
                rgba[off + 3] = UInt8(((x + y * 2) % 256))
            }
        }
        let pngLarge = try #require(MacIconParser.encodePNG(rgba: Data(rgba), width: w, height: h))
        let decLarge = try ANAPNGDecoder.decode(pngLarge)
        #expect(decLarge.width == w)
        #expect(decLarge.height == h)
        #expect(decLarge.rgba == rgba)

        // 3. Invalid inputs return nil / throw cleanly
        #expect(MacIconParser.encodePNG(rgba: Data(px1), width: 0, height: 1) == nil)
        #expect(MacIconParser.encodePNG(rgba: Data([0x01, 0x02]), width: 1, height: 1) == nil)
        #expect(throws: (any Error).self) {
            _ = try ANAPNGDecoder.decode(Data([0x00, 0x01, 0x02, 0x03]))
        }
    }

    @Test("A workstation that stops acknowledging ends the session", .timeLimit(.minutes(1)))
    func silentWorkstation() async throws {
        let agent = ANAMockClientAgent(configuration: .init(
            computerName: "Silent", username: "admin", password: "secret", authProfile: .classicANA4,
            screenWidth: 320, screenHeight: 256
        ))
        let port = try await agent.startUDP(bindHost: "127.0.0.1", port: 0)
        let session = try await ANAClient.connectUDP(host: "127.0.0.1", port: port, name: "Silent", password: "secret")
        let image = try Self.makeColorPatternImage(width: 320, height: 256)
        let share = try await session.startShareScreen(
            options: ANAShareScreenOptions(mode: .tile16Bit, framesPerSecond: 5.0, acknowledgementTimeout: .milliseconds(300)),
            sourceSize: (image.width, image.height)
        )
        await agent.stop()
        await #expect(throws: ANAClientError.self) {
            for _ in 0..<40 { _ = try await share.sendFrame(image, forceKeyFrame: true) }
        }
        #expect(await share.stats.isActive == false)
        await session.disconnect()
    }

    @Test("A frame is never scaled beyond the largest screen")
    func scaleLimit() throws {
        let image = try Self.makeColorPatternImage(width: 32, height: 32)
        #expect(throws: ANAWireError.self) {
            _ = try image.scaledToFit(maxWidth: 65_534, maxHeight: 65_535, letterbox: true)
        }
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

        // Wait for receiver to composite and send `0x05` ACK.
        let ackDeadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < ackDeadline {
            if await agent.receivedSharedScreenFramebuffer() != nil,
               (await share.stats).acksReceived >= 1 {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }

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
        let stopDeadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < stopDeadline {
            if !(await agent.isReceivingSharedScreen()),
               (await agent.snapshotLog()).shareScreenStopCount >= 1 {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }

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

    // MARK: - Pure-Swift Netpbm Binary PPM (`P6`) Decoder Tests

    @Test("ANAPPMDecoder decodes 8-bit P6, comments, custom maxval, 16-bit big-endian samples, and rejects malformed inputs")
    func ppmDecoderComprehensive() throws {
        // 1. Standard P6 with comments, CRLF whitespace, and first pixel byte == 0x20 (space)
        //    to prove single-whitespace header termination does NOT swallow raster bytes!
        let header = "P6\n# Created by grim -t ppm -\n2 # width comment\n2\r\n# maxval\n255\n"
        var bytes = Array(header.utf8)
        let rgbPixels: [UInt8] = [
            0x20, 0x0A, 0x0D, // Pixel (0,0): starts with ASCII space/LF/CR!
            0xFF, 0x00, 0x80, // Pixel (1,0)
            0x10, 0x20, 0x30, // Pixel (0,1)
            0xAA, 0xBB, 0xCC, // Pixel (1,1)
        ]
        bytes.append(contentsOf: rgbPixels)

        let img = try ANAPPMDecoder.decode(Data(bytes))
        #expect(img.width == 2)
        #expect(img.height == 2)
        #expect(img.rgba == [
            0x20, 0x0A, 0x0D, 0xFF,
            0xFF, 0x00, 0x80, 0xFF,
            0x10, 0x20, 0x30, 0xFF,
            0xAA, 0xBB, 0xCC, 0xFF,
        ])

        // 2. Non-255 8-bit maxval (e.g. maxval = 15 -> 15 maps to 255, 0 maps to 0).
        var lowMax = Array("P6 2 1 15 ".utf8)
        lowMax.append(contentsOf: [15, 0, 5, 0, 15, 10])
        let scaled8 = try ANAPPMDecoder.decode(lowMax)
        #expect(scaled8.rgba[0] == 255)
        #expect(scaled8.rgba[1] == 0)
        #expect(scaled8.rgba[2] == 85) // (5 * 255) / 15 == 85
        #expect(scaled8.rgba[4] == 0)
        #expect(scaled8.rgba[5] == 255)
        #expect(scaled8.rgba[6] == 170) // (10 * 255) / 15 == 170

        // 3. 16-bit big-endian maxval (65535).
        var ppm16 = Array("P6\n1 1\n65535\n".utf8)
        ppm16.append(contentsOf: [0xFF, 0xFF, 0x80, 0x00, 0x00, 0x00])
        let img16 = try ANAPPMDecoder.decode(ppm16)
        #expect(img16.rgba[0] == 255)
        #expect(img16.rgba[1] == 127 || img16.rgba[1] == 128)
        #expect(img16.rgba[2] == 0)
        #expect(img16.rgba[3] == 255)

        // 4. Reject non-P6 magic, invalid maxval, and truncated raster.
        #expect(throws: ANAHostCaptureError.self) {
            _ = try ANAPPMDecoder.decode(Data("P3\n1 1\n255\n0 0 0".utf8))
        }
        #expect(throws: ANAHostCaptureError.self) {
            _ = try ANAPPMDecoder.decode(Data("P6\n1 1\n0\n\0\0\0".utf8))
        }
        #expect(throws: ANAHostCaptureError.self) {
            _ = try ANAPPMDecoder.decode(Data("P6\n4 4\n255\n\0\0\0".utf8))
        }
    }

    // MARK: - BGRA -> RGBA Conversion with Padded Stride (`bytesPerRow`) & Capture Geometry

    @Test("ANAPixelConverter converts BGRA with padded bytesPerRow stride cleanly and computes even aspect-preserving capture sizes")
    func bgraStrideAndCaptureGeometry() throws {
        // 3x2 image with padded bytesPerRow = 16 (minRowBytes = 12, 4 trailing padding bytes per row).
        let width = 3
        let height = 2
        let bytesPerRow = 16
        let bgra: [UInt8] = [
            // Row 0: [B, G, R, A] x 3 + 4 junk padding bytes
            0x33, 0x22, 0x11, 0x00,   0x66, 0x55, 0x44, 0x80,   0x99, 0x88, 0x77, 0xFF,   0xDE, 0xAD, 0xBE, 0xEF,
            // Row 1: [B, G, R, A] x 3 + 4 junk padding bytes
            0xCC, 0xBB, 0xAA, 0x10,   0x10, 0xF0, 0x20, 0x20,   0x01, 0x02, 0x03, 0x30,   0xCA, 0xFE, 0xBA, 0xBE,
        ]
        let expectedRGBA: [UInt8] = [
            0x11, 0x22, 0x33, 0xFF,   0x44, 0x55, 0x66, 0xFF,   0x77, 0x88, 0x99, 0xFF,
            0xAA, 0xBB, 0xCC, 0xFF,   0x20, 0xF0, 0x10, 0xFF,   0x03, 0x02, 0x01, 0xFF,
        ]

        let converted = try ANAPixelConverter.convertBGRA(
            bytes: bgra,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow
        )
        #expect(converted.width == 3)
        #expect(converted.height == 2)
        #expect(converted.rgba == expectedRGBA)

        #if !os(WASI)
        // Exercise the strict-memory-safe raw pointer path (identical to macOS CVPixelBuffer path).
        let ptrConverted: ANARGBAImage = try bgra.withUnsafeBytes { raw in
            let base = try #require(raw.baseAddress)
            return try unsafe ANAPixelConverter.convertBGRAPointer(
                baseAddress: base,
                byteCount: raw.count,
                width: width,
                height: height,
                bytesPerRow: bytesPerRow
            )
        }
        #expect(ptrConverted == converted)
        #endif

        // Reject invalid stride smaller than width * 4.
        #expect(throws: ANAHostCaptureError.self) {
            _ = try ANAPixelConverter.convertBGRA(bytes: bgra, width: 4, height: 2, bytesPerRow: 12)
        }

        // Aspect-preserving capture size clamps down to Classic Mac bounds with even width and no upscaling.
        let retinaTo1024 = ANAPixelConverter.computeCaptureSize(
            sourceWidth: 2560, sourceHeight: 1600, maxWidth: 1024, maxHeight: 768
        )
        #expect(retinaTo1024.width == 1024)
        #expect(retinaTo1024.height == 640)
        #expect(retinaTo1024.width % 2 == 0)

        let smallNoUpscale = ANAPixelConverter.computeCaptureSize(
            sourceWidth: 641, sourceHeight: 480, maxWidth: 1024, maxHeight: 768
        )
        #expect(smallNoUpscale.width == 640) // Even-aligned, not upscaled to 1024
        #expect(smallNoUpscale.height == 480)
    }

    // MARK: - Linux Wayland & X11 Display/Window Enumeration Parser Tests

    /// The terminal (1) is the back one of two tiled windows, or under the floating window 3.
    @Test("A window of Sway is shown only while nothing covers it", arguments: [
        ("1", "", true), ("2", "", true), ("3", "", true), ("9", "", false),
        ("1", #"{"id":3,"type":"floating_con","visible":true,"rect":{"x":50,"y":50,"width":20,"height":20}}"#, false),
        ("3", #"{"id":3,"type":"floating_con","visible":true,"rect":{"x":50,"y":50,"width":20,"height":20}}"#, true),
        ("2", #"{"id":3,"type":"floating_con","visible":true,"rect":{"x":50,"y":50,"width":20,"height":20}}"#, true),
    ])
    func placeInSway(id: String, floating: String, isVisible: Bool) throws {
        let tree = Data("""
        {"id":0,"type":"root","nodes":[{"id":5,"type":"workspace","nodes":[
          {"id":1,"type":"con","name":"Terminal","visible":true,"rect":{"x":0,"y":0,"width":100,"height":100}},
          {"id":2,"type":"con","name":"Mail","visible":true,"rect":{"x":100,"y":0,"width":100,"height":100}},
          {"id":9,"type":"con","name":"Elsewhere","visible":false,"rect":{"x":0,"y":0,"width":100,"height":100}}
        ],"floating_nodes":[\(floating)]}]}
        """.utf8)
        let place = ANALinuxCaptureParser.placeOfSwayWindow(id: id, tree: tree)
        if id == "3", floating.isEmpty {
            #expect(place == .closed)
        } else if isVisible {
            guard case .visible(let window)? = place else { Issue.record("\(String(describing: place))"); return }
            #expect(window.id == id)
        } else {
            #expect(place == .hidden)
        }
    }

    @Test("A window of Hyprland is shown only while nothing covers it", arguments: [
        ("0xa", #""floating":false,"fullscreen":0,"workspace":{"id":2}"#, true),
        ("0xa", #""floating":true,"fullscreen":0,"workspace":{"id":1}"#, false),
        ("0xa", #""floating":false,"fullscreen":true,"workspace":{"id":1}"#, false),
        ("0xa", #""floating":false,"fullscreen":0,"workspace":{"id":-98}"#, false),
        ("0xb", #""floating":true,"fullscreen":0,"workspace":{"id":1}"#, true),
        ("0xb", #""floating":false,"fullscreen":0,"workspace":{"id":2}"#, false),
    ])
    func placeInHyprland(id: String, other: String, isVisible: Bool) throws {
        let clients = Data("""
        [{"address":"0xa","mapped":true,"hidden":false,"at":[0,0],"size":[100,100],"title":"Terminal","floating":false,
          "fullscreen":0,"workspace":{"id":1}},
         {"address":"0xb","mapped":true,"hidden":false,"at":[50,50],"size":[100,100],"title":"Mail",\(other)}]
        """.utf8)
        let monitors = Data("""
        [{"id":0,"name":"DP-1","width":800,"height":600,"x":0,"y":0,"activeWorkspace":{"id":1},"specialWorkspace":{"id":-98}}]
        """.utf8)
        let place = ANALinuxCaptureParser.placeOfHyprlandWindow(id: id, clients: clients, monitors: monitors)
        if isVisible {
            guard case .visible(let window)? = place else { Issue.record("\(String(describing: place))"); return }
            #expect(window.id == id)
        } else {
            #expect(place == .hidden)
        }
        #expect(ANALinuxCaptureParser.placeOfHyprlandWindow(id: "0xc", clients: clients, monitors: monitors) == .closed)
    }

    @Test("ANALinuxCaptureParser parses swaymsg, hyprctl, wlr-randr, xrandr, and wmctrl accurately")
    func linuxCaptureParsers() throws {
        // 1. Sway outputs + tree
        let swayOutputsJSON = Data("""
        [
          {"name":"HDMI-A-1","make":"Dell","model":"U2720Q","active":true,"primary":false,"rect":{"x":1920,"y":0,"width":2560,"height":1440}},
          {"name":"eDP-1","make":"Apple","model":"Built-in","active":true,"primary":true,"rect":{"x":0,"y":0,"width":1920,"height":1080}},
          {"name":"DP-2","active":false,"rect":{"x":0,"y":0,"width":0,"height":0}}
        ]
        """.utf8)
        let swayDisplays = ANALinuxCaptureParser.parseSwayOutputs(swayOutputsJSON)
        #expect(swayDisplays.count == 2)
        #expect(swayDisplays[0].nativeID == "eDP-1")
        #expect(swayDisplays[0].isPrimary)
        #expect(swayDisplays[0].width == 1920 && swayDisplays[0].height == 1080)
        #expect(swayDisplays[1].nativeID == "HDMI-A-1")
        #expect(swayDisplays[1].x == 1920 && swayDisplays[1].width == 2560)

        let swayTreeJSON = Data("""
        {
          "id": 1, "type": "root",
          "nodes": [
            {
              "id": 2, "type": "output", "name": "eDP-1",
              "nodes": [
                {
                  "id": 10, "type": "workspace", "name": "1",
                  "nodes": [
                    {"id": 42, "type": "con", "name": "AfterTalk — Chooser", "app_id": "AfterTalkGUI", "pid": 1234, "visible": true, "rect": {"x": 40, "y": 50, "width": 640, "height": 480}},
                    {"id": 43, "type": "con", "name": "Hidden Tab", "app_id": "firefox", "pid": 1235, "visible": false, "rect": {"x": 0, "y": 0, "width": 1200, "height": 800}}
                  ],
                  "floating_nodes": [
                    {"id": 44, "type": "floating_con", "name": "Terminal", "window_properties": {"class": "Alacritty"}, "pid": 1236, "visible": true, "rect": {"x": 2000, "y": 100, "width": 800, "height": 500}}
                  ]
                }
              ]
            }
          ]
        }
        """.utf8)
        let swayWindows = ANALinuxCaptureParser.parseSwayTreeWindows(swayTreeJSON, displays: swayDisplays)
        #expect(swayWindows.count == 2)
        #expect(swayWindows[0].id == "42")
        #expect(swayWindows[0].appName == "AfterTalkGUI")
        #expect(swayWindows[0].displayIndex == 1)
        #expect(swayWindows[1].id == "44")
        #expect(swayWindows[1].appName == "Alacritty")
        #expect(swayWindows[1].displayIndex == 2)

        // 2. Hyprland monitors + clients
        let hyprMonitorsJSON = Data("""
        [
          {"id":0,"name":"DP-1","description":"LG UltraFine","width":2560,"height":1440,"x":0,"y":0,"focused":true,"disabled":false},
          {"id":1,"name":"DP-2","description":"Side Monitor","width":1920,"height":1080,"x":2560,"y":0,"focused":false,"disabled":false}
        ]
        """.utf8)
        let hyprDisplays = ANALinuxCaptureParser.parseHyprlandMonitors(hyprMonitorsJSON)
        #expect(hyprDisplays.count == 2)
        #expect(hyprDisplays[0].nativeID == "DP-1")

        let hyprClientsJSON = Data("""
        [
          {"address":"0x55a1b2c3","mapped":true,"hidden":false,"at":[100,80],"size":[1024,768],"class":"firefox","title":"Macintosh Garden","monitor":0},
          {"address":"0x55a1b2c4","mapped":false,"hidden":true,"at":[0,0],"size":[800,600],"class":"hidden","title":"Invisible","monitor":0}
        ]
        """.utf8)
        let hyprWindows = ANALinuxCaptureParser.parseHyprlandClients(hyprClientsJSON, displays: hyprDisplays)
        #expect(hyprWindows.count == 1)
        #expect(hyprWindows[0].id == "0x55a1b2c3")
        #expect(hyprWindows[0].displayName == "firefox — Macintosh Garden")

        // 3. wlr-randr
        let wlrText = """
        HEADLESS-1 "Headless output 1"
          Enabled: yes
          Modes:
            1280x720 px, 60.000000 Hz (preferred, current)
          Position: 0,0
        DP-3 "Disabled Monitor"
          Enabled: no
        """
        let wlrDisplays = ANALinuxCaptureParser.parseWlrRandr(wlrText)
        #expect(wlrDisplays.count == 1)
        #expect(wlrDisplays[0].nativeID == "HEADLESS-1")
        #expect(wlrDisplays[0].width == 1280 && wlrDisplays[0].height == 720)

        // 4. xrandr + wmctrl
        let xrandrText = """
        Screen 0: minimum 320 x 200, current 3840 x 1080, maximum 16384 x 16384
        HDMI-1 connected 1920x1080+1920+0 (normal left inverted right x axis y axis) 527mm x 296mm
           1920x1080     60.00*+
        DP-1 connected primary 1920x1080+0+0 (normal left inverted right x axis y axis) 527mm x 296mm
           1920x1080     60.00*+
        VGA-1 disconnected (normal left inverted right x axis y axis)
        """
        let xDisplays = ANALinuxCaptureParser.parseXrandr(xrandrText)
        #expect(xDisplays.count == 2)
        #expect(xDisplays[0].nativeID == "DP-1")
        #expect(xDisplays[0].isPrimary)
        #expect(xDisplays[1].nativeID == "HDMI-1")
        #expect(xDisplays[1].x == 1920)

        let wmctrlText = """
        0x01e00003 -1 0    0    1920 32   xfce4-panel.Xfce4-panel  linuxbox xfce4-panel
        0x02400007  0 120  90   1024 768  Navigator.Firefox        linuxbox Classic Mac Guide - Firefox
        0x02800011  0 2020 100  800  600  xterm.XTerm              linuxbox user@linuxbox: ~/aftertalk
        """
        let xWindows = ANALinuxCaptureParser.parseWmctrl(wmctrlText, includesWMClass: true, displays: xDisplays)
        #expect(xWindows.count == 2) // sticky panel desktop -1 filtered out
        #expect(xWindows[0].id == "0x02400007")
        #expect(xWindows[0].windowID == 0x02400007)
        #expect(xWindows[0].appName == "Firefox")
        #expect(xWindows[0].title == "Classic Mac Guide - Firefox")
        #expect(xWindows[0].displayIndex == 1)
        #expect(xWindows[1].displayIndex == 2)

        // 5. Target resolution against enumerated sources
        let sources = ANAHostCaptureSources(
            displays: xDisplays,
            windows: xWindows,
            backend: "X11 (ffmpeg x11grab)",
            permissionGranted: true
        )
        let byName = try ANAHostScreenCapture.resolveTarget(.displayNamed("HDMI-1"), in: sources)
        #expect(byName.display?.index == 2)
        let byTitle = try ANAHostScreenCapture.resolveTarget(.windowTitle("classic mac"), in: sources)
        #expect(byTitle.window?.id == "0x02400007")
        let byID = try ANAHostScreenCapture.resolveTarget(.windowID("0x02800011"), in: sources)
        #expect(byID.window?.appName == "XTerm")
        #expect(throws: ANAHostCaptureError.self) {
            _ = try ANAHostScreenCapture.resolveTarget(.windowTitle("nonexistent-app"), in: sources)
        }
    }

    // MARK: - Live Multi-Frame Streaming (`ANAHostCaptureStream` -> `ANAShareScreenSession`)

    @Test("ANAHostCaptureStream streams animated multi-frame dirty-tile updates into ANAShareScreenSession over UDP loopback")
    func multiFrameLiveStreamDirtyTileDiffing() async throws {
        let agent = ANAMockClientAgent(
            configuration: ANAMockClientAgent.Configuration(
                computerName: "Stream Target 922",
                username: "admin",
                password: "secret",
                authProfile: .ard12DHEX,
                screenWidth: 160,
                screenHeight: 128
            )
        )
        let port = try await agent.startUDP(bindHost: "127.0.0.1", port: 0)
        defer { Task { await agent.stop() } }

        let session = try await ANAClient.connectUDP(
            host: "127.0.0.1",
            port: port,
            name: "Stream Target 922",
            username: "admin",
            password: "secret"
        )
        defer { Task { await session.disconnect() } }

        // Build 4 frames:
        // - Frame 0: base pattern (20 dirty tiles)
        // - Frame 1: identical to Frame 0 (0 dirty tiles!)
        // - Frame 2: only top-left 32x32 tile modified (1 dirty tile!)
        // - Frame 3: top-left + bottom-right tiles modified (2 dirty tiles!)
        let baseImg = try Self.makeColorPatternImage(width: 160, height: 128, seed: 0)
        var rgba2 = baseImg.rgba
        for y in 0..<16 {
            for x in 0..<16 {
                let off = (y * 160 + x) * 4
                rgba2[off] = 0x10; rgba2[off + 1] = 0xE8; rgba2[off + 2] = 0x28; rgba2[off + 3] = 0xFF
            }
        }
        let frame2 = try ANARGBAImage(width: 160, height: 128, rgba: rgba2)

        var rgba3 = rgba2
        for y in 112..<128 {
            for x in 144..<160 {
                let off = (y * 160 + x) * 4
                rgba3[off] = 0xF8; rgba3[off + 1] = 0xE0; rgba3[off + 2] = 0x10; rgba3[off + 3] = 0xFF
            }
        }
        let frame3 = try ANARGBAImage(width: 160, height: 128, rgba: rgba3)

        let share = try await session.startShareScreen(
            options: ANAShareScreenOptions(mode: .tile16Bit, framesPerSecond: 30.0),
            sourceSize: (160, 128)
        )

        let framesToEmit = [baseImg, baseImg, frame2, frame3]
        let asyncFrames = AsyncThrowingStream<ANARGBAImage, any Error> { continuation in
            Task {
                for f in framesToEmit {
                    continuation.yield(f)
                    try? await Task.sleep(for: .milliseconds(45))
                }
                continuation.finish()
            }
        }
        let captureStream = ANAHostCaptureStream(
            frames: asyncFrames,
            initialSourceSize: (160, 128),
            backend: "SyntheticMultiFrameTest"
        )
        try await share.stream(from: captureStream, duration: .seconds(5))
        let settleDeadline = ContinuousClock.now + .seconds(3)
        let expectedBR = ANAMacSystemPalette.unpackRGB555(ANAMacSystemPalette.packRGB555(r: 0xF8, g: 0xE0, b: 0x10))
        let brOff = (120 * 160 + 150) * 4
        while ContinuousClock.now < settleDeadline {
            if (await share.stats).acksReceived >= 1,
               let fb = await agent.receivedSharedScreenFramebuffer(),
               fb.rgba.count > brOff + 2,
               fb.rgba[brOff] == expectedBR.r,
               fb.rgba[brOff + 1] == expectedBR.g,
               fb.rgba[brOff + 2] == expectedBR.b {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        await share.stop()

        let stats = await share.stats
        // Frame 0 (20 tiles) + Frame 1 (0 tiles, skipped) + Frame 2 (1 tile) + Frame 3 (1 new tile) = 22 dirty tiles across 3 transmitted frames!
        #expect(stats.framesSent == 3)
        #expect(stats.dirtyRegionsEncoded == 22)
        #expect(stats.acksReceived >= 1)

        // Verify both top-left and bottom-right animated pixels arrived accurately on the mock Mac!
        let receivedFB = try #require(await agent.receivedSharedScreenFramebuffer())
        let expectedTL = ANAMacSystemPalette.unpackRGB555(ANAMacSystemPalette.packRGB555(r: 0x10, g: 0xE8, b: 0x28))
        #expect(receivedFB.rgba[0] == expectedTL.r)
        #expect(receivedFB.rgba[1] == expectedTL.g)
        #expect(receivedFB.rgba[2] == expectedTL.b)
        #expect(receivedFB.rgba[brOff] == expectedBR.r)
        #expect(receivedFB.rgba[brOff + 1] == expectedBR.g)
        #expect(receivedFB.rgba[brOff + 2] == expectedBR.b)
    }
}
