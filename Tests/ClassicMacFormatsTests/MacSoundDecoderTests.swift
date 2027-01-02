// MacSoundDecoderTests.swift
// ClassicMacFormatsTests
//
// Comprehensive unit tests for Classic Macintosh 'snd ' resource decoding.

import Foundation
import Testing
@testable import ClassicMacFormats
@testable import Utilities

@Suite struct MacSoundDecoderTests {

    // MARK: - Synthetic Fixture Builders

    private func makeFormat1StdSH(sampleRateFixed: UInt32, samples: [UInt8]) -> Data {
        var d = Data()
        d.appendUInt16BE(1)       // Format 1
        d.appendUInt16BE(1)       // 1 synthesizer record
        d.appendUInt16BE(5)       // sampledSynth
        d.appendUInt32BE(0x0080)  // mono init option
        d.appendUInt16BE(1)       // 1 command
        d.appendUInt16BE(0x8051)  // dataOffsetFlag | bufferCmd (81)
        d.appendUInt16BE(0)       // param1
        d.appendUInt32BE(20)      // param2 = offset to SoundHeader (2+2+6+2+8 = 20)

        // stdSH (22 bytes)
        d.appendUInt32BE(0)                       // samplePtr
        d.appendUInt32BE(UInt32(samples.count))   // length
        d.appendUInt32BE(sampleRateFixed)         // sampleRate (16.16 fixed)
        d.appendUInt32BE(0)                       // loopStart
        d.appendUInt32BE(0)                       // loopEnd
        d.append(0x00)                            // encode = stdSH
        d.append(60)                              // baseFrequency (middle C)
        d.append(contentsOf: samples)
        return d
    }

    private func makeFormat1ExtSH16Stereo(sampleRateFixed: UInt32, frames: [(Int16, Int16)]) -> Data {
        var d = Data()
        d.appendUInt16BE(1)       // Format 1
        d.appendUInt16BE(1)       // 1 synth
        d.appendUInt16BE(5)       // sampledSynth
        d.appendUInt32BE(0x00C0)  // stereo
        d.appendUInt16BE(1)       // 1 command
        d.appendUInt16BE(0x8051)  // bufferCmd with dataOffsetFlag
        d.appendUInt16BE(0)
        d.appendUInt32BE(20)      // offset to extSH

        // extSH (64 bytes)
        d.appendUInt32BE(0)                      // +0 samplePtr
        d.appendUInt32BE(2)                      // +4 numChannels = 2
        d.appendUInt32BE(sampleRateFixed)        // +8 sampleRate
        d.appendUInt32BE(0)                      // +12 loopStart
        d.appendUInt32BE(0)                      // +16 loopEnd
        d.append(0xFF)                           // +20 encode = extSH
        d.append(60)                             // +21 baseFrequency
        d.appendUInt32BE(UInt32(frames.count))   // +22 numFrames
        d.append(Data(count: 10))                // +26 AIFFSampleRate
        d.appendUInt32BE(0)                      // +36 markerChunk
        d.appendUInt32BE(0)                      // +40 instrumentChunks
        d.appendUInt32BE(0)                      // +44 aesRecording
        d.appendUInt16BE(16)                     // +48 sampleSize = 16-bit
        d.append(Data(count: 14))                // +50..63 futureUse

        for (l, r) in frames {
            d.appendUInt16BE(UInt16(bitPattern: l))
            d.appendUInt16BE(UInt16(bitPattern: r))
        }
        return d
    }

