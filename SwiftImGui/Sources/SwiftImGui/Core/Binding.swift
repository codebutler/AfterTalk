/// A two-way connection to a mutable value, enabling read and write access.
@dynamicMemberLookup
public struct Binding<T> {
    private let get: () -> T
    private let set: (T) -> Void

    public init(get: @escaping () -> T, set: @escaping (T) -> Void) {
        self.get = get
        self.set = set
    }

    /// Creates a constant binding that never changes.
    public static func constant(_ value: T) -> Binding<T> {
        Binding(get: { value }, set: { _ in })
    }

    public var value: T {
        get { get() }
        nonmutating set { set(newValue) }
    }

    /// Projects a binding to a member of the wrapped value.
    public subscript<U>(dynamicMember keyPath: WritableKeyPath<T, U>) -> Binding<U> {
        Binding<U>(
            get: { self.value[keyPath: keyPath] },
            set: { self.value[keyPath: keyPath] = $0 }
        )
    }

    /// Provides pointer access for ImGui interop functions that take `UnsafeMutablePointer`.
    public func withUnsafeMutablePointer<R>(_ body: (UnsafeMutablePointer<T>) -> R) -> R {
        var value = self.value
        defer { self.value = value }
        return body(&value)
    }
}
