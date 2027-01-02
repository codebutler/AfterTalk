// ANAAudioTests.swift
// AppleNetworkAssistantTests
//
// Unit and loopback integration tests for authentic Apple Network Assistant 4.0
// Audio Announce and Two-Way Voice Talk (`0x0032` / `0x0033`):
// - Exact 516-byte (`0x0204`) `ANAAudioControlPacket` wire layout verification
// - Pure-Swift PCM 8-bit, MACE 3:1 (`MAC3`), and MACE 6:1 (`MAC6`) encode/decode round-trips
// - Cross-verification of MACE 3:1 & MACE 6:1 encoded streams through `MacSoundDecoder` (`cmpSH`)
// - RIFF WAVE (`.wav`) 8/16/24/32-bit stereo/44.1kHz decoding, resampling, and encoding
// - End-to-end Announce & Talk sessions over AppleTalk DDP (`0x27`/`0xAF`) and IPv4 UDP (`127.0.0.1`)

import Foundation
import Testing
import TestSupport
@testable import AppleNetworkAssistant
import AppleTalkCore
import ClassicMacFormats

@Suite("ANA 4.0 Audio Announce & Talk Codec and Session Tests", .timeLimit(.minutes(1)))
struct ANAAudioTests {

    @Test("Opcode 0x0032 Audio Control encodes exact 516-byte PROc 1001 wire layout")
    func testControlPacket516ByteWireLayout() throws {
        let atAddr = ANANetAddress.appleTalk(AppleTalkAddress(network: 100, node: 42, socket: 0x27))
        let ipAddr = ANANetAddress.ipv4(address: 0xC0A8_0132, port: 3283)

        let pkt = ANAAudioControlPacket.startReceive(
            compression: .mace3,
            sampleRateFixed: ANAAudioConstants.sampleRate22254Fixed,
            senderAddresses: [atAddr, ipAddr]
        )
        let wire = pkt.encode()
        #expect(wire.count == 516)

        // +0x00..+0x01: command = 1 (startReceive)
        #expect(wire[0] == 0x00 && wire[1] == 0x01)
        // +0x02..+0x05: sampleRate = 0x56EE8BA3 (22,254.545 Hz)
        #expect(wire[2] == 0x56 && wire[3] == 0xEE && wire[4] == 0x8B && wire[5] == 0xA3)
        // +0x06..+0x07: sampleSize = 8
        #expect(wire[6] == 0x00 && wire[7] == 0x08)
        // +0x08..+0x09: compressionID = 3 (MACE 3:1)
        #expect(wire[8] == 0x00 && wire[9] == 0x03)
        // +0x0A..+0x0D: compressionType = 'MAC3' (0x4D414333)
        #expect(wire[10] == 0x4D && wire[11] == 0x41 && wire[12] == 0x43 && wire[13] == 0x33)
        // +0x0E..+0x0F: addressCount = 2
        #expect(wire[14] == 0x00 && wire[15] == 0x02)
        // +0x10..+0x19: AppleTalk NetAddress (type 1, net 100, node 42, sock 0x27)
        #expect(wire[16] == 0x01 && wire[18] == 0x00 && wire[19] == 0x64 && wire[20] == 42 && wire[21] == 0x27)
        // +0x1A..+0x23: IPv4 NetAddress (type 2, 192.168.1.50:3283)
        #expect(wire[26] == 0x02 && wire[28] == 192 && wire[29] == 168 && wire[30] == 1 && wire[31] == 50)
        #expect(wire[32] == 0x0C && wire[33] == 0xD3)

        let decoded = try ANAAudioControlPacket.decode(wire)
        #expect(decoded == pkt)

        // Stop & query packets are also strictly 516 bytes.
        let stopWire = ANAAudioControlPacket.stop().encode()
        #expect(stopWire.count == 516)
        #expect(try ANAAudioControlPacket.decode(stopWire).command == .stop)

        let queryWire = ANAAudioControlPacket.queryStatus().encode()
        #expect(queryWire.count == 516)
        #expect(try ANAAudioControlPacket.decode(queryWire).command == .queryStatus)
    }

