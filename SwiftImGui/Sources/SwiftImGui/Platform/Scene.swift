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

/// A scene that renders a single full-screen dockspace window containing children.
/// Useful as the root scene when docking is enabled.
public struct DockSpaceScene: Scene {
    private let content: () -> [UIComponent]

    /// Creates a dockspace scene from a UIBuilder closure.
    public init(@UIBuilder content: @escaping () -> [UIComponent]) {
        self.content = content
    }

    public func render() {
        // Create a full-viewport dockspace
        let viewport = ImGui.GetMainViewport()
        ImGui.SetNextWindowPos(viewport.pointee.WorkPos)
        ImGui.SetNextWindowSize(viewport.pointee.WorkSize)
        ImGui.SetNextWindowViewport(viewport.pointee.ID)

        var flags: ImGuiWindowFlags = ImGuiWindowFlags_NoDocking.rawValue
            | ImGuiWindowFlags_NoTitleBar.rawValue
            | ImGuiWindowFlags_NoCollapse.rawValue
            | ImGuiWindowFlags_NoResize.rawValue
            | ImGuiWindowFlags_NoMove.rawValue
            | ImGuiWindowFlags_NoBringToFrontOnFocus.rawValue
            | ImGuiWindowFlags_NoNavFocus.rawValue
            | ImGuiWindowFlags_NoBackground.rawValue

        ImGui.PushStyleVar(ImGuiStyleVar_WindowRounding, Float(0))
        ImGui.PushStyleVar(ImGuiStyleVar_WindowBorderSize, Float(0))
        ImGui.PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(x: 0, y: 0))

        var open = true
        ImGui.Begin("DockSpaceHost", &open, flags)
        ImGui.PopStyleVar(3)

        let dockspaceId = ImGui.GetID("MainDockSpace")
        ImGui.DockSpace(dockspaceId, ImVec2(x: 0, y: 0), 0, nil)

        ImGui.End()

        // Render child content (windows will dock into the dockspace)
        for component in content() {
            component.render()
        }
    }
}
