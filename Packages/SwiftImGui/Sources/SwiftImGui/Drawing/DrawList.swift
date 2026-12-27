import CImGui

/// Provides direct access to an ImGui draw list for custom drawing commands.
public struct DrawList: UIComponent {
    /// Which draw list to target.
    public enum Target {
        /// The current window's draw list.
        case window
        /// The background draw list, rendered behind all windows.
        case background
        /// The foreground draw list, rendered in front of all windows.
        case foreground
    }

    let target: Target
    let commands: (UnsafeMutablePointer<ImDrawList>) -> Void

    /// Creates a DrawList component targeting the specified draw list.
    /// - Parameters:
    ///   - target: Which draw list to draw into. Defaults to `.window`.
    ///   - commands: A closure receiving the draw list pointer for issuing draw commands.
    public init(_ target: Target = .window, commands: @escaping (UnsafeMutablePointer<ImDrawList>) -> Void) {
        self.target = target
        self.commands = commands
    }

    public func render() {
        let drawList: UnsafeMutablePointer<ImDrawList>?
        switch target {
        case .window:
            drawList = ImGui.GetWindowDrawList()
        case .background:
            drawList = ImGui.GetBackgroundDrawList()
        case .foreground:
            drawList = ImGui.GetForegroundDrawList()
        }
        if let drawList {
            commands(drawList)
        }
    }
}
