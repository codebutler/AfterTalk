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
        var tabIDs = [ImGuiID](repeating: 0, count: tabs.count)
        var tabRects: [(min: ImVec2, max: ImVec2)] = []
        tabRects.reserveCapacity(tabs.count)
        var focusedTabIndex: Int? = nil

        let currentSel = max(0, min(Int(selection.value), tabs.count - 1))

        for i in 0..<tabs.count {
            let tw = Float(tabWidths[i])
            let tabMin = ImVec2(tabX, baseY)
            let tabMax = ImVec2(tabX + tw, baseY + tabHeaderHeight)
            tabRects.append((tabMin, tabMax))
            ImGui.SetCursorScreenPos(tabMin)
            // Roving tab stop: Tab lands directly on the active tab; Left/Right arrows switch tabs.
            let pushNoTabStop = (i != currentSel)
            if pushNoTabStop {
                CImGui_PushItemFlagNoTabStop()
            }
            if ImGui.InvisibleButton("##ptab_\(i)", ImVec2(tw, tabHeaderHeight), ImGuiButtonFlags(ImGuiButtonFlags_EnableNav.rawValue)) {
                selection.setIfChanged(Int32(i))
                MainActor.assumeIsolated {
                    KeyboardNavState.shared.markEnterConsumed()
                }
            }
            if pushNoTabStop {
                CImGui_PopItemFlagNoTabStop()
            }
            let tid = ImGui.GetItemID()
            tabIDs[i] = tid
            if CImGui_IsNavFocusOnItem(tid) {
                focusedTabIndex = i
            }
            tabX += tw
        }

        // Standard Mac OS 9 tab bar keyboard navigation: Left/Right/Home/End switch tabs directly
        if let focusedIdx = focusedTabIndex, !ImGui.GetIO().pointee.WantTextInput {
            var nextTab: Int? = nil
            if ImGui.IsKeyPressed(ImGuiKey_LeftArrow, false) {
                nextTab = max(0, focusedIdx - 1)
            } else if ImGui.IsKeyPressed(ImGuiKey_RightArrow, false) {
                nextTab = min(tabs.count - 1, focusedIdx + 1)
            } else if ImGui.IsKeyPressed(ImGuiKey_Home, false) {
                nextTab = 0
            } else if ImGui.IsKeyPressed(ImGuiKey_End, false) {
                nextTab = tabs.count - 1
            }
            if let nextTab, nextTab != focusedIdx {
                selection.setIfChanged(Int32(nextTab))
                CImGui_SetNavID(tabIDs[nextTab])
                focusedTabIndex = nextTab
            } else if focusedIdx != currentSel && CImGui_WasLastItemNavJustMovedByArrow() {
                selection.setIfChanged(Int32(focusedIdx))
            }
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
            // Room around the content, or the pane cuts off the ring of a default or focused button.
            let ring: Float = 3
            ImGui.SetCursorScreenPos(ImVec2(contentStartX - ring, contentStartY - ring))
            let childWinFlags = ImGuiWindowFlags(
                ImGuiWindowFlags_NoScrollbar.rawValue |
                ImGuiWindowFlags_NoScrollWithMouse.rawValue
            )
            ImGui.PushStyleColor(Int32(ImGuiCol_ChildBg.rawValue), ImVec4(0, 0, 0, 0))
            ImGui.PushStyleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(ring, ring))
            let isVisible = ImGui.BeginChild(
                "##ptab_body",
                ImVec2(innerWidth + ring * 2, innerHeight + ring * 2),
                ImGuiChildFlags(ImGuiChildFlags_NavFlattened.rawValue | ImGuiChildFlags_AlwaysUseWindowPadding.rawValue),
                childWinFlags
            )
            ImGui.PopStyleVar(1)
            if isVisible {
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

            // Draw authentic 2px Platinum keyboard focus ring cleanly inside the beveled CDEF 8 tab
            if winActive, let focusedIdx = focusedTabIndex, focusedIdx < tabRects.count {
                let rect = tabRects[focusedIdx]
                PlatinumDrawFocusRing(
                    dl,
                    ImVec2(rect.min.x + 6, rect.min.y + 3),
                    ImVec2(rect.max.x - 6, rect.max.y - 2),
                    true
                )
            }
        }

        ImGui.PopID()

        // Advance cursor below the tab pane
        ImGui.SetCursorScreenPos(ImVec2(startScreen.x, resolvedBottom + 2))
        ImGui.Dummy(ImVec2(totalWidth, 0))
    }
}
