// MacSoundDecoder.swift
// Utilities
//
// Pure-Swift, cross-platform (macOS / Linux / WASI) decoder for Classic Macintosh
// Sound Manager 'snd ' resources (Format 1 & Format 2).
//
// Authoritative specifications:
// - Inside Macintosh: Sound (Apple Computer, 1994), Chapter 2 "Sound Manager":
//   - "Sound Resources" (Format 1 and Format 2 'snd ' resource layouts)
//   - "Sound Commands" (soundCmd = 80, bufferCmd = 81, dataOffsetFlag = 0x8000)
//   - "Sound Headers" (SoundHeader / stdSH, ExtSoundHeader / extSH, CmpSoundHeader / cmpSH)
// - Inside Macintosh: Sound, Chapter 5 "Sound Components" (MACE 3:1 / 6:1, IMA 4:1 ADPCM)
// - Microsoft & IBM "Multimedia Programming Interface and Data Specifications 1.0" (1991)
//   for RIFF WAVE PCM serialization.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Sound Manager sampled-sound header encoding option (`encode` byte at offset `+20` of
/// `SoundHeader` / `ExtSoundHeader` / `CmpSoundHeader`).
///
/// Reference: *Inside Macintosh: Sound*, Chapter 2 ("Sound Manager"), "Sound Headers":
/// - `stdSH` (`0x00`): Standard 22-byte header for monophonic 8-bit unsigned PCM.
/// - `extSH` (`0xFF`): Extended 64-byte header for multi-channel / 16-bit uncompressed PCM.
/// - `cmpSH` (`0xFE`): Compressed 64-byte header for MACE, IMA 4:1 ADPCM, G.711, or FourCC PCM.
public enum MacSoundHeaderKind: String, Sendable, Equatable {
    /// Standard sound header (`encode == 0x00`, `stdSH`).
    case standard = "stdSH"
    /// Extended sound header (`encode == 0xFF`, `extSH`).
    case extended = "extSH"
    /// Compressed sound header (`encode == 0xFE`, `cmpSH`).
    case compressed = "cmpSH"
}

/// Decoded Classic Macintosh `'snd '` audio resource containing normalized floating-point samples,
/// 16-bit signed PCM frames, original Sound Manager metadata, RIFF WAVE serialization,
/// and waveform peak envelope extraction.
///
/// Reference: *Inside Macintosh: Sound*, Chapter 2 ("Sound Manager"), "Sound Resources" and
/// "Sound Headers".
public struct DecodedMacSound: Sendable, Equatable {
    /// Sound resource format (`1` = standard Sound Manager format 1; `2` = HyperCard format 2).
    public let format: Int
    /// Sound header variant decoded from the `encode` byte (`stdSH`, `extSH`, or `cmpSH`).
    public let headerKind: MacSoundHeaderKind
    /// Human-readable description of the source sample encoding (e.g. `"8-bit Unsigned PCM"`, `"MACE 3:1"`).
    public let encoding: String
    /// Effective sample rate in Hz, decoded from the header's unsigned 16.16 `Fixed` `sampleRate`
    /// (or 80-bit IEEE 754 extended `AIFFSampleRate` when the 16.16 field is zero).
    public let sampleRate: Double
    /// Number of interleaved audio channels (`1` = mono, `2` = stereo).
    public let channels: Int
    /// Original bit depth per sample recorded in the Sound Manager header (`8` or `16`).
    public let bitsPerSample: Int
    /// Number of decoded PCM sample frames per channel.
    public let frameCount: Int
    /// Loop start frame offset from `SoundHeader.loopStart` (offset `+12`).
    public let loopStart: UInt32
    /// Loop end frame offset from `SoundHeader.loopEnd` (offset `+16`).
    public let loopEnd: UInt32
    /// Interleaved normalized audio samples in `[-1.0, 1.0]` (`frameCount * channels` elements).
    public let samples: [Float]
    /// Interleaved 16-bit signed linear PCM samples (`frameCount * channels` elements).
    public let pcm16: [Int16]

    /// Playback duration in seconds (`Double(frameCount) / sampleRate`), or `0` if empty.
    public var duration: Double {
        guard sampleRate > 0, frameCount > 0 else { return 0 }
        return Double(frameCount) / sampleRate
    }

    /// Creates a decoded Classic Macintosh sound value.
    public init(
        format: Int,
        headerKind: MacSoundHeaderKind,
        encoding: String,
        sampleRate: Double,
        channels: Int,
        bitsPerSample: Int,
        frameCount: Int,
        loopStart: UInt32 = 0,
        loopEnd: UInt32 = 0,
        samples: [Float],
        pcm16: [Int16]
    ) {
        self.format = format
        self.headerKind = headerKind
        self.encoding = encoding
        self.sampleRate = sampleRate
        self.channels = channels
        self.bitsPerSample = bitsPerSample
        self.frameCount = frameCount
        self.loopStart = loopStart
        self.loopEnd = loopEnd
        self.samples = samples
        self.pcm16 = pcm16
    }

