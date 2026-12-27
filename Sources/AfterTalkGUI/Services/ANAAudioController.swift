// ANAAudioController.swift
// AfterTalkGUI
//
// MainActor controller driving the Classic Mac OS 9 Platinum Audio Announce / Talk
// window (`ANAAudioDialog.swift`) over authentic NetCommander opcodes `0x0032` and `0x0033`.

import Foundation
import SwiftImGui
import AppleNetworkAssistant

/// Dedicated MainActor controller for the Platinum Audio Announce / Talk dialog.
@MainActor
final class ANAAudioController {
    @State var isOpen: Bool = false
    @State var modeIndex: Int32 = 0       // 0 = Announce (One-Way), 1 = Talk (Two-Way Intercom)
    @State var sourceIndex: Int32 = 0     // 0 = Attention Chime, 1 = WAV Audio File, 2 = Live Microphone
    @State var codecIndex: Int32 = 0      // 0 = MACE 3:1 (MAC3), 1 = 8-bit PCM (NONE), 2 = MACE 6:1 (MAC6)
    @State var wavFilePath: String = ""

    var targetMachineID: String?
    var targetMachineName: String = ""
    var targetAddress: String = ""

    @State var isStreaming: Bool = false
    @State var txLevel: Float = 0.0
    @State var rxLevel: Float = 0.0
    @State var packetsSent: Int = 0
    @State var packetsReceived: Int = 0
    @State var statusLine: String = "Ready — choose Announce or Talk and click Start."

    private var streamTask: Task<Void, Never>?
    #if !os(WASI)
    private var activeCapture: ANAAudioCapture?
    private var activePlayer: ANAAudioPlayer?
    #endif

    var selectedMode: ANAAudioMode {
        modeIndex == 1 ? .talk : .announce
    }

    var selectedCompression: ANAAudioCompression {
        switch codecIndex {
        case 1: return .pcm
        case 2: return .mace6
        default: return .mace3
        }
    }

    /// Open the Audio Announce / Talk window targeting `machine`.
    func open(for machine: ANALabMachine) {
        if targetMachineID != machine.id {
            stop()
            targetMachineID = machine.id
            targetMachineName = machine.endpoint.name
            targetAddress = machine.endpoint.addressString
            statusLine = "Ready — choose Announce or Talk and click Start."
            packetsSent = 0
            packetsReceived = 0
            txLevel = 0
            rxLevel = 0
            // Match ANA 4.0.1 Admin (`FUN_1000850c`): default MACE 3:1 on Announce, PCM on UDP Talk.
            codecIndex = (modeIndex == 1 && machine.endpoint.transportKind == .udpIPv4) ? 1 : 0
        }
        isOpen = true
        SetWindowFocus.now(ANAAudioDialog.windowID)
    }

    /// Seed deterministic visual state for automated Light/Dark Platinum screenshot QA.
    func seedForScreenshot(machine: ANALabMachine) {
        stop()
        targetMachineID = machine.id
        targetMachineName = machine.endpoint.name
        targetAddress = machine.endpoint.addressString
        modeIndex = 1 // Talk (Two-Way Intercom) shows both TX and RX meters cleanly
        sourceIndex = 2 // Live Microphone
        codecIndex = 0 // MACE 3:1
        wavFilePath = ""
        isStreaming = false
        txLevel = 0.62
        rxLevel = 0.38
        packetsSent = 42
        packetsReceived = 39
        statusLine = "Ready — Talk (MACE 3:1 · 22,050 Hz) · TX 42 pkts · RX 39 pkts"
        isOpen = true
    }

    /// Open the native OS file picker to select a `.wav` file for Audio Announce.
    func browseForWAVFile() {
        let urls = PlatformBridge.chooseOpenURLs(
            title: "Choose WAV Audio File",
            prompt: "Choose",
            canChooseFiles: true,
            canChooseDirectories: false,
            allowsMultipleSelection: false
        )
        if let first = urls.first {
            wavFilePath = first.path
            sourceIndex = 1
        }
    }

