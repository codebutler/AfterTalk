import CImGui

/// Condition controlling when a window's size, position, or collapsed state is applied.
public enum WindowCondition {
    case always
    case once
    case firstUseEver
    case appearing

    public var rawValue: ImGuiCond {
        switch self {
        case .always: return ImGuiCond(ImGuiCond_Always.rawValue)
        case .once: return ImGuiCond(ImGuiCond_Once.rawValue)
        case .firstUseEver: return ImGuiCond(ImGuiCond_FirstUseEver.rawValue)
        case .appearing: return ImGuiCond(ImGuiCond_Appearing.rawValue)
        }
    }
}

/// A top-level ImGui window created with `Begin`/`End`.
///
/// In native multi-window mode (`NativeWindowManager.shared.isEnabled`), each top-level
/// `Window` automatically maps to its own native OS window (`NSWindow` on macOS, `SDL_Window`
/// on Linux Wayland/X11) and its own `ImGuiContext` sharing the application's `ImFontAtlas`.
///
/// Size, position, size constraints, content size, and style overrides are attached directly
/// to `Window` via parameters or modifiers so they execute inside the window's own context
/// and can never leak onto a sibling window.
public struct Window: UIComponent {
    /// Bottom grow-box gutter height (15pt) reserved by resizable Platinum WDEF 64 windows.
    public static let resizableBottomGutter: Float = 15

    /// Bottom gutter height for the currently rendering window (0 for non-resizable/auto-resized windows).
    public internal(set) static var currentBottomGutter: Float = 0

    let name: String
    var open: Binding<Bool>?
    var flags: ImGuiWindowFlags
    var isPalette: Bool
    var isModal: Bool
    var nextSize: (size: ImVec2, cond: ImGuiCond)?
    var nextPos: (pos: ImVec2, cond: ImGuiCond, pivot: ImVec2)?
    var nextSizeConstraints: (min: ImVec2, max: ImVec2)?
    var nextContentSize: ImVec2?
    var styleOverrides: [WindowStyleOverride] = []
    var customDragStrip: PlatinumDragStrip? = nil
    var onZoom: (() -> Void)?
    let content: () -> Void

    @discardableResult
    public init(
        _ name: String,
        open: Binding<Bool>? = nil,
        size: ImVec2? = nil,
        sizeCondition: WindowCondition = .always,
        position: ImVec2? = nil,
        positionCondition: WindowCondition = .firstUseEver,
        pivot: ImVec2 = ImVec2(0, 0),
        minSize: ImVec2? = nil,
        maxSize: ImVec2? = nil,
        contentSize: ImVec2? = nil,
        isPalette: Bool = false,
        isModal: Bool = false,
        flags: ImGuiWindowFlags = 0,
        onZoom: (() -> Void)? = nil,
        @UIBuilder content: @escaping () -> Void
    ) {
        self.name = name
        self.open = open
        self.flags = flags
        self.isPalette = isPalette
        self.isModal = isModal
        if let size { self.nextSize = (size, sizeCondition.rawValue) }
        if let position { self.nextPos = (position, positionCondition.rawValue, pivot) }
        if let minSize, let maxSize { self.nextSizeConstraints = (minSize, maxSize) }
        self.nextContentSize = contentSize
        self.onZoom = onZoom
        self.content = content
    }

    public func render() {
        if NativeWindowManager.shared.isEnabled && NativeWindowManager.shared.currentRenderingWindowKey == nil {
            NativeWindowManager.shared.renderWindow(NativeWindowSpec(
                name: name,
                open: open,
                flags: flags,
                isPalette: isPalette,
                isModal: isModal,
                nextSize: nextSize,
                nextPos: nextPos,
                nextSizeConstraints: nextSizeConstraints,
                nextContentSize: nextContentSize,
                styleOverrides: styleOverrides,
                customDragStrip: customDragStrip,
                onZoom: onZoom,
                content: content
            ))
            return
        }

        for ov in styleOverrides {
            ov.push()
        }

        if let pos = nextPos {
            ImGui.SetNextWindowPos(pos.pos, pos.cond, pos.pivot)
        }
        if let sz = nextSize {
            ImGui.SetNextWindowSize(sz.size, sz.cond)
        }
        if let constraints = nextSizeConstraints {
            ImGui.SetNextWindowSizeConstraints(constraints.min, constraints.max)
        }
        if let contentSz = nextContentSize {
            ImGui.SetNextWindowContentSize(contentSz)
        }

        PlatinumSetNextWindowHasZoomButton(onZoom != nil)

        let visible: Bool
        if let open {
            visible = open.withUnsafeMutablePointer { ptr in
                ImGui.Begin(name, ptr, flags)
            }
        } else {
            visible = ImGui.Begin(name, nil, flags)
        }

        let zoomClicked = PlatinumConsumeWindowZoomClicked()

        if visible {
            if ImGui.IsWindowFocused(ImGuiFocusedFlags(ImGuiFocusedFlags_RootAndChildWindows.rawValue)) {
                WindowFocusTracker.shared.recordFocus(windowName: name, isPalette: isPalette)
            }
            let hasTitleBar = (flags & Int32(ImGuiWindowFlags_NoTitleBar.rawValue)) == 0
            let isResizable = (flags & Int32(ImGuiWindowFlags_NoResize.rawValue)) == 0
                && (flags & Int32(ImGuiWindowFlags_AlwaysAutoResize.rawValue)) == 0
            let prevGutter = Window.currentBottomGutter
            Window.currentBottomGutter = (isResizable && hasTitleBar) ? Window.resizableBottomGutter : 0
            defer { Window.currentBottomGutter = prevGutter }
            content()
        }

        ImGui.End()

        for ov in styleOverrides.reversed() {
            ov.pop()
        }

        if zoomClicked {
            onZoom?()
        }
    }