    @Test("PCM 8-bit, MACE 3:1, and MACE 6:1 round-trip cleanly with high waveform correlation")
    func testAudioCodecRoundTrips() async {
        await onOwnThreads {
            let tone = ANAAudioCodec.synthesizeTone(
                frequencyHz: 440.0,
                durationSeconds: 0.2,
                sampleRateHz: 22050.0,
                amplitude: 0.6
            )
            // Trim to exact multiple of 6 samples for 1:1 comparison.
            let alignedCount = (tone.count / 6) * 6
            let src = Array(tone.prefix(alignedCount))

            for compression in ANAAudioCompression.allCases {
                var encState = ANAAudioCodecState()
                let encoded = ANAAudioCodec.encode(monoFloat: src, compression: compression, state: &encState)

                switch compression {
                case .pcm:
                    #expect(encoded.count == alignedCount)
                case .mace3:
                    #expect(encoded.count == (alignedCount / 6) * 2)
                case .mace6:
                    #expect(encoded.count == (alignedCount / 6))
                }

                // Chunking obeys the 512-byte PROc 1001 limit and frame alignment.
                let chunks = ANAAudioCodec.chunkEncodedAudio(encoded, compression: compression)
                #expect(!chunks.isEmpty)
                for chunk in chunks {
                    #expect(chunk.count <= ANAAudioConstants.maxDataPayloadSize)
                    #expect(chunk.count % compression.bytesPerPacketFrame == 0)
                }

                var decState = ANAAudioCodecState()
                var decoded: [Float] = []
                for chunk in chunks {
                    decoded.append(contentsOf: ANAAudioCodec.decodeToMonoFloat(chunk, compression: compression, state: &decState))
                }
                #expect(decoded.count == alignedCount)

                // Verify strong positive Pearson correlation between source and reconstructed signal.
                // Skip initial 24-sample MACE predictor warmup transient.
                var dot: Double = 0
                var normA: Double = 0
                var normB: Double = 0
                for i in 24..<alignedCount {
                    let a = Double(src[i])
                    let b = Double(decoded[i])
                    dot += a * b
                    normA += a * a
                    normB += b * b
                }
                let corr = dot / (sqrt(normA) * sqrt(normB))
                switch compression {
                case .pcm:
                    #expect(corr > 0.999)
                case .mace3:
                    #expect(corr > 0.95)
                case .mace6:
                    #expect(corr > 0.70)
                }
            }
        }
    }

    @Test("MACE 3:1 and MACE 6:1 encoded packets decode validly in Classic MacSoundDecoder")
    func testMACECrossVerificationWithMacSoundDecoder() async throws {
        try await onOwnThreads {
            let chime = ANAAudioCodec.synthesizeChime(sampleRateHz: 22050.0, amplitude: 0.6)
            let alignedCount = (chime.count / 6) * 6
            let src = Array(chime.prefix(alignedCount))

            for compression in [ANAAudioCompression.mace3, ANAAudioCompression.mace6] {
                var state = ANAAudioCodecState()
                let encoded = ANAAudioCodec.encode(monoFloat: src, compression: compression, state: &state)
                let packetCount = UInt32(alignedCount / 6)

                // Build an authentic Classic Mac Format 1 'snd ' resource with a 64-byte CmpSoundHeader (`cmpSH`).
                var snd = Data()
                func append16(_ v: UInt16) {
                    snd.append(UInt8((v >> 8) & 0xFF))
                    snd.append(UInt8(v & 0xFF))
                }
                func append32(_ v: UInt32) {
                    snd.append(UInt8((v >> 24) & 0xFF))
                    snd.append(UInt8((v >> 16) & 0xFF))
                    snd.append(UInt8((v >> 8) & 0xFF))
                    snd.append(UInt8(v & 0xFF))
                }

                // Format 1 header: format=1, numModifiers=1 (sampledSynth=5, init=0), numCommands=1 (bufferCmd|dataOffsetFlag=0x8051)
                append16(1)
                append16(1)
                append16(5)
                append32(0)
                append16(1)
                append16(0x8051)
                append16(0)
                append32(20) // offset to CmpSoundHeader

                // CmpSoundHeader (64 bytes, Inside Macintosh: Sound Ch. 2)
                append32(0) // samplePtr
                append32(1) // numChannels = 1
                append32(ANAAudioConstants.sampleRate22050Fixed) // sampleRate
                append32(0) // loopStart
                append32(0) // loopEnd
                snd.append(0xFE) // encode = cmpSH
                snd.append(0x3C) // baseFrequency = kMiddleC
                append32(packetCount) // numFrames
                snd.append(contentsOf: [UInt8](repeating: 0, count: 10)) // AIFFSampleRate
                append32(0) // markerChunk
                append32(compression.fourCC) // format ('MAC3' or 'MAC6')
                append32(0) // futureUse2
                append32(0) // stateVars
                append32(0) // leftOverSamples
                append16(compression.rawValue) // compressionID (3 or 4)
                append16(compression == .mace3 ? 16 : 8) // packetSize
                append16(compression == .mace3 ? 11 : 13) // snthID
                append16(8) // sampleSize
                snd.append(encoded)

                let decoded = try #require(MacSoundDecoder.decode(snd))
                #expect(decoded.frameCount == alignedCount)
                #expect(abs(decoded.sampleRate - 22050.0) < 1.0)
                #expect(ANAAudioCodec.computeRMSLevel(decoded.samples) > 0.15)
            }
        }
    }

