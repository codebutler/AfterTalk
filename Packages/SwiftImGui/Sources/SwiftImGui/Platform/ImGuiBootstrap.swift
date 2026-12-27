import Foundation
import CImGui

/// Shared, platform-independent Dear ImGui context & Classic Mac OS 9 Platinum setup.
///
/// Called by both macOS (Metal/Cocoa) and Linux (OpenGL 3.3/SDL3) application drivers
/// as well as headless `SwiftImGuiTests` so styling, colors, and flags never drift
/// between platforms.
@MainActor
public enum ImGuiBootstrap {
    /// Creates a Dear ImGui context (optionally sharing a font atlas) and applies
    /// standard SwiftImGui + Platinum defaults.
    @discardableResult
    public static func configureContext(
        dpiScale: Float,
        showsMainWindow: Bool = true,
        sharedFontAtlas: UnsafeMutablePointer<ImFontAtlas>? = nil,
        nativeWindowMode: Bool = false,
        iniFilename: UnsafePointer<CChar>? = nil
    ) -> OpaquePointer? {
        let ctx = CImGui_CreateContextWithAtlas(sharedFontAtlas)
        if let ctx {
            ImGui.SetCurrentContext(ctx)
        }
        let io = ImGui.GetIO()
        io.pointee.ConfigFlags |= Int32(ImGuiConfigFlags_NavEnableKeyboard.rawValue)
        io.pointee.ConfigWindowsMoveFromTitleBarOnly = true
        io.pointee.IniFilename = iniFilename
        CImGui_SetNativeWindowMode(nativeWindowMode)

        applyPlatinumStyle(dpiScale: dpiScale)
        if nativeWindowMode {
            // Each OS window tightly wraps one Platinum window at (0, 0)..(w, h) with no inner safe-area inset.
            let style = ImGui.GetStyle()
            style.pointee.DisplayWindowPadding = ImVec2(0, 0)
            style.pointee.DisplaySafeAreaPadding = ImVec2(0, 0)
        }
        if sharedFontAtlas != nil {
            // Preserve the current runtime Platinum color scheme when creating secondary window contexts.
            CImGui_ApplyCurrentPlatinumColorScheme()
        }
        return ctx
    }

    /// Applies Classic Mac OS 9 Platinum geometry, complete base color palette,
    /// and the default Lavender accent color scheme.
    public static func applyPlatinumStyle(dpiScale: Float = 1.0) {
        let style = ImGui.GetStyle()
        style.pointee.FontScaleDpi = 1.0 / max(0.5, dpiScale)

        // Classic Mac OS 9 Platinum appearance (all dimensions in logical points)
        style.pointee.WindowRounding = 0.0
        style.pointee.ChildRounding = 0.0
        style.pointee.FrameRounding = 0.0
        style.pointee.PopupRounding = 0.0
        style.pointee.ScrollbarRounding = 0.0
        style.pointee.GrabRounding = 0.0
        style.pointee.TabRounding = 0.0
        style.pointee.WindowBorderSize = 1.0 // Triggers Platinum WDEF 64 frame rendering
        style.pointee.FrameBorderSize = 1.0  // Triggers Platinum CDEF control rendering
        style.pointee.PopupBorderSize = 1.0
        style.pointee.ChildBorderSize = 1.0
        style.pointee.WindowTitleAlign = ImVec2(0.5, 0.5)
        // Platinum frame: titlebar_inset(2) + FramePadding.x = 4 -> FramePadding.x = 2
        style.pointee.FramePadding = ImVec2(2.0, 3.0)
        style.pointee.WindowPadding = ImVec2(8.0, 6.0)
        style.pointee.ItemSpacing = ImVec2(8.0, 4.0)
        style.pointee.ItemInnerSpacing = ImVec2(4.0, 4.0)
        style.pointee.CellPadding = ImVec2(6.0, 3.0)
        // Mac OS 9 scrollbar interior track is 15pt (matches WDEF 64 grow box: 22 - 7 = 15pt)
        style.pointee.ScrollbarSize = 15.0

        // Default Platinum color scheme: Lavender (only set if not yet customized).
        // CImGui_ApplyCurrentPlatinumColorScheme applies the full Light or Dark Platinum palette.
        if CImGui_GetPlatinumSchemeGeneration() <= 1 {
            PlatinumSetColorScheme(
                0x99, 0x99, 0xCC,
                0xBB, 0xBB, 0xEE,
                0x77, 0x77, 0xAA,
                0x55, 0x55, 0x88,
                0x33, 0x33, 0x66
            )
        } else {
            CImGui_ApplyCurrentPlatinumColorScheme()
        }
    }

    /// Safe count of loaded fonts in the active ImGui font atlas.
    public static var loadedFontCount: Int {
        Int(CImGui_GetFontCount())
    }

    /// Runs shared per-frame housekeeping before `ImGui.NewFrame()`.
    public static func prepareFrame() {
        DeferredActionQueue.shared.flush()
        WindowFocusTracker.shared.beginFrame()
        KeyboardNavState.shared.beginFrame()
    }

    /// Applies optional screenshot environment overrides right before `ImGui.NewFrame()`.
    public static func applyFrameEnvironmentOverrides() {
        if ProcessInfo.processInfo.environment["AFTERTALK_FORCE_INACTIVE"] == "1" {
            ImGui.GetIO().pointee.AppFocused = false
        }
    }
}
