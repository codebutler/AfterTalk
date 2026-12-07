import CImGui

/// Wraps `BeginPopup`/`EndPopup` to create a popup that can be opened with `OpenPopup`.
public struct Popup: UIComponent {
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
public struct PopupModal: UIComponent {
    private let name: String
    private var open: Binding<Bool>?
    private var flags: Int32
    private let content: () -> Void

    public init(
        _ name: String,
        open: Binding<Bool>? = nil,
        flags: Int32 = 0,
        @UIBuilder content: @escaping () -> Void
    ) {
        self.name = name
        self.open = open
        self.flags = flags
        self.content = content
    }

    public func render() {
        let isOpen: Bool
        if let open {
            isOpen = open.withUnsafeMutablePointer { openPtr in
                ImGui.BeginPopupModal(name, openPtr, flags)
            }
        } else {
            isOpen = ImGui.BeginPopupModal(name, nil, flags)
        }
        if isOpen {
            content()
            ImGui.EndPopup()
        }
    }

    /// Sets the window flags.
    public func flags(_ flags: Int32) -> PopupModal {
        var copy = self
        copy.flags = flags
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
        if ImGui.BeginPopupContextItem(strId, mouseButton) {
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
        if ImGui.BeginPopupContextWindow(strId, mouseButton) {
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

/// Calls `ImGui::OpenPopup` to open a popup by string ID or numeric ID.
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
        if let strId {
            ImGui.OpenPopup(strId, flags)
        } else if let id {
            ImGui.OpenPopup(id, flags)
        }
    }

    /// Convenience for use inside action closures (non-builder context).
    public static func now(_ strId: String, flags: Int32 = 0) {
        ImGui.OpenPopup(strId, flags)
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
        ImGui.OpenPopupOnItemClick(strId, mouseButton)
    }

    /// Sets the popup mouse button.
    public func mouseButton(_ button: Int32) -> OpenPopupOnItemClick {
        var copy = self
        copy.mouseButton = button
        return copy
    }
}

/// Calls `ImGui::CloseCurrentPopup` to close the current open popup.
public struct CloseCurrentPopup: UIComponent {
    public init() {}

    public func render() {
        ImGui.CloseCurrentPopup()
    }

    /// Convenience for use inside action closures (non-builder context).
    public static func now() {
        ImGui.CloseCurrentPopup()
    }
}

/// Opens a popup when a trigger binding becomes true, then resets the binding.
/// Optionally runs a setup closure (e.g. to reset error state) when triggered.
///
/// ```swift
/// OpenPopupTrigger("Delete", trigger: session.$showDeleteDialog) {
///     session.operationError = ""
/// }
/// ```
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
            ImGui.OpenPopup(strId, 0)
            trigger.value = false
            onTrigger?()
        }
    }
}
