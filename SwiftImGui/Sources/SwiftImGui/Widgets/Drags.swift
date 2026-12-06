import CImGui

// MARK: - DragFloat

/// A draggable float input widget.
public struct DragFloat: UIComponent {
    private let label: String
    private let value: Binding<Float>
    private var speed: Float
    private var min: Float
    private var max: Float
    private var format: String
    private var flags: ImGuiSliderFlags
    private var onChange: ((Float) -> Void)?

    public init(_ label: String, value: Binding<Float>, speed: Float = 1.0, min: Float = 0, max: Float = 0, format: String = "%.3f", flags: ImGuiSliderFlags = ImGuiSliderFlags(0)) {
        self.label = label
        self.value = value
        self.speed = speed
        self.min = min
        self.max = max
        self.format = format
        self.flags = flags
    }

    public func speed(_ speed: Float) -> DragFloat {
        var copy = self; copy.speed = speed; return copy
    }

    public func format(_ format: String) -> DragFloat {
        var copy = self; copy.format = format; return copy
    }

    public func flags(_ flags: ImGuiSliderFlags) -> DragFloat {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping (Float) -> Void) -> DragFloat {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let changed = value.withUnsafeMutablePointer { ptr in
            ImGui.DragFloat(label, ptr, speed, min, max, format, flags)
        }
        if changed { onChange?(value.value) }
    }
}

// MARK: - DragFloat2

/// A drag widget for 2 float values.
public struct DragFloat2: UIComponent {
    private let label: String
    private let value: Binding<(Float, Float)>
    private var speed: Float
    private var min: Float
    private var max: Float
    private var format: String
    private var flags: ImGuiSliderFlags
    private var onChange: (() -> Void)?

    public init(_ label: String, value: Binding<(Float, Float)>, speed: Float = 1.0, min: Float = 0, max: Float = 0, format: String = "%.3f", flags: ImGuiSliderFlags = ImGuiSliderFlags(0)) {
        self.label = label
        self.value = value
        self.speed = speed
        self.min = min
        self.max = max
        self.format = format
        self.flags = flags
    }

    public func speed(_ speed: Float) -> DragFloat2 {
        var copy = self; copy.speed = speed; return copy
    }

    public func format(_ format: String) -> DragFloat2 {
        var copy = self; copy.format = format; return copy
    }

    public func flags(_ flags: ImGuiSliderFlags) -> DragFloat2 {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping () -> Void) -> DragFloat2 {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let v = value.value
        var arr: [Float] = [v.0, v.1]
        let changed = arr.withUnsafeMutableBufferPointer { buf in
            ImGui.DragFloat2(label, buf.baseAddress, speed, min, max, format, flags)
        }
        if changed {
            value.value = (arr[0], arr[1])
            onChange?()
        }
    }
}

// MARK: - DragFloat3

/// A drag widget for 3 float values.
public struct DragFloat3: UIComponent {
    private let label: String
    private let value: Binding<(Float, Float, Float)>
    private var speed: Float
    private var min: Float
    private var max: Float
    private var format: String
    private var flags: ImGuiSliderFlags
    private var onChange: (() -> Void)?

    public init(_ label: String, value: Binding<(Float, Float, Float)>, speed: Float = 1.0, min: Float = 0, max: Float = 0, format: String = "%.3f", flags: ImGuiSliderFlags = ImGuiSliderFlags(0)) {
        self.label = label
        self.value = value
        self.speed = speed
        self.min = min
        self.max = max
        self.format = format
        self.flags = flags
    }

    public func speed(_ speed: Float) -> DragFloat3 {
        var copy = self; copy.speed = speed; return copy
    }

    public func format(_ format: String) -> DragFloat3 {
        var copy = self; copy.format = format; return copy
    }

    public func flags(_ flags: ImGuiSliderFlags) -> DragFloat3 {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping () -> Void) -> DragFloat3 {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let v = value.value
        var arr: [Float] = [v.0, v.1, v.2]
        let changed = arr.withUnsafeMutableBufferPointer { buf in
            ImGui.DragFloat3(label, buf.baseAddress, speed, min, max, format, flags)
        }
        if changed {
            value.value = (arr[0], arr[1], arr[2])
            onChange?()
        }
    }
}

// MARK: - DragFloat4

/// A drag widget for 4 float values.
public struct DragFloat4: UIComponent {
    private let label: String
    private let value: Binding<(Float, Float, Float, Float)>
    private var speed: Float
    private var min: Float
    private var max: Float
    private var format: String
    private var flags: ImGuiSliderFlags
    private var onChange: (() -> Void)?

    public init(_ label: String, value: Binding<(Float, Float, Float, Float)>, speed: Float = 1.0, min: Float = 0, max: Float = 0, format: String = "%.3f", flags: ImGuiSliderFlags = ImGuiSliderFlags(0)) {
        self.label = label
        self.value = value
        self.speed = speed
        self.min = min
        self.max = max
        self.format = format
        self.flags = flags
    }