    /// Serializes the decoded audio as a standard 16-bit signed little-endian RIFF WAVE file.
    ///
    /// Binary layout per Microsoft/IBM *Multimedia Programming Interface and Data Specifications 1.0*:
    /// - 12-byte `RIFF` header (`"RIFF"`, `chunkSize = 36 + dataSize`, `"WAVE"`)
    /// - 24-byte `fmt ` chunk (`audioFormat = 1` linear PCM, `numChannels`, `sampleRate`,
    ///   `byteRate`, `blockAlign`, `bitsPerSample = 16`)
    /// - 8-byte `data` chunk header + interleaved little-endian `Int16` sample payload.
    public func wavData() -> Data {
        let ch = UInt16(max(1, min(channels, 8)))
        // Clamp before converting: `Int(_: Double)` traps on values outside the Int range.
        let sr = UInt32(max(1000, min(192_000, sampleRate.rounded())))
        let bits: UInt16 = 16
        let blockAlign = ch * (bits / 8)
        let byteRate = sr * UInt32(blockAlign)
        let dataByteCount = UInt32(pcm16.count * 2)
        // RIFF payload size = 4 ("WAVE") + 24 ("fmt " chunk) + 8 ("data" header) + sample bytes.
        let riffChunkSize = 36 + dataByteCount

        var out = Data(capacity: 44 + Int(dataByteCount))
        // RIFF container chunk header ("RIFF" + LE32 size + "WAVE" form type).
        out.append(contentsOf: [0x52, 0x49, 0x46, 0x46])
        appendLE32(&out, riffChunkSize)
        out.append(contentsOf: [0x57, 0x41, 0x56, 0x45])
        // PCM format subchunk ("fmt ", size 16, format tag 1 = WAVE_FORMAT_PCM).
        out.append(contentsOf: [0x66, 0x6D, 0x74, 0x20])
        appendLE32(&out, 16)
        appendLE16(&out, 1)
        appendLE16(&out, ch)
        appendLE32(&out, sr)
        appendLE32(&out, byteRate)
        appendLE16(&out, blockAlign)
        appendLE16(&out, bits)
        // Sample data subchunk ("data" + LE32 byte length + LE16 interleaved samples).
        out.append(contentsOf: [0x64, 0x61, 0x74, 0x61])
        appendLE32(&out, dataByteCount)

        for s in pcm16 {
            let u = UInt16(bitPattern: s)
            out.append(UInt8(u & 0xFF))
            out.append(UInt8((u >> 8) & 0xFF))
        }
        return out
    }

    /// Downsamples the mono-mixed waveform into `bucketCount` `(min, max)` amplitude peak pairs
    /// suitable for classic oscilloscope / waveform preview rendering.
    ///
    /// - Parameter bucketCount: Desired number of horizontal display columns.
    /// - Returns: Array of `(min, max)` peak pairs in `[-1.0, 1.0]`, or empty if no frames exist.
    public func waveformPeaks(bucketCount: Int) -> [(min: Float, max: Float)] {
        guard bucketCount > 0, frameCount > 0, channels > 0 else { return [] }
        let count = min(bucketCount, max(1, frameCount))
        var buckets: [(min: Float, max: Float)] = []
        buckets.reserveCapacity(count)

        let ch = max(1, channels)
        for b in 0..<count {
            let startFrame = (b * frameCount) / count
            let endFrame = max(startFrame + 1, ((b + 1) * frameCount) / count)
            var lo: Float = 1.0
            var hi: Float = -1.0
            for f in startFrame..<min(endFrame, frameCount) {
                var sum: Float = 0
                let base = f * ch
                for c in 0..<ch where base + c < samples.count {
                    sum += samples[base + c]
                }
                let v = sum / Float(ch)
                if v < lo { lo = v }
                if v > hi { hi = v }
            }
            if lo > hi { lo = 0; hi = 0 }
            buckets.append((min: lo, max: hi))
        }
        return buckets
    }

    /// Appends a little-endian 16-bit unsigned integer (RIFF WAVE byte order).
    private func appendLE16(_ data: inout Data, _ v: UInt16) {
        data.append(UInt8(v & 0xFF))
        data.append(UInt8((v >> 8) & 0xFF))
    }

    /// Appends a little-endian 32-bit unsigned integer (RIFF WAVE byte order).
    private func appendLE32(_ data: inout Data, _ v: UInt32) {
        data.append(UInt8(v & 0xFF))
        data.append(UInt8((v >> 8) & 0xFF))
        data.append(UInt8((v >> 16) & 0xFF))
        data.append(UInt8((v >> 24) & 0xFF))
    }
}

/// Binary state-machine parser and codec for Classic Macintosh Sound Manager `'snd '` resources.
///
/// Supports both Format 1 and Format 2 resources as documented in *Inside Macintosh: Sound*,
/// Chapter 2 ("Sound Manager"), "Sound Resources":
///
/// - **Format 1 (`0x0001`)**:
///   - `UInt16` format (`1`)
///   - `UInt16` `numDataFormats` followed by `numDataFormats` 6-byte synthesizer/data-format
///     records (`UInt16 dataFormatID` + `UInt32 initOption`)
///   - `UInt16` `numCommands` followed by `numCommands` 8-byte `SndCommand` records
///     (`UInt16 cmd`, `Int16 param1`, `Int32 param2`)
/// - **Format 2 (`0x0002`, HyperCard / sampled sound)**:
///   - `UInt16` format (`2`)
///   - `UInt16` `refCount`
///   - `UInt16` `numCommands` followed by 8-byte `SndCommand` records
///
/// When a `SndCommand` has `dataOffsetFlag` (`0x8000`) set and command number `bufferCmd` (`81`)
/// or `soundCmd` (`80`), `param2` specifies the byte offset from the beginning of the `'snd '`
/// resource to its `SoundHeader`, `ExtSoundHeader`, or `CmpSoundHeader`.
public enum MacSoundDecoder {
    /// Upper bound on decoded frames per channel to prevent runaway allocations from corrupt
    /// resource headers (10 minutes at 48 kHz = 28,800,000 frames).
    public static let maxDecodedFrames: Int = 48_000 * 600

    /// Bit 15 of `SndCommand.cmd` indicating `param2` is a resource-relative byte offset
    /// (*Inside Macintosh: Sound*, Chapter 2, "Sound Commands").
    private static let dataOffsetFlag: UInt16 = 0x8000
    /// `soundCmd` (`80`): installs a sampled sound header as the active instrument voice.
    private static let soundCmd: UInt16 = 80
    /// `bufferCmd` (`81`): plays the sampled sound buffer described by the header at `param2`.
    private static let bufferCmd: UInt16 = 81

