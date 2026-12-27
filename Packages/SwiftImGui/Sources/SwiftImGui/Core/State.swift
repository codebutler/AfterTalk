/// Property wrapper that provides mutable state storage and projects a `Binding<T>`.
///
/// **Important:** Use `@State` only on reference-type model classes (e.g., `AppState`,
/// `BrowserSession`). Because `SwiftImGui` is immediate-mode and recreates `Screen`
/// value structs every frame, placing `@State` on a `struct` would reset on every frame.
@propertyWrapper
public final class State<T> {
    private var storage: T

    public init(wrappedValue: T) {
        self.storage = wrappedValue
    }

    public var wrappedValue: T {
        get { storage }
        set { storage = newValue }
    }

    public var projectedValue: Binding<T> {
        Binding(
            get: { self.storage },
            set: { self.storage = $0 }
        )
    }
}
