import CImGui

/// Wraps `ImGui::DockSpace` to create a docking space within a window.
/// When docking is enabled in imgui, this creates an actual dockable region.
/// With the stub backend, this is a no-op that returns the given ID.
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
        ImGui.DockSpace(id, size, flags, nil)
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
/// When docking is enabled in imgui, this creates a full-viewport dockable region.
/// With the stub backend, this is a no-op.
public struct DockSpaceOverViewport: UIComponent {
    private var flags: Int32

    public init(flags: Int32 = 0) {
        self.flags = flags
    }

    public func render() {
        ImGui.DockSpaceOverViewport(0, nil, flags, nil)
    }

    /// Sets the dockspace flags.
    public func flags(_ flags: Int32) -> DockSpaceOverViewport {
        var copy = self
        copy.flags = flags
        return copy
    }
}

/// Calls `ImGui::SetNextWindowDockID` to set the dock ID for the next window.
/// When docking is enabled in imgui, this assigns the next window to a dock node.
/// With the stub backend, this is a no-op.
public struct SetNextWindowDockID: UIComponent {
    private let dockId: UInt32
    private var cond: Int32

    public init(dockId: UInt32, cond: Int32 = 0) {
        self.dockId = dockId
        self.cond = cond
    }

    public func render() {
        ImGui.SetNextWindowDockID(dockId, cond)
    }

    /// Sets the condition for when the dock ID is applied.
    public func cond(_ cond: Int32) -> SetNextWindowDockID {
        var copy = self
        copy.cond = cond
        return copy
    }
}
