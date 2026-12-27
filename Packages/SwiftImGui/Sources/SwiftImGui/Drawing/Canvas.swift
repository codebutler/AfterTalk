import CImGui

/// Reserves a rectangular layout region and invokes a custom `ImDrawList` drawing closure.
///
/// Use `Canvas` for custom pixel/vector rendering (e.g. Platinum CDEF swatches,
/// custom icons, grid backgrounds) instead of calling raw `ImGui.*` APIs.
public struct Canvas: UIComponent {
    public struct Rect {
        public let origin: ImVec2
        public let size: ImVec2

        public var minX: Float { origin.x }
        public var minY: Float { origin.y }
        public var maxX: Float { origin.x + size.x }
        public var maxY: Float { origin.y + size.y }
    }

    private let size: ImVec2
    private let draw: (UnsafeMutablePointer<ImDrawList>, Rect) -> Void

    public init(
        size: ImVec2,
        draw: @escaping (UnsafeMutablePointer<ImDrawList>, Rect) -> Void
    ) {
        self.size = size
        self.draw = draw
    }

    public init(
        width: Float,
        height: Float,
        draw: @escaping (UnsafeMutablePointer<ImDrawList>, Rect) -> Void
    ) {
        self.size = ImVec2(width, height)
        self.draw = draw
    }

    public func render() {
        let origin = ImGui.GetCursorScreenPos()
        if let dl = ImGui.GetWindowDrawList() {
            draw(dl, Rect(origin: origin, size: size))
        }
        ImGui.Dummy(size)
    }
}
