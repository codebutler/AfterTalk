#if os(Linux)
import Foundation
import CImGui
import CSDL3

// MARK: - Linux SDL3 Window Handle

@MainActor
final class LinuxNativeWindowHandle: NativeWindowHandle {
    let sdlWindow: OpaquePointer
    let windowID: SDL_WindowID
    var constraints: WindowSizeConstraints
    var isModalWindow: Bool
    var isPaletteWindow: Bool
    var isHovered: Bool = false
    /// The last size change the app asked for, until it can no longer be undone.
    var recentResize: RecentResize?
    /// When the window was last opened, in SDL ticks.
    var lastOpening: UInt64 = 0
    /// Whether the host, and not a text field, asked SDL for the window's typed text.
    var forwardsTypedText = false

    init(
        key: String,
        title: String,
        imguiContext: OpaquePointer,
        sdlWindow: OpaquePointer,
        initialSize: ImVec2,
        constraints: WindowSizeConstraints,
        isPopup: Bool,
        isTooltip: Bool,
        isPalette: Bool,
        isModal: Bool,
        parentKey: String?
    ) {
        self.sdlWindow = sdlWindow
        self.windowID = SDL_GetWindowID(sdlWindow)
        self.constraints = constraints
        self.isModalWindow = isModal
        self.isPaletteWindow = isPalette
        super.init(
            key: key,
            title: title,
            imguiContext: imguiContext,
            initialSize: initialSize,
            isPopup: isPopup,
            isTooltip: isTooltip,
            parentKey: parentKey
        )
    }
}

/// A size change the app asked for, kept for a moment to notice when the compositor undoes it.
struct RecentResize {
    let from: ImVec2
    let to: ImVec2
    /// `SDL_GetTicks()` value after which a return to `from` counts as the user's own resize.
    let deadline: UInt64

    /// Whether a window with this size is back at the size it had before the change.
    func wasUndone(currentSize: ImVec2) -> Bool {
        Self.isSame(currentSize, from) && !Self.isSame(from, to)
    }

    private static func isSame(_ a: ImVec2, _ b: ImVec2) -> Bool {
        abs(a.x - b.x) <= 1 && abs(a.y - b.y) <= 1
    }
}

/// C-callable SDL3 hit-test callback shared by all borderless Platinum windows on Linux (Wayland & X11).
/// Returns:
/// - `SDL_HITTEST_DRAGGABLE` for the Platinum titlebar (excluding close & collapse boxes) -> native Wayland `xdg_toplevel.move()`
/// - `SDL_HITTEST_RESIZE_BOTTOMRIGHT` for the WDEF 64 grow box on resizable windows -> native Wayland `xdg_toplevel.resize()`
/// - `SDL_HITTEST_NORMAL` everywhere else (so ImGui handles close/collapse buttons and widgets)
private let linuxPlatinumHitTestCallback: SDL_HitTest = { _, areaPtr, userData in
    guard let areaPtr, let userData else {
        return SDL_HITTEST_NORMAL
    }
    let area = areaPtr.pointee
    return MainActor.assumeIsolated {
        let handle = Unmanaged<LinuxNativeWindowHandle>.fromOpaque(userData).takeUnretainedValue()
        let region = PlatinumHitTest.classify(
            x: Float(area.x),
            y: Float(area.y),
            metrics: handle.hitTestMetrics
        )
        switch region {
        case .titleBar:
            return SDL_HITTEST_DRAGGABLE
        case .growBox:
            return SDL_HITTEST_RESIZE_BOTTOMRIGHT
        case .closeBox, .zoomBox, .collapseBox, .normal:
            return SDL_HITTEST_NORMAL
        }
    }
}

// MARK: - LinuxNativeWindowHost

/// Native Linux SDL3 + OpenGL 3.3 / OpenGL ES 3.0 multi-window host (Wayland `xdg_toplevel` / `xdg_popup` & X11).
///
/// Each top-level Platinum window owns a borderless `SDL_Window` and its own `ImGuiContext` sharing
/// one `ImFontAtlas` and one `SDL_GLContext`. Overflowing menus, Combo dropdowns, and tooltips are
/// backed by `SDL_CreatePopupWindow` (`xdg_popup` in parent-relative coordinates on Wayland).
@MainActor
final class LinuxNativeWindowHost: NativeWindowHost {
    let bootstrapWindow: OpaquePointer
    let sharedGLContext: SDL_GLContext
    let dpiScale: Float
    let glslVersion: String

    private var handlesByKey: [String: LinuxNativeWindowHandle] = [:]
    private var handlesByWindowID: [SDL_WindowID: LinuxNativeWindowHandle] = [:]
    private var pendingDropURLs: [URL] = []
    private var pendingDropWindowKey: String?
    private var pendingDropPosition: ImVec2?
    private(set) var focusedWindowKey: String?
    private(set) var hoveredWindowID: SDL_WindowID = 0
    /// The window each held mouse button was pressed in.
    private var pressedWindowIDs: [UInt8: SDL_WindowID] = [:]
    private(set) var hasAnyFocusedWindow: Bool = true

    func windowOriginTopLeft(forKey key: String) -> ImVec2? {
        guard let handle = handlesByKey[key] else { return nil }
        var x: Int32 = 0
        var y: Int32 = 0
        if SDL_GetWindowPosition(handle.sdlWindow, &x, &y) {
            return ImVec2(Float(x), Float(y))
        }
        return nil
    }

