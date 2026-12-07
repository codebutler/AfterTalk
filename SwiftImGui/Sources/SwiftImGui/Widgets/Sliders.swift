import CImGui

// MARK: - SliderFloat

/// A float slider widget.
public struct SliderFloat: UIComponent {
    private let label: String
    private let value: Binding<Float>
    private let min: Float
    private let max: Float
    private var format: String
    private var flags: ImGuiSliderFlags
    private var onChange: ((Float) -> Void)?

    public init(_ label: String, value: Binding<Float>, min: Float = 0, max: Float = 0, format: String = "%.3f", flags: ImGuiSliderFlags = ImGuiSliderFlags(0)) {
        self.label = label
        self.value = value
        self.min = min
        self.max = max
        self.format = format
        self.flags = flags
    }

    public func format(_ format: String) -> SliderFloat {
        var copy = self; copy.format = format; return copy
    }

    public func flags(_ flags: ImGuiSliderFlags) -> SliderFloat {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping (Float) -> Void) -> SliderFloat {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let changed = value.withUnsafeMutablePointer { ptr in
            ImGui.SliderFloat(label, ptr, min, max, format, flags)
        }
        if changed { onChange?(value.value) }
    }
}

// MARK: - SliderFloat2

/// A slider for 2 float values.
public struct SliderFloat2: UIComponent {
    private let label: String
    private let value: Binding<(Float, Float)>
    private let min: Float
    private let max: Float
    private var format: String
    private var flags: ImGuiSliderFlags
    private var onChange: (() -> Void)?

    public init(_ label: String, value: Binding<(Float, Float)>, min: Float = 0, max: Float = 0, format: String = "%.3f", flags: ImGuiSliderFlags = ImGuiSliderFlags(0)) {
        self.label = label
        self.value = value
        self.min = min
        self.max = max
        self.format = format
        self.flags = flags
    }

    public func format(_ format: String) -> SliderFloat2 {
        var copy = self; copy.format = format; return copy
    }

    public func flags(_ flags: ImGuiSliderFlags) -> SliderFloat2 {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping () -> Void) -> SliderFloat2 {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let v = value.value
        var arr: [Float] = [v.0, v.1]
        let changed = arr.withUnsafeMutableBufferPointer { buf in
            ImGui.SliderFloat2(label, buf.baseAddress, min, max, format, flags)
        }
        if changed {
            value.value = (arr[0], arr[1])
            onChange?()
        }
    }
}

// MARK: - SliderFloat3

/// A slider for 3 float values.
public struct SliderFloat3: UIComponent {
    private let label: String
    private let value: Binding<(Float, Float, Float)>
    private let min: Float
    private let max: Float
    private var format: String
    private var flags: ImGuiSliderFlags
    private var onChange: (() -> Void)?

    public init(_ label: String, value: Binding<(Float, Float, Float)>, min: Float = 0, max: Float = 0, format: String = "%.3f", flags: ImGuiSliderFlags = ImGuiSliderFlags(0)) {
        self.label = label
        self.value = value
        self.min = min
        self.max = max
        self.format = format
        self.flags = flags
    }

    public func format(_ format: String) -> SliderFloat3 {
        var copy = self; copy.format = format; return copy
    }

    public func flags(_ flags: ImGuiSliderFlags) -> SliderFloat3 {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping () -> Void) -> SliderFloat3 {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let v = value.value
        var arr: [Float] = [v.0, v.1, v.2]
        let changed = arr.withUnsafeMutableBufferPointer { buf in
            ImGui.SliderFloat3(label, buf.baseAddress, min, max, format, flags)
        }
        if changed {
            value.value = (arr[0], arr[1], arr[2])
            onChange?()
        }
    }
}

// MARK: - SliderFloat4

/// A slider for 4 float values.
public struct SliderFloat4: UIComponent {
    private let label: String
    private let value: Binding<(Float, Float, Float, Float)>
    private let min: Float
    private let max: Float
    private var format: String
    private var flags: ImGuiSliderFlags
    private var onChange: (() -> Void)?

    public init(_ label: String, value: Binding<(Float, Float, Float, Float)>, min: Float = 0, max: Float = 0, format: String = "%.3f", flags: ImGuiSliderFlags = ImGuiSliderFlags(0)) {
        self.label = label
        self.value = value
        self.min = min
        self.max = max
        self.format = format
        self.flags = flags
    }

    public func format(_ format: String) -> SliderFloat4 {
        var copy = self; copy.format = format; return copy
    }

    public func flags(_ flags: ImGuiSliderFlags) -> SliderFloat4 {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping () -> Void) -> SliderFloat4 {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let v = value.value
        var arr: [Float] = [v.0, v.1, v.2, v.3]
        let changed = arr.withUnsafeMutableBufferPointer { buf in
            ImGui.SliderFloat4(label, buf.baseAddress, min, max, format, flags)
        }
        if changed {
            value.value = (arr[0], arr[1], arr[2], arr[3])
            onChange?()
        }
    }
}

