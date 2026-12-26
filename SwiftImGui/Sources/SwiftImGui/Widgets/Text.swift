import CImGui

// MARK: - Text

/// Displays unformatted text. Supports concatenation with `+` and
/// text-specific modifiers (`.foregroundColor`, `.wrapped`) that return
/// `Text`, allowing composition like:
///
///     Text("Hello, ") + Text("world!").foregroundColor(ImVec4(1, 0, 0, 1))
///
public struct Text: UIComponent {
    struct Segment {
        let content: String
        var color: ImVec4?
    }

    private var segments: [Segment]
    private var wrapPosX: Float?

    public init(_ content: String) {
        self.segments = [Segment(content: content)]
        self.wrapPosX = nil
    }

    private init(segments: [Segment], wrapPosX: Float?) {
        self.segments = segments
        self.wrapPosX = wrapPosX
    }

    // MARK: - Text-specific modifiers (return Text, composable with +)

    /// Sets the text color for all segments in this Text.
    public func foregroundColor(_ color: ImVec4) -> Text {
        let colored = segments.map { Segment(content: $0.content, color: color) }
        return Text(segments: colored, wrapPosX: wrapPosX)
    }

    /// Enables word wrapping at the current content region width.
    public func wrapped() -> Text {
        var copy = self
        copy.wrapPosX = 0
        return copy
    }

    /// Enables word wrapping at a specific window-local X coordinate.
    public func wrapped(at localPosX: Float) -> Text {
        var copy = self
        copy.wrapPosX = localPosX
        return copy
    }

    // MARK: - Concatenation

    public static func + (lhs: Text, rhs: Text) -> Text {
        Text(
            segments: lhs.segments + rhs.segments,
            wrapPosX: lhs.wrapPosX ?? rhs.wrapPosX
        )
    }

    // MARK: - Render

    public func render() {
        if let wrapPosX {
            ImGui.PushTextWrapPos(wrapPosX)
        }

        let dimInactive = !PlatinumIsWindowActive() && !PlatinumIsInDocumentSurface()
        for (i, segment) in segments.enumerated() {
            if i > 0 {
                ImGui.SameLine(0, 0)
            }
            if let color = segment.color {
                ImGui.PushStyleColor(Int32(ImGuiCol_Text.rawValue), color)
                ImGui.TextUnformatted(segment.content, nil)
                ImGui.PopStyleColor()
            } else if dimInactive {
                let disabledColor = ImGui.GetStyle().pointee.Colors.1  // ImGuiCol_TextDisabled
                ImGui.PushStyleColor(Int32(ImGuiCol_Text.rawValue), disabledColor)
                ImGui.TextUnformatted(segment.content, nil)
                ImGui.PopStyleColor()
            } else {
                ImGui.TextUnformatted(segment.content, nil)
            }
        }

        if wrapPosX != nil {
            ImGui.PopTextWrapPos()
        }
    }
}

// MARK: - TextColored

/// Displays colored text. Shortcut for `PushStyleColor(ImGuiCol_Text, ...); Text(...); PopStyleColor()`.
public struct TextColored: UIComponent {
    private let content: String
    private let color: ImVec4

    public init(_ content: String, color: ImVec4) {
        self.content = content
        self.color = color
    }

    public func render() {
        ImGui.PushStyleColor(Int32(ImGuiCol_Text.rawValue), color)
        ImGui.TextUnformatted(content, nil)
        ImGui.PopStyleColor()
    }
}

// MARK: - TextLink

/// Interactive underlined hyperlink text widget (wraps `ImGui::TextLink`).
public struct TextLink: UIComponent {
    private let label: String
    private let action: () -> Void

    public init(_ label: String, action: @escaping () -> Void) {
        self.label = label
        self.action = action
    }

    public func render() {
        if ImGui.TextLink(label) {
            action()
        }
    }
}

// MARK: - TextDisabled

/// Displays greyed-out (disabled) text.
public struct TextDisabled: UIComponent {
    private let content: String

    public init(_ content: String) {
        self.content = content
    }