    private func makeFormat2StdSH(sampleRateFixed: UInt32, samples: [UInt8], includeCommand: Bool) -> Data {
        var d = Data()
        d.appendUInt16BE(2) // Format 2 (HyperCard)
        d.appendUInt16BE(0) // refCount
        if includeCommand {
            d.appendUInt16BE(1)      // 1 command
            d.appendUInt16BE(0x8051) // bufferCmd + dataOffsetFlag
            d.appendUInt16BE(0)
            d.appendUInt32BE(14)     // offset = 2 + 2 + 2 + 8 = 14
        } else {
            d.appendUInt16BE(0)      // 0 commands (header follows immediately at offset 6)
        }

        d.appendUInt32BE(0)
        d.appendUInt32BE(UInt32(samples.count))
        d.appendUInt32BE(sampleRateFixed)
        d.appendUInt32BE(10)
        d.appendUInt32BE(50)
        d.append(0x00)
        d.append(60)
        d.append(contentsOf: samples)
        return d
    }

    private func makeFormat1CmpSH(
        channels: Int,
        sampleRateFixed: UInt32,
        numPackets: Int,
        formatCode: String,
        compressionID: Int16,
        sampleSize: UInt16,
        payload: Data
    ) -> Data {
        var d = Data()
        d.appendUInt16BE(1)
        d.appendUInt16BE(1)
        d.appendUInt16BE(5)
        d.appendUInt32BE(channels == 2 ? 0x00C0 : 0x0080)
        d.appendUInt16BE(1)
        d.appendUInt16BE(0x8051)
        d.appendUInt16BE(0)
        d.appendUInt32BE(20)

        // cmpSH (64 bytes)
        d.appendUInt32BE(0)                                      // +0 samplePtr
        d.appendUInt32BE(UInt32(channels))                       // +4 numChannels
        d.appendUInt32BE(sampleRateFixed)                        // +8 sampleRate
        d.appendUInt32BE(0)                                      // +12 loopStart
        d.appendUInt32BE(0)                                      // +16 loopEnd
        d.append(0xFE)                                           // +20 encode = cmpSH
        d.append(60)                                             // +21 baseFrequency
        d.appendUInt32BE(UInt32(numPackets))                     // +22 numFrames (packets)
        d.append(Data(count: 10))                                // +26 AIFFSampleRate
        d.appendUInt32BE(0)                                      // +36 markerChunk
        d.appendUInt32BE(FourCharCode(formatCode).value)         // +40 format
        d.appendUInt32BE(0)                                      // +44 futureUse2
        d.appendUInt32BE(0)                                      // +48 stateVars
        d.appendUInt32BE(0)                                      // +52 leftOverSamples
        d.appendUInt16BE(UInt16(bitPattern: compressionID))      // +56 compressionID
        d.appendUInt16BE(0)                                      // +58 packetSize
        d.appendUInt16BE(0)                                      // +60 snthID
        d.appendUInt16BE(sampleSize)                             // +62 sampleSize
        d.append(payload)
        return d
    }

    // MARK: - Tests

    @Test func decodeFormat1StdSHAndWAV() {
        // 22254.545 Hz = 0x56EE8BA3
        let samples: [UInt8] = [0x80, 0xFF, 0x80, 0x00, 0xC0, 0x40]
        let sndData = makeFormat1StdSH(sampleRateFixed: 0x56EE8BA3, samples: samples)

        let decoded = MacSoundDecoder.decode(sndData)
        #expect(decoded != nil)
        guard let decoded else { return }

        #expect(decoded.format == 1)
        #expect(decoded.headerKind == .standard)
        #expect(decoded.channels == 1)
        #expect(decoded.bitsPerSample == 8)
        #expect(decoded.frameCount == 6)
        #expect(abs(decoded.sampleRate - 22254.545) < 0.01)
        #expect(decoded.pcm16[0] == 0)
        #expect(decoded.pcm16[1] == 32512) // (255 - 128) << 8
        #expect(decoded.pcm16[3] == -32768) // (0 - 128) << 8
        #expect(abs(decoded.samples[0]) < 0.001)
        #expect(decoded.samples[1] > 0.99)
        #expect(decoded.samples[3] == -1.0)

        let wav = decoded.wavData()
        #expect(wav.count == 44 + 6 * 2)
        #expect(String(decoding: wav.prefix(4), as: UTF8.self) == "RIFF")
        #expect(String(decoding: wav[8..<12], as: UTF8.self) == "WAVE")
        #expect(String(decoding: wav[36..<40], as: UTF8.self) == "data")
        #expect(wav.readUInt32LE(at: 40) == 12)

        let peaks = decoded.waveformPeaks(bucketCount: 3)
        #expect(peaks.count == 3)
        #expect(peaks[0].max > 0.9)
        #expect(peaks[1].min == -1.0)
    }

