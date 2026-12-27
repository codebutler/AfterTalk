// ANAService+ShareScreen.swift
// AfterTalkGUI
//
// MainActor Share Screen state & streaming controller for `ANAService`, allowing users to
// broadcast the local host screen, a PNG image file, or another live observed Classic Mac's
// framebuffer onto a selected Classic Mac via authentic ANA 4.0 / ARD 1.x Share Screen
// (`0x23 sub=4` + `0x03` + `0x05` ARQ).

import Foundation
import SwiftImGui
import AppleNetworkAssistant

/// Source selection for the Classic Mac OS 9 Platinum Share Screen dialog.
enum ANAShareScreenSourceKind: Int32, CaseIterable {
    /// Capture and broadcast the local host display (`This Screen`).
    case hostDisplay = 0
    /// Load and project a PNG image file (`Image File…`).
    case imageFile = 1
    /// Re-broadcast another open Classic Mac Remote Screen window's live framebuffer.
    case activeRemoteScreen = 2
}

/// Encapsulated Share Screen dialog & live broadcast state owned by `ANAService`.
@MainActor
final class ANAShareScreenGUIState {
    /// Whether the Share Screen Platinum modal dialog is open.
    @State var showModal: Bool = false
    /// Target machine ID currently configured in the Share Screen dialog.
    var targetMachineID: String?
    /// Target machine display name shown in `"Select a screen to share with \"...\""`.
    var targetMachineName: String = ""

    /// Selected screen source (`0` = This Screen, `1` = Image File, `2` = Active Remote Screen).
    @State var sourceKindRaw: Int32 = 0
    /// Selected PNG file path when `sourceKindRaw == 1`.
    @State var imageFilePath: String = ""
    /// Selected remote window index when `sourceKindRaw == 2`.
    @State var remoteWindowIndex: Int32 = 0
    /// Selected encoding quality (`0` = Auto, `1` = Thousands 16-bit Tiles, `2` = 256 Colors 8-bit Classic).
    @State var qualityIndex: Int32 = 0
    /// Selected frame rate index (`0` = 2 fps, `1` = 5 fps, `2` = 10 fps).
    @State var fpsIndex: Int32 = 0
    /// Scale source to fit the Classic Mac display bounds.
    @State var scaleToFit: Bool = true

    /// Live active sharing telemetry & control.
    var isSharing: Bool = false
    var activeTargetMachineID: String?
    var activeTargetName: String = ""
    var activeStats: ANAShareScreenStats?
    var statusSummary: String = ""
    var errorMessage: String = ""

    var shareSession: ANAShareScreenSession?
    var shareTask: Task<Void, Never>?

    var sourceKind: ANAShareScreenSourceKind {
        ANAShareScreenSourceKind(rawValue: sourceKindRaw) ?? .hostDisplay
    }

    var selectedEncodingMode: ANAShareScreenEncodingMode {
        switch qualityIndex {
        case 1: return .tile16Bit
        case 2: return .classic8Bit
        default: return .auto
        }
    }

    var selectedFPS: Double {
        switch fpsIndex {
        case 1: return 5.0
        case 2: return 10.0
        default: return 2.0
        }
    }
}

extension ANAService {
    /// Open the Classic Mac OS 9 Platinum Share Screen dialog for `machine`.
    func openShareScreenDialog(for machine: ANALabMachine) {
        shareScreen.targetMachineID = machine.id
        shareScreen.targetMachineName = machine.endpoint.name
        shareScreen.errorMessage = ""
        shareScreen.showModal = true
    }