    public func speed(_ speed: Float) -> DragFloat4 {
        var copy = self; copy.speed = speed; return copy
    }

    public func format(_ format: String) -> DragFloat4 {
        var copy = self; copy.format = format; return copy
    }

    public func flags(_ flags: ImGuiSliderFlags) -> DragFloat4 {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping () -> Void) -> DragFloat4 {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let v = value.value
        var arr: [Float] = [v.0, v.1, v.2, v.3]
        let changed = arr.withUnsafeMutableBufferPointer { buf in
            ImGui.DragFloat4(label, buf.baseAddress, speed, min, max, format, flags)
        }
        if changed {
            value.value = (arr[0], arr[1], arr[2], arr[3])
            onChange?()
        }
    }
}

// MARK: - DragFloatRange2

/// A drag widget for a float range (two values: current min and current max).
public struct DragFloatRange2: UIComponent {
    private let label: String
    private let currentMin: Binding<Float>
    private let currentMax: Binding<Float>
    private var speed: Float
    private var min: Float
    private var max: Float
    private var format: String
    private var formatMax: String?
    private var flags: ImGuiSliderFlags
    private var onChange: (() -> Void)?

    public init(_ label: String, currentMin: Binding<Float>, currentMax: Binding<Float>, speed: Float = 1.0, min: Float = 0, max: Float = 0, format: String = "%.3f", formatMax: String? = nil, flags: ImGuiSliderFlags = ImGuiSliderFlags(0)) {
        self.label = label
        self.currentMin = currentMin
        self.currentMax = currentMax
        self.speed = speed
        self.min = min
        self.max = max
        self.format = format
        self.formatMax = formatMax
        self.flags = flags
    }

    public func speed(_ speed: Float) -> DragFloatRange2 {
        var copy = self; copy.speed = speed; return copy
    }

    public func format(_ format: String) -> DragFloatRange2 {
        var copy = self; copy.format = format; return copy
    }

    public func formatMax(_ formatMax: String?) -> DragFloatRange2 {
        var copy = self; copy.formatMax = formatMax; return copy
    }

    public func flags(_ flags: ImGuiSliderFlags) -> DragFloatRange2 {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping () -> Void) -> DragFloatRange2 {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        var vMin = currentMin.value
        var vMax = currentMax.value
        let changed = ImGui.DragFloatRange2(label, &vMin, &vMax, speed, min, max, format, formatMax, flags)
        if changed {
            currentMin.value = vMin
            currentMax.value = vMax
            onChange?()
        }
    }
}

// MARK: - DragInt

/// A draggable integer input widget.
public struct DragInt: UIComponent {
    private let label: String
    private let value: Binding<Int32>
    private var speed: Float
    private var min: Int32
    private var max: Int32
    private var format: String
    private var flags: ImGuiSliderFlags
    private var onChange: ((Int32) -> Void)?

    public init(_ label: String, value: Binding<Int32>, speed: Float = 1.0, min: Int32 = 0, max: Int32 = 0, format: String = "%d", flags: ImGuiSliderFlags = ImGuiSliderFlags(0)) {
        self.label = label
        self.value = value
        self.speed = speed
        self.min = min
        self.max = max
        self.format = format
        self.flags = flags
    }

    public func speed(_ speed: Float) -> DragInt {
        var copy = self; copy.speed = speed; return copy
    }

    public func format(_ format: String) -> DragInt {
        var copy = self; copy.format = format; return copy
    }

    public func flags(_ flags: ImGuiSliderFlags) -> DragInt {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping (Int32) -> Void) -> DragInt {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let changed = value.withUnsafeMutablePointer { ptr in
            ImGui.DragInt(label, ptr, speed, min, max, format, flags)
        }
        if changed { onChange?(value.value) }
    }
}

// MARK: - DragInt2

/// A drag widget for 2 integer values.
public struct DragInt2: UIComponent {
    private let label: String
    private let value: Binding<(Int32, Int32)>
    private var speed: Float
    private var min: Int32
    private var max: Int32
    private var format: String
    private var flags: ImGuiSliderFlags
    private var onChange: (() -> Void)?

    public init(_ label: String, value: Binding<(Int32, Int32)>, speed: Float = 1.0, min: Int32 = 0, max: Int32 = 0, format: String = "%d", flags: ImGuiSliderFlags = ImGuiSliderFlags(0)) {
        self.label = label
        self.value = value
        self.speed = speed
        self.min = min
        self.max = max
        self.format = format
        self.flags = flags
    }

    public func speed(_ speed: Float) -> DragInt2 {
        var copy = self; copy.speed = speed; return copy
    }

    public func format(_ format: String) -> DragInt2 {
        var copy = self; copy.format = format; return copy
    }

    public func flags(_ flags: ImGuiSliderFlags) -> DragInt2 {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping () -> Void) -> DragInt2 {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let v = value.value
        var arr: [Int32] = [v.0, v.1]
        let changed = arr.withUnsafeMutableBufferPointer { buf in
            ImGui.DragInt2(label, buf.baseAddress, speed, min, max, format, flags)
        }
        if changed {
            value.value = (arr[0], arr[1])
            onChange?()
        }
    }
}

