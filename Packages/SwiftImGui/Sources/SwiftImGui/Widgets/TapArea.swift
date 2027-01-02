import CImGui

/// An area that reacts to clicks and drags, like the gestures of SwiftUI.
///
/// An interactive region that handles hit testing, occlusion, and input
/// routing automatically — like SwiftUI gesture modifiers.
///
/// Uses `InvisibleButton` under the hood so all pointer events participate
/// in ImGui's widget system.  You never need to call `IsWindowHovered` or
/// `IsMouseClicked` manually.
///
/// ```swift
/// TapArea("cell_\(i)", size: ImVec2(80, 80)) {
///     IconRenderer.drawIcon(...)
///     Text(item.name)
/// }
/// .onTap { select(i) }
/// .onDoubleTap { open(item) }
/// .onRightClick { showMenu() }
/// ```
public struct TapArea: UIComponent {
    private let id: String
    private let size: ImVec2
    private var _navFocusable: Bool = true
    private let content: (() -> Void)?
    private var _onTap: (() -> Void)?
    private var _onDoubleTap: (() -> Void)?
    private var _onRightClick: (() -> Void)?
    private var _onHover: ((Bool) -> Void)?
    private var _onMouseDown: (() -> Void)?

    public init(
        _ id: String,
        size: ImVec2,
        navFocusable: Bool = true,
        @UIBuilder content: @escaping () -> Void
    ) {
        self.id = id
        self.size = size
        self._navFocusable = navFocusable
        self.content = content
    }

    public init(
        _ id: String,
        size: ImVec2,
        navFocusable: Bool = true
    ) {
        self.id = id
        self.size = size
        self._navFocusable = navFocusable
        self.content = nil
    }

    // MARK: - Modifiers

    /// Controls whether this TapArea participates in keyboard Tab/arrow navigation.
    public func navFocusable(_ enabled: Bool) -> TapArea {
        var copy = self
        copy._navFocusable = enabled
        return copy
    }

    /// Called on left-click (single tap).
    public func onTap(_ action: @escaping () -> Void) -> TapArea {
        var copy = self
        copy._onTap = action
        return copy
    }

    /// Called on left double-click.
    public func onDoubleTap(_ action: @escaping () -> Void) -> TapArea {
        var copy = self
        copy._onDoubleTap = action
        return copy
    }

    /// Called on right-click.
    public func onRightClick(_ action: @escaping () -> Void) -> TapArea {
        var copy = self
        copy._onRightClick = action
        return copy
    }

    /// Called each frame with the current hover state.
    public func onHover(_ action: @escaping (Bool) -> Void) -> TapArea {
        var copy = self
        copy._onHover = action
        return copy
    }

    /// Called when the left mouse button is pressed down on this area.
    public func onMouseDown(_ action: @escaping () -> Void) -> TapArea {
        var copy = self
        copy._onMouseDown = action
        return copy
    }

    // MARK: - Render

    public func render() {
        // Save cursor so we can render content at the same position.
        let cursorPos = ImGui.GetCursorPos()
        let screenOrigin = ImGui.GetCursorScreenPos()

        // ImGui asserts InvisibleButton size must be non-zero.
        let safeSize = ImVec2(max(size.x, 1), max(size.y, 1))

        // InvisibleButton handles hit testing, occlusion, and keyboard focus (when navFocusable).
        let btnFlags = _navFocusable ? ImGuiButtonFlags(ImGuiButtonFlags_EnableNav.rawValue) : 0
        let clicked = ImGui.InvisibleButton(id, safeSize, btnFlags)
        let itemID = ImGui.GetItemID()
        let navFocused = _navFocusable && CImGui_IsNavFocusOnItem(itemID)

        let hovered = ImGui.IsItemHovered(0)
        let rightClicked = hovered
            && ImGui.IsMouseClicked(ImGuiMouseButton(ImGuiMouseButton_Right.rawValue), false)
        let doubleClicked = hovered
            && ImGui.IsMouseDoubleClicked(ImGuiMouseButton(ImGuiMouseButton_Left.rawValue))

        // Fire callbacks
        if doubleClicked {
            _onDoubleTap?()
        } else if clicked {
            _onTap?()
        }

        if rightClicked {
            _onRightClick?()
        }

        _onHover?(hovered)

        if hovered && ImGui.IsMouseClicked(ImGuiMouseButton(ImGuiMouseButton_Left.rawValue), false) {
            _onMouseDown?()
        }

        // Rewind cursor and render content on top of the invisible button.
        if let content {
            let afterPos = ImGui.GetCursorPos()
            ImGui.SetCursorPos(cursorPos)
            ImGui.BeginGroup()
            content()
            ImGui.EndGroup()
            ImGui.SetCursorPos(afterPos)
            ImGui.Dummy(ImVec2(0, 0))
        }

        // Draw crisp 2px Platinum focus ring over the cell when keyboard-focused.
        if navFocused && PlatinumIsWindowActive(), let dl = ImGui.GetWindowDrawList() {
            PlatinumDrawFocusRing(dl, screenOrigin, ImVec2(screenOrigin.x + safeSize.x, screenOrigin.y + safeSize.y), true)
        }
    }
}
