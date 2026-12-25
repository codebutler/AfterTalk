/// Protocol that all immediate-mode UI components conform to.
/// Components are rendered each frame on the main actor.
@MainActor
public protocol UIComponent {
    func render()
}

/// A composable screen or dialog built with `@UIBuilder`.
///
/// Implement `body` using `@UIBuilder`. State lives on `@MainActor` model
/// classes (not value-type `Screen` structs) and is passed in directly or via `Binding`.
@MainActor
public protocol Screen {
    @UIBuilder var body: Void { get }
}

extension Screen {
    public func render() {
        body
    }
}
