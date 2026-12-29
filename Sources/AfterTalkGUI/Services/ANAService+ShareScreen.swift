// ANAService+ShareScreen.swift
// AfterTalkGUI
//
// MainActor Share Screen state & streaming controller for `ANAService`, allowing users to
// broadcast a real enumerated host Display, a specific host Window (`ScreenCaptureKit` on
// macOS, Wayland `grim` PPM / X11 persistent `ffmpeg x11grab` on Linux), another live
// observed Classic Mac's framebuffer, or a PNG/PPM image file onto a selected Classic Mac
// via authentic ANA 4.0 / ARD 1.x Share Screen (`0x23 sub=4` + `0x03` + `0x05` ARQ).

import Foundation
import SwiftImGui
import AppleNetworkAssistant

/// Source selection for the Classic Mac OS 9 Platinum Share Screen dialog.
enum ANAShareScreenSourceKind: Int32, CaseIterable {
    /// Capture and broadcast a real enumerated host display (`Display`).
    case hostDisplay = 0
    /// Capture and broadcast a real enumerated host application window (`Window`).
    case hostWindow = 1
    /// Re-broadcast another open Classic Mac Remote Screen window's live framebuffer (`Active Remote Screen`).
    case activeRemoteScreen = 2
    /// Load and project a PNG or binary PPM image file (`Image File...`).
    case imageFile = 3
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

    /// Selected screen source (`0` = Display, `1` = Window, `2` = Active Remote Screen, `3` = Image File).
    @State var sourceKindRaw: Int32 = 0
    /// Enumerated host displays shown in the Display dropdown.
    var availableDisplays: [ANAHostDisplay] = []
    /// Enumerated visible host windows shown in the Window dropdown.
    var availableWindows: [ANAHostWindow] = []
    /// Selected index into `availableDisplays`.
    @State var selectedDisplayIndex: Int32 = 0
    /// Selected index into `availableWindows`.
    @State var selectedWindowIndex: Int32 = 0
    /// Whether async host source enumeration is currently running.
    var isRefreshingSources: Bool = false
    /// Whether OS screen capture permission is currently granted.
    var capturePermissionGranted: Bool = true
    /// Active native capture backend description (e.g. `"ScreenCaptureKit"`, `"Wayland (grim/sway)"`).
    var captureBackendName: String = ""

    /// Selected PNG/PPM file path when `sourceKind == .imageFile`.
    @State var imageFilePath: String = ""
    /// Selected remote window index when `sourceKind == .activeRemoteScreen`.
    @State var remoteWindowIndex: Int32 = 0
    /// Selected encoding quality (`0` = Auto, `1` = Thousands 16-bit Tiles, `2` = 256 Colors 8-bit Classic).
    @State var qualityIndex: Int32 = 0
    /// Selected frame rate index (`0` = 2 fps, `1` = 5 fps, `2` = 10 fps, `3` = 15 fps).
    @State var fpsIndex: Int32 = 1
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
    var activeCaptureStream: ANAHostCaptureStream?
    var shareTask: Task<Void, Never>?
    var shareGeneration: UInt64 = 0
    var sourceRefreshTask: Task<Void, Never>?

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
        case 0: return 2.0
        case 2: return 10.0
        case 3: return 15.0
        default: return 5.0
        }
    }

    var selectedDisplay: ANAHostDisplay? {
        guard !availableDisplays.isEmpty else { return nil }
        let idx = max(0, min(availableDisplays.count - 1, Int(selectedDisplayIndex)))
        return availableDisplays[idx]
    }

    var selectedWindow: ANAHostWindow? {
        guard !availableWindows.isEmpty else { return nil }
        let idx = max(0, min(availableWindows.count - 1, Int(selectedWindowIndex)))
        return availableWindows[idx]
    }
}