    @Test func decodeFormat1ExtSH16BitStereo() {
        // 44100.0 Hz = 44100 << 16 = 0xAC440000
        let frames: [(Int16, Int16)] = [
            (0, 0),
            (16384, -16384),
            (32767, -32768),
            (-1000, 2000),
        ]
        let sndData = makeFormat1ExtSH16Stereo(sampleRateFixed: 0xAC440000, frames: frames)

        let decoded = MacSoundDecoder.decode(sndData)
        #expect(decoded != nil)
        guard let decoded else { return }

        #expect(decoded.format == 1)
        #expect(decoded.headerKind == .extended)
        #expect(decoded.channels == 2)
        #expect(decoded.bitsPerSample == 16)
        #expect(decoded.frameCount == 4)
        #expect(decoded.sampleRate == 44100.0)
        #expect(decoded.pcm16 == [0, 0, 16384, -16384, 32767, -32768, -1000, 2000])
        #expect(decoded.encoding.contains("16-bit"))

        let wav = decoded.wavData()
        // NumChannels at offset 22 (LE16) == 2, SampleRate at offset 24 (LE32) == 44100
        #expect(wav[22] == 2 && wav[23] == 0)
        #expect(wav.readUInt32LE(at: 24) == 44100)
    }

    @Test func decodeFormat2HyperCard() {
        let samples = [UInt8](repeating: 0xA0, count: 64)
        let withCmd = makeFormat2StdSH(sampleRateFixed: 0x2B110000, samples: samples, includeCommand: true)
        let decoded1 = MacSoundDecoder.decode(withCmd)
        #expect(decoded1?.format == 2)
        #expect(decoded1?.frameCount == 64)
        #expect(decoded1?.sampleRate == 11025.0)
        #expect(decoded1?.loopStart == 10)
        #expect(decoded1?.loopEnd == 50)

        let withoutCmd = makeFormat2StdSH(sampleRateFixed: 0x2B110000, samples: samples, includeCommand: false)
        let decoded2 = MacSoundDecoder.decode(withoutCmd)
        #expect(decoded2?.format == 2)
        #expect(decoded2?.frameCount == 64)
    }

    @Test func decodeMACE3AndMACE6() {
        // MACE 3:1 — 4 packets mono = 8 payload bytes -> 24 PCM frames
        let mac3Payload = Data([0x3A, 0xC5, 0x71, 0x9E, 0x24, 0xDB, 0x62, 0x8F])
        let mac3Snd = makeFormat1CmpSH(
            channels: 1,
            sampleRateFixed: 0x56220000, // 22050 Hz
            numPackets: 4,
            formatCode: "MAC3",
            compressionID: 3,
            sampleSize: 8,
            payload: mac3Payload
        )
        let dec3 = MacSoundDecoder.decode(mac3Snd)
        #expect(dec3 != nil)
        #expect(dec3?.headerKind == .compressed)
        #expect(dec3?.encoding == "MACE 3:1")
        #expect(dec3?.frameCount == 24)
        #expect(dec3?.pcm16.count == 24)
        #expect(dec3?.pcm16.contains(where: { $0 != 0 }) == true)

        // MACE 6:1 — 4 packets stereo = 8 payload bytes (1 byte/ch/pkt) -> 24 frames * 2 channels = 48 samples
        let mac6Payload = Data([0x3A, 0xC5, 0x71, 0x9E, 0x24, 0xDB, 0x62, 0x8F])
        let mac6Snd = makeFormat1CmpSH(
            channels: 2,
            sampleRateFixed: 0x56220000,
            numPackets: 4,
            formatCode: "MAC6",
            compressionID: 4,
            sampleSize: 8,
            payload: mac6Payload
        )
        let dec6 = MacSoundDecoder.decode(mac6Snd)
        #expect(dec6 != nil)
        #expect(dec6?.encoding == "MACE 6:1")
        #expect(dec6?.channels == 2)
        #expect(dec6?.frameCount == 24)
        #expect(dec6?.pcm16.count == 48)
        #expect(dec6?.pcm16.contains(where: { $0 != 0 }) == true)
    }

