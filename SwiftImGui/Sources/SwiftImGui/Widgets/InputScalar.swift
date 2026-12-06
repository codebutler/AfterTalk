import CImGui

// MARK: - InputFloat

/// A keyboard input widget for a single float value.
public struct InputFloat: UIComponent {
    private let label: String
    private let value: Binding<Float>
    private var step: Float
    private var stepFast: Float
    private var format: String
    private var flags: ImGuiInputTextFlags
    private var onChange: ((Float) -> Void)?

    public init(_ label: String, value: Binding<Float>, step: Float = 0, stepFast: Float = 0, format: String = "%.3f", flags: ImGuiInputTextFlags = ImGuiInputTextFlags(0)) {
        self.label = label
        self.value = value
        self.step = step
        self.stepFast = stepFast
        self.format = format
        self.flags = flags
    }

    public func step(_ step: Float) -> InputFloat {
        var copy = self; copy.step = step; return copy
    }

    public func stepFast(_ stepFast: Float) -> InputFloat {
        var copy = self; copy.stepFast = stepFast; return copy
    }

    public func format(_ format: String) -> InputFloat {
        var copy = self; copy.format = format; return copy
    }

    public func flags(_ flags: ImGuiInputTextFlags) -> InputFloat {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping (Float) -> Void) -> InputFloat {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let changed = value.withUnsafeMutablePointer { ptr in
            ImGui.InputFloat(label, ptr, step, stepFast, format, flags)
        }
        if changed { onChange?(value.value) }
    }
}

// MARK: - InputFloat2

/// A keyboard input widget for 2 float values.
public struct InputFloat2: UIComponent {
    private let label: String
    private let value: Binding<(Float, Float)>
    private var format: String
    private var flags: ImGuiInputTextFlags
    private var onChange: (() -> Void)?

    public init(_ label: String, value: Binding<(Float, Float)>, format: String = "%.3f", flags: ImGuiInputTextFlags = ImGuiInputTextFlags(0)) {
        self.label = label
        self.value = value
        self.format = format
        self.flags = flags
    }

    public func format(_ format: String) -> InputFloat2 {
        var copy = self; copy.format = format; return copy
    }

    public func flags(_ flags: ImGuiInputTextFlags) -> InputFloat2 {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping () -> Void) -> InputFloat2 {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let v = value.value
        var arr: [Float] = [v.0, v.1]
        let changed = arr.withUnsafeMutableBufferPointer { buf in
            ImGui.InputFloat2(label, buf.baseAddress, format, flags)
        }
        if changed {
            value.value = (arr[0], arr[1])
            onChange?()
        }
    }
}

// MARK: - InputFloat3

/// A keyboard input widget for 3 float values.
public struct InputFloat3: UIComponent {
    private let label: String
    private let value: Binding<(Float, Float, Float)>
    private var format: String
    private var flags: ImGuiInputTextFlags
    private var onChange: (() -> Void)?

    public init(_ label: String, value: Binding<(Float, Float, Float)>, format: String = "%.3f", flags: ImGuiInputTextFlags = ImGuiInputTextFlags(0)) {
        self.label = label
        self.value = value
        self.format = format
        self.flags = flags
    }

    public func format(_ format: String) -> InputFloat3 {
        var copy = self; copy.format = format; return copy
    }

    public func flags(_ flags: ImGuiInputTextFlags) -> InputFloat3 {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping () -> Void) -> InputFloat3 {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let v = value.value
        var arr: [Float] = [v.0, v.1, v.2]
        let changed = arr.withUnsafeMutableBufferPointer { buf in
            ImGui.InputFloat3(label, buf.baseAddress, format, flags)
        }
        if changed {
            value.value = (arr[0], arr[1], arr[2])
            onChange?()
        }
    }
}

// MARK: - InputFloat4

/// A keyboard input widget for 4 float values.
public struct InputFloat4: UIComponent {
    private let label: String
    private let value: Binding<(Float, Float, Float, Float)>
    private var format: String
    private var flags: ImGuiInputTextFlags
    private var onChange: (() -> Void)?

    public init(_ label: String, value: Binding<(Float, Float, Float, Float)>, format: String = "%.3f", flags: ImGuiInputTextFlags = ImGuiInputTextFlags(0)) {
        self.label = label
        self.value = value
        self.format = format
        self.flags = flags
    }

    public func format(_ format: String) -> InputFloat4 {
        var copy = self; copy.format = format; return copy
    }

    public func flags(_ flags: ImGuiInputTextFlags) -> InputFloat4 {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping () -> Void) -> InputFloat4 {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let v = value.value
        var arr: [Float] = [v.0, v.1, v.2, v.3]
        let changed = arr.withUnsafeMutableBufferPointer { buf in
            ImGui.InputFloat4(label, buf.baseAddress, format, flags)
        }
        if changed {
            value.value = (arr[0], arr[1], arr[2], arr[3])
            onChange?()
        }
    }
}

// MARK: - InputInt

/// A keyboard input widget for a single integer value.
public struct InputInt: UIComponent {
    private let label: String
    private let value: Binding<Int32>
    private var step: Int32
    private var stepFast: Int32
    private var flags: ImGuiInputTextFlags
    private var onChange: ((Int32) -> Void)?

