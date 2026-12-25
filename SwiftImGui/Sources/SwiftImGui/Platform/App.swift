/// Protocol for the top-level application entry point.
/// Conforming types provide a `body` that describes the application's scene hierarchy.
public protocol App {
    associatedtype Body: Scene
    @MainActor var body: Body { get }
}

/// Protocol for a renderable scene that participates in the main render loop.
@MainActor
public protocol Scene {
    /// Called each frame to render the scene's content.
    func render()
}
