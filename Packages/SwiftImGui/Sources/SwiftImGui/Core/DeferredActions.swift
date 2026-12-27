/// A frame-level queue for structural mutations that must not occur mid-render.
///
/// Actions enqueued during `render()` are flushed at the start of the next frame,
/// before `ImGui.NewFrame()`, preventing index-out-of-bounds crashes when
/// iterating collections with `ForEachIndex`.
@MainActor
public final class DeferredActionQueue {
    public static let shared = DeferredActionQueue()

    private var actions: [() -> Void] = []

    public func enqueue(_ action: @escaping () -> Void) {
        actions.append(action)
    }

    public func flush() {
        let pending = actions
        actions.removeAll()
        for action in pending { action() }
    }
}