extension ANAService {
    /// Open the Classic Mac OS 9 Platinum Share Screen dialog for `machine` and refresh
    /// real host displays & visible windows asynchronously.
    func openShareScreenDialog(for machine: ANALabMachine) {
        shareScreen.targetMachineID = machine.id
        shareScreen.targetMachineName = machine.endpoint.name
        shareScreen.errorMessage = ""
        shareScreen.showModal = true

        if isDemoMode {
            seedDemoShareScreenSources()
        } else {
            if shareScreen.availableDisplays.isEmpty {
                shareScreen.availableDisplays = ANAHostScreenCapture.listDisplays()
            }
            refreshShareScreenSources()
        }
    }

    /// Populate clean deterministic demo displays & windows for screenshot QA (no personal host windows leaked).
    func seedDemoShareScreenSources() {
        shareScreen.availableDisplays = [
            ANAHostDisplay(index: 1, name: "Main Display (2560×1440)", width: 2560, height: 1440, nativeID: "1", isPrimary: true),
            ANAHostDisplay(index: 2, name: "Studio Display (5120×2880)", width: 5120, height: 2880, nativeID: "2", x: 2560, y: 0, isPrimary: false),
        ]
        shareScreen.availableWindows = [
            ANAHostWindow(id: "401", windowID: 401, title: "Classic Mac Lab Slides", appName: "Keynote", x: 120, y: 80, width: 1280, height: 800, displayIndex: 1),
            ANAHostWindow(id: "402", windowID: 402, title: "Macintosh HD", appName: "Finder", x: 200, y: 120, width: 900, height: 640, displayIndex: 1),
            ANAHostWindow(id: "403", windowID: 403, title: "Inside AppleTalk Notes", appName: "TextEdit", x: 340, y: 160, width: 820, height: 600, displayIndex: 1),
        ]
        shareScreen.selectedDisplayIndex = 0
        shareScreen.selectedWindowIndex = 0
        shareScreen.capturePermissionGranted = true
        shareScreen.captureBackendName = "ScreenCaptureKit"
        shareScreen.isRefreshingSources = false
    }