    /// Decodes a raw Classic Macintosh `'snd '` resource payload (Format 1 or Format 2).
    ///
    /// - Parameter data: Raw resource bytes from a resource fork `'snd '` entry.
    /// - Returns: A decoded `DecodedMacSound`, or `nil` if the header is invalid, truncated,
    ///   or uses an unsupported compression FourCC.
    public static func decode(_ data: Data) -> DecodedMacSound? {
        // Minimum header is 6 bytes: format (2) + numDataFormats/refCount (2) + numCommands (2).
        guard data.count >= 6 else { return nil }

        let format = Int(data.readUInt16(at: 0))
        var offset = 2

        if format == 1 {
            // Format 1 ('snd '): skip N 6-byte synthesizer/data-format records
            // (Inside Macintosh: Sound, Chapter 2, Figure 2-20 "Format 1 'snd ' Resource").
            let numDataFormats = Int(data.readUInt16(at: offset))
            offset += 2
            guard numDataFormats <= 64, offset + numDataFormats * 6 <= data.count else { return nil }
            offset += numDataFormats * 6
        } else if format == 2 {
            // Format 2 ('snd '): 2-byte reference count reserved for HyperCard
            // (Inside Macintosh: Sound, Chapter 2, Figure 2-21 "Format 2 'snd ' Resource").
            offset += 2
        } else {
            return nil
        }

        guard offset + 2 <= data.count else { return nil }
        let numCommands = Int(data.readUInt16(at: offset))
        offset += 2
        guard numCommands <= 2048, offset + numCommands * 8 <= data.count else { return nil }

        // Scan 8-byte SndCommand records for the first bufferCmd (81) or soundCmd (80)
        // carrying dataOffsetFlag (0x8000), whose param2 holds the byte offset to the SoundHeader.
        var soundHeaderOffset: Int?
        for _ in 0..<numCommands {
            let cmd = data.readUInt16(at: offset)
            let param2 = Int(Int32(bitPattern: data.readUInt32(at: offset + 4)))
            offset += 8

            let hasDataOffset = (cmd & dataOffsetFlag) != 0
            let cmdNum = cmd & 0x7FFF
            if hasDataOffset && (cmdNum == bufferCmd || cmdNum == soundCmd) {
                if param2 >= 0 && param2 <= data.count - 22 {
                    soundHeaderOffset = param2
                    break
                }
            }
        }

        // Classic Mac quirk: some HyperCard Format 2 resources omit an explicit bufferCmd
        // and place the SoundHeader immediately after the command table. Restrict to Format 2
        // so non-sampled Format 1 synthesizer-only 'snd ' resources (e.g. square-wave Simple Beep)
        // cannot falsely match trailing data as a SoundHeader.
        let headerOffset: Int
        if let found = soundHeaderOffset {
            headerOffset = found
        } else if format == 2 && offset + 22 <= data.count {
            headerOffset = offset
        } else {
            return nil
        }

        return decodeSoundHeader(data, format: format, headerOffset: headerOffset)
    }

    // MARK: - SoundHeader Parsing

