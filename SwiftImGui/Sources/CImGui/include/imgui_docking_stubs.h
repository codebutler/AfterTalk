// imgui_docking_stubs.h
// Provides docking and multi-viewport API declarations for Swift interop.
//
// Dear ImGui 1.91.8 in this repo does not include the docking/viewport APIs
// (they are behind IMGUI_HAS_DOCK which is not defined in the vanilla master branch).
// This header adds the missing enum values and inline stub functions so that
// the Swift layer compiles and runs. When imgui is updated to a version that
// includes docking natively, this header can be removed.

#pragma once

#include "imgui.h"

// ---------------------------------------------------------------------------
// Missing enum values
// ---------------------------------------------------------------------------

// These values match the docking branch of Dear ImGui.
#ifndef ImGuiConfigFlags_DockingEnable
#define ImGuiConfigFlags_DockingEnable  (1 << 7)
#endif

#ifndef ImGuiConfigFlags_ViewportsEnable
#define ImGuiConfigFlags_ViewportsEnable (1 << 10)
#endif

// ImGuiDockNodeFlags is not defined in vanilla imgui.
#ifndef IMGUI_HAS_DOCK
typedef int ImGuiDockNodeFlags;
enum ImGuiDockNodeFlags_ {
    ImGuiDockNodeFlags_None                   = 0,
    ImGuiDockNodeFlags_KeepAliveOnly          = 1 << 0,
    ImGuiDockNodeFlags_NoDockingOverCentralNode = 1 << 2,
    ImGuiDockNodeFlags_PassthruCentralNode    = 1 << 3,
    ImGuiDockNodeFlags_NoDockingSplit         = 1 << 4,
    ImGuiDockNodeFlags_NoResize               = 1 << 5,
    ImGuiDockNodeFlags_AutoHideTabBar         = 1 << 6,
    ImGuiDockNodeFlags_NoUndocking            = 1 << 7,
};
#endif

// ---------------------------------------------------------------------------
// Stub functions (no-ops when docking is unavailable)
// ---------------------------------------------------------------------------

#ifndef IMGUI_HAS_DOCK
namespace ImGui {

    // DockSpace - returns the id passed in (no-op).
    inline ImGuiID DockSpace(ImGuiID id, const ImVec2& size = ImVec2(0, 0),
                             ImGuiDockNodeFlags flags = 0,
                             const void* window_class = nullptr) {
        (void)size; (void)flags; (void)window_class;
        return id;
    }

    // DockSpaceOverViewport - no-op, returns 0.
    inline ImGuiID DockSpaceOverViewport(ImGuiID id = 0,
                                         const ImGuiViewport* viewport = nullptr,
                                         ImGuiDockNodeFlags flags = 0,
                                         const void* window_class = nullptr) {
        (void)id; (void)viewport; (void)flags; (void)window_class;
        return 0;
    }

    // SetNextWindowDockID - no-op.
    inline void SetNextWindowDockID(ImGuiID dock_id, ImGuiCond cond = 0) {
        (void)dock_id; (void)cond;
    }

    // SetNextWindowViewport - no-op.
    inline void SetNextWindowViewport(ImGuiID viewport_id) {
        (void)viewport_id;
    }

    // UpdatePlatformWindows - no-op.
    inline void UpdatePlatformWindows() {}

    // RenderPlatformWindowsDefault - no-op.
    inline void RenderPlatformWindowsDefault(void* platform_render_arg = nullptr,
                                             void* renderer_render_arg = nullptr) {
        (void)platform_render_arg; (void)renderer_render_arg;
    }

} // namespace ImGui
#endif // !IMGUI_HAS_DOCK
