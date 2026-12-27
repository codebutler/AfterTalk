import CImGui

/// Descriptor for a push button inside a `DialogButtonBar`.
@MainActor
public struct DialogButton {
    public let title: String
    public let minWidth: Float
    public let isEnabled: Bool
    public let isDefault: Bool
    public let action: () -> Void

    public init(
        _ title: String,
        minWidth: Float = 76,
        enabled: Bool = true,
        isDefault: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.minWidth = minWidth
        self.isEnabled = enabled
        self.isDefault = isDefault
        self.action = action
    }
}

/// Single-pass dialog/window bottom action bar with optional leading (left)
/// and trailing (right-aligned) button groups.
///
/// Measures button widths up front so right-aligned buttons (`Cancel`, `OK`)
/// align cleanly to the window's right margin (accounting for the 3pt Platinum
/// default-button ring) and never collide with leading buttons.
@MainActor
public struct DialogButtonBar: UIComponent {
    public struct LayoutResult: Equatable {
        public let leadingX: [Float]
        public let trailingX: [Float]
        public let totalRequiredWidth: Float
    }

    private let leading: [DialogButton]
    private let trailing: [DialogButton]
    private let width: Float?
    private let spacing: Float
    private let minGroupGap: Float

    public init(
        leading: [DialogButton] = [],
        trailing: [DialogButton] = [],
        width: Float? = nil,
        spacing: Float = 12,
        minGroupGap: Float = 16
    ) {
        self.leading = leading
        self.trailing = trailing
        self.width = width
        self.spacing = spacing
        self.minGroupGap = minGroupGap
    }

    /// Pure layout geometry helper (unit-testable without a GPU).
    public static func computeLayout(
        originX: Float,
        availableWidth: Float,
        leadingWidths: [Float],
        trailingWidths: [Float],
        spacing: Float = 12,
        minGroupGap: Float = 16,
        trailingRightInset: Float = 0
    ) -> LayoutResult {
        var leadingX: [Float] = []
        var cursor = originX
        for (idx, w) in leadingWidths.enumerated() {
            if idx > 0 { cursor += spacing }
            leadingX.append(cursor)
            cursor += w
        }
        let leadingEndX = cursor

        let trailingTotal: Float = trailingWidths.reduce(0, +)
            + Float(max(0, trailingWidths.count - 1)) * spacing
        let desiredTrailingStart = originX + availableWidth - trailingRightInset - trailingTotal
        let minTrailingStart = leadingWidths.isEmpty ? originX : (leadingEndX + minGroupGap)
        let trailingStart = max(minTrailingStart, desiredTrailingStart)

        var trailingX: [Float] = []
        var tCursor = trailingStart
        for (idx, w) in trailingWidths.enumerated() {
            if idx > 0 { tCursor += spacing }
            trailingX.append(tCursor)
            tCursor += w
        }

        let leadingTotal: Float = leadingWidths.reduce(0, +)
            + Float(max(0, leadingWidths.count - 1)) * spacing
        let required: Float = {
            if leadingWidths.isEmpty { return trailingTotal + trailingRightInset }
            if trailingWidths.isEmpty { return leadingTotal }
            return leadingTotal + minGroupGap + trailingTotal + trailingRightInset
        }()

        return LayoutResult(
            leadingX: leadingX,
            trailingX: trailingX,
            totalRequiredWidth: required
        )
    }

    private func measureWidth(_ btn: DialogButton) -> Float {
        let textW = UI.calcTextSize(btn.title).x.rounded(.up)
        // Standard Platinum button horizontal padding (12pt each side)
        return max(btn.minWidth, textW + 24)
    }

    public func render() {
        let originX = UI.cursorPos.x
        let availW = width ?? UI.contentRegionAvail.x
        let leadingW = leading.map(measureWidth)
        let trailingW = trailing.map(measureWidth)
        let hasTrailingDefault = trailing.last?.isDefault == true && trailing.last?.isEnabled == true
        let rightInset: Float = hasTrailingDefault ? 3 : 0

        let layout = Self.computeLayout(
            originX: originX,
            availableWidth: availW,
            leadingWidths: leadingW,
            trailingWidths: trailingW,
            spacing: spacing,
            minGroupGap: minGroupGap,
            trailingRightInset: rightInset
        )

        renderButtons(layout: layout, leadingW: leadingW, trailingW: trailingW)
    }

    @UIBuilder
    private func renderButtons(layout: LayoutResult, leadingW: [Float], trailingW: [Float]) -> Void {
        let hasLeading = !leading.isEmpty
        for (i, btn) in leading.enumerated() {
            if i > 0 {
                SameLine(offsetFromStartX: layout.leadingX[i])
            } else {
                SetCursorPosX(layout.leadingX[i])
            }
            BeginDisabled(!btn.isEnabled) {
                Button(btn.title, size: ImVec2(leadingW[i], 0), action: btn.action)
                    .isDefault(btn.isDefault && btn.isEnabled)
            }
        }

        for (i, btn) in trailing.enumerated() {
            if hasLeading || i > 0 {
                SameLine(offsetFromStartX: layout.trailingX[i])
            } else {
                SetCursorPosX(layout.trailingX[i])
            }
            BeginDisabled(!btn.isEnabled) {
                Button(btn.title, size: ImVec2(trailingW[i], 0), action: btn.action)
                    .isDefault(btn.isDefault && btn.isEnabled)
            }
        }
    }
}
