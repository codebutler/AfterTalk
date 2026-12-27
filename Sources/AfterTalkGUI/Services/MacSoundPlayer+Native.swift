// MacSoundPlayer+Native.swift
// AfterTalkGUI
//
// Native macOS (AVAudioPlayer) and Linux (pw-play / paplay / aplay) audio playback backend.

#if !os(WASI)

import Foundation
import Utilities
#if os(macOS)
import AVFoundation
#endif

@MainActor
final class NativeMacSoundPlaybackBackend: MacSoundPlaybackBackend {
    #if os(macOS)
    private var audioPlayer: AVAudioPlayer?
    #else
    private var playerProcess: Process?
    private var tempWAVURL: URL?
    private var playStartDate: Date?
    #endif

    func play(_ sound: DecodedMacSound, wavData: Data) -> (started: Bool, actualDuration: Double?, errorMessage: String?) {
        #if os(macOS)
        do {
            let player = try AVAudioPlayer(data: wavData)
            player.prepareToPlay()
            if player.play() {
                audioPlayer = player
                return (true, player.duration > 0 ? player.duration : sound.duration, nil)
            }
            return (false, nil, "Could not start audio playback.")
        } catch {
            return (false, nil, "Playback failed: \(error.localizedDescription)")
        }
        #else
        let candidates = [
            "/usr/bin/pw-play",
            "/usr/bin/paplay",
            "/usr/bin/aplay",
            "/bin/aplay",
        ]
        guard let binary = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return (false, nil, "No audio output utility found (install aplay/paplay/pw-play) — use Export WAV.")
        }
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-snd-\(UUID().uuidString).wav")
        do {
            try wavData.write(to: tempURL, options: .atomic)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: binary)
            proc.arguments = [tempURL.path]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try proc.run()
            playerProcess = proc
            tempWAVURL = tempURL
            playStartDate = Date()
            return (true, sound.duration, nil)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            return (false, nil, "Playback failed: \(error.localizedDescription)")
        }
        #endif
    }

    func stop() {
        #if os(macOS)
        audioPlayer?.stop()
        audioPlayer = nil
        #else
        if let proc = playerProcess {
            if proc.isRunning {
                proc.terminate()
            }
            playerProcess = nil
        }
        if let url = tempWAVURL {
            try? FileManager.default.removeItem(at: url)
            tempWAVURL = nil
        }
        playStartDate = nil
        #endif
    }

    func pollPlaybackTime(duration: Double) -> Double? {
        #if os(macOS)
        guard let player = audioPlayer, player.isPlaying else { return nil }
        return player.currentTime
        #else
        guard let proc = playerProcess, proc.isRunning else { return nil }
        guard let start = playStartDate else { return 0 }
        return min(duration, Date().timeIntervalSince(start))
        #endif
    }
}

#endif
