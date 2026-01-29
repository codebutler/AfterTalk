/// Property wrapper that provides mutable state storage and a projected `Binding`.
@propertyWrapper
public class State<T> {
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
