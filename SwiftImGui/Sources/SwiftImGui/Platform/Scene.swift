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

/// A scene that renders children directly.
/// When docking is available, this could set up a dockspace; for now it simply
/// renders its body content.
public struct DockSpaceScene: Scene {
    private let content: () -> [UIComponent]

    /// Creates a dockspace scene from a UIBuilder closure.
    public init(@UIBuilder content: @escaping () -> [UIComponent]) {
        self.content = content
    }

    public func render() {
        // TODO: Set up full-viewport dockspace when IMGUI_HAS_DOCK is available.
        // For now, simply render child content directly.
        for component in content() {
            component.render()
        }
    }
}