    @Test("RIFF WAVE decoder handles 16-bit stereo 44.1kHz, 8-bit mono, and round-trips encoder")
    func testWAVCodecAndResampling() async throws {
        try await onOwnThreads {
            // 1. Round-trip 16-bit mono WAV at 22,050 Hz
            let original = ANAAudioCodec.synthesizeTone(frequencyHz: 660.0, durationSeconds: 0.1, sampleRateHz: 22050.0)
            let wavBytes = ANAWAVCodec.encodeMono16BitPCM(samples: original, sampleRateHz: 22050.0)
            let decoded = try ANAWAVCodec.decode(wavBytes)
            #expect(decoded.sampleRateHz == 22050.0)
            #expect(decoded.originalChannels == 1)
            #expect(decoded.bitsPerSample == 16)
            #expect(decoded.monoSamples.count == original.count)

            // 2. Build a 44,100 Hz stereo 8-bit unsigned WAV and verify downmix + resampling to 22,050 Hz.
            let frames44k = 4410 // 0.1 s
            var dataChunk = Data(count: frames44k * 2)
            for i in 0..<frames44k {
                let v: UInt8 = (i % 100) < 50 ? 200 : 56
                dataChunk[i * 2] = v
                dataChunk[i * 2 + 1] = v
            }
            var stereoWav = Data()
            func le16(_ v: UInt16) { stereoWav.append(UInt8(v & 0xFF)); stereoWav.append(UInt8((v >> 8) & 0xFF)) }
            func le32(_ v: UInt32) {
                stereoWav.append(UInt8(v & 0xFF)); stereoWav.append(UInt8((v >> 8) & 0xFF))
                stereoWav.append(UInt8((v >> 16) & 0xFF)); stereoWav.append(UInt8((v >> 24) & 0xFF))
            }
            stereoWav.append(contentsOf: [0x52, 0x49, 0x46, 0x46])
            le32(UInt32(36 + dataChunk.count))
            stereoWav.append(contentsOf: [0x57, 0x41, 0x56, 0x45])
            stereoWav.append(contentsOf: [0x66, 0x6D, 0x74, 0x20])
            le32(16); le16(1); le16(2); le32(44100); le32(88200); le16(2); le16(8)
            stereoWav.append(contentsOf: [0x64, 0x61, 0x74, 0x61])
            le32(UInt32(dataChunk.count))
            stereoWav.append(dataChunk)

            let parsedStereo = try ANAWAVCodec.decode(stereoWav)
            #expect(parsedStereo.sampleRateHz == 44100.0)
            #expect(parsedStereo.originalChannels == 2)
            #expect(parsedStereo.bitsPerSample == 8)
            #expect(parsedStereo.monoSamples.count == frames44k)

            let resampled = ANAAudioCodec.resampleMono(parsedStereo.monoSamples, fromRate: 44100.0, toRate: 22050.0)
            #expect(resampled.count == frames44k / 2)
            #expect(ANAAudioCodec.computeRMSLevel(resampled) > 0.3)
        }
    }

    @Test("A WAV file with an impossible sample rate or length is refused")
    func wavLimits() async throws {
        try await onOwnThreads { () throws in
            var wav = ANAWAVCodec.encodeMono16BitPCM(samples: [Float](repeating: 0, count: 5_000), sampleRateHz: 22_050)
            func setRate(_ rate: UInt32) { wav.replaceSubrange(24..<28, with: withUnsafeBytes(of: rate.littleEndian, Array.init)) }
            for rate: UInt32 in [0, 1, 999, 384_001, .max] {
                setRate(rate)
                #expect(throws: ANAWAVError.self) { try ANAWAVCodec.decode(wav) }
            }
            setRate(1_000)
            #expect(try ANAWAVCodec.decode(wav).monoSamples.count == 5_000)
            // Over an hour at the lowest rate.
            wav = ANAWAVCodec.encodeMono16BitPCM(samples: [Float](repeating: 0, count: 3_700_000), sampleRateHz: 1_000)
            #expect(throws: ANAWAVError.self) { try ANAWAVCodec.decode(wav) }
        }
    }

    @Test("End-to-end Audio Announce and Two-Way Talk over AppleTalk DDP 0x27")
    func testEndToEndAudioDDPLoopback() async throws {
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
            configuration: .init(computerName: "Audio Mac 922", authProfile: .classicANA4)
        )
        let macAddr = try await agent.startDDP()
        defer { Task { await agent.stop() } }

