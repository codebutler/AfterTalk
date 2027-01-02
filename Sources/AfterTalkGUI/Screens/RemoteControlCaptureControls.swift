// RemoteControlCaptureControls.swift
// AfterTalkGUI
//
// Shared Remote Control capture controller (`RemoteScreenCaptureState`) and pure
// SwiftImGui Classic Mac OS 9 Platinum single-row icon-only toolbar components
// reused by both `TimbuktuRemoteScreenView` and `ANARemoteScreenView`:
// - 2-segment icon-only Platinum bevel toggle (`Observe | Control`)
// - Crisp 16x16 icon-only Platinum bevel buttons (`Screenshot`, `Record` / pressed
//   `Stop 0:12`, `Keys ▾`, `Clipboard ▾`, and protocol tools) separated by clean 10pt group gaps
// - Full-width etched CDEF 21 bottom separation rule above the remote Mac display
//
// Strictly follows Classic Mac OS 8/9 Appearance Manager / Platinum HIG:
// - Zero `#if os(WASI)` guards (export flows through `PlatformBridge.exportFile`).
// - Zero direct `ImGui.` API calls (pure declarative SwiftImGui components).

import Foundation
import CImGui
import SwiftImGui
import ClassicMacFormats
import Utilities

// MARK: - Shared Per-Window Capture & Recording State

/// Owns the latest 1× native RGBA framebuffer snapshot and live animated GIF89a
/// recording session for a single Remote Control window (Timbuktu Pro or ANA/ARD).
@MainActor
final class RemoteScreenCaptureState {
    /// Latest 1× native-resolution framebuffer snapshot (zero scaling blur).
    private(set) var latestSnapshot: RemoteFramebufferSnapshot?

    /// True while live GIF screen recording is active.
    @State var isRecording: Bool = false

    /// True while finalizing the GIF89a stream off-thread before saving.
    @State var isFinalizingRecording: Bool = false

    /// True when a recording has stopped at its limit, until the user has read the alert and it is saved.
    private(set) var hasReachedLimit = false

    /// Opens ``RemoteRecordingLimitAlert``.
    @State var showLimitAlert: Bool = false

    /// Wall-clock start time of the current recording (for the `m:ss` elapsed timer).
    var recordingStartTime: Date?

    /// Number of frames accepted into the active recording so far.
    var recordedFrameCount: Int = 0

    /// Concise status string (tracked for MCP state / diagnostics; never rendered as footer bloat).
    @State var statusText: String = ""

    /// Deterministic QA trigger to open the `Keys ▾` popup menu during headless screenshot capture.
    @State var demoOpenKeysMenu: Bool = false

    /// Optional frozen elapsed duration used exclusively during deterministic screenshot QA.
    private var demoFixedElapsedSeconds: TimeInterval?

    /// Off-cooperative-pool GIF89a encoder session while recording.
    private var recorder: RemoteGIFRecordingSession?

    /// Whether a live 1× framebuffer is available for screenshot or recording.
    var hasFramebuffer: Bool { latestSnapshot != nil }

    /// Updates the cached 1× native framebuffer snapshot and, when actively recording,
    /// submits the frame asynchronously to the off-cooperative-pool GIF encoder.
    func updateFramebuffer(rgba: Data, width: Int, height: Int) {
        guard let snap = RemoteFramebufferSnapshot(width: width, height: height, rgba: rgba) else {
            return
        }
        latestSnapshot = snap

        if isRecording, let activeRecorder = recorder {
            activeRecorder.submitFrame(rgba: snap.rgba, width: snap.width, height: snap.height) { [weak self] stats in
                Task { @MainActor [weak self] in
                    guard let self, self.isRecording, self.recorder === activeRecorder else { return }
                    self.recordedFrameCount = stats.submittedFrames
                    if stats.reachedLimit {
                        self.isRecording = false
                        self.recordingStartTime = nil
                        self.hasReachedLimit = true
                        self.showLimitAlert = true
                        self.statusText = "Recording limit reached"
                    }
                }
            }
        }
    }

