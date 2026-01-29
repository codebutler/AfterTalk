import CImGui

/// A scene that renders a collection of UIComponent children as the main application content.
/// Typically used as the body of an `App` conforming type.
public struct ComponentScene: Scene {
    private let content: () -> [UIComponent]

    /// Creates a scene from a UIBuilder closure.
    public init(@UIBuilder content: @escaping () -> [UIComponent]) {
        self.content = content
    }

    public func render() {
        for component in content() {
            component.render()
        }
    }
}

/// A scene that creates a full-viewport dockspace and renders children inside it.
/// Uses ``ImGui.GetMainViewport()`` to cover the entire main viewport with a
/// borderless, immovable host window that contains a ``DockSpace``.
public struct DockSpaceScene: Scene {
    private let content: () -> [UIComponent]

    /// Creates a dockspace scene from a UIBuilder closure.
    public init(@UIBuilder content: @escaping () -> [UIComponent]) {
        self.content = content
    }

    public func render() {
        let viewport = ImGui.GetMainViewport()

        // Position and size the host window to cover the entire main viewport.
        ImGui.SetNextWindowPos(viewport.pointee.WorkPos, 0, ImVec2(0, 0))
        ImGui.SetNextWindowSize(viewport.pointee.WorkSize, 0)
        ImGui.SetNextWindowViewport(viewport.pointee.ID)

        // Style: no rounding or padding for the host window.
        ImGui.PushStyleVar(Int32(ImGuiStyleVar_WindowRounding.rawValue), 0.0)
        ImGui.PushStyleVar(Int32(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(0, 0))

        // Window flags: fullscreen host with no decorations.
        let windowFlags: Int32 =
            Int32(ImGuiWindowFlags_NoTitleBar.rawValue)
            | Int32(ImGuiWindowFlags_NoCollapse.rawValue)
            | Int32(ImGuiWindowFlags_NoResize.rawValue)
            | Int32(ImGuiWindowFlags_NoMove.rawValue)
            | Int32(ImGuiWindowFlags_NoBringToFrontOnFocus.rawValue)
            | Int32(ImGuiWindowFlags_NoNavFocus.rawValue)
            | Int32(ImGuiWindowFlags_NoBackground.rawValue)
            | Int32(ImGuiWindowFlags_MenuBar.rawValue)

        var open = true
        ImGui.Begin("DockSpaceHost", &open, windowFlags)
        ImGui.PopStyleVar(2)

        // Create the dockspace.
        let dockspaceIDStr = "MainDockSpace"
        let dockspaceID = dockspaceIDStr.withCString { cStr -> ImGuiID in
            ImGui.GetID(cStr, cStr + strlen(cStr))
        }
        ImGui.DockSpace(dockspaceID, ImVec2(0, 0), 0, nil)

        // Render child content (windows that will dock into the dockspace).
        for component in content() {
            component.render()
        }

        ImGui.End()
    }
}
