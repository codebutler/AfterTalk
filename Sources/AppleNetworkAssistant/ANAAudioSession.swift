// ANAAudioSession.swift
// AppleNetworkAssistant
//
// Pure-Swift, WASI-safe, `.strictMemorySafety()` compliant Audio Announce (one-way broadcast
// to a Classic Mac's speaker) and Talk (bidirectional two-way voice intercom) session control
// over authentic NetCommander opcodes `0x0032` (516 B Audio Control) and `0x0033` (<= 512 B
// raw audio data packets) across both AppleTalk DDP (`0x27`/`0xAF`) and IPv4 UDP (`3283`).
//
// Authoritative reverse-engineered specifications (`docs/reverse-engineering/01-ana-ard.md` §6.3):
// - Classic ANA 4.0.3 Client (`Network Assistant Startup.bin`, resource `PROc 1001`, SHA-256
//   `dd6781b2598d4f84c5f4fab92a56bdba2b83cac803eebf8a984d383f4f9e3216`):
//   - `FUN_00004936 @ 0x4936`: `0x0032` handler (516 B exact length, `naprivs & 0x80000001`).
//   - `FUN_000045dc @ 0x45dc`: State transitions (`1`=Announce Receive, `2`=Talk, `4`=Stop, `8`=Query).
//   - `FUN_00004bf2 @ 0x4bf2`: `0x0033` receive filter (`FUN_0000614e`) & 8-slot `SndChannel` ring.
//   - `FUN_00005cee @ 0x5cee`: `0x0033` transmit chunker (`<= 512` B per packet).

public import Foundation
import Utilities
import Logging

// MARK: - Audio Session Mode, Configuration & Telemetry

/// Operating mode of an ANA 4.0 audio session.
public enum ANAAudioMode: String, Sendable, Equatable, Hashable, CustomStringConvertible {
    /// One-way broadcast from Administrator to Classic Mac speaker (`0x32 command = 1`).
    case announce
    /// Full-duplex two-way voice intercom between Administrator and Classic Mac (`0x32 command = 2`).
    case talk

    public var description: String {
        switch self {
        case .announce: return "Audio Announce (One-Way)"
        case .talk: return "Voice Talk (Two-Way Intercom)"
        }
    }
}

/// Wire parameters for an ANA 4.0 Audio Announce or Talk session.
public struct ANAAudioConfiguration: Sendable, Equatable {
    /// Wire audio compression (`NONE` 8-bit PCM, `MAC3` MACE 3:1, or `MAC6` MACE 6:1).
    public var compression: ANAAudioCompression
    /// Mac OS Sound Manager Unsigned Fixed 16.16 sample rate (`0x56220000` = 22,050 Hz default).
    public var sampleRateFixed: UInt32
    /// Maximum raw payload bytes per opcode `0x0033` packet (clamped to `<= 512` B per `FUN_00005cee`).
    public var maxPacketBytes: Int
    /// Linear software gain multiplier applied before encoding (`0.0...2.0`, default `1.0`).
    public var gain: Float
    /// Whether to pace outgoing `0x0033` packets in real time matching `sampleRateFixed`
    /// (`true` for live Classic Mac playback; `false` only in synthetic unit tests).
    public var paceRealTime: Bool

    public init(
        compression: ANAAudioCompression = .mace3,
        sampleRateFixed: UInt32 = ANAAudioConstants.sampleRate22050Fixed,
        maxPacketBytes: Int = ANAAudioConstants.maxDataPayloadSize,
        gain: Float = 1.0,
        paceRealTime: Bool = true
    ) {
        self.compression = compression
        self.sampleRateFixed = sampleRateFixed
        self.maxPacketBytes = min(ANAAudioConstants.maxDataPayloadSize, max(64, maxPacketBytes))
        self.gain = max(0.0, min(2.0, gain))
        self.paceRealTime = paceRealTime
    }

