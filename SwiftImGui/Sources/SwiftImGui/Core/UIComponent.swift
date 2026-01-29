/// Protocol that all UI components conform to.
/// Components are rendered each frame in immediate mode.
public protocol UIComponent {
    func render()
}
