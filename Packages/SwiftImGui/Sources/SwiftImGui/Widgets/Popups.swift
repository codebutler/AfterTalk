import CImGui

/// Wraps `BeginPopup`/`EndPopup` to create a popup that can be opened with `OpenPopup`.
/// In native multi-window mode, popups render in a dedicated child OS popup window
/// (`NSWindow` on macOS, `SDL_CreatePopupWindow` / `xdg_popup` on Linux) so they can
/// overflow cleanly beyond their parent window's bounds.
public struct Popup: UIComponent {
    private let strId: String
    private var flags: Int32
    private var anchor: ImVec2?
    private var pivot: ImVec2
    private var padding: ImVec2?
    private let content: () -> Void

    /// - Parameter padding: Space between the popup's border and its content. Popups with text and
    ///   buttons need one; the default suits menus, whose rows reach the border. Set it here rather
    ///   than with `.styleVar`, which popups ignore.
    public init(
        _ strId: String,
        flags: Int32 = 0,
        anchor: ImVec2? = nil,
        pivot: ImVec2 = ImVec2(0, 0),
        padding: ImVec2? = nil,
        @UIBuilder content: @escaping () -> Void
    ) {
        self.strId = strId
        self.flags = flags
        self.anchor = anchor
        self.pivot = pivot
        self.padding = padding
        self.content = content
    }

    public func render() {
        if NativeWindowManager.shared.isEnabled && NativeWindowManager.shared.currentRenderingWindowKey != nil {
            if NativeWindowManager.shared.isPopupOpen(id: strId) {
                if let anchor {
                    NativeWindowManager.shared.updatePopupAnchorIfNeeded(id: strId, anchor: anchor)
                }
                NativeWindowManager.shared.enqueueMenuPopup(id: strId, anchor: anchor, padding: padding, content: content)
            }
            return
        }
        if let anchor {
            ImGui.SetNextWindowPos(anchor, Int32(ImGuiCond_Always.rawValue), pivot)
        }
        if let padding {
            CImGui_SetNextPopupPadding(padding)
        }
        if ImGui.BeginPopup(strId, flags) {
            content()
            ImGui.EndPopup()
        }
    }

    /// Sets the window flags.
    public func flags(_ flags: Int32) -> Popup {
        var copy = self
        copy.flags = flags
        return copy
    }
}

/// Wraps `BeginPopupModal`/`EndPopupModal` to create a modal popup dialog.
/// In native multi-window mode, renders as a native transient/modal child OS window
/// (`SDL_SetWindowParent` + `SDL_SetWindowModal` on Linux, centered dialog `NSWindow` on macOS).
///
/// Applies standard Classic Mac OS 8/9 Platinum dialog interior padding (`12pt` on all sides)
/// automatically in both single-context and native multi-window modes unless overridden via
/// `.dialogPadding(...)` or `.styleVar(ImGuiStyleVar_WindowPadding, ...)`.
public struct PopupModal: UIComponent {
    private let name: String
    private var open: Binding<Bool>?
    private var flags: Int32
    private var nextSize: (size: ImVec2, cond: ImGuiCond)?
    private var nextPos: (pos: ImVec2, cond: ImGuiCond, pivot: ImVec2)?
    private var nextSizeConstraints: (min: ImVec2, max: ImVec2)?
    private var nextContentSize: ImVec2?
    private var windowPadding: ImVec2 = DialogButtonBar.dialogWindowPadding
    private var styleOverrides: [WindowStyleOverride] = []
    private var dismissOnEscape: Bool
    private var onDismiss: (() -> Void)?
    private let content: () -> Void