    /// Parses the union header (`SoundHeader`, `ExtSoundHeader`, or `CmpSoundHeader`) at
    /// `headerOffset`, dispatching on the `encode` byte at `headerOffset + 20`.
    ///
    /// Reference: *Inside Macintosh: Sound*, Chapter 2 ("Sound Manager"), "Sound Headers":
    /// - `+0..+3`: `samplePtr` (`0` = samples immediately follow the header)
    /// - `+4..+7`: `length` (for `stdSH`) or `numChannels` (for `extSH`/`cmpSH`)
    /// - `+8..+11`: `sampleRate` (unsigned 16.16 `Fixed`, e.g. `0x56EE8BA3` = 22254.545 Hz)
    /// - `+12..+15`: `loopStart`
    /// - `+16..+19`: `loopEnd`
    /// - `+20`: `encode` (`0x00` = `stdSH`, `0xFF` = `extSH`, `0xFE` = `cmpSH`)
    /// - `+21`: `baseFrequency` (MIDI key number, typically `60` = middle C)
    private static func decodeSoundHeader(_ data: Data, format: Int, headerOffset: Int) -> DecodedMacSound? {
        guard headerOffset >= 0, headerOffset + 22 <= data.count else { return nil }

        let lengthOrChannels = data.readUInt32(at: headerOffset + 4)
        let rawSampleRate = data.readUInt32(at: headerOffset + 8)
        let loopStart = data.readUInt32(at: headerOffset + 12)
        let loopEnd = data.readUInt32(at: headerOffset + 16)
        guard let encodeByte = data.byte(at: headerOffset + 20) else { return nil }

        // Unsigned 16.16 Fixed sample rate: divide raw UInt32 by 2^16 (65536.0).
        // Classic Mac hardware native rate 0x56EE8BA3 -> 22254.54545... Hz.
        let fixedRate = Double(rawSampleRate) / 65536.0

        switch encodeByte {
        case 0x00:
            // stdSH (SoundHeader): 22-byte header followed immediately by 8-bit unsigned PCM
            // samples where 0x80 represents zero amplitude (Inside Macintosh: Sound, Ch. 2).
            let sampleStart = headerOffset + 22
            let available = max(0, data.count - sampleStart)
            let sampleCount = min(Int(clamping: lengthOrChannels), min(available, maxDecodedFrames))
            let rate = fixedRate > 0 ? fixedRate : 22254.545454545456

            var pcm16 = [Int16](repeating: 0, count: sampleCount)
            var floats = [Float](repeating: 0, count: sampleCount)
            for i in 0..<sampleCount {
                let u = data.byte(at: sampleStart + i) ?? 0x80
                // Convert 8-bit offset binary [0..255] to signed 16-bit PCM [-32768..32512].
                let s16 = Int16(Int(u) - 128) << 8
                pcm16[i] = s16
                floats[i] = Float(Int(u) - 128) / 128.0
            }

            return DecodedMacSound(
                format: format,
                headerKind: .standard,
                encoding: "8-bit Unsigned PCM",
                sampleRate: rate,
                channels: 1,
                bitsPerSample: 8,
                frameCount: sampleCount,
                loopStart: loopStart,
                loopEnd: loopEnd,
                samples: floats,
                pcm16: pcm16
            )

        case 0xFF:
            // extSH (ExtSoundHeader): 64-byte extended header (Inside Macintosh: Sound, Ch. 2).
            // +22: numFrames (UInt32), +26..+35: AIFFSampleRate (80-bit extended),
            // +48: sampleSize (UInt16, 8 or 16), +64: interleaved sampleArea.
            guard headerOffset + 64 <= data.count else { return nil }
            let channels = max(1, min(Int(clamping: lengthOrChannels), 2))
            let numFrames = data.readLength(at: headerOffset + 22)
            let extRate = parseExtended80(data, at: headerOffset + 26)
            let rate = fixedRate > 0 ? fixedRate : (extRate > 0 ? extRate : 22254.545454545456)
            let rawSampleSize = Int(data.readUInt16(at: headerOffset + 48))
            let bits = (rawSampleSize == 16) ? 16 : 8
            let bytesPerSample = bits / 8
            let bytesPerFrame = channels * bytesPerSample

            let sampleStart = headerOffset + 64
            let availableBytes = max(0, data.count - sampleStart)
            let maxFramesFromData = bytesPerFrame > 0 ? (availableBytes / bytesPerFrame) : 0
            let frames = min(numFrames, min(maxFramesFromData, maxDecodedFrames))
            let totalSamples = frames * channels

            var pcm16 = [Int16](repeating: 0, count: totalSamples)
            var floats = [Float](repeating: 0, count: totalSamples)

            if bits == 16 {
                // Sound Manager 16-bit extSH samples are two's-complement big-endian signed Int16.
                for i in 0..<totalSamples {
                    let s16 = Int16(bitPattern: data.readUInt16(at: sampleStart + i * 2))
                    pcm16[i] = s16
                    floats[i] = Float(s16) / 32768.0
                }
            } else {
                // Sound Manager 8-bit extSH samples are unsigned offset binary (0x80 = silence).
                for i in 0..<totalSamples {
                    let u = data.byte(at: sampleStart + i) ?? 0x80
                    let s16 = Int16(Int(u) - 128) << 8
                    pcm16[i] = s16
                    floats[i] = Float(Int(u) - 128) / 128.0
                }
            }

            let encLabel = bits == 16 ? "16-bit Signed PCM" : "8-bit Unsigned PCM"
            return DecodedMacSound(
                format: format,
                headerKind: .extended,
                encoding: encLabel,
                sampleRate: rate,
                channels: channels,
                bitsPerSample: bits,
                frameCount: frames,
                loopStart: loopStart,
                loopEnd: loopEnd,
                samples: floats,
                pcm16: pcm16
            )

        case 0xFE:
            // cmpSH (CmpSoundHeader): 64-byte compressed header (Inside Macintosh: Sound, Ch. 2).
            // +22: numFrames (packet count), +26..+35: AIFFSampleRate, +40: format (FourCharCode),
            // +56: compressionID (Int16: 0=none, 3=MACE3, 4=MACE6, -2=fixedCompression),
            // +62: sampleSize (uncompressed bit depth), +64: compressed packet stream.
            guard headerOffset + 64 <= data.count else { return nil }
            let channels = max(1, min(Int(clamping: lengthOrChannels), 2))
            let numPackets = data.readLength(at: headerOffset + 22)
            let extRate = parseExtended80(data, at: headerOffset + 26)
            let rate = fixedRate > 0 ? fixedRate : (extRate > 0 ? extRate : 22254.545454545456)
            let formatCode = FourCharCode(data.readUInt32(at: headerOffset + 40))
            let compressionID = Int16(bitPattern: data.readUInt16(at: headerOffset + 56))
            let rawSampleSize = Int(data.readUInt16(at: headerOffset + 62))
            let sampleStart = headerOffset + 64
            let payload = data.safeSubdata(offset: sampleStart, length: max(0, data.count - sampleStart)) ?? Data()

            return decodeCompressed(
                payload: payload,
                format: format,
                channels: channels,
                numPackets: numPackets,
                sampleRate: rate,
                formatCode: formatCode,
                compressionID: compressionID,
                sampleSize: rawSampleSize,
                loopStart: loopStart,
                loopEnd: loopEnd
            )

        default:
            return nil
        }
    }

    // MARK: - Compressed Formats (cmpSH)