    /// Start sharing the chosen source (`This Screen`, `Image File…`, or an open `Active Remote Screen`)
    /// to `machine`, prompting for authentication first when no live session exists.
    func startShareScreen(for machine: ANALabMachine, useHelper: Bool) {
        let state = shareScreen
        state.errorMessage = ""

        // Validate source before authenticating or closing dialog.
        switch state.sourceKind {
        case .imageFile:
            let path = state.imageFilePath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else {
                state.errorMessage = "Choose a PNG image file to share."
                return
            }
        case .activeRemoteScreen:
            let sources = shareableRemoteSourceWindows(excludingMachineID: machine.id)
            guard !sources.isEmpty else {
                state.errorMessage = "Open another remote screen window first, or choose This Screen / Image File."
                return
            }
        case .hostDisplay:
            break
        }

        if isDemoMode {
            state.isSharing = true
            state.activeTargetMachineID = machine.id
            state.activeTargetName = machine.endpoint.name
            state.activeStats = ANAShareScreenStats(
                sessionID: 0x0032,
                targetWidth: 640,
                targetHeight: 480,
                clientDisplayWidth: 640,
                clientDisplayHeight: 480,
                clientColorDepth: 16,
                encodingMode: state.selectedEncodingMode == .auto ? "tile16Bit" : state.selectedEncodingMode.rawValue,
                framesSent: 1,
                packetsSent: 12,
                bytesSent: 14_820,
                dirtyRegionsEncoded: 300,
                cacheHits: 0,
                acksReceived: 2,
                nacksReceived: 0,
                retransmissions: 0,
                clientLeft: false,
                isActive: true
            )
            state.statusSummary = "Sharing to \"\(machine.endpoint.name)\" (640×480, 1 frame)"
            machine.statusText = "Receiving Shared Screen"
            statusFeedback = "Sharing screen with \(machine.endpoint.name)."
            return
        }

        if machine.activeSession != nil {
            beginLiveShareScreen(for: machine)
        } else {
            promptPassword(for: machine, action: .shareScreen)
        }
    }

    /// Return open remote screen windows whose framebuffer can be re-broadcast to `excludingMachineID`.
    func shareableRemoteSourceWindows(excludingMachineID: String?) -> [ANARemoteScreenWindow] {
        remoteWindows.filter { $0.isOpen && $0.machineID != excludingMachineID && $0.framebuffer != nil }
    }

    /// Stop any active Share Screen broadcast cleanly.
    func stopShareScreen() {
        let state = shareScreen
        state.shareTask?.cancel()
        state.shareTask = nil
        let activeSession = state.shareSession
        state.shareSession = nil
        state.isSharing = false
        if let targetID = state.activeTargetMachineID,
           let machine = machines.first(where: { $0.id == targetID }),
           machine.statusText == "Receiving Shared Screen" {
            machine.statusText = machine.activeSession != nil ? "Connected" : "Available"
        }
        state.activeTargetMachineID = nil
        state.activeTargetName = ""
        state.activeStats = nil
        state.statusSummary = ""
        if let activeSession {
            Task { await activeSession.stop() }
        }
        statusFeedback = "Stopped sharing screen."
    }

