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
    private let action: () -> Void

    public init(
        _ key: ImGuiKey,
        modifiers: KeyModifiers = [],
        allowInPopup: Bool = false,
        allowInTextInput: Bool = false,
        action: @escaping () -> Void
    ) {
        self.key = key
        self.modifiers = modifiers
        self.allowInPopup = allowInPopup
        self.allowInTextInput = allowInTextInput
        self.action = action
    }

    public func render() {
        // Only fire when the window is focused
        guard ImGui.IsWindowFocused(ImGuiFocusedFlags(ImGuiFocusedFlags_RootAndChildWindows.rawValue)) else {
            return
        }
        if !allowInPopup && ImGui.IsPopupOpen("", ImGuiPopupFlags(ImGuiPopupFlags_AnyPopupId.rawValue)) {
            return
        }

        let io = ImGui.GetIO()

        // Do not steal keys while a text input widget is actively consuming keyboard input unless explicitly allowed
        if !allowInTextInput && io.pointee.WantTextInput { return }

        // Require exact match across all modifier keys
        if modifiers.contains(.command) != io.pointee.KeySuper { return }
        if modifiers.contains(.shift)   != io.pointee.KeyShift { return }
        if modifiers.contains(.alt)     != io.pointee.KeyAlt   { return }
        if modifiers.contains(.ctrl)    != io.pointee.KeyCtrl  { return }

        if ImGui.IsKeyPressed(key, false) {
            action()
        }
    }
}