    public func render() {
        let disabledColor = ImGui.GetStyle().pointee.Colors.1  // ImGuiCol_TextDisabled
        ImGui.PushStyleColor(Int32(ImGuiCol_Text.rawValue), disabledColor)
        ImGui.TextUnformatted(content, nil)
        ImGui.PopStyleColor()
    }
}

// MARK: - TextWrapped

/// Displays text with word wrapping at the current content region width.
public struct TextWrapped: UIComponent {
    private let content: String

    public init(_ content: String) {
        self.content = content
    }

    public func render() {
        ImGui.PushTextWrapPos(0)
        ImGui.TextUnformatted(content, nil)
        ImGui.PopTextWrapPos()
    }
}

// MARK: - LabelText

/// Displays text+label aligned the same way as value+label widgets.
public struct LabelText: UIComponent {
    private let label: String
    private let content: String

    public init(_ label: String, content: String) {
        self.label = label
        self.content = content
    }

    public func render() {
        // LabelText is a variadic C function that cannot be called from Swift.
        // Approximate its layout: value on the left (within item width), label on the right.
        let w = ImGui.CalcItemWidth()
        ImGui.PushItemWidth(w)
        ImGui.TextUnformatted(content, nil)
        ImGui.PopItemWidth()
        ImGui.SameLine(0, -1)
        ImGui.TextUnformatted(label, nil)
    }
}

// MARK: - BulletText

/// Displays a bullet point followed by text.
public struct BulletText: UIComponent {
    private let content: String
    private var isWrapped: Bool

    public init(_ content: String) {
        self.content = content
        self.isWrapped = false
    }

    /// Enables word wrapping for the bullet text.
    public func wrapped() -> BulletText {
        var copy = self
        copy.isWrapped = true
        return copy
    }

    public func render() {
        ImGui.Bullet()
        ImGui.SameLine(0, -1)
        if isWrapped {
            ImGui.PushTextWrapPos(0)
        }
        ImGui.TextUnformatted(content, nil)
        if isWrapped {
            ImGui.PopTextWrapPos()
        }
    }
}

// MARK: - SeparatorText

/// Displays a horizontal separator with text in it.
public struct SeparatorText: UIComponent {
    private let label: String

    public init(_ label: String) {
        self.label = label
    }

    public func render() {
        ImGui.SeparatorText(label)
    }
}

// MARK: - Value

/// Displays a value formatted as "prefix: value".
/// Provides overloads for Bool, Int, UInt, Float, and custom-formatted Float.
public struct Value: UIComponent {
    private let renderBlock: () -> Void

    /// Bool overload.
    public init(_ prefix: String, value: Bool) {
        renderBlock = {
            ImGui.Value(prefix, value)
        }
    }

    /// Int overload.
    public init(_ prefix: String, value: Int32) {
        renderBlock = {
            ImGui.Value(prefix, value)
        }
    }

    /// UInt overload.
    public init(_ prefix: String, value: UInt32) {
        renderBlock = {
            ImGui.Value(prefix, value)
        }
    }

    /// Float overload.
    public init(_ prefix: String, value: Float) {
        renderBlock = {
            ImGui.Value(prefix, value, nil)
        }
    }

    /// Float overload with format string.
    public init(_ prefix: String, value: Float, format: String) {
        renderBlock = {
            ImGui.Value(prefix, value, format)
        }
    }

    public func render() {
        renderBlock()
    }
}

// MARK: - ProgressBar

/// Displays a progress bar.
public struct ProgressBar: UIComponent {
    private let fraction: Float
    private var size: ImVec2
    private var overlay: String?

    public init(fraction: Float, size: ImVec2 = ImVec2(-Float.leastNormalMagnitude, 0), overlay: String? = nil) {
        self.fraction = fraction
        self.size = size
        self.overlay = overlay
    }

    /// Sets the size of the progress bar.
    public func size(_ size: ImVec2) -> ProgressBar {
        var copy = self
        copy.size = size
        return copy
    }

    /// Sets the overlay text displayed on the progress bar.
    public func overlay(_ text: String?) -> ProgressBar {
        var copy = self
        copy.overlay = text
        return copy
    }

    public func render() {
        if let overlay {
            ImGui.ProgressBar(fraction, size, overlay)
        } else {
            ImGui.ProgressBar(fraction, size, nil)
        }
    }
}