    /// Sample rate in Hertz derived from `sampleRateFixed`.
    public var sampleRateHz: Double {
        ANAAudioConstants.sampleRateHz(fromFixed: sampleRateFixed)
    }

    /// Recommended default configuration matching ANA 4.0.1 Admin (`FUN_1000850c`):
    /// MACE 3:1 for Announce (fits ~70 ms per 512 B DDP/UDP packet) and uncompressed 8-bit PCM
    /// for low-latency Talk over UDP/Ethernet (or MACE 3:1 over AppleTalk DDP).
    public static func recommended(
        for mode: ANAAudioMode,
        transport: ANATransportKind
    ) -> ANAAudioConfiguration {
        switch (mode, transport) {
        case (.talk, .udpIPv4):
            return ANAAudioConfiguration(compression: .pcm)
        case (.talk, .appleTalkDDP):
            return ANAAudioConfiguration(compression: .mace3)
        case (.announce, _):
            return ANAAudioConfiguration(compression: .mace3)
        }
    }
}

/// Summary and live progress snapshot for an ANA 4.0 Audio Announce or Talk session.
public struct ANAAudioSessionStats: Sendable, Equatable, Codable {
    /// Active mode (`"announce"` or `"talk"`).
    public let mode: String
    /// Active wire compression token (`"pcm"`, `"mace3"`, `"mace6"`).
    public let codec: String
    /// Effective sample rate in Hertz.
    public let sampleRateHz: Double
    /// Total opcode `0x0033` audio data packets transmitted.
    public let packetsSent: Int
    /// Total encoded audio payload bytes transmitted.
    public let bytesSent: Int
    /// Total opcode `0x0033` audio data packets received from workstation (Talk mode).
    public let packetsReceived: Int
    /// Total encoded audio payload bytes received from workstation (Talk mode).
    public let bytesReceived: Int
    /// Total duration of audio transmitted in seconds.
    public let durationSeconds: Double
    /// Most recent transmitted RMS level (`0.0...1.0`).
    public let txLevel: Float
    /// Most recent received RMS level (`0.0...1.0`).
    public let rxLevel: Float

    public init(
        mode: String,
        codec: String,
        sampleRateHz: Double,
        packetsSent: Int,
        bytesSent: Int,
        packetsReceived: Int = 0,
        bytesReceived: Int = 0,
        durationSeconds: Double,
        txLevel: Float = 0,
        rxLevel: Float = 0
    ) {
        self.mode = mode
        self.codec = codec
        self.sampleRateHz = sampleRateHz
        self.packetsSent = packetsSent
        self.bytesSent = bytesSent
        self.packetsReceived = packetsReceived
        self.bytesReceived = bytesReceived
        self.durationSeconds = durationSeconds
        self.txLevel = txLevel
        self.rxLevel = rxLevel
    }
}

// MARK: - ANASession Audio Announce & Talk Control (`0x0032` / `0x0033`)

extension ANASession {

    /// Whether an Audio Announce or Two-Way Talk session is currently active on this `ANASession`.
    public var isAudioActive: Bool { activeAudioMode != nil }

    /// Active audio mode (`.announce` or `.talk`), or `nil` when idle.
    public var currentAudioMode: ANAAudioMode? { activeAudioMode }

    /// Query the workstation's live audio state via opcode `0x0032` (`command = 8`;
    /// `PROc 1001` `FUN_00004936 @ 0x4982`).
    ///
    /// Returns the 516-byte `ANAAudioControlPacket` reflecting the client's current active
    /// audio mode (`idle`, `startReceive`, `startTalk`, `startSend`) and active peer addresses.
    public func queryAudioStatus() async throws -> ANAAudioControlPacket {
        let req = ANAAudioControlPacket.queryStatus().encode()
        let reply = try await sendRPC(handlerID: ANAOpcodes.audioControl, payload: req)
        if reply.count >= ANAAudioConstants.controlPacketSize {
            do {
                return try ANAAudioControlPacket.decode(reply)
            } catch let wire as ANAWireError {
                throw ANAClientError.wireError(wire)
            }
        }
        if let status = statusFromBody(reply), status != .ok {
            throw ANAClientError.remoteError(status, "0x32 audio status query failed")
        }
        throw ANAClientError.wireError(.truncatedData(expected: ANAAudioConstants.controlPacketSize, available: reply.count))
    }