    /// Encodes the current 1× native framebuffer directly to lossless PNG and exports it
    /// via `PlatformBridge.exportFile` (native Save panel or WASI browser download).
    /// Returns `true` if the file is already written. On Linux the Save panel is still open then.
    @discardableResult
    func saveScreenshot(computerName: String) -> Bool {
        guard let snap = latestSnapshot else {
            statusText = "No screen frame yet"
            return false
        }
        guard let pngData = snap.encodePNG() else {
            statusText = "Screenshot encode failed"
            return false
        }
        let defaultName = RemoteScreenshotEncoder.defaultFilename(
            computerName: computerName,
            fileExtension: "png"
        )
        var isSaved = false
        PlatformBridge.exportFile(
            title: "Save Screenshot",
            defaultName: defaultName,
            data: pngData
        ) { [weak self] saved in
            isSaved = saved
            if saved { self?.statusText = "Saved PNG (\(snap.width)×\(snap.height))" }
        }
        return isSaved
    }

    /// Starts or stops live animated GIF89a screen recording.
    func toggleRecording(computerName: String) {
        if isFinalizingRecording { return }
        if isRecording || hasReachedLimit {
            stopRecordingAndExport(computerName: computerName)
        } else {
            startRecording()
        }
    }

    /// Begins a new live GIF89a recording session if a framebuffer is available.
    func startRecording(limits: RemoteGIFRecordingSession.Limits = .init()) {
        guard !isRecording, !hasReachedLimit, !isFinalizingRecording else { return }
        guard let snap = latestSnapshot else {
            statusText = "No screen frame yet"
            return
        }
        let session = RemoteGIFRecordingSession(limits: limits)
        recorder = session
        isRecording = true
        recordingStartTime = Date()
        demoFixedElapsedSeconds = nil
        recordedFrameCount = 1
        statusText = ""

        session.submitFrame(rgba: snap.rgba, width: snap.width, height: snap.height) { [weak self] stats in
            Task { @MainActor [weak self] in
                guard let self, self.isRecording else { return }
                self.recordedFrameCount = stats.submittedFrames
            }
        }
    }

    /// Finalizes the active GIF89a recording asynchronously and exports it via `PlatformBridge`.
    func stopRecordingAndExport(computerName: String) {
        guard isRecording || hasReachedLimit else { return }
        isRecording = false
        hasReachedLimit = false
        demoFixedElapsedSeconds = nil
        recordingStartTime = nil

        guard let activeRecorder = recorder else { return }
        recorder = nil
        isFinalizingRecording = true
        statusText = "Finalizing GIF..."
        let capturedFrames = max(1, recordedFrameCount)

        Task { @MainActor [weak self] in
            let gifData = await activeRecorder.finish()
            guard let self else { return }
            self.isFinalizingRecording = false
            guard let gifData, !gifData.isEmpty else {
                self.statusText = "Recording empty"
                return
            }
            let defaultName = RemoteScreenshotEncoder.defaultFilename(
                computerName: computerName,
                fileExtension: "gif"
            )
            PlatformBridge.exportFile(
                title: "Save Screen Recording",
                defaultName: defaultName,
                data: gifData
            ) { [weak self] saved in
                let kb = max(1, (gifData.count + 512) / 1024)
                self?.statusText = saved
                    ? "Saved GIF (\(capturedFrames)f, \(kb) KB)"
                    : "Recording not saved"
            }
        }
    }

    /// Cancels any active recording cleanly (called when disconnecting or closing the window).
    func cancelRecording() {
        recorder?.cancel()
        recorder = nil
        isRecording = false
        hasReachedLimit = false
        isFinalizingRecording = false
        recordingStartTime = nil
        demoFixedElapsedSeconds = nil
    }

    /// Formats elapsed recording time as Classic Mac `"m:ss"` (e.g. `"0:12"`).
    func formattedElapsedTime(now: Date = Date()) -> String {
        let elapsed: TimeInterval
        if let fixed = demoFixedElapsedSeconds {
            elapsed = max(0, fixed)
        } else if let start = recordingStartTime {
            elapsed = max(0, now.timeIntervalSince(start))
        } else {
            elapsed = 0
        }
        let totalSecs = Int(elapsed.rounded(.down))
        let mins = totalSecs / 60
        let secs = totalSecs % 60
        return secs < 10 ? "\(mins):0\(secs)" : "\(mins):\(secs)"
    }