    /// Launch the live async Share Screen streaming loop once `machine.activeSession` is authenticated.
    internal func beginLiveShareScreen(for machine: ANALabMachine) {
        guard let session = machine.activeSession else { return }
        stopShareScreen()

        let state = shareScreen
        let sourceKind = state.sourceKind
        let imagePath = state.imageFilePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let remoteIdx = Int(state.remoteWindowIndex)
        let options = ANAShareScreenOptions(
            mode: state.selectedEncodingMode,
            framesPerSecond: state.selectedFPS,
            scaleToFit: state.scaleToFit,
            preserveAspectRatio: true,
            letterbox: true,
            dither8Bit: true
        )

        state.isSharing = true
        state.activeTargetMachineID = machine.id
        state.activeTargetName = machine.endpoint.name
        state.errorMessage = ""
        state.statusSummary = "Connecting Share Screen to \"\(machine.endpoint.name)\"..."
        machine.statusText = "Receiving Shared Screen"

        let sourceRemoteWindowID: UUID? = {
            guard sourceKind == .activeRemoteScreen else { return nil }
            let sources = shareableRemoteSourceWindows(excludingMachineID: machine.id)
            guard !sources.isEmpty else { return nil }
            let clamped = max(0, min(sources.count - 1, remoteIdx))
            return sources[clamped].id
        }()

        state.shareTask = Task { @MainActor [weak self, weak machine] in
            guard let self, let machine else { return }
            do {
                let firstImage: ANARGBAImage
                switch sourceKind {
                case .imageFile:
                    firstImage = try ANAHostScreenCapture.loadImageFile(at: imagePath)
                case .hostDisplay:
                    firstImage = try await ANAHostScreenCapture.captureDisplay(displayIndex: 1)
                case .activeRemoteScreen:
                    guard let winID = sourceRemoteWindowID,
                          let srcWin = self.remoteWindows.first(where: { $0.id == winID }),
                          let fb = srcWin.framebuffer else {
                        throw ANAHostCaptureError.captureFailed("Selected remote screen is no longer open.")
                    }
                    firstImage = try ANARGBAImage(framebuffer: fb)
                }

                let share = try await session.startShareScreen(
                    options: options,
                    sourceSize: (firstImage.width, firstImage.height)
                )
                self.shareScreen.shareSession = share
                _ = try await share.sendFrame(firstImage, forceKeyFrame: true)

                let interval = Duration.milliseconds(max(33, Int((1000.0 / options.framesPerSecond).rounded())))
                var lastKeepalive = ContinuousClock.now

                while !Task.isCancelled {
                    let stillActive = await share.active
                    guard stillActive else { break }
                    let s = await share.stats
                    self.shareScreen.activeStats = s
                    self.shareScreen.statusSummary =
                        "Sharing to \"\(machine.endpoint.name)\" (\(s.targetWidth)×\(s.targetHeight), \(s.framesSent) frames)"

                    try await Task.sleep(for: interval)
                    guard !Task.isCancelled else { break }
                    let stillActiveAfterSleep = await share.active
                    guard stillActiveAfterSleep else { break }

                    switch sourceKind {
                    case .imageFile:
                        if ContinuousClock.now - lastKeepalive >= .seconds(5) {
                            try? await share.sendKeepalive()
                            lastKeepalive = ContinuousClock.now
                        }
                    case .hostDisplay:
                        let next = try await ANAHostScreenCapture.captureDisplay(displayIndex: 1)
                        let sent = try await share.sendFrame(next)
                        if sent == 0 && ContinuousClock.now - lastKeepalive >= .seconds(5) {
                            try? await share.sendKeepalive()
                            lastKeepalive = ContinuousClock.now
                        }
                    case .activeRemoteScreen:
                        guard let winID = sourceRemoteWindowID,
                              let srcWin = self.remoteWindows.first(where: { $0.id == winID && $0.isOpen }),
                              let fb = srcWin.framebuffer else {
                            break
                        }
                        let next = try ANARGBAImage(framebuffer: fb)
                        let sent = try await share.sendFrame(next)
                        if sent == 0 && ContinuousClock.now - lastKeepalive >= .seconds(5) {
                            try? await share.sendKeepalive()
                            lastKeepalive = ContinuousClock.now
                        }
                    }
                }

                await share.stop()
                if self.shareScreen.shareSession === share {
                    self.shareScreen.shareSession = nil
                    self.shareScreen.isSharing = false
                    self.shareScreen.activeTargetMachineID = nil
                    self.shareScreen.activeTargetName = ""
                    self.shareScreen.statusSummary = ""
                    machine.statusText = machine.activeSession != nil ? "Connected" : "Available"
                }
            } catch is CancellationError {
                // Clean cancellation handled by `stopShareScreen()`.
            } catch {
                self.shareScreen.errorMessage = PlatinumForm.friendlyError(error)
                self.shareScreen.isSharing = false
                self.shareScreen.shareSession = nil
                self.shareScreen.activeTargetMachineID = nil
                self.shareScreen.activeTargetName = ""
                self.shareScreen.statusSummary = ""
                machine.statusText = machine.activeSession != nil ? "Connected" : "Available"
            }
        }
    }
}