    func globalPointerLocation() -> ImVec2? {
        var gx: Float = 0
        var gy: Float = 0
        _ = SDL_GetGlobalMouseState(&gx, &gy)
        return ImVec2(gx, gy)
    }

    /// Top-level window keys, most recently focused first. Neither X11 nor Wayland tells a client
    /// how its windows are stacked; window managers raise a window when it gets the focus.
    private var focusOrder: [String] = []

    private func moveToFrontOfFocusOrder(_ key: String) {
        focusOrder.removeAll { $0 == key }
        focusOrder.insert(key, at: 0)
    }

    private static let isWayland = unsafe SDL_GetCurrentVideoDriver().map { unsafe String(cString: $0) } == "wayland"

    /// The one window under the pointer, and where in it.
    private func windowUnderPointer() -> (key: String, location: ImVec2)? {
        func location(_ x: Float, _ y: Float, in handle: LinuxNativeWindowHandle) -> ImVec2? {
            guard handle.isVisible, x >= 0, y >= 0, x <= handle.currentSize.x, y <= handle.currentSize.y else { return nil }
            return ImVec2(x, y)
        }
        let entered = SDL_GetMouseFocus().flatMap { handlesByWindowID[SDL_GetWindowID($0)] }

        if Self.isWayland {
            // While a button is held, the window it was pressed in keeps receiving the pointer, also
            // outside its edges. Wayland never tells a client where its windows are, so which window
            // is there stays unknown until the button is released.
            var lx: Float = 0
            var ly: Float = 0
            _ = SDL_GetMouseState(&lx, &ly)
            return entered.flatMap { handle in location(lx, ly, in: handle).map { (handle.key, $0) } }
        }

        // X11 has screen coordinates. SDL's idea of the entered window settles which of several
        // overlapping windows is in front, but right after a drag it can still be the window where
        // the drag began. The coordinates show that, and the most recently focused window is taken.
        var gx: Float = 0
        var gy: Float = 0
        _ = SDL_GetGlobalMouseState(&gx, &gy)
        for handle in [entered].compactMap(\.self) + focusOrder.compactMap({ handlesByKey[$0] }) {
            var wx: Int32 = 0
            var wy: Int32 = 0
            guard SDL_GetWindowPosition(handle.sdlWindow, &wx, &wy) else { continue }
            if let point = location(gx - Float(wx), gy - Float(wy), in: handle) { return (handle.key, point) }
        }
        return nil
    }

    func pointerLocation(inWindowKey key: String) -> ImVec2? {
        guard let under = windowUnderPointer(), under.key == key else { return nil }
        return under.location
    }

    var isAppActive: Bool {
        hasAnyFocusedWindow
    }

    init(
        bootstrapWindow: OpaquePointer,
        sharedGLContext: SDL_GLContext,
        dpiScale: Float,
        glslVersion: String = OpenGLContextProfile.desktopGL33.glslVersion
    ) {
        self.bootstrapWindow = bootstrapWindow
        self.sharedGLContext = sharedGLContext
        self.dpiScale = dpiScale
        self.glslVersion = glslVersion
    }