    /// Start one-way **Audio Announce** playback on the remote workstation (`0x0032 command = 1`;
    /// `PROc 1001` `FUN_000045dc` case 1 & `FUN_00004f42`).
    ///
    /// Automatically supplies `transport.localNetAddress` in `addresses[0]` so Classic Mac OS
    /// `FUN_00004bf2` (`FUN_0000614e`) accepts our subsequent `0x0033` audio data datagrams.
    @discardableResult
    public func startAudioAnnounce(
        config: ANAAudioConfiguration = ANAAudioConfiguration(),
        additionalSenderAddresses: [ANANetAddress] = []
    ) async throws -> ANAStatusCode {
        var senders: [ANANetAddress] = [transport.localNetAddress]
        for extra in additionalSenderAddresses where extra != .empty && !senders.contains(extra) {
            senders.append(extra)
        }
        let ctrl = ANAAudioControlPacket.startReceive(
            compression: config.compression,
            sampleRateFixed: config.sampleRateFixed,
            senderAddresses: senders
        )
        let status = try await sendStatusRPC(handlerID: ANAOpcodes.audioControl, payload: ctrl.encode())
        activeAudioMode = .announce
        return status
    }

    /// Start full-duplex **Two-Way Voice Talk** with the remote workstation (`0x0032 command = 2`;
    /// `PROc 1001` `FUN_000045dc` case 2, `FUN_00004f42` playback + `FUN_00005ab4` mic capture).
    ///
    /// Returns an `AsyncStream<Data>` delivering raw incoming `0x0033` audio payloads captured
    /// from the Classic Mac's microphone. Classic workstations without full-duplex sound input
    /// (or PowerBook Duo models) reject `command = 2` with `ANAStatusCode.talkNotSupported` (`0x15`).
    public func startAudioTalk(
        config: ANAAudioConfiguration = ANAAudioConfiguration(compression: .pcm)
    ) async throws -> AsyncStream<Data> {
        let ctrl = ANAAudioControlPacket.startTalk(
            compression: config.compression,
            sampleRateFixed: config.sampleRateFixed,
            adminAddress: transport.localNetAddress
        )
        // Prepare incoming `0x0033` stream before sending `0x32 cmd=2` so no initial packets are lost.
        audioStreamContinuation?.finish()
        // About 3 seconds of the best quality (22 kHz, 16-bit, 512-byte packets) for a reader that falls behind.
        let stream = AsyncStream<Data>(bufferingPolicy: .bufferingNewest(256)) { cont in
            self.audioStreamContinuation = cont
        }
        do {
            _ = try await sendStatusRPC(handlerID: ANAOpcodes.audioControl, payload: ctrl.encode())
            activeAudioMode = .talk
            return stream
        } catch {
            audioStreamContinuation?.finish()
            audioStreamContinuation = nil
            throw error
        }
    }

    /// Transmit a single raw audio payload on opcode `0x0033` (`<= 512` B; `PROc 1001` `FUN_00005cee`).
    ///
    /// Larger buffers are automatically sliced into `<= 512`-byte datagrams.
    public func sendAudioData(
        _ encodedPayload: Data,
        compression: ANAAudioCompression = .pcm
    ) async throws {
        guard !isClosed else { throw ANAClientError.sessionClosed }
        let chunks = ANAAudioCodec.chunkEncodedAudio(encodedPayload, compression: compression)
        for chunk in chunks {
            try await transport.send(ANADatagram(handlerID: ANAOpcodes.audioData, payload: chunk))
        }
    }