// MARK: - DragInt3

/// A drag widget for 3 integer values.
public struct DragInt3: UIComponent {
    private let label: String
    private let value: Binding<(Int32, Int32, Int32)>
    private var speed: Float
    private var min: Int32
    private var max: Int32
    private var format: String
    private var flags: ImGuiSliderFlags
    private var onChange: (() -> Void)?

    public init(_ label: String, value: Binding<(Int32, Int32, Int32)>, speed: Float = 1.0, min: Int32 = 0, max: Int32 = 0, format: String = "%d", flags: ImGuiSliderFlags = ImGuiSliderFlags(0)) {
        self.label = label
        self.value = value
        self.speed = speed
        self.min = min
        self.max = max
        self.format = format
        self.flags = flags
    }

    public func speed(_ speed: Float) -> DragInt3 {
        var copy = self; copy.speed = speed; return copy
    }

    public func format(_ format: String) -> DragInt3 {
        var copy = self; copy.format = format; return copy
    }

    public func flags(_ flags: ImGuiSliderFlags) -> DragInt3 {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping () -> Void) -> DragInt3 {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let v = value.value
        var arr: [Int32] = [v.0, v.1, v.2]
        let changed = arr.withUnsafeMutableBufferPointer { buf in
            ImGui.DragInt3(label, buf.baseAddress, speed, min, max, format, flags)
        }
        if changed {
            value.value = (arr[0], arr[1], arr[2])
            onChange?()
        }
    }
}

// MARK: - DragInt4

/// A drag widget for 4 integer values.
public struct DragInt4: UIComponent {
    private let label: String
    private let value: Binding<(Int32, Int32, Int32, Int32)>
    private var speed: Float
    private var min: Int32
    private var max: Int32
    private var format: String
    private var flags: ImGuiSliderFlags
    private var onChange: (() -> Void)?

    public init(_ label: String, value: Binding<(Int32, Int32, Int32, Int32)>, speed: Float = 1.0, min: Int32 = 0, max: Int32 = 0, format: String = "%d", flags: ImGuiSliderFlags = ImGuiSliderFlags(0)) {
        self.label = label
        self.value = value
        self.speed = speed
        self.min = min
        self.max = max
        self.format = format
        self.flags = flags
    }

    public func speed(_ speed: Float) -> DragInt4 {
        var copy = self; copy.speed = speed; return copy
    }

    public func format(_ format: String) -> DragInt4 {
        var copy = self; copy.format = format; return copy
    }

    public func flags(_ flags: ImGuiSliderFlags) -> DragInt4 {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping () -> Void) -> DragInt4 {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        let v = value.value
        var arr: [Int32] = [v.0, v.1, v.2, v.3]
        let changed = arr.withUnsafeMutableBufferPointer { buf in
            ImGui.DragInt4(label, buf.baseAddress, speed, min, max, format, flags)
        }
        if changed {
            value.value = (arr[0], arr[1], arr[2], arr[3])
            onChange?()
        }
    }
}

// MARK: - DragIntRange2

/// A drag widget for an integer range (two values: current min and current max).
public struct DragIntRange2: UIComponent {
    private let label: String
    private let currentMin: Binding<Int32>
    private let currentMax: Binding<Int32>
    private var speed: Float
    private var min: Int32
    private var max: Int32
    private var format: String
    private var formatMax: String?
    private var flags: ImGuiSliderFlags
    private var onChange: (() -> Void)?

    public init(_ label: String, currentMin: Binding<Int32>, currentMax: Binding<Int32>, speed: Float = 1.0, min: Int32 = 0, max: Int32 = 0, format: String = "%d", formatMax: String? = nil, flags: ImGuiSliderFlags = ImGuiSliderFlags(0)) {
        self.label = label
        self.currentMin = currentMin
        self.currentMax = currentMax
        self.speed = speed
        self.min = min
        self.max = max
        self.format = format
        self.formatMax = formatMax
        self.flags = flags
    }

    public func speed(_ speed: Float) -> DragIntRange2 {
        var copy = self; copy.speed = speed; return copy
    }

    public func format(_ format: String) -> DragIntRange2 {
        var copy = self; copy.format = format; return copy
    }

    public func formatMax(_ formatMax: String?) -> DragIntRange2 {
        var copy = self; copy.formatMax = formatMax; return copy
    }

    public func flags(_ flags: ImGuiSliderFlags) -> DragIntRange2 {
        var copy = self; copy.flags = flags; return copy
    }

    public func onChange(_ handler: @escaping () -> Void) -> DragIntRange2 {
        var copy = self; copy.onChange = handler; return copy
    }

    public func render() {
        var vMin = currentMin.value
        var vMax = currentMax.value
        let changed = ImGui.DragIntRange2(label, &vMin, &vMax, speed, min, max, format, formatMax, flags)
        if changed {
            currentMin.value = vMin
            currentMax.value = vMax
            onChange?()
        }
    }
}
