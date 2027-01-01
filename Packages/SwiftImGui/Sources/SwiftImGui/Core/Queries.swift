import CImGui

/// Swift-friendly wrappers for ImGui query functions.
/// These return values used in layout calculations and input handling.
/// They don't render anything — they're pure queries.
public enum UI {
    // MARK: - Mouse

    /// Current mouse position in screen coordinates.
    public static var mousePos: ImVec2 {
        ImGui.GetMousePos()
    }

    /// Global screen pointer coordinates (works across separate native OS windows on macOS/Linux,
    /// and matches `mousePos` in single-window / WASI mode).
    @MainActor
    public static var globalMousePos: ImVec2 {
        if NativeWindowManager.shared.isEnabled,
           let globalPt = NativeWindowManager.shared.globalPointerLocation() {
            return globalPt
        }
        return ImGui.GetMousePos()
    }

    /// Live OS-level external file drag-hover state across macOS, Linux SDL3, and WASI.
    @MainActor
    public static var externalFileDragState: ExternalFileDragState {
        Application.externalFileDragState
    }

    /// Returns the OS-level external file drag-hover position in the currently rendering window's
    /// ImGui coordinate space, or `nil` if no external drag is hovering this window.
    @MainActor
    public static func externalFileDragPositionInCurrentWindow() -> ImVec2? {
        let drag = Application.externalFileDragState
        guard drag.isActive else { return nil }
        if NativeWindowManager.shared.isEnabled {
            guard let curKey = NativeWindowManager.shared.currentRenderingWindowKey,
                  drag.windowKey == curKey else {
                return nil
            }
            return drag.position
        }
        return drag.position
    }

    /// Returns the current mouse pointer position in the currently rendering window's ImGui
    /// coordinate space even while the mouse button is held down from dragging in another window,
    /// or `nil` if the pointer is elsewhere or another window is in front of this one there.
    @MainActor
    public static func pointerPositionInCurrentWindow() -> ImVec2? {
        if NativeWindowManager.shared.isEnabled {
            guard let curKey = NativeWindowManager.shared.currentRenderingWindowKey else {
                return nil
            }
            return NativeWindowManager.shared.pointerLocation(inWindowKey: curKey)
        }
        let flags = Int32(ImGuiHoveredFlags_RootAndChildWindows.rawValue)
            | Int32(ImGuiHoveredFlags_AllowWhenBlockedByActiveItem.rawValue)
        return ImGui.IsWindowHovered(flags) ? ImGui.GetMousePos() : nil
    }

    /// Whether the pointer is over the top-level window `key` (`"###<id>"`) and no other window
    /// covers it there, also while a drag that began in another window holds the mouse button.
    @MainActor
    public static func isPointerOverWindow(key: String) -> Bool {
        if NativeWindowManager.shared.isEnabled {
            return NativeWindowManager.shared.pointerLocation(inWindowKey: key) != nil
        }
        return PlatinumIsWindowUnderPointer(key)
    }

    /// Returns the currently rendering top-level window's screen bounding rect in global screen
    /// coordinates (matching `globalMousePos`) across both native multi-window and single-window modes.
    @MainActor
    public static func currentWindowScreenRect() -> (minX: Float, minY: Float, maxX: Float, maxY: Float) {
        let size = ImGui.GetWindowSize()
        if NativeWindowManager.shared.isEnabled,
           let curKey = NativeWindowManager.shared.currentRenderingWindowKey,
           let origin = NativeWindowManager.shared.windowOriginTopLeft(forKey: curKey) {
            return (minX: origin.x, minY: origin.y, maxX: origin.x + size.x, maxY: origin.y + size.y)
        }
        let pos = ImGui.GetWindowPos()
        return (minX: pos.x, minY: pos.y, maxX: pos.x + size.x, maxY: pos.y + size.y)
    }

    /// Whether a mouse button is currently held down.
    public static func isMouseDown(_ button: ImGuiMouseButton = 0) -> Bool {
        ImGui.IsMouseDown(button)
    }

    /// Whether a mouse button was clicked this frame.
    public static func isMouseClicked(_ button: ImGuiMouseButton = 0) -> Bool {
        ImGui.IsMouseClicked(button, false)
    }

    /// Whether a mouse button was released this frame.
    public static func isMouseReleased(_ button: ImGuiMouseButton = 0) -> Bool {
        ImGui.IsMouseReleased(button)
    }

