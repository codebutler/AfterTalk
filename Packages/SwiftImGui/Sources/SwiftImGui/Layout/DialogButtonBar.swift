import CImGui

/// Descriptor for a push button inside a `DialogButtonBar`.
@MainActor
public struct DialogButton {
    public let title: String
    public let minWidth: Float
    public let isEnabled: Bool
    public let isDefault: Bool
    public let tooltip: String?
    public let action: () -> Void

    public init(
        _ title: String,
        minWidth: Float = 76,
        enabled: Bool = true,
        isDefault: Bool = false,
        tooltip: String? = nil,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.minWidth = minWidth
        self.isEnabled = enabled
        self.isDefault = isDefault
        self.tooltip = tooltip
        self.action = action
    }
}

/// Single-pass Classic Mac OS 8/9 Platinum dialog/window bottom action bar with
/// optional leading (left) and trailing (right-aligned) button groups.
///
/// Enforces uniform Platinum dialog footer spacing without a divider:
/// - `topSpacing` (default `12pt`) above the button row
/// - `spacing` (default `12pt`) between adjacent buttons
/// - `minGroupGap` (default `16pt`) separating leading and trailing groups
/// - `3pt` trailing right inset and `3pt` bottom clearance whenever any button is
///   marked `isDefault: true` so the CDEF 23 3pt default-button outer ring never
///   clips or crowds the dialog frame (and never shifts when toggling `enabled`).
@MainActor
public struct DialogButtonBar: UIComponent {
    /// Standard Classic Mac OS 8/9 Platinum interior window padding for dialogs and modals (`12pt` on all sides).
    nonisolated public static var dialogWindowPadding: ImVec2 { ImVec2(12, 12) }

    /// Standard vertical gap between dialog content and the bottom button row (`12pt`).
    nonisolated public static let defaultTopSpacing: Float = 12

    /// Standard horizontal gap between buttons in the same group (`12pt`).
    nonisolated public static let defaultButtonSpacing: Float = 12

    /// Minimum horizontal gap separating leading and trailing button groups (`16pt`).
    nonisolated public static let defaultMinGroupGap: Float = 16

    /// Outer ring clearance (in logical points) for Classic Mac OS 8/9 CDEF 23 default buttons (`3pt`).
    nonisolated public static let defaultRingClearance: Float = 3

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
    private let topSpacing: Float
    private let bottomInset: Float?

    public init(
        leading: [DialogButton] = [],
        trailing: [DialogButton] = [],
        width: Float? = nil,
        spacing: Float = DialogButtonBar.defaultButtonSpacing,
        minGroupGap: Float = DialogButtonBar.defaultMinGroupGap,
        topSpacing: Float = DialogButtonBar.defaultTopSpacing,
        bottomInset: Float? = nil
    ) {
        self.leading = leading
        self.trailing = trailing
        self.width = width
        self.spacing = spacing
        self.minGroupGap = minGroupGap
        self.topSpacing = topSpacing
        self.bottomInset = bottomInset
    }

    /// Pure vertical height helper (unit-testable without a GPU) returning the total vertical
    /// space consumed by a `DialogButtonBar` below the preceding widget's bottom edge.
    public static func computeReservedHeight(
        frameHeight: Float,
        topSpacing: Float = defaultTopSpacing,
        hasDefaultButton: Bool = true,
        bottomInset: Float? = nil
    ) -> Float {
        let clearance = bottomInset ?? (hasDefaultButton ? defaultRingClearance : 0)
        return max(0, topSpacing) + frameHeight + max(0, clearance)
    }

    /// Total vertical space (in logical points) to reserve below a scrolling list/table
    /// for a `DialogButtonBar` in the active ImGui context.
    public static func reservedHeight(
        topSpacing: Float = defaultTopSpacing,
        hasDefaultButton: Bool = true,
        bottomInset: Float? = nil
    ) -> Float {
        computeReservedHeight(
            frameHeight: UI.frameHeight,
            topSpacing: topSpacing,
            hasDefaultButton: hasDefaultButton,
            bottomInset: bottomInset
        )
    }

    /// Pure layout geometry helper (unit-testable without a GPU).
    public static func computeLayout(
        originX: Float,
        availableWidth: Float,
        leadingWidths: [Float],
        trailingWidths: [Float],
        spacing: Float = defaultButtonSpacing,
        minGroupGap: Float = defaultMinGroupGap,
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
        // Pass `hide_text_after_double_hash = true` so `##id` / `###id` suffixes
        // never inflate the measured visible label width.
        let textW = ImGui.CalcTextSize(btn.title, nil, true, -1.0).x.rounded(.up)
        // Standard Platinum button horizontal padding (12pt each side)
        return max(btn.minWidth, textW + 24)
    }

    public func render() {
        guard !leading.isEmpty || !trailing.isEmpty else { return }

        if topSpacing > 0 {
            let extraTop = max(0, topSpacing - UI.itemSpacing.y)
            if extraTop > 0 {
                ImGui.SetCursorPosY(UI.cursorPos.y + extraTop)
            }
        }

        let originX = UI.cursorPos.x
        let availW = width ?? UI.contentRegionAvail.x
        let leadingW = leading.map(measureWidth)
        let trailingW = trailing.map(measureWidth)
        let leftInset: Float = leading.first?.isDefault == true ? Self.defaultRingClearance : 0
        let hasTrailingDefault = trailing.last?.isDefault == true
        let hasAnyDefault = leading.contains(where: \.isDefault) || trailing.contains(where: \.isDefault)
        let rightInset: Float = hasTrailingDefault ? Self.defaultRingClearance : 0
        let effectiveBottomInset = bottomInset ?? (hasAnyDefault ? Self.defaultRingClearance : 0)

        let layout = Self.computeLayout(
            originX: originX + leftInset,
            availableWidth: max(0, availW - leftInset),
            leadingWidths: leadingW,
            trailingWidths: trailingW,
            spacing: spacing,
            minGroupGap: minGroupGap,
            trailingRightInset: rightInset
        )

        renderButtons(layout: layout, leadingW: leadingW, trailingW: trailingW)

        if effectiveBottomInset > 0 {
            let rowBottomY = UI.cursorPos.y - UI.itemSpacing.y
            ImGui.SetCursorPosY(rowBottomY)
            ImGui.Dummy(ImVec2(0, effectiveBottomInset))
        }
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
                if let tip = btn.tooltip {
                    Button(btn.title, size: ImVec2(leadingW[i], 0), action: btn.action)
                        .isDefault(btn.isDefault && btn.isEnabled)
                        .tooltip(tip, allowWhenDisabled: true)
                } else {
                    Button(btn.title, size: ImVec2(leadingW[i], 0), action: btn.action)
                        .isDefault(btn.isDefault && btn.isEnabled)
                }
            }
        }

        for (i, btn) in trailing.enumerated() {
            if hasLeading || i > 0 {
                SameLine(offsetFromStartX: layout.trailingX[i])
            } else {
                SetCursorPosX(layout.trailingX[i])
            }
            BeginDisabled(!btn.isEnabled) {
                if let tip = btn.tooltip {
                    Button(btn.title, size: ImVec2(trailingW[i], 0), action: btn.action)
                        .isDefault(btn.isDefault && btn.isEnabled)
                        .tooltip(tip, allowWhenDisabled: true)
                } else {
                    Button(btn.title, size: ImVec2(trailingW[i], 0), action: btn.action)
                        .isDefault(btn.isDefault && btn.isEnabled)
                }
            }
        }
    }
}