    public init(
        _ name: String,
        open: Binding<Bool>? = nil,
        size: ImVec2? = nil,
        sizeCondition: WindowCondition = .always,
        position: ImVec2? = nil,
        positionCondition: WindowCondition = .appearing,
        pivot: ImVec2 = ImVec2(0, 0),
        minSize: ImVec2? = nil,
        maxSize: ImVec2? = nil,
        contentSize: ImVec2? = nil,
        flags: Int32 = 0,
        dismissOnEscape: Bool = true,
        onDismiss: (() -> Void)? = nil,
        @UIBuilder content: @escaping () -> Void
    ) {
        self.name = name
        self.open = open
        self.flags = flags
        self.dismissOnEscape = dismissOnEscape
        self.onDismiss = onDismiss
        if let size { self.nextSize = (size, sizeCondition.rawValue) }
        if let position { self.nextPos = (position, positionCondition.rawValue, pivot) }
        if let minSize, let maxSize { self.nextSizeConstraints = (minSize, maxSize) }
        self.nextContentSize = contentSize
        self.content = content
    }

    public func render() {
        let effectiveOverrides: [WindowStyleOverride] = [
            .vec2Var(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), windowPadding),
        ] + styleOverrides

        let wrappedContent: () -> Void = { [dismissOnEscape, onDismiss, open, content] in
            if dismissOnEscape
                && ImGui.IsWindowFocused(ImGuiFocusedFlags(ImGuiFocusedFlags_RootAndChildWindows.rawValue))
                && CImGui_IsCancelKeyPressed() {
                let nestedPopupOpen: Bool = {
                    if NativeWindowManager.shared.isEnabled {
                        return NativeWindowManager.shared.hasOpenMenuOrComboPopup
                    }
                    return false
                }()
                if !nestedPopupOpen {
                    onDismiss?()
                    open?.setIfChanged(false)
                    MainActor.assumeIsolated {
                        CloseCurrentPopup.now()
                    }
                }
            }
            content()
        }

        if NativeWindowManager.shared.isEnabled && NativeWindowManager.shared.currentRenderingWindowKey != nil {
            if NativeWindowManager.shared.isModalOpen(name: name) {
                let modalOpenBinding: Binding<Bool>? = {
                    if let open {
                        return Binding<Bool>(
                            get: { open.value },
                            set: { newValue in
                                open.setIfChanged(newValue)
                                if !newValue {
                                    onDismiss?()
                                }
                            }
                        )
                    }
                    guard dismissOnEscape else { return nil }
                    return Binding<Bool>(
                        get: { true },
                        set: { newValue in
                            if !newValue {
                                onDismiss?()
                            }
                        }
                    )
                }()
                NativeWindowManager.shared.enqueueModal(
                    name: name,
                    open: modalOpenBinding,
                    size: nextSize?.size,
                    sizeCond: nextSize?.cond ?? Int32(ImGuiCond_Always.rawValue),
                    constraints: nextSizeConstraints,
                    contentSize: nextContentSize,
                    styleOverrides: effectiveOverrides,
                    flags: flags,
                    content: wrappedContent
                )
            }
            return
        }

        for ov in effectiveOverrides {
            ov.push()
        }

        if let pos = nextPos {
            ImGui.SetNextWindowPos(pos.pos, pos.cond, pos.pivot)
        }
        if let sz = nextSize {
            ImGui.SetNextWindowSize(sz.size, sz.cond)
        }
        if let constraints = nextSizeConstraints {
            ImGui.SetNextWindowSizeConstraints(constraints.min, constraints.max)
        }
        if let contentSz = nextContentSize {
            ImGui.SetNextWindowContentSize(contentSz)
        }

        let wasPopupOpen = ImGui.IsPopupOpen(name, 0)
        let isOpen: Bool
        if let open {
            var stillOpen = true
            isOpen = open.withUnsafeMutablePointer { openPtr in
                let res = ImGui.BeginPopupModal(name, openPtr, flags)
                stillOpen = openPtr.pointee
                return res
            }
            if wasPopupOpen && !stillOpen {
                onDismiss?()
            }
        } else if dismissOnEscape {
            var modalOpen = true
            isOpen = ImGui.BeginPopupModal(name, &modalOpen, flags)
            if wasPopupOpen && !modalOpen {
                onDismiss?()
            }
        } else {
            isOpen = ImGui.BeginPopupModal(name, nil, flags)
        }
        if isOpen {
            wrappedContent()
            ImGui.EndPopup()
        }

