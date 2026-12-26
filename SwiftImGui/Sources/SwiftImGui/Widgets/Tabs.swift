import CImGui

/// Wraps `BeginTabBar`/`EndTabBar` to create a tab bar container.
public struct TabBar: UIComponent {
    private let strId: String
    private var flags: Int32
    private let content: () -> Void

    public init(
        _ strId: String,
        flags: Int32 = 0,
        @UIBuilder content: @escaping () -> Void
    ) {
        self.strId = strId
        self.flags = flags
        self.content = content
    }

    public func render() {
        if ImGui.BeginTabBar(strId, flags) {
            content()
            ImGui.EndTabBar()
        }
    }

    /// Sets the tab bar flags.
    public func flags(_ flags: Int32) -> TabBar {
        var copy = self
        copy.flags = flags
        return copy
    }
}

/// Wraps `BeginTabItem`/`EndTabItem` to create a tab within a tab bar.
public struct TabItem: UIComponent {
    private let label: String
    private var open: Binding<Bool>?
    private var flags: Int32
    private let content: () -> Void

    public init(
        _ label: String,
        open: Binding<Bool>? = nil,
        flags: Int32 = 0,
        @UIBuilder content: @escaping () -> Void
    ) {
        self.label = label
        self.open = open
        self.flags = flags
        self.content = content
    }

    public func render() {
        let isOpen: Bool
        if let open {
            isOpen = open.withUnsafeMutablePointer { openPtr in
                ImGui.BeginTabItem(label, openPtr, flags)
            }
        } else {
            isOpen = ImGui.BeginTabItem(label, nil, flags)
        }
        if isOpen {
            content()
            ImGui.EndTabItem()
        }
    }

    /// Sets the tab item flags.
    public func flags(_ flags: Int32) -> TabItem {
        var copy = self
        copy.flags = flags
        return copy
    }
}

/// Wraps `ImGui::TabItemButton` to create a button that appears as a tab.
public struct TabItemButton: UIComponent {
    private let label: String
    private var flags: Int32
    private var action: (() -> Void)?

    public init(
        _ label: String,
        flags: Int32 = 0,
        action: (() -> Void)? = nil
    ) {
        self.label = label
        self.flags = flags
        self.action = action
    }

    public func render() {
        if ImGui.TabItemButton(label, flags) {
            action?()
        }
    }

    /// Sets the tab item button flags.
    public func flags(_ flags: Int32) -> TabItemButton {
        var copy = self
        copy.flags = flags
        return copy
    }

    /// Sets the action to perform when clicked.
    public func action(_ action: @escaping () -> Void) -> TabItemButton {
        var copy = self
        copy.action = action
        return copy
    }
}

/// Authentic Mac OS 9 Platinum CDEF 8 tab control with beveled rounded tabs
/// seamlessly joined to a raised 3D tab pane.
public struct PlatinumTabView: UIComponent {
    private let id: String
    private let tabs: [String]
    private let selection: Binding<Int32>
    private let width: Float
    private let height: Float
    private let content: () -> Void

    /// - Parameters:
    ///   - id: Unique ImGui ID scope for the tab bar.
    ///   - tabs: Visible tab titles.
    ///   - selection: Binding to the selected 0-based tab index.
    ///   - width: Explicit width in points, or `0` to fill available width.
    ///   - height: Explicit total height (> 0), negative to leave bottom margin from available height,
    ///             or `0` to size tightly to the active tab's content.
    public init(
        _ id: String,
        tabs: [String],
        selection: Binding<Int32>,
        width: Float = 0,
        height: Float = 0,
        @UIBuilder content: @escaping () -> Void
    ) {
        self.id = id
        self.tabs = tabs
        self.selection = selection
        self.width = width
        self.height = height
        self.content = content
    }