    /// Dispatches a `CmpSoundHeader` payload by its FourCC `format` field (Sound Manager 3.x)
    /// or legacy `compressionID` (`0` = uncompressed, `3` = MACE 3:1, `4` = MACE 6:1).
    ///
    /// Reference: *Inside Macintosh: Sound*, Chapter 2 ("Compression IDs") & Chapter 5
    /// ("Sound Components").
    private static func decodeCompressed(
        payload: Data,
        format: Int,
        channels: Int,
        numPackets: Int,
        sampleRate: Double,
        formatCode: FourCharCode,
        compressionID: Int16,
        sampleSize: Int,
        loopStart: UInt32,
        loopEnd: UInt32
    ) -> DecodedMacSound? {
        // Sound Manager 3.x stores the codec FourCC at offset +40 ('MAC3', 'MAC6', 'ima4',
        // 'twos', 'sowt', 'raw ', 'NONE', 'ulaw', 'alaw'); older System 7 resources leave +40
        // zeroed and identify MACE via compressionID (threeToOne = 3, sixToOne = 4).
        let codeStr = formatCode.value != 0 ? formatCode.stringValue : ""

        let effectiveCodec: String
        if !codeStr.isEmpty && codeStr != "\0\0\0\0" {
            effectiveCodec = codeStr
        } else {
            switch compressionID {
            case 0: effectiveCodec = "NONE"
            case 3: effectiveCodec = "MAC3"
            case 4: effectiveCodec = "MAC6"
            default: effectiveCodec = "NONE"
            }
        }

        switch effectiveCodec {
        case "NONE", "raw ":
            let bits = (sampleSize == 16) ? 16 : 8
            let bytesPerFrame = channels * (bits / 8)
            let maxFrames = bytesPerFrame > 0 ? payload.count / bytesPerFrame : 0
            let frames = min(numPackets > 0 ? numPackets : maxFrames, min(maxFrames, maxDecodedFrames))
            let total = frames * channels
            var pcm16 = [Int16](repeating: 0, count: total)
            var floats = [Float](repeating: 0, count: total)
            if bits == 16 {
                for i in 0..<total {
                    let s = Int16(bitPattern: payload.readUInt16(at: i * 2))
                    pcm16[i] = s
                    floats[i] = Float(s) / 32768.0
                }
            } else {
                for i in 0..<total {
                    let u = payload.byte(at: i) ?? 0x80
                    let s = Int16(Int(u) - 128) << 8
                    pcm16[i] = s
                    floats[i] = Float(Int(u) - 128) / 128.0
                }
            }
            return DecodedMacSound(
                format: format, headerKind: .compressed,
                encoding: bits == 16 ? "16-bit Signed PCM" : "8-bit Unsigned PCM (raw)",
                sampleRate: sampleRate, channels: channels, bitsPerSample: bits,
                frameCount: frames, loopStart: loopStart, loopEnd: loopEnd,
                samples: floats, pcm16: pcm16
            )

        case "twos":
            // Two's-complement big-endian signed PCM (16-bit default or 8-bit signed).
            let bits = (sampleSize == 8) ? 8 : 16
            let bytesPerFrame = channels * (bits / 8)
            let maxFrames = bytesPerFrame > 0 ? payload.count / bytesPerFrame : 0
            let frames = min(numPackets > 0 ? numPackets : maxFrames, min(maxFrames, maxDecodedFrames))
            let total = frames * channels
            var pcm16 = [Int16](repeating: 0, count: total)
            var floats = [Float](repeating: 0, count: total)
            if bits == 16 {
                for i in 0..<total {
                    let s = Int16(bitPattern: payload.readUInt16(at: i * 2))
                    pcm16[i] = s
                    floats[i] = Float(s) / 32768.0
                }
            } else {
                for i in 0..<total {
                    let s8 = Int8(bitPattern: payload.byte(at: i) ?? 0)
                    let s16 = Int16(s8) << 8
                    pcm16[i] = s16
                    floats[i] = Float(s8) / 128.0
                }
            }
            return DecodedMacSound(
                format: format, headerKind: .compressed,
                encoding: bits == 16 ? "16-bit Big-Endian PCM (twos)" : "8-bit Signed PCM (twos)",
                sampleRate: sampleRate, channels: channels, bitsPerSample: bits,
                frameCount: frames, loopStart: loopStart, loopEnd: loopEnd,
                samples: floats, pcm16: pcm16
            )

        case "sowt":
            // Two's-complement little-endian 16-bit signed PCM ("twos" reversed).
            let bytesPerFrame = channels * 2
            let maxFrames = bytesPerFrame > 0 ? payload.count / bytesPerFrame : 0
            let frames = min(numPackets > 0 ? numPackets : maxFrames, min(maxFrames, maxDecodedFrames))
            let total = frames * channels
            var pcm16 = [Int16](repeating: 0, count: total)
            var floats = [Float](repeating: 0, count: total)
            for i in 0..<total {
                let lo = UInt16(payload.byte(at: i * 2) ?? 0)
                let hi = UInt16(payload.byte(at: i * 2 + 1) ?? 0)
                let s = Int16(bitPattern: lo | (hi << 8))
                pcm16[i] = s
                floats[i] = Float(s) / 32768.0
            }
            return DecodedMacSound(
                format: format, headerKind: .compressed,
                encoding: "16-bit Little-Endian PCM (sowt)",
                sampleRate: sampleRate, channels: channels, bitsPerSample: 16,
                frameCount: frames, loopStart: loopStart, loopEnd: loopEnd,
                samples: floats, pcm16: pcm16
            )

        case "MAC3":
            let (pcm16, floats, frames) = decodeMACE(payload: payload, channels: channels, numPackets: numPackets, isMACE6: false)
            return DecodedMacSound(
                format: format, headerKind: .compressed,
                encoding: "MACE 3:1",
                sampleRate: sampleRate, channels: channels, bitsPerSample: 8,
                frameCount: frames, loopStart: loopStart, loopEnd: loopEnd,
                samples: floats, pcm16: pcm16
            )

        case "MAC6":
            let (pcm16, floats, frames) = decodeMACE(payload: payload, channels: channels, numPackets: numPackets, isMACE6: true)
            return DecodedMacSound(
                format: format, headerKind: .compressed,
                encoding: "MACE 6:1",
                sampleRate: sampleRate, channels: channels, bitsPerSample: 8,
                frameCount: frames, loopStart: loopStart, loopEnd: loopEnd,
                samples: floats, pcm16: pcm16
            )

        case "ima4":
            let (pcm16, floats, frames) = decodeIMA4(payload: payload, channels: channels, numPackets: numPackets)
            return DecodedMacSound(
                format: format, headerKind: .compressed,
                encoding: "IMA 4:1 ADPCM",
                sampleRate: sampleRate, channels: channels, bitsPerSample: 16,
                frameCount: frames, loopStart: loopStart, loopEnd: loopEnd,
                samples: floats, pcm16: pcm16
            )

        case "ulaw":
            let maxFrames = payload.count / channels
            let frames = min(numPackets > 0 ? numPackets : maxFrames, min(maxFrames, maxDecodedFrames))
            let total = frames * channels
            var pcm16 = [Int16](repeating: 0, count: total)
            var floats = [Float](repeating: 0, count: total)
            for i in 0..<total {
                let s = decodeMuLaw(payload.byte(at: i) ?? 0xFF)
                pcm16[i] = s
                floats[i] = Float(s) / 32768.0
            }
            return DecodedMacSound(
                format: format, headerKind: .compressed,
                encoding: "G.711 u-Law",
                sampleRate: sampleRate, channels: channels, bitsPerSample: 8,
                frameCount: frames, loopStart: loopStart, loopEnd: loopEnd,
                samples: floats, pcm16: pcm16
            )

        case "alaw":
            let maxFrames = payload.count / channels
            let frames = min(numPackets > 0 ? numPackets : maxFrames, min(maxFrames, maxDecodedFrames))
            let total = frames * channels
            var pcm16 = [Int16](repeating: 0, count: total)
            var floats = [Float](repeating: 0, count: total)
            for i in 0..<total {
                let s = decodeALaw(payload.byte(at: i) ?? 0x55)
                pcm16[i] = s
                floats[i] = Float(s) / 32768.0
            }
            return DecodedMacSound(
                format: format, headerKind: .compressed,
                encoding: "G.711 A-Law",
                sampleRate: sampleRate, channels: channels, bitsPerSample: 8,
                frameCount: frames, loopStart: loopStart, loopEnd: loopEnd,
                samples: floats, pcm16: pcm16
            )

        default:
            return nil
        }
    }