// MARK: - SliderAngle

/// A slider for angles expressed in degrees, stored as radians internally.
public struct SliderAngle: UIComponent {
    private let label: String
    private let valueRad: Binding<Float>
    private var degreesMin: Float
    private var degreesMax: Float
    private var format: String
    private var flags: ImGuiSliderFlags
    private var onChange: ((Float) -> Void)?

    public init(_ label: String, valueRad: Binding<Float>, degreesMin: Float = -360, degreesMax: Float = 360, format: String = "%.0f deg", flags: ImGuiSliderFlags = ImGuiSliderFlags(0)) {
        self.label = label
        self.valueRad = valueRad
        self.degreesMin = degreesMin
        self.degreesMax = degreesMax
        self.format = format
        self.flags = flags
    }

    public func format(_ format: String) -> SliderAngle {
        var copy = self; copy.format = format; return copy
    }

    public func flags(_ flags: ImGuiSliderFlags) -> SliderAngle {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping (Float) -> Void) -> SliderAngle {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let changed = valueRad.withUnsafeMutablePointer { ptr in
            ImGui.SliderAngle(label, ptr, degreesMin, degreesMax, format, flags)
        }
        if changed { onChange?(valueRad.value) }
    }
}

// MARK: - SliderInt

/// An integer slider widget.
public struct SliderInt: UIComponent {
    private let label: String
    private let value: Binding<Int32>
    private let min: Int32
    private let max: Int32
    private var format: String
    private var flags: ImGuiSliderFlags
    private var onChange: ((Int32) -> Void)?

    public init(_ label: String, value: Binding<Int32>, min: Int32 = 0, max: Int32 = 0, format: String = "%d", flags: ImGuiSliderFlags = ImGuiSliderFlags(0)) {
        self.label = label
        self.value = value
        self.min = min
        self.max = max
        self.format = format
        self.flags = flags
    }

    public func format(_ format: String) -> SliderInt {
        var copy = self; copy.format = format; return copy
    }

    public func flags(_ flags: ImGuiSliderFlags) -> SliderInt {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping (Int32) -> Void) -> SliderInt {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let changed = value.withUnsafeMutablePointer { ptr in
            ImGui.SliderInt(label, ptr, min, max, format, flags)
        }
        if changed { onChange?(value.value) }
    }
}

// MARK: - SliderInt2

/// A slider for 2 integer values.
public struct SliderInt2: UIComponent {
    private let label: String
    private let value: Binding<(Int32, Int32)>
    private let min: Int32
    private let max: Int32
    private var format: String
    private var flags: ImGuiSliderFlags
    private var onChange: (() -> Void)?

    public init(_ label: String, value: Binding<(Int32, Int32)>, min: Int32 = 0, max: Int32 = 0, format: String = "%d", flags: ImGuiSliderFlags = ImGuiSliderFlags(0)) {
        self.label = label
        self.value = value
        self.min = min
        self.max = max
        self.format = format
        self.flags = flags
    }

    public func format(_ format: String) -> SliderInt2 {
        var copy = self; copy.format = format; return copy
    }

    public func flags(_ flags: ImGuiSliderFlags) -> SliderInt2 {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping () -> Void) -> SliderInt2 {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let v = value.value
        var arr: [Int32] = [v.0, v.1]
        let changed = arr.withUnsafeMutableBufferPointer { buf in
            ImGui.SliderInt2(label, buf.baseAddress, min, max, format, flags)
        }
        if changed {
            value.value = (arr[0], arr[1])
            onChange?()
        }
    }
}

// MARK: - SliderInt3

/// A slider for 3 integer values.
public struct SliderInt3: UIComponent {
    private let label: String
    private let value: Binding<(Int32, Int32, Int32)>
    private let min: Int32
    private let max: Int32
    private var format: String
    private var flags: ImGuiSliderFlags
    private var onChange: (() -> Void)?

    public init(_ label: String, value: Binding<(Int32, Int32, Int32)>, min: Int32 = 0, max: Int32 = 0, format: String = "%d", flags: ImGuiSliderFlags = ImGuiSliderFlags(0)) {
        self.label = label
        self.value = value
        self.min = min
        self.max = max
        self.format = format
        self.flags = flags
    }

    public func format(_ format: String) -> SliderInt3 {
        var copy = self; copy.format = format; return copy
    }

    public func flags(_ flags: ImGuiSliderFlags) -> SliderInt3 {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping () -> Void) -> SliderInt3 {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let v = value.value
        var arr: [Int32] = [v.0, v.1, v.2]
        let changed = arr.withUnsafeMutableBufferPointer { buf in
            ImGui.SliderInt3(label, buf.baseAddress, min, max, format, flags)
        }
        if changed {
            value.value = (arr[0], arr[1], arr[2])
            onChange?()
        }
    }
}

