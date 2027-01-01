// ANAAudioCommand.swift
// AfterTalkCLI
//
// CLI subcommands for authentic Apple Network Assistant 4.0 Audio Announce (one-way broadcast)
// and Two-Way Voice Talk intercom (`0x0032` / `0x0033`) over AppleTalk DDP (`0x27`/`0xAF`) and
// IPv4 UDP (`3283`):
// - `aft ana announce <host> [--file <path.wav> | --tone <hz> | --chime | --mic] [--codec pcm|mace3|mace6]`
// - `aft ana talk <host> [--duration <sec>] [--codec pcm|mace3|mace6] [--file <path.wav>] [--record-out <path.wav>]`

import ArgumentParser
import Foundation
import AppleNetworkAssistant
import Utilities

extension ANACommand {

    // MARK: - aft ana announce

    struct Announce: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "announce",
            abstract: "Broadcast one-way audio (WAV file, tone/chime, or live mic) to a Classic Mac's speaker (0x32/0x33)"
        )

        @OptionGroup var parent: ANACommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions

        @Argument(help: "Target workstation (AppleTalk name/net.node.sock or IPv4 host)")
        var host: String

        @Option(name: .long, help: "Path to a RIFF WAVE (.wav) PCM audio file to broadcast")
        var file: String?

        @Option(name: .long, help: "Synthesize and broadcast a sine tone at this frequency in Hz (e.g. 880)")
        var tone: Double?

        @Flag(name: .long, help: "Broadcast a built-in two-note Classic Mac attention chime")
        var chime: Bool = false

        @Flag(name: .long, help: "Capture live microphone audio and broadcast until --duration elapses or Ctrl-C")
        var mic: Bool = false

        @Option(name: .long, help: "Duration in seconds for --tone or --mic (default: 0.75s for tone, 10s for mic)")
        var duration: Double?

        @Option(name: .long, help: "Wire audio codec: 'pcm' (8-bit NONE), 'mace3' (MACE 3:1), or 'mace6' (MACE 6:1)")
        var codec: String = "mace3"

        @Option(name: .long, help: "Sample rate in Hz (default: 22050)")
        var sampleRate: Double = 22050.0

        @Option(name: .long, help: "Software gain multiplier (0.0–2.0, default: 1.0)")
        var volume: Float = 1.0

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            guard let compression = ANAAudioCompression.parse(codec) else {
                throw ValidationError("Invalid --codec '\(codec)'. Expected 'pcm', 'mace3', or 'mace6'.")
            }

            let config = ANAAudioConfiguration(
                compression: compression,
                sampleRateFixed: ANAAudioConstants.fixedSampleRate(fromHz: sampleRate),
                gain: volume,
                paceRealTime: true
            )

            // Validate audio source before opening the network session.
            let wavData: Data?
            if let filePath = file {
                let expanded = (filePath as NSString).expandingTildeInPath
                wavData = try Data(contentsOf: URL(fileURLWithPath: expanded))
            } else {
                wavData = nil
            }

            let stats: ANAAudioSessionStats = try await ANACommand.withConnectedSession(
                host: host,
                transport: transport,
                auth: auth,
                globalOptions: parent.root.globalOptions
            ) { session in
                if let wavData {
                    return try await session.announceWAVData(wavData, config: config)
                }

                if mic {
                    let maxSec = max(0.5, duration ?? 10.0)
                    return try await Self.streamLiveMicAnnounce(
                        session: session,
                        config: config,
                        maxDurationSeconds: maxSec
                    )
                }

                if let hz = tone {
                    return try await session.announceTone(
                        frequencyHz: hz,
                        durationSeconds: max(0.1, duration ?? 0.75),
                        chime: false,
                        config: config
                    )
                }

                // Default when no source flag is provided (or --chime): broadcast built-in chime.
                return try await session.announceTone(
                    chime: true,
                    config: config
                )
            }

            let durStr = String(format: "%.2f", stats.durationSeconds)
            print(
                "Announced to \(host) (\(stats.codec), \(Int(stats.sampleRateHz.rounded())) Hz): "
                    + "\(stats.packetsSent) packets, \(stats.bytesSent) bytes (\(durStr)s)."
            )
        }

        private static func streamLiveMicAnnounce(
            session: ANASession,
            config: ANAAudioConfiguration,
            maxDurationSeconds: Double
        ) async throws -> ANAAudioSessionStats {
            let capture = ANAAudioCapture(sampleRateHz: config.sampleRateHz)
            let micStream = try capture.start()
            defer { capture.stop() }

            _ = try await session.startAudioAnnounce(config: config)
            try await Task.sleep(for: .milliseconds(40))

            var encoderState = ANAAudioCodecState()
            var packetsSent = 0
            var bytesSent = 0
            var totalSamples = 0
            var lastLevel: Float = 0
            let deadline = ContinuousClock.now + Duration.milliseconds(Int(maxDurationSeconds * 1000.0))

            do {
                for await chunk in micStream {
                    if Task.isCancelled || ContinuousClock.now >= deadline { break }
                    var scaled = chunk
                    if config.gain != 1.0 {
                        for i in 0..<scaled.count {
                            scaled[i] = max(-1.0, min(1.0, scaled[i] * config.gain))
                        }
                    }
                    lastLevel = ANAAudioCodec.computeRMSLevel(scaled)
                    let encoded = ANAAudioCodec.encode(
                        monoFloat: scaled,
                        compression: config.compression,
                        state: &encoderState
                    )
                    if !encoded.isEmpty {
                        try await session.sendAudioData(encoded, compression: config.compression)
                        packetsSent += 1
                        bytesSent += encoded.count
                    }
                    totalSamples += scaled.count
                }
                if let failure = capture.failure { throw failure }
            } catch {
                _ = try? await session.stopAudio()
                throw error
            }

            _ = try? await session.stopAudio()
            return ANAAudioSessionStats(
                mode: ANAAudioMode.announce.rawValue,
                codec: config.compression.cliName,
                sampleRateHz: config.sampleRateHz,
                packetsSent: packetsSent,
                bytesSent: bytesSent,
                durationSeconds: Double(totalSamples) / config.sampleRateHz,
                txLevel: lastLevel
            )
        }
    }

    // MARK: - aft ana talk

    struct Talk: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "talk",
            abstract: "Open a two-way voice Talk intercom session with a Classic Mac (0x32 cmd=2 / 0x33)"
        )

        @OptionGroup var parent: ANACommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions

        @Argument(help: "Target workstation (AppleTalk name/net.node.sock or IPv4 host)")
        var host: String

        @Option(name: .long, help: "Maximum session duration in seconds (default: 15.0)")
        var duration: Double = 15.0

        @Option(name: .long, help: "Wire audio codec: 'pcm' (8-bit NONE), 'mace3' (MACE 3:1), or 'mace6' (MACE 6:1)")
        var codec: String = "pcm"

        @Option(name: .long, help: "Sample rate in Hz (default: 22050)")
        var sampleRate: Double = 22050.0

        @Option(name: .long, help: "Optional WAV file to transmit instead of live microphone (headless testing)")
        var file: String?

        @Option(name: .long, help: "Optional output .wav path to save audio received from the Classic Mac")
        var recordOut: String?

        @Flag(name: .long, help: "Do not open host speaker playback (useful for headless testing)")
        var noSpeaker: Bool = false

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            guard let compression = ANAAudioCompression.parse(codec) else {
                throw ValidationError("Invalid --codec '\(codec)'. Expected 'pcm', 'mace3', or 'mace6'.")
            }

            let config = ANAAudioConfiguration(
                compression: compression,
                sampleRateFixed: ANAAudioConstants.fixedSampleRate(fromHz: sampleRate),
                paceRealTime: true
            )

            let txWAV: ANADecodedWAV?
            if let filePath = file {
                let expanded = (filePath as NSString).expandingTildeInPath
                let raw = try Data(contentsOf: URL(fileURLWithPath: expanded))
                txWAV = try ANAWAVCodec.decode(raw)
            } else {
                txWAV = nil
            }

            let maxSec = max(0.5, duration)
            let stats: (ANAAudioSessionStats, [Float], ANAAudioHostError?) = try await ANACommand.withConnectedSession(
                host: host,
                transport: transport,
                auth: auth,
                globalOptions: parent.root.globalOptions
            ) { session in
                let rxStream = try await session.startAudioTalk(config: config)

                let player: ANAAudioPlayer?
                if noSpeaker {
                    player = nil
                } else {
                    let p = ANAAudioPlayer(sampleRateHz: config.sampleRateHz)
                    if (try? p.start()) != nil {
                        player = p
                    } else {
                        player = nil
                    }
                }
                defer { player?.stop() }

                let rxCollector = TalkRXCollector(
                    compression: config.compression,
                    player: player,
                    keepRecording: recordOut != nil
                )
                let rxTask = Task {
                    for await payload in rxStream {
                        await rxCollector.consume(payload)
                    }
                }

                var txPackets = 0
                var txBytes = 0
                var txSamples = 0
                var txLevel: Float = 0
                var micFailure: ANAAudioHostError?

                do {
                    if let txWAV {
                        let resampled = ANAAudioCodec.resampleMono(
                            txWAV.monoSamples,
                            fromRate: txWAV.sampleRateHz,
                            toRate: config.sampleRateHz
                        )
                        try await Task.sleep(for: .milliseconds(40))
                        var encState = ANAAudioCodecState()
                        let stride = config.compression.bytesPerPacketFrame
                        let framesPerChunk = max(1, (config.maxPacketBytes / stride))
                        let samplesPerChunk = framesPerChunk * config.compression.samplesPerPacketFrame
                        let start = ContinuousClock.now
                        let deadline = start + Duration.milliseconds(Int(maxSec * 1000.0))

                        var idx = 0
                        while idx < resampled.count && ContinuousClock.now < deadline && !Task.isCancelled {
                            let end = min(resampled.count, idx + samplesPerChunk)
                            let slice = Array(resampled[idx..<end])
                            txLevel = ANAAudioCodec.computeRMSLevel(slice)
                            let encoded = ANAAudioCodec.encode(
                                monoFloat: slice,
                                compression: config.compression,
                                state: &encState
                            )
                            if !encoded.isEmpty {
                                try await session.sendAudioData(encoded, compression: config.compression)
                                txPackets += 1
                                txBytes += encoded.count
                            }
                            idx = end
                            txSamples += slice.count
                            let targetSec = Double(idx) / config.sampleRateHz
                            let nextWake = start + Duration.milliseconds(Int(targetSec * 1000.0))
                            if nextWake > ContinuousClock.now {
                                try await Task.sleep(until: nextWake, clock: .continuous)
                            }
                        }
                    } else {
                        let capture = ANAAudioCapture(sampleRateHz: config.sampleRateHz)
                        let micStream = try capture.start()
                        defer { capture.stop() }
                        try await Task.sleep(for: .milliseconds(40))
                        var encState = ANAAudioCodecState()
                        let deadline = ContinuousClock.now + Duration.milliseconds(Int(maxSec * 1000.0))
                        for await chunk in micStream {
                            if Task.isCancelled || ContinuousClock.now >= deadline { break }
                            txLevel = ANAAudioCodec.computeRMSLevel(chunk)
                            let encoded = ANAAudioCodec.encode(
                                monoFloat: chunk,
                                compression: config.compression,
                                state: &encState
                            )
                            if !encoded.isEmpty {
                                try await session.sendAudioData(encoded, compression: config.compression)
                                txPackets += 1
                                txBytes += encoded.count
                            }
                            txSamples += chunk.count
                        }
                        micFailure = capture.failure
                    }
                } catch {
                    rxTask.cancel()
                    _ = try? await session.stopAudio()
                    throw error
                }

                _ = try? await session.stopAudio()
                rxTask.cancel()
                let rxSummary = await rxCollector.snapshot()
                let sessionStats = ANAAudioSessionStats(
                    mode: ANAAudioMode.talk.rawValue,
                    codec: config.compression.cliName,
                    sampleRateHz: config.sampleRateHz,
                    packetsSent: txPackets,
                    bytesSent: txBytes,
                    packetsReceived: rxSummary.packets,
                    bytesReceived: rxSummary.bytes,
                    durationSeconds: Double(txSamples) / config.sampleRateHz,
                    txLevel: txLevel,
                    rxLevel: rxSummary.lastLevel
                )
                return (sessionStats, rxSummary.recordedSamples, micFailure)
            }

            if let recordOut, !stats.1.isEmpty {
                let expanded = (recordOut as NSString).expandingTildeInPath
                let wavBytes = ANAWAVCodec.encodeMono16BitPCM(
                    samples: stats.1,
                    sampleRateHz: stats.0.sampleRateHz
                )
                try wavBytes.write(to: URL(fileURLWithPath: expanded))
                printLine("Saved received Talk audio (\(stats.1.count) samples) to \(expanded).")
            }

            let s = stats.0
            print(
                "Talk session with \(host) ended (\(s.codec), \(Int(s.sampleRateHz.rounded())) Hz): "
                    + "TX \(s.packetsSent) pkts / \(s.bytesSent) B, RX \(s.packetsReceived) pkts / \(s.bytesReceived) B."
            )
            // Only now, so that what the other side said is saved first.
            if let micFailure = stats.2 { throw micFailure }
        }
    }
}

private actor TalkRXCollector {
    private let compression: ANAAudioCompression
    private let player: ANAAudioPlayer?
    private let keepRecording: Bool
    private var decoderState = ANAAudioCodecState()
    private var packets = 0
    private var bytes = 0
    private var lastLevel: Float = 0
    private var recorded: [Float] = []

    init(compression: ANAAudioCompression, player: ANAAudioPlayer?, keepRecording: Bool) {
        self.compression = compression
        self.player = player
        self.keepRecording = keepRecording
    }

    func consume(_ payload: Data) {
        packets += 1
        bytes += payload.count
        let decoded = ANAAudioCodec.decodeToMonoFloat(payload, compression: compression, state: &decoderState)
        if !decoded.isEmpty {
            lastLevel = ANAAudioCodec.computeRMSLevel(decoded)
            player?.enqueue(decoded)
            if keepRecording {
                recorded.append(contentsOf: decoded)
            }
        }
    }

    func snapshot() -> (packets: Int, bytes: Int, lastLevel: Float, recordedSamples: [Float]) {
        (packets, bytes, lastLevel, recorded)
    }
}
