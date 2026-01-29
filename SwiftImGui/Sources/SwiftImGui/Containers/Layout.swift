import CImGui

// MARK: - SetNextWindowPos

/// Configures the position of the next window.
///
/// Wraps `ImGui.SetNextWindowPos`. Must be rendered immediately before
/// the `Window` it applies to.
///
/// Usage:
/// ```swift
/// SetNextWindowPos(ImVec2(x: 100, y: 100))
/// Window("Positioned") { ... }
/// ```
public struct SetNextWindowPos: UIComponent {
    let pos: ImVec2
    var cond: ImGuiCond
    var pivot: ImVec2

    public init(
        _ pos: ImVec2,
        cond: ImGuiCond = ImGuiCond(rawValue: 0),
        pivot: ImVec2 = ImVec2(x: 0, y: 0)
    ) {
        self.pos = pos
        self.cond = cond
        self.pivot = pivot
    }

    public func render() {
        ImGui.SetNextWindowPos(pos, cond, pivot)
    }

    /// Returns a copy with the specified condition.
    public func condition(_ cond: ImGuiCond) -> SetNextWindowPos {
        var copy = self
        copy.cond = cond
        return copy
    }

    /// Returns a copy with the specified pivot point.
    public func pivot(_ pivot: ImVec2) -> SetNextWindowPos {
        var copy = self
        copy.pivot = pivot
        return copy
    }
}

// MARK: - SetNextWindowSize

/// Configures the size of the next window.
///
/// Wraps `ImGui.SetNextWindowSize`. Must be rendered immediately before
/// the `Window` it applies to.
///
/// Usage:
/// ```swift
/// SetNextWindowSize(ImVec2(x: 400, y: 300))
/// Window("Sized") { ... }
/// ```
public struct SetNextWindowSize: UIComponent {
    let size: ImVec2
    var cond: ImGuiCond

    public init(
        _ size: ImVec2,
        cond: ImGuiCond = ImGuiCond(rawValue: 0)
    ) {
        self.size = size
        self.cond = cond
    }

    public func render() {
        ImGui.SetNextWindowSize(size, cond)
    }

    /// Returns a copy with the specified condition.
    public func condition(_ cond: ImGuiCond) -> SetNextWindowSize {
        var copy = self
        copy.cond = cond
        return copy
    }
}

// MARK: - SetNextWindowSizeConstraints

/// Configures min/max size constraints for the next window.
///
/// Wraps `ImGui.SetNextWindowSizeConstraints`.
///
/// Usage:
/// ```swift
/// SetNextWindowSizeConstraints(
///     min: ImVec2(x: 200, y: 100),
///     max: ImVec2(x: 800, y: 600)
/// )
/// Window("Constrained") { ... }
/// ```
public struct SetNextWindowSizeConstraints: UIComponent {
    let sizeMin: ImVec2
    let sizeMax: ImVec2

    public init(
        min sizeMin: ImVec2,
        max sizeMax: ImVec2
    ) {
        self.sizeMin = sizeMin
        self.sizeMax = sizeMax
    }

    public func render() {
        ImGui.SetNextWindowSizeConstraints(sizeMin, sizeMax)
    }
}

// MARK: - SetNextWindowContentSize

/// Configures the content size of the next window.
///
/// Wraps `ImGui.SetNextWindowContentSize`. This sets the size of the
/// content area which determines scrollbar ranges.
///
/// Usage:
/// ```swift
/// SetNextWindowContentSize(ImVec2(x: 500, y: 0))
/// Window("Wide Content") { ... }
/// ```
public struct SetNextWindowContentSize: UIComponent {
    let size: ImVec2

    public init(_ size: ImVec2) {
        self.size = size
    }

    public func render() {
        ImGui.SetNextWindowContentSize(size)
    }
}

// MARK: - SetNextWindowCollapsed

/// Configures the collapsed state of the next window.
///
/// Wraps `ImGui.SetNextWindowCollapsed`.
///
/// Usage:
/// ```swift
/// SetNextWindowCollapsed(true)
/// Window("Starts Collapsed") { ... }
/// ```
public struct SetNextWindowCollapsed: UIComponent {
    let collapsed: Bool
    var cond: ImGuiCond

    public init(
        _ collapsed: Bool,
        cond: ImGuiCond = ImGuiCond(rawValue: 0)
    ) {
        self.collapsed = collapsed
        self.cond = cond
    }

    public func render() {
        ImGui.SetNextWindowCollapsed(collapsed, cond)
    }

    /// Returns a copy with the specified condition.
    public func condition(_ cond: ImGuiCond) -> SetNextWindowCollapsed {
        var copy = self
        copy.cond = cond
        return copy
    }
}

// MARK: - SetNextWindowFocus

/// Sets the next window to be focused (brought to front and given keyboard focus).
///
/// Wraps `ImGui.SetNextWindowFocus`.
///
/// Usage:
/// ```swift
/// SetNextWindowFocus()
/// Window("Focused") { ... }
/// ```
public struct SetNextWindowFocus: UIComponent {
    public init() {}

    public func render() {
        ImGui.SetNextWindowFocus()
    }
}

// MARK: - SetNextWindowScroll

/// Configures the scroll position of the next window.
///
/// Wraps `ImGui.SetNextWindowScroll`.
///
/// Usage:
/// ```swift
/// SetNextWindowScroll(ImVec2(x: 0, y: 100))
/// Window("Scrolled") { ... }
/// ```
public struct SetNextWindowScroll: UIComponent {
    let scroll: ImVec2

    public init(_ scroll: ImVec2) {
        self.scroll = scroll
    }

    public func render() {
        ImGui.SetNextWindowScroll(scroll)
    }
}

// MARK: - SetNextWindowBgAlpha

/// Configures the background alpha of the next window.
///
/// Wraps `ImGui.SetNextWindowBgAlpha`.
///
/// Usage:
/// ```swift
/// SetNextWindowBgAlpha(0.5)
/// Window("Translucent") { ... }
/// ```
public struct SetNextWindowBgAlpha: UIComponent {
    let alpha: Float

    public init(_ alpha: Float) {
        self.alpha = alpha
    }

    public func render() {
        ImGui.SetNextWindowBgAlpha(alpha)
    }
}
