import CImGui

// MARK: - ColorEdit3

/// A color editor for 3 floats (RGB).
public struct ColorEdit3: UIComponent {
    private let label: String
    private let color: Binding<(Float, Float, Float)>
    private var flags: ImGuiColorEditFlags
    private var onChange: (() -> Void)?

    public init(_ label: String, color: Binding<(Float, Float, Float)>, flags: ImGuiColorEditFlags = ImGuiColorEditFlags(0)) {
        self.label = label
        self.color = color
        self.flags = flags
    }

    public func flags(_ flags: ImGuiColorEditFlags) -> ColorEdit3 {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping () -> Void) -> ColorEdit3 {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        var v = color.value
        let changed = withUnsafeMutablePointer(to: &v.0) { ptr in
            ImGui.ColorEdit3(label, ptr, flags)
        }
        if changed {
            color.value = v
            onChange?()
        }
    }
}

// MARK: - ColorEdit4

/// A color editor for 4 floats (RGBA).
public struct ColorEdit4: UIComponent {
    private let label: String
    private let color: Binding<(Float, Float, Float, Float)>
    private var flags: ImGuiColorEditFlags
    private var onChange: (() -> Void)?

    public init(_ label: String, color: Binding<(Float, Float, Float, Float)>, flags: ImGuiColorEditFlags = ImGuiColorEditFlags(0)) {
        self.label = label
        self.color = color
        self.flags = flags
    }

    public func flags(_ flags: ImGuiColorEditFlags) -> ColorEdit4 {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping () -> Void) -> ColorEdit4 {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        var v = color.value
        let changed = withUnsafeMutablePointer(to: &v.0) { ptr in
            ImGui.ColorEdit4(label, ptr, flags)
        }
        if changed {
            color.value = v
            onChange?()
        }
    }
}

// MARK: - ColorPicker3

/// A color picker for 3 floats (RGB).
public struct ColorPicker3: UIComponent {
    private let label: String
    private let color: Binding<(Float, Float, Float)>
    private var flags: ImGuiColorEditFlags
    private var onChange: (() -> Void)?

    public init(_ label: String, color: Binding<(Float, Float, Float)>, flags: ImGuiColorEditFlags = ImGuiColorEditFlags(0)) {
        self.label = label
        self.color = color
        self.flags = flags
    }

    public func flags(_ flags: ImGuiColorEditFlags) -> ColorPicker3 {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping () -> Void) -> ColorPicker3 {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        var v = color.value
        let changed = withUnsafeMutablePointer(to: &v.0) { ptr in
            ImGui.ColorPicker3(label, ptr, flags)
        }
        if changed {
            color.value = v
            onChange?()
        }
    }
}

// MARK: - ColorPicker4

/// A color picker for 4 floats (RGBA) with optional reference color.
public struct ColorPicker4: UIComponent {
    private let label: String
    private let color: Binding<(Float, Float, Float, Float)>
    private var flags: ImGuiColorEditFlags
    private var refColor: (Float, Float, Float, Float)?
    private var onChange: (() -> Void)?

    public init(_ label: String, color: Binding<(Float, Float, Float, Float)>, flags: ImGuiColorEditFlags = ImGuiColorEditFlags(0), refColor: (Float, Float, Float, Float)? = nil) {
        self.label = label
        self.color = color
        self.flags = flags
        self.refColor = refColor
    }

    public func flags(_ flags: ImGuiColorEditFlags) -> ColorPicker4 {
        var copy = self; copy.flags = flags; return copy
    }

    public func refColor(_ ref: (Float, Float, Float, Float)?) -> ColorPicker4 {
        var copy = self; copy.refColor = ref; return copy
    }

    public func onChange(_ handler: @escaping () -> Void) -> ColorPicker4 {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        var v = color.value
        let changed: Bool
        if var ref = refColor {
            changed = withUnsafeMutablePointer(to: &v.0) { colPtr in
                withUnsafeMutablePointer(to: &ref.0) { refPtr in
                    ImGui.ColorPicker4(label, colPtr, flags, refPtr)
                }
            }
        } else {
            changed = withUnsafeMutablePointer(to: &v.0) { colPtr in
                ImGui.ColorPicker4(label, colPtr, flags, nil)
            }
        }
        if changed {
            color.value = v
            onChange?()
        }
    }
}

// MARK: - ColorButton

/// A small colored rectangle button. Displays a tooltip with the color on hover.
public struct ColorButton: UIComponent {
    private let descriptionID: String
    private let color: ImVec4
    private var flags: ImGuiColorEditFlags
    private var size: ImVec2
    private var action: (() -> Void)?

    public init(_ descriptionID: String, color: ImVec4, flags: ImGuiColorEditFlags = ImGuiColorEditFlags(0), size: ImVec2 = ImVec2(x: 0, y: 0)) {
        self.descriptionID = descriptionID
        self.color = color
        self.flags = flags
        self.size = size
    }

    public func flags(_ flags: ImGuiColorEditFlags) -> ColorButton {
        var copy = self; copy.flags = flags; return copy
    }

    public func size(_ size: ImVec2) -> ColorButton {
        var copy = self; copy.size = size; return copy
    }

    /// Sets the action closure called when the color button is clicked.
    public func onPress(_ action: @escaping () -> Void) -> ColorButton {
        var copy = self; copy.action = action; return copy
    }

    public func render() {
        if ImGui.ColorButton(descriptionID, color, flags, size) {
            action?()
        }
    }
}
