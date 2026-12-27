// Re-export CImGui so consumers only need to import SwiftImGui
@_exported import CImGui

extension ImGui {
    /// Enqueues an action to run at the start of the next frame, before `NewFrame()`.
    /// Use this for structural mutations (removing/adding collection elements) inside
    /// button callbacks to avoid mutating state mid-render.
    @MainActor
    public static func deferAction(_ action: @escaping () -> Void) {
        DeferredActionQueue.shared.enqueue(action)
    }
}