    /// Routes an SDL3 event to the owning window's `ImGuiContext` and updates focus/resize/close/popup state.
    /// Returns `true` if the application should quit.
    func processEvent(_ event: inout SDL_Event) -> Bool {
        if isStoppedByModal(event) || runMenuItem(for: event) { return false }

        switch event.type {
        case SDL_EVENT_QUIT.rawValue:
            return true

        case SDL_EVENT_WINDOW_CLOSE_REQUESTED.rawValue:
            let wid = event.window.windowID
            if let handle = handlesByWindowID[wid] {
                handle.pendingOSClose = true
            }
            return false

        case SDL_EVENT_WINDOW_FOCUS_GAINED.rawValue:
            let wid = event.window.windowID
            if let handle = handlesByWindowID[wid] {
                focusedWindowKey = handle.key
                if !handle.isPopup { moveToFrontOfFocusOrder(handle.key) }
                if !hasAnyFocusedWindow { NativeWindowManager.shared.onAppActivated?() }
                hasAnyFocusedWindow = true
                // Dismiss menu/combo popups if focus moved to a different non-popup window.
                if NativeWindowManager.shared.hasOpenMenuOrComboPopup,
                   !NativeWindowManager.shared.isMenuOrComboPopup(windowKey: handle.key) {
                    NativeWindowManager.shared.dismissAllPopups(recordForToggleSuppression: true)
                }
                NativeWindowManager.shared.focusModal(blocking: handle.key)
            }

        case SDL_EVENT_WINDOW_FOCUS_LOST.rawValue:
            let wid = event.window.windowID
            if let handle = handlesByWindowID[wid], focusedWindowKey == handle.key {
                focusedWindowKey = nil
            }
            // Refresh app-wide focus by checking whether any managed window still holds keyboard focus.
            if let kbFocus = SDL_GetKeyboardFocus() {
                let focusID = SDL_GetWindowID(kbFocus)
                if let focusedHandle = handlesByWindowID[focusID] {
                    focusedWindowKey = focusedHandle.key
                    hasAnyFocusedWindow = true
                } else {
                    hasAnyFocusedWindow = false
                }
            } else {
                hasAnyFocusedWindow = false
            }

        case SDL_EVENT_WINDOW_RESIZED.rawValue:
            let wid = event.window.windowID
            if let handle = handlesByWindowID[wid] {
                let w = max(1, event.window.data1)
                let h = max(1, event.window.data2)
                handle.currentSize = ImVec2(Float(w), Float(h))
            }

        case SDL_EVENT_WINDOW_MOUSE_ENTER.rawValue:
            let wid = event.window.windowID
            hoveredWindowID = wid
            if let handle = handlesByWindowID[wid] {
                handle.isHovered = true
            }

        case SDL_EVENT_WINDOW_MOUSE_LEAVE.rawValue:
            let wid = event.window.windowID
            if hoveredWindowID == wid {
                hoveredWindowID = 0
            }
            if let handle = handlesByWindowID[wid] {
                handle.isHovered = false
            }

        case SDL_EVENT_MOUSE_BUTTON_UP.rawValue:
            // X11 reports the release to the window under the pointer. The window where the drag
            // began has to see it: otherwise its drag goes on and is dropped at some later click.
            if let pressed = pressedWindowIDs.removeValue(forKey: event.button.button), handlesByWindowID[pressed] != nil {
                event.button.windowID = pressed
            }

        case SDL_EVENT_MOUSE_BUTTON_DOWN.rawValue:
            let wid = event.button.windowID
            pressedWindowIDs[event.button.button] = wid
            if let handle = handlesByWindowID[wid] {
                if NativeWindowManager.shared.hasOpenMenuOrComboPopup,
                   !NativeWindowManager.shared.isMenuOrComboPopup(windowKey: handle.key) {
                    NativeWindowManager.shared.dismissAllPopups(recordForToggleSuppression: true)
                }
                // Double-click in the Platinum titlebar toggles WindowShade collapse.
                if event.button.button == UInt8(SDL_BUTTON_LEFT),
                   event.button.clicks == 2,
                   !handle.isPopup,
                   handle.hitTestMetrics.hasCollapseButton {
                    let region = PlatinumHitTest.classify(
                        x: event.button.x,
                        y: event.button.y,
                        metrics: handle.hitTestMetrics
                    )
                    if region == .titleBar {
                        handle.pendingCollapseToggle = true
                        return false
                    }
                }
            }

        case SDL_EVENT_DROP_BEGIN.rawValue:
            pendingDropURLs.removeAll()
            let dropWinKey = handlesByWindowID[event.drop.windowID]?.key
            pendingDropWindowKey = dropWinKey
            pendingDropPosition = ImVec2(event.drop.x, event.drop.y)
            Application.externalFileDragState = ExternalFileDragState(
                isActive: true,
                windowKey: dropWinKey,
                position: ImVec2(event.drop.x, event.drop.y)
            )

        case SDL_EVENT_DROP_POSITION.rawValue:
            let dropWinKey = handlesByWindowID[event.drop.windowID]?.key ?? pendingDropWindowKey
            let pos = ImVec2(event.drop.x, event.drop.y)
            pendingDropWindowKey = dropWinKey
            pendingDropPosition = pos
            Application.externalFileDragState = ExternalFileDragState(
                isActive: true,
                windowKey: dropWinKey,
                position: pos
            )

        case SDL_EVENT_DROP_FILE.rawValue:
            if let dataPtr = event.drop.data {
                let path = String(cString: dataPtr)
                let url = URL(fileURLWithPath: path)
                let dropWinKey = handlesByWindowID[event.drop.windowID]?.key ?? pendingDropWindowKey
                pendingDropWindowKey = dropWinKey
                pendingDropURLs.append(url)
            }

        case SDL_EVENT_DROP_COMPLETE.rawValue:
            let urls = pendingDropURLs
            let dropWinKey = handlesByWindowID[event.drop.windowID]?.key ?? pendingDropWindowKey
            let dropPos = pendingDropPosition
            pendingDropURLs.removeAll()
            pendingDropWindowKey = nil
            pendingDropPosition = nil
            Application.externalFileDragState = .inactive
            if !urls.isEmpty {
                if let onDropFiles = Application.onDropFiles {
                    onDropFiles(ExternalFileDropEvent(urls: urls, windowKey: dropWinKey, position: dropPos))
                } else {
                    for url in urls {
                        Application.onDropFile?(url)
                    }
                }
            }

        default:
            break
        }

        // Dispatch the event to the target window's ImGuiContext (or all contexts for global events).
        // On Wayland, compositors may deliver keyboard events to the parent xdg_toplevel while a child
        // xdg_popup (combo/menu) is open; redirect keyboard/text events to the active child popup so
        // Up/Down/Return/Escape/Cmd+. always control the popup cleanly.
        let targetWindowID = extractWindowID(from: event)
        let isKeyboardEvent = event.type == SDL_EVENT_KEY_DOWN.rawValue
            || event.type == SDL_EVENT_KEY_UP.rawValue
            || event.type == SDL_EVENT_TEXT_INPUT.rawValue
            || event.type == SDL_EVENT_TEXT_EDITING.rawValue
        let prevCtx = ImGui.GetCurrentContext()
        if targetWindowID != 0, let handle = handlesByWindowID[targetWindowID] {
            if isKeyboardEvent,
               !handle.isPopup,
               let popupKey = NativeWindowManager.shared.activePopupKey(forParentKey: handle.key),
               let popupHandle = handlesByKey[popupKey] {
                ImGui.SetCurrentContext(popupHandle.imguiContext)
            } else {
                ImGui.SetCurrentContext(handle.imguiContext)
            }
            _ = ImGui_ImplSDL3_ProcessEvent(&event)
            if event.type == SDL_EVENT_KEY_DOWN.rawValue, !SDL_TextInputActive(handle.sdlWindow),
               let character = TypedCharacter.of(scancode: event.key.scancode.rawValue, modifiers: event.key.mod) {
                ImGui.GetIO().pointee.AddInputCharacter(character)
            }
        } else {
            for (_, handle) in handlesByKey {
                ImGui.SetCurrentContext(handle.imguiContext)
                _ = ImGui_ImplSDL3_ProcessEvent(&event)
            }
        }
        ImGui.SetCurrentContext(prevCtx)
        return false
    }

