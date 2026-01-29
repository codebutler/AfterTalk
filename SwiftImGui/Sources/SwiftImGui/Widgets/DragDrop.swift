import CImGui

/// Wraps `BeginDragDropSource`/`EndDragDropSource` to create a drag source.
/// Place after an item to make it draggable.
public struct DragDropSource: UIComponent {
    private var flags: Int32
    private let content: [UIComponent]

    public init(
        flags: Int32 = 0,
        @UIBuilder content: () -> [UIComponent]
    ) {
        self.flags = flags
        self.content = content()
    }

    public func render() {
        if ImGui.BeginDragDropSource(flags) {
            for component in content {
                component.render()
            }
            ImGui.EndDragDropSource()
        }
    }

    /// Sets the drag-drop source flags.
    public func flags(_ flags: Int32) -> DragDropSource {
        var copy = self
        copy.flags = flags
        return copy
    }
}

/// Wraps `BeginDragDropTarget`/`EndDragDropTarget` to create a drop target.
/// Place after an item to make it accept drops.
public struct DragDropTarget: UIComponent {
    private let content: [UIComponent]

    public init(@UIBuilder content: () -> [UIComponent]) {
        self.content = content()
    }

    public func render() {
        if ImGui.BeginDragDropTarget() {
            for component in content {
                component.render()
            }
            ImGui.EndDragDropTarget()
        }
    }
}