    // MARK: - Modifiers

    /// Attaches a Classic Mac OS 8/9 Platinum titlebar Zoom Box callback to this window.
    public func onZoom(_ handler: @escaping () -> Void) -> Window {
        var copy = self
        copy.onZoom = handler
        return copy
    }

    /// Defines a draggable top strip for borderless (`ImGuiWindowFlags_NoTitleBar`) floating panels.
    public func dragStrip(height: Float, leftExclude: Float = 0, rightExclude: Float = 0) -> Window {
        var copy = self
        copy.customDragStrip = PlatinumDragStrip(
            height: height,
            leftExclude: leftExclude,
            rightExclude: rightExclude
        )
        return copy
    }

    /// Returns a copy with the specified window flags.
    public func windowFlags(_ flags: ImGuiWindowFlags) -> Window {
        var copy = self
        copy.flags = flags
        return copy
    }

    /// Marks this window as a modal/transient dialog (sets `SDL_SetWindowParent` + `SDL_SetWindowModal` on Linux).
    public func modal(_ isModal: Bool = true) -> Window {
        var copy = self
        copy.isModal = isModal
        return copy
    }

    /// Sets the window's size immediately before `Begin`.
    public func size(_ size: ImVec2, condition: WindowCondition = .always) -> Window {
        var copy = self
        copy.nextSize = (size, condition.rawValue)
        return copy
    }

    /// Sets the window's size immediately before `Begin` using a raw `ImGuiCond`.
    public func size(_ size: ImVec2, cond: ImGuiCond) -> Window {
        var copy = self
        copy.nextSize = (size, cond)
        return copy
    }

    /// Sets the window's position immediately before `Begin`.
    public func position(
        _ pos: ImVec2,
        condition: WindowCondition = .firstUseEver,
        pivot: ImVec2 = ImVec2(0, 0)
    ) -> Window {
        var copy = self
        copy.nextPos = (pos, condition.rawValue, pivot)
        return copy
    }

    /// Sets the window's position immediately before `Begin` using a raw `ImGuiCond`.
    public func position(
        _ pos: ImVec2,
        cond: ImGuiCond,
        pivot: ImVec2 = ImVec2(0, 0)
    ) -> Window {
        var copy = self
        copy.nextPos = (pos, cond, pivot)
        return copy
    }

    /// Sets min/max resize constraints immediately before `Begin`.
    public func sizeConstraints(min: ImVec2, max: ImVec2) -> Window {
        var copy = self
        copy.nextSizeConstraints = (min, max)
        return copy
    }

    /// Sets the window's content size immediately before `Begin`.
    public func contentSize(_ size: ImVec2) -> Window {
        var copy = self
        copy.nextContentSize = size
        return copy
    }

    /// Applies a float style var inside this window's own `ImGuiContext`.
    public func styleVar(_ idx: ImGuiStyleVar, _ value: Float) -> Window {
        var copy = self
        copy.styleOverrides.append(.floatVar(idx, value))
        return copy
    }

    /// Applies an `ImVec2` style var inside this window's own `ImGuiContext`.
    public func styleVar(_ idx: ImGuiStyleVar, _ value: ImVec2) -> Window {
        var copy = self
        copy.styleOverrides.append(.vec2Var(idx, value))
        return copy
    }

    /// Applies a style color inside this window's own `ImGuiContext`.
    public func styleColor(_ idx: ImGuiCol, _ color: ImVec4) -> Window {
        var copy = self
        copy.styleOverrides.append(.color(idx, color))
        return copy
    }

    /// Applies standard Classic Mac OS 8/9 Platinum dialog interior padding (`12pt` on all sides).
    public func dialogPadding(_ padding: ImVec2 = DialogButtonBar.dialogWindowPadding) -> Window {
        styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), padding)
    }
}
