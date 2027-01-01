import CImGui

/// Fused bevel buttons: the one way to choose between a few views or modes, where the current one
/// stays pressed, or to step back and forward, where none does.
public struct SegmentedControl: UIComponent {
    public enum Symbol {
        /// For a segment that isn't enabled, the grayed version of the icon.
        case icon(ImTextureID)
        /// In the font around the control. Use `textSegmentSize` for a size that fits all texts.
        case text(String)
        /// The same with a style, such as a bold B.
        case styled(String, TextLook)
        case arrowLeft
        case arrowRight
    }

    public struct Segment {
        let symbol: Symbol
        let isSelected: Bool
        let isEnabled: Bool
        let tooltip: String?
        let action: () -> Void

        public init(
            _ symbol: Symbol,
            isSelected: Bool = false,
            enabled: Bool = true,
            tooltip: String? = nil,
            action: @escaping () -> Void
        ) {
            self.symbol = symbol
            self.isSelected = isSelected
            self.isEnabled = enabled
            self.tooltip = tooltip
            self.action = action
        }
    }

    private let id: String
    private let segmentSize: ImVec2
    private let iconSize: Float
    private let segments: [Segment]

    public init(_ id: String, segmentSize: ImVec2, iconSize: Float = 16, segments: [Segment]) {
        self.id = id
        self.segmentSize = segmentSize
        self.iconSize = iconSize
        self.segments = segments
    }

    /// Size of segments that hold these texts, in the current font.
    public static func textSegmentSize(_ texts: [String]) -> ImVec2 {
        let width = texts.map { ImGui.CalcTextSize($0).x }.max() ?? 0
        return ImVec2((width + 24).rounded(.up), 20)
    }

    public func render() {
        let origin = ImGui.GetCursorPos()
        Group {
            ForEachIndex(segments.indices) { i in
                let segment = segments[i]
                let place = ImVec2(origin.x + Float(i) * segmentSize.x, origin.y)
                SetCursorPos(place)
                let area = TapArea(segmentID(i), size: segmentSize, navFocusable: segment.isEnabled)
                    .onTap { if segment.isEnabled { segment.action() } }
                if let tooltip = segment.tooltip {
                    area.tooltip(tooltip)
                } else {
                    area
                }
                let isHeld = ImGui.IsItemActive() && ImGui.IsItemHovered(0)
                let hasFocus = segment.isEnabled && CImGui_IsNavFocusOnItem(ImGui.GetItemID())
                // Not inside the `TapArea`, which would make the whole row higher by the space between items.
                SetCursorPos(place)
                Canvas(width: segmentSize.x, height: segmentSize.y) { dl, rect in
                    Self.drawSegment(
                        dl: dl,
                        origin: ImVec2(rect.minX, rect.minY),
                        size: segmentSize,
                        symbol: segment.symbol,
                        iconSize: iconSize,
                        isSelected: segment.isSelected && segment.isEnabled,
                        isHeld: isHeld && segment.isEnabled,
                        isEnabled: segment.isEnabled,
                        isFirst: i == 0
                    )
                    // Over the picture, which covers the ring of the `TapArea`.
                    if hasFocus && PlatinumIsWindowActive() {
                        PlatinumDrawFocusRing(dl, ImVec2(rect.minX, rect.minY), ImVec2(rect.maxX, rect.maxY), true)
                    }
                }
            }
        }.render()
    }

    private func segmentID(_ index: Int) -> String { "\(id)_\(index)" }

    /// The item of the last segment, for keyboard navigation that continues after this control.
    public var lastItemID: ImGuiID {
        segmentID(segments.count - 1).withCString { ImGui.GetID($0, $0 + strlen($0)) }
    }