    // MARK: - MACE 3:1 & MACE 6:1 Decoder

    /// Per-channel adaptive predictor state for Macintosh Audio Compression and Expansion (MACE).
    ///
    /// Reference: Apple MACE 3:1 / 6:1 algorithm (*Inside Macintosh: Sound*, Chapter 2 "MACE";
    /// public reference behavior in FFmpeg `libavcodec/mace.c`).
    private struct MACEChannelState {
        /// Adaptive quantization table index (`0...0x7FF`; `(index & 0x7F0) >> 4` selects row `0...127`).
        var index: Int = 0
        /// Adaptive pole-filter scaling factor (used by MACE 6:1).
        var factor: Int = 0
        /// Two-samples-ago history value for MACE 6:1 1-to-2 interpolation.
        var prev2: Int = 0
        /// Previous reconstructed sample for MACE 6:1 interpolation and sign adaptation.
        var previous: Int = 0
        /// Integrated recursive feedback level.
        var level: Int = 0
    }

    /// MACE 3-bit code index adaptation delta table (`MACEtab1`, symmetric around midpoint).
    private static let maceTab1: [Int] = [-13, 8, 76, 222, 222, 76, 8, -13]
    /// MACE 2-bit code index adaptation delta table (`MACEtab3`, symmetric around midpoint).
    private static let maceTab3: [Int] = [-18, 140, 140, -18]

    /// 128-row MACE 3-bit dequantization step table (`MACEtab2`, 4 positive magnitudes per row;
    /// each 16-row octave doubles the previous octave, saturated at `Int16.max`).
    private static let maceTab2: [[Int]] = {
        let base: [[Int]] = [
            [37, 116, 206, 330], [39, 121, 216, 346], [41, 127, 225, 361], [42, 132, 235, 377],
            [44, 137, 245, 392], [46, 144, 255, 409], [48, 150, 265, 425], [50, 156, 276, 442],
            [52, 163, 287, 460], [54, 169, 298, 478], [56, 176, 310, 497], [59, 183, 323, 517],
            [61, 190, 336, 538], [64, 198, 350, 560], [67, 206, 364, 583], [70, 215, 379, 607],
        ]
        var rows = base
        rows.reserveCapacity(128)
        for r in 16..<128 {
            let prev = rows[r - 16]
            rows.append(prev.map { min(32767, $0 * 2) })
        }
        return rows
    }()

    /// 128-row MACE 2-bit dequantization step table (`MACEtab4`, 2 positive magnitudes per row).
    private static let maceTab4: [[Int]] = {
        let base: [[Int]] = [
            [64, 216], [67, 226], [70, 237], [73, 248],
            [77, 260], [80, 273], [84, 286], [88, 300],
            [93, 315], [97, 331], [102, 347], [107, 365],
            [113, 384], [118, 403], [124, 424], [131, 446],
        ]
        var rows = base
        rows.reserveCapacity(128)
        for r in 16..<128 {
            let prev = rows[r - 16]
            rows.append(prev.map { min(32767, $0 * 2) })
        }
        return rows
    }()

    /// Clips an accumulated MACE sample matching Apple's original binary decoder quirk
    /// (clamping `< -32768` to `-32767` rather than `-32768`).
    private static func maceBrokenClipInt16(_ n: Int) -> Int {
        if n > 32767 { return 32767 }
        if n < -32768 { return -32767 }
        return n
    }

    /// Replicates the high byte into the low byte (`QT_8S_2_16S`) so 8-bit MACE output spans
    /// the full signed 16-bit PCM range cleanly.
    private static func qt8To16(_ x: Int) -> Int16 {
        let clamped = max(-32768, min(32767, x))
        let u = UInt16(bitPattern: Int16(clamped))
        let replicated = (u & 0xFF00) | ((u >> 8) & 0x00FF)
        return Int16(bitPattern: replicated)
    }

    /// Looks up the signed quantization delta for `val` using table symmetry and adapts
    /// `state.index` with a leaky decay term (`index >> 5`).
    private static func maceReadTable(_ state: inout MACEChannelState, val: Int, is2Bit: Bool) -> Int {
        let row = (state.index & 0x7F0) >> 4
        let stride = is2Bit ? 2 : 4
        let table = is2Bit ? maceTab4 : maceTab2
        let stepTable = is2Bit ? maceTab3 : maceTab1

        // Lower half of codes maps to positive magnitudes; upper half mirrors negatively via (-1 - mag).
        let current: Int
        if val < stride {
            current = table[row][val]
        } else {
            current = -1 - table[row][2 * stride - val - 1]
        }

        state.index += stepTable[val] - (state.index >> 5)
        if state.index < 0 { state.index = 0 }
        if state.index > 0x7FF { state.index = 0x7FF }
        return current
    }

    /// Decodes a single MACE 3:1 code into one 16-bit PCM sample using a fixed 7/8 leaky integrator.
    private static func chomp3(_ state: inout MACEChannelState, val: Int, is2Bit: Bool) -> Int16 {
        var current = maceReadTable(&state, val: val, is2Bit: is2Bit)
        current = maceBrokenClipInt16(current + state.level)
        // First-order leaky integrator: level = current * 7/8.
        state.level = current - (current >> 3)
        return qt8To16(current)
    }

