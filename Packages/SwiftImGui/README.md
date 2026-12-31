# SwiftImGui

Swift 6.2 declarative immediate-mode UI package built on top of Dear ImGui (`v1.93.1`, via C++17 interoperability), with a Classic Mac OS 8/9 Platinum Appearance Manager renderer and native multi-window OS integration on macOS and Linux.

## Overview

`SwiftImGui` wraps a vendored copy of Dear ImGui (`CImGui`) in `@MainActor` Swift components composed with `@UIBuilder`, and replaces ImGui's default chrome with Mac OS 8/9 Platinum Appearance Manager rendering:

- **Platinum `WDEF 64` window frames** (`platinum_wdef.cpp`): active/inactive striped titlebars, Close, Zoom (`onZoom:`), and WindowShade Collapse boxes, resizable diagonal grow-box corners, and `MDEF 0` popup/menu frames.
- **Platinum `CDEF` controls** (`platinum_cdef.cpp`, `platinum_widgets.cpp`, `platinum_quickdraw.cpp`): Push Button (`CDEF 23`, including 3px default-button ring), Bevel Button (`CDEF 2`), Slider (`CDEF 3`), Disclosure Triangle (`CDEF 4`), Progress Bar (`CDEF 5`), Little Arrows (`CDEF 6`), Chasing Arrows (`CDEF 7`), Tabs & Tab Pane (`CDEF 8`), Separator (`CDEF 9`), Group Box (`CDEF 10`), Image Well (`CDEF 11`), Popup Arrow (`CDEF 12`), Placard (`CDEF 14`), Edit Text Frame (`CDEF 17`), Picture/Icon Frames (`CDEF 19`/`20`), Window Header (`CDEF 21`), List Box Frame (`CDEF 22`), Scrollbar (`CDEF 24`), Popup Button (`CDEF 25`), checkboxes, radio buttons, and beveled list-view column headers.
- **Appearance Manager theming**: `PlatinumSetColorScheme(c0..c4)` accepts any 5-stop color ramp (supporting all 21 classic Mac OS 8/9 Appearance Manager color variations as well as dynamic OS accent ramps), `PlatinumSetDarkMode(bool)` switches between Light and Dark Platinum across all contexts and CDEFs, and `PlatinumRenderNavCursor` / `PlatinumDrawFocusRing` draws 2px Appearance Manager keyboard focus rings.
- **Native multi-window mode**: each top-level `Window` can own its own borderless native OS window and isolated `ImGuiContext` sharing a single `ImFontAtlas`, coordinated by `NativeWindowManager`.

## Platform Backends

### macOS (14+)

- **Windowing (`MacNativeWindowHost`)**: borderless `PlatinumNSWindow` (`NSWindow` subclass) per top-level `Window`, backed by a layer-backed `CAMetalLayer` view (`PlatinumMetalView`). Supports native titlebar dragging, WDEF 64 grow-box resizing, WindowShade collapse, Finder file drag-and-drop (`Application.onDropFile`), and Retina PNG snapshots (`Application.requestSnapshot`).
- **Rendering & input**: Metal (`imgui_impl_metal.mm`, `imgui_impl_metal_bridge.mm`) and Cocoa (`imgui_impl_osx.mm`, patched for per-window multi-context routing and file drops).
- **Menu bar & tray**: one description of the menus (`MenuBarMenu`, `MenuBarItem`, `MenuBarDynamic`, `MenuBarSeparator`), shown as the native macOS menu bar or drawn by `MenuBar` where the host has none; menu bar status item via `SystemTray` (`NSStatusItem`).

### Linux

- **Windowing (`LinuxNativeWindowHost`)**: native Wayland (`xdg_toplevel` / `xdg_popup`) and X11 multi-window host via SDL3 (`CSDL3`), using `SDL_HitTest` (`PlatinumHitTest`) for compositor-native titlebar dragging and grow-box resizing, and `SDL_CreatePopupWindow` for overflowing menus, combos, and tooltips.
- **Rendering & input**: SDL3 (`imgui_impl_sdl3.cpp`) + OpenGL 3.3 Core (`#version 330`, `imgui_impl_opengl3.cpp`, `imgui_impl_opengl3_bridge.cpp`), with automatic fallback to OpenGL ES 3.0 (`#version 300 es`) via `OpenGLContextProfile` for embedded GPUs such as Raspberry Pi 4/5 (Broadcom V3D). Set `AFTERTALK_FORCE_GLES=1` to initialize OpenGL ES 3.0 directly.
- **System tray**: `SystemTray` backed by `SDL_Tray` using the same cross-platform `TrayIcon` and `TrayMenuItem` model as macOS.

