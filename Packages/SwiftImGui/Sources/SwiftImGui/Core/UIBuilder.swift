import CImGui

/// Result builder for immediate-mode UI composition.
///
/// Components render immediately via `buildExpression` when the builder
/// closure is evaluated. Container components (`Window`, `Child`, `PopupModal`,
/// `Group`, `Table`, `Menu`) store the closure and invoke it between their
/// paired `Begin`/`End` calls.
///
/// Layout is explicit single-pass Dear ImGui: items stack vertically by default;
/// use `SameLine` (or `FormGrid` / `DialogButtonBar`) for horizontal placement.
@MainActor
@resultBuilder
public struct UIBuilder {
    public static func buildBlock(_ children: Void...) -> Void { }

    public static func buildExpression(_ component: UIComponent) -> Void {
        component.render()
    }

    public static func buildExpression<S: Screen>(_ screen: S) -> Void {
        screen.render()
    }

    public static func buildExpression(_ void: Void) -> Void { }

    public static func buildOptional(_ child: Void?) -> Void { }

    public static func buildEither(first: Void) -> Void { }

    public static func buildEither(second: Void) -> Void { }

    public static func buildArray(_ children: [Void]) -> Void { }

    public static func buildLimitedAvailability(_ child: Void) -> Void { }

    /// Render components inside a builder scope from imperative code.
    public static func render(@UIBuilder content: () -> Void) {
        content()
    }
}