    public init(_ label: String, value: Binding<Int32>, step: Int32 = 1, stepFast: Int32 = 100, flags: ImGuiInputTextFlags = ImGuiInputTextFlags(0)) {
        self.label = label
        self.value = value
        self.step = step
        self.stepFast = stepFast
        self.flags = flags
    }

    public func step(_ step: Int32) -> InputInt {
        var copy = self; copy.step = step; return copy
    }

    public func stepFast(_ stepFast: Int32) -> InputInt {
        var copy = self; copy.stepFast = stepFast; return copy
    }

    public func flags(_ flags: ImGuiInputTextFlags) -> InputInt {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping (Int32) -> Void) -> InputInt {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let changed = value.withUnsafeMutablePointer { ptr in
            ImGui.InputInt(label, ptr, step, stepFast, flags)
        }
        if changed { onChange?(value.value) }
    }
}

// MARK: - InputInt2

/// A keyboard input widget for 2 integer values.
public struct InputInt2: UIComponent {
    private let label: String
    private let value: Binding<(Int32, Int32)>
    private var flags: ImGuiInputTextFlags
    private var onChange: (() -> Void)?

    public init(_ label: String, value: Binding<(Int32, Int32)>, flags: ImGuiInputTextFlags = ImGuiInputTextFlags(0)) {
        self.label = label
        self.value = value
        self.flags = flags
    }

    public func flags(_ flags: ImGuiInputTextFlags) -> InputInt2 {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping () -> Void) -> InputInt2 {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let v = value.value
        var arr: [Int32] = [v.0, v.1]
        let changed = arr.withUnsafeMutableBufferPointer { buf in
            ImGui.InputInt2(label, buf.baseAddress, flags)
        }
        if changed {
            value.value = (arr[0], arr[1])
            onChange?()
        }
    }
}

// MARK: - InputInt3

/// A keyboard input widget for 3 integer values.
public struct InputInt3: UIComponent {
    private let label: String
    private let value: Binding<(Int32, Int32, Int32)>
    private var flags: ImGuiInputTextFlags
    private var onChange: (() -> Void)?

    public init(_ label: String, value: Binding<(Int32, Int32, Int32)>, flags: ImGuiInputTextFlags = ImGuiInputTextFlags(0)) {
        self.label = label
        self.value = value
        self.flags = flags
    }

    public func flags(_ flags: ImGuiInputTextFlags) -> InputInt3 {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping () -> Void) -> InputInt3 {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let v = value.value
        var arr: [Int32] = [v.0, v.1, v.2]
        let changed = arr.withUnsafeMutableBufferPointer { buf in
            ImGui.InputInt3(label, buf.baseAddress, flags)
        }
        if changed {
            value.value = (arr[0], arr[1], arr[2])
            onChange?()
        }
    }
}

// MARK: - InputInt4

/// A keyboard input widget for 4 integer values.
public struct InputInt4: UIComponent {
    private let label: String
    private let value: Binding<(Int32, Int32, Int32, Int32)>
    private var flags: ImGuiInputTextFlags
    private var onChange: (() -> Void)?

    public init(_ label: String, value: Binding<(Int32, Int32, Int32, Int32)>, flags: ImGuiInputTextFlags = ImGuiInputTextFlags(0)) {
        self.label = label
        self.value = value
        self.flags = flags
    }

    public func flags(_ flags: ImGuiInputTextFlags) -> InputInt4 {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping () -> Void) -> InputInt4 {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let v = value.value
        var arr: [Int32] = [v.0, v.1, v.2, v.3]
        let changed = arr.withUnsafeMutableBufferPointer { buf in
            ImGui.InputInt4(label, buf.baseAddress, flags)
        }
        if changed {
            value.value = (arr[0], arr[1], arr[2], arr[3])
            onChange?()
        }
    }
}

// MARK: - InputDouble

/// A keyboard input widget for a double value.
public struct InputDouble: UIComponent {
    private let label: String
    private let value: Binding<Double>
    private var step: Double
    private var stepFast: Double
    private var format: String
    private var flags: ImGuiInputTextFlags
    private var onChange: ((Double) -> Void)?

    public init(_ label: String, value: Binding<Double>, step: Double = 0, stepFast: Double = 0, format: String = "%.6f", flags: ImGuiInputTextFlags = ImGuiInputTextFlags(0)) {
        self.label = label
        self.value = value
        self.step = step
        self.stepFast = stepFast
        self.format = format
        self.flags = flags
    }

    public func step(_ step: Double) -> InputDouble {
        var copy = self; copy.step = step; return copy
    }

    public func stepFast(_ stepFast: Double) -> InputDouble {
        var copy = self; copy.stepFast = stepFast; return copy
    }

    public func format(_ format: String) -> InputDouble {
        var copy = self; copy.format = format; return copy
    }

    public func flags(_ flags: ImGuiInputTextFlags) -> InputDouble {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping (Double) -> Void) -> InputDouble {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let changed = value.withUnsafeMutablePointer { ptr in
            ImGui.InputDouble(label, ptr, step, stepFast, format, flags)
        }
        if changed { onChange?(value.value) }
    }
}