    /// Seeds a deterministic active-recording visual state for headless Retina screenshot QA.
    func seedRecordingForScreenshot(elapsedSeconds: TimeInterval, frameCount: Int) {
        recorder?.cancel()
        recorder = nil
        isRecording = true
        isFinalizingRecording = false
        recordingStartTime = Date().addingTimeInterval(-elapsedSeconds)
        demoFixedElapsedSeconds = elapsedSeconds
        recordedFrameCount = frameCount
    }
}

/// Says that a recording has stopped at its limit, and then saves it.
@MainActor
struct RemoteRecordingLimitAlert: Screen {
    let windowKey: String
    let computerName: String
    let capture: RemoteScreenCaptureState

    @UIBuilder var body: Void {
        AlertModal(name: "Screen Recording###rc_limit_\(windowKey)", trigger: capture.$showLimitAlert) {
            Alert(
                icon: .caution,
                message: "The recording has stopped because it reached its limit.",
                detail: "A recording can have 600 pictures or 16 MB. You can save it now.",
                dismiss: { capture.stopRecordingAndExport(computerName: computerName) }
            )
        }
    }
}

// MARK: - Platinum Icon-Only Toolbar Metrics & Primitives

/// Shared geometry constants for the single-row Classic Mac OS 9 Platinum Remote Control toolbar.
enum RemoteToolbarMetrics {
    static let barHeight: Float = 28
    static let iconSize: Float = 16
    static let segmentWidth: Float = 32
    static let iconButtonWidth: Float = 32
    static let menuButtonWidth: Float = 42
    static let itemSpacing: Float = 2
    static let groupSpacing: Float = 10
    /// Horizontal/vertical toolbar strip insets matching `MainToolbarStrip`.
    static let stripPadX: Float = 6
    static let stripPadY: Float = 4
    /// Total height of the edge-to-edge Platinum toolbar strip above a sunken content well
    /// (`padY + barHeight + padY + 2pt` bottom bevel + recessed border lip).
    static let sunkenStripHeight: Float = barHeight + stripPadY * 2 + 2 // 38pt
}

/// One `32 x 28` icon button of the Remote Control toolbar.
@MainActor
struct RemoteToolbarIconButton: Screen {
    let id: String
    let icon: ImTextureID
    var disabledIcon: ImTextureID?
    var enabled = true
    var toggled = false
    let tooltip: String
    let action: () -> Void

    @UIBuilder var body: Void {
        PlatinumBevelButton(
            id,
            icon: icon,
            disabledIcon: disabledIcon,
            iconSize: RemoteToolbarMetrics.iconSize,
            enabled: enabled,
            size: ImVec2(RemoteToolbarMetrics.iconButtonWidth, RemoteToolbarMetrics.barHeight),
            toggled: toggled,
            tooltip: tooltip,
            action: action
        )
    }
}

/// Record button. While recording it stays pressed and shows a Stop icon with the elapsed time (`0:12`).
@MainActor
struct RemoteToolbarRecordButton: Screen {
    let id: String
    let computerName: String
    let capture: RemoteScreenCaptureState

    private static var timerFont: UnsafeMutablePointer<ImFont>? { AppFonts.charcoalSmall ?? AppFonts.charcoal }

    /// Width of this button now, so the toolbar can place the ones after it.
    static func width(capture: RemoteScreenCaptureState) -> Float {
        guard capture.isRecording else { return RemoteToolbarMetrics.iconButtonWidth }
        return max(58, PlatinumBevelButton.compactWidth(
            label: capture.formattedElapsedTime(),
            hasPopupArrow: false,
            font: timerFont
        ))
    }