    /// Whether a mouse button was double-clicked this frame.
    public static func isMouseDoubleClicked(_ button: ImGuiMouseButton = 0) -> Bool {
        ImGui.IsMouseDoubleClicked(button)
    }

    /// Disambiguates single-click from double-click on the last item using Dear ImGui v1.93.1's
    /// delayed click counter. Returns `1` after single-click delay (no double-click followed),
    /// `2+` on double-click or repeated clicks, or `0` otherwise.
    public static func itemClickedCountWithSingleClickDelay(
        button: ImGuiMouseButton = 0,
        delay: Float = -1.0
    ) -> Int {
        Int(ImGui.GetItemClickedCountWithSingleClickDelay(button, delay))
    }

    // MARK: - Window State

    /// Whether the current window is hovered.
    public static func isWindowHovered(_ flags: ImGuiHoveredFlags = 0) -> Bool {
        ImGui.IsWindowHovered(flags)
    }

    /// Whether the current window is focused.
    public static func isWindowFocused(
        _ flags: ImGuiFocusedFlags = ImGuiFocusedFlags(ImGuiFocusedFlags_RootAndChildWindows.rawValue)
    ) -> Bool {
        ImGui.IsWindowFocused(flags)
    }

    /// Whether a specific ImGui key was pressed this frame.
    public static func isKeyPressed(_ key: ImGuiKey, repeat allowRepeat: Bool = false) -> Bool {
        ImGui.IsKeyPressed(key, allowRepeat)
    }

    /// Whether a Classic Mac cancel key (`Escape` or `Cmd+.`) was pressed this frame.
    public static var isCancelPressed: Bool {
        CImGui_IsCancelKeyPressed()
    }

    /// Current ImGui keyboard navigation item ID (0 when none).
    public static var navId: ImGuiID {
        CImGui_GetNavId()
    }

    /// Whether the keyboard navigation focus ring is currently visible.
    public static var isNavCursorVisible: Bool {
        CImGui_IsNavCursorVisible()
    }

    /// Sets whether the keyboard navigation focus ring is currently visible.
    public static func setNavCursorVisible(_ visible: Bool) {
        CImGui_SetNavCursorVisible(visible)
    }

    /// Whether any interactive control currently has a visible keyboard focus ring.
    public static var hasVisibleNavFocus: Bool {
        CImGui_HasVisibleNavFocusOnControl()
    }

    /// Active Platinum Appearance Manager keyboard focus ring color as `ImVec4`.
    public static var platinumFocusRingColor: ImVec4 {
        var r: UInt8 = 0x66
        var g: UInt8 = 0x66
        var b: UInt8 = 0xCC
        PlatinumGetFocusRingColor(&r, &g, &b)
        return ImVec4(Float(r) / 255.0, Float(g) / 255.0, Float(b) / 255.0, 1.0)
    }

    /// Injects a synthetic key press (down + up) into the active ImGui context (for tests & QA captures).
    public static func injectKeyPress(_ key: ImGuiKey, shift: Bool = false, command: Bool = false) {
        CImGui_InjectKeyPress(key, shift, command)
    }

    /// Injects a synthetic key press into the currently focused native window (or active context).
    @MainActor
    public static func injectKeyPressInFocusedWindow(_ key: ImGuiKey, shift: Bool = false, command: Bool = false) {
        if NativeWindowManager.shared.isEnabled {
            NativeWindowManager.shared.injectKeyPressToFocusedWindow(key, shift: shift, command: command)
        } else {
            CImGui_InjectKeyPress(key, shift, command)
        }
    }

    /// Whether the current window is appearing for the first time (e.g. just opened).
    public static var isWindowAppearing: Bool {
        ImGui.IsWindowAppearing()
    }

    /// Whether the last item is hovered.
    public static func isItemHovered(_ flags: ImGuiHoveredFlags = 0) -> Bool {
        ImGui.IsItemHovered(flags)
    }

    /// Whether the last item is active (e.g. mouse button currently held on it).
    public static var isItemActive: Bool {
        ImGui.IsItemActive()
    }

    /// Whether any widget item is currently hovered.
    public static var isAnyItemHovered: Bool {
        ImGui.IsAnyItemHovered()
    }

    // MARK: - Keyboard

