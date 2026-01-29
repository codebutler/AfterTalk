import CImGui

/// Wraps `ImGui::DockSpace` to create a docking space within a window.
public struct DockSpace: UIComponent {
    private let id: UInt32
    private var size: ImVec2
    private var flags: Int32

    public init(
        id: UInt32,
        size: ImVec2 = ImVec2(x: 0, y: 0),
        flags: Int32 = 0
    ) {
        self.id = id
        self.size = size
        self.flags = flags
    }

    public func render() {
        _ = ImGui.DockSpace(id, size, flags, nil)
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
public struct DockSpaceOverViewport: UIComponent {
    public init() {}

    public func render() {
        _ = ImGui.DockSpaceOverViewport(0, nil, 0, nil)
    }
}

/// Calls `ImGui::SetNextWindowDockID` to set the dock ID for the next window.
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
