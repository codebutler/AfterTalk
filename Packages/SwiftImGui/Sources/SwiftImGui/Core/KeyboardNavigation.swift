import Foundation
import CImGui

// MARK: - Type-Ahead Selection Matcher

/// Classic Mac OS 8/9 Finder & Chooser type-ahead prefix matcher.
///
/// Buffers printable characters typed within `timeout` seconds (default `0.8s`), matching the
/// first selectable item whose label starts with the accumulated prefix (case-insensitive).
/// Repeatedly typing the same single character (e.g. `"m"`, `"m"`) cycles through matching items
/// when no multi-character prefix matches.
public struct TypeAheadMatcher {
    public var timeout: TimeInterval
    public private(set) var buffer: String = ""
    public private(set) var lastInputTime: TimeInterval = 0

    public init(timeout: TimeInterval = 0.8) {
        self.timeout = timeout
    }

    /// Clears the accumulated type-ahead buffer.
    public mutating func reset() {
        buffer = ""
        lastInputTime = 0
    }

    /// Feeds `typed` characters at timestamp `now` and returns the matched index in `labels`, if any.
    public mutating func match(
        typed: String,
        now: TimeInterval,
        labels: [String],
        isSelectable: (Int) -> Bool = { _ in true },
        currentIndex: Int = -1
    ) -> Int? {
        let filtered = typed.filter { !$0.isNewline && $0 != "\t" }
        guard !filtered.isEmpty, !labels.isEmpty else { return nil }

        let lowered = filtered.lowercased()
        let isContinuation = !buffer.isEmpty && (now - lastInputTime) <= timeout
        lastInputTime = now

        if isContinuation {
            let candidate = buffer + lowered
            if let hit = firstPrefixMatch(candidate, in: labels, isSelectable: isSelectable) {
                buffer = candidate
                return hit
            }
            // Repeated single-character press (e.g. "m" -> "m"): cycle to the next match.
            if lowered.count == 1, buffer.allSatisfy({ String($0) == lowered }) {
                buffer = lowered
                return nextPrefixMatch(lowered, after: currentIndex, in: labels, isSelectable: isSelectable)
            }
        }

        // Start a fresh prefix buffer.
        buffer = lowered
        if let hit = firstPrefixMatch(buffer, in: labels, isSelectable: isSelectable) {
            return hit
        }
        return nil
    }

    private func firstPrefixMatch(
        _ prefix: String,
        in labels: [String],
        isSelectable: (Int) -> Bool
    ) -> Int? {
        for i in labels.indices where isSelectable(i) {
            if labels[i].lowercased().hasPrefix(prefix) {
                return i
            }
        }
        return nil
    }

    private func nextPrefixMatch(
        _ prefix: String,
        after currentIndex: Int,
        in labels: [String],
        isSelectable: (Int) -> Bool
    ) -> Int? {
        let count = labels.count
        guard count > 0 else { return nil }
        let start = (currentIndex >= 0 && currentIndex < count) ? (currentIndex + 1) : 0
        for offset in 0..<count {
            let i = (start + offset) % count
            if isSelectable(i) && labels[i].lowercased().hasPrefix(prefix) {
                return i
            }
        }
        return nil
    }
}

// MARK: - Toolkit Keyboard Navigation Coordinator

/// Per-frame keyboard navigation coordinator shared across SwiftImGui widgets.
///
/// Tracks:
/// - Default-button `Return`/`Enter` disambiguation (prevents double-firing when a focused
///   button or `InputText.onSubmit` already consumed Enter).
/// - Radio-button arrow-key auto-selection (distinguishes arrow-key navigation within a radio
///   group from `Tab` focus traversal).
/// - Per-list `TypeAheadMatcher` state for `SelectableList`.
@MainActor
public final class KeyboardNavState {
    public static let shared = KeyboardNavState()

    /// Whether a widget (button, `InputText.onSubmit`, tab, list activate) already consumed
    /// `Return`/`Enter` during the current frame.
    public private(set) var enterConsumedThisFrame: Bool = false

    /// Whether a single-line `InputText` without an explicit `.onSubmit` handler saw `Return`/`Enter`
    /// this frame, allowing the enclosing dialog's default button to confirm smoothly.
    public private(set) var singleLineInputSubmittedWithoutHandler: Bool = false

    /// The radio buttons drawn in one frame, and the control that had the keyboard focus.
    private struct RadioFrame {
        var number: Int32
        var focusedID: ImGuiID
        var radioIDs: Set<ImGuiID> = []
    }

    /// The current and the previous frame with radio buttons of each ImGui context, used to select a
    /// radio button when an arrow key moves to it. Desktop windows have a context each, with its own
    /// focus and frame count.
    private var radioFrames: [OpaquePointer: (current: RadioFrame, previous: RadioFrame?)] = [:]

