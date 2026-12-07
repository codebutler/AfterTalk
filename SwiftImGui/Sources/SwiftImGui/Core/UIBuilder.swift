import CImGui

/// Internal layout context stack for `HStack` automatic `SameLine` insertion.
internal enum LayoutStack {
    struct HStackFrame {
        let spacing: Float
        var itemCount: Int = 0
    }

    // Main-thread-only ImGui render stack: nil entry suspends parent HStack (e.g. inside VStack/Child).
    nonisolated(unsafe) private static var frames: [HStackFrame?] = []

    static func pushHStack(spacing: Float) {
        frames.append(HStackFrame(spacing: spacing))
    }

    static func pushVerticalScope() {
        frames.append(nil)
    }

    static func pop() {
        if !frames.isEmpty {
            frames.removeLast()
        }
    }

    static func beforeRenderComponent() {
        guard !frames.isEmpty, var top = frames[frames.count - 1] else { return }
        if top.itemCount > 0 {
            ImGui.SameLine(0, top.spacing)
        }
        top.itemCount += 1
        frames[frames.count - 1] = top
    }
}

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
        LayoutStack.beforeRenderComponent()
        component.render()
    }

    @MainActor
    public static func buildExpression<S: Screen>(_ screen: S) -> Void {
        LayoutStack.beforeRenderComponent()
        screen.render()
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
