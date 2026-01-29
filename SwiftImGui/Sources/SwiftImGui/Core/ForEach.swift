import CImGui

/// Iterates over a binding to an array of `Identifiable` items,
/// providing a binding to each element.
public struct ForEach<T: Identifiable>: UIComponent {
    private let binding: Binding<[T]>
    private let content: (Binding<T>) -> [UIComponent]

    public init(
        _ binding: Binding<[T]>,
        @UIBuilder content: @escaping (Binding<T>) -> [UIComponent]
    ) {
        self.binding = binding
        self.content = content
    }

    public func render() {
        for index in binding.value.indices {
            let item = binding.value[index]
            let itemBinding = Binding<T>(
                get: { self.binding.value[index] },
                set: { self.binding.value[index] = $0 }
            )

            ImGui.PushID(Int32(item.id.hashValue))
            for component in content(itemBinding) {
                component.render()
            }
            ImGui.PopID()
        }
    }
}

/// Iterates over a read-only array of `Identifiable` items.
public struct ForEachValue<T: Identifiable>: UIComponent {
    private let data: [T]
    private let content: (T) -> [UIComponent]

    public init(
        _ data: [T],
        @UIBuilder content: @escaping (T) -> [UIComponent]
    ) {
        self.data = data
        self.content = content
    }

    public func render() {
        for item in data {
            ImGui.PushID(Int32(item.id.hashValue))
            for component in content(item) {
                component.render()
            }
            ImGui.PopID()
        }
    }
}

/// Iterates over a range of integer indices.
public struct ForEachIndex: UIComponent {
    private let range: Range<Int>
    private let content: (Int) -> [UIComponent]

    public init(
        _ range: Range<Int>,
        @UIBuilder content: @escaping (Int) -> [UIComponent]
    ) {
        self.range = range
        self.content = content
    }

    public func render() {
        for index in range {
            ImGui.PushID(Int32(index))
            for component in content(index) {
                component.render()
            }
            ImGui.PopID()
        }
    }
}
