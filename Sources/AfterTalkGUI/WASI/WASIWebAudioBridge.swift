// WASIWebAudioBridge.swift
// AfterTalkGUI
//
// Browser WebAudio + `getUserMedia()` WASI bridge powering Apple Network Assistant
// (ANA 4.0) Live Microphone Announce (`0x0032 cmd=1` / `0x0033`) and Two-Way Voice
// Talk (`0x0032 cmd=2` / `0x0033`) directly inside the browser desktop demo (`/demo/`).
//
// Authoritative protocol references (`docs/reverse-engineering/01-ana-ard.md` §6.3):
// - Classic ANA 4.0.3 Client (`Network Assistant Startup.bin`, resource `PROc 1001`,
//   SHA-256 `dd6781b2598d4f84c5f4fab92a56bdba2b83cac803eebf8a984d383f4f9e3216`):
//   - `FUN_00004936 @ 0x4936`: 516-byte (`0x0204`) opcode `0x0032` Audio Control handler.
//   - `FUN_000045dc @ 0x45dc`: Audio state machine (`1`=Announce Receive, `2`=Talk, `4`=Stop).
//   - `FUN_00004bf2 @ 0x4bf2`: Opcode `0x0033` raw audio playback (`<= 512` B per packet).
//   - `FUN_0000587c @ 0x587c`, `FUN_00005cee @ 0x5cee`: MACE 3:1 / 6:1 & `<= 512` B chunking.
// - Classic ANA 4.0.1 Admin (`Network_Assistant.pef`, `FUN_1000850c`, `FUN_100082bc`).
// - *Inside Macintosh: Sound* (1994), Ch. 2 ("Sound Manager" — 22,050 Hz mono & MACE 3:1/6:1).
//
// All `#if os(WASI)` platform isolation stays strictly inside `Sources/AfterTalkGUI/WASI/`.

#if os(WASI)

import Foundation
import AppleNetworkAssistant
import Utilities

// MARK: - Browser Host Imports ("aftertalk_gui")

/// Requests browser microphone capture (`navigator.mediaDevices.getUserMedia({ audio: true })`)
/// resampled to `sampleRateHz` mono 16-bit signed LE PCM in chunks of `frameSamples` samples
/// (aligned to a multiple of 6 samples for Apple MACE 3:1 / 6:1 frame boundaries).
///
/// The JS host asynchronously reports startup completion or permission errors via
/// `aftertalk_ana_audio_capture_state` and delivers captured PCM frames via
/// `aftertalk_ana_audio_rx_pcm`. Returns `0` when request dispatch succeeds.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_ana_audio_start_capture")
func aftertalk_ana_audio_start_capture(
    _ requestID: Int32,
    _ sampleRateHz: Float,
    _ frameSamples: Int32
) -> Int32

/// Stops live browser microphone capture and releases all `MediaStreamTrack`s immediately.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_ana_audio_stop_capture")
func aftertalk_ana_audio_stop_capture()

/// Initializes the browser WebAudio continuous mono playback queue (`AudioWorkletNode`
/// ring buffer with scheduled `AudioBufferSourceNode` fallback) at `sampleRateHz`.
/// Returns `0` on success or `-1` if WebAudio is unavailable.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_ana_audio_start_playback")
func aftertalk_ana_audio_start_playback(_ sampleRateHz: Float) -> Int32

/// Enqueues one decoded incoming ANA voice PCM buffer (mono signed 16-bit LE linear PCM)
/// into the browser's WebAudio playback queue for glitch-free speaker output.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_ana_audio_tx_pcm")
func aftertalk_ana_audio_tx_pcm(
    _ pcmPtr: UnsafeRawPointer?,
    _ byteLen: Int32,
    _ sampleRateHz: Float
)

/// Stops continuous browser WebAudio voice playback and flushes any queued audio samples.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_ana_audio_stop_playback")
func aftertalk_ana_audio_stop_playback()

// MARK: - WebAudio Bridge Errors

/// User-facing errors surfaced when browser microphone capture or WebAudio playback fails
/// (for example when `getUserMedia()` permission is denied or no microphone is available).
enum WASIWebAudioError: Error, LocalizedError, CustomStringConvertible, Sendable {
    /// Browser microphone capture could not start or was denied by the user.
    case captureFailed(String)

    var errorDescription: String? {
        switch self {
        case .captureFailed(let message):
            return message
        }
    }

    var description: String {
        errorDescription ?? "Browser WebAudio error."
    }
}

// MARK: - MainActor WebAudio Bridge Controller