    @UIBuilder var body: Void {
        let icons = SystemIconTextures.shared
        if capture.isRecording {
            PlatinumBevelButton(
                id,
                label: capture.formattedElapsedTime(),
                labelFont: Self.timerFont,
                icon: icons.remoteStop16,
                iconSize: RemoteToolbarMetrics.iconSize,
                size: ImVec2(Self.width(capture: capture), RemoteToolbarMetrics.barHeight),
                toggled: true,
                tooltip: "Stop Recording & Save Animated GIF (⌘⇧R)",
                action: { [self] in capture.toggleRecording(computerName: computerName) }
            )
        } else {
            RemoteToolbarIconButton(
                id: id,
                icon: icons.remoteRecord16,
                disabledIcon: icons.remoteRecord16Disabled,
                enabled: capture.hasFramebuffer && !capture.isFinalizingRecording,
                tooltip: capture.isFinalizingRecording
                    ? "Saving Animated GIF..."
                    : "Record Animated GIF (⌘⇧R)"
            ) { [self] in
                capture.toggleRecording(computerName: computerName)
            }
        }
    }
}

/// One `42 x 28` icon button with a menu of the Remote Control toolbar.
@MainActor
struct RemoteToolbarMenuButton: Screen {
    let id: String
    let icon: ImTextureID
    var disabledIcon: ImTextureID?
    var enabled = true
    let tooltip: String
    var openTrigger: Binding<Bool>?
    @UIBuilder let menu: () -> Void

    @UIBuilder var body: Void {
        PlatinumBevelButton(
            id,
            icon: icon,
            disabledIcon: disabledIcon,
            iconSize: RemoteToolbarMetrics.iconSize,
            enabled: enabled,
            size: ImVec2(RemoteToolbarMetrics.menuButtonWidth, RemoteToolbarMetrics.barHeight),
            tooltip: tooltip,
            openTrigger: openTrigger,
            menu: menu
        )
    }
}

// MARK: - Unified Single-Row Icon-Only Remote Control Platinum Toolbar

/// The toolbar of a window that shows another Mac's screen.
///
/// Single-row Classic Mac OS 9 Platinum icon-only toolbar shared by both
/// `TimbuktuRemoteScreenView` and `ANARemoteScreenView`:
///
/// `[Observe | Control]   [Screenshot] [Record/Stop 0:12]   [Keys ▾] [Clipboard ▾]   <tools>`
///
/// When `sunkenContentWell` is `true`, renders edge-to-edge directly on Platinum
/// window chrome with a flush CDEF 21 bottom lip (`yBevel` + `yBorder`) matching
/// `MainToolbarStrip`, transitioning seamlessly into a sunken content well below
/// with NO floating horizontal divider bar.
@MainActor
struct RemoteControlToolbarBar: Screen {
    let windowKey: String
    let totalWidth: Float
    let computerName: String
    let capture: RemoteScreenCaptureState
    let isControlMode: Bool
    let canControl: Bool
    let disabledControlTooltip: String
    let canSendKeys: Bool
    let sunkenContentWell: Bool
    let onSelectMode: (Bool) -> Void
    let onSendKeyCombo: (ClassicMacSpecialKeyCombo) -> Void
    // Clipboard dropdown callbacks
    let canPullClipboard: Bool
    let canPushClipboard: Bool
    let canTypeClipboard: Bool
    let canAutoSyncClipboard: Bool
    let autoSyncClipboard: Binding<Bool>
    let onPullClipboard: () -> Void
    let onPushClipboard: () -> Void
    let onTypeClipboard: () -> Void
    // Protocol-specific extra icon buttons (receives exact (x, y) cursor origin)
    let extraTools: (Float, Float) -> Void