    /// Decodes a single MACE 6:1 code into two interpolated 16-bit PCM samples using adaptive
    /// sign-correlation gain (`state.factor`) and 3-tap quadratic/linear interpolation.
    private static func chomp6(_ state: inout MACEChannelState, val: Int, is2Bit: Bool) -> (Int16, Int16) {
        var current = maceReadTable(&state, val: val, is2Bit: is2Bit)
        // Increase adaptation factor when successive deltas share sign; decrease on sign flip.
        if (state.previous ^ current) >= 0 {
            state.factor = min(state.factor + 506, 32767)
        } else {
            if state.factor - 314 < -32768 {
                state.factor = -32767
            } else {
                state.factor -= 314
            }
        }
        current = maceBrokenClipInt16(current + state.level)
        state.level = (current * state.factor) >> 15
        current >>= 1

        // Synthesize two output samples from (prev2, previous, current).
        let out0 = qt8To16(state.previous + state.prev2 - ((state.prev2 - current) >> 2))
        let out1 = qt8To16(state.previous + current + ((state.prev2 - current) >> 2))
        state.prev2 = state.previous
        state.previous = current
        return (out0, out1)
    }

    /// Decodes a MACE 3:1 (`MAC3`) or MACE 6:1 (`MAC6`) packet stream into interleaved PCM.
    ///
    /// Packet geometry (*Inside Macintosh: Sound*, Chapter 2, "MACE"):
    /// - Every input byte packs 3 variable-width codes: bits `[7..5]` (3-bit), `[4..3]` (2-bit), `[2..0]` (3-bit).
    /// - **MACE 3:1**: 2 bytes per channel per packet -> 6 output sample frames per packet.
    /// - **MACE 6:1**: 1 byte per channel per packet -> 6 output sample frames per packet (each code yields 2 samples).
    /// - Stereo streams interleave complete per-channel packets `[ch0 packet, ch1 packet]`.
    private static func decodeMACE(
        payload: Data,
        channels: Int,
        numPackets: Int,
        isMACE6: Bool
    ) -> ([Int16], [Float], Int) {
        let bytesPerChannelPerPacket = isMACE6 ? 1 : 2
        let packetByteStride = bytesPerChannelPerPacket * channels
        guard packetByteStride > 0 else { return ([], [], 0) }

        let availablePackets = payload.count / packetByteStride
        let requestedPackets = numPackets > 0 ? min(numPackets, availablePackets) : availablePackets
        let packets = min(requestedPackets, maxDecodedFrames / 6)
        let frameCount = packets * 6

        var pcm16 = [Int16](repeating: 0, count: frameCount * channels)
        var floats = [Float](repeating: 0, count: frameCount * channels)
        var states = [MACEChannelState](repeating: MACEChannelState(), count: channels)

        var srcOffset = 0
        for p in 0..<packets {
            let baseFrame = p * 6
            for ch in 0..<channels {
                var outSamples = [Int16](repeating: 0, count: 6)
                if isMACE6 {
                    // 1 byte -> 3 codes (3-bit, 2-bit, 3-bit) -> 6 interpolated samples.
                    let b = Int(payload.byte(at: srcOffset) ?? 0)
                    srcOffset += 1
                    let (s0, s1) = chomp6(&states[ch], val: (b >> 5) & 7, is2Bit: false)
                    let (s2, s3) = chomp6(&states[ch], val: (b >> 3) & 3, is2Bit: true)
                    let (s4, s5) = chomp6(&states[ch], val: b & 7, is2Bit: false)
                    outSamples = [s0, s1, s2, s3, s4, s5]
                } else {
                    // 2 bytes -> 6 codes (3-bit, 2-bit, 3-bit each) -> 6 direct samples.
                    let b0 = Int(payload.byte(at: srcOffset) ?? 0)
                    let b1 = Int(payload.byte(at: srcOffset + 1) ?? 0)
                    srcOffset += 2
                    outSamples[0] = chomp3(&states[ch], val: (b0 >> 5) & 7, is2Bit: false)
                    outSamples[1] = chomp3(&states[ch], val: (b0 >> 3) & 3, is2Bit: true)
                    outSamples[2] = chomp3(&states[ch], val: b0 & 7, is2Bit: false)
                    outSamples[3] = chomp3(&states[ch], val: (b1 >> 5) & 7, is2Bit: false)
                    outSamples[4] = chomp3(&states[ch], val: (b1 >> 3) & 3, is2Bit: true)
                    outSamples[5] = chomp3(&states[ch], val: b1 & 7, is2Bit: false)
                }

                for i in 0..<6 {
                    let idx = (baseFrame + i) * channels + ch
                    pcm16[idx] = outSamples[i]
                    floats[idx] = Float(outSamples[i]) / 32768.0
                }
            }
        }
        return (pcm16, floats, frameCount)
    }

    // MARK: - Apple IMA 4:1 ADPCM Decoder