/// Singleton `@MainActor` coordinator bridging `ANAAudioController` to the browser's
/// `WebAudioANABridge` (`scripts/wasm/demo/webaudio-ana.mjs`).
///
/// Mirrors the native `ANAAudioCapture` / `ANAAudioPlayer` contract (`ANAAudioHostIO.swift`):
/// - Capture emits normalized mono `Float` (`-1.0...1.0`) chunks of `1,104` samples
///   (~50 ms at 22,050 Hz, divisible by 6 for MACE 3:1 / 6:1) over `AsyncStream<[Float]>`.
/// - Playback accepts decoded normalized mono `Float` chunks, converts to signed 16-bit LE
///   PCM, and forwards them to `aftertalk_ana_audio_tx_pcm`.
@MainActor
final class WASIWebAudioBridge {
    static let shared = WASIWebAudioBridge()

    /// Default ANA capture chunk size in mono samples (`1,104` ≈ 50 ms at 22,050 Hz,
    /// matching `ANAAudioCapture` in `ANAAudioHostIO.swift` and aligned to 6-sample MACE frames).
    static let defaultFrameSamples: Int = 1104

    private var nextRequestID: Int32 = 1
    private var activeRequestID: Int32 = 0
    private var pendingStartContinuation: CheckedContinuation<AsyncStream<[Float]>, any Error>?
    private var pendingStream: AsyncStream<[Float]>?
    private var captureContinuation: AsyncStream<[Float]>.Continuation?

    /// Live diagnostic state exposed in `WASIVirtualEnvironment.statusJSON`.
    private(set) var isCapturing: Bool = false
    private(set) var isPlaying: Bool = false
    private(set) var rxFrames: UInt64 = 0
    private(set) var rxSamples: UInt64 = 0
    private(set) var txFrames: UInt64 = 0
    private(set) var txSamples: UInt64 = 0
    private(set) var lastError: String = ""

    private init() {}