    init(
        windowKey: String,
        totalWidth: Float,
        computerName: String,
        capture: RemoteScreenCaptureState,
        isControlMode: Bool,
        canControl: Bool,
        disabledControlTooltip: String = "Control Mode unavailable",
        canSendKeys: Bool,
        sunkenContentWell: Bool = false,
        onSelectMode: @escaping (Bool) -> Void,
        onSendKeyCombo: @escaping (ClassicMacSpecialKeyCombo) -> Void,
        canPullClipboard: Bool,
        canPushClipboard: Bool,
        canTypeClipboard: Bool,
        canAutoSyncClipboard: Bool,
        autoSyncClipboard: Binding<Bool>,
        onPullClipboard: @escaping () -> Void,
        onPushClipboard: @escaping () -> Void,
        onTypeClipboard: @escaping () -> Void,
        @UIBuilder extraTools: @escaping (Float, Float) -> Void
    ) {
        self.windowKey = windowKey
        self.totalWidth = totalWidth
        self.computerName = computerName
        self.capture = capture
        self.isControlMode = isControlMode
        self.canControl = canControl
        self.disabledControlTooltip = disabledControlTooltip
        self.canSendKeys = canSendKeys
        self.sunkenContentWell = sunkenContentWell
        self.onSelectMode = onSelectMode
        self.onSendKeyCombo = onSendKeyCombo
        self.canPullClipboard = canPullClipboard
        self.canPushClipboard = canPushClipboard
        self.canTypeClipboard = canTypeClipboard
        self.canAutoSyncClipboard = canAutoSyncClipboard
        self.autoSyncClipboard = autoSyncClipboard
        self.onPullClipboard = onPullClipboard
        self.onPushClipboard = onPushClipboard
        self.onTypeClipboard = onTypeClipboard
        self.extraTools = extraTools
    }