    public func render() {
        guard !tabs.isEmpty else { return }
        let dl = ImGui.GetWindowDrawList()
        let avail = ImGui.GetContentRegionAvail()
        let totalWidth = width > 0 ? width : avail.x
        let tabHeaderHeight: Float = 21  // LARGE_PANE_OFFSET in platinum_cdef.cpp
        let tabHInset: Float = 5         // TAB_H_INSET in platinum_cdef.cpp
        let panePadX: Float = 12
        let panePadTop: Float = 12
        let panePadBottom: Float = 12

        // Compute natural tab widths matching Mac OS 9 Control Panels
        var tabWidths: [Int32] = tabs.map { label in
            let sz = ImGui.CalcTextSize(label, nil, false, -1)
            return max(64, Int32(sz.x.rounded(.up)) + 28)
        }
        let maxTabsArea = max(80, Int32(totalWidth) - Int32(tabHInset) * 2)
        let sumWidths = tabWidths.reduce(0, +)
        if sumWidths > maxTabsArea, sumWidths > 0 {
            let scale = Float(maxTabsArea) / Float(sumWidths)
            tabWidths = tabWidths.map { max(40, Int32(Float($0) * scale)) }
        }

        let startScreen = ImGui.GetCursorScreenPos()
        let baseX = startScreen.x.rounded()
        let baseY = startScreen.y.rounded()
        let localStartX = ImGui.GetCursorPosX()

        id.withCString { cStr in
            ImGui.PushID(cStr, cStr + strlen(cStr))
        }
        var splitter = ImDrawListSplitter()
        if let dl {
            splitter.Split(dl, 2)
            splitter.SetCurrentChannel(dl, 1)
        }

        var tabX = baseX + tabHInset
        for i in 0..<tabs.count {
            let tw = Float(tabWidths[i])
            ImGui.SetCursorScreenPos(ImVec2(tabX, baseY))
            if ImGui.InvisibleButton("##ptab_\(i)", ImVec2(tw, tabHeaderHeight), 0) {
                selection.setIfChanged(Int32(i))
            }
            tabX += tw
        }

        // Render active tab body inside the pane
        let contentStartX = startScreen.x + panePadX
        let contentStartY = startScreen.y + tabHeaderHeight + panePadTop
        let innerWidth = max(40, totalWidth - panePadX * 2)
        let resolvedBottom: Float

        if height != 0 {
            let totalH = height > 0 ? height : max(80, avail.y + height)
            resolvedBottom = startScreen.y + totalH
            let innerHeight = max(24, totalH - tabHeaderHeight - panePadTop - panePadBottom)
            ImGui.SetCursorScreenPos(ImVec2(contentStartX, contentStartY))
            let childWinFlags = ImGuiWindowFlags(
                ImGuiWindowFlags_NoScrollbar.rawValue |
                ImGuiWindowFlags_NoScrollWithMouse.rawValue
            )
            ImGui.PushStyleColor(Int32(ImGuiCol_ChildBg.rawValue), ImVec4(0, 0, 0, 0))
            if ImGui.BeginChild("##ptab_body", ImVec2(innerWidth, innerHeight), 0, childWinFlags) {
                content()
            }
            ImGui.EndChild()
            ImGui.PopStyleColor(1)
        } else {
            ImGui.SetCursorScreenPos(ImVec2(contentStartX, contentStartY))
            ImGui.BeginGroup()
            let prevWorkMaxX = PlatinumPushWorkRectMaxX(contentStartX + innerWidth)
            ImGui.PushTextWrapPos(localStartX + totalWidth - panePadX)
            content()
            ImGui.PopTextWrapPos()
            PlatinumPopWorkRectMaxX(prevWorkMaxX)
            ImGui.EndGroup()

            let contentMaxY = ImGui.GetItemRectMax().y
            resolvedBottom = max(contentStartY + 24, contentMaxY + panePadBottom)
        }

        // Channel 0: Platinum CDEF 8 tab pane + beveled tabs + centered tab labels
        if let dl {
            splitter.SetCurrentChannel(dl, 0)
            let winActive = PlatinumIsWindowActive()
            let activeSelected = max(0, min(Int(selection.value), tabs.count - 1))
            tabWidths.withUnsafeBufferPointer { buf in
                platinum_draw_tabs(
                    dl,
                    Int32(baseX),
                    Int32(baseY),
                    Int32((baseX + totalWidth).rounded()),
                    Int32(resolvedBottom.rounded()),
                    Int32(tabs.count),
                    Int32(activeSelected),
                    winActive,
                    false,
                    buf.baseAddress
                )
            }
            let textCol: ImU32 = winActive
                ? ImGui.GetColorU32(ImGuiCol(ImGuiCol_Text.rawValue), 1.0)
                : ImGui.GetColorU32(ImGuiCol(ImGuiCol_TextDisabled.rawValue), 1.0)
            var labelX = baseX + tabHInset
            for i in 0..<tabs.count {
                let tw = Float(tabWidths[i])
                let label = tabs[i]
                let sz = ImGui.CalcTextSize(label, nil, false, -1)
                let tx = (labelX + (tw - sz.x) * 0.5).rounded()
                let ty = (baseY + 3.0 + (tabHeaderHeight - 3.0 - sz.y) * 0.5).rounded()
                label.withCString { cStr in
                    dl.pointee.AddText(ImVec2(tx, ty), textCol, cStr, nil)
                }
                labelX += tw
            }
            splitter.Merge(dl)
        }

        ImGui.PopID()

        // Advance cursor below the tab pane
        ImGui.SetCursorScreenPos(ImVec2(startScreen.x, resolvedBottom + 2))
        ImGui.Dummy(ImVec2(totalWidth, 0))
    }
}