## Declarative API

Screens conform to `Screen` and compose `UIComponent` values inside an `@UIBuilder` body. Mutable state lives on `@MainActor` model classes and is passed to widgets via two-way `Binding<T>` values (with `@dynamicMemberLookup` key-path projection and `Equatable` change-guarded writeback).

```swift
import SwiftImGui

@MainActor
final class DemoModel {
    var isOpen = true
    var selectedTab: Int32 = 0
    var host = "macintosh.local"
    var script = "tell application \"Finder\" to get name of startup disk"
    var output = "\"Macintosh HD\""
    var status = "Ready"
}

struct DemoScreen: Screen {
    let model: DemoModel

    var body: Void {
        let open = Binding(get: { model.isOpen }, set: { model.isOpen = $0 })
        let tab = Binding(get: { model.selectedTab }, set: { model.selectedTab = $0 })
        let host = Binding(get: { model.host }, set: { model.host = $0 })
        let script = Binding(get: { model.script }, set: { model.script = $0 })

        Window(
            "Inspector",
            open: open,
            size: ImVec2(480, 340),
            sizeCondition: .firstUseEver,
            onZoom: { model.status = "Zoomed" }
        ) {
            PlatinumTabView("demo_tabs", tabs: ["Connection", "Script"], selection: tab) {
                if model.selectedTab == 0 {
                    PlatinumGroupBox("Server") {
                        Text("Host:")
                        InputText("##host", text: host)
                        Button("Connect") { model.status = "Connecting to \(model.host)..." }
                            .isDefault()
                    }

                    Text("Double-click for details")
                        .styleColor(Int32(ImGuiCol_Text.rawValue), UI.platinumHighlightColor)
                        .onDoubleClicked { model.status = "Details opened" }

                    TapArea("swatch", size: ImVec2(48, 20)) {
                        Canvas(width: 48, height: 20) { dl, rect in
                            CImGui_DrawListAddRectFilled(
                                dl,
                                rect.minX, rect.minY, rect.maxX, rect.maxY,
                                UI.platinumHighlightU32()
                            )
                        }
                    }
                    .onTap { model.status = "Swatch tapped" }
                } else {
                    let avail = UI.usableContentRegionAvail
                    SyntaxHighlightedCodeEditor(
                        "##editor",
                        text: script,
                        size: ImVec2(avail.x, 120)
                    ) { _ in [] }

                    HighlightedTextView(
                        "##output",
                        text: model.output,
                        size: ImVec2(avail.x, 60)
                    ) { _ in [] }
                }
            }
        }
    }
}
```

### Key Building Blocks

- **Core**: `UIComponent`, `Screen`, `UIBuilder`, `Binding`, `State`, `ForEach` / `ForEachValue` / `ForEachIndex`, `DeferredActionQueue` (`ImGui.deferAction`), `KeyboardNavState`, `TypeAheadMatcher`, `WithFont`.
- **Containers**: `Window`, `Child`, `Group`, `PlatinumGroupBox`.
- **Widgets**: `Button`, `SmallButton`, `InvisibleButton`, `Checkbox`, `RadioButton`, `Text`, `TextColored`, `TextWrapped`, `ProgressBar`, `InputText`, `InputTextMultiline`, `SyntaxHighlightedCodeEditor`, `HighlightedTextView`, `TapArea`, `Selectable`, `SelectableList`, `Combo`, `Table`, `TabBar` / `TabItem` / `PlatinumTabView`, `Popup` / `PopupModal`, `DisclosureTriangle`, `StatusBar`, `PlatinumWindowHeaderBackground`, `KeyboardShortcut`.
- **Layout & Drawing**: `FormGrid`, `DialogButtonBar`, `Canvas`, `DrawList`, `SameLine`, `Separator`, `Spacing`.
- **Modifiers**: `.styleColor`, `.styleVar`, `.font`, `.itemWidth`, `.textWrapPos`, `.disabled`, `.id`, `.clipRect`, `.mixedValue`, `.liveEdit`, `.sameLine`, `.indent`, `.group`, `.alignTextToFramePadding`, `.tooltip`, `.contextMenu`, `.onHover`, `.onActive`, `.onClicked`, `.onDoubleClicked`.
- **Queries (`UI.*`)**: mouse/keyboard/focus state (`UI.mousePos`, `UI.isKeyPressed`, `UI.isCancelPressed`, `UI.isWindowActive`, `UI.isWantTextInput`), layout & grow-box-aware geometry (`UI.contentRegionAvail`, `UI.usableContentRegionAvail`, `UI.calcTextSize`), and Light/Dark Platinum theme colors (`UI.isDarkMode`, `UI.platinumHighlightColor`, `UI.platinumFocusRingColor`, `UI.platinumWindowBgColor`, `UI.platinumDocumentBgColor`).

