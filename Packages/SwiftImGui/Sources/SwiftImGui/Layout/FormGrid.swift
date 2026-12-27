import CImGui

/// Single-pass immediate-mode form layout helper.
///
/// Measures the widest label up front using `UI.calcTextSize`, computes a shared
/// control column X and field width to a common right edge, and aligns every
/// label's baseline vertically to its adjacent framed control (`AlignTextToFramePadding`).
@MainActor
public struct FormGrid: UIComponent {
    /// Computed geometry for a single `FormGrid` pass.
    @MainActor
    public struct Metrics {
        public let startX: Float
        public let fieldX: Float
        public let rightEdgeX: Float
        public let fieldWidth: Float
        public let gap: Float

        /// Renders a left-aligned label aligned to frame padding, followed by
        /// a control at `fieldX` with default width `fieldWidth`.
        @UIBuilder
        public func row(_ label: String, @UIBuilder control: () -> Void) -> Void {
            SetCursorPosX(startX)
            Text(label).alignTextToFramePadding()
            SameLine(offsetFromStartX: fieldX)
            SetNextItemWidth(fieldWidth)
            control()
        }

        /// Renders a right-aligned label (ending at `fieldX - gap`) and left-aligned value at `fieldX`.
        @UIBuilder
        public func keyValue(_ label: String, _ value: String) -> Void {
            let labelRightX = fieldX - gap
            let labelW = UI.calcTextSize(label).x
            SetCursorPosX(max(startX, labelRightX - labelW))
            Text(label)
            SameLine(offsetFromStartX: fieldX)
            Text(value)
        }
    }

    private let labels: [String]
    private let startX: Float?
    private let rightEdgeX: Float?
    private let gap: Float
    private let minFieldWidth: Float
    private let content: (Metrics) -> Void

    public init(
        labels: [String],
        startX: Float? = nil,
        rightEdgeX: Float? = nil,
        gap: Float = 10,
        minFieldWidth: Float = 80,
        @UIBuilder content: @escaping (Metrics) -> Void
    ) {
        self.labels = labels
        self.startX = startX
        self.rightEdgeX = rightEdgeX
        self.gap = gap
        self.minFieldWidth = minFieldWidth
        self.content = content
    }

    /// Computes the window-local `SameLine(offsetFromStartX:)` value from the widest
    /// label width plus `gap`.
    public static func labelColumnX(labels: [String], startX: Float, gap: Float = 10) -> Float {
        var maxW: Float = 0
        for label in labels {
            let w = UI.calcTextSize(label).x
            if w > maxW { maxW = w }
        }
        return (startX + maxW + gap).rounded(.up)
    }

    /// Pure geometry calculation (exposed for unit testing).
    public static func computeColumn(
        maxLabelWidth: Float,
        startX: Float,
        rightEdgeX: Float,
        gap: Float = 10,
        minFieldWidth: Float = 80
    ) -> (fieldX: Float, fieldWidth: Float) {
        let fieldX = (startX + maxLabelWidth + gap).rounded(.up)
        let fieldWidth = max(minFieldWidth, rightEdgeX - fieldX)
        return (fieldX, fieldWidth)
    }

    public func render() {
        let originX = startX ?? UI.cursorPos.x
        let availX = UI.contentRegionAvail.x
        let rightX = rightEdgeX ?? (UI.cursorPos.x + availX)
        var maxW: Float = 0
        for label in labels {
            let w = UI.calcTextSize(label).x
            if w > maxW { maxW = w }
        }
        let geom = Self.computeColumn(
            maxLabelWidth: maxW,
            startX: originX,
            rightEdgeX: rightX,
            gap: gap,
            minFieldWidth: minFieldWidth
        )
        let metrics = Metrics(
            startX: originX,
            fieldX: geom.fieldX,
            rightEdgeX: rightX,
            fieldWidth: geom.fieldWidth,
            gap: gap
        )
        content(metrics)
    }
}