    /// Requests browser microphone capture at `sampleRateHz` and awaits `getUserMedia()`
    /// resolution. Properly cancels and stops tracks if the calling Swift task is cancelled
    /// while the browser permission prompt is open.
    func startCapture(
        sampleRateHz: Double = 22050.0,
        frameSamples: Int = WASIWebAudioBridge.defaultFrameSamples
    ) async throws -> AsyncStream<[Float]> {
        stopCapture()
        lastError = ""

        // Align chunk size to a multiple of 6 samples so MACE 3:1/6:1 frames never pad mid-stream.
        let alignedFrame = max(60, (frameSamples / 6) * 6)
        let reqID = nextRequestID
        nextRequestID = nextRequestID == Int32.max ? 1 : nextRequestID + 1
        activeRequestID = reqID

        // Pre-allocate bounded AsyncStream (capacity 16 ≈ 800 ms, matching ANAAudioCapture)
        // before triggering JS capture so early PCM callbacks are never dropped.
        var createdCont: AsyncStream<[Float]>.Continuation?
        let stream = AsyncStream<[Float]>(bufferingPolicy: .bufferingNewest(16)) { cont in
            createdCont = cont
        }
        captureContinuation = createdCont
        pendingStream = stream

        let rc = aftertalk_ana_audio_start_capture(reqID, Float(sampleRateHz), Int32(alignedFrame))
        guard rc == 0 else {
            let msg = "Browser microphone bridge is unavailable."
            lastError = msg
            cleanupCaptureState(finishStream: true)
            throw WASIWebAudioError.captureFailed(msg)
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<AsyncStream<[Float]>, any Error>) in
                // Guard against synchronous JS completion or cancellation before the continuation ran.
                if activeRequestID != reqID {
                    cont.resume(throwing: CancellationError())
                    return
                }
                pendingStartContinuation = cont
            }
        } onCancel: {
            Task { @MainActor in
                if WASIWebAudioBridge.shared.activeRequestID == reqID {
                    WASIWebAudioBridge.shared.stopCapture()
                }
            }
        }
    }

    /// Stops browser microphone capture, cancels any pending permission request, and finishes
    /// the active `AsyncStream<[Float]>`.
    func stopCapture() {
        let hadPending = pendingStartContinuation != nil
        let pendingCont = pendingStartContinuation
        pendingStartContinuation = nil
        pendingStream = nil
        activeRequestID = 0
        isCapturing = false

        captureContinuation?.finish()
        captureContinuation = nil
        aftertalk_ana_audio_stop_capture()

        if hadPending {
            pendingCont?.resume(throwing: CancellationError())
        }
    }

    /// Initializes the browser WebAudio playback queue for incoming ANA Talk audio.
    @discardableResult
    func startPlayback(sampleRateHz: Double = 22050.0) -> Bool {
        stopPlayback()
        let rc = aftertalk_ana_audio_start_playback(Float(sampleRateHz))
        isPlaying = (rc == 0)
        return isPlaying
    }

    /// Converts decoded mono floating-point audio (`-1.0...1.0`) from ANA opcode `0x0033`
    /// into signed 16-bit little-endian linear PCM and sends it to the browser playback queue.
    func enqueuePlayback(_ samples: [Float], sampleRateHz: Double = 22050.0) {
        guard !samples.isEmpty else { return }
        if !isPlaying {
            _ = startPlayback(sampleRateHz: sampleRateHz)
        }
        guard isPlaying else { return }

        // Pack signed 16-bit LE mono PCM matching `ANAAudioCodec.floatToSigned16Int`.
        var pcmBytes = [UInt8](repeating: 0, count: samples.count * 2)
        for i in 0..<samples.count {
            let s16 = Int16(ANAAudioCodec.floatToSigned16Int(samples[i]))
            let bits = UInt16(bitPattern: s16)
            pcmBytes[i * 2] = UInt8(bits & 0xFF)
            pcmBytes[i * 2 + 1] = UInt8((bits >> 8) & 0xFF)
        }

        txFrames &+= 1
        txSamples &+= UInt64(samples.count)
        pcmBytes.withUnsafeBytes { buf in
            aftertalk_ana_audio_tx_pcm(buf.baseAddress, Int32(buf.count), Float(sampleRateHz))
        }
    }

    /// Stops browser WebAudio voice playback and flushes queued audio.
    func stopPlayback() {
        isPlaying = false
        aftertalk_ana_audio_stop_playback()
    }

    /// Handles asynchronous capture lifecycle callbacks invoked by JS via
    /// `aftertalk_ana_audio_capture_state`.
    /// - `state == 1`: `getUserMedia()` succeeded and capture is streaming.
    /// - `state == 0`: capture failed (permission denied, missing hardware, insecure context).
    /// - `state == 2`: capture track ended cleanly mid-session.
    fileprivate func handleCaptureState(requestID: Int32, state: Int32, message: String) {
        guard requestID == activeRequestID else { return }

        switch state {
        case 1:
            isCapturing = true
            let stream = pendingStream
            let cont = pendingStartContinuation
            pendingStartContinuation = nil
            pendingStream = nil
            if let cont, let stream {
                cont.resume(returning: stream)
            }

        case 2:
            if !message.isEmpty {
                lastError = message
            }
            cleanupCaptureState(finishStream: true)

        default:
            let errText = message.isEmpty ? "Browser microphone access failed." : message
            lastError = errText
            let cont = pendingStartContinuation
            pendingStartContinuation = nil
            cleanupCaptureState(finishStream: true)
            cont?.resume(throwing: WASIWebAudioError.captureFailed(errText))
        }
    }

    /// Handles one captured mono `Float` (`-1.0...1.0`) frame decoded from
    /// `aftertalk_ana_audio_rx_pcm` and yields it into the active capture `AsyncStream`.
    fileprivate func handleCapturedSamples(_ floats: [Float]) {
        guard isCapturing, !floats.isEmpty, let cont = captureContinuation else { return }
        rxFrames &+= 1
        rxSamples &+= UInt64(floats.count)
        cont.yield(floats)
    }

    private func cleanupCaptureState(finishStream: Bool) {
        isCapturing = false
        activeRequestID = 0
        pendingStream = nil
        if finishStream {
            captureContinuation?.finish()
            captureContinuation = nil
        }
    }
}

// MARK: - WASI C ABI Exports (JS -> WASI)

/// Receives one resampled mono signed 16-bit LE PCM microphone frame from the browser
/// `WebAudioANABridge` (`webaudio-ana.mjs`) and immediately pumps the Swift reactor so
/// `ANAAudioController` encodes (`NONE`/`MAC3`/`MAC6`) and transmits ANA opcode `0x0033`
/// packets without waiting for the next animation frame.
@_expose(wasm, "aftertalk_ana_audio_rx_pcm")
@_cdecl("aftertalk_ana_audio_rx_pcm")
func aftertalk_ana_audio_rx_pcm(_ pcmPtr: UnsafeRawPointer?, _ byteLen: Int32) {
    guard let pcmPtr, byteLen >= 2 else { return }
    let sampleCount = Int(byteLen) / 2
    let rawBytes = UnsafeRawBufferPointer(start: pcmPtr, count: sampleCount * 2)

    // Decode little-endian signed 16-bit mono PCM into Sendable normalized Floats (-1.0...1.0)
    // before crossing into MainActor isolation (Swift 6 region-isolation clean).
    var floats = [Float](repeating: 0, count: sampleCount)
    for i in 0..<sampleCount {
        let lo = UInt16(rawBytes[i * 2])
        let hi = UInt16(rawBytes[i * 2 + 1]) << 8
        let s16 = Int16(bitPattern: lo | hi)
        floats[i] = Float(s16) / 32768.0
    }
    let samples = floats

    MainActor.assumeIsolated {
        WASIWebAudioBridge.shared.handleCapturedSamples(samples)
    }
    _ = WASIReactorExecutor.shared.poll(budget: 1_000)
}