    /// Access to IO state (modifier keys, etc.)
    public static var io: UnsafePointer<ImGuiIO> {
        UnsafePointer(ImGui.GetIO())
    }

    /// Safely returns whether an ImGui text input widget currently wants keyboard input.
    /// Returns `false` if no ImGui context is active yet (e.g. during menu initialization).
    @MainActor
    public static var isWantTextInput: Bool {
        if NativeWindowManager.shared.isEnabled {
            return NativeWindowManager.shared.isFocusedWindowWantTextInput
        }
        guard ImGui.GetCurrentContext() != nil else { return false }
        return ImGui.GetIO().pointee.WantTextInput
    }

    // MARK: - Layout Queries

    /// Available content region size.
    public static var contentRegionAvail: ImVec2 {
        ImGui.GetContentRegionAvail()
    }

    /// Bottom grow-box gutter height for the current window (15pt if resizable, 0 otherwise).
    @MainActor
    public static var windowBottomGutter: Float {
        Window.currentBottomGutter
    }

    /// Available content region size above the current window's bottom gutter.
    ///
    /// Platinum WDEF resizable top-level windows already reserve the 15pt grow-box gutter
    /// in `window->DecoOuterSizeY2` (`imgui.cpp`), so `ImGui.GetContentRegionAvail()` already
    /// excludes it. Returning `GetContentRegionAvail()` directly prevents double-subtracting
    /// the gutter.
    @MainActor
    public static var usableContentRegionAvail: ImVec2 {
        ImGui.GetContentRegionAvail()
    }

    /// Current cursor position (window-local).
    public static var cursorPos: ImVec2 {
        ImGui.GetCursorPos()
    }

    /// Current cursor position (screen coordinates).
    public static var cursorScreenPos: ImVec2 {
        ImGui.GetCursorScreenPos()
    }

    /// Current window position in screen coordinates.
    public static var windowPos: ImVec2 {
        ImGui.GetWindowPos()
    }

    /// Current window size.
    public static var windowSize: ImVec2 {
        ImGui.GetWindowSize()
    }

    /// Current style's item spacing.
    public static var itemSpacing: ImVec2 {
        ImGui.GetStyle().pointee.ItemSpacing
    }

    /// Current font pointer (if any).
    public static var currentFont: UnsafeMutablePointer<ImFont>? {
        ImGui.GetFont()
    }

    /// Current font size in pixels.
    public static var fontSize: Float {
        ImGui.GetFontSize()
    }

    /// Current framed control height (`fontSize + FramePadding.y * 2`).
    public static var frameHeight: Float {
        ImGui.GetFrameHeight()
    }

    /// Packed ImU32 color for an ImGuiCol style color.
    public static func colorU32(_ col: ImGuiCol, alphaMul: Float = 1.0) -> ImU32 {
        ImGui.GetColorU32(col, alphaMul)
    }

    /// Convert an RGBA float vector to packed ImU32.
    public static func colorU32(_ vec: ImVec4) -> ImU32 {
        ImGui.ColorConvertFloat4ToU32(vec)
    }

    /// Whether the current Platinum window is active/focused.
    public static var isWindowActive: Bool {
        PlatinumIsWindowActive()
    }

    /// Whether Dark Platinum mode is currently active.
    public static var isDarkMode: Bool {
        PlatinumIsDarkMode()
    }

    /// Window / CDEF 21 placard surface background (`#DDDDDD` in Light Platinum, `#2B2B2F` in Dark Platinum).
    public static var platinumWindowBgColor: ImVec4 {
        isDarkMode
            ? ImVec4(0.169, 0.169, 0.184, 1.0)
            : ImVec4(0.867, 0.867, 0.867, 1.0)
    }

    /// Document / list / table interior background (`#FFFFFF` in Light Platinum, `#1B1B1F` in Dark Platinum).
    public static var platinumDocumentBgColor: ImVec4 {
        isDarkMode
            ? ImVec4(0.106, 0.106, 0.122, 1.0)
            : ImVec4(1.0, 1.0, 1.0, 1.0)
    }

    /// Packed ImU32 document / well interior background (`#FFFFFF` Light, `#1B1B1F` Dark).
    public static var platinumDocumentBgU32: ImU32 {
        isDarkMode ? 0xFF1F1B1B : 0xFFFFFFFF
    }