        for ov in effectiveOverrides.reversed() {
            ov.pop()
        }
    }

    /// Sets the window flags.
    public func flags(_ flags: Int32) -> PopupModal {
        var copy = self
        copy.flags = flags
        return copy
    }

    /// Sets the modal's size immediately before `BeginPopupModal`.
    public func size(_ size: ImVec2, condition: WindowCondition = .always) -> PopupModal {
        var copy = self
        copy.nextSize = (size, condition.rawValue)
        return copy
    }

    /// Sets the modal's position immediately before `BeginPopupModal`.
    public func position(
        _ pos: ImVec2,
        condition: WindowCondition = .appearing,
        pivot: ImVec2 = ImVec2(0, 0)
    ) -> PopupModal {
        var copy = self
        copy.nextPos = (pos, condition.rawValue, pivot)
        return copy
    }

    /// Sets min/max resize constraints immediately before `BeginPopupModal`.
    public func sizeConstraints(min: ImVec2, max: ImVec2) -> PopupModal {
        var copy = self
        copy.nextSizeConstraints = (min, max)
        return copy
    }

    /// Sets the modal's content size immediately before `BeginPopupModal`.
    public func contentSize(_ size: ImVec2) -> PopupModal {
        var copy = self
        copy.nextContentSize = size
        return copy
    }

    /// Overrides the modal's interior window padding (defaults to `12pt` on all sides).
    public func dialogPadding(_ padding: ImVec2 = DialogButtonBar.dialogWindowPadding) -> PopupModal {
        var copy = self
        copy.windowPadding = padding
        return copy
    }

    /// Applies a float style var inside this modal's own `ImGuiContext`.
    public func styleVar(_ idx: ImGuiStyleVar, _ value: Float) -> PopupModal {
        var copy = self
        copy.styleOverrides.append(.floatVar(idx, value))
        return copy
    }

    /// Applies an `ImVec2` style var inside this modal's own `ImGuiContext`.
    public func styleVar(_ idx: ImGuiStyleVar, _ value: ImVec2) -> PopupModal {
        var copy = self
        copy.styleOverrides.append(.vec2Var(idx, value))
        return copy
    }

    /// Applies a style color inside this modal's own `ImGuiContext`.
    public func styleColor(_ idx: ImGuiCol, _ color: ImVec4) -> PopupModal {
        var copy = self
        copy.styleOverrides.append(.color(idx, color))
        return copy
    }
}

/// Wraps `BeginPopupContextItem`/`EndPopup` to create a right-click context popup for the last item.
public struct PopupContextItem: UIComponent {
    private var strId: String?
    private var mouseButton: Int32
    private let content: () -> Void

    public init(
        _ strId: String? = nil,
        mouseButton: Int32 = 1,
        @UIBuilder content: @escaping () -> Void
    ) {
        self.strId = strId
        self.mouseButton = mouseButton
        self.content = content
    }

