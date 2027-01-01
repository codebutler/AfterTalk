# Vendored Dear ImGui Upstream Tracking

- **Repository:** `https://github.com/ocornut/imgui`
- **Branch:** `master` (vanilla upstream — no `docking` branch, no `ImGuiConfigFlags_ViewportsEnable`)
- **Current Version:** `v1.93.1` (`1ddd7ee13d12cf2663ca175141e38398fab39711`)

## Our Custom Files (Not From Upstream)
- `include/CImGui.h` — Swift C++ interop helpers & cross-platform texture/clipboard/shortcut/multi-context wrappers
- `include/platinum_hooks.h` — Shared WDEF 64 & widget hook interface called from `imgui.cpp` / `imgui_widgets.cpp`
- `include/platinum_cdef.h` — Classic Mac OS 9 Platinum CDEF renderer declarations
- `platinum_wdef.cpp` — Extracted WDEF 64 outer frame, grow box, and Platinum global theme state
- `platinum_widgets.cpp` — Extracted Platinum widget & titlebar glyph hooks called from `imgui_widgets.cpp`
- `platinum_cdef.cpp` — Classic Mac OS 9 Platinum CDEF widget renderers
- `picture_font.cpp` — Font source for characters that are colored pictures (emoji)
- `platinum_quickdraw.cpp` — QuickDraw-style pixel primitives for Platinum CDEFs
- `backends/imgui_impl_metal_bridge.mm` — Objective-C++ bridge for Metal + Cocoa (macOS)
- `backends/imgui_impl_opengl3_bridge.cpp` — C++ bridge for OpenGL 3.3 textures & libpng (Linux)

## Patched Upstream Files
Only these 6 upstream files carry local patches:
1. `imgui/imgui.h` — `ImGuiIO::AppFocused` and `ImGuiIO::NativeWindowMode` fields (2 lines)
2. `imgui/imgui.cpp` — `PLATINUM_HOOK` calls for `PlatinumRenderWindowOuterBorders`, `PlatinumRenderGrowBoxCorner`, WDEF 64 titlebar chrome (including `+1.0pt` vertical title centering), `InnerClipRect` reaching the WDEF 64 frame, `RenderFrame` edit-text bezel, MDEF popup padding (and `CImGui_SetNextPopupPadding`), and `AppFocused` / `NativeWindowMode` tracking
3. `imgui/imgui_widgets.cpp` — `PLATINUM_STYLE` CDEF hooks for buttons, close/collapse boxes, scrollbars, checkboxes, radios, progress bars, separators, combos, sliders, disclosure triangles, selectables, and menus
4. `imgui/imgui_tables.cpp` — Platinum column header bevels and row/border dimming
5. `backends/imgui_impl_osx.mm` — `SWIFTIMGUI_PATCH` for per-window multi-context event routing (`NSView` → owning `ImGuiContext*`), Finder file-drop callback (`NSDraggingDestination`), pre-handle chrome event hook, per-window scroll-wheel local mouse positioning, and mouse-leave hover clearing
6. `imgui/imconfig.h` — `IMGUI_USE_WCHAR32`, so that text can hold emoji

All other vendored files (`imgui_draw.cpp`, `imgui_demo.cpp`, `imgui_internal.h`, `imgui_impl_metal.mm`, `imgui_impl_sdl3.cpp`, `imgui_impl_opengl3.cpp`, etc.) are unmodified vanilla upstream files.
