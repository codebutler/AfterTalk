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
/// Always calls `ImGui.End()` regardless of whether `Begin` returns true,
/// as required by the ImGui API contract.
///
/// Size, position, size constraints, and content size are attached directly to
/// `Window` via modifiers (`.size(...)`, `.position(...)`, `.sizeConstraints(...)`,
/// `.contentSize(...)`) so they are applied immediately before `ImGui.Begin` and
/// can never leak onto a sibling window.
public struct Window: UIComponent {
    /// Bottom grow-box gutter height (15pt) reserved by resizable Platinum WDEF 64 windows.
    public static let resizableBottomGutter: Float = 15

    /// Bottom gutter height for the currently rendering window (0 for non-resizable/auto-resized windows).
    public private(set) static var currentBottomGutter: Float = 0

    let name: String
    var open: Binding<Bool>?
    var flags: ImGuiWindowFlags
    var isPalette: Bool
    var nextSize: (size: ImVec2, cond: ImGuiCond)?
    var nextPos: (pos: ImVec2, cond: ImGuiCond, pivot: ImVec2)?
    var nextSizeConstraints: (min: ImVec2, max: ImVec2)?
    var nextContentSize: ImVec2?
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
        flags: ImGuiWindowFlags = 0,
        @UIBuilder content: @escaping () -> Void
    ) {
        self.name = name
        self.open = open
        self.flags = flags
        self.isPalette = isPalette
        if let size { self.nextSize = (size, sizeCondition.rawValue) }
        if let position { self.nextPos = (position, positionCondition.rawValue, pivot) }
        if let minSize, let maxSize { self.nextSizeConstraints = (minSize, maxSize) }
        self.nextContentSize = contentSize
        self.content = content
    }

    public func render() {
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

        let visible: Bool
        if let open {
            visible = open.withUnsafeMutablePointer { ptr in
                ImGui.Begin(name, ptr, flags)
            }
        } else {
            visible = ImGui.Begin(name, nil, flags)
        }

        if visible {
            if ImGui.IsWindowFocused(ImGuiFocusedFlags(ImGuiFocusedFlags_RootAndChildWindows.rawValue)) {
                WindowFocusTracker.shared.recordFocus(windowName: name, isPalette: isPalette)
            }
            let isResizable = (flags & Int32(ImGuiWindowFlags_NoResize.rawValue)) == 0
                && (flags & Int32(ImGuiWindowFlags_AlwaysAutoResize.rawValue)) == 0
            let prevGutter = Window.currentBottomGutter
            Window.currentBottomGutter = isResizable ? Window.resizableBottomGutter : 0
            defer { Window.currentBottomGutter = prevGutter }
            content()
        }

        ImGui.End()
    }

    // MARK: - Modifiers

    /// Returns a copy with the specified window flags.
    public func windowFlags(_ flags: ImGuiWindowFlags) -> Window {
        var copy = self
        copy.flags = flags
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
}