    /// Refresh available host displays & visible windows off the main actor via `ANAHostScreenCapture`.
    func refreshShareScreenSources() {
        if isDemoMode {
            seedDemoShareScreenSources()
            return
        }
        shareScreen.sourceRefreshTask?.cancel()
        shareScreen.isRefreshingSources = true
        shareScreen.sourceRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let sources = try await ANAHostScreenCapture.listCaptureSources()
                guard !Task.isCancelled else { return }
                self.shareScreen.availableDisplays = sources.displays
                self.shareScreen.availableWindows = sources.windows
                self.shareScreen.capturePermissionGranted = sources.permissionGranted
                self.shareScreen.captureBackendName = sources.backend
                if self.shareScreen.selectedDisplayIndex >= Int32(sources.displays.count) {
                    self.shareScreen.selectedDisplayIndex = 0
                }
                if self.shareScreen.selectedWindowIndex >= Int32(sources.windows.count) {
                    self.shareScreen.selectedWindowIndex = 0
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.shareScreen.errorMessage = PlatinumForm.friendlyError(error)
            }
            self.shareScreen.isRefreshingSources = false
        }
    }

    /// Start sharing the chosen source (`Display`, `Window`, `Active Remote Screen`, or `Image File...`)
    /// to `machine`, prompting for authentication first when no live session exists.
    func startShareScreen(for machine: ANALabMachine, useHelper: Bool) {
        let state = shareScreen
        state.errorMessage = ""

        // Validate source before authenticating or starting the session on the Classic Mac.
        switch state.sourceKind {
        case .hostDisplay:
            if !state.capturePermissionGranted {
                _ = ANAHostScreenCapture.requestPermission()
                state.errorMessage = "Screen Recording permission is required. Enable AfterTalk in System Settings and click Refresh."
                return
            }
            guard state.selectedDisplay != nil || !ANAHostScreenCapture.listDisplays().isEmpty else {
                state.errorMessage = "No host displays available. Click Refresh or choose Image File."
                return
            }

        case .hostWindow:
            if !state.capturePermissionGranted {
                _ = ANAHostScreenCapture.requestPermission()
                state.errorMessage = "Screen Recording permission is required to capture windows. Enable AfterTalk in System Settings and click Refresh."
                return
            }
            guard state.selectedWindow != nil else {
                state.errorMessage = "Choose a visible window to share (or click Refresh)."
                return
            }

        case .activeRemoteScreen:
            let sources = shareableRemoteSourceWindows(excludingMachineID: machine.id)
            guard !sources.isEmpty else {
                state.errorMessage = "Open another remote screen window first, or choose Display / Window / Image File."
                return
            }

        case .imageFile:
            let path = state.imageFilePath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else {
                state.errorMessage = "Choose a PNG or PPM image file to share."
                return
            }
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
                framesSent: 12,
                packetsSent: 48,
                bytesSent: 54_280,
                dirtyRegionsEncoded: 312,
                cacheHits: 18,
                acksReceived: 12,
                nacksReceived: 0,
                retransmissions: 0,
                clientLeft: false,
                isActive: true
            )
            state.statusSummary = "Sharing to \"\(machine.endpoint.name)\" (640×480, 12 frames)"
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
        state.shareGeneration &+= 1
        state.activeCaptureStream?.stop()
        state.activeCaptureStream = nil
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
        let selectedDisplay = state.selectedDisplay
        let selectedWindow = state.selectedWindow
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

        state.shareGeneration &+= 1
        let gen = state.shareGeneration
        state.shareTask = Task { @MainActor [weak self, weak machine] in
            guard let self, let machine else { return }
            var localShare: ANAShareScreenSession?
            var localCapture: ANAHostCaptureStream?
            do {
                switch sourceKind {
                case .hostDisplay, .hostWindow:
                    let captureTarget: ANAHostCaptureTarget
                    let sourceDims: (width: Int, height: Int)?
                    if sourceKind == .hostWindow, let win = selectedWindow {
                        captureTarget = .windowID(win.id)
                        sourceDims = (win.width > 0 && win.height > 0) ? (win.width, win.height) : nil
                    } else if let disp = selectedDisplay {
                        captureTarget = disp.nativeID.isEmpty ? .display(index: disp.index) : .displayNamed(disp.nativeID)
                        sourceDims = (disp.width > 0 && disp.height > 0) ? (disp.width, disp.height) : nil
                    } else {
                        captureTarget = .display(index: 1)
                        sourceDims = nil
                    }

                    let share = try await session.startShareScreen(
                        options: options,
                        sourceSize: sourceDims
                    )
                    localShare = share
                    guard !Task.isCancelled, self.shareScreen.shareGeneration == gen else {
                        await share.stop()
                        return
                    }
                    self.shareScreen.shareSession = share

                    let captureConfig = ANAHostCaptureConfiguration(
                        target: captureTarget,
                        maxWidth: options.scaleToFit ? share.targetWidth : nil,
                        maxHeight: options.scaleToFit ? share.targetHeight : nil,
                        framesPerSecond: options.framesPerSecond,
                        showsCursor: true,
                        queueDepth: 3
                    )
                    let captureStream = try await ANAHostScreenCapture.startStream(configuration: captureConfig)
                    localCapture = captureStream
                    guard !Task.isCancelled, self.shareScreen.shareGeneration == gen else {
                        captureStream.stop()
                        await share.stop()
                        return
                    }
                    self.shareScreen.activeCaptureStream = captureStream

                    let targetName = machine.endpoint.name
                    try await share.stream(from: captureStream) { [weak self] s in
                        await MainActor.run {
                            guard let self, self.shareScreen.shareGeneration == gen else { return }
                            self.shareScreen.activeStats = s
                            self.shareScreen.statusSummary =
                                "Sharing to \"\(targetName)\" (\(s.targetWidth)×\(s.targetHeight), \(s.framesSent) frames)"
                        }
                    }

                    await share.stop()
                    self.finishShareScreenCleanup(session: share, machine: machine)

                case .imageFile:
                    let firstImage = try ANAHostScreenCapture.loadImageFile(at: imagePath)
                    let share = try await session.startShareScreen(
                        options: options,
                        sourceSize: (firstImage.width, firstImage.height)
                    )
                    localShare = share
                    guard !Task.isCancelled, self.shareScreen.shareGeneration == gen else {
                        await share.stop()
                        return
                    }
                    self.shareScreen.shareSession = share
                    _ = try await share.sendFrame(firstImage, forceKeyFrame: true)

                    var lastKeepalive = ContinuousClock.now
                    while !Task.isCancelled && self.shareScreen.shareGeneration == gen {
                        guard await share.active else { break }
                        let s = await share.stats
                        guard !Task.isCancelled, self.shareScreen.shareGeneration == gen else { break }
                        self.shareScreen.activeStats = s
                        self.shareScreen.statusSummary =
                            "Sharing image to \"\(machine.endpoint.name)\" (\(s.targetWidth)×\(s.targetHeight))"
                        try await Task.sleep(for: .milliseconds(500))
                        guard !Task.isCancelled, self.shareScreen.shareGeneration == gen else { break }
                        guard await share.active else { break }
                        if ContinuousClock.now - lastKeepalive >= .seconds(5) {
                            try? await share.sendKeepalive()
                            lastKeepalive = ContinuousClock.now
                        }
                    }
                    await share.stop()
                    self.finishShareScreenCleanup(session: share, machine: machine)

                case .activeRemoteScreen:
                    guard let winID = sourceRemoteWindowID,
                          let srcWin = self.remoteWindows.first(where: { $0.id == winID }),
                          let fb = srcWin.framebuffer else {
                        throw ANAHostCaptureError.captureFailed("Selected remote screen is no longer open.")
                    }
                    let firstImage = try ANARGBAImage(framebuffer: fb)
                    let share = try await session.startShareScreen(
                        options: options,
                        sourceSize: (firstImage.width, firstImage.height)
                    )
                    localShare = share
                    guard !Task.isCancelled, self.shareScreen.shareGeneration == gen else {
                        await share.stop()
                        return
                    }
                    self.shareScreen.shareSession = share
                    _ = try await share.sendFrame(firstImage, forceKeyFrame: true)

                    let interval = Duration.milliseconds(max(33, Int((1000.0 / options.framesPerSecond).rounded())))
                    var lastKeepalive = ContinuousClock.now
                    while !Task.isCancelled && self.shareScreen.shareGeneration == gen {
                        guard await share.active else { break }
                        let s = await share.stats
                        guard !Task.isCancelled, self.shareScreen.shareGeneration == gen else { break }
                        self.shareScreen.activeStats = s
                        self.shareScreen.statusSummary =
                            "Sharing to \"\(machine.endpoint.name)\" (\(s.targetWidth)×\(s.targetHeight), \(s.framesSent) frames)"
                        try await Task.sleep(for: interval)
                        guard !Task.isCancelled, self.shareScreen.shareGeneration == gen else { break }
                        guard await share.active else { break }
                        guard let curWin = self.remoteWindows.first(where: { $0.id == winID && $0.isOpen }),
                              let curFB = curWin.framebuffer else {
                            break
                        }
                        let next = try ANARGBAImage(framebuffer: curFB)
                        let sent = try await share.sendFrame(next)
                        if sent == 0 && ContinuousClock.now - lastKeepalive >= .seconds(5) {
                            try? await share.sendKeepalive()
                            lastKeepalive = ContinuousClock.now
                        }
                    }
                    await share.stop()
                    self.finishShareScreenCleanup(session: share, machine: machine)
                }
            } catch is CancellationError {
                localCapture?.stop()
                if let localShare {
                    await localShare.stop()
                }
            } catch {
                localCapture?.stop()
                if let localShare {
                    await localShare.stop()
                }
                guard self.shareScreen.shareGeneration == gen else { return }
                self.shareScreen.activeCaptureStream?.stop()
                self.shareScreen.activeCaptureStream = nil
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

    private func finishShareScreenCleanup(session share: ANAShareScreenSession, machine: ANALabMachine) {
        if shareScreen.shareSession === share {
            shareScreen.activeCaptureStream = nil
            shareScreen.shareSession = nil
            shareScreen.isSharing = false
            shareScreen.activeTargetMachineID = nil
            shareScreen.activeTargetName = ""
            shareScreen.statusSummary = ""
            machine.statusText = machine.activeSession != nil ? "Connected" : "Available"
        }
    }
}