    public func render() {
        let itemID = ImGui.GetItemID()
        let io = ImGui.GetIO()
        let keyboardMenuKey = CImGui_IsNavFocusOnItem(itemID) && !io.pointee.WantTextInput && (
            ImGui.IsKeyPressed(ImGuiKey_Menu, false) ||
            (io.pointee.KeyShift && ImGui.IsKeyPressed(ImGuiKey_F10, false))
        )
        if NativeWindowManager.shared.isEnabled && NativeWindowManager.shared.currentRenderingWindowKey != nil {
            let popupKey = strId ?? "##ctx_item_\(itemID)"
            if ImGui.IsItemHovered(0) && ImGui.IsMouseReleased(mouseButton) {
                NativeWindowManager.shared.openPopup(id: popupKey, anchor: ImGui.GetMousePos())
            } else if keyboardMenuKey {
                let rMin = ImGui.GetItemRectMin()
                let rMax = ImGui.GetItemRectMax()
                NativeWindowManager.shared.openPopup(id: popupKey, anchor: ImVec2(rMin.x + 8, rMax.y))
            }
            if NativeWindowManager.shared.isPopupOpen(id: popupKey) {
                NativeWindowManager.shared.enqueueMenuPopup(id: popupKey, content: content)
            }
            return
        }
        if keyboardMenuKey {
            ImGui.OpenPopup(strId ?? "##ctx_item_kbd_\(itemID)", 0)
        }
        if ImGui.BeginPopupContextItem(strId, mouseButton) {
            content()
            ImGui.EndPopup()
        }
        if strId == nil, ImGui.BeginPopup("##ctx_item_kbd_\(itemID)", 0) {
            content()
            ImGui.EndPopup()
        }
    }

    /// Sets the popup mouse button.
    public func mouseButton(_ button: Int32) -> PopupContextItem {
        var copy = self
        copy.mouseButton = button
        return copy
    }
}

/// Wraps `BeginPopupContextWindow`/`EndPopup` to create a right-click context popup for the window.
public struct PopupContextWindow: UIComponent {
    private var strId: String?
    private var mouseButton: Int32
    private var allowOverItems: Bool
    private let content: () -> Void

    public init(
        _ strId: String? = nil,
        mouseButton: Int32 = 1,
        allowOverItems: Bool = false,
        @UIBuilder content: @escaping () -> Void
    ) {
        self.strId = strId
        self.mouseButton = mouseButton
        self.allowOverItems = allowOverItems
        self.content = content
    }

    public func render() {
        if NativeWindowManager.shared.isEnabled && NativeWindowManager.shared.currentRenderingWindowKey != nil {
            let popupKey = strId ?? "##ctx_window"
            let overItemOK = allowOverItems || !ImGui.IsAnyItemHovered()
            if ImGui.IsWindowHovered(0) && overItemOK && ImGui.IsMouseReleased(mouseButton) {
                NativeWindowManager.shared.openPopup(id: popupKey, anchor: ImGui.GetMousePos())
            }
            if NativeWindowManager.shared.isPopupOpen(id: popupKey) {
                NativeWindowManager.shared.enqueueMenuPopup(id: popupKey, content: content)
            }
            return
        }
        var popupFlags = mouseButton
        if !allowOverItems {
            popupFlags |= Int32(ImGuiPopupFlags_NoOpenOverItems.rawValue)
        }
        if ImGui.BeginPopupContextWindow(strId, popupFlags) {
            content()
            ImGui.EndPopup()
        }
    }

    /// Sets the popup mouse button.
    public func mouseButton(_ button: Int32) -> PopupContextWindow {
        var copy = self
        copy.mouseButton = button
        return copy
    }
}

/// Wraps `BeginPopupContextVoid`/`EndPopup` to create a right-click context popup for empty space.
public struct PopupContextVoid: UIComponent {
    private var strId: String?
    private var mouseButton: Int32
    private let content: () -> Void

    public init(
        _ strId: String? = nil,
        mouseButton: Int32 = 1,
        @UIBuilder content: @escaping () -> Void
    ) {
        self.strId = strId
        self.mouseButton = mouseButton
        self.content = content
    }

    public func render() {
        if ImGui.BeginPopupContextVoid(strId, mouseButton) {
            content()
            ImGui.EndPopup()
        }
    }

    /// Sets the popup mouse button.
    public func mouseButton(_ button: Int32) -> PopupContextVoid {
        var copy = self
        copy.mouseButton = button
        return copy
    }
}

/// Calls `ImGui::OpenPopup` (or opens a native child popup in multi-window mode).
public struct OpenPopup: UIComponent {
    private let strId: String?
    private let id: UInt32?
    private var flags: Int32