    /// Gracefully stop an active Audio Announce or Talk session (`0x0032 command = 4`;
    /// `Network_Assistant.pef` `FUN_100082bc`, `PROc 1001` `FUN_000045dc` case 4).
    @discardableResult
    public func stopAudio() async throws -> ANAStatusCode {
        audioStreamContinuation?.finish()
        audioStreamContinuation = nil
        activeAudioMode = nil
        guard !isClosed else { return .ok }
        let stopPayload = ANAAudioControlPacket.stop().encode()
        return try await sendStatusRPC(handlerID: ANAOpcodes.audioControl, payload: stopPayload)
    }

    /// Internal demux hook called by `ANASession.dispatchIncoming` when an opcode `0x0033`
    /// audio data datagram arrives from the remote Classic Mac during Two-Way Talk.
    internal func handleIncomingAudioData(_ payload: Data) {
        guard !payload.isEmpty else { return }
        audioStreamContinuation?.yield(payload)
    }

    // MARK: - High-Level Real-Time Paced Audio Announce Helpers

    /// Broadcast mono floating-point PCM audio to the workstation's speaker using authentic
    /// ANA 4.0 Audio Announce (`0x32 cmd=1` → real-time paced `0x33` packets → `0x32 cmd=4`).
    ///
    /// Resamples `monoSamples` from `inputSampleRateHz` to `config.sampleRateHz`, applies
    /// `config.gain`, encodes into `config.compression`, paces every `0x0033` packet to match
    /// the workstation's 8-slot `SndChannel` playback buffer without overrun, and guarantees
    /// clean `0x32 cmd=4` teardown on completion or cancellation.
    public func announceAudioSamples(
        _ monoSamples: [Float],
        inputSampleRateHz: Double,
        config: ANAAudioConfiguration = ANAAudioConfiguration(),
        onProgress: (@Sendable (ANAAudioSessionStats) -> Void)? = nil
    ) async throws -> ANAAudioSessionStats {
        let targetRate = config.sampleRateHz
        var resampled = ANAAudioCodec.resampleMono(monoSamples, fromRate: inputSampleRateHz, toRate: targetRate)
        if config.gain != 1.0 {
            let g = config.gain
            for i in 0..<resampled.count {
                resampled[i] = max(-1.0, min(1.0, resampled[i] * g))
            }
        }
        guard !resampled.isEmpty else {
            return ANAAudioSessionStats(
                mode: ANAAudioMode.announce.rawValue,
                codec: config.compression.cliName,
                sampleRateHz: targetRate,
                packetsSent: 0,
                bytesSent: 0,
                durationSeconds: 0
            )
        }

        _ = try await startAudioAnnounce(config: config)
        // Brief 40 ms settle window so Classic Mac `FUN_000045dc` (SystemTask/accRun loop) finishes
        // opening the `SndChannel` before the first `0x0033` audio packet arrives.
        if config.paceRealTime {
            try await Task.sleep(for: .milliseconds(40))
        }

        var encoderState = ANAAudioCodecState()
        let framesPerChunk = max(
            1,
            min(config.maxPacketBytes, config.compression.alignedMaxPayloadBytes) / config.compression.bytesPerPacketFrame
        )
        let samplesPerChunk = framesPerChunk * config.compression.samplesPerPacketFrame

        var packetsSent = 0
        var bytesSent = 0
        var sampleCursor = 0
        var lastLevel: Float = 0
        let streamStart = ContinuousClock.now

        do {
            while sampleCursor < resampled.count && !Task.isCancelled {
                let end = min(resampled.count, sampleCursor + samplesPerChunk)
                let slice = Array(resampled[sampleCursor..<end])
                lastLevel = ANAAudioCodec.computeRMSLevel(slice)

                let encoded = ANAAudioCodec.encode(
                    monoFloat: slice,
                    compression: config.compression,
                    state: &encoderState
                )
                if !encoded.isEmpty {
                    try await sendAudioData(encoded, compression: config.compression)
                    packetsSent += 1
                    bytesSent += encoded.count
                }
                sampleCursor = end

                let elapsedSec = Double(sampleCursor) / targetRate
                if let onProgress {
                    onProgress(ANAAudioSessionStats(
                        mode: ANAAudioMode.announce.rawValue,
                        codec: config.compression.cliName,
                        sampleRateHz: targetRate,
                        packetsSent: packetsSent,
                        bytesSent: bytesSent,
                        durationSeconds: elapsedSec,
                        txLevel: lastLevel
                    ))
                }

                // Real-time pacing with 2-packet (~100 ms) pre-buffer lead so the Classic Mac's
                // 8-slot `SndChannel` ring stays smoothly fed without ever overflowing.
                if config.paceRealTime && packetsSent >= 2 && sampleCursor < resampled.count {
                    let leadSamples = Double(samplesPerChunk * 2)
                    let targetSeconds = max(0.0, (Double(sampleCursor) - leadSamples) / targetRate)
                    let targetDeadline = streamStart + Duration.milliseconds(Int(targetSeconds * 1000.0))
                    let now = ContinuousClock.now
                    if targetDeadline > now {
                        try await Task.sleep(until: targetDeadline, clock: .continuous)
                    }
                }
            }

            // Allow queued buffers on the Classic Mac speaker to finish playing before `0x32 stop`.
            if config.paceRealTime && !Task.isCancelled {
                let totalSeconds = Double(resampled.count) / targetRate
                let playoutEnd = streamStart + Duration.milliseconds(Int((totalSeconds + 0.15) * 1000.0))
                let now = ContinuousClock.now
                if playoutEnd > now {
                    try await Task.sleep(until: playoutEnd, clock: .continuous)
                }
            }
        } catch {
            _ = try? await stopAudio()
            throw error
        }

        _ = try? await stopAudio()
        return ANAAudioSessionStats(
            mode: ANAAudioMode.announce.rawValue,
            codec: config.compression.cliName,
            sampleRateHz: targetRate,
            packetsSent: packetsSent,
            bytesSent: bytesSent,
            durationSeconds: Double(sampleCursor) / targetRate,
            txLevel: lastLevel
        )
    }

