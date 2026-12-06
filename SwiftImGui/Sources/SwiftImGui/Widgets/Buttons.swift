import CImGui

// MARK: - Button

/// A standard clickable button.
public struct Button: UIComponent {
    private let label: String
    private var size: ImVec2
    private var isDefaultButton: Bool = false
    private var action: (() -> Void)?

    public init(_ label: String, size: ImVec2 = ImVec2(0, 0), action: (() -> Void)? = nil) {
        self.label = label
        self.size = size
        self.action = action
    }

    /// Sets the button size.
    public func size(_ size: ImVec2) -> Button {
        var copy = self
        copy.size = size
        return copy
    }

    /// Renders this button with the Mac OS 9 Platinum 3px default button ring (CDEF 23).
    public func isDefault(_ isDefault: Bool = true) -> Button {
        var copy = self
        copy.isDefaultButton = isDefault
        return copy
    }

    /// Sets the action closure called when the button is clicked.
    public func onPress(_ action: @escaping () -> Void) -> Button {
        var copy = self
        copy.action = action
        return copy
    }

    public func render() {
        if isDefaultButton {
            PlatinumSetNextButtonDefault(true)
        }
        if ImGui.Button(label, size) {
            action?()
        }
    }
}

// MARK: - SmallButton

/// A button with no frame padding, useful for embedding in text.
public struct SmallButton: UIComponent {
    private let label: String
    private var action: (() -> Void)?

    public init(_ label: String, action: (() -> Void)? = nil) {
        self.label = label
        self.action = action
    }

    /// Sets the action closure called when the button is clicked.
    public func onPress(_ action: @escaping () -> Void) -> SmallButton {
        var copy = self
        copy.action = action
        return copy
    }

    public func render() {
        if ImGui.SmallButton(label) {
            action?()
        }
    }
}

// MARK: - InvisibleButton

/// A button without visual frame, useful for building custom widgets.
public struct InvisibleButton: UIComponent {
    private let id: String
    private let size: ImVec2
    private var flags: ImGuiButtonFlags
    private var action: (() -> Void)?

    public init(_ id: String, size: ImVec2, flags: ImGuiButtonFlags = ImGuiButtonFlags(0), action: (() -> Void)? = nil) {
        self.id = id
        self.size = size
        self.flags = flags
        self.action = action
    }

    /// Sets the button flags.
    public func flags(_ flags: ImGuiButtonFlags) -> InvisibleButton {
        var copy = self
        copy.flags = flags
        return copy
    }

    /// Sets the action closure called when the button is clicked.
    public func onPress(_ action: @escaping () -> Void) -> InvisibleButton {
        var copy = self
        copy.action = action
        return copy
    }

    public func render() {
        if ImGui.InvisibleButton(id, size, flags) {
            action?()
        }
    }
}

// MARK: - ArrowButton

/// A button with an arrow shape.
public struct ArrowButton: UIComponent {
    private let id: String
    private let direction: ImGuiDir
    private var action: (() -> Void)?

    public init(_ id: String, direction: ImGuiDir, action: (() -> Void)? = nil) {
        self.id = id
        self.direction = direction
        self.action = action
    }

    /// Sets the action closure called when the button is clicked.
    public func onPress(_ action: @escaping () -> Void) -> ArrowButton {
        var copy = self
        copy.action = action
        return copy
    }

    public func render() {
        if ImGui.ArrowButton(id, direction) {
            action?()
        }
    }
}

// MARK: - ImageButton

/// A button displaying an image (texture).
/// Displays a texture image.
public struct Image: UIComponent {
    private let textureID: ImTextureID
    private let size: ImVec2
    private var uv0: ImVec2
    private var uv1: ImVec2
    private var tintColor: ImVec4
    private var borderColor: ImVec4

    public init(
        textureID: ImTextureID,
        size: ImVec2,
        uv0: ImVec2 = ImVec2(0, 0),
        uv1: ImVec2 = ImVec2(1, 1),
        tintColor: ImVec4 = ImVec4(1, 1, 1, 1),
        borderColor: ImVec4 = ImVec4(0, 0, 0, 0)
    ) {
        self.textureID = textureID
        self.size = size
        self.uv0 = uv0
        self.uv1 = uv1
        self.tintColor = tintColor
        self.borderColor = borderColor
    }

    public func render() {
        ImGui.Image(ImTextureRef(textureID), size, uv0, uv1, tintColor, borderColor)
    }
}

