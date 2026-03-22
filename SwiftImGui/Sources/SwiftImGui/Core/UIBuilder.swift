/// Result builder for declarative UI composition.
///
/// Components are rendered immediately via `buildExpression` when the
/// builder closure is evaluated.  Container components store the closure
/// and call it at render time (between Begin/End), so children render
/// in the correct ImGui context.
///
/// This means you never call `.render()` on components inside a builder:
/// ```swift
/// Window("My Window") {
///     Button("OK") { print("clicked") }
///     Text("Hello")
/// }
/// ```
@resultBuilder
public struct UIBuilder {
    public static func buildBlock(_ children: Void...) -> Void { }

    public static func buildExpression(_ component: UIComponent) -> Void {
        component.render()
    }

    public static func buildExpression(_ void: Void) -> Void { }

    public static func buildOptional(_ child: Void?) -> Void { }

    public static func buildEither(first: Void) -> Void { }

    public static func buildEither(second: Void) -> Void { }

    public static func buildArray(_ children: [Void]) -> Void { }

    public static func buildLimitedAvailability(_ child: Void) -> Void { }

    /// Render components inside a builder scope in imperative code.
    /// Eliminates the need for `.render()` calls:
    /// ```swift
    /// UIBuilder.render {
    ///     Button("OK") { ... }
    ///     InputText("##name", text: binding)
    /// }
    /// ```
    public static func render(@UIBuilder content: () -> Void) {
        content()
    }
}