// MARK: - SliderInt4

/// A slider for 4 integer values.
public struct SliderInt4: UIComponent {
    private let label: String
    private let value: Binding<(Int32, Int32, Int32, Int32)>
    private let min: Int32
    private let max: Int32
    private var format: String
    private var flags: ImGuiSliderFlags
    private var onChange: (() -> Void)?

    public init(_ label: String, value: Binding<(Int32, Int32, Int32, Int32)>, min: Int32 = 0, max: Int32 = 0, format: String = "%d", flags: ImGuiSliderFlags = ImGuiSliderFlags(0)) {
        self.label = label
        self.value = value
        self.min = min
        self.max = max
        self.format = format
        self.flags = flags
    }

    public func format(_ format: String) -> SliderInt4 {
        var copy = self; copy.format = format; return copy
    }

    public func flags(_ flags: ImGuiSliderFlags) -> SliderInt4 {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping () -> Void) -> SliderInt4 {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let v = value.value
        var arr: [Int32] = [v.0, v.1, v.2, v.3]
        let changed = arr.withUnsafeMutableBufferPointer { buf in
            ImGui.SliderInt4(label, buf.baseAddress, min, max, format, flags)
        }
        if changed {
            value.value = (arr[0], arr[1], arr[2], arr[3])
            onChange?()
        }
    }
}

// MARK: - VSliderFloat

/// A vertical float slider.
public struct VSliderFloat: UIComponent {
    private let label: String
    private let size: ImVec2
    private let value: Binding<Float>
    private let min: Float
    private let max: Float
    private var format: String
    private var flags: ImGuiSliderFlags
    private var onChange: ((Float) -> Void)?

    public init(_ label: String, size: ImVec2, value: Binding<Float>, min: Float, max: Float, format: String = "%.3f", flags: ImGuiSliderFlags = ImGuiSliderFlags(0)) {
        self.label = label
        self.size = size
        self.value = value
        self.min = min
        self.max = max
        self.format = format
        self.flags = flags
    }

    public func format(_ format: String) -> VSliderFloat {
        var copy = self; copy.format = format; return copy
    }

    public func flags(_ flags: ImGuiSliderFlags) -> VSliderFloat {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping (Float) -> Void) -> VSliderFloat {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let changed = value.withUnsafeMutablePointer { ptr in
            ImGui.VSliderFloat(label, size, ptr, min, max, format, flags)
        }
        if changed { onChange?(value.value) }
    }
}

// MARK: - VSliderInt

/// A vertical integer slider.
public struct VSliderInt: UIComponent {
    private let label: String
    private let size: ImVec2
    private let value: Binding<Int32>
    private let min: Int32
    private let max: Int32
    private var format: String
    private var flags: ImGuiSliderFlags
    private var onChange: ((Int32) -> Void)?

    public init(_ label: String, size: ImVec2, value: Binding<Int32>, min: Int32, max: Int32, format: String = "%d", flags: ImGuiSliderFlags = ImGuiSliderFlags(0)) {
        self.label = label
        self.size = size
        self.value = value
        self.min = min
        self.max = max
        self.format = format
        self.flags = flags
    }

    public func format(_ format: String) -> VSliderInt {
        var copy = self; copy.format = format; return copy
    }

    public func flags(_ flags: ImGuiSliderFlags) -> VSliderInt {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping (Int32) -> Void) -> VSliderInt {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let changed = value.withUnsafeMutablePointer { ptr in
            ImGui.VSliderInt(label, size, ptr, min, max, format, flags)
        }
        if changed { onChange?(value.value) }
    }
}

// MARK: - Slider (Convenience Alias)

/// Convenience alias for `SliderFloat` supporting Swift range syntax.
///
/// Usage: `Slider("Speed", value: $speed, in: 0...1)`
public struct Slider: UIComponent {
    private var inner: SliderFloat

    public init(_ label: String, value: Binding<Float>, in range: ClosedRange<Float>, format: String = "%.3f", flags: ImGuiSliderFlags = ImGuiSliderFlags(0)) {
        inner = SliderFloat(label, value: value, min: range.lowerBound, max: range.upperBound, format: format, flags: flags)
    }

    public func format(_ format: String) -> Slider {
        var copy = self; copy.inner = inner.format(format); return copy
    }

    public func flags(_ flags: ImGuiSliderFlags) -> Slider {
        var copy = self; copy.inner = inner.flags(flags); return copy
    }

    public func onChange(_ handler: @escaping (Float) -> Void) -> Slider {
        var copy = self; copy.inner = inner.onChange(handler); return copy
    }

    public func render() {
        inner.render()
    }
}