## Architecture & Directory Layout

```text
Packages/SwiftImGui/
├── Package.swift                 # Swift 6.2 manifest (CImGui, CSDL3, SwiftImGui; C++17 interop)
└── Sources/
    ├── CImGui/
    │   ├── UPSTREAM.md           # Vendored Dear ImGui version & minimal patch inventory
    │   ├── imgui/                # Dear ImGui v1.93.1 core sources
    │   ├── backends/             # Metal/OSX (macOS) & SDL3/OpenGL3 (Linux) backends + bridges
    │   ├── include/              # CImGui.h, platinum_hooks.h, platinum_cdef.h, platinum_quickdraw.h, module.modulemap
    │   ├── platinum_wdef.cpp     # WDEF 64 window frame, grow box, and global Platinum theme state
    │   ├── platinum_cdef.cpp     # Classic Mac OS 9 Platinum CDEF control renderers
    │   ├── platinum_widgets.cpp  # Platinum widget & titlebar glyph hooks for imgui_widgets.cpp
    │   └── platinum_quickdraw.cpp# QuickDraw-style pixel primitives rendering to ImDrawList
    ├── CSDL3/                    # Linux pkg-config system library target (sdl3.pc)
    └── SwiftImGui/
        ├── ImGui+Extensions.swift# Re-exports CImGui and ImGui.deferAction
        ├── Core/                 # UIComponent, Screen, UIBuilder, Binding, State, Queries, KeyboardNavigation
        ├── Containers/           # Window, Child, Group, PlatinumGroupBox
        ├── Widgets/              # Buttons, Text, InputText, CodeEditor, Tabs, Tables, Popups, TapArea, Menus, etc.
        ├── Layout/               # FormGrid, DialogButtonBar
        ├── Drawing/              # Canvas, DrawList
        ├── Modifiers/            # StyleModifiers, EventModifiers, LayoutModifiers
        └── Platform/             # App, Application, ImGuiBootstrap, NativeWindowManager,
                                  # MacNativeWindowHost, LinuxNativeWindowHost, OpenGLContextProfile,
                                  # NativeWindowGeometry, NativeMenuController, SystemTray, WindowFocusTracker
```

## Building & Testing

### Requirements

- **Swift 6.2+** (uses C++17 interoperability with `.treatAllWarnings(as: .error)`).
- **macOS 14+**: Metal, MetalKit, AppKit, QuartzCore, and GameController (enabled automatically in the root `Package.swift`).
- **Linux**: SDL3 (`sdl3.pc` via `pkg-config`), OpenGL 3.3 or OpenGL ES 3.0+, and `libpng`. The root `Package.swift` enables the desktop GUI and `SwiftImGuiTests` automatically when `sdl3.pc` is installed, or when `AFTERTALK_ENABLE_LINUX_GUI=1` is set in the environment.

### Running Tests

`SwiftImGuiTests` runs headless without a GPU by creating isolated Dear ImGui contexts via `ImGuiBootstrap.configureContext`. From the repository root:

```bash
swift test --filter SwiftImGuiTests
```

On Linux when `sdl3.pc` is in a non-standard path:

```bash
AFTERTALK_ENABLE_LINUX_GUI=1 swift test --filter SwiftImGuiTests
```

## License & Third-Party Notices

- **SwiftImGui & Platinum renderers**: MIT License (see the repository root [LICENSE](../../LICENSE)).
- **Dear ImGui (`Sources/CImGui/imgui/` and `Sources/CImGui/backends/`)**: Copyright (c) 2014–2026 Omar Cornut, licensed under the MIT License. See [Sources/CImGui/UPSTREAM.md](Sources/CImGui/UPSTREAM.md) for the exact vendored version (`v1.93.1`) and list of local patches.
