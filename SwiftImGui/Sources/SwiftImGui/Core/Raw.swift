/// Escape hatch for direct ImGui API calls within the declarative DSL.
public struct Raw: UIComponent {
    private let block: () -> Void

    public init(_ block: @escaping () -> Void) {
        self.block = block
    }

    public func render() {
        block()
    }
}