    /// Whether this is a click, a key or the wheel for a window that waits for its dialog. Not every
    /// compositor keeps them away, so they bring the dialog to the front and go no further.
    private func isStoppedByModal(_ event: SDL_Event) -> Bool {
        switch event.type {
        case SDL_EVENT_MOUSE_BUTTON_DOWN.rawValue, SDL_EVENT_KEY_DOWN.rawValue:
            guard let handle = handlesByWindowID[extractWindowID(from: event)] else { return false }
            return NativeWindowManager.shared.focusModal(blocking: handle.key)
        case SDL_EVENT_MOUSE_WHEEL.rawValue, SDL_EVENT_TEXT_INPUT.rawValue, SDL_EVENT_TEXT_EDITING.rawValue:
            guard let handle = handlesByWindowID[extractWindowID(from: event)] else { return false }
            return NativeWindowManager.shared.isBlockedByModal(windowKey: handle.key)
        default:
            return false
        }
    }

    /// Runs the menu item whose key was pressed together with Ctrl, if it can be used now.
    private func runMenuItem(for event: SDL_Event) -> Bool {
        guard event.type == SDL_EVENT_KEY_DOWN.rawValue, !event.key.repeat,
              !NativeWindowManager.shared.hasOpenMenuOrComboPopup,
              let shortcut = MenuBarShortcut(keycode: event.key.key, modifiers: event.key.mod),
              !Application.forwardsControlKeys() else { return false }
        // Text fields have these keys already.
        if UI.isWantTextInput, ["a", "c", "v", "x", "z"].contains(shortcut) { return false }
        if shortcut == "q" {
            Application.quit()
            return true
        }
        guard let item = MenuBarItem.enabled(for: shortcut, in: Application.menus) else { return false }
        item.action()
        return true
    }

    /// Asks SDL for typed text while the window controls another computer.
    ///
    /// SDL sends text only after `SDL_StartTextInput`, which Dear ImGui calls only for its own text
    /// fields. It also turns on accents from two keys, input methods and the keyboard on a touch
    /// screen, so lists, which find an item by its name, use `TypedCharacter` instead.
    private func updateTypedText(_ linux: LinuxNativeWindowHandle) {
        let wantsText = focusedWindowKey == linux.key && Application.forwardsControlKeys()
        if wantsText {
            // All windows share one input method on Wayland, so stopping the last window later would stop it
            // for this one as well.
            for other in handlesByWindowID.values where other !== linux && other.forwardsTypedText {
                _ = SDL_StopTextInput(other.sdlWindow)
                other.forwardsTypedText = false
            }
            // A text field that loses the focus stops it for the whole window.
            if !SDL_TextInputActive(linux.sdlWindow) { _ = SDL_StartTextInput(linux.sdlWindow) }
        } else if linux.forwardsTypedText, !ImGui.GetIO().pointee.WantTextInput {
            _ = SDL_StopTextInput(linux.sdlWindow)
        }
        linux.forwardsTypedText = wantsText
    }

    private func extractWindowID(from event: SDL_Event) -> SDL_WindowID {
        if CSDL3_IsWindowEvent(event.type) {
            return event.window.windowID
        }
        switch event.type {
        case SDL_EVENT_KEY_DOWN.rawValue, SDL_EVENT_KEY_UP.rawValue:
            return event.key.windowID
        case SDL_EVENT_TEXT_INPUT.rawValue:
            return event.text.windowID
        case SDL_EVENT_TEXT_EDITING.rawValue:
            return event.edit.windowID
        case SDL_EVENT_MOUSE_MOTION.rawValue:
            return event.motion.windowID
        case SDL_EVENT_MOUSE_BUTTON_DOWN.rawValue, SDL_EVENT_MOUSE_BUTTON_UP.rawValue:
            return event.button.windowID
        case SDL_EVENT_MOUSE_WHEEL.rawValue:
            return event.wheel.windowID
        default:
            return 0
        }
    }

    // MARK: - NativeWindowHost Implementation