    /// Draws one segment, for a control inside a canvas that handles its own clicks.
    public static func drawSegment(
        dl: UnsafeMutablePointer<ImDrawList>,
        origin: ImVec2,
        size: ImVec2,
        symbol: Symbol,
        iconSize: Float,
        isSelected: Bool,
        isHeld: Bool = false,
        isEnabled: Bool = true,
        isFirst: Bool
    ) {
        let isDark = UI.isDarkMode
        let isActive = PlatinumIsWindowActive()
        let isPressed = (isSelected || isHeld) && isActive
        let x0 = origin.x.rounded(), y0 = origin.y.rounded()
        let x1 = (origin.x + size.x).rounded(), y1 = (origin.y + size.y).rounded()

        platinum_draw_bevel_button(dl, Int32(x0), Int32(y0), Int32(x1), Int32(y1), isActive, isPressed, isSelected, 0)
        if isSelected && isActive {
            drawAccent(dl: dl, x0: x0 + 1, y0: y0 + 1, x1: x1 - 1, y1: y1 - 1, isDark: isDark)
        }

        // One shared line between two segments instead of two borders.
        if !isFirst {
            let seam = isActive
                ? (isDark ? IM_COL32(0x12, 0x13, 0x18) : IM_COL32(0x44, 0x44, 0x44))
                : (isDark ? IM_COL32(0x46, 0x48, 0x52) : IM_COL32(0x99, 0x99, 0x99))
            CImGui_DrawListAddRectFilled(dl, x0, y0 + 1, x0 + 1, y1 - 1, seam)
        }

        let shift: Float = isPressed ? 1 : 0
        switch symbol {
        case .icon(let icon):
            guard icon != ImTextureID_Invalid else { return }
            let ix = (x0 + (x1 - x0 - iconSize) * 0.5).rounded() + shift
            let iy = (y0 + (y1 - y0 - iconSize) * 0.5).rounded() + shift
            let tint: ImU32 = isActive && isEnabled ? 0xFFFFFFFF : 0x99FFFFFF
            CImGui_DrawListAddImage(dl, icon, ix, iy, ix + iconSize, iy + iconSize, tint)
        case .text, .styled:
            let (text, look): (String, TextLook) = switch symbol {
            case .text(let text): (text, [])
            case .styled(let text, let look): (text, look)
            default: ("", [])
            }
            let color = UI.colorU32(ImGuiCol(
                isActive && isEnabled ? ImGuiCol_Text.rawValue : ImGuiCol_TextDisabled.rawValue
            ))
            let textSize = ImGui.CalcTextSize(text)
            let position = ImVec2(
                ((x0 + x1 - textSize.x) * 0.5).rounded(.down) + shift,
                ((y0 + y1 - textSize.y) * 0.5).rounded(.down) + shift
            )
            if let font = ImGui.GetFont() {
                look.draw(text, font: font, size: ImGui.GetFontSize(), at: position, color: color, width: textSize.x, on: dl)
            }
        case .arrowLeft, .arrowRight:
            let color = UI.colorU32(ImGuiCol(
                isActive && isEnabled ? ImGuiCol_Text.rawValue : ImGuiCol_TextDisabled.rawValue
            ))
            drawArrow(
                dl: dl,
                centerX: ((x0 + x1) * 0.5).rounded(.down) + shift,
                centerY: ((y0 + y1) * 0.5).rounded(.down) + shift,
                pointsLeft: { if case .arrowLeft = symbol { true } else { false } }(),
                color: color
            )
        }
    }

    /// A `4x7` pixel triangle.
    private static func drawArrow(
        dl: UnsafeMutablePointer<ImDrawList>,
        centerX: Float, centerY: Float,
        pointsLeft: Bool,
        color: ImU32
    ) {
        for column in 0..<4 {
            let half = Float(column)
            let x = pointsLeft ? centerX - 2 + half : centerX + 1 - half
            CImGui_DrawListAddRectFilled(dl, x, centerY - half, x + 1, centerY + half + 1, color)
        }
    }

    /// Tints the pressed segment with the Appearance accent color inside its frame.
    private static func drawAccent(
        dl: UnsafeMutablePointer<ImDrawList>,
        x0: Float, y0: Float, x1: Float, y1: Float,
        isDark: Bool
    ) {
        let highlight = UI.platinumHighlightColor
        let accent = (highlight.x, highlight.y, highlight.z)
        let fill: ImU32
        let topLeft: ImU32
        let bottomRight: ImU32
        if isDark {
            let base: (Float, Float, Float) = (0.145, 0.155, 0.200)
            func bright(_ c: Float) -> Float { min(1, c * 1.15 + 0.18) }
            fill = UI.blendedU32(base: base, tint: accent, factor: 0.36)
            topLeft = UI.blendedU32(base: (0.075, 0.082, 0.110), tint: accent, factor: 0.20)
            bottomRight = UI.blendedU32(
                base: base,
                tint: (bright(accent.0), bright(accent.1), bright(accent.2)),
                factor: 0.44
            )
        } else {
            fill = UI.blendedU32(base: (0.76, 0.77, 0.80), tint: accent, factor: 0.36)
            topLeft = UI.blendedU32(base: (0.34, 0.35, 0.40), tint: accent, factor: 0.42)
            bottomRight = UI.blendedU32(base: (0.94, 0.95, 0.98), tint: accent, factor: 0.20)
        }
        CImGui_DrawListAddRectFilled(dl, x0, y0, x1, y1, fill)
        CImGui_DrawListAddRectFilled(dl, x0, y0, x1, y0 + 1, topLeft)
        CImGui_DrawListAddRectFilled(dl, x0, y0, x0 + 1, y1, topLeft)
        CImGui_DrawListAddRectFilled(dl, x0 + 1, y1 - 1, x1, y1, bottomRight)
        CImGui_DrawListAddRectFilled(dl, x1 - 1, y0 + 1, x1, y1, bottomRight)
    }
}
