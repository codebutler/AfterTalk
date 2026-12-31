// ANAAudioController+Streaming.swift
// AfterTalkGUI
//
// Live Audio Announce and Talk. The microphone and the speaker come from the platform:
// `Backends/ANAAudio+Native.swift` on macOS and Linux, `WASI/WASIWebAudioBridge.swift` in the
// browser demo.

import Foundation
import AppleNetworkAssistant

extension ANAAudioController {
    /// Stream the microphone to a workstation: Audio Announce (`0x0032 cmd=1`, then `0x0033` audio
    /// datagrams, then `0x0032 cmd=4`; ANA 4.0 `PROc 1001` `FUN_000045dc` / `FUN_00004bf2`,
    /// docs/reverse-engineering/01-ana-ard.md).
    func runLiveMicAnnounce(
        session: ANASession,
        config: ANAAudioConfiguration,
        machineName: String
    ) async throws {
        let microphone = try await startCapture(sampleRateHz: config.sampleRateHz)
        defer { stopCapture() }

        _ = try await session.startAudioAnnounce(config: config)
        // `FUN_000045dc` on the workstation needs a moment to open its `SndChannel` before the
        // first `0x0033` datagram arrives.
        try await Task.sleep(for: .milliseconds(40))
        statusLine = "Announcing live microphone to \(machineName)..."

        try await endingAudio(of: session) {
            try await sendCapturedAudio(microphone, session: session, config: config)
        }
        statusLine = captureError ?? "Announce stopped (\(packetsSent) pkts)."
    }

    /// Two-Way Talk (`0x0032 cmd=2`, `0x0033` datagrams both ways, then `0x0032 cmd=4`): play what
    /// the workstation sends, and send a WAV file (`source` 1) or the microphone.
    func runLiveTalk(
        session: ANASession,
        config: ANAAudioConfiguration,
        source: Int32,
        wavPath: String,
        machineName: String
    ) async throws {
        let received = try await session.startAudioTalk(config: config)
        let canPlay = startPlayback(sampleRateHz: config.sampleRateHz)
        defer { stopPlayback() }

        let activeStatus = "Two-Way Talk active with \(machineName) (\(config.compression.cliName))."
        statusLine = activeStatus

        let receiveTask = Task { @MainActor [weak self] in
            var state = ANAAudioCodecState()
            for await payload in received {
                if Task.isCancelled { break }
                let samples = ANAAudioCodec.decodeToMonoFloat(
                    payload, compression: config.compression, state: &state
                )
                guard let self else { return }
                if canPlay { play(samples, sampleRateHz: config.sampleRateHz) }
                packetsReceived += 1
                rxLevel = ANAAudioCodec.computeRMSLevel(samples)
            }
        }
        defer { receiveTask.cancel() }

        try await endingAudio(of: session) {
            if source == 1 && !wavPath.isEmpty {
                try await sendWAVFile(at: wavPath, session: session, config: config)
            } else {
                let microphone = try await startCapture(sampleRateHz: config.sampleRateHz)
                defer { stopCapture() }
                statusLine = activeStatus
                try await sendCapturedAudio(microphone, session: session, config: config)
            }
        }
        statusLine = "Talk ended (TX \(packetsSent) pkts, RX \(packetsReceived) pkts)."
    }

    /// Run `body`, then tell the workstation that the audio is over, however `body` ended.
    private func endingAudio(of session: ANASession, _ body: () async throws -> Void) async throws {
        do {
            try await body()
        } catch {
            _ = try? await session.stopAudio()
            throw error
        }
        _ = try? await session.stopAudio()
        try Task.checkCancellation()
    }

    /// Send microphone audio until the stream ends or the user stops it.
    private func sendCapturedAudio(
        _ chunks: AsyncStream<[Float]>, session: ANASession, config: ANAAudioConfiguration
    ) async throws {
        var state = ANAAudioCodecState()
        for await chunk in chunks {
            if Task.isCancelled { break }
            try await send(chunk, session: session, config: config, state: &state)
        }
    }

    /// Send a WAV file at the speed it plays.
    private func sendWAVFile(
        at path: String, session: ANASession, config: ANAAudioConfiguration
    ) async throws {
        let wav = try ANAWAVCodec.decode(try Data(contentsOf: URL(fileURLWithPath: path)))
        let samples = ANAAudioCodec.resampleMono(
            wav.monoSamples, fromRate: wav.sampleRateHz, toRate: config.sampleRateHz
        )
        let framesPerChunk = max(1, config.maxPacketBytes / config.compression.bytesPerPacketFrame)
        let samplesPerChunk = framesPerChunk * config.compression.samplesPerPacketFrame
        let start = ContinuousClock.now
        var state = ANAAudioCodecState()
        var cursor = 0
        while cursor < samples.count && !Task.isCancelled {
            let end = min(samples.count, cursor + samplesPerChunk)
            try await send(Array(samples[cursor..<end]), session: session, config: config, state: &state)
            cursor = end
            let wake = start + Duration.milliseconds(Int((Double(cursor) / config.sampleRateHz) * 1000.0))
            if wake > ContinuousClock.now {
                try await Task.sleep(until: wake, clock: .continuous)
            }
        }
    }

    private func send(
        _ samples: [Float], session: ANASession, config: ANAAudioConfiguration, state: inout ANAAudioCodecState
    ) async throws {
        txLevel = ANAAudioCodec.computeRMSLevel(samples)
        let encoded = ANAAudioCodec.encode(monoFloat: samples, compression: config.compression, state: &state)
        guard !encoded.isEmpty else { return }
        try await session.sendAudioData(encoded, compression: config.compression)
        packetsSent += 1
    }
}