    /// Start Announce or Talk against the target `ANALabMachine`.
    func start(using ana: ANAService, useHelper: Bool) {
        guard let id = targetMachineID,
              let machine = ana.machines.first(where: { $0.id == id }) else {
            statusLine = "No workstation selected."
            return
        }

        if ana.isDemoMode {
            startDemoPreview(for: machine)
            return
        }

        guard let session = machine.activeSession else {
            ana.requestAudioAuthentication(for: machine)
            return
        }

        stop()
        isStreaming = true
        packetsSent = 0
        packetsReceived = 0
        txLevel = 0
        rxLevel = 0

        let mode = selectedMode
        let compression = selectedCompression
        let source = sourceIndex
        let wavPath = wavFilePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let config = ANAAudioConfiguration(
            compression: compression,
            sampleRateFixed: ANAAudioConstants.sampleRate22050Fixed,
            paceRealTime: true
        )

        if mode == .announce {
            statusLine = "Announcing to \(machine.endpoint.name) (\(compression.cliName))..."
            streamTask = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    if source == 1 {
                        guard !wavPath.isEmpty else {
                            self.statusLine = "Select a .wav file first."
                            self.isStreaming = false
                            return
                        }
                        let raw = try Data(contentsOf: URL(fileURLWithPath: wavPath))
                        let stats = try await session.announceWAVData(raw, config: config) { [weak self] progress in
                            Task { @MainActor [weak self] in
                                self?.packetsSent = progress.packetsSent
                                self?.txLevel = progress.txLevel
                            }
                        }
                        self.packetsSent = stats.packetsSent
                        self.txLevel = 0
                        self.statusLine = "Announce finished (\(stats.packetsSent) pkts, \(stats.bytesSent) B)."
                    } else if source == 2 {
                        try await self.runLiveMicAnnounce(session: session, config: config, machineName: machine.endpoint.name)
                    } else {
                        let stats = try await session.announceTone(chime: true, config: config) { [weak self] progress in
                            Task { @MainActor [weak self] in
                                self?.packetsSent = progress.packetsSent
                                self?.txLevel = progress.txLevel
                            }
                        }
                        self.packetsSent = stats.packetsSent
                        self.txLevel = 0
                        self.statusLine = "Attention chime sent (\(stats.packetsSent) pkts)."
                    }
                } catch is CancellationError {
                    self.statusLine = "Stopped."
                } catch {
                    self.statusLine = PlatinumForm.friendlyError(error)
                }
                self.isStreaming = false
                self.txLevel = 0
                self.rxLevel = 0
            }
        } else {
            statusLine = "Starting Two-Way Talk with \(machine.endpoint.name)..."
            streamTask = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    try await self.runLiveTalk(
                        session: session,
                        config: config,
                        source: source,
                        wavPath: wavPath,
                        machineName: machine.endpoint.name
                    )
                } catch is CancellationError {
                    self.statusLine = "Talk stopped."
                } catch {
                    self.statusLine = PlatinumForm.friendlyError(error)
                }
                self.isStreaming = false
                self.txLevel = 0
                self.rxLevel = 0
            }
        }
    }

    /// Stop any active audio stream and release host audio devices.
    func stop() {
        streamTask?.cancel()
        streamTask = nil
        #if !os(WASI)
        activeCapture?.stop()
        activeCapture = nil
        activePlayer?.stop()
        activePlayer = nil
        #endif
        if isStreaming {
            isStreaming = false
            txLevel = 0
            rxLevel = 0
            statusLine = "Stopped."
        }
    }

    private func startDemoPreview(for machine: ANALabMachine) {
        stop()
        isStreaming = true
        packetsSent = 0
        packetsReceived = 0
        let mode = selectedMode
        let comp = selectedCompression
        statusLine = mode == .talk
            ? "Demo Talk active with \(machine.endpoint.name) (\(comp.cliName))..."
            : "Demo Announce active to \(machine.endpoint.name) (\(comp.cliName))..."

        streamTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var tick = 0
            while !Task.isCancelled && tick < 40 {
                tick += 1
                self.packetsSent += 1
                self.txLevel = Float(0.25 + 0.55 * abs(sin(Double(tick) * 0.45)))
                if mode == .talk {
                    self.packetsReceived += 1
                    self.rxLevel = Float(0.18 + 0.45 * abs(cos(Double(tick) * 0.35)))
                }
                try? await Task.sleep(for: .milliseconds(70))
            }
            self.isStreaming = false
            self.txLevel = 0
            self.rxLevel = 0
            self.statusLine = "Demo audio session finished (\(self.packetsSent) pkts)."
        }
    }

    private func runLiveMicAnnounce(
        session: ANASession,
        config: ANAAudioConfiguration,
        machineName: String
    ) async throws {
        #if os(WASI)
        statusLine = "Live microphone capture requires the native desktop app."
        #else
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
        #endif
    }

    private func runLiveTalk(
        session: ANASession,
        config: ANAAudioConfiguration,
        source: Int32,
        wavPath: String,
        machineName: String
    ) async throws {
        #if os(WASI)
        statusLine = "Live two-way intercom requires the native desktop app."
        #else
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
        #endif
    }
}
