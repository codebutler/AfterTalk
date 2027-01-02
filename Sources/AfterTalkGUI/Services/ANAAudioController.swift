// ANAAudioController.swift
// AfterTalkGUI
//
// MainActor controller driving the Classic Mac OS 9 Platinum Audio Announce / Talk
// window (`ANAAudioDialog.swift`) over authentic NetCommander opcodes `0x0032` and `0x0033`.

import Foundation
import SwiftImGui
import AppleNetworkAssistant

/// The microphone and speaker that Live Audio uses. `PlatformAudioDevices` is the real one:
/// `Backends/ANAAudio+Native.swift` on macOS and Linux, `WASI/WASIWebAudioBridge.swift` in the
/// browser demo.
@MainActor
protocol LiveAudioDevices {
    /// Shown while the microphone is starting, when that can wait for the user.
    var captureRequestStatus: String? { get }
    /// Why the microphone or the speaker stopped by itself, such as permission taken away in the browser.
    var captureError: String? { get }

    func startCapture(sampleRateHz: Double) async throws -> AsyncStream<[Float]>
    func stopCapture()
    /// - Returns: whether received audio can be heard; Talk goes on without a speaker.
    func startPlayback(sampleRateHz: Double) -> Bool
    func play(_ samples: [Float], sampleRateHz: Double)
    func stopPlayback()
}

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

    let devices: any LiveAudioDevices
    var streamTask: Task<Void, Never>?
    /// Counts starts and stops, so that a stream that is still ending can tell that the devices
    /// and the status line are no longer its own.
    private(set) var streamGeneration: UInt64 = 0

    init(devices: any LiveAudioDevices = PlatformAudioDevices()) {
        self.devices = devices
    }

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
        statusLine = "Ready — Talk (MACE 3:1, 22,050 Hz), TX 42 pkts, RX 39 pkts"
        isOpen = true
    }

    /// Open the native OS file picker to select a `.wav` file for Audio Announce.
    func browseForWAVFile() {
        PlatformBridge.chooseOpenURLsAsync(
            title: "Choose WAV Audio File",
            prompt: "Choose",
            canChooseFiles: true,
            canChooseDirectories: false,
            allowsMultipleSelection: false
        ) { [weak self] urls in
            if let first = urls.first {
                self?.wavFilePath = first.path
                self?.sourceIndex = 1
            }
        }
    }

    /// Start Announce or Talk against the target `ANALabMachine`.
    func start(using ana: ANAService, useHelper: Bool) {
        guard let id = targetMachineID,
              let machine = ana.machines.first(where: { $0.id == id }) else {
            statusLine = "No Mac selected."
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
        streamGeneration &+= 1
        let gen = streamGeneration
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
            streamTask = Task { @MainActor [weak self, weak ana] in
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
                    if self.streamGeneration == gen {
                        self.statusLine = "Stopped."
                    }
                } catch {
                    if self.streamGeneration == gen {
                        self.statusLine = PlatinumForm.friendlyError(error)
                        ana?.requestFailed(error, session: session, machine: machine)
                    }
                }
                if self.streamGeneration == gen {
                    self.isStreaming = false
                    self.txLevel = 0
                    self.rxLevel = 0
                }
            }
        } else {
            statusLine = "Starting Two-Way Talk with \(machine.endpoint.name)..."
            streamTask = Task { @MainActor [weak self, weak ana] in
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
                    if self.streamGeneration == gen {
                        self.statusLine = "Talk stopped."
                    }
                } catch {
                    if self.streamGeneration == gen {
                        self.statusLine = PlatinumForm.friendlyError(error)
                        ana?.requestFailed(error, session: session, machine: machine)
                    }
                }
                if self.streamGeneration == gen {
                    self.isStreaming = false
                    self.txLevel = 0
                    self.rxLevel = 0
                }
            }
        }
    }

    /// Closes the window. The microphone must not go on without it.
    func close() {
        stop()
        isOpen = false
    }

    /// Stop any active audio stream and release host audio devices.
    func stop() {
        streamGeneration &+= 1
        streamTask?.cancel()
        streamTask = nil
        devices.stopCapture()
        devices.stopPlayback()
        if isStreaming {
            isStreaming = false
            txLevel = 0
            rxLevel = 0
            statusLine = "Stopped."
        }
    }

    private func startDemoPreview(for machine: ANALabMachine) {
        stop()
        streamGeneration &+= 1
        let gen = streamGeneration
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
            if self.streamGeneration == gen {
                self.isStreaming = false
                self.txLevel = 0
                self.rxLevel = 0
                self.statusLine = "Demo audio session finished (\(self.packetsSent) pkts)."
            }
        }
    }

}
