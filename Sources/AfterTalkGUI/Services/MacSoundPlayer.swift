// MacSoundPlayer.swift
// AfterTalkGUI
//
// Cross-platform audio playback for Classic Macintosh 'snd ' resources.
// Uses AVFoundation (AVAudioPlayer) on macOS and pw-play / paplay / aplay fallback on Linux.

import Foundation
import Utilities
#if os(macOS)
import AVFoundation
#endif

@MainActor
final class MacSoundPlayer {
    private(set) var isPlaying: Bool = false
    private(set) var statusMessage: String = ""
    private(set) var duration: Double = 0
    private(set) var currentTime: Double = 0

    #if os(macOS)
    private var audioPlayer: AVAudioPlayer?
    #elseif os(WASI)
    private var playStartDate: Date?
    #else
    private var playerProcess: Process?
    private var tempWAVURL: URL?
    private var playStartDate: Date?
    #endif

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

        #if os(macOS)
        do {
            let player = try AVAudioPlayer(data: wav)
            player.prepareToPlay()
            if player.play() {
                audioPlayer = player
                isPlaying = true
                duration = player.duration > 0 ? player.duration : sound.duration
            } else {
                statusMessage = "Could not start audio playback."
            }
        } catch {
            statusMessage = "Playback failed: \(error.localizedDescription)"
        }
        #elseif os(WASI)
        WASIAssetRegistry.playSound(sound)
        playStartDate = Date()
        isPlaying = true
        #else
        let candidates = [
            "/usr/bin/pw-play",
            "/usr/bin/paplay",
            "/usr/bin/aplay",
            "/bin/aplay",
        ]
        guard let binary = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            statusMessage = "No audio output utility found (install aplay/paplay/pw-play) — use Export WAV."
            return
        }
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-snd-\(UUID().uuidString).wav")
        do {
            try wav.write(to: tempURL, options: .atomic)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: binary)
            proc.arguments = [tempURL.path]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try proc.run()
            playerProcess = proc
            tempWAVURL = tempURL
            playStartDate = Date()
            isPlaying = true
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            statusMessage = "Playback failed: \(error.localizedDescription)"
        }
        #endif
    }

    func stop() {
        #if os(macOS)
        audioPlayer?.stop()
        audioPlayer = nil
        #elseif os(WASI)
        WASIAssetRegistry.stopSound()
        playStartDate = nil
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
        isPlaying = false
        currentTime = 0
    }

    /// Poll live playback state each UI frame to update the waveform playhead and auto-stop when finished.
    func updatePlaybackState() {
        guard isPlaying else { return }
        #if os(macOS)
        guard let player = audioPlayer else {
            isPlaying = false
            currentTime = 0
            return
        }
        if player.isPlaying {
            currentTime = player.currentTime
        } else {
            isPlaying = false
            currentTime = 0
            audioPlayer = nil
        }
        #elseif os(WASI)
        guard let start = playStartDate else {
            isPlaying = false
            currentTime = 0
            return
        }
        let elapsed = Date().timeIntervalSince(start)
        if elapsed < duration {
            currentTime = elapsed
        } else {
            stop()
        }
        #else
        guard let proc = playerProcess else {
            isPlaying = false
            currentTime = 0
            return
        }
        if proc.isRunning {
            if let start = playStartDate {
                currentTime = min(duration, Date().timeIntervalSince(start))
            }
        } else {
            stop()
        }
        #endif
    }
}