        let adminSock = try await adminNode.openSocket(ANAConstants.ddpSocket)
        let endpoint = ANAClientEndpoint(name: "Audio Mac 922", address: macAddr)
        let session = try await ANAClient.connect(
            to: endpoint,
            over: adminSock,
            localAddress: adminSock.boundAddress,
            password: ANAConstants.defaultClassicPassword,
            requestTimeout: .seconds(3),
            closeIOOnTeardown: false
        )

        // 1. Initial audio status query should report idle.
        let initialStatus = try await session.queryAudioStatus()
        #expect(initialStatus.command == .idle)

        // 2. Announce synthesized chime using MACE 3:1 (unpaced for fast unit test).
        let announceCfg = ANAAudioConfiguration(compression: .mace3, paceRealTime: false)
        let stats = try await session.announceTone(chime: true, config: announceCfg)
        #expect(stats.mode == "announce")
        #expect(stats.codec == "mace3")
        #expect(stats.packetsSent > 0)
        #expect(stats.bytesSent > 0)

        let afterAnnounceLog = await agent.snapshotLog()
        #expect(afterAnnounceLog.audioDataPacketsReceived == stats.packetsSent)
        #expect(afterAnnounceLog.audioDataBytesReceived == stats.bytesSent)
        #expect(afterAnnounceLog.audioControlPackets.contains(where: { $0.command == .startReceive && $0.compression == .mace3 }))
        #expect(afterAnnounceLog.audioControlPackets.contains(where: { $0.command == .stop }))

        // 3. Two-Way Talk round-trip (mock agent echoes `0x33` packets back to Admin).
        let talkCfg = ANAAudioConfiguration(compression: .pcm, paceRealTime: false)
        let rxStream = try await session.startAudioTalk(config: talkCfg)
        let activeStatus = try await session.queryAudioStatus()
        #expect(activeStatus.command == .startTalk)

        let probePCM = Data([0x80, 0x90, 0xA0, 0xB0, 0xA0, 0x90, 0x80, 0x70])
        try await session.sendAudioData(probePCM, compression: .pcm)

        var received: Data?
        for await pkt in rxStream {
            received = pkt
            break
        }
        #expect(received == probePCM)

        _ = try await session.stopAudio()
        let finalStatus = try await session.queryAudioStatus()
        #expect(finalStatus.command == .idle)

        await session.disconnect()
        await adminSock.close()
    }

    #if !os(WASI)
    @Test("A WAV chunk that claims 4 GB ends with the file")
    func hugeWAVChunk() throws {
        var wav = ANAWAVCodec.encodeMono16BitPCM(samples: [0, 100, -100, 50], sampleRateHz: 22050.0)
        let data = try #require(wav.range(of: Data("data".utf8)))
        wav.replaceSubrange(data.upperBound..<(data.upperBound + 4), with: [0xFF, 0xFF, 0xFF, 0xFF])
        #expect(try ANAWAVCodec.decode(wav).monoSamples.count == 4)
    }

    @Test("End-to-end Audio Announce (WAV) and Talk over IPv4 UDP 3283 loopback")
    func testEndToEndAudioUDPLoopback() async throws {
        let agent = ANAMockClientAgent(
            configuration: .init(computerName: "UDP Audio Mac", authProfile: .classicANA4)
        )
        let port = try await agent.startUDP(bindHost: "127.0.0.1", port: 0)
        defer { Task { await agent.stop() } }

        let session = try await ANAClient.connectUDP(
            host: "127.0.0.1",
            port: port,
            password: ANAConstants.defaultClassicPassword,
            requestTimeout: .seconds(3)
        )

        let tone = ANAAudioCodec.synthesizeTone(frequencyHz: 880.0, durationSeconds: 0.15, sampleRateHz: 22050.0)
        let wav = ANAWAVCodec.encodeMono16BitPCM(samples: tone, sampleRateHz: 22050.0)
        let cfg = ANAAudioConfiguration(compression: .mace6, paceRealTime: false)
        let stats = try await session.announceWAVData(wav, config: cfg)
        #expect(stats.codec == "mace6")
        #expect(stats.packetsSent > 0)
        #expect(stats.bytesSent > 0)

        let log = await agent.snapshotLog()
        #expect(log.audioDataPacketsReceived == stats.packetsSent)
        #expect(log.audioControlPackets.contains(where: { $0.command == .startReceive && $0.compression == .mace6 }))

        await session.disconnect()
    }
    #endif
}
