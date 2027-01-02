// ANAAudioController+Streaming.swift
// AfterTalkGUI
//
// Live Audio Announce and Talk, over the platform's `LiveAudioDevices`.
//
// `stop()` releases the devices at once and lets a new stream start while the old one still waits
// for its workstation. From then on the old stream must leave the devices alone, so every step
// after a wait checks `streamGeneration`.

import Foundation
import AppleNetworkAssistant
import ClassicMacFormats
import Utilities

extension ANAAudioController {
    /// Stream the microphone to a workstation: Audio Announce (`0x0032 cmd=1`, then `0x0033` audio
    /// datagrams, then `0x0032 cmd=4`; ANA 4.0 `PROc 1001` `FUN_000045dc` / `FUN_00004bf2`,
    /// docs/reverse-engineering/01-ana-ard.md).
    func runLiveMicAnnounce(
        session: ANASession,
        config: ANAAudioConfiguration,
        machineName: String
    ) async throws {
        try Task.checkCancellation()
        let generation = streamGeneration
        let microphone = try await startMicrophone(config: config)
        defer { if streamGeneration == generation { devices.stopCapture() } }

        _ = try await session.startAudioAnnounce(config: config)

        try await endingAudio(of: session) {
            // `FUN_000045dc` on the workstation needs a moment to open its `SndChannel` before the
            // first `0x0033` datagram arrives.
            try await Task.sleep(for: .milliseconds(40))
            statusLine = "Announcing live microphone to \(machineName)..."
            try await sendCapturedAudio(microphone, session: session, config: config)
        }
        statusLine = devices.captureError ?? "Announce stopped (\(packetsSent) pkts)."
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
        try Task.checkCancellation()
        let generation = streamGeneration
        let received = try await session.startAudioTalk(config: config)
        guard streamGeneration == generation else {
            _ = try? await session.stopAudio()
            throw CancellationError()
        }
        let canPlay = devices.startPlayback(sampleRateHz: config.sampleRateHz)
        defer { if streamGeneration == generation { devices.stopPlayback() } }

        let activeStatus = "Two-Way Talk active with \(machineName) (\(config.compression.cliName))."
        statusLine = activeStatus

        let receiveTask = Task { @MainActor [weak self] in
            var state = ANAAudioCodecState()
            for await payload in received {
                if Task.isCancelled { break }
                let samples = ANAAudioCodec.decodeToMonoFloat(
                    payload, compression: config.compression, state: &state
                )
                guard let self, streamGeneration == generation else { return }
                if canPlay { devices.play(samples, sampleRateHz: config.sampleRateHz) }
                packetsReceived += 1
                rxLevel = ANAAudioCodec.computeRMSLevel(samples)
            }
        }
        defer { receiveTask.cancel() }

        var captureError: String?
        try await endingAudio(of: session) {
            if source == 1 && !wavPath.isEmpty {
                try await sendWAVFile(at: wavPath, session: session, config: config)
                captureError = devices.captureError
            } else {
                let microphone = try await startMicrophone(config: config)
                defer { if streamGeneration == generation { devices.stopCapture() } }
                statusLine = activeStatus
                try await sendCapturedAudio(microphone, session: session, config: config)
                captureError = devices.captureError
            }
        }
        statusLine = captureError ?? "Talk ended (TX \(packetsSent) pkts, RX \(packetsReceived) pkts)."
    }

    private func startMicrophone(config: ANAAudioConfiguration) async throws -> AsyncStream<[Float]> {
        if let status = devices.captureRequestStatus { statusLine = status }
        return try await devices.startCapture(sampleRateHz: config.sampleRateHz)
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
