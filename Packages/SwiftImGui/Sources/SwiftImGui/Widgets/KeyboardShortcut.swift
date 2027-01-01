import CImGui

/// Modifier keys for keyboard shortcuts.
public struct KeyModifiers: OptionSet {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let command = KeyModifiers(rawValue: 1 << 0)
    public static let shift   = KeyModifiers(rawValue: 1 << 1)
    public static let alt     = KeyModifiers(rawValue: 1 << 2)
    public static let ctrl    = KeyModifiers(rawValue: 1 << 3)
}

/// A declarative keyboard shortcut that fires when the window is focused.
///
/// Automatically gates on `IsWindowFocused(RootAndChildWindows)` and
/// suppresses when a popup is open.
///
/// ```swift
/// KeyboardShortcut(.i, modifiers: .command) { openGetInfo() }
/// KeyboardShortcut(.delete) { deleteItem() }
/// KeyboardShortcut(.downArrow) { moveDown() }
/// ```
public struct KeyboardShortcut: UIComponent {
    private let key: ImGuiKey
    private let modifiers: KeyModifiers
    private let allowInPopup: Bool
    private let allowInTextInput: Bool
    private let suppressWhenControlFocused: Bool
    private let action: () -> Void

    public init(
        _ key: ImGuiKey,
        modifiers: KeyModifiers = [],
        allowInPopup: Bool = false,
        allowInTextInput: Bool = false,
        suppressWhenControlFocused: Bool = false,
        action: @escaping () -> Void
    ) {
        self.key = key
        self.modifiers = modifiers
        self.allowInPopup = allowInPopup
        self.allowInTextInput = allowInTextInput
        self.suppressWhenControlFocused = suppressWhenControlFocused
        self.action = action
    }

    public func render() {
        // Only fire when the window is focused
        guard ImGui.IsWindowFocused(ImGuiFocusedFlags(ImGuiFocusedFlags_RootAndChildWindows.rawValue)) else {
            return
        }
        if !allowInPopup {
            if NativeWindowManager.shared.isEnabled
                && NativeWindowManager.shared.currentRenderingOverlayKey == nil
                && NativeWindowManager.shared.hasOpenMenuOrComboPopup {
                return
            }
            if ImGui.IsPopupOpen("", ImGuiPopupFlags(ImGuiPopupFlags_AnyPopupId.rawValue)) {
                return
            }
        }

        let io = ImGui.GetIO()

        // Do not steal keys while a text input widget is actively consuming keyboard input unless explicitly allowed
        if !allowInTextInput && io.pointee.WantTextInput { return }

        // Optionally yield to keyboard-focused controls (e.g. so Enter activates a focused Cancel button
        // rather than also triggering a window-level primary shortcut).
        if suppressWhenControlFocused && CImGui_HasVisibleNavFocusOnControl() {
            return
        }

        // Escape that just closed a menu of this window does nothing else.
        if !allowInPopup && key == ImGuiKey_Escape && CImGui_IsMenuOpenAboveCurrentWindow() { return }

        // Classic Mac OS convention: Escape shortcuts with no modifiers also accept Cmd+.
        if key == ImGuiKey_Escape && modifiers.isEmpty && CImGui_IsCancelKeyPressed() {
            action()
            return
        }

        // Require exact match across all modifier keys.
        let held = UI.heldModifiers
        #if os(Linux)
        // Most keyboards have no Command key. Only for Command alone: a controlled Mac gets Ctrl with others.
        if held != modifiers && !(modifiers == .command && held == .ctrl) { return }
        #else
        if held != modifiers { return }
        #endif

        if ImGui.IsKeyPressed(key, false) {
            action()
        }
    }
}