    func createWindow(
        key: String,
        title: String,
        initialSize: ImVec2,
        initialPosition: ImVec2?,
        constraints: WindowSizeConstraints,
        isPalette: Bool,
        isModal: Bool,
        parentKey: String?,
        sharedFontAtlas: UnsafeMutablePointer<ImFontAtlas>
    ) -> NativeWindowHandle? {
        var flags: SDL_WindowFlags = CSDL3_WINDOW_OPENGL()
            | CSDL3_WINDOW_BORDERLESS()
            | CSDL3_WINDOW_HIDDEN()
            | CSDL3_WINDOW_HIGH_PIXEL_DENSITY()

        if constraints.resizable {
            flags |= CSDL3_WINDOW_RESIZABLE()
        }
        if isPalette {
            flags |= CSDL3_WINDOW_UTILITY()
        }

        let initW = max(1, Int32(initialSize.x.rounded()))
        let initH = max(1, Int32(initialSize.y.rounded()))
        guard let sdlWindow = SDL_CreateWindow(title, initW, initH, flags) else {
            fputs("LinuxNativeWindowHost: SDL_CreateWindow failed for \(title)\n", stderr)
            return nil
        }

        // Apply tiling WM auto-float constraints: fixed-size windows omit SDL_WINDOW_RESIZABLE
        // AND explicitly lock min_size == max_size so Hyprland/Omarchy, Sway, i3, Niri auto-float them.
        applySizeConstraints(sdlWindow, constraints: constraints)

        // Apply parent + modal relationship for transient dialogs (`xdg_toplevel.set_parent` + `xdg-dialog-v1`).
        if isModal, let parentKey, let parentHandle = handlesByKey[parentKey] {
            _ = SDL_SetWindowParent(sdlWindow, parentHandle.sdlWindow)
            _ = SDL_SetWindowModal(sdlWindow, true)
        }

        if let initialPosition {
            _ = SDL_SetWindowPosition(sdlWindow, Int32(initialPosition.x.rounded()), Int32(initialPosition.y.rounded()))
        }

        _ = SDL_GL_MakeCurrent(sdlWindow, sharedGLContext)
        _ = CImGui_InitOpenGLLoaderForSDL3()

        let prevCtx = ImGui.GetCurrentContext()
        guard let ctx = ImGuiBootstrap.configureContext(
            dpiScale: dpiScale,
            showsMainWindow: false,
            sharedFontAtlas: sharedFontAtlas,
            nativeWindowMode: true,
            iniFilename: nil
        ) else {
            ImGui.SetCurrentContext(prevCtx)
            SDL_DestroyWindow(sdlWindow)
            return nil
        }

        _ = ImGui_ImplSDL3_InitForOpenGL(sdlWindow, UnsafeMutableRawPointer(sharedGLContext))
        _ = ImGui_ImplOpenGL3_Init(glslVersion)
        ImGui.SetCurrentContext(prevCtx)

        let handle = LinuxNativeWindowHandle(
            key: key,
            title: title,
            imguiContext: ctx,
            sdlWindow: sdlWindow,
            initialSize: ImVec2(Float(initW), Float(initH)),
            constraints: constraints,
            isPopup: false,
            isTooltip: false,
            isPalette: isPalette,
            isModal: isModal,
            parentKey: parentKey
        )

        // Register native Wayland/X11 hit-test callback for Platinum titlebar drag & grow-box resize.
        _ = SDL_SetWindowHitTest(sdlWindow, linuxPlatinumHitTestCallback, Unmanaged.passUnretained(handle).toOpaque())

        handlesByKey[key] = handle
        handlesByWindowID[handle.windowID] = handle
        moveToFrontOfFocusOrder(key)
        return handle
    }

    /// Where a popup goes, relative to its parent window. Dear ImGui gives the mouse position as
    /// `-FLT_MAX` until the pointer has entered a window, and a menu opened from the keyboard may
    /// be anchored there; such a menu opens in the parent's top left corner.
    static func popupOffset(_ anchor: ImVec2) -> (x: Int32, y: Int32) {
        func coordinate(_ value: Float) -> Int32 {
            abs(value) < 100_000 ? Int32(value.rounded()) : 0
        }
        return (coordinate(anchor.x), coordinate(anchor.y))
    }

    func createPopupWindow(
        key: String,
        parentKey: String,
        relativeAnchor: ImVec2,
        initialSize: ImVec2,
        isTooltip: Bool,
        sharedFontAtlas: UnsafeMutablePointer<ImFontAtlas>
    ) -> NativeWindowHandle? {
        guard let parentHandle = handlesByKey[parentKey] else { return nil }

        let popupTypeFlag = isTooltip ? CSDL3_WINDOW_TOOLTIP() : CSDL3_WINDOW_POPUP_MENU()
        let flags: SDL_WindowFlags = popupTypeFlag
            | CSDL3_WINDOW_OPENGL()
            | CSDL3_WINDOW_HIDDEN()
            | CSDL3_WINDOW_HIGH_PIXEL_DENSITY()

        let initW = max(24, Int32(initialSize.x.rounded()))
        let initH = max(16, Int32(initialSize.y.rounded()))
        let offset = Self.popupOffset(relativeAnchor)

        guard let sdlWindow = SDL_CreatePopupWindow(parentHandle.sdlWindow, offset.x, offset.y, initW, initH, flags) else {
            fputs("LinuxNativeWindowHost: SDL_CreatePopupWindow failed for \(key)\n", stderr)
            return nil
        }

        _ = SDL_GL_MakeCurrent(sdlWindow, sharedGLContext)
        _ = CImGui_InitOpenGLLoaderForSDL3()

        let prevCtx = ImGui.GetCurrentContext()
        guard let ctx = ImGuiBootstrap.configureContext(
            dpiScale: dpiScale,
            showsMainWindow: false,
            sharedFontAtlas: sharedFontAtlas,
            nativeWindowMode: true,
            iniFilename: nil
        ) else {
            ImGui.SetCurrentContext(prevCtx)
            SDL_DestroyWindow(sdlWindow)
            return nil
        }

        _ = ImGui_ImplSDL3_InitForOpenGL(sdlWindow, UnsafeMutableRawPointer(sharedGLContext))
        _ = ImGui_ImplOpenGL3_Init(glslVersion)
        ImGui.SetCurrentContext(prevCtx)

        let constraints = WindowSizeConstraints.compute(
            isResizable: false,
            currentWidth: Float(initW),
            currentHeight: Float(initH)
        )
        let handle = LinuxNativeWindowHandle(
            key: key,
            title: "",
            imguiContext: ctx,
            sdlWindow: sdlWindow,
            initialSize: ImVec2(Float(initW), Float(initH)),
            constraints: constraints,
            isPopup: true,
            isTooltip: isTooltip,
            isPalette: false,
            isModal: false,
            parentKey: parentKey
        )

        handlesByKey[key] = handle
        handlesByWindowID[handle.windowID] = handle
        return handle
    }