    /// Recessed Platinum well top/left outer bevel shadow (`#888888` Light, `#16161A` Dark).
    public static var platinumRecessedBevelShadowU32: ImU32 {
        isDarkMode ? 0xFF1A1616 : 0xFF888888
    }

    /// Recessed Platinum well bottom/right outer bevel highlight (`#DDDDDD` Light, `#42424A` Dark).
    public static var platinumRecessedBevelHighlightU32: ImU32 {
        isDarkMode ? 0xFF4A4242 : 0xFFDDDDDD
    }

    /// Crisp 1px inner frame for recessed wells and viewports (`#000000` Light, `#08080A` Dark).
    public static var platinumRecessedBorderU32: ImU32 {
        isDarkMode ? 0xFF0A0808 : 0xFF000000
    }

    /// Subtle interior rule/baseline inside document wells (`#CCCCCC` Light, `#464652` Dark).
    public static var platinumHairlineRuleU32: ImU32 {
        isDarkMode ? 0xFF524646 : 0xFFCCCCCC
    }

    /// Crisp 1px border for color swatches so dark swatches remain distinct in Dark Platinum
    /// (`#000000` Light, `#585864` Dark).
    public static var platinumSwatchBorderU32: ImU32 {
        isDarkMode ? 0xFF645858 : 0xFF000000
    }

    /// Primary table row background matching `platinumDocumentBgColor`.
    public static var platinumTableRowBgColor: ImVec4 {
        platinumDocumentBgColor
    }

    /// Alternating table row background (`#F6F6F6` in Light Platinum, `#212126` in Dark Platinum).
    public static var platinumTableRowAltBgColor: ImVec4 {
        isDarkMode
            ? ImVec4(0.129, 0.129, 0.149, 1.0)
            : ImVec4(0.96, 0.96, 0.96, 1.0)
    }

    /// Inactive list/pill selection background (`#CCCCCC` in Light Platinum, `#3B3B44` in Dark Platinum).
    public static var platinumInactiveSelectionBgColor: ImVec4 {
        isDarkMode
            ? ImVec4(0.231, 0.231, 0.267, 1.0)
            : ImVec4(0.80, 0.80, 0.80, 1.0)
    }

    /// Inactive list/pill selection text (`#444444` in Light Platinum, `#C6C6D0` in Dark Platinum).
    public static var platinumInactiveSelectionTextColor: ImVec4 {
        isDarkMode
            ? ImVec4(0.776, 0.776, 0.816, 1.0)
            : ImVec4(0.27, 0.27, 0.27, 1.0)
    }

    /// Semantic error text color calibrated for Light or Dark Platinum surfaces.
    public static var platinumErrorTextColor: ImVec4 {
        isDarkMode
            ? ImVec4(1.0, 0.43, 0.43, 1.0)
            : ImVec4(0.75, 0.12, 0.12, 1.0)
    }

    /// Semantic warning / attention text color calibrated for Light or Dark Platinum surfaces.
    public static var platinumWarningTextColor: ImVec4 {
        isDarkMode
            ? ImVec4(0.96, 0.67, 0.27, 1.0)
            : ImVec4(0.58, 0.27, 0.05, 1.0)
    }

    /// Adaptive icon tint for selectable Platinum icon tiles (e.g. Chooser service icons):
    /// unmodified when unselected, subtly tinted with the active Platinum accent when active,
    /// and softly dimmed when the window is inactive.
    public static func platinumSelectedIconTintColor(
        selected: Bool,
        active: Bool = isWindowActive
    ) -> ImVec4 {
        guard selected else {
            return ImVec4(1.0, 1.0, 1.0, 1.0)
        }
        guard active else {
            return isDarkMode
                ? ImVec4(0.76, 0.76, 0.80, 1.0)
                : ImVec4(0.80, 0.80, 0.80, 1.0)
        }
        let accent = platinumHighlightColor
        if isDarkMode {
            return ImVec4(
                0.62 + accent.x * 0.38,
                0.62 + accent.y * 0.38,
                0.62 + accent.z * 0.38,
                1.0
            )
        }
        return ImVec4(
            0.58 + accent.x * 0.42,
            0.58 + accent.y * 0.42,
            0.58 + accent.z * 0.42,
            1.0
        )
    }