    /// Per-list type-ahead matchers keyed by the list's ImGui ID.
    private var listMatchers: [ImGuiID: TypeAheadMatcher] = [:]

    private init() {}

    /// Resets per-frame navigation bookkeeping. Called from `ImGuiBootstrap.prepareFrame()`.
    public func beginFrame() {
        enterConsumedThisFrame = false
        singleLineInputSubmittedWithoutHandler = false
    }

    /// Marks `Return`/`Enter` as already handled by a widget this frame.
    public func markEnterConsumed() {
        enterConsumedThisFrame = true
    }

    /// Records that a single-line `InputText` without `.onSubmit` was confirmed with `Return`/`Enter`.
    public func markSingleLineInputSubmittedWithoutHandler() {
        singleLineInputSubmittedWithoutHandler = true
    }

    /// Records a radio button's ImGui ID for arrow-key group selection detection.
    public func registerRadioButton(id: ImGuiID) {
        guard let context = ImGui.GetCurrentContext() else { return }
        let number = ImGui.GetFrameCount()
        let last = radioFrames[context]
        if last?.current.number != number {
            radioFrames[context] = (RadioFrame(number: number, focusedID: CImGui_GetNavId()), last?.current)
        }
        radioFrames[context]?.current.radioIDs.insert(id)
    }

    /// Returns `true` if keyboard navigation just arrived on `id` via an arrow key from another radio button.
    public func shouldAutoSelectRadioOnArrowMove(id: ImGuiID) -> Bool {
        guard CImGui_WasLastItemNavJustMovedByArrow(),
              let context = ImGui.GetCurrentContext(), let previous = radioFrames[context]?.previous else {
            return false
        }
        return previous.radioIDs.contains(previous.focusedID) && previous.focusedID != id
    }

    /// Returns `true` if a `.isDefault(true)` push button should fire automatically in response
    /// to `Return`/`Enter` this frame (without double-firing another focused control).
    public func shouldDefaultButtonFireOnEnter(buttonID: ImGuiID, isDisabled: Bool) -> Bool {
        guard !isDisabled, !enterConsumedThisFrame else { return false }
        guard ImGui.IsWindowFocused(ImGuiFocusedFlags(ImGuiFocusedFlags_RootAndChildWindows.rawValue)) else {
            return false
        }
        guard ImGui.IsKeyPressed(ImGuiKey_Enter, false) || ImGui.IsKeyPressed(ImGuiKey_KeypadEnter, false) else {
            return false
        }
        // Do not fire behind an open menu or combo popup unless we are inside that popup/modal.
        if NativeWindowManager.shared.isEnabled
            && NativeWindowManager.shared.currentRenderingOverlayKey == nil
            && NativeWindowManager.shared.hasOpenMenuOrComboPopup {
            return false
        }
        if !NativeWindowManager.shared.isEnabled
            && ImGui.IsPopupOpen("", ImGuiPopupFlags(ImGuiPopupFlags_AnyPopupId.rawValue))
            && !ImGui.IsWindowFocused(ImGuiFocusedFlags(ImGuiFocusedFlags_None.rawValue)) {
            return false
        }

        // If a single-line InputText without `.onSubmit` just saw Enter, let the default button confirm!
        if singleLineInputSubmittedWithoutHandler {
            return true
        }

        // Do not steal Enter while a text input (such as multiline text) is actively consuming input.
        if ImGui.GetIO().pointee.WantTextInput {
            return false
        }

        // If another control currently holds visible keyboard focus, let that control handle Enter.
        if CImGui_HasVisibleNavFocusOnControl() && !CImGui_IsNavFocusOnItem(buttonID) {
            return false
        }
        // If this button itself was already focused and pressed by Dear ImGui, Button.render already handled it.
        if CImGui_IsNavFocusOnItem(buttonID) {
            return false
        }

        return true
    }

    /// Matches type-ahead characters against `labels` for the list identified by `listID`.
    public func matchListTypeAhead(
        listID: ImGuiID,
        typed: String,
        labels: [String],
        isSelectable: (Int) -> Bool,
        currentIndex: Int
    ) -> Int? {
        var matcher = listMatchers[listID] ?? TypeAheadMatcher()
        let result = matcher.match(
            typed: typed,
            now: Double(ImGui.GetTime()),
            labels: labels,
            isSelectable: isSelectable,
            currentIndex: currentIndex
        )
        listMatchers[listID] = matcher
        return result
    }

    /// Resets all cached type-ahead buffers (primarily for deterministic unit tests).
    public func resetTypeAheadBuffers() {
        listMatchers.removeAll()
    }
}