    /// Standard IMA ADPCM step-index adjustment table indexed by the 3 magnitude bits of each nibble.
    private static let imaIndexTable: [Int] = [-1, -1, -1, -1, 2, 4, 6, 8]
    /// Standard 89-entry IMA ADPCM quantizer step-size table.
    private static let imaStepTable: [Int] = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31,
        34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143,
        157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658,
        724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024,
        3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
        15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767,
    ]

    /// Decodes Apple QuickTime / Sound Manager 3.x IMA 4:1 ADPCM (`ima4`) packets.
    ///
    /// Packet format (Apple Technical Note / QuickTime File Format `ima4`):
    /// - 34 bytes per channel per packet, expanding to 64 16-bit signed PCM frames.
    /// - Bytes `0..1` (big-endian `UInt16`): upper 9 bits (`header & 0xFF80`) form the signed
    ///   16-bit initial predictor; lower 7 bits (`header & 0x007F`) form the initial `stepIndex` (`0...88`).
    /// - Bytes `2..33`: 32 bytes containing 64 4-bit ADPCM nibbles (low nibble first, then high nibble).
    private static func decodeIMA4(payload: Data, channels: Int, numPackets: Int) -> ([Int16], [Float], Int) {
        let bytesPerPacket = 34 * channels
        guard bytesPerPacket > 0 else { return ([], [], 0) }

        let availablePackets = payload.count / bytesPerPacket
        let requestedPackets = numPackets > 0 ? min(numPackets, availablePackets) : availablePackets
        let packets = min(requestedPackets, maxDecodedFrames / 64)
        let frameCount = packets * 64

        var pcm16 = [Int16](repeating: 0, count: frameCount * channels)
        var floats = [Float](repeating: 0, count: frameCount * channels)

        var srcOffset = 0
        for p in 0..<packets {
            let baseFrame = p * 64
            for ch in 0..<channels {
                // 2-byte big-endian IMA4 packet preamble: [9-bit signed predictor | 7-bit stepIndex].
                let header = payload.readUInt16(at: srcOffset)
                var stepIndex = max(0, min(88, Int(header & 0x007F)))
                var predictor = Int(Int16(bitPattern: header & 0xFF80))
                srcOffset += 2

                for byteIdx in 0..<32 {
                    let b = Int(payload.byte(at: srcOffset) ?? 0)
                    srcOffset += 1
                    // Low nibble encodes the earlier sample, high nibble encodes the next sample.
                    let nibbles = (b & 0x0F, (b >> 4) & 0x0F)

                    for nIdx in 0..<2 {
                        let nib = nIdx == 0 ? nibbles.0 : nibbles.1
                        let step = imaStepTable[stepIndex]
                        var diff = step >> 3
                        if (nib & 1) != 0 { diff += step >> 2 }
                        if (nib & 2) != 0 { diff += step >> 1 }
                        if (nib & 4) != 0 { diff += step }
                        if (nib & 8) != 0 {
                            predictor -= diff
                        } else {
                            predictor += diff
                        }
                        if predictor > 32767 { predictor = 32767 }
                        if predictor < -32768 { predictor = -32768 }
                        stepIndex = max(0, min(88, stepIndex + imaIndexTable[nib & 7]))

                        let sampleFrame = baseFrame + byteIdx * 2 + nIdx
                        let outIdx = sampleFrame * channels + ch
                        let s16 = Int16(predictor)
                        pcm16[outIdx] = s16
                        floats[outIdx] = Float(s16) / 32768.0
                    }
                }
            }
        }
        return (pcm16, floats, frameCount)
    }

    // MARK: - G.711 u-Law & A-Law

    /// Expands a single ITU-T G.711 µ-law (`ulaw`) compressed byte to linear 16-bit signed PCM.
    private static func decodeMuLaw(_ byte: UInt8) -> Int16 {
        let u = ~byte
        let sign = (u & 0x80) != 0
        let exponent = Int((u >> 4) & 0x07)
        let mantissa = Int(u & 0x0F)
        let magnitude = (((mantissa << 3) + 0x84) << exponent) - 0x84
        let signed = sign ? -magnitude : magnitude
        return Int16(max(-32768, min(32767, signed)))
    }

    /// Expands a single ITU-T G.711 A-law (`alaw`) compressed byte to linear 16-bit signed PCM.
    private static func decodeALaw(_ byte: UInt8) -> Int16 {
        let a = byte ^ 0x55
        let sign = (a & 0x80) != 0
        let exponent = Int((a >> 4) & 0x07)
        var magnitude = Int(a & 0x0F) << 4
        if exponent == 0 {
            magnitude += 8
        } else {
            magnitude = (magnitude + 0x108) << (exponent - 1)
        }
        let signed = sign ? magnitude : -magnitude
        return Int16(max(-32768, min(32767, signed)))
    }

    // MARK: - 80-bit IEEE 754 Extended Float (AIFF Sample Rate)

    /// Parses a big-endian 80-bit IEEE 754 extended-precision floating-point sample rate
    /// (`AIFFSampleRate` at offset `+26` of `ExtSoundHeader` / `CmpSoundHeader`).
    ///
    /// Layout: 1-bit sign + 15-bit biased exponent (`bias = 16383`) + 64-bit explicit-integer
    /// significand (Motorola 68881 / SANE `extended80` format).
    private static func parseExtended80(_ data: Data, at offset: Int) -> Double {
        guard offset >= 0, offset + 10 <= data.count else { return 0 }
        let expWord = data.readUInt16(at: offset)
        let sign = (expWord & 0x8000) != 0 ? -1.0 : 1.0
        let exponent = Int(expWord & 0x7FFF)
        let hiMant = UInt64(data.readUInt32(at: offset + 2))
        let loMant = UInt64(data.readUInt32(at: offset + 6))
        if exponent == 0 && hiMant == 0 && loMant == 0 { return 0 }
        if exponent == 0x7FFF { return 0 }
        let mantissa = Double(hiMant) * 4294967296.0 + Double(loMant)
        // Explicit integer bit is bit 63, so true scale is 2^(exponent - 16383 - 63).
        let expPower = exponent - 16383 - 63
        let value = sign * mantissa * pow2(expPower)
        // The format can hold rates up to about 2^16384. No sampled-sound rate reaches 2^32 Hz, and
        // callers convert the rate to an integer for display, so treat larger values as "not set".
        return value > 0 && value < 4_294_967_296 ? value : 0
    }

    /// Computes `2^exp` via pure-Swift exponentiation by squaring (WASI-safe without `libm`).
    private static func pow2(_ exp: Int) -> Double {
        if exp == 0 { return 1.0 }
        var result = 1.0
        var base = exp > 0 ? 2.0 : 0.5
        var n = exp > 0 ? exp : -exp
        while n > 0 {
            if (n & 1) != 0 { result *= base }
            base *= base
            n >>= 1
        }
        return result
    }
}
