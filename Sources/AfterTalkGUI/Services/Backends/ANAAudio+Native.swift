// ANAAudio+Native.swift
// AfterTalkGUI
//
// Native macOS/Linux backend for `ANAAudioController` (matched by `WASI/WASIWebAudioBridge.swift`).

#if !os(WASI)

import Foundation
import AppleNetworkAssistant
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

    func stopNativeAudioDevices() {
        stopCapture()
        stopPlayback()
    }

    /// Why the microphone stopped by itself. Native capture reports errors when it starts.
    var captureError: String? { nil }

    func startCapture(sampleRateHz: Double) async throws -> AsyncStream<[Float]> {
        let capture = ANAAudioCapture(sampleRateHz: sampleRateHz)
        let stream = try capture.start()
        nativeState.activeCapture = capture
        return stream
    }

    func stopCapture() {
        nativeState.activeCapture?.stop()
        nativeState.activeCapture = nil
    }

    /// - Returns: whether received audio can be heard; Talk goes on without a speaker.
    func startPlayback(sampleRateHz: Double) -> Bool {
        let player = ANAAudioPlayer(sampleRateHz: sampleRateHz)
        guard (try? player.start()) != nil else {
            player.stop()
            return false
        }
        nativeState.activePlayer = player
        return true
    }

    func play(_ samples: [Float], sampleRateHz: Double) {
        nativeState.activePlayer?.enqueue(samples)
    }

    func stopPlayback() {
        nativeState.activePlayer?.stop()
        nativeState.activePlayer = nil
    }
}

#endif
