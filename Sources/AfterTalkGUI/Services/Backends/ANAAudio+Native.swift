// ANAAudio+Native.swift
// AfterTalkGUI
//
// Native macOS/Linux backend for `ANAAudioController` (matched by `WASI/WASIWebAudioBridge.swift`).

#if !os(WASI)

import Foundation
import AppleNetworkAssistant
import Utilities
import Logging

// MARK: - ANAAudioController Native Backend

private final class ANAAudioNativeState {
    var activeCapture: ANAAudioCapture?
    var activePlayer: ANAAudioPlayer?
}

extension ANAAudioController {
    private var nativeState: ANAAudioNativeState {
        if let existing = platformRuntime as? ANAAudioNativeState { return existing }
        let created = ANAAudioNativeState()
        platformRuntime = created
        return created
    }

    var activeCapture: ANAAudioCapture? {
        get { nativeState.activeCapture }
        set { nativeState.activeCapture = newValue }
    }

    var activePlayer: ANAAudioPlayer? {
        get { nativeState.activePlayer }
        set { nativeState.activePlayer = newValue }
    }

    func stopNativeAudioDevices() {
        activeCapture?.stop()
        activeCapture = nil
        activePlayer?.stop()
        activePlayer = nil
    }

    func runLiveMicAnnounce(
        session: ANASession,
        config: ANAAudioConfiguration,
        machineName: String
    ) async throws {
        let capture = ANAAudioCapture(sampleRateHz: config.sampleRateHz)
        let micStream = try capture.start()
        activeCapture = capture
        defer {
            capture.stop()
            activeCapture = nil
        }

        _ = try await session.startAudioAnnounce(config: config)
        try await Task.sleep(for: .milliseconds(40))
        statusLine = "Announcing live microphone to \(machineName)..."

        var encState = ANAAudioCodecState()
        do {
            for await chunk in micStream {
                if Task.isCancelled { break }
                txLevel = ANAAudioCodec.computeRMSLevel(chunk)
                let encoded = ANAAudioCodec.encode(
                    monoFloat: chunk,
                    compression: config.compression,
                    state: &encState
                )
                if !encoded.isEmpty {
                    try await session.sendAudioData(encoded, compression: config.compression)
                    packetsSent += 1
                }
            }
        } catch {
            _ = try? await session.stopAudio()
            throw error
        }
        _ = try? await session.stopAudio()
        statusLine = "Announce stopped (\(packetsSent) pkts)."
    }

    func runLiveTalk(
        session: ANASession,
        config: ANAAudioConfiguration,
        source: Int32,
        wavPath: String,
        machineName: String
    ) async throws {
        let rxStream = try await session.startAudioTalk(config: config)
        let player = ANAAudioPlayer(sampleRateHz: config.sampleRateHz)
        let playbackReady = (try? player.start()) != nil
        if playbackReady {
            activePlayer = player
        }
        defer {
            player.stop()
            activePlayer = nil
        }

        statusLine = "Two-Way Talk active with \(machineName) (\(config.compression.cliName))."

        let rxTask = Task { [weak self] in
            var decState = ANAAudioCodecState()
            for await payload in rxStream {
                if Task.isCancelled { break }
                let decoded = ANAAudioCodec.decodeToMonoFloat(
                    payload,
                    compression: config.compression,
                    state: &decState
                )
                let level = ANAAudioCodec.computeRMSLevel(decoded)
                if playbackReady {
                    player.enqueue(decoded)
                }
                await MainActor.run { [weak self] in
                    self?.packetsReceived += 1
                    self?.rxLevel = level
                }
            }
        }
        defer { rxTask.cancel() }

        do {
            if source == 1 && !wavPath.isEmpty {
                let raw = try Data(contentsOf: URL(fileURLWithPath: wavPath))
                let wav = try ANAWAVCodec.decode(raw)
                let resampled = ANAAudioCodec.resampleMono(
                    wav.monoSamples,
                    fromRate: wav.sampleRateHz,
                    toRate: config.sampleRateHz
                )
                var encState = ANAAudioCodecState()
                let framesPerChunk = max(1, config.maxPacketBytes / config.compression.bytesPerPacketFrame)
                let samplesPerChunk = framesPerChunk * config.compression.samplesPerPacketFrame
                let start = ContinuousClock.now
                var cursor = 0
                while cursor < resampled.count && !Task.isCancelled {
                    let end = min(resampled.count, cursor + samplesPerChunk)
                    let slice = Array(resampled[cursor..<end])
                    txLevel = ANAAudioCodec.computeRMSLevel(slice)
                    let encoded = ANAAudioCodec.encode(
                        monoFloat: slice,
                        compression: config.compression,
                        state: &encState
                    )
                    if !encoded.isEmpty {
                        try await session.sendAudioData(encoded, compression: config.compression)
                        packetsSent += 1
                    }
                    cursor = end
                    let wake = start + Duration.milliseconds(Int((Double(cursor) / config.sampleRateHz) * 1000.0))
                    if wake > ContinuousClock.now {
                        try await Task.sleep(until: wake, clock: .continuous)
                    }
                }
            } else {
                let capture = ANAAudioCapture(sampleRateHz: config.sampleRateHz)
                let micStream = try capture.start()
                activeCapture = capture
                defer {
                    capture.stop()
                    activeCapture = nil
                }
                var encState = ANAAudioCodecState()
                for await chunk in micStream {
                    if Task.isCancelled { break }
                    txLevel = ANAAudioCodec.computeRMSLevel(chunk)
                    let encoded = ANAAudioCodec.encode(
                        monoFloat: chunk,
                        compression: config.compression,
                        state: &encState
                    )
                    if !encoded.isEmpty {
                        try await session.sendAudioData(encoded, compression: config.compression)
                        packetsSent += 1
                    }
                }
            }
        } catch {
            _ = try? await session.stopAudio()
            throw error
        }

        _ = try? await session.stopAudio()
        statusLine = "Talk ended (TX \(packetsSent) pkts, RX \(packetsReceived) pkts)."
    }
}

#endif