    private let nonScrollingChildFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    @UIBuilder var body: Void {
        if sunkenContentWell {
            let stripHeight = RemoteToolbarMetrics.sunkenStripHeight
            Child(
                "##rc_toolbar_strip_\(windowKey)",
                size: ImVec2(totalWidth, stripHeight),
                childFlags: 0,
                windowFlags: nonScrollingChildFlags
            ) { [self] in
                renderToolbarItems(
                    startX: RemoteToolbarMetrics.stripPadX,
                    rowY: RemoteToolbarMetrics.stripPadY
                )

                ToolbarEdge(width: totalWidth, stripHeight: stripHeight)
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(0, 0, 0, 0))
            .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(0, 0))
        } else {
            let rowY = UI.cursorPos.y
            let startX = UI.cursorPos.x
            renderToolbarItems(startX: startX, rowY: rowY)

            // Crisp 2px CDEF 21 etched Platinum bottom separation rule directly above the framebuffer
            SetCursorPos(ImVec2(startX, rowY + RemoteToolbarMetrics.barHeight + 5))
            Canvas(width: totalWidth, height: 2) { dl, rect in
                let l = Int32(rect.minX.rounded())
                let t = Int32(rect.minY.rounded())
                let r = Int32(rect.maxX.rounded())
                let b = Int32(rect.maxY.rounded())
                platinum_draw_separator(dl, l, t, r, b, true)
            }
            SetCursorPos(ImVec2(startX, rowY + RemoteToolbarMetrics.barHeight + 13))
        }
    }

    @UIBuilder private func renderToolbarItems(startX: Float, rowY: Float) -> Void {
        let icons = SystemIconTextures.shared
        let segTotalW = RemoteToolbarMetrics.segmentWidth * 2
        let groupGap = RemoteToolbarMetrics.groupSpacing
        let iconW = RemoteToolbarMetrics.iconButtonWidth
        let dropW = RemoteToolbarMetrics.menuButtonWidth
        let gap = RemoteToolbarMetrics.itemSpacing
        let recW = RemoteToolbarRecordButton.width(capture: capture)

        // Exact pixel X coordinates for every item (clean 10pt horizontal group spacers)
        let xMode  = startX
        let xShot  = xMode + segTotalW + groupGap
        let xRec   = xShot + iconW + gap
        let xKeys  = xRec + recW + groupGap
        let xClip  = xKeys + dropW + gap
        let xTools = xClip + dropW + groupGap

        // 1. Observe | Control 2-segment icon-only Platinum bevel toggle
        SetCursorPos(ImVec2(xMode, rowY))
        SegmentedControl(
            "##rc_mode_\(windowKey)",
            segmentSize: ImVec2(RemoteToolbarMetrics.segmentWidth, RemoteToolbarMetrics.barHeight),
            iconSize: RemoteToolbarMetrics.iconSize,
            segments: [
                SegmentedControl.Segment(
                    .icon(icons.remoteObserve16),
                    isSelected: !isControlMode,
                    tooltip: "Observe Mode (View Only)"
                ) { onSelectMode(false) },
                SegmentedControl.Segment(
                    .icon(canControl ? icons.remoteControlCursor16 : icons.remoteControlCursor16Disabled),
                    isSelected: isControlMode,
                    enabled: canControl,
                    tooltip: canControl ? "Control Mode (Mouse & Keyboard)" : disabledControlTooltip
                ) { onSelectMode(true) },
            ]
        )

        // 2. Capture group: 1× PNG Screenshot + Live GIF Record/Stop
        SetCursorPos(ImVec2(xShot, rowY))
        RemoteToolbarIconButton(
            id: "##rc_shot_\(windowKey)",
            icon: icons.remoteCamera16,
            disabledIcon: icons.remoteCamera16Disabled,
            enabled: capture.hasFramebuffer,
            tooltip: "Save 1× Screenshot (⌘⇧S)"
        ) { [self] in
            _ = capture.saveScreenshot(computerName: computerName)
        }

        SetCursorPos(ImVec2(xRec, rowY))
        RemoteToolbarRecordButton(
            id: "##rc_rec_\(windowKey)",
            computerName: computerName,
            capture: capture
        )

        // 3. Input & Clipboard dropdowns: Keys ▾ + Clipboard ▾
        SetCursorPos(ImVec2(xKeys, rowY))
        RemoteToolbarMenuButton(
            id: "##rc_keys_btn_\(windowKey)",
            icon: icons.remoteKeys16,
            disabledIcon: icons.remoteKeys16Disabled,
            enabled: canSendKeys,
            tooltip: canSendKeys ? "Send Special Key" : "Switch to Control Mode to send special keys",
            openTrigger: capture.$demoOpenKeysMenu
        ) { [self] in
            let systemCombos = ClassicMacSpecialKeyCombo.systemCombos
            ForEachIndex(systemCombos.indices) { i in
                let combo = systemCombos[i]
                MenuItem(combo.menuTitle, shortcut: combo.shortcutLegend, enabled: canSendKeys) {
                    onSendKeyCombo(combo)
                }
            }
            Separator()
            let editingKeys = ClassicMacSpecialKeyCombo.editingKeys
            ForEachIndex(editingKeys.indices) { i in
                let combo = editingKeys[i]
                MenuItem(combo.menuTitle, shortcut: combo.shortcutLegend, enabled: canSendKeys) {
                    onSendKeyCombo(combo)
                }
            }
            Separator()
            let functionKeys = ClassicMacSpecialKeyCombo.functionKeys
            Menu("Function Keys (F1–F15)", enabled: canSendKeys) { [self] in
                ForEachIndex(functionKeys.indices) { i in
                    let combo = functionKeys[i]
                    MenuItem(combo.menuTitle, enabled: canSendKeys) {
                        onSendKeyCombo(combo)
                    }
                }
            }
        }

        SetCursorPos(ImVec2(xClip, rowY))
        RemoteToolbarMenuButton(
            id: "##rc_clip_btn_\(windowKey)",
            icon: icons.remoteClipboard16,
            enabled: true,
            tooltip: "Clipboard"
        ) { [self] in
            MenuItem("Pull Clipboard from Mac", enabled: canPullClipboard) {
                onPullClipboard()
            }
            MenuItem("Push Clipboard to Mac", enabled: canPushClipboard) {
                onPushClipboard()
            }
            MenuItem("Type Clipboard as Keystrokes", enabled: canTypeClipboard) {
                onTypeClipboard()
            }
            Separator()
            MenuItem("Auto-Sync Clipboard", selected: autoSyncClipboard, enabled: canAutoSyncClipboard)
        }

        // 4. Protocol-specific icon tools (Timbuktu FlashNote; ANA Lock + Actions ▾)
        SetCursorPos(ImVec2(xTools, rowY))
        extraTools(xTools, rowY)
    }
}
