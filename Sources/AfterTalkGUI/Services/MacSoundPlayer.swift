// MacSoundPlayer.swift
// AfterTalkGUI
//
// Cross-platform audio playback controller for Classic Macintosh 'snd ' resources.
// Platform audio engines live in `MacSoundPlayer+Native.swift` (AVFoundation / PulseAudio)
// and `WASI/MacSoundPlayer+WASI.swift` (Web Audio API).

import Foundation
import ClassicMacFormats

/// Platform-specific audio playback backend for `MacSoundPlayer`.
@MainActor
protocol MacSoundPlaybackBackend: AnyObject {
    func play(_ sound: DecodedMacSound, wavData: Data) -> (started: Bool, actualDuration: Double?, errorMessage: String?)
    func stop()
    /// Returns current playback time in seconds while playing, or `nil` when playback has finished.
    func pollPlaybackTime(duration: Double) -> Double?
}

/// Plays Classic Mac sound resources.
@MainActor
final class MacSoundPlayer {
    private(set) var isPlaying: Bool = false
    private(set) var statusMessage: String = ""
    private(set) var duration: Double = 0
    private(set) var currentTime: Double = 0

    private let backend: any MacSoundPlaybackBackend = PlatformBridge.makeSoundPlaybackBackend()

    var progress: Float {
        guard duration > 0 else { return 0 }
        return Float(max(0, min(1, currentTime / duration)))
    }

    func play(_ sound: DecodedMacSound) {
        stop()
        let wav = sound.wavData()
        guard !wav.isEmpty else {
            statusMessage = "Sound contains no playable audio frames."
            return
        }
        duration = sound.duration
        currentTime = 0
        statusMessage = ""

        let result = backend.play(sound, wavData: wav)
        if result.started {
            isPlaying = true
            if let actual = result.actualDuration, actual > 0 {
                duration = actual
            }
        } else if let error = result.errorMessage {
            statusMessage = error
        }
    }

    func stop() {
        backend.stop()
        isPlaying = false
        currentTime = 0
    }

    /// Poll live playback state each UI frame to update the waveform playhead and auto-stop when finished.
    func updatePlaybackState() {
        guard isPlaying else { return }
        if let elapsed = backend.pollPlaybackTime(duration: duration) {
            currentTime = elapsed
        } else {
            stop()
        }
    }
}