/// Receives asynchronous browser `getUserMedia()` startup/error/ended notifications from
/// `WebAudioANABridge` (`state`: `1` = started, `0` = error, `2` = ended) and immediately
/// pumps the Swift reactor to resume awaiting `ANAAudioController` tasks.
@_expose(wasm, "aftertalk_ana_audio_capture_state")
@_cdecl("aftertalk_ana_audio_capture_state")
func aftertalk_ana_audio_capture_state(
    _ requestID: Int32,
    _ state: Int32,
    _ msgPtr: UnsafeRawPointer?,
    _ msgLen: Int32
) {
    let message: String = {
        guard let msgPtr, msgLen > 0 else { return "" }
        let buf = UnsafeRawBufferPointer(start: msgPtr, count: Int(msgLen))
        return String(decoding: buf, as: UTF8.self)
    }()
    MainActor.assumeIsolated {
        WASIWebAudioBridge.shared.handleCaptureState(
            requestID: requestID,
            state: state,
            message: message
        )
    }
    _ = WASIReactorExecutor.shared.poll(budget: 1_000)
}

// MARK: - ANAAudioController WASI Backend (Live WebAudio Announce & Two-Way Talk)

extension ANAAudioController {
    /// Stops any active browser WebAudio microphone capture and voice playback immediately.
    func stopNativeAudioDevices() {
        WASIWebAudioBridge.shared.stopCapture()
        WASIWebAudioBridge.shared.stopPlayback()
    }

    /// Streams live browser microphone audio (`getUserMedia()` + WebAudio resampler) to a
    /// Classic Mac workstation using authentic ANA 4.0 Audio Announce (`0x0032 cmd=1` →
    /// `0x0033` audio datagrams → `0x0032 cmd=4`; `PROc 1001` `FUN_000045dc` / `FUN_00004bf2`).
    func runLiveMicAnnounce(
        session: ANASession,
        config: ANAAudioConfiguration,
        machineName: String
    ) async throws {
        statusLine = "Requesting browser microphone access..."
        let micStream = try await WASIWebAudioBridge.shared.startCapture(
            sampleRateHz: config.sampleRateHz
        )
        defer {
            WASIWebAudioBridge.shared.stopCapture()
        }

        _ = try await session.startAudioAnnounce(config: config)
        // Brief 40 ms settle window so Classic Mac `PROc 1001` `FUN_000045dc` finishes opening
        // its `SndChannel` before the first `0x0033` datagram arrives.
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
        if Task.isCancelled {
            throw CancellationError()
        }
        if !WASIWebAudioBridge.shared.lastError.isEmpty {
            statusLine = WASIWebAudioBridge.shared.lastError
        } else {
            statusLine = "Announce stopped (\(packetsSent) pkts)."
        }
    }

    /// Runs full-duplex Two-Way Voice Talk (`0x0032 cmd=2` + bidirectional `0x0033` packets →
    /// `0x0032 cmd=4`) using browser WebAudio playback for incoming Classic Mac voice frames
    /// and browser `getUserMedia()` capture (or WAV file playback) for outgoing voice frames.
    func runLiveTalk(
        session: ANASession,
        config: ANAAudioConfiguration,
        source: Int32,
        wavPath: String,
        machineName: String
    ) async throws {
        let rxStream = try await session.startAudioTalk(config: config)
        let playbackReady = WASIWebAudioBridge.shared.startPlayback(sampleRateHz: config.sampleRateHz)
        defer {
            WASIWebAudioBridge.shared.stopPlayback()
        }

        statusLine = "Two-Way Talk active with \(machineName) (\(config.compression.cliName))."

        let rxTask = Task { @MainActor [weak self] in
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
                    WASIWebAudioBridge.shared.enqueuePlayback(decoded, sampleRateHz: config.sampleRateHz)
                }
                self?.packetsReceived += 1
                self?.rxLevel = level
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
                statusLine = "Requesting browser microphone for Talk with \(machineName)..."
                let micStream = try await WASIWebAudioBridge.shared.startCapture(
                    sampleRateHz: config.sampleRateHz
                )
                defer {
                    WASIWebAudioBridge.shared.stopCapture()
                }
                statusLine = "Two-Way Talk active with \(machineName) (\(config.compression.cliName))."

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
        if Task.isCancelled {
            throw CancellationError()
        }
        statusLine = "Talk ended (TX \(packetsSent) pkts, RX \(packetsReceived) pkts)."
    }
}

#endif