    func destroyWindow(_ handle: NativeWindowHandle) {
        guard let linux = handle as? LinuxNativeWindowHandle else { return }

        handlesByKey.removeValue(forKey: linux.key)
        focusOrder.removeAll { $0 == linux.key }
        handlesByWindowID.removeValue(forKey: linux.windowID)
        if focusedWindowKey == linux.key {
            focusedWindowKey = nil
        }
        if hoveredWindowID == linux.windowID {
            hoveredWindowID = 0
        }

        _ = SDL_SetWindowHitTest(linux.sdlWindow, nil, nil)
        _ = SDL_GL_MakeCurrent(linux.sdlWindow, sharedGLContext)

        let prevCtx = ImGui.GetCurrentContext()
        ImGui.SetCurrentContext(linux.imguiContext)
        ImGui_ImplOpenGL3_Shutdown()
        ImGui_ImplSDL3_Shutdown()
        ImGui.DestroyContext(linux.imguiContext)
        if prevCtx != linux.imguiContext {
            ImGui.SetCurrentContext(prevCtx)
        } else {
            ImGui.SetCurrentContext(nil)
        }

        reparentModalChildren(of: linux)
        SDL_DestroyWindow(linux.sdlWindow)
        // Re-bind shared GL context to the hidden bootstrap window and restore SDL3-backed GL
        // function pointers (ImGui_ImplOpenGL3_Shutdown clears imgl3wProcs; reloading via
        // SDL_GL_GetProcAddress keeps OpenGL ES 3.0 dispatch intact for remaining windows).
        _ = SDL_GL_MakeCurrent(bootstrapWindow, sharedGLContext)
        _ = CImGui_InitOpenGLLoaderForSDL3()
        linux.isVisible = false
    }

    /// Hands the dialogs opened from `closing` over to its own parent before it is destroyed.
    ///
    /// `SDL_DestroyWindow` also destroys every child window. A dialog that opens as its parent
    /// closes (Select Volume replacing Connect to Server) would otherwise be left with a dead
    /// `SDL_Window`, and its next frame would abort in Dear ImGui's `NewFrame` sanity checks.
    private func reparentModalChildren(of closing: LinuxNativeWindowHandle) {
        let newParent = SDL_GetWindowParent(closing.sdlWindow)
        for child in handlesByKey.values
        where !child.isPopup && SDL_GetWindowParent(child.sdlWindow) == closing.sdlWindow {
            // SDL refuses to reparent a window while it is modal, and a modal window needs a parent.
            _ = SDL_SetWindowModal(child.sdlWindow, false)
            _ = SDL_SetWindowParent(child.sdlWindow, newParent)
            if newParent != nil {
                _ = SDL_SetWindowModal(child.sdlWindow, true)
            }
        }
    }

    func beginWindowFrame(_ handle: NativeWindowHandle) -> Bool {
        guard let linux = handle as? LinuxNativeWindowHandle else { return false }

        var w: Int32 = 0
        var h: Int32 = 0
        SDL_GetWindowSize(linux.sdlWindow, &w, &h)
        if w > 0, h > 0 {
            linux.currentSize = ImVec2(Float(w), Float(h))
        }
        reapplyLostResize(linux)

        // Prevent non-hovered background windows from clobbering the OS mouse cursor.
        let io = ImGui.GetIO()
        if hoveredWindowID != 0 && hoveredWindowID != linux.windowID {
            io.pointee.ConfigFlags |= Int32(ImGuiConfigFlags_NoMouseCursorChange.rawValue)
        } else {
            io.pointee.ConfigFlags &= ~Int32(ImGuiConfigFlags_NoMouseCursorChange.rawValue)
        }

        _ = SDL_GL_MakeCurrent(linux.sdlWindow, sharedGLContext)
        ImGui_ImplOpenGL3_NewFrame()
        ImGui_ImplSDL3_NewFrame()
        return true
    }

    func endWindowFrameAndPresent(_ handle: NativeWindowHandle) {
        guard let linux = handle as? LinuxNativeWindowHandle else { return }

        _ = SDL_GL_MakeCurrent(linux.sdlWindow, sharedGLContext)
        var pixelW: Int32 = 0
        var pixelH: Int32 = 0
        SDL_GetWindowSizeInPixels(linux.sdlWindow, &pixelW, &pixelH)
        guard pixelW > 0, pixelH > 0 else { return }

        CImGui_GLClearViewport(pixelW, pixelH, 0.0, 0.0, 0.0, 0.0)
        ImGui_ImplOpenGL3_RenderDrawData(ImGui.GetDrawData())
        _ = SDL_GL_SwapWindow(linux.sdlWindow)
        updateTypedText(linux)
    }

