# Vendored Dear ImGui Upstream Tracking

- **Repository:** `https://github.com/ocornut/imgui`
- **Branch:** `docking`
- **Current Version:** `v1.93.1-docking` (`144727fad6ded3055d388dadc4072c9c25ee1891`)

## Our Custom Files (Not From Upstream)
- `include/CImGui.h` — Swift C++ interop helpers & cross-platform texture/clipboard/shortcut wrappers
- `include/platinum_hooks.h` — Shared WDEF 64 & widget hook interface called from `imgui.cpp` / `imgui_widgets.cpp`
- `include/platinum_cdef.h` — Classic Mac OS 9 Platinum CDEF renderer declarations
- `platinum_wdef.cpp` — Extracted WDEF 64 outer frame, grow box, and Platinum global theme state
- `platinum_widgets.cpp` — Extracted Platinum widget & titlebar glyph hooks called from `imgui_widgets.cpp`
- `platinum_cdef.cpp` — Classic Mac OS 9 Platinum CDEF widget renderers
- `platinum_quickdraw.cpp` — QuickDraw-style pixel primitives for Platinum CDEFs
- `backends/imgui_impl_metal_bridge.mm` — Objective-C++ bridge for Metal + Cocoa (macOS)
- `backends/imgui_impl_opengl3_bridge.cpp` — C++ bridge for OpenGL 3.3 textures & libpng (Linux)

## Patched Upstream Files
Only these 5 upstream files carry local patches:
1. `imgui/imgui.h` — `ImGuiIO::AppFocused` field (1 line)
2. `imgui/imgui.cpp` — `PLATINUM_HOOK` calls for `PlatinumRenderWindowOuterBorders`, `PlatinumRenderGrowBoxCorner`, WDEF titlebar chrome, `RenderFrame` edit-text bezel, MDEF popup padding, and `AppFocused` tracking
3. `imgui/imgui_widgets.cpp` — `PLATINUM_STYLE` CDEF hooks for buttons, close/collapse boxes, scrollbars, checkboxes, radios, progress bars, separators, combos, sliders, disclosure triangles, selectables, and menus
4. `imgui/imgui_tables.cpp` — Platinum column header bevels and row/border dimming
5. `backends/imgui_impl_osx.mm` — `SWIFTIMGUI_PATCH` for macOS Finder file-drop callback (`NSDraggingDestination`), `window.hasShadow = YES` on borderless viewports, and scroll-wheel viewport routing

All other vendored files (`imgui_draw.cpp`, `imgui_demo.cpp`, `imgui_internal.h`, `imgui_impl_metal.mm`, `imgui_impl_sdl3.cpp`, `imgui_impl_opengl3.cpp`, etc.) are unmodified upstream files.