    /// Active Platinum scheme highlight/accent color as ImVec4.
    public static var platinumHighlightColor: ImVec4 {
        var r: UInt8 = 0x33
        var g: UInt8 = 0x33
        var b: UInt8 = 0x66
        PlatinumGetHighlightColor(&r, &g, &b)
        return ImVec4(Float(r) / 255.0, Float(g) / 255.0, Float(b) / 255.0, 1.0)
    }

    /// Active Platinum scheme highlight/accent color packed as ImU32 with configurable alpha.
    public static func platinumHighlightU32(alpha: UInt8 = 255) -> ImU32 {
        var r: UInt8 = 0x33
        var g: UInt8 = 0x33
        var b: UInt8 = 0x66
        PlatinumGetHighlightColor(&r, &g, &b)
        return IM_COL32(r, g, b, alpha)
    }

    /// Selection row background for Platinum lists and tables:
    /// full accent highlight when the window is active, muted neutral when inactive.
    public static func platinumRowHighlightU32(active: Bool = isWindowActive) -> ImU32 {
        if active {
            return platinumHighlightU32()
        }
        return isDarkMode ? 0xFF443B3B : 0xFFCCCCCC
    }

    /// Text color for Platinum list and table rows (white on active selection, muted on inactive selection).
    public static func platinumRowTextColor(selected: Bool, active: Bool = isWindowActive) -> ImVec4 {
        guard selected else {
            return isDarkMode
                ? ImVec4(0.925, 0.925, 0.950, 1.0)
                : ImVec4(0.0, 0.0, 0.0, 1.0)
        }
        return active ? ImVec4(1, 1, 1, 1) : platinumInactiveSelectionTextColor
    }

    /// Whether something of this size, drawn at the cursor, would be seen.
    public static func isRectVisible(_ size: ImVec2) -> Bool {
        ImGui.IsRectVisible(size)
    }

    // MARK: - Modifier Keys

    /// The modifier keys that are held, by the names printed on them.
    ///
    /// Dear ImGui swaps Command and Control while `ConfigMacOSXBehaviors` is on, so its own
    /// `KeySuper` and `KeyCtrl` must not be read for this.
    public static var heldModifiers: KeyModifiers {
        let io = ImGui.GetIO()
        let swapped = io.pointee.ConfigMacOSXBehaviors
        var held: KeyModifiers = []
        if swapped ? io.pointee.KeyCtrl : io.pointee.KeySuper { held.insert(.command) }
        if swapped ? io.pointee.KeySuper : io.pointee.KeyCtrl { held.insert(.ctrl) }
        if io.pointee.KeyShift { held.insert(.shift) }
        if io.pointee.KeyAlt { held.insert(.alt) }
        return held
    }

    /// Whether the key that adds to a selection is held: Command on a Mac, Ctrl elsewhere.
    public static var isMultiSelectKeyDown: Bool {
        // The swap described above makes this one field right on both.
        ImGui.GetIO().pointee.KeyCtrl
    }

    /// Characters for a controlled computer: what was typed this frame, and with Command, Control or
    /// Option held, which type no text, the characters on the keys that were pressed.
    /// - Parameter localKeys: Letters that this app handles itself with Command and Shift.
    public static func charactersToForward(exceptCommandShift localKeys: String) -> String {
        let io = ImGui.GetIO()
        guard !io.pointee.WantTextInput else { return "" }
        let held = heldModifiers
        guard !held.isDisjoint(with: [.command, .ctrl, .alt]) else { return typedCharacters }
        if held.isDisjoint(with: [.command, .ctrl]) {
            // Option and AltGr do type characters of their own on many keyboards.
            let typed = queuedCharacters
            if !typed.isEmpty { return typed }
        }
        let isLocalChord = held == [.command, .shift]
        var result = ""
        for (index, character) in "abcdefghijklmnopqrstuvwxyz".enumerated()
        where !(isLocalChord && localKeys.contains(character)) && ImGui.IsKeyPressed(ImGuiKey(ImGuiKey_A.rawValue + Int32(index)), true) {
            result += held.contains(.shift) ? character.uppercased() : String(character)
        }
        for (index, character) in "0123456789".enumerated()
        where ImGui.IsKeyPressed(ImGuiKey(ImGuiKey_0.rawValue + Int32(index)), true) {
            result.append(character)
        }
        for (key, character) in Self.punctuationKeys where ImGui.IsKeyPressed(key, true) {
            result.append(character)
        }
        return result
    }