    func updateWindowMetadata(
        _ handle: NativeWindowHandle,
        title: String,
        constraints: WindowSizeConstraints,
        hitTestMetrics: PlatinumHitTest.Metrics,
        isModal: Bool,
        parentKey: String?
    ) {
        guard let linux = handle as? LinuxNativeWindowHandle else { return }
        if linux.title != title {
            linux.title = title
            _ = SDL_SetWindowTitle(linux.sdlWindow, title)
        }
        if linux.constraints != constraints {
            linux.constraints = constraints
            applySizeConstraints(linux.sdlWindow, constraints: constraints)
        }
        linux.hitTestMetrics = hitTestMetrics
        linux.isModalWindow = isModal
        linux.parentKey = parentKey
    }

    func resizeWindow(_ handle: NativeWindowHandle, size: ImVec2, keepTopAnchored: Bool) {
        guard let linux = handle as? LinuxNativeWindowHandle else { return }
        linux.recentResize = RecentResize(
            from: linux.currentSize,
            to: size,
            deadline: SDL_GetTicks() + 500
        )
        applySize(linux, size: size)
    }

    /// Requests a new size again when the compositor has undone it.
    ///
    /// On Wayland, a configure event that the compositor sent before it saw the new size still
    /// carries the old one, and SDL then puts the window back to it. Nothing asks for the new size
    /// a second time, so the window would stay at the old one.
    private func reapplyLostResize(_ linux: LinuxNativeWindowHandle) {
        guard let resize = linux.recentResize else { return }
        guard SDL_GetTicks() < resize.deadline else {
            linux.recentResize = nil
            return
        }
        if resize.wasUndone(currentSize: linux.currentSize) {
            applySize(linux, size: resize.to)
        }
    }

    private func applySize(_ linux: LinuxNativeWindowHandle, size: ImVec2) {
        let targetW = max(16, Int32(size.x.rounded()))
        let targetH = max(16, Int32(size.y.rounded()))

        // Relax min/max bounds BEFORE resizing so fixed-size (min == max) windows resize cleanly on Wayland/X11.
        _ = SDL_SetWindowMinimumSize(linux.sdlWindow, 1, 1)
        _ = SDL_SetWindowMaximumSize(linux.sdlWindow, 0, 0)
        _ = SDL_SetWindowSize(linux.sdlWindow, targetW, targetH)
        linux.currentSize = ImVec2(Float(targetW), Float(targetH))

        let updatedConstraints = WindowSizeConstraints.compute(
            isResizable: linux.constraints.resizable,
            currentWidth: Float(targetW),
            currentHeight: Float(targetH),
            requestedMin: linux.constraints.resizable ? (Float(linux.constraints.minWidth), Float(linux.constraints.minHeight)) : nil,
            requestedMax: linux.constraints.resizable && linux.constraints.maxWidth > 0
                ? (Float(linux.constraints.maxWidth), Float(linux.constraints.maxHeight)) : nil
        )
        linux.constraints = updatedConstraints
        applySizeConstraints(linux.sdlWindow, constraints: updatedConstraints)
    }

    func repositionPopup(_ handle: NativeWindowHandle, parentKey: String, relativeAnchor: ImVec2, size: ImVec2) {
        guard let linux = handle as? LinuxNativeWindowHandle else { return }
        let targetW = max(24, Int32(size.x.rounded()))
        let targetH = max(16, Int32(size.y.rounded()))
        let offset = Self.popupOffset(relativeAnchor)
        _ = SDL_SetWindowPosition(linux.sdlWindow, offset.x, offset.y)
        _ = SDL_SetWindowSize(linux.sdlWindow, targetW, targetH)
        linux.currentSize = ImVec2(Float(targetW), Float(targetH))
    }

    func showWindow(_ handle: NativeWindowHandle, focus: Bool) {
        guard let linux = handle as? LinuxNativeWindowHandle else { return }
        _ = SDL_ShowWindow(linux.sdlWindow)
        linux.lastOpening = SDL_GetTicks()
        if focus && !linux.isTooltip {
            _ = SDL_RaiseWindow(linux.sdlWindow)
            focusedWindowKey = linux.key
            hasAnyFocusedWindow = true
        }
        linux.isVisible = true
    }

    func focusWindow(_ handle: NativeWindowHandle) {
        guard let linux = handle as? LinuxNativeWindowHandle else { return }
        _ = SDL_ShowWindow(linux.sdlWindow)
        _ = SDL_RaiseWindow(linux.sdlWindow)
        focusedWindowKey = linux.key
        hasAnyFocusedWindow = true
        reopenDialog(linux)
    }

    /// Opens a dialog again to get it in front of the window that waits for it.
    ///
    /// On Wayland a program can only ask for the focus (`xdg_activation_v1`). Sway by default just marks the
    /// window as urgent, and the dialog would stay hidden. A window that opens is always put in front.
    /// SDL can't tell if this is needed: it reports the focus of the waiting window as the dialog's.
    private func reopenDialog(_ linux: LinuxNativeWindowHandle) {
        let now = SDL_GetTicks()
        // Closing it gives the focus to the window behind, which asks for the dialog again.
        guard linux.isModalWindow, Self.hidesDialogs, now >= linux.lastOpening + 500 else { return }
        linux.lastOpening = now
        _ = SDL_HideWindow(linux.sdlWindow)
        _ = SDL_ShowWindow(linux.sdlWindow)
    }