// MARK: - ImageButton

public struct ImageButton: UIComponent {
    private let id: String
    private let textureID: ImTextureID
    private let imageSize: ImVec2
    private var uv0: ImVec2
    private var uv1: ImVec2
    private var bgColor: ImVec4
    private var tintColor: ImVec4
    private var action: (() -> Void)?

    public init(
        _ id: String,
        textureID: ImTextureID,
        imageSize: ImVec2,
        uv0: ImVec2 = ImVec2(0, 0),
        uv1: ImVec2 = ImVec2(1, 1),
        bgColor: ImVec4 = ImVec4(0, 0, 0, 0),
        tintColor: ImVec4 = ImVec4(1, 1, 1, 1),
        action: (() -> Void)? = nil
    ) {
        self.id = id
        self.textureID = textureID
        self.imageSize = imageSize
        self.uv0 = uv0
        self.uv1 = uv1
        self.bgColor = bgColor
        self.tintColor = tintColor
        self.action = action
    }

    /// Sets the action closure called when the button is clicked.
    public func onPress(_ action: @escaping () -> Void) -> ImageButton {
        var copy = self
        copy.action = action
        return copy
    }

    public func render() {
        if ImGui.ImageButton(id, ImTextureRef(textureID), imageSize, uv0, uv1, bgColor, tintColor) {
            action?()
        }
    }
}

// MARK: - RadioButton (Bool-based)

/// A radio button backed by a Bool binding.
public struct RadioButton: UIComponent {
    private let label: String
    private let active: Bool
    private var action: (() -> Void)?

    /// Creates a radio button that displays as active based on the Bool value.
    public init(_ label: String, active: Bool, action: (() -> Void)? = nil) {
        self.label = label
        self.active = active
        self.action = action
    }

    /// Sets the action closure called when the radio button is clicked.
    public func onPress(_ action: @escaping () -> Void) -> RadioButton {
        var copy = self
        copy.action = action
        return copy
    }

    public func render() {
        if ImGui.RadioButton(label, active) {
            action?()
        }
    }
}

// MARK: - RadioButtonInt (Value-based)

/// A radio button backed by an Int32 binding, selected when the binding matches a specific value.
public struct RadioButtonInt: UIComponent {
    private let label: String
    private let value: Binding<Int32>
    private let buttonValue: Int32

    /// Creates a radio button that is selected when `value` equals `buttonValue`.
    /// Clicking sets `value` to `buttonValue`.
    public init(_ label: String, value: Binding<Int32>, buttonValue: Int32) {
        self.label = label
        self.value = value
        self.buttonValue = buttonValue
    }

    public func render() {
        value.withUnsafeMutablePointer { ptr in
            _ = ImGui.RadioButton(label, ptr, buttonValue)
        }
    }
}

// MARK: - Checkbox

/// A checkbox toggling a Bool binding.
public struct Checkbox: UIComponent {
    private let label: String
    private let value: Binding<Bool>
    private var onChange: ((Bool) -> Void)?

    public init(_ label: String, value: Binding<Bool>) {
        self.label = label
        self.value = value
    }

    /// Called when the checkbox value changes.
    public func onChange(_ handler: @escaping (Bool) -> Void) -> Checkbox {
        var copy = self
        copy.onChange = handler
        return copy
    }

    public func render() {
        let changed = value.withUnsafeMutablePointer { ptr in
            ImGui.Checkbox(label, ptr)
        }
        if changed {
            onChange?(value.value)
        }
    }
}

// MARK: - CheckboxFlags

/// A checkbox that toggles specific bits in an Int32 flags binding.
public struct CheckboxFlags: UIComponent {
    private let label: String
    private let flags: Binding<Int32>
    private let flagsValue: Int32
    private var onChange: ((Int32) -> Void)?

    public init(_ label: String, flags: Binding<Int32>, flagsValue: Int32) {
        self.label = label
        self.flags = flags
        self.flagsValue = flagsValue
    }

    /// Called when the flags value changes.
    public func onChange(_ handler: @escaping (Int32) -> Void) -> CheckboxFlags {
        var copy = self
        copy.onChange = handler
        return copy
    }

    public func render() {
        let changed = flags.withUnsafeMutablePointer { ptr in
            ImGui.CheckboxFlags(label, ptr, flagsValue)
        }
        if changed {
            onChange?(flags.value)
        }
    }
}
