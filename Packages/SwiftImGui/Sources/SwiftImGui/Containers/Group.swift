import CImGui

/// Groups child components together so they can be treated as a single item
/// for layout purposes (e.g., `SameLine`, `IsItemHovered`).
///
/// Wraps `ImGui.BeginGroup` / `ImGui.EndGroup`.
///
/// Usage:
/// ```swift
/// Group {
///     Text("Line 1")
///     Text("Line 2")
/// }
/// ```
public struct Group: UIComponent {
    let content: () -> Void

    public init(
        @UIBuilder content: @escaping () -> Void
    ) {
        self.content = content
    }

    public func render() {
        ImGui.BeginGroup()

        content()

        ImGui.EndGroup()
    }
}

/// Classic Mac OS 9 Platinum titled Primary Group Box (CDEF 10).
/// Automatically wraps its content and draws the etched group box behind it.
public struct PlatinumGroupBox: UIComponent {
    private let title: String
    private let width: Float
    private let content: () -> Void

    /// Drop from the layout cursor to the etched top edge, so a title straddles the border.
    private static let titleDrop: Float = 7
    private static let padBottom: Float = 10
    /// Gap left between the box's bottom edge and the next item.
    private static let bottomMargin: Float = 2

    private static func padTop(titled: Bool) -> Float { titled ? 14 : 10 }

    /// Height the box adds around its content, from the layout cursor to where the next item starts.
    /// Subtract it from the available height to size a list that fills the rest of a pane exactly.
    public static func chromeHeight(titled: Bool = true) -> Float {
        (titled ? titleDrop : 0) + padTop(titled: titled) + padBottom + bottomMargin
    }

    public init(
        _ title: String,
        width: Float = 0,
        @UIBuilder content: @escaping () -> Void
    ) {
        self.title = title
        self.width = width
        self.content = content
    }

    public func render() {
        let dl = ImGui.GetWindowDrawList()
        let avail = ImGui.GetContentRegionAvail()
        let boxWidth = width > 0 ? width : avail.x
        let padX: Float = 10
        let padTop = Self.padTop(titled: !title.isEmpty)
        let padBottom = Self.padBottom

        let startScreen = ImGui.GetCursorScreenPos()
        let localStartX = ImGui.GetCursorPosX()
        let boxTop = startScreen.y + (title.isEmpty ? 0 : Self.titleDrop)

        // Use a dedicated ImDrawListSplitter so PlatinumGroupBox can safely nest inside PlatinumTabView
        var splitter = ImDrawListSplitter()
        if let dl {
            splitter.Split(dl, 2)
            splitter.SetCurrentChannel(dl, 1)
        }

        ImGui.SetCursorScreenPos(ImVec2(startScreen.x + padX, boxTop + padTop))
        ImGui.BeginGroup()
        let prevWorkMaxX = PlatinumPushWorkRectMaxX(startScreen.x + boxWidth - padX)
        ImGui.PushTextWrapPos(localStartX + boxWidth - padX)
        content()
        ImGui.PopTextWrapPos()
        PlatinumPopWorkRectMaxX(prevWorkMaxX)
        ImGui.EndGroup()

        let contentMaxY = ImGui.GetItemRectMax().y
        let boxBottom = max(boxTop + padTop + padBottom + 10, contentMaxY + padBottom)

        if let dl {
            splitter.SetCurrentChannel(dl, 0)
            let winActive = PlatinumIsWindowActive()
            title.withCString { cTitle in
                platinum_draw_group_box_titled(
                    dl,
                    Int32(startScreen.x.rounded()),
                    Int32(boxTop.rounded()),
                    Int32((startScreen.x + boxWidth).rounded()),
                    Int32(boxBottom.rounded()),
                    winActive,
                    0,
                    cTitle
                )
            }
            splitter.Merge(dl)
        }

        // Advance layout cursor cleanly below the group box
        ImGui.SetCursorScreenPos(ImVec2(startScreen.x, boxBottom + Self.bottomMargin))
        ImGui.Dummy(ImVec2(boxWidth, 0))
    }
}