    /// Decode a RIFF WAVE (`.wav`) audio buffer and announce it to the remote Classic Mac speaker.
    public func announceWAVData(
        _ wavData: Data,
        config: ANAAudioConfiguration = ANAAudioConfiguration(),
        onProgress: (@Sendable (ANAAudioSessionStats) -> Void)? = nil
    ) async throws -> ANAAudioSessionStats {
        let wav = try ANAWAVCodec.decode(wavData)
        return try await announceAudioSamples(
            wav.monoSamples,
            inputSampleRateHz: wav.sampleRateHz,
            config: config,
            onProgress: onProgress
        )
    }

    /// Synthesize and announce a clean sine tone or two-note Classic Mac attention chime.
    public func announceTone(
        frequencyHz: Double = 880.0,
        durationSeconds: Double = 0.75,
        chime: Bool = false,
        config: ANAAudioConfiguration = ANAAudioConfiguration(),
        onProgress: (@Sendable (ANAAudioSessionStats) -> Void)? = nil
    ) async throws -> ANAAudioSessionStats {
        let rate = config.sampleRateHz
        let samples = chime
            ? ANAAudioCodec.synthesizeChime(sampleRateHz: rate)
            : ANAAudioCodec.synthesizeTone(frequencyHz: frequencyHz, durationSeconds: durationSeconds, sampleRateHz: rate)
        return try await announceAudioSamples(
            samples,
            inputSampleRateHz: rate,
            config: config,
            onProgress: onProgress
        )
    }
}