    /// Whether a click on a window can put it in front of its own dialog. GNOME and KDE don't let it.
    private static let hidesDialogs: Bool = {
        guard let driver = SDL_GetCurrentVideoDriver(), String(cString: driver) == "wayland" else { return false }
        let desktop = ProcessInfo.processInfo.environment["XDG_CURRENT_DESKTOP"]?.uppercased() ?? ""
        return !desktop.contains("GNOME") && !desktop.contains("KDE")
    }()

    func setWindowPosition(_ handle: NativeWindowHandle, x: Float, y: Float) {
        guard let linux = handle as? LinuxNativeWindowHandle else { return }
        linux.preferredPosition = ImVec2(x, y)
        // Effective on X11; Wayland compositors ignore top-level SetWindowPosition by design.
        _ = SDL_SetWindowPosition(linux.sdlWindow, Int32(x.rounded()), Int32(y.rounded()))
    }

    func bringAllToFront() {
        for (_, linux) in handlesByKey where linux.isVisible && !linux.isPopup {
            _ = SDL_RaiseWindow(linux.sdlWindow)
        }
    }

    func captureSnapshot(
        handles: [NativeWindowHandle],
        focusedKey: String?,
        focusedOnly: Bool,
        to url: URL
    ) {
        let visible = handles.compactMap { $0 as? LinuxNativeWindowHandle }.filter(\.isVisible)
        let target: LinuxNativeWindowHandle? = {
            if let focusedKey, let match = visible.first(where: { $0.key == focusedKey }) {
                return match
            }
            return visible.last
        }()
        guard let win = target else { return }

        _ = SDL_GL_MakeCurrent(win.sdlWindow, sharedGLContext)
        var pixelW: Int32 = 0
        var pixelH: Int32 = 0
        SDL_GetWindowSizeInPixels(win.sdlWindow, &pixelW, &pixelH)
        guard pixelW > 0, pixelH > 0 else { return }

        var pixels = [UInt8](repeating: 0, count: Int(pixelW * pixelH * 4))
        pixels.withUnsafeMutableBytes { ptr in
            CImGui_GLReadPixelsRGBA(pixelW, pixelH, ptr.baseAddress)
        }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        pixels.withUnsafeBytes { ptr in
            _ = CImGui_WritePNG(url.path, ptr.baseAddress, pixelW, pixelH, true)
        }
    }

    // MARK: - Helpers

    private func applySizeConstraints(_ sdlWindow: OpaquePointer, constraints: WindowSizeConstraints) {
        _ = SDL_SetWindowResizable(sdlWindow, constraints.resizable)
        _ = SDL_SetWindowMinimumSize(sdlWindow, constraints.minWidth, constraints.minHeight)
        _ = SDL_SetWindowMaximumSize(sdlWindow, constraints.maxWidth, constraints.maxHeight)
    }
}

/// The character of a pressed key, for windows that get no text from SDL.
enum TypedCharacter {
    /// - Parameters:
    ///   - scancode: The raw value of an `SDL_Scancode`.
    ///   - modifiers: The `SDL_Keymod` bits, as in `MenuBarShortcut`. AltGr has its own bit.
    @MainActor
    static func of(scancode: UInt32, modifiers: UInt16) -> UInt32? {
        guard modifiers & (0x0C0 | 0x300 | 0xC00) == 0 else { return nil }
        if let character = keypadCharacter(scancode: scancode, hasNumLock: modifiers & 0x1000 != 0) { return character }
        return printable(SDL_GetKeyFromScancode(SDL_Scancode(scancode), modifiers, false))
    }

    /// SDL has keycodes of its own for the keys of the keypad. Its digits and period are for moving without
    /// Num Lock.
    private static func keypadCharacter(scancode: UInt32, hasNumLock: Bool) -> UInt32? {
        let character: Unicode.Scalar? = switch scancode {
        case 84: "/"
        case 85: "*"
        case 86: "-"
        case 87: "+"
        case 89...97 where hasNumLock: Unicode.Scalar(0x31 + scancode - 89)
        case 98 where hasNumLock: "0"
        case 99 where hasNumLock: "."
        default: nil
        }
        return character?.value
    }

    /// The keycode of a key that types something is that character. Keys such as the arrows have
    /// bit 30 set, which is beyond Unicode.
    static func printable(_ keycode: UInt32) -> UInt32? {
        guard keycode >= 0x20, keycode != 0x7F, UnicodeScalar(keycode) != nil else { return nil }
        return keycode
    }
}

extension MenuBarShortcut {
    /// The shortcut for a key that is pressed with Ctrl and no other modifier.
    /// - Parameters:
    ///   - keycode: An `SDL_Keycode`, which for a key that types a character is that character.
    ///   - modifiers: The `SDL_Keymod` bits: 0x003 Shift, 0x0C0 Ctrl, 0x300 Alt, 0xC00 Super. The others are
    ///     Caps Lock and the like.
    init?(keycode: UInt32, modifiers: UInt16) {
        guard modifiers & 0x0C0 != 0, modifiers & (0x003 | 0x300 | 0xC00) == 0 else { return nil }
        switch keycode {
        case 0x4000_0052: self = .upArrow
        case 0x08: self = .delete
        case 0x21...0x7E: self = .key(String(UnicodeScalar(UInt8(keycode))))
        default: return nil
        }
    }
}

#endif
