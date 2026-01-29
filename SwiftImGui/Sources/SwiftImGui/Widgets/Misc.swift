import CImGui

/// Calls `ImGui::Separator` to draw a horizontal separator line.
public struct Separator: UIComponent {
    public init() {}

    public func render() {
        ImGui.Separator()
    }
}

/// Calls `ImGui::SameLine` to place the next widget on the same line as the previous one.
public struct SameLine: UIComponent {
    private var offsetFromStartX: Float
    private var spacing: Float

    public init(offsetFromStartX: Float = 0.0, spacing: Float = -1.0) {
        self.offsetFromStartX = offsetFromStartX
        self.spacing = spacing
    }

    public func render() {
        ImGui.SameLine(offsetFromStartX, spacing)
    }

    /// Sets the offset from the start of the line.
    public func offsetFromStartX(_ offset: Float) -> SameLine {
        var copy = self
        copy.offsetFromStartX = offset
        return copy
    }

    /// Sets the spacing between items.
    public func spacing(_ spacing: Float) -> SameLine {
        var copy = self
        copy.spacing = spacing
        return copy
    }
}

/// Calls `ImGui::NewLine` to move the cursor to a new line.
public struct NewLine: UIComponent {
    public init() {}

    public func render() {
        ImGui.NewLine()
    }
}

/// Calls `ImGui::Spacing` to add vertical spacing.
public struct Spacing: UIComponent {
    public init() {}

    public func render() {
        ImGui.Spacing()
    }
}

/// Calls `ImGui::Dummy` to add an invisible item of a given size for layout purposes.
public struct Dummy: UIComponent {
    private let size: ImVec2

    public init(size: ImVec2) {
        self.size = size
    }

    public init(width: Float, height: Float) {
        self.size = ImVec2(x: width, y: height)
    }

    public func render() {
        ImGui.Dummy(size)
    }
}

/// Calls `ImGui::Indent` to increase the indentation level.
public struct Indent: UIComponent {
    private var indentWidth: Float

    public init(_ indentWidth: Float = 0.0) {
        self.indentWidth = indentWidth
    }

    public func render() {
        ImGui.Indent(indentWidth)
    }
}

/// Calls `ImGui::Unindent` to decrease the indentation level.
public struct Unindent: UIComponent {
    private var indentWidth: Float

    public init(_ indentWidth: Float = 0.0) {
        self.indentWidth = indentWidth
    }

    public func render() {
        ImGui.Unindent(indentWidth)
    }
}

/// Wraps `BeginDisabled`/`EndDisabled` to disable a group of widgets.
public struct BeginDisabled: UIComponent {
    private var disabled: Bool
    private let content: [UIComponent]

    public init(
        _ disabled: Bool = true,
        @UIBuilder content: () -> [UIComponent]
    ) {
        self.disabled = disabled
        self.content = content()
    }

    public func render() {
        ImGui.BeginDisabled(disabled)
        for component in content {
            component.render()
        }
        ImGui.EndDisabled()
    }

    /// Sets whether the content is disabled.
    public func disabled(_ disabled: Bool) -> BeginDisabled {
        var copy = self
        copy.disabled = disabled
        return copy
    }
}

/// Wraps `PushItemWidth`/`PopItemWidth` to set the width of input widgets for contained children.
public struct PushItemWidth: UIComponent {
    private let width: Float
    private let content: [UIComponent]

    public init(
        _ width: Float,
        @UIBuilder content: () -> [UIComponent]
    ) {
        self.width = width
        self.content = content()
    }

    public func render() {
        ImGui.PushItemWidth(width)
        for component in content {
            component.render()
        }
        ImGui.PopItemWidth()
    }
}

/// Calls `ImGui::SetNextItemWidth` to set the width of the next input widget.
public struct SetNextItemWidth: UIComponent {
    private let width: Float

    public init(_ width: Float) {
        self.width = width
    }

    public func render() {
        ImGui.SetNextItemWidth(width)
    }
}

/// Calls `ImGui::AlignTextToFramePadding` to vertically align text baseline
/// to match the frame padding of surrounding framed items.
public struct AlignTextToFramePadding: UIComponent {
    public init() {}

    public func render() {
        ImGui.AlignTextToFramePadding()
    }
}

/// Calls `ImGui::Bullet` to render a bullet point.
public struct Bullet: UIComponent {
    public init() {}

    public func render() {
        ImGui.Bullet()
    }
}
