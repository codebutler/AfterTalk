/// Protocol that all UI components conform to.
/// Components are rendered each frame in immediate mode.
public protocol UIComponent {
    func render()
}

/// A composable screen or dialog — the SwiftImGui equivalent of SwiftUI's `View`.
///
/// Implement `body` using `@UIBuilder` to declare your UI.  The default
/// `render()` simply calls `body`, which executes the builder closure
/// and renders all components via `buildExpression`.
///
/// ```swift
/// struct MyDialog: Screen {
///     @UIBuilder var body: Void {
///         Button("OK") { print("clicked") }
///             .tooltip("Confirm")
///         Text("Hello")
///     }
/// }
///
/// // Call site:
/// MyDialog().render()
/// ```
@MainActor
public protocol Screen {
    @UIBuilder var body: Void { get }
}

extension Screen {
    public func render() {
        body
    }
}
