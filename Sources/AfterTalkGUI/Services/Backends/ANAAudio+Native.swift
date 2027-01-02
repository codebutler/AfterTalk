// ANAAudio+Native.swift
// AfterTalkGUI
//
// The Mac or Linux computer's microphone and speaker for `ANAAudioController` (matched by
// `WASI/WASIWebAudioBridge.swift`).

#if !os(WASI)

import Foundation
import AppleNetworkAssistant

/// The computer's microphone and speaker.
final class PlatformAudioDevices: LiveAudioDevices {
    private var capture: ANAAudioCapture?
    private var player: ANAAudioPlayer?

    var captureRequestStatus: String? { nil }

    var captureError: String? { (capture?.failure ?? player?.failure)?.description }

    func startCapture(sampleRateHz: Double) async throws -> AsyncStream<[Float]> {
        let capture = ANAAudioCapture(sampleRateHz: sampleRateHz)
        let stream = try capture.start()
        self.capture = capture
        return stream
    }

    func stopCapture() {
        capture?.stop()
        capture = nil
    }

    func startPlayback(sampleRateHz: Double) -> Bool {
        let player = ANAAudioPlayer(sampleRateHz: sampleRateHz)
        guard (try? player.start()) != nil else {
            player.stop()
            return false
        }
        self.player = player
        return true
    }

    func play(_ samples: [Float], sampleRateHz: Double) {
        player?.enqueue(samples)
    }

    func stopPlayback() {
        player?.stop()
        player = nil
    }
}

#endif
