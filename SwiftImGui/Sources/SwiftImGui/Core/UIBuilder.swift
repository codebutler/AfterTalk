/// Result builder for declarative UI composition.
@resultBuilder
public struct UIBuilder {
    public static func buildBlock(_ components: [UIComponent]...) -> [UIComponent] {
        components.flatMap { $0 }
    }

    public static func buildExpression(_ component: UIComponent) -> [UIComponent] {
        [component]
    }

    public static func buildExpression(_ components: [UIComponent]) -> [UIComponent] {
        components
    }

    public static func buildOptional(_ component: [UIComponent]?) -> [UIComponent] {
        component ?? []
    }

    public static func buildEither(first: [UIComponent]) -> [UIComponent] {
        first
    }

    public static func buildEither(second: [UIComponent]) -> [UIComponent] {
        second
    }

    public static func buildArray(_ components: [[UIComponent]]) -> [UIComponent] {
        components.flatMap { $0 }
    }

    public static func buildLimitedAvailability(_ component: [UIComponent]) -> [UIComponent] {
        component
    }
}