    @Test func decodeIMA4Compressed() {
        // 1 packet mono = 34 bytes -> 64 PCM frames
        var pkt = Data(count: 34)
        // Header: predictor = 0x1000, stepIndex = 20 -> 0x1014
        pkt[0] = 0x10
        pkt[1] = 0x14
        for i in 2..<34 {
            pkt[i] = UInt8((i * 17) & 0xFF)
        }
        let snd = makeFormat1CmpSH(
            channels: 1,
            sampleRateFixed: 0x56220000,
            numPackets: 1,
            formatCode: "ima4",
            compressionID: -2,
            sampleSize: 16,
            payload: pkt
        )
        let dec = MacSoundDecoder.decode(snd)
        #expect(dec != nil)
        #expect(dec?.encoding == "IMA 4:1 ADPCM")
        #expect(dec?.frameCount == 64)
        #expect(dec?.pcm16.count == 64)
        #expect(dec?.pcm16.contains(where: { $0 != 0 }) == true)
    }

    @Test func format1WithoutBufferCmdDoesNotUseFormat2Fallback() {
        // Format 1 square-wave synthesizer resource (no bufferCmd/soundCmd with dataOffsetFlag),
        // with trailing bytes that happen to look like a stdSH header (byte +20 == 0x00).
        // Must return nil because headerless fallback is a Format 2 (HyperCard) quirk only.
        var d = Data()
        d.appendUInt16BE(1)       // Format 1
        d.appendUInt16BE(1)       // 1 synth record
        d.appendUInt16BE(1)       // squareWaveSynth
        d.appendUInt32BE(0)       // initOption
        d.appendUInt16BE(1)       // 1 command
        d.appendUInt16BE(40)      // freqDurationCmd (no dataOffsetFlag)
        d.appendUInt16BE(200)
        d.appendUInt32BE(60)

        // Append a valid-looking stdSH header immediately after the command table.
        d.appendUInt32BE(0)
        d.appendUInt32BE(4)          // length = 4
        d.appendUInt32BE(0x56EE8BA3) // 22254.545 Hz
        d.appendUInt32BE(0)
        d.appendUInt32BE(0)
        d.append(0x00)               // encode = stdSH
        d.append(60)
        d.append(contentsOf: [0x80, 0xA0, 0x60, 0x80])

        #expect(MacSoundDecoder.decode(d) == nil)
    }

    @Test func malformedInputsReturnNil() {
        #expect(MacSoundDecoder.decode(Data()) == nil)
        #expect(MacSoundDecoder.decode(Data([0x00, 0x03, 0x00, 0x00, 0x00, 0x00])) == nil) // invalid format 3
        #expect(MacSoundDecoder.decode(Data([0x00, 0x01, 0x00, 0x50])) == nil) // truncated
    }

    @Test func absurdExtendedSampleRateFallsBackToDefault() throws {
        // Fixed rate 0 selects the 80-bit AIFFSampleRate; exponent 0x5000 is about 2^4097 Hz.
        var d = makeFormat1ExtSH16Stereo(sampleRateFixed: 0, frames: [(1, 2), (3, 4)])
        d.replaceSubrange(46..<56, with: [0x50, 0x00, 0x80, 0, 0, 0, 0, 0, 0, 0])
        let sound = try #require(MacSoundDecoder.decode(d))
        #expect(abs(sound.sampleRate - 22_254.545) < 0.01)
        #expect(!sound.wavData().isEmpty)
    }
}