    private static let punctuationKeys: [(ImGuiKey, Character)] = [
        (ImGuiKey_Space, " "), (ImGuiKey_Apostrophe, "'"), (ImGuiKey_Comma, ","), (ImGuiKey_Minus, "-"),
        (ImGuiKey_Period, "."), (ImGuiKey_Slash, "/"), (ImGuiKey_Semicolon, ";"), (ImGuiKey_Equal, "="),
        (ImGuiKey_LeftBracket, "["), (ImGuiKey_Backslash, "\\"), (ImGuiKey_RightBracket, "]"),
        (ImGuiKey_GraveAccent, "`"),
    ]

    /// Printable ASCII/Unicode characters typed this frame (empty when an InputText is focused).
    public static var typedCharacters: String {
        let io = ImGui.GetIO()
        guard !io.pointee.WantTextInput,
              !io.pointee.KeySuper,
              !io.pointee.KeyCtrl,
              !io.pointee.KeyAlt else {
            return ""
        }
        return queuedCharacters
    }

    /// Whether the user moved or pressed the mouse or typed something since the last frame.
    public static var hasUserInput: Bool {
        let io = ImGui.GetIO().pointee
        return io.MouseDelta.x != 0 || io.MouseDelta.y != 0 || io.MouseWheel != 0 || io.InputQueueCharacters.Size > 0
            || ImGui.IsAnyMouseDown()
    }

    /// Whether the window or child shows its last line.
    public static var isScrolledToEnd: Bool { ImGui.GetScrollY() >= ImGui.GetScrollMaxY() - 2 }

    private static var queuedCharacters: String {
        let queue = ImGui.GetIO().pointee.InputQueueCharacters
        guard queue.Size > 0, let data = queue.Data else { return "" }
        var result = ""
        for i in 0..<Int(queue.Size) {
            let codepoint = UInt32(data[i])
            if codepoint >= 0x20, let scalar = UnicodeScalar(codepoint) {
                result.append(Character(scalar))
            }
        }
        return result
    }

    // MARK: - Text Measurement

    /// Calculate the size of text without rendering it.
    public static func calcTextSize(_ text: String, wrapWidth: Float = 0) -> ImVec2 {
        ImGui.CalcTextSize(text, nil, false, wrapWidth)
    }

    /// Calculate the size of text using an optional font override.
    public static func calcTextSize(_ text: String, font: UnsafeMutablePointer<ImFont>?, wrapWidth: Float = 0) -> ImVec2 {
        if let font {
            ImGui.PushFont(font)
            defer { ImGui.PopFont() }
            return ImGui.CalcTextSize(text, nil, false, wrapWidth)
        }
        return ImGui.CalcTextSize(text, nil, false, wrapWidth)
    }

    @MainActor
    private static var pendingPinchMagnification: Float = 0

    /// Records a native trackpad pinch-to-zoom magnification delta (e.g. macOS `NSEvent.magnification`).
    @MainActor
    public static func addPinchMagnification(_ delta: Float) {
        pendingPinchMagnification += delta
    }

    /// Returns and clears any accumulated native trackpad pinch-to-zoom magnification delta for this frame.
    @MainActor
    public static func consumePinchMagnification() -> Float {
        let delta = pendingPinchMagnification
        pendingPinchMagnification = 0
        return delta
    }

    /// Forward a native macOS Edit menu command (Cut/Copy/Paste/Select All) into Dear ImGui's active text input.
    @MainActor
    public static func sendTextEditShortcut(_ key: ImGuiKey) {
        if NativeWindowManager.shared.isEnabled {
            NativeWindowManager.shared.sendTextEditShortcutToFocusedWindow(key)
        } else {
            CImGui_SendTextEditShortcut(key)
        }
    }
}

/// Temporarily pushes a custom font for its child components.
public struct WithFont: UIComponent {
    private let font: UnsafeMutablePointer<ImFont>?
    private let content: () -> Void

    public init(_ font: UnsafeMutablePointer<ImFont>?, @UIBuilder content: @escaping () -> Void) {
        self.font = font
        self.content = content
    }

    public func render() {
        if let font {
            ImGui.PushFont(font)
            defer { ImGui.PopFont() }
            content()
        } else {
            content()
        }
    }
}
