import CImGui

// TODO: Docking APIs require IMGUI_HAS_DOCK which is not available in this imgui build.
// These widgets are stubbed out as no-ops until docking support is enabled.

/// Wraps `ImGui::DockSpace` to create a docking space within a window.
/// Currently a no-op because docking is not enabled in this imgui build.
public struct DockSpace: UIComponent {
    private let id: UInt32
    private var size: ImVec2
    private var flags: Int32

    public init(
        id: UInt32,
        size: ImVec2 = ImVec2(0, 0),
        flags: Int32 = 0
    ) {
        self.id = id
        self.size = size
        self.flags = flags
    }

    public func render() {
        // TODO: Call ImGui.DockSpace(id, size, flags, nil) when docking is available.
    }

    /// Sets the dockspace size.
    public func size(_ size: ImVec2) -> DockSpace {
        var copy = self
        copy.size = size
        return copy
    }

    /// Sets the dockspace flags.
    public func flags(_ flags: Int32) -> DockSpace {
        var copy = self
        copy.flags = flags
        return copy
    }
}

/// Wraps `ImGui::DockSpaceOverViewport` to create a dockspace covering the entire viewport.
/// Currently a no-op because docking is not enabled in this imgui build.
public struct DockSpaceOverViewport: UIComponent {
    public init() {}

    public func render() {
        // TODO: Call ImGui.DockSpaceOverViewport() when docking is available.
    }
}

/// Calls `ImGui::SetNextWindowDockID` to set the dock ID for the next window.
/// Currently a no-op because docking is not enabled in this imgui build.
public struct SetNextWindowDockID: UIComponent {
    private let dockId: UInt32
    private var cond: Int32

    public init(dockId: UInt32, cond: Int32 = 0) {
        self.dockId = dockId
        self.cond = cond
    }

    public func render() {
        // TODO: Call ImGui.SetNextWindowDockID(dockId, cond) when docking is available.
    }

    /// Sets the condition for when the dock ID is applied.
    public func cond(_ cond: Int32) -> SetNextWindowDockID {
        var copy = self
        copy.cond = cond
        return copy
    }
}
