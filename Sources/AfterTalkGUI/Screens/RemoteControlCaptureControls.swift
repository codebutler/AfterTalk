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
                    guard let self, self.isRecording else { return }
                    self.recordedFrameCount = stats.submittedFrames
                    if stats.reachedLimit {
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

// MARK: - Platinum Icon-Only Toolbar Metrics & Primitives

/// Shared geometry constants for the single-row Classic Mac OS 9 Platinum Remote Control toolbar.
enum RemoteToolbarMetrics {
    static let barHeight: Float = 28
    static let iconSize: Float = 16
    static let segmentWidth: Float = 32
    static let iconButtonWidth: Float = 32
    static let dropdownButtonWidth: Float = 42
    static let itemSpacing: Float = 2
    static let groupSpacing: Float = 10
    /// Horizontal/vertical toolbar strip insets matching `MainToolbarStrip`.
    static let stripPadX: Float = 6
    static let stripPadY: Float = 4
    /// Total height of the edge-to-edge Platinum toolbar strip above a sunken content well
    /// (`padY + barHeight + padY + 2pt` bottom bevel + recessed border lip).
    static let sunkenStripHeight: Float = barHeight + stripPadY * 2 + 2 // 38pt
}

/// Authentic Classic Mac OS 9 Platinum 2-segment icon-only bevel toggle (`[Observe | Control]`).
///
/// Renders two fused `32 × 28pt` Platinum segments with a crisp shared 1px center seam,
/// recessed bevel + subtle Appearance Manager accent highlight on the active segment, and
/// 50% checkerboard disabled icon on the Control segment when a Timbuktu session is Observe-only.
@MainActor
struct RemoteObserveControlSegmentedToggle: Screen {
    let id: String
    let isControlMode: Bool
    let canControl: Bool
    let disabledControlTooltip: String
    let onSelectMode: (Bool) -> Void

    @UIBuilder var body: Void {
        let segW = RemoteToolbarMetrics.segmentWidth
        let totalW = segW * 2
        let height = RemoteToolbarMetrics.barHeight
        let iconSz = RemoteToolbarMetrics.iconSize
        let isDark = UI.isDarkMode
        let winActive = PlatinumIsWindowActive()
        let icons = SystemIconTextures.shared
        let accentU32 = UI.platinumHighlightU32()

        Group {
            let origin = UI.cursorPos
            Canvas(width: totalW, height: height) { dl, rect in
                let leftRect  = (rect.minX, rect.minY, rect.minX + segW, rect.maxY)
                let rightRect = (rect.minX + segW, rect.minY, rect.maxX, rect.maxY)

                Self.drawSegment(
                    dl: dl,
                    bounds: leftRect,
                    icon: icons.remoteObserve16,
                    iconSize: iconSz,
                    isSelected: !isControlMode,
                    isEnabled: true,
                    isLeftCap: true,
                    isDark: isDark,
                    winActive: winActive,
                    accentU32: accentU32
                )
                Self.drawSegment(
                    dl: dl,
                    bounds: rightRect,
                    icon: canControl ? icons.remoteControlCursor16 : icons.remoteControlCursor16Disabled,
                    iconSize: iconSz,
                    isSelected: isControlMode && canControl,
                    isEnabled: canControl,
                    isLeftCap: false,
                    isDark: isDark,
                    winActive: winActive,
                    accentU32: accentU32
                )
            }

            SetCursorPos(origin)
            TapArea("##\(id)_obs", size: ImVec2(segW, height))
                .onTap { onSelectMode(false) }
                .tooltip("Observe Mode (View Only)")

            SetCursorPos(ImVec2(origin.x + segW, origin.y))
            TapArea("##\(id)_ctl", size: ImVec2(segW, height), navFocusable: canControl)
                .onTap {
                    if canControl {
                        onSelectMode(true)
                    }
                }
                .tooltip(canControl ? "Control Mode (Mouse & Keyboard)" : disabledControlTooltip)
        }
    }

    private static func drawSegment(
        dl: UnsafeMutablePointer<ImDrawList>,
        bounds: (minX: Float, minY: Float, maxX: Float, maxY: Float),
        icon: ImTextureID,
        iconSize: Float,
        isSelected: Bool,
        isEnabled: Bool,
        isLeftCap: Bool,
        isDark: Bool,
        winActive: Bool,
        accentU32: ImU32
    ) {
        let x0 = bounds.minX.rounded(.down)
        let y0 = bounds.minY.rounded(.down)
        let x1 = bounds.maxX.rounded(.down)
        let y1 = bounds.maxY.rounded(.down)
        let w = x1 - x0
        let h = y1 - y0

        let borderCol: ImU32 = isDark ? IM_COL32(0x0E, 0x0E, 0x12, 0xFF) : IM_COL32(0x00, 0x00, 0x00, 0xFF)
        let fillCol: ImU32
        let topLeftBevel: ImU32
        let botRightBevel: ImU32

        if isSelected {
            // Pressed Platinum segment with crisp Appearance Manager accent tint
            fillCol       = isDark ? IM_COL32(0x23, 0x24, 0x2E, 0xFF) : IM_COL32(0xBB, 0xBB, 0xC2, 0xFF)
            topLeftBevel  = isDark ? IM_COL32(0x13, 0x13, 0x18, 0xFF) : IM_COL32(0x7A, 0x7A, 0x82, 0xFF)
            botRightBevel = isDark ? IM_COL32(0x3E, 0x40, 0x4C, 0xFF) : IM_COL32(0xEC, 0xEC, 0xF0, 0xFF)
        } else {
            fillCol       = isDark ? IM_COL32(0x3A, 0x3A, 0x43, 0xFF) : IM_COL32(0xDD, 0xDD, 0xDD, 0xFF)
            topLeftBevel  = isDark ? IM_COL32(0x52, 0x52, 0x5E, 0xFF) : IM_COL32(0xFF, 0xFF, 0xFF, 0xFF)
            botRightBevel = isDark ? IM_COL32(0x1D, 0x1D, 0x22, 0xFF) : IM_COL32(0x99, 0x99, 0x99, 0xFF)
        }

        CImGui_DrawListAddRectFilled(dl, x0, y0, x1, y1, fillCol)

        // Subtle PlatinumTheme accent wash on the active pressed segment (authentic OS 9 bevel toggle)
        if isSelected && winActive {
            let accentTint = (accentU32 & 0x00FF_FFFF) | (isDark ? 0x4400_0000 : 0x3800_0000)
            CImGui_DrawListAddRectFilled(dl, x0 + 1, y0 + 1, x1 - 1, y1 - 1, accentTint)
        }

        let bx0 = isLeftCap ? x0 + 1 : x0
        let bx1 = x1 - 1
        CImGui_DrawListAddLine(dl, bx0, y0 + 1.5, bx1, y0 + 1.5, topLeftBevel, 1.0)
        CImGui_DrawListAddLine(dl, bx0 + 0.5, y0 + 1, bx0 + 0.5, y1 - 1, topLeftBevel, 1.0)
        CImGui_DrawListAddLine(dl, bx0, y1 - 1.5, bx1, y1 - 1.5, botRightBevel, 1.0)
        CImGui_DrawListAddLine(dl, bx1 - 0.5, y0 + 1, bx1 - 0.5, y1 - 1, botRightBevel, 1.0)

        // Outer border & shared 1px center seam
        CImGui_DrawListAddLine(dl, x0, y0 + 0.5, x1, y0 + 0.5, borderCol, 1.0)
        CImGui_DrawListAddLine(dl, x0, y1 - 0.5, x1, y1 - 0.5, borderCol, 1.0)
        if isLeftCap {
            CImGui_DrawListAddLine(dl, x0 + 0.5, y0, x0 + 0.5, y1, borderCol, 1.0)
        }
        CImGui_DrawListAddLine(dl, x1 - 0.5, y0, x1 - 0.5, y1, borderCol, 1.0)

        // Centered 16x16 pixel-art icon
        if icon != ImTextureID_Invalid {
            let shift: Float = isSelected ? 1.0 : 0.0
            let ix = (x0 + (w - iconSize) * 0.5).rounded() + shift
            let iy = (y0 + (h - iconSize) * 0.5).rounded() + shift
            let tint: ImU32 = (!winActive || !isEnabled) ? 0xAAFFFFFF : 0xFFFFFFFF
            CImGui_DrawListAddImage(dl, icon, ix, iy, ix + iconSize, iy + iconSize, tint)
        }
    }
}

/// Compact `32 × 28pt` Classic Mac OS 9 Platinum icon-only bevel button.
@MainActor
struct RemoteToolbarIconButton: Screen {
    let id: String
    let icon: ImTextureID
    let disabledIcon: ImTextureID?
    let enabled: Bool
    let toggled: Bool
    let tooltip: String
    let action: () -> Void

    init(
        _ id: String,
        icon: ImTextureID,
        disabledIcon: ImTextureID? = nil,
        enabled: Bool = true,
        toggled: Bool = false,
        tooltip: String,
        action: @escaping () -> Void
    ) {
        self.id = id
        self.icon = icon
        self.disabledIcon = disabledIcon
        self.enabled = enabled
        self.toggled = toggled
        self.tooltip = tooltip
        self.action = action
    }

    @UIBuilder var body: Void {
        let w = RemoteToolbarMetrics.iconButtonWidth
        let h = RemoteToolbarMetrics.barHeight
        let iconSz = RemoteToolbarMetrics.iconSize
        let winActive = PlatinumIsWindowActive()

        TapArea(id, size: ImVec2(w, h), navFocusable: enabled) { [self] in
            Canvas(width: w, height: h) { dl, rect in
                let l = Int32(rect.minX.rounded())
                let t = Int32(rect.minY.rounded())
                let r = Int32(rect.maxX.rounded())
                let b = Int32(rect.maxY.rounded())
                let effectiveActive = winActive && enabled
                platinum_draw_bevel_button(dl, l, t, r, b, effectiveActive, toggled, toggled, 0)

                let activeIcon = enabled ? icon : (disabledIcon ?? icon)
                if activeIcon != ImTextureID_Invalid {
                    let shift: Float = toggled ? 1.0 : 0.0
                    let ix = (rect.minX + (w - iconSz) * 0.5).rounded() + shift
                    let iy = (rect.minY + (h - iconSz) * 0.5).rounded() + shift
                    let tint: ImU32 = effectiveActive ? 0xFFFFFFFF : 0x99FFFFFF
                    CImGui_DrawListAddImage(dl, activeIcon, ix, iy, ix + iconSz, iy + iconSz, tint)
                }
            }
        }
        .onTap { [self] in
            if enabled {
                action()
            }
        }
        .tooltip(tooltip)
    }
}

/// Compact Record / Stop GIF Platinum icon button.
///
/// Renders as a `32 × 28pt` icon button (`remoteRecord16`) when idle, and expands into a
/// compact pressed Platinum bevel button displaying the beveled red Stop icon (`remoteStop16`)
/// + crisp Charcoal elapsed timer (`0:12`) while actively recording.
@MainActor
struct RemoteToolbarRecordButton: Screen {
    let id: String
    let computerName: String
    let capture: RemoteScreenCaptureState

    /// Exact horizontal width of this button so the parent toolbar can position neighbors pixel-accurately.
    static func width(capture: RemoteScreenCaptureState) -> Float {
        guard capture.isRecording else {
            return RemoteToolbarMetrics.iconButtonWidth
        }
        let elapsed = capture.formattedElapsedTime()
        let timerFont = AppFonts.charcoalSmall ?? AppFonts.charcoal
        let timerW = UI.calcTextSize(elapsed, font: timerFont).x
        // 8pt visual side padding + 12pt visible stop square + 5pt gap + timer digits + 8pt visual side padding
        return max(58, (8 + 12 + 5 + timerW + 8).rounded(.up))
    }

    @UIBuilder var body: Void {
        let h = RemoteToolbarMetrics.barHeight
        let iconSz = RemoteToolbarMetrics.iconSize
        let icons = SystemIconTextures.shared
        let winActive = PlatinumIsWindowActive()

        if capture.isRecording {
            let elapsed = capture.formattedElapsedTime()
            let timerFont = AppFonts.charcoalSmall ?? AppFonts.charcoal
            let btnW = Self.width(capture: capture)

            WithFont(timerFont) {
                let textSz = UI.calcTextSize(elapsed)
                let timerFontSize = UI.fontSize
                // `remoteStop_16.png` draws a centered 12×12 beveled red square inside its 16×16
                // canvas (2pt transparent inset on every edge). Lay out against the visible 12×12
                // stop glyph so the left margin, 5pt icon-to-digits gap, and right margin inside
                // the pressed bevel are optically balanced.
                let visualStopSize: Float = 12
                let visualStopInset: Float = (iconSz - visualStopSize) * 0.5
                let visualGap: Float = 5

                TapArea(id, size: ImVec2(btnW, h)) {
                    Canvas(width: btnW, height: h) { dl, rect in
                        let l = Int32(rect.minX.rounded())
                        let t = Int32(rect.minY.rounded())
                        let r = Int32(rect.maxX.rounded())
                        let b = Int32(rect.maxY.rounded())
                        // Pressed Platinum bevel while recording
                        platinum_draw_bevel_button(dl, l, t, r, b, winActive, true, true, 0)

                        let visualContentW = visualStopSize + visualGap + textSz.x
                        // Compensate for Charcoal's ~1.5pt trailing right side-bearing on digits so the
                        // visual left and right margins inside the pressed bevel match to the pixel.
                        let visualStartX = (rect.minX + (btnW - visualContentW) * 0.5 + 0.75).rounded()
                        let ix = visualStartX - visualStopInset
                        let iy = (rect.minY + (h - iconSz) * 0.5).rounded()
                        if icons.remoteStop16 != ImTextureID_Invalid {
                            CImGui_DrawListAddImage(dl, icons.remoteStop16, ix, iy, ix + iconSz, iy + iconSz, 0xFFFFFFFF)
                        }

                        // Optically center Charcoal digits (no descenders) against the 12×12 stop square
                        // by applying the standard -0.5pt cap-height adjustment used by PlatinumBevelButton.
                        let tx = (visualStartX + visualStopSize + visualGap).rounded()
                        let ty = (rect.minY + (h - textSz.y) * 0.5 - 0.5).rounded()
                        // Pressed CDEF 2 bevel uses dark pressed fill, so crisp white text on both Light & Dark pressed bevels
                        let textCol: ImU32 = IM_COL32(0xFF, 0xFF, 0xFF, 0xFF)
                        if let font = timerFont {
                            elapsed.withCString { cstr in
                                CImGui_DrawListAddText(dl, font, timerFontSize, tx, ty, textCol, cstr)
                            }
                        }
                    }
                }
                .onTap { [self] in
                    capture.toggleRecording(computerName: computerName)
                }
                .tooltip("Stop Recording & Save Animated GIF (⌘⇧R)")
            }
        } else {
            let canRecord = capture.hasFramebuffer && !capture.isFinalizingRecording
            RemoteToolbarIconButton(
                id,
                icon: icons.remoteRecord16,
                disabledIcon: icons.remoteRecord16Disabled,
                enabled: canRecord,
                tooltip: capture.isFinalizingRecording
                    ? "Saving Animated GIF..."
                    : "Record Animated GIF (⌘⇧R)"
            ) { [self] in
                capture.toggleRecording(computerName: computerName)
            }
        }
    }
}

/// Compact `42 × 28pt` Classic Mac OS 9 Platinum icon-only dropdown button (`[icon] [▾]`)
/// with an anchored popup menu dropping cleanly underneath the button.
@MainActor
struct RemoteToolbarDropdownButton: Screen {
    let id: String
    let popupID: String
    let icon: ImTextureID
    let disabledIcon: ImTextureID?
    let enabled: Bool
    let tooltip: String
    let openTrigger: Binding<Bool>?
    let menuContent: () -> Void

    init(
        _ id: String,
        popupID: String,
        icon: ImTextureID,
        disabledIcon: ImTextureID? = nil,
        enabled: Bool = true,
        tooltip: String,
        openTrigger: Binding<Bool>? = nil,
        @UIBuilder menu: @escaping () -> Void
    ) {
        self.id = id
        self.popupID = popupID
        self.icon = icon
        self.disabledIcon = disabledIcon
        self.enabled = enabled
        self.tooltip = tooltip
        self.openTrigger = openTrigger
        self.menuContent = menu
    }

    @UIBuilder var body: Void {
        let w = RemoteToolbarMetrics.dropdownButtonWidth
        let h = RemoteToolbarMetrics.barHeight
        let iconSz = RemoteToolbarMetrics.iconSize
        let btnOrigin = UI.cursorScreenPos
        let winActive = PlatinumIsWindowActive()
        let popupAnchor = ImVec2(btnOrigin.x, btnOrigin.y + h + 2)

        TapArea(id, size: ImVec2(w, h), navFocusable: enabled) { [self] in
            Canvas(width: w, height: h) { dl, rect in
                let l = Int32(rect.minX.rounded())
                let t = Int32(rect.minY.rounded())
                let r = Int32(rect.maxX.rounded())
                let b = Int32(rect.maxY.rounded())
                let effectiveActive = winActive && enabled
                platinum_draw_bevel_button(dl, l, t, r, b, effectiveActive, false, false, 0)

                // Center 16px icon + 4px gap + 7x4 CDEF 12 downward disclosure triangle
                let arrowW: Float = 7
                let gap: Float = 4
                let contentW = iconSz + gap + arrowW
                let startX = (rect.minX + (w - contentW) * 0.5).rounded()
                let iy = (rect.minY + (h - iconSz) * 0.5).rounded()
                let activeIcon = enabled ? icon : (disabledIcon ?? icon)
                if activeIcon != ImTextureID_Invalid {
                    let tint: ImU32 = effectiveActive ? 0xFFFFFFFF : 0x99FFFFFF
                    CImGui_DrawListAddImage(dl, activeIcon, startX, iy, startX + iconSz, iy + iconSz, tint)
                }

                let arrowLeft = Int32((startX + iconSz + gap).rounded())
                let arrowTop = Int32((rect.minY + (h - 4.0) * 0.5).rounded())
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
                OpenPopup.now(popupID, anchor: popupAnchor)
            }
        }
        .tooltip(tooltip)

        if let trigger = openTrigger, trigger.value {
            let _ = {
                trigger.value = false
                OpenPopup.now(popupID, anchor: popupAnchor)
            }()
        }

        Popup(popupID, anchor: popupAnchor, pivot: ImVec2(0, 0)) { [self] in
            menuContent()
        }
    }
}

// MARK: - Unified Single-Row Icon-Only Remote Control Platinum Toolbar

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

                // Match `MainToolbarStrip`: flush bottom bevel + crisp 1px border where the
                // sunken/recessed remote display content well begins (no floating divider rule).
                if let dl = ImGui.GetWindowDrawList() {
                    let wp = ImGui.GetWindowPos()
                    let yBevel = (wp.y + stripHeight - 2).rounded()
                    let yBorder = (wp.y + stripHeight - 1).rounded()
                    let isDark = UI.isDarkMode
                    let winActive = PlatinumIsWindowActive()
                    let bevelCol: ImU32 = isDark
                        ? IM_COL32(0x1C, 0x1E, 0x28, 0xFF)
                        : IM_COL32(0xBB, 0xBB, 0xBB, 0xFF)
                    let borderCol: ImU32 = !winActive
                        ? (isDark ? IM_COL32(0x36, 0x38, 0x44, 0xFF) : IM_COL32(0x77, 0x77, 0x77, 0xFF))
                        : (isDark ? IM_COL32(0x0E, 0x10, 0x16, 0xFF) : IM_COL32(0x00, 0x00, 0x00, 0xFF))
                    CImGui_DrawListAddRectFilled(dl, wp.x, yBevel, wp.x + totalWidth, yBevel + 1, bevelCol)
                    CImGui_DrawListAddRectFilled(dl, wp.x, yBorder, wp.x + totalWidth, yBorder + 1, borderCol)
                }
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
        let dropW = RemoteToolbarMetrics.dropdownButtonWidth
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
        RemoteObserveControlSegmentedToggle(
            id: "rc_mode_\(windowKey)",
            isControlMode: isControlMode,
            canControl: canControl,
            disabledControlTooltip: disabledControlTooltip,
            onSelectMode: onSelectMode
        )

        // 2. Capture group: 1× PNG Screenshot + Live GIF Record/Stop
        SetCursorPos(ImVec2(xShot, rowY))
        RemoteToolbarIconButton(
            "##rc_shot_\(windowKey)",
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
        RemoteToolbarDropdownButton(
            "##rc_keys_btn_\(windowKey)",
            popupID: "##rc_keys_popup_\(windowKey)",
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
        RemoteToolbarDropdownButton(
            "##rc_clip_btn_\(windowKey)",
            popupID: "##rc_clip_popup_\(windowKey)",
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
