// RemoteControlCaptureControls.swift
// AfterTalkGUI
//
// Shared Remote Control capture controller (`RemoteScreenCaptureState`) and pure
// SwiftImGui Classic Mac OS 9 Platinum controls (`RemoteCaptureAndKeysStrip`,
// `RemoteRecordingIndicator`, `RemoteKeysMenuButton`) reused by both
// `TimbuktuRemoteScreenView` and `ANARemoteScreenView`.
//
// Strictly follows Classic Mac OS 8/9 Appearance Manager / Platinum HIG:
// - Standard beveled Platinum chrome, crisp pixel-drawn red recording LED + Charcoal
//   elapsed timer (zero modern web pills/badges/cards), and authentic CDEF 12/23
//   `Keys ▾` popup menu.
// - Zero `#if os(WASI)` guards (export flows through `PlatformBridge.exportFile`).
// - Zero direct `ImGui.` API calls (pure declarative SwiftImGui components).

import Foundation
import CImGui
import SwiftImGui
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

    /// Wall-clock start time of the current recording (for the `m:ss` elapsed timer).
    var recordingStartTime: Date?

    /// Number of frames accepted into the active recording so far.
    var recordedFrameCount: Int = 0

    /// Concise single-line feedback for the window's existing status strip (no layout shift).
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
                    guard let self, self.isRecording else { return }
                    self.recordedFrameCount = stats.submittedFrames
                    if stats.reachedLimit {
                        self.statusText = "Recording limit reached — click Stop to save"
                    }
                }
            }
        }
    }

    /// Encodes the current 1× native framebuffer directly to lossless PNG and exports it
    /// via `PlatformBridge.exportFile` (native Save panel or WASI browser download).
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
        let saved = PlatformBridge.exportFile(
            title: "Save Screenshot",
            defaultName: defaultName,
            data: pngData
        )
        if saved {
            statusText = "Saved PNG (\(snap.width)×\(snap.height))"
        }
        return saved
    }

    /// Starts or stops live animated GIF89a screen recording.
    ///
    /// Starting immediately captures the current framebuffer as keyframe 0; stopping
    /// finalizes LZW compression off Swift's cooperative thread pool and opens the
    /// platform Save dialog / browser download.
    func toggleRecording(computerName: String) {
        if isFinalizingRecording { return }

        if isRecording {
            stopRecordingAndExport(computerName: computerName)
        } else {
            startRecording()
        }
    }

    /// Begins a new live GIF89a recording session if a framebuffer is available.
    func startRecording() {
        guard !isRecording, !isFinalizingRecording else { return }
        guard let snap = latestSnapshot else {
            statusText = "No screen frame yet"
            return
        }
        let session = RemoteGIFRecordingSession()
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
        guard isRecording else { return }
        isRecording = false
        demoFixedElapsedSeconds = nil
        recordingStartTime = nil

        guard let activeRecorder = recorder else {
            return
        }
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
            let saved = PlatformBridge.exportFile(
                title: "Save Screen Recording",
                defaultName: defaultName,
                data: gifData
            )
            if saved {
                let kb = max(1, (gifData.count + 512) / 1024)
                self.statusText = "Saved GIF (\(capturedFrames)f, \(kb) KB)"
            } else {
                self.statusText = "Recording cancelled"
            }
        }
    }

    /// Cancels any active recording cleanly (called when disconnecting or closing the window).
    func cancelRecording() {
        recorder?.cancel()
        recorder = nil
        isRecording = false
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

// MARK: - Classic Mac Platinum Recording Indicator (`● 0:12`)

/// Compact, period-authentic Classic Mac OS 9 Platinum recording LED + elapsed timer.
///
/// Renders a crisp pixel-drawn red LED (dark rim + Classic Mac red fill + 1px top-left
/// specular highlight) alongside Charcoal `m:ss` text — zero modern web rounded pills or
/// tinted background banners.
@MainActor
struct RemoteRecordingIndicator: Screen {
    let elapsedText: String

    @UIBuilder var body: Void {
        let frameH = UI.frameHeight
        let dotBox: Float = 10
        let origin = UI.cursorPos
        let dotOffsetY = max(0, ((frameH - dotBox) * 0.5).rounded())

        SetCursorPosY(origin.y + dotOffsetY)
        Canvas(width: dotBox, height: dotBox) { dl, rect in
            let cx = floorf((rect.minX + rect.maxX) * 0.5)
            let cy = floorf((rect.minY + rect.maxY) * 0.5)
            let rimCol: ImU32  = UI.isDarkMode ? IM_COL32(0x44, 0x00, 0x00, 0xFF) : IM_COL32(0x66, 0x00, 0x00, 0xFF)
            let fillCol: ImU32 = IM_COL32(0xCC, 0x00, 0x00, 0xFF)
            let specCol: ImU32 = IM_COL32(0xFF, 0x88, 0x88, 0xFF)
            // Classic pixel-crisp 8px LED circle with 1px specular glint
            dl.pointee.AddCircleFilled(ImVec2(cx, cy), 4.2, rimCol, 12)
            dl.pointee.AddCircleFilled(ImVec2(cx, cy), 3.2, fillCol, 12)
            dl.pointee.AddRectFilled(ImVec2(cx - 2, cy - 2), ImVec2(cx - 1, cy - 1), specCol, 0, 0)
        }
        SameLine(spacing: 4)
        SetCursorPosY(origin.y)
        Text(elapsedText).alignTextToFramePadding()
    }
}

// MARK: - Classic Mac Platinum `Keys ▾` Special Key Popup Button

/// Classic Mac OS 9 Appearance Manager CDEF 23/12 push-menu button (`Keys ▾`) that opens
/// the shared special-key combinations menu (`Cmd+Shift+3`, `Cmd+Shift+4`, `Cmd+Opt+Esc`,
/// `Cmd+Power`, `Cmd+Tab`, `Help`, `Clear`, `Forward Delete`, and `F1`–`F15`).
@MainActor
struct RemoteKeysMenuButton: Screen {
    let id: String
    let popupID: String
    let width: Float
    let enabled: Bool
    let openTrigger: Binding<Bool>
    let onSendKeyCombo: (ClassicMacSpecialKeyCombo) -> Void

    @UIBuilder var body: Void {
        let btnH = UI.frameHeight
        let btnOrigin = UI.cursorScreenPos
        let isActiveWindow = PlatinumIsWindowActive()
        let popupAnchor = ImVec2(btnOrigin.x + width, btnOrigin.y + btnH + 2)
        let nativePopupAnchor = ImVec2(btnOrigin.x, btnOrigin.y + btnH + 2)

        TapArea(id, size: ImVec2(width, btnH), navFocusable: enabled) { [self] in
            Canvas(width: width, height: btnH) { dl, rect in
                let l = Int32(rect.minX.rounded())
                let t = Int32(rect.minY.rounded())
                let r = Int32(rect.maxX.rounded())
                let b = Int32(rect.maxY.rounded())
                let effectiveActive = isActiveWindow && enabled
                platinum_draw_push_button(dl, l, t, r, b, effectiveActive, false, false)

                // Center `"Keys"` + 5px gap + 7x4 CDEF 12 downward disclosure triangle inside button
                let label = "Keys"
                let textSize = UI.calcTextSize(label)
                let arrowW: Float = 7
                let gap: Float = 5
                let contentW = textSize.x + gap + arrowW
                let startX = (rect.minX + (width - contentW) * 0.5).rounded()
                let textY = (rect.minY + (btnH - textSize.y) * 0.5 - 0.5).rounded()

                let isDark = UI.isDarkMode
                let textCol: ImU32
                if !effectiveActive {
                    textCol = isDark ? IM_COL32(0x78, 0x78, 0x82, 0xFF) : IM_COL32(0x7F, 0x7F, 0x7F, 0xFF)
                } else {
                    textCol = isDark ? IM_COL32(0xEC, 0xEC, 0xF2, 0xFF) : IM_COL32(0x00, 0x00, 0x00, 0xFF)
                }

                let fontSize = UI.fontSize
                if let font = AppFonts.charcoal {
                    label.withCString { cstr in
                        CImGui_DrawListAddText(dl, font, fontSize, startX, textY, textCol, cstr)
                    }
                }

                let arrowLeft = Int32((startX + textSize.x + gap).rounded())
                let arrowTop = Int32((rect.minY + (btnH - 4.0) * 0.5).rounded())
                platinum_draw_popup_arrow(
                    dl,
                    arrowLeft,
                    arrowTop,
                    arrowLeft + 6,
                    arrowTop + 4,
                    3,
                    true,
                    effectiveActive,
                    false
                )
            }
        }
        .onTap { [self] in
            if enabled {
                OpenPopup.now(popupID, anchor: nativePopupAnchor)
            }
        }
        .tooltip(enabled ? "Send Classic Mac Special Keys" : "Switch to Control Mode to send special keys")

        if openTrigger.value {
            let _ = {
                openTrigger.value = false
                OpenPopup.now(popupID, anchor: nativePopupAnchor)
            }()
        }

        Popup(popupID, anchor: popupAnchor, pivot: ImVec2(1, 0)) { [self] in
            let systemCombos = ClassicMacSpecialKeyCombo.systemCombos
            ForEachIndex(systemCombos.indices) { i in
                let combo = systemCombos[i]
                MenuItem(combo.menuTitle, shortcut: combo.shortcutLegend, enabled: enabled) {
                    onSendKeyCombo(combo)
                }
            }
            Separator()
            let editingKeys = ClassicMacSpecialKeyCombo.editingKeys
            ForEachIndex(editingKeys.indices) { i in
                let combo = editingKeys[i]
                MenuItem(combo.menuTitle, shortcut: combo.shortcutLegend, enabled: enabled) {
                    onSendKeyCombo(combo)
                }
            }
            Separator()
            let functionKeys = ClassicMacSpecialKeyCombo.functionKeys
            Menu("Function Keys (F1–F15)", enabled: enabled) { [self] in
                ForEachIndex(functionKeys.indices) { i in
                    let combo = functionKeys[i]
                    MenuItem(combo.menuTitle, enabled: enabled) {
                        onSendKeyCombo(combo)
                    }
                }
            }
        }
    }
}

// MARK: - Unified Capture & Keys Toolbar Cluster

/// Reusable Platinum toolbar cluster exposing 1× PNG `Screenshot`, animated GIF89a
/// `Record` / `● m:ss Stop`, and the `Keys ▾` special-key menu for both Timbuktu Pro
/// and Apple Network Assistant (ANA/ARD) Remote Control windows.
@MainActor
struct RemoteCaptureAndKeysStrip: Screen {
    static let screenshotButtonWidth: Float = 84
    static let recordButtonWidth: Float = 64
    static let stopButtonWidth: Float = 50
    static let savingButtonWidth: Float = 72
    static let keysButtonWidth: Float = 66
    static let itemSpacing: Float = 6

    let windowKey: String
    let computerName: String
    let capture: RemoteScreenCaptureState
    let canSendKeys: Bool
    let onSendKeyCombo: (ClassicMacSpecialKeyCombo) -> Void

    /// Computes the exact horizontal width of this cluster so parent toolbars can
    /// right-align it cleanly without overlapping left-aligned controls.
    static func totalWidth(capture: RemoteScreenCaptureState) -> Float {
        let midW: Float
        if capture.isRecording {
            let timerW = UI.calcTextSize(capture.formattedElapsedTime()).x
            // 10px LED + 4px gap + timer + 6px gap + Stop button
            midW = 10 + 4 + timerW + itemSpacing + stopButtonWidth
        } else if capture.isFinalizingRecording {
            midW = savingButtonWidth
        } else {
            midW = recordButtonWidth
        }
        return screenshotButtonWidth + itemSpacing + midW + itemSpacing + keysButtonWidth
    }

    @UIBuilder var body: Void {
        let rowY = UI.cursorPos.y

        BeginDisabled(!capture.hasFramebuffer) { [self] in
            Button("Screenshot", size: ImVec2(Self.screenshotButtonWidth, 0)) { [self] in
                _ = capture.saveScreenshot(computerName: computerName)
            }
            .tooltip("Save 1× Screenshot (PNG) — ⌘⇧S")
        }

        SameLine(spacing: Self.itemSpacing)
        SetCursorPosY(rowY)
        if capture.isRecording {
            RemoteRecordingIndicator(elapsedText: capture.formattedElapsedTime())
            SameLine(spacing: Self.itemSpacing)
            SetCursorPosY(rowY)
            Button("Stop", size: ImVec2(Self.stopButtonWidth, 0)) { [self] in
                capture.toggleRecording(computerName: computerName)
            }
            .tooltip("Stop Recording & Save Animated GIF — ⌘⇧R")
        } else if capture.isFinalizingRecording {
            BeginDisabled(true) {
                Button("Saving...", size: ImVec2(Self.savingButtonWidth, 0)) {}
            }
        } else {
            BeginDisabled(!capture.hasFramebuffer) { [self] in
                Button("Record", size: ImVec2(Self.recordButtonWidth, 0)) { [self] in
                    capture.toggleRecording(computerName: computerName)
                }
                .tooltip("Record Animated GIF — ⌘⇧R")
            }
        }

        SameLine(spacing: Self.itemSpacing)
        SetCursorPosY(rowY)
        RemoteKeysMenuButton(
            id: "##remote_keys_btn_\(windowKey)",
            popupID: "##remote_keys_popup_\(windowKey)",
            width: Self.keysButtonWidth,
            enabled: canSendKeys,
            openTrigger: capture.$demoOpenKeysMenu,
            onSendKeyCombo: onSendKeyCombo
        )
    }
}
