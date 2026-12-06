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
        let v = color.value
        var arr: [Float] = [v.0, v.1, v.2]
        let changed = arr.withUnsafeMutableBufferPointer { buf in
            ImGui.ColorEdit3(label, buf.baseAddress, flags)
        }
        if changed {
            color.value = (arr[0], arr[1], arr[2])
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
        let v = color.value
        var arr: [Float] = [v.0, v.1, v.2, v.3]
        let changed = arr.withUnsafeMutableBufferPointer { buf in
            ImGui.ColorEdit4(label, buf.baseAddress, flags)
        }
        if changed {
            color.value = (arr[0], arr[1], arr[2], arr[3])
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
        let v = color.value
        var arr: [Float] = [v.0, v.1, v.2]
        let changed = arr.withUnsafeMutableBufferPointer { buf in
            ImGui.ColorPicker3(label, buf.baseAddress, flags)
        }
        if changed {
            color.value = (arr[0], arr[1], arr[2])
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
        let v = color.value
        var arr: [Float] = [v.0, v.1, v.2, v.3]
        let changed: Bool
        if let ref = refColor {
            let refArr: [Float] = [ref.0, ref.1, ref.2, ref.3]
            changed = arr.withUnsafeMutableBufferPointer { colBuf in
                refArr.withUnsafeBufferPointer { refBuf in
                    ImGui.ColorPicker4(label, colBuf.baseAddress, flags, refBuf.baseAddress)
                }
            }
        } else {
            changed = arr.withUnsafeMutableBufferPointer { colBuf in
                ImGui.ColorPicker4(label, colBuf.baseAddress, flags, nil)
            }
        }
        if changed {
            color.value = (arr[0], arr[1], arr[2], arr[3])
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

    public init(_ descriptionID: String, color: ImVec4, flags: ImGuiColorEditFlags = ImGuiColorEditFlags(0), size: ImVec2 = ImVec2(0, 0)) {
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
