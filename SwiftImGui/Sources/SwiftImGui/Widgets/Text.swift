import CImGui

// MARK: - Text

/// Displays unformatted text.
public struct Text: UIComponent {
    private let content: String

    public init(_ content: String) {
        self.content = content
    }

    public func render() {
        ImGui.TextUnformatted(content, nil)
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
        ImGui.TextColored(color, "%s", content)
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
        ImGui.TextDisabled("%s", content)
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
        ImGui.TextWrapped("%s", content)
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
        ImGui.LabelText(label, "%s", content)
    }
}

// MARK: - BulletText

/// Displays a bullet point followed by text.
public struct BulletText: UIComponent {
    private let content: String

    public init(_ content: String) {
        self.content = content
    }

    public func render() {
        ImGui.BulletText("%s", content)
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

    public init(fraction: Float, size: ImVec2 = ImVec2(x: -Float.leastNormalMagnitude, y: 0), overlay: String? = nil) {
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
