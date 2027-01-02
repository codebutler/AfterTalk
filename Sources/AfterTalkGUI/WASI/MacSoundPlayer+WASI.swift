// MacSoundPlayer+WASI.swift
// AfterTalkGUI
//
// Browser Web Audio API playback backend for Classic Macintosh 'snd ' resources.

#if os(WASI)

import Foundation
import ClassicMacFormats

/// Plays sounds with the browser's Web Audio API.
@MainActor
final class WASIMacSoundPlaybackBackend: MacSoundPlaybackBackend {
    private var playStartDate: Date?

    func play(_ sound: DecodedMacSound, wavData: Data) -> (started: Bool, actualDuration: Double?, errorMessage: String?) {
        _ = wavData
        WASIAssetRegistry.playSound(sound)
        playStartDate = Date()
        return (true, sound.duration, nil)
    }

    func stop() {
        WASIAssetRegistry.stopSound()
        playStartDate = nil
    }

    func pollPlaybackTime(duration: Double) -> Double? {
        guard let start = playStartDate else { return nil }
        let elapsed = Date().timeIntervalSince(start)
        return elapsed < duration ? elapsed : nil
    }
}

#endif
