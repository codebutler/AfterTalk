import CImGui

// MARK: - PlotLines

/// Plots a line graph from an array of float values.
public struct PlotLines: UIComponent {
    private let label: String
    private let values: [Float]
    private var valuesOffset: Int32
    private var overlayText: String?
    private var scaleMin: Float
    private var scaleMax: Float
    private var graphSize: ImVec2

    /// Creates a line plot.
    /// - Parameters:
    ///   - label: The widget label.
    ///   - values: Array of float data points.
    ///   - valuesOffset: Offset into the values array (default 0).
    ///   - overlayText: Optional text overlaid on the graph.
    ///   - scaleMin: Minimum scale value (default FLT_MAX = auto).
    ///   - scaleMax: Maximum scale value (default FLT_MAX = auto).
    ///   - graphSize: Size of the graph widget (default 0,0 = auto).
    public init(
        _ label: String,
        values: [Float],
        valuesOffset: Int32 = 0,
        overlayText: String? = nil,
        scaleMin: Float = .greatestFiniteMagnitude,
        scaleMax: Float = .greatestFiniteMagnitude,
        graphSize: ImVec2 = ImVec2(x: 0, y: 0)
    ) {
        self.label = label
        self.values = values
        self.valuesOffset = valuesOffset
        self.overlayText = overlayText
        self.scaleMin = scaleMin
        self.scaleMax = scaleMax
        self.graphSize = graphSize
    }

    /// Sets the offset into the values array.
    public func valuesOffset(_ offset: Int32) -> PlotLines {
        var copy = self; copy.valuesOffset = offset; return copy
    }

    /// Sets the overlay text.
    public func overlayText(_ text: String?) -> PlotLines {
        var copy = self; copy.overlayText = text; return copy
    }

    /// Sets the minimum scale value.
    public func scaleMin(_ min: Float) -> PlotLines {
        var copy = self; copy.scaleMin = min; return copy
    }

    /// Sets the maximum scale value.
    public func scaleMax(_ max: Float) -> PlotLines {
        var copy = self; copy.scaleMax = max; return copy
    }

    /// Sets the graph size.
    public func graphSize(_ size: ImVec2) -> PlotLines {
        var copy = self; copy.graphSize = size; return copy
    }

    public func render() {
        values.withUnsafeBufferPointer { buffer in
            ImGui.PlotLines(
                label,
                buffer.baseAddress,
                Int32(values.count),
                valuesOffset,
                overlayText,
                scaleMin,
                scaleMax,
                graphSize,
                Int32(MemoryLayout<Float>.stride)
            )
        }
    }
}

// MARK: - PlotHistogram

/// Plots a histogram from an array of float values.
public struct PlotHistogram: UIComponent {
    private let label: String
    private let values: [Float]
    private var valuesOffset: Int32
    private var overlayText: String?
    private var scaleMin: Float
    private var scaleMax: Float
    private var graphSize: ImVec2

    /// Creates a histogram plot.
    /// - Parameters:
    ///   - label: The widget label.
    ///   - values: Array of float data points.
    ///   - valuesOffset: Offset into the values array (default 0).
    ///   - overlayText: Optional text overlaid on the graph.
    ///   - scaleMin: Minimum scale value (default FLT_MAX = auto).
    ///   - scaleMax: Maximum scale value (default FLT_MAX = auto).
    ///   - graphSize: Size of the graph widget (default 0,0 = auto).
    public init(
        _ label: String,
        values: [Float],
        valuesOffset: Int32 = 0,
        overlayText: String? = nil,
        scaleMin: Float = .greatestFiniteMagnitude,
        scaleMax: Float = .greatestFiniteMagnitude,
        graphSize: ImVec2 = ImVec2(x: 0, y: 0)
    ) {
        self.label = label
        self.values = values
        self.valuesOffset = valuesOffset
        self.overlayText = overlayText
        self.scaleMin = scaleMin
        self.scaleMax = scaleMax
        self.graphSize = graphSize
    }

    /// Sets the offset into the values array.
    public func valuesOffset(_ offset: Int32) -> PlotHistogram {
        var copy = self; copy.valuesOffset = offset; return copy
    }

    /// Sets the overlay text.
    public func overlayText(_ text: String?) -> PlotHistogram {
        var copy = self; copy.overlayText = text; return copy
    }

    /// Sets the minimum scale value.
    public func scaleMin(_ min: Float) -> PlotHistogram {
        var copy = self; copy.scaleMin = min; return copy
    }

    /// Sets the maximum scale value.
    public func scaleMax(_ max: Float) -> PlotHistogram {
        var copy = self; copy.scaleMax = max; return copy
    }

    /// Sets the graph size.
    public func graphSize(_ size: ImVec2) -> PlotHistogram {
        var copy = self; copy.graphSize = size; return copy
    }

    public func render() {
        values.withUnsafeBufferPointer { buffer in
            ImGui.PlotHistogram(
                label,
                buffer.baseAddress,
                Int32(values.count),
                valuesOffset,
                overlayText,
                scaleMin,
                scaleMax,
                graphSize,
                Int32(MemoryLayout<Float>.stride)
            )
        }
    }
}