    /// Open a popup by string ID.
    public init(_ strId: String, flags: Int32 = 0) {
        self.strId = strId
        self.id = nil
        self.flags = flags
    }

    /// Open a popup by numeric ID.
    public init(id: UInt32, flags: Int32 = 0) {
        self.strId = nil
        self.id = id
        self.flags = flags
    }

    public func render() {
        if NativeWindowManager.shared.isEnabled && NativeWindowManager.shared.currentRenderingWindowKey != nil {
            if let strId {
                NativeWindowManager.shared.openPopup(id: strId, anchor: nil)
            }
            return
        }
        if let strId {
            ImGui.OpenPopup(strId, flags)
        } else if let id {
            ImGui.OpenPopup(id, flags)
        }
    }

    /// Convenience for use inside action closures (non-builder context).
    @MainActor
    public static func now(_ strId: String, flags: Int32 = 0, anchor: ImVec2? = nil) {
        if NativeWindowManager.shared.isEnabled && NativeWindowManager.shared.currentRenderingWindowKey != nil {
            NativeWindowManager.shared.openPopup(id: strId, anchor: anchor ?? ImGui.GetMousePos())
        } else {
            ImGui.OpenPopup(strId, flags)
        }
    }

    /// Sets the popup flags.
    public func flags(_ flags: Int32) -> OpenPopup {
        var copy = self
        copy.flags = flags
        return copy
    }
}

/// Calls `ImGui::OpenPopupOnItemClick` to open a popup when an item is clicked.
public struct OpenPopupOnItemClick: UIComponent {
    private var strId: String?
    private var mouseButton: Int32

    public init(_ strId: String? = nil, mouseButton: Int32 = 1) {
        self.strId = strId
        self.mouseButton = mouseButton
    }

    public func render() {
        if NativeWindowManager.shared.isEnabled && NativeWindowManager.shared.currentRenderingWindowKey != nil {
            if let strId, ImGui.IsItemHovered(0) && ImGui.IsMouseReleased(mouseButton) {
                NativeWindowManager.shared.openPopup(id: strId, anchor: ImGui.GetMousePos())
            }
            return
        }
        ImGui.OpenPopupOnItemClick(strId, mouseButton)
    }

    /// Sets the popup mouse button.
    public func mouseButton(_ button: Int32) -> OpenPopupOnItemClick {
        var copy = self
        copy.mouseButton = button
        return copy
    }
}

/// Calls `ImGui::CloseCurrentPopup` (and dismisses the active native popup/modal overlay in multi-window mode).
public struct CloseCurrentPopup: UIComponent {
    public init() {}

    public func render() {
        Self.now()
    }

    /// Convenience for use inside action closures (non-builder context).
    @MainActor
    public static func now() {
        if NativeWindowManager.shared.isEnabled && NativeWindowManager.shared.currentRenderingOverlayKey != nil {
            NativeWindowManager.shared.closeCurrentOverlay()
        }
        ImGui.CloseCurrentPopup()
    }
}

/// Opens a modal popup when a trigger binding becomes true, then resets the binding.
/// Optionally runs a setup closure (e.g. to reset error state) when triggered.
public struct OpenPopupTrigger: UIComponent {
    private let strId: String
    private let trigger: Binding<Bool>
    private let onTrigger: (() -> Void)?

    public init(_ strId: String, trigger: Binding<Bool>, onTrigger: (() -> Void)? = nil) {
        self.strId = strId
        self.trigger = trigger
        self.onTrigger = onTrigger
    }

    public func render() {
        if trigger.value {
            trigger.value = false
            onTrigger?()
            if NativeWindowManager.shared.isEnabled && NativeWindowManager.shared.currentRenderingWindowKey != nil {
                NativeWindowManager.shared.openModal(name: strId)
            } else {
                ImGui.OpenPopup(strId, 0)
            }
        }
    }
}
