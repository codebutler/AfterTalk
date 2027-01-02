import Foundation
import CImGui

// MARK: - Style Overrides Attached to Window

/// Styles that are set for one window.
///
/// Style pushes attached directly to `Window(...)` via `.styleVar(...)` / `.styleColor(...)`
/// so they execute inside the window's own `ImGuiContext` in native multi-window mode.
public enum WindowStyleOverride {
    case floatVar(ImGuiStyleVar, Float)
    case vec2Var(ImGuiStyleVar, ImVec2)
    case color(ImGuiCol, ImVec4)

    @MainActor
    func push() {
        switch self {
        case .floatVar(let idx, let value):
            ImGui.PushStyleVar(idx, value)
        case .vec2Var(let idx, let value):
            ImGui.PushStyleVar(idx, value)
        case .color(let idx, let color):
            ImGui.PushStyleColor(idx, color)
        }
    }

    @MainActor
    func pop() {
        switch self {
        case .floatVar, .vec2Var:
            ImGui.PopStyleVar(1)
        case .color:
            ImGui.PopStyleColor(1)
        }
    }
}

// MARK: - Platform Window Handle & Host Protocol

/// Base handle representing one native OS window + its dedicated `ImGuiContext`.
/// Subclassed by platform hosts (`MacNativeWindowHandle`, `LinuxNativeWindowHandle`, or test mocks).
@MainActor
open class NativeWindowHandle: AnyObject {
    public let key: String
    public let imguiContext: OpaquePointer
    public let isPopup: Bool
    public let isTooltip: Bool
    public var parentKey: String?
    public var title: String
    public var currentSize: ImVec2
    public var hitTestMetrics: PlatinumHitTest.Metrics
    public var isVisible: Bool = false
    public var pendingOSClose: Bool = false
    public var pendingCollapseToggle: Bool = false
    public var preferredPosition: ImVec2?

    public init(
        key: String,
        title: String,
        imguiContext: OpaquePointer,
        initialSize: ImVec2,
        isPopup: Bool = false,
        isTooltip: Bool = false,
        parentKey: String? = nil
    ) {
        self.key = key
        self.title = title
        self.imguiContext = imguiContext
        self.currentSize = initialSize
        self.isPopup = isPopup
        self.isTooltip = isTooltip
        self.parentKey = parentKey
        self.hitTestMetrics = PlatinumHitTest.Metrics(
            windowWidth: initialSize.x,
            windowHeight: initialSize.y
        )
    }
}

/// Opens and draws the app's windows on one operating system.
///
/// Platform-specific native OS window backend implemented separately for macOS (AppKit + Metal)
/// and Linux (SDL3 + OpenGL 3.3, native Wayland & X11), plus headless mocks in unit tests.
@MainActor
public protocol NativeWindowHost: AnyObject {
    var dpiScale: Float { get }
    var isAppActive: Bool { get }
    var focusedWindowKey: String? { get }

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
    ) -> NativeWindowHandle?

    func createPopupWindow(
        key: String,
        parentKey: String,
        relativeAnchor: ImVec2,
        initialSize: ImVec2,
        isTooltip: Bool,
        sharedFontAtlas: UnsafeMutablePointer<ImFontAtlas>
    ) -> NativeWindowHandle?

    func destroyWindow(_ handle: NativeWindowHandle)
    func beginWindowFrame(_ handle: NativeWindowHandle) -> Bool
    func endWindowFrameAndPresent(_ handle: NativeWindowHandle)

    func updateWindowMetadata(
        _ handle: NativeWindowHandle,
        title: String,
        constraints: WindowSizeConstraints,
        hitTestMetrics: PlatinumHitTest.Metrics,
        isModal: Bool,
        parentKey: String?
    )

    func resizeWindow(_ handle: NativeWindowHandle, size: ImVec2, keepTopAnchored: Bool)
    func repositionPopup(_ handle: NativeWindowHandle, parentKey: String, relativeAnchor: ImVec2, size: ImVec2)
    func showWindow(_ handle: NativeWindowHandle, focus: Bool)
    func focusWindow(_ handle: NativeWindowHandle)
    func setWindowPosition(_ handle: NativeWindowHandle, x: Float, y: Float)
    func bringAllToFront()

    func captureSnapshot(
        handles: [NativeWindowHandle],
        focusedKey: String?,
        focusedOnly: Bool,
        to url: URL
    )

    // Optional coordinate & native-window lookup hooks for cross-window drag-and-drop.
    func windowKey(forNativeWindowPtr ptr: UnsafeRawPointer) -> String?
    func windowOriginTopLeft(forKey key: String) -> ImVec2?
    func globalPointerLocation() -> ImVec2?
    func pointerLocation(inWindowKey key: String) -> ImVec2?
}

public extension NativeWindowHost {
    func windowKey(forNativeWindowPtr ptr: UnsafeRawPointer) -> String? { nil }
    func windowOriginTopLeft(forKey key: String) -> ImVec2? { nil }
    func globalPointerLocation() -> ImVec2? { nil }
    func pointerLocation(inWindowKey key: String) -> ImVec2? { nil }
}

// MARK: - Window & Overlay Specs

/// Specification passed by `Window.render()` into `NativeWindowManager`.
@MainActor
public struct NativeWindowSpec {
    public let name: String
    public let open: Binding<Bool>?
    public let flags: ImGuiWindowFlags
    public let isPalette: Bool
    public let isModal: Bool
    public let nextSize: (size: ImVec2, cond: ImGuiCond)?
    public let nextPos: (pos: ImVec2, cond: ImGuiCond, pivot: ImVec2)?
    public let nextSizeConstraints: (min: ImVec2, max: ImVec2)?
    public let nextContentSize: ImVec2?
    public let styleOverrides: [WindowStyleOverride]
    public let customDragStrip: PlatinumDragStrip?
    public let onZoom: (() -> Void)?
    public let content: () -> Void
}

/// Active child popup state (menu popup or combo popup) anchored to a parent native window.
@MainActor
public struct ActivePopupState {
    public let popupKey: String
    public let rawId: String
    public let parentKey: String
    public var anchor: ImVec2
    /// Which part of the popup's width is left of the anchor: 1 puts its right edge there.
    public var pivotX: Float = 0
    public var hasExplicitAnchor: Bool
    public let isCombo: Bool
    public var minWidth: Float
    public var maxHeight: Float
}

/// Queued overlay rendered after all top-level windows finish their frames (avoids nested ImGui context switches).
@MainActor
private struct QueuedOverlay {
    enum Kind {
        case menuPopup(rawId: String, anchor: ImVec2, pivotX: Float, padding: ImVec2?)
        case comboPopup(rawId: String, anchor: ImVec2, minWidth: Float, maxHeight: Float)
        case tooltip(anchor: ImVec2)
        case modal(
            name: String,
            open: Binding<Bool>?,
            size: ImVec2?,
            sizeCond: ImGuiCond,
            constraints: (min: ImVec2, max: ImVec2)?,
            contentSize: ImVec2?,
            styleOverrides: [WindowStyleOverride],
            flags: Int32
        )
    }

    let overlayKey: String
    let parentKey: String
    let kind: Kind
    let content: () -> Void
}

// MARK: - NativeWindowManager

/// Manages native per-window OS windows and per-window `ImGuiContext`s sharing a single `ImFontAtlas`.
///
/// When `isEnabled == false` (single-window mode like `--widget-gallery` or headless single-context tests),
/// `Window`, `Popup`, `Combo`, etc. fall through directly to standard single-context Dear ImGui.
@MainActor
public final class NativeWindowManager {
    public static let shared = NativeWindowManager()

    /// Linux: called when the user comes back to the app from another one.
    public var onAppActivated: (() -> Void)?

    /// Whether native multi-window mode is currently active.
    public private(set) var isEnabled: Bool = false

    /// Whether any window owned by this application currently holds OS-level focus.
    /// Backed by `MacNativeWindowHost` on macOS and `LinuxNativeWindowHost` on Linux.
    public var isAppActive: Bool {
        host?.isAppActive ?? true
    }

    /// Key of the window currently rendering its `content()` closure (for child popup/modal parenting).
    public private(set) var currentRenderingWindowKey: String?

    /// Key of the overlay currently rendering (so `CloseCurrentPopup` knows which popup/modal to dismiss).
    public private(set) var currentRenderingOverlayKey: String?

    /// Stable ordered list of open top-level window keys (preserves deterministic ordering).
    public private(set) var windowOrder: [String] = []

    /// Number of currently live managed top-level windows.
    public var activeWindowCount: Int { windows.count }

    /// Number of currently live managed popup/tooltip/modal overlay windows.
    public var activeOverlayCount: Int { overlays.count }

    private weak var host: NativeWindowHost?
    private var rootContext: OpaquePointer?
    private var sharedFontAtlas: UnsafeMutablePointer<ImFontAtlas>?
    private var settings: WindowSettingsStore?
    private var atlasFrameCount: Int32 = 0

    @MainActor
    private final class ManagedWindow {
        let handle: NativeWindowHandle
        var seenThisFrame: Bool = true
        var schemeGeneration: UInt32 = 0
        var isCollapsed: Bool = false
        var expandedHeight: Float
        var collapsedHeight: Float = WindowShadeGeometry.defaultCollapsedHeight
        var pendingCollapsed: Bool?
        var isAutoResized: Bool = false
        var isResizable: Bool = false
        var isPalette: Bool = false
        var isModal: Bool = false
        var parentKey: String?
        var appliedInitialPos: Bool = false
        var appliedOnceSize: Bool = false
        var needsSettlePass: Bool = true

        init(handle: NativeWindowHandle) {
            self.handle = handle
            self.expandedHeight = max(WindowShadeGeometry.defaultCollapsedHeight, handle.currentSize.y)
        }
    }

    private var windows: [String: ManagedWindow] = [:]
    private var overlays: [String: ManagedWindow] = [:]
    private var activePopups: [String: ActivePopupState] = [:]
    /// Popup keys dismissed by a mouse-down outside the popup window, used by toggleable
    /// buttons (such as `PlatinumBevelButton`) so clicking an already-open button cleanly
    /// closes its popup instead of dismissing on mouse-down and immediately reopening on mouse-up.
    private var dismissedPopupKeysOnMouseDown: Set<String> = []
    private var openModals: [String: String] = [:] // modalKey -> parentKey
    private var queuedOverlays: [QueuedOverlay] = []
    private var activeTooltipThisFrame: Bool = false

    /// Deferred requests queued before a window exists on screen.
    private var pendingFocusKey: String?
    /// The app chose a window to focus during this frame. A menu that closes now must not take that back.
    private var hasFocusRequest = false
    private var pendingPositions: [String: ImVec2] = [:]
    private var pendingCollapseStates: [String: Bool] = [:]
    private var pendingSnapshots: [(url: URL, focusedOnly: Bool, completion: (() -> Void)?)] = []

    /// Most recently focused non-popup top-level window key (fallback for Edit menu & modals).
    public private(set) var lastFocusedWindowKey: String?

    /// Resolves a platform native window pointer (`NSWindow*` on macOS) to its stable window key.
    public func windowKey(forNativeWindowPtr ptr: UnsafeRawPointer) -> String? {
        host?.windowKey(forNativeWindowPtr: ptr)
    }

    /// Global screen top-left origin of the given managed window key in native multi-window mode.
    public func windowOriginTopLeft(forKey key: String) -> ImVec2? {
        host?.windowOriginTopLeft(forKey: key)
    }

    /// Global screen pointer coordinates (top-left primary screen origin) in native multi-window mode.
    public func globalPointerLocation() -> ImVec2? {
        host?.globalPointerLocation()
    }

    /// Pointer coordinates in the given window's local ImGui coordinate space when the pointer is
    /// directly over that window (unoccluded by another window), or `nil` otherwise.
    public func pointerLocation(inWindowKey key: String) -> ImVec2? {
        host?.pointerLocation(inWindowKey: key)
    }

    private init() {}

    // MARK: - Lifecycle

    /// Activates native multi-window mode with the given platform host and shared font atlas.
    public func start(
        host: NativeWindowHost,
        rootContext: OpaquePointer,
        sharedFontAtlas: UnsafeMutablePointer<ImFontAtlas>,
        iniFilename: UnsafePointer<CChar>? = nil
    ) {
        self.host = host
        self.rootContext = rootContext
        self.sharedFontAtlas = sharedFontAtlas
        self.settings = iniFilename.map { WindowSettingsStore(path: String(cString: $0)) }
        self.isEnabled = true
    }

    /// Destroys all managed native windows and overlays and disables multi-window mode.
    public func stop() {
        for (_, overlay) in overlays {
            host?.destroyWindow(overlay.handle)
        }
        overlays.removeAll()

        for (_, win) in windows {
            settings?.saveAndForget(win.handle.imguiContext)
            host?.destroyWindow(win.handle)
        }
        windows.removeAll()
        windowOrder.removeAll()
        activePopups.removeAll()
        dismissedPopupKeysOnMouseDown.removeAll()
        openModals.removeAll()
        queuedOverlays.removeAll()
        pendingFocusKey = nil
        hasFocusRequest = false
        pendingPositions.removeAll()
        pendingCollapseStates.removeAll()
        // Nothing is captured any more, but callers may be waiting for their completion.
        let abandonedSnapshots = pendingSnapshots
        pendingSnapshots.removeAll()
        for request in abandonedSnapshots { request.completion?() }
        currentRenderingWindowKey = nil
        currentRenderingOverlayKey = nil
        lastFocusedWindowKey = nil

        if let rootContext {
            ImGui.SetCurrentContext(rootContext)
        }
        self.host = nil
        self.rootContext = nil
        self.sharedFontAtlas = nil
        self.settings = nil
        self.atlasFrameCount = 0
        self.isEnabled = false
    }

    // MARK: - Frame Lifecycle

    public func beginFrame() {
        if let sharedFontAtlas {
            atlasFrameCount &+= 1
            CImGui_UpdateSharedFontAtlasNewFrame(sharedFontAtlas, atlasFrameCount, true)
        }
        for (_, win) in windows {
            win.seenThisFrame = false
        }
        for (_, overlay) in overlays {
            overlay.seenThisFrame = false
        }
        queuedOverlays.removeAll(keepingCapacity: true)
        activeTooltipThisFrame = false

        // Dismiss non-modal popups if the application lost OS focus (unless capturing screenshots or running checks).
        let isCapturing = HeadlessCaptureConfig.isCaptureOrCheckActive()
        if let host, !host.isAppActive, !isCapturing, !activePopups.isEmpty {
            activePopups.removeAll()
        }

        // Track last focused top-level window key.
        if let focusedKey = host?.focusedWindowKey, windows[focusedKey] != nil {
            lastFocusedWindowKey = focusedKey
        }
    }

    public func endFrame() {
        guard let host else { return }

        // Render all queued overlays (menus, combos, tooltips, modal dialogs) cleanly outside parent frames.
        let overlaysToRender = queuedOverlays
        queuedOverlays.removeAll(keepingCapacity: true)
        for overlay in overlaysToRender {
            renderOverlay(overlay, host: host)
        }

        // Destroy any overlays that were not rendered this frame (closed popups, cleared tooltips, closed modals).
        let staleOverlayKeys = overlays.compactMap { (key, managed) in
            managed.seenThisFrame ? nil : key
        }
        for key in staleOverlayKeys {
            if let removed = overlays.removeValue(forKey: key) {
                host.destroyWindow(removed.handle)
            }
        }

        // Destroy any top-level windows that were not rendered this frame (closed screens/dialogs).
        let staleWindowKeys = windows.compactMap { (key, managed) in
            managed.seenThisFrame ? nil : key
        }
        for key in staleWindowKeys {
            if let removed = windows.removeValue(forKey: key) {
                settings?.saveAndForget(removed.handle.imguiContext)
                host.destroyWindow(removed.handle)
            }
            windowOrder.removeAll { $0 == key }
            // Also dismiss any popups or modals owned by the closed window.
            let orphanPopups = activePopups.filter { $0.value.parentKey == key }.map(\.key)
            for pk in orphanPopups {
                activePopups.removeValue(forKey: pk)
                if let removedPopup = overlays.removeValue(forKey: pk) {
                    host.destroyWindow(removedPopup.handle)
                }
            }
            let orphanModals = openModals.filter { $0.value == key }.map(\.key)
            for mk in orphanModals {
                openModals.removeValue(forKey: mk)
                if let removedModal = overlays.removeValue(forKey: mk) {
                    host.destroyWindow(removedModal.handle)
                }
            }
            if lastFocusedWindowKey == key {
                lastFocusedWindowKey = windowOrder.last
            }
        }

        // Apply deferred focus request if the window now exists.
        if let focusKey = pendingFocusKey, let target = windows[focusKey] {
            pendingFocusKey = nil
            host.focusWindow(target.handle)
            lastFocusedWindowKey = focusKey
        }
        hasFocusRequest = false

        // Restore root context between frames so background/menu queries always see a valid context.
        if let rootContext {
            ImGui.SetCurrentContext(rootContext)
        }

        // Fulfill every pending Retina snapshot request after all windows + popups have rendered.
        if !pendingSnapshots.isEmpty {
            let requests = pendingSnapshots
            pendingSnapshots.removeAll()
            var handles: [NativeWindowHandle] = windowOrder.compactMap { windows[$0]?.handle }
            // Append visible overlays on top of top-level windows (e.g. Toolbar dropdown menu!).
            for (_, overlay) in overlays where overlay.handle.isVisible {
                handles.append(overlay.handle)
            }
            let focusedKey = host.focusedWindowKey ?? lastFocusedWindowKey
            for request in requests {
                host.captureSnapshot(
                    handles: handles, focusedKey: focusedKey, focusedOnly: request.focusedOnly, to: request.url
                )
                request.completion?()
            }
        }
    }

    // MARK: - Top-Level Window Rendering

    /// Renders a top-level `Window(...)` inside its own native OS window and `ImGuiContext`.
    public func renderWindow(_ spec: NativeWindowSpec) {
        guard let host, let sharedFontAtlas else { return }

        let identity = NativeWindowIdentity.parse(spec.name)
        let key = identity.key
        let displayTitle = identity.title.isEmpty ? key : identity.title

        let isAutoResized = (spec.flags & Int32(ImGuiWindowFlags_AlwaysAutoResize.rawValue)) != 0
        let isNoResize = (spec.flags & Int32(ImGuiWindowFlags_NoResize.rawValue)) != 0
        let isResizable = !isNoResize && !isAutoResized
        let hasTitleBar = (spec.flags & Int32(ImGuiWindowFlags_NoTitleBar.rawValue)) == 0
        let hasCollapseButton = hasTitleBar && (spec.flags & Int32(ImGuiWindowFlags_NoCollapse.rawValue)) == 0
        let hasCloseButton = hasTitleBar && (spec.open != nil)

        // Look up or create the managed native window.
        let managed: ManagedWindow
        if let existing = windows[key] {
            managed = existing
        } else {
            let initialW: Float = {
                if let sz = spec.nextSize?.size, sz.x > 16 { return sz.x }
                if let minW = spec.nextSizeConstraints?.min.x, minW > 16 { return minW }
                return isAutoResized ? 480 : 520
            }()
            let initialH: Float = {
                if let sz = spec.nextSize?.size, sz.y > 16 { return sz.y }
                if let minH = spec.nextSizeConstraints?.min.y, minH > 16 { return minH }
                return isAutoResized ? 360 : 340
            }()
            let initialSize = ImVec2(initialW.rounded(), initialH.rounded())

            let reqMin = spec.nextSizeConstraints.map { (width: $0.min.x, height: $0.min.y) }
            let reqMax = spec.nextSizeConstraints.map { (width: $0.max.x, height: $0.max.y) }
            let constraints = WindowSizeConstraints.compute(
                isResizable: isResizable,
                currentWidth: initialSize.x,
                currentHeight: initialSize.y,
                requestedMin: reqMin,
                requestedMax: reqMax,
                isCollapsed: false
            )

            let parentKey: String? = spec.isModal ? (lastFocusedWindowKey ?? windowOrder.last) : nil
            let initialPos = pendingPositions.removeValue(forKey: key) ?? spec.nextPos?.pos

            guard let handle = host.createWindow(
                key: key,
                title: displayTitle,
                initialSize: initialSize,
                initialPosition: initialPos,
                constraints: constraints,
                isPalette: spec.isPalette,
                isModal: spec.isModal,
                parentKey: parentKey,
                sharedFontAtlas: sharedFontAtlas
            ) else {
                return
            }
            settings?.load(into: handle.imguiContext)

            let created = ManagedWindow(handle: handle)
            created.isAutoResized = isAutoResized
            created.isResizable = isResizable
            created.isPalette = spec.isPalette
            created.isModal = spec.isModal
            created.parentKey = parentKey
            created.appliedInitialPos = (initialPos != nil)
            created.needsSettlePass = isAutoResized
            windows[key] = created
            windowOrder.append(key)
            managed = created
        }

        managed.seenThisFrame = true
        managed.isAutoResized = isAutoResized
        managed.isResizable = isResizable

        // Apply any queued position request (e.g. SetWindowPosition.now).
        if let queuedPos = pendingPositions.removeValue(forKey: key) {
            host.setWindowPosition(managed.handle, x: queuedPos.x, y: queuedPos.y)
        } else if !managed.appliedInitialPos, let posSpec = spec.nextPos {
            managed.appliedInitialPos = true
            host.setWindowPosition(managed.handle, x: posSpec.pos.x, y: posSpec.pos.y)
        }

        // Apply any queued WindowShade collapse state (e.g. SetWindowCollapsed.now or titlebar double-click).
        if let queuedCollapsed = pendingCollapseStates.removeValue(forKey: key) {
            managed.pendingCollapsed = queuedCollapsed
        }
        if managed.handle.pendingCollapseToggle {
            managed.handle.pendingCollapseToggle = false
            if hasCollapseButton {
                managed.pendingCollapsed = !managed.isCollapsed
            }
        }

        // If OS requested window close (e.g. WM close button / Cmd+W), reflect into open binding immediately.
        // The app may ask the user first and leave the window open.
        if managed.handle.pendingOSClose {
            managed.handle.pendingOSClose = false
            if let open = spec.open {
                open.value = false
                if !open.value {
                    managed.seenThisFrame = false
                    return
                }
            }
        }

        // Handle explicit fixed size changes (non-auto-resize windows with `.always` size condition).
        if !isAutoResized, let sz = spec.nextSize, sz.size.x > 16, sz.size.y > 16 {
            let shouldApply: Bool = {
                if sz.cond == Int32(ImGuiCond_Always.rawValue) { return true }
                if !managed.appliedOnceSize {
                    managed.appliedOnceSize = true
                    return true
                }
                return false
            }()
            if shouldApply && !managed.isCollapsed {
                let targetW = sz.size.x.rounded()
                let targetH = sz.size.y.rounded()
                if abs(managed.handle.currentSize.x - targetW) > 1.0 || abs(managed.handle.currentSize.y - targetH) > 1.0 {
                    host.resizeWindow(managed.handle, size: ImVec2(targetW, targetH), keepTopAnchored: true)
                    managed.expandedHeight = targetH
                }
            }
        }

        // Render frame, running an immediate settle pass whenever an auto-resized window
        // or WindowShade collapse changes the OS window dimensions (zero flash / zero clipping).
        var didClickZoom = false
        for pass in 0..<2 {
            let result = executeWindowFrame(
                managed: managed,
                spec: spec,
                displayTitle: displayTitle,
                isAutoResized: isAutoResized,
                isResizable: isResizable,
                hasTitleBar: hasTitleBar,
                hasCloseButton: hasCloseButton,
                hasCollapseButton: hasCollapseButton,
                host: host,
                isSettlePrePass: (pass == 0)
            )
            if result.zoomClicked {
                didClickZoom = true
            }
            if !result.sizeChanged {
                break
            }
        }

        if didClickZoom {
            spec.onZoom?()
        }

        // Show newly created window only AFTER its layout size has settled (zero resize flash!).
        if !managed.handle.isVisible {
            let staysBehind = spec.isPalette || spec.flags & ImGuiWindowFlags(ImGuiWindowFlags_NoFocusOnAppearing.rawValue) != 0
            let shouldFocus = !staysBehind || windows.count == 1
            host.showWindow(managed.handle, focus: shouldFocus)
            if shouldFocus {
                lastFocusedWindowKey = key
            }
        }
    }

    private struct WindowPassResult {
        let sizeChanged: Bool
        let zoomClicked: Bool
    }

    private func executeWindowFrame(
        managed: ManagedWindow,
        spec: NativeWindowSpec,
        displayTitle: String,
        isAutoResized: Bool,
        isResizable: Bool,
        hasTitleBar: Bool,
        hasCloseButton: Bool,
        hasCollapseButton: Bool,
        host: NativeWindowHost,
        isSettlePrePass: Bool
    ) -> WindowPassResult {
        let handle = managed.handle
        let key = handle.key

        ImGui.SetCurrentContext(handle.imguiContext)

        // Sync global Platinum color scheme if it changed since this window's last frame.
        let currentGen = CImGui_GetPlatinumSchemeGeneration()
        if managed.schemeGeneration != currentGen {
            CImGui_ApplyCurrentPlatinumColorScheme()
            managed.schemeGeneration = currentGen
        }

        // Determine authentic OS active chrome state:
        // Active when app is active AND (this OS window has focus OR one of its child popups has focus).
        let isVisuallyActive = computeWindowActiveState(windowKey: key, host: host)
        CImGui_SetAppFocused(isVisuallyActive)
        ImGuiBootstrap.applyFrameEnvironmentOverrides()

        guard host.beginWindowFrame(handle) else {
            return WindowPassResult(sizeChanged: false, zoomClicked: false)
        }

        ImGui.NewFrame()
        settings?.saveIfChanged(managed.handle.imguiContext)

        // Apply pending collapse state before ImGui::Begin.
        if let pendingCol = managed.pendingCollapsed {
            ImGui.SetNextWindowCollapsed(pendingCol, Int32(ImGuiCond_Always.rawValue))
            managed.pendingCollapsed = nil
        }

        // Anchor ImGui window at local (0, 0).
        ImGui.SetNextWindowPos(ImVec2(0, 0), Int32(ImGuiCond_Always.rawValue), ImVec2(0, 0))

        if isAutoResized {
            // If the screen specifies a fixed width with auto height (e.g. ImVec2(360, 0)), honor it!
            if let sz = spec.nextSize?.size, sz.x > 16 {
                ImGui.SetNextWindowSize(ImVec2(sz.x, 0), Int32(ImGuiCond_Always.rawValue))
            }
        } else {
            // Pin ImGui window to exact OS window dimensions (or expandedHeight while WindowShaded).
            let pinH = managed.isCollapsed ? managed.expandedHeight : handle.currentSize.y
            ImGui.SetNextWindowSize(ImVec2(handle.currentSize.x, pinH), Int32(ImGuiCond_Always.rawValue))
        }

        if let contentSz = spec.nextContentSize {
            ImGui.SetNextWindowContentSize(contentSz)
        }

        // Always prevent ImGui from moving the window inside its own OS surface (OS handles drag).
        let effectiveFlags = spec.flags | Int32(ImGuiWindowFlags_NoMove.rawValue)

        // Apply Window-level style overrides INSIDE this window's own ImGuiContext!
        for ov in spec.styleOverrides {
            ov.push()
        }

        PlatinumSetNextWindowHasZoomButton(spec.onZoom != nil)

        let visible: Bool
        if let open = spec.open {
            visible = open.withUnsafeMutablePointer { ptr in
                ImGui.Begin(spec.name, ptr, effectiveFlags)
            }
        } else {
            visible = ImGui.Begin(spec.name, nil, effectiveFlags)
        }

        let zoomClicked = PlatinumConsumeWindowZoomClicked()

        let measuredSize = ImGui.GetWindowSize()
        let measuredTitleBarH = CImGui_GetCurrentWindowTitleBarHeight()
        let measuredCollapsed = CImGui_IsCurrentWindowCollapsed()

        let prevRenderingKey = currentRenderingWindowKey
        currentRenderingWindowKey = key

        var idealAutoSize = measuredSize
        if visible {
            if isVisuallyActive {
                WindowFocusTracker.shared.recordFocus(windowName: spec.name, isPalette: spec.isPalette)
            }
            let prevGutter = Window.currentBottomGutter
            Window.currentBottomGutter = (isResizable && hasTitleBar) ? Window.resizableBottomGutter : 0
            spec.content()
            Window.currentBottomGutter = prevGutter
            if isAutoResized && !measuredCollapsed {
                idealAutoSize = CImGui_GetCurrentWindowIdealSize()
            }
        }

        currentRenderingWindowKey = prevRenderingKey

        ImGui.End()

        for ov in spec.styleOverrides.reversed() {
            ov.pop()
        }

        ImGui.Render()

        // Present unless we're about to immediately run a settle pass at the newly-measured auto-fit size.
        var sizeChanged = false
        var targetOSWidth = handle.currentSize.x
        var targetOSHeight = handle.currentSize.y

        // Detect WindowShade collapse / uncollapse transitions!
        if measuredCollapsed != managed.isCollapsed {
            managed.isCollapsed = measuredCollapsed
            if measuredCollapsed {
                // Save expanded height before shrinking to WindowShade bar.
                if handle.currentSize.y > measuredSize.y + 4 {
                    managed.expandedHeight = handle.currentSize.y
                }
                managed.collapsedHeight = max(16.0, measuredSize.y.rounded())
                targetOSHeight = managed.collapsedHeight
                sizeChanged = true
            } else {
                targetOSHeight = max(managed.collapsedHeight, managed.expandedHeight.rounded())
                sizeChanged = true
            }
        } else if measuredCollapsed {
            let colH = max(16.0, measuredSize.y.rounded())
            managed.collapsedHeight = colH
            if abs(handle.currentSize.y - colH) > 1.0 {
                targetOSHeight = colH
                sizeChanged = true
            }
        } else if isAutoResized {
            let fixedW = (spec.nextSize?.size.x ?? 0) > 16 ? spec.nextSize!.size.x : 0
            let autoW = max(32.0, (fixedW > 0 ? fixedW : idealAutoSize.x).rounded())
            let autoH = max(22.0, idealAutoSize.y.rounded())
            if abs(handle.currentSize.x - autoW) > 1.5 || abs(handle.currentSize.y - autoH) > 1.5 {
                targetOSWidth = autoW
                targetOSHeight = autoH
                managed.expandedHeight = autoH
                sizeChanged = true
            }
        } else {
            managed.expandedHeight = handle.currentSize.y
        }

        if !(isSettlePrePass && sizeChanged) {
            host.endWindowFrameAndPresent(handle)
        }

        if sizeChanged {
            host.resizeWindow(handle, size: ImVec2(targetOSWidth, targetOSHeight), keepTopAnchored: true)
        }

        // Update OS window title, tiling-WM size constraints (min == max for fixed/collapsed!), and hit-test chrome metrics.
        let reqMin = spec.nextSizeConstraints.map { (width: $0.min.x, height: $0.min.y) }
        let reqMax = spec.nextSizeConstraints.map { (width: $0.max.x, height: $0.max.y) }
        let constraints = WindowSizeConstraints.compute(
            isResizable: isResizable,
            currentWidth: handle.currentSize.x,
            currentHeight: handle.currentSize.y,
            requestedMin: reqMin,
            requestedMax: reqMax,
            isCollapsed: managed.isCollapsed,
            collapsedHeight: managed.collapsedHeight
        )
        let metrics = PlatinumHitTest.Metrics(
            windowWidth: handle.currentSize.x,
            windowHeight: handle.currentSize.y,
            titleBarHeight: measuredTitleBarH,
            hasTitleBar: hasTitleBar,
            hasCloseButton: hasCloseButton,
            hasZoomButton: hasTitleBar && spec.onZoom != nil,
            hasCollapseButton: hasCollapseButton,
            isResizable: isResizable,
            isCollapsed: managed.isCollapsed,
            isActive: isVisuallyActive,
            customDragStrip: spec.customDragStrip
        )
        host.updateWindowMetadata(
            handle,
            title: displayTitle,
            constraints: constraints,
            hitTestMetrics: metrics,
            isModal: spec.isModal,
            parentKey: managed.parentKey
        )

        return WindowPassResult(sizeChanged: sizeChanged, zoomClicked: zoomClicked)
    }

    // MARK: - Active Focus Calculation

    private func computeWindowActiveState(windowKey: String, host: NativeWindowHost) -> Bool {
        if ProcessInfo.processInfo.environment["AFTERTALK_FORCE_INACTIVE"] == "1" {
            return false
        }
        if ProcessInfo.processInfo.environment["AFTERTALK_FORCE_ACTIVE"] == "1" {
            return true
        }
        guard host.isAppActive else { return false }
        guard let focusedKey = host.focusedWindowKey else {
            // During early startup before first focus notification, keep the latest window active.
            return lastFocusedWindowKey == windowKey || (lastFocusedWindowKey == nil && windowOrder.last == windowKey)
        }
        if focusedKey == windowKey {
            return true
        }
        // Keep parent window visually active while its child menu/combo popup is focused!
        if let popup = overlays[focusedKey], popup.handle.isPopup, popup.handle.parentKey == windowKey {
            return true
        }
        return false
    }

    // MARK: - Child Popups, Combos, Tooltips & Modals API

    private func makePopupKey(parentKey: String, rawId: String) -> String {
        "__popup::\(parentKey)::\(rawId)"
    }

    private func makeModalKey(parentKey: String, name: String) -> String {
        let id = NativeWindowIdentity.parse(name).key
        return "__modal::\(parentKey)::\(id)"
    }

    /// Opens a native overflowing menu popup anchored inside the currently rendering window.
    public func openPopup(id rawId: String, anchor: ImVec2? = nil, pivotX: Float = 0) {
        guard isEnabled, let parentKey = currentRenderingWindowKey else { return }
        let popupKey = makePopupKey(parentKey: parentKey, rawId: rawId)
        // Close any other menu/combo popups before opening this one.
        activePopups.removeAll()
        dismissedPopupKeysOnMouseDown.removeAll()
        let resolvedAnchor = anchor ?? ImGui.GetMousePos()
        activePopups[popupKey] = ActivePopupState(
            popupKey: popupKey,
            rawId: rawId,
            parentKey: parentKey,
            anchor: resolvedAnchor,
            pivotX: pivotX,
            hasExplicitAnchor: (anchor != nil),
            isCombo: false,
            minWidth: 0,
            maxHeight: 600
        )
    }

    /// Consumes and returns `true` if `rawId` was dismissed by the mouse-down that started
    /// the current click, preventing a click-again toggle button from reopening immediately.
    public func consumePopupDismissedOnMouseDown(id rawId: String) -> Bool {
        guard isEnabled, let parentKey = currentRenderingWindowKey else { return false }
        let popupKey = makePopupKey(parentKey: parentKey, rawId: rawId)
        return dismissedPopupKeysOnMouseDown.remove(popupKey) != nil
    }

    /// Clears any stale mouse-down dismissal suppression for `rawId` once the pointer is idle.
    public func clearPopupDismissedOnMouseDown(id rawId: String) {
        guard isEnabled, let parentKey = currentRenderingWindowKey else { return }
        let popupKey = makePopupKey(parentKey: parentKey, rawId: rawId)
        dismissedPopupKeysOnMouseDown.remove(popupKey)
    }

    /// Toggles a native overflowing Combo popup anchored directly below the Combo button.
    public func toggleComboPopup(id rawId: String, anchor: ImVec2, minWidth: Float, maxHeight: Float) {
        guard isEnabled, let parentKey = currentRenderingWindowKey else { return }
        let popupKey = makePopupKey(parentKey: parentKey, rawId: rawId)
        if activePopups[popupKey] != nil {
            activePopups.removeValue(forKey: popupKey)
        } else if dismissedPopupKeysOnMouseDown.remove(popupKey) != nil {
            // The mouse-down that began this click has closed the menu already.
        } else {
            activePopups.removeAll()
            activePopups[popupKey] = ActivePopupState(
                popupKey: popupKey,
                rawId: rawId,
                parentKey: parentKey,
                anchor: anchor,
                hasExplicitAnchor: true,
                isCombo: true,
                minWidth: minWidth,
                maxHeight: maxHeight
            )
        }
    }

    /// Returns whether the specified popup or combo is currently open for the active parent window.
    public func isPopupOpen(id rawId: String) -> Bool {
        guard isEnabled, let parentKey = currentRenderingWindowKey else { return false }
        let popupKey = makePopupKey(parentKey: parentKey, rawId: rawId)
        return activePopups[popupKey] != nil
    }

    /// Updates a popup's anchor if it was opened programmatically without an explicit position (e.g. demo capture).
    public func updatePopupAnchorIfNeeded(id rawId: String, anchor: ImVec2, pivotX: Float = 0) {
        guard isEnabled, let parentKey = currentRenderingWindowKey else { return }
        let popupKey = makePopupKey(parentKey: parentKey, rawId: rawId)
        if var state = activePopups[popupKey], !state.hasExplicitAnchor {
            state.anchor = anchor
            state.pivotX = pivotX
            state.hasExplicitAnchor = true
            activePopups[popupKey] = state
        }
    }

    /// Enqueues a menu popup's `@UIBuilder` content to be rendered in its dedicated native child popup window.
    /// `padding` replaces the menu's own padding, for popups that hold text and buttons.
    public func enqueueMenuPopup(
        id rawId: String,
        anchor: ImVec2? = nil,
        padding: ImVec2? = nil,
        content: @escaping () -> Void
    ) {
        guard isEnabled, let parentKey = currentRenderingWindowKey else { return }
        let popupKey = makePopupKey(parentKey: parentKey, rawId: rawId)
        guard var state = activePopups[popupKey] else { return }
        if let anchor, !state.hasExplicitAnchor {
            state.anchor = anchor
            state.hasExplicitAnchor = true
            activePopups[popupKey] = state
        }
        queuedOverlays.append(QueuedOverlay(
            overlayKey: popupKey,
            parentKey: parentKey,
            kind: .menuPopup(rawId: rawId, anchor: state.anchor, pivotX: state.pivotX, padding: padding),
            content: content
        ))
    }

    /// Enqueues a combo popup's `@UIBuilder` content to be rendered in its dedicated native child popup window.
    public func enqueueComboPopup(id rawId: String, content: @escaping () -> Void) {
        guard isEnabled, let parentKey = currentRenderingWindowKey else { return }
        let popupKey = makePopupKey(parentKey: parentKey, rawId: rawId)
        guard let state = activePopups[popupKey] else { return }
        queuedOverlays.append(QueuedOverlay(
            overlayKey: popupKey,
            parentKey: parentKey,
            kind: .comboPopup(rawId: rawId, anchor: state.anchor, minWidth: state.minWidth, maxHeight: state.maxHeight),
            content: content
        ))
    }

    /// Whether the window or modal dialog being rendered has the keyboard focus.
    var isRenderingFocusedWindow: Bool {
        guard let host, let key = currentRenderingWindowKey ?? currentRenderingOverlayKey else { return false }
        return computeWindowActiveState(windowKey: key, host: host)
    }

    /// Enqueues a native non-activating tooltip popup. Only `Tooltip` calls this.
    /// - Parameter item: Identifies what the tooltip is for. Moving to another item opens a new popup,
    ///   because an open Wayland popup can't always be moved.
    func enqueueTooltip(item: String, anchor: ImVec2, content: @escaping () -> Void) {
        guard isEnabled, let parentKey = currentRenderingWindowKey else { return }
        guard activePopups.isEmpty else { return } // Don't show tooltips over open menus
        activeTooltipThisFrame = true
        // A window shows one tooltip at a time, and may render twice per frame while it resizes.
        let prefix = "__tooltip::\(parentKey)::"
        guard !queuedOverlays.contains(where: { $0.overlayKey.hasPrefix(prefix) }) else { return }
        let key = prefix + item
        queuedOverlays.append(QueuedOverlay(
            overlayKey: key,
            parentKey: parentKey,
            kind: .tooltip(anchor: anchor),
            content: content
        ))
    }

    /// Opens a native transient modal dialog owned by the currently rendering window (`OpenPopupTrigger`).
    public func openModal(name: String) {
        guard isEnabled, let parentKey = currentRenderingWindowKey else { return }
        let modalKey = makeModalKey(parentKey: parentKey, name: name)
        openModals[modalKey] = parentKey
    }

    /// Returns whether a native modal dialog is open for the currently rendering window.
    public func isModalOpen(name: String) -> Bool {
        guard isEnabled, let parentKey = currentRenderingWindowKey else { return false }
        let modalKey = makeModalKey(parentKey: parentKey, name: name)
        return openModals[modalKey] != nil
    }

    /// Enqueues a `PopupModal`'s content to render in its own native transient/modal child window.
    public func enqueueModal(
        name: String,
        open: Binding<Bool>?,
        size: ImVec2?,
        sizeCond: ImGuiCond,
        constraints: (min: ImVec2, max: ImVec2)?,
        contentSize: ImVec2? = nil,
        styleOverrides: [WindowStyleOverride] = [],
        flags: Int32,
        content: @escaping () -> Void
    ) {
        guard isEnabled, let parentKey = currentRenderingWindowKey else { return }
        let modalKey = makeModalKey(parentKey: parentKey, name: name)
        guard openModals[modalKey] != nil else { return }
        queuedOverlays.append(QueuedOverlay(
            overlayKey: modalKey,
            parentKey: parentKey,
            kind: .modal(
                name: name,
                open: open,
                size: size,
                sizeCond: sizeCond,
                constraints: constraints,
                contentSize: contentSize,
                styleOverrides: styleOverrides,
                flags: flags
            ),
            content: content
        ))
    }

    /// Closes the currently rendering native popup or modal (called by `CloseCurrentPopup`).
    public func closeCurrentOverlay() {
        guard let key = currentRenderingOverlayKey else { return }
        if let popup = activePopups.removeValue(forKey: key) {
            restoreFocusToParent(popup.parentKey)
        }
        if let parentKey = openModals.removeValue(forKey: key) {
            restoreFocusToParent(parentKey)
        }
    }

    /// Whether the overlay being rendered is a menu or combo popup, not a modal dialog.
    public var isRenderingPopup: Bool {
        currentRenderingOverlayKey.map { activePopups[$0] != nil } ?? false
    }

    private func restoreFocusToParent(_ parentKey: String) {
        if !hasFocusRequest, windows[parentKey] != nil {
            pendingFocusKey = parentKey
        }
    }

    /// Returns the overlay key of the active menu/combo popup owned by `parentKey`, if any.
    public func activePopupKey(forParentKey parentKey: String) -> String? {
        activePopups.values.first(where: { $0.parentKey == parentKey })?.popupKey
    }

    /// Dismisses all open menu/combo popups (e.g. when user clicks outside the popup window).
    /// - Parameter recordForToggleSuppression: When `true` (mouse-down / focus-change dismissal),
    ///   records the dismissed popup keys so a toggle button that owns the popup won't reopen
    ///   it on the matching mouse-up release.
    public func dismissAllPopups(recordForToggleSuppression: Bool = false) {
        if recordForToggleSuppression {
            if !activePopups.isEmpty {
                dismissedPopupKeysOnMouseDown.formUnion(activePopups.keys)
            }
        } else {
            dismissedPopupKeysOnMouseDown.removeAll()
        }
        activePopups.removeAll()
    }

    /// Dismisses all open native modal dialogs (used by automated UI test/capture drivers).
    public func dismissAllModals() {
        openModals.removeAll()
    }

    /// Returns true if any non-tooltip menu/combo popup is currently open.
    public var hasOpenMenuOrComboPopup: Bool {
        !activePopups.isEmpty
    }

    /// Checks whether the given window handle key is one of the currently open menu/combo popups.
    public func isMenuOrComboPopup(windowKey: String) -> Bool {
        activePopups[windowKey] != nil
    }

    // MARK: - Overlay Rendering

    private func renderOverlay(_ overlay: QueuedOverlay, host: NativeWindowHost) {
        guard let sharedFontAtlas else { return }

        switch overlay.kind {
        case .menuPopup(_, let anchor, let pivotX, let padding):
            renderPopupOverlay(
                overlayKey: overlay.overlayKey,
                parentKey: overlay.parentKey,
                anchor: anchor,
                pivotX: pivotX,
                padding: padding,
                isCombo: false,
                isTooltip: false,
                minWidth: 0,
                maxHeight: 600,
                content: overlay.content,
                host: host,
                sharedFontAtlas: sharedFontAtlas
            )

        case .comboPopup(_, let anchor, let minWidth, let maxHeight):
            renderPopupOverlay(
                overlayKey: overlay.overlayKey,
                parentKey: overlay.parentKey,
                anchor: anchor,
                isCombo: true,
                isTooltip: false,
                minWidth: minWidth,
                maxHeight: maxHeight,
                content: overlay.content,
                host: host,
                sharedFontAtlas: sharedFontAtlas
            )

        case .tooltip(let anchor):
            renderPopupOverlay(
                overlayKey: overlay.overlayKey,
                parentKey: overlay.parentKey,
                anchor: anchor,
                isCombo: false,
                isTooltip: true,
                minWidth: 0,
                maxHeight: 300,
                content: overlay.content,
                host: host,
                sharedFontAtlas: sharedFontAtlas
            )

        case .modal(let name, let open, let size, let sizeCond, let constraints, let contentSize, let styleOverrides, let flags):
            renderModalOverlay(
                overlayKey: overlay.overlayKey,
                parentKey: overlay.parentKey,
                name: name,
                open: open,
                size: size,
                sizeCond: sizeCond,
                constraints: constraints,
                contentSize: contentSize,
                styleOverrides: styleOverrides,
                flags: flags,
                content: overlay.content,
                host: host,
                sharedFontAtlas: sharedFontAtlas
            )
        }
    }

    private func renderPopupOverlay(
        overlayKey: String,
        parentKey: String,
        anchor: ImVec2,
        pivotX: Float = 0,
        padding: ImVec2? = nil,
        isCombo: Bool,
        isTooltip: Bool,
        minWidth: Float,
        maxHeight: Float,
        content: () -> Void,
        host: NativeWindowHost,
        sharedFontAtlas: UnsafeMutablePointer<ImFontAtlas>
    ) {
        func origin(width: Float) -> ImVec2 { ImVec2(anchor.x - width * pivotX, anchor.y) }

        let managed: ManagedWindow
        if let existing = overlays[overlayKey] {
            managed = existing
        } else {
            let initSize = ImVec2(max(minWidth, 160), 60)
            guard let handle = host.createPopupWindow(
                key: overlayKey,
                parentKey: parentKey,
                relativeAnchor: origin(width: initSize.x),
                initialSize: initSize,
                isTooltip: isTooltip,
                sharedFontAtlas: sharedFontAtlas
            ) else {
                return
            }
            let created = ManagedWindow(handle: handle)
            created.parentKey = parentKey
            created.isAutoResized = true
            overlays[overlayKey] = created
            managed = created
        }

        managed.seenThisFrame = true
        let handle = managed.handle

        // Render with immediate auto-size settle pass whenever popup content size changes.
        var shouldClosePopup = false

        for pass in 0..<2 {
            ImGui.SetCurrentContext(handle.imguiContext)
            let gen = CImGui_GetPlatinumSchemeGeneration()
            if managed.schemeGeneration != gen {
                CImGui_ApplyCurrentPlatinumColorScheme()
                managed.schemeGeneration = gen
            }
            CImGui_SetAppFocused(true)

            guard host.beginWindowFrame(handle) else { return }
            ImGui.NewFrame()

            let prevOverlayKey = currentRenderingOverlayKey
            currentRenderingOverlayKey = overlayKey

            var measuredSize = handle.currentSize

            if isTooltip {
                ImGui.SetNextWindowPos(ImVec2(0, 0), Int32(ImGuiCond_Always.rawValue), ImVec2(0, 0))
                let tipFlags = Int32(
                    ImGuiWindowFlags_Tooltip.rawValue |
                    ImGuiWindowFlags_AlwaysAutoResize.rawValue |
                    ImGuiWindowFlags_NoTitleBar.rawValue |
                    ImGuiWindowFlags_NoResize.rawValue |
                    ImGuiWindowFlags_NoMove.rawValue |
                    ImGuiWindowFlags_NoSavedSettings.rawValue |
                    ImGuiWindowFlags_NoInputs.rawValue
                )
                Tooltip.withWindowStyle {
                    if ImGui.Begin("##native_tooltip", nil, tipFlags) {
                        content()
                        measuredSize = CImGui_GetCurrentWindowIdealSize()
                    }
                    ImGui.End()
                }
            } else if isCombo {
                let comboPopupId = "##Combo_00"
                if CImGui_BeginNativeComboPopup(comboPopupId, minWidth, maxHeight) {
                    if CImGui_IsCancelKeyPressed() {
                        ImGui.CloseCurrentPopup()
                        shouldClosePopup = true
                    }
                    content()
                    measuredSize = CImGui_GetCurrentWindowIdealSize()
                    if ImGui.IsAnyItemHovered() && ImGui.IsMouseReleased(0) {
                        shouldClosePopup = true
                    }
                    CImGui_EndNativeComboPopup()
                    if !ImGui.IsPopupOpen(comboPopupId, 0) {
                        shouldClosePopup = true
                    }
                } else {
                    shouldClosePopup = true
                }
            } else {
                // Menu popup: use real ImGui.OpenPopup + BeginPopup so Platinum MDEF 0 borders,
                // MenuItem highlighting, checkmarks, separators, and CloseCurrentPopup all work identically!
                let popupWindowId = "##native_menu"
                if !ImGui.IsPopupOpen(popupWindowId, 0) {
                    ImGui.OpenPopup(popupWindowId, 0)
                }
                ImGui.SetNextWindowPos(ImVec2(0, 0), Int32(ImGuiCond_Always.rawValue), ImVec2(0, 0))
                let menuFlags = Int32(
                    ImGuiWindowFlags_AlwaysAutoResize.rawValue |
                    ImGuiWindowFlags_NoTitleBar.rawValue |
                    ImGuiWindowFlags_NoResize.rawValue |
                    ImGuiWindowFlags_NoMove.rawValue |
                    ImGuiWindowFlags_NoSavedSettings.rawValue
                )
                if let padding {
                    CImGui_SetNextPopupPadding(padding)
                }
                if ImGui.BeginPopup(popupWindowId, menuFlags) {
                    if CImGui_IsCancelKeyPressed() {
                        ImGui.CloseCurrentPopup()
                        shouldClosePopup = true
                    }
                    content()
                    measuredSize = CImGui_GetCurrentWindowIdealSize()
                    ImGui.EndPopup()
                    if !ImGui.IsPopupOpen(popupWindowId, 0) {
                        shouldClosePopup = true
                    }
                } else {
                    shouldClosePopup = true
                }
            }

            currentRenderingOverlayKey = prevOverlayKey

            ImGui.Render()

            let targetW = max(isCombo ? minWidth : 40.0, measuredSize.x.rounded())
            let targetH = max(20.0, min(maxHeight, measuredSize.y.rounded()))
            let sizeChanged = abs(handle.currentSize.x - targetW) > 1.5 || abs(handle.currentSize.y - targetH) > 1.5

            if !(pass == 0 && sizeChanged) {
                host.endWindowFrameAndPresent(handle)
            }

            if sizeChanged {
                host.repositionPopup(handle, parentKey: parentKey, relativeAnchor: origin(width: targetW), size: ImVec2(targetW, targetH))
            }

            if !sizeChanged {
                break
            }
        }

        if !handle.isVisible {
            host.repositionPopup(handle, parentKey: parentKey, relativeAnchor: origin(width: handle.currentSize.x), size: handle.currentSize)
            host.showWindow(handle, focus: !isTooltip)
        }

        if shouldClosePopup {
            if let closed = activePopups.removeValue(forKey: overlayKey) {
                restoreFocusToParent(closed.parentKey)
            }
        }
    }

    private func renderModalOverlay(
        overlayKey: String,
        parentKey: String,
        name: String,
        open: Binding<Bool>?,
        size: ImVec2?,
        sizeCond: ImGuiCond,
        constraints: (min: ImVec2, max: ImVec2)?,
        contentSize: ImVec2?,
        styleOverrides: [WindowStyleOverride],
        flags: Int32,
        content: () -> Void,
        host: NativeWindowHost,
        sharedFontAtlas: UnsafeMutablePointer<ImFontAtlas>
    ) {
        let identity = NativeWindowIdentity.parse(name)
        let displayTitle = identity.title.isEmpty ? name : identity.title
        let isAutoResized = (flags & Int32(ImGuiWindowFlags_AlwaysAutoResize.rawValue)) != 0
        let isNoResize = (flags & Int32(ImGuiWindowFlags_NoResize.rawValue)) != 0
        let isResizable = !isNoResize && !isAutoResized
        let hasCloseButton = (open != nil)

        let managed: ManagedWindow
        let isNew: Bool
        if let existing = overlays[overlayKey] {
            managed = existing
            isNew = false
        } else {
            let initW = max(260, (size?.x ?? 340).rounded())
            let initH = max(120, (size?.y ?? 160).rounded())
            let winConstraints = WindowSizeConstraints.compute(
                isResizable: isResizable,
                currentWidth: initW,
                currentHeight: initH,
                requestedMin: constraints.map { (width: $0.min.x, height: $0.min.y) },
                requestedMax: constraints.map { (width: $0.max.x, height: $0.max.y) },
                isCollapsed: false
            )
            guard let handle = host.createWindow(
                key: overlayKey,
                title: displayTitle,
                initialSize: ImVec2(initW, initH),
                initialPosition: nil,
                constraints: winConstraints,
                isPalette: false,
                isModal: true,
                parentKey: parentKey,
                sharedFontAtlas: sharedFontAtlas
            ) else {
                return
            }
            let created = ManagedWindow(handle: handle)
            created.parentKey = parentKey
            created.isModal = true
            created.isAutoResized = isAutoResized
            created.isResizable = isResizable
            overlays[overlayKey] = created
            managed = created
            isNew = true
        }

        managed.seenThisFrame = true
        let handle = managed.handle

        if handle.pendingOSClose {
            handle.pendingOSClose = false
            open?.value = false
            if open?.value != true {
                openModals.removeValue(forKey: overlayKey)
                restoreFocusToParent(parentKey)
                return
            }
        }

        let maxPasses = (isNew && isAutoResized) ? 2 : 1
        for pass in 0..<maxPasses {
            ImGui.SetCurrentContext(handle.imguiContext)
            let gen = CImGui_GetPlatinumSchemeGeneration()
            if managed.schemeGeneration != gen {
                CImGui_ApplyCurrentPlatinumColorScheme()
                managed.schemeGeneration = gen
            }
            CImGui_SetAppFocused(host.isAppActive)
            ImGuiBootstrap.applyFrameEnvironmentOverrides()

            guard host.beginWindowFrame(handle) else { return }
            ImGui.NewFrame()

            for ov in styleOverrides {
                ov.push()
            }

            ImGui.SetNextWindowPos(ImVec2(0, 0), Int32(ImGuiCond_Always.rawValue), ImVec2(0, 0))
            if isAutoResized {
                if let size, size.x > 16 {
                    ImGui.SetNextWindowSize(ImVec2(size.x, 0), Int32(ImGuiCond_Always.rawValue))
                }
            } else {
                ImGui.SetNextWindowSize(handle.currentSize, Int32(ImGuiCond_Always.rawValue))
            }
            if let contentSize {
                ImGui.SetNextWindowContentSize(contentSize)
            }

            let effectiveFlags = flags
                | Int32(ImGuiWindowFlags_NoMove.rawValue)
                | Int32(ImGuiWindowFlags_NoCollapse.rawValue)
                | Int32(ImGuiWindowFlags_NoSavedSettings.rawValue)

            let prevOverlayKey = currentRenderingOverlayKey
            currentRenderingOverlayKey = overlayKey

            let visible: Bool
            var modalStillOpen = true
            if let open {
                visible = open.withUnsafeMutablePointer { ptr in
                    let res = ImGui.Begin(name, ptr, effectiveFlags)
                    modalStillOpen = ptr.pointee
                    return res
                }
                if !modalStillOpen {
                    openModals.removeValue(forKey: overlayKey)
                    restoreFocusToParent(parentKey)
                }
            } else {
                visible = ImGui.Begin(name, nil, effectiveFlags)
            }

            var measuredSize = ImGui.GetWindowSize()
            let measuredTitleBarH = CImGui_GetCurrentWindowTitleBarHeight()

            if visible {
                content()
                if isAutoResized {
                    measuredSize = CImGui_GetCurrentWindowIdealSize()
                }
            }
            ImGui.End()

            for ov in styleOverrides.reversed() {
                ov.pop()
            }

            currentRenderingOverlayKey = prevOverlayKey
            ImGui.Render()

            let fixedW = (size?.x ?? 0) > 16 ? size!.x : 0
            let targetW = max(160, (fixedW > 0 ? fixedW : measuredSize.x).rounded())
            let targetH = max(60, measuredSize.y.rounded())
            let sizeChanged = isAutoResized
                && (abs(handle.currentSize.x - targetW) > 1.5 || abs(handle.currentSize.y - targetH) > 1.5)

            if !(pass == 0 && maxPasses > 1 && sizeChanged) {
                host.endWindowFrameAndPresent(handle)
            }

            if sizeChanged {
                host.resizeWindow(handle, size: ImVec2(targetW, targetH), keepTopAnchored: true)
            }

            let winConstraints = WindowSizeConstraints.compute(
                isResizable: isResizable,
                currentWidth: handle.currentSize.x,
                currentHeight: handle.currentSize.y,
                requestedMin: constraints.map { (width: $0.min.x, height: $0.min.y) },
                requestedMax: constraints.map { (width: $0.max.x, height: $0.max.y) },
                isCollapsed: false
            )
            let metrics = PlatinumHitTest.Metrics(
                windowWidth: handle.currentSize.x,
                windowHeight: handle.currentSize.y,
                titleBarHeight: measuredTitleBarH,
                hasTitleBar: true,
                hasCloseButton: hasCloseButton,
                hasCollapseButton: false,
                isResizable: isResizable,
                isCollapsed: false,
                isActive: host.isAppActive
            )
            host.updateWindowMetadata(
                handle,
                title: displayTitle,
                constraints: winConstraints,
                hitTestMetrics: metrics,
                isModal: true,
                parentKey: parentKey
            )

            if !sizeChanged || pass == maxPasses - 1 {
                break
            }
        }

        if !handle.isVisible {
            host.showWindow(handle, focus: true)
        }
    }

    // MARK: - Window Control Helpers (Focus, Position, Collapse, Edit Menu, Snapshots)

    /// Focuses a managed native window by ImGui name (e.g. `"###settings"` or `"Settings###settings"`).
    public func focusWindow(named name: String) {
        let key = NativeWindowIdentity.parse(name).key
        hasFocusRequest = true
        if let managed = windows[key], let host {
            pendingFocusKey = nil
            host.focusWindow(managed.handle)
            lastFocusedWindowKey = key
        } else {
            pendingFocusKey = key
        }
    }

    // MARK: - Modal Dialogs

    /// The dialog inside the window `parentKey` that is on screen, if there is one.
    private func visibleModal(of parentKey: String) -> ManagedWindow? {
        openModals.lazy.filter { $0.value == parentKey }
            .compactMap { self.overlays[$0.key] }
            .first { $0.handle.isVisible }
    }

    /// Whether a dialog of the window `key` is open, so that the window takes no clicks and keys.
    public func isBlockedByModal(windowKey key: String) -> Bool { visibleModal(of: key) != nil }

    /// Brings the dialog that blocks the window `key` to the front.
    /// - Returns: `false` if nothing blocks the window.
    @discardableResult
    public func focusModal(blocking key: String) -> Bool {
        guard let modal = visibleModal(of: key) else { return false }
        host?.focusWindow(modal.handle)
        return true
    }

    /// Moves a managed native window to `(x, y)` (effective on macOS & X11; recorded for snapshots on all platforms).
    public func setWindowPosition(named name: String, x: Float, y: Float) {
        let key = NativeWindowIdentity.parse(name).key
        let pos = ImVec2(x, y)
        if let managed = windows[key], let host {
            host.setWindowPosition(managed.handle, x: x, y: y)
        } else {
            pendingPositions[key] = pos
        }
    }

    /// Sets the collapsed (WindowShade) state of a managed native window.
    public func setWindowCollapsed(named name: String, collapsed: Bool) {
        let key = NativeWindowIdentity.parse(name).key
        if let managed = windows[key] {
            managed.pendingCollapsed = collapsed
        } else {
            pendingCollapseStates[key] = collapsed
        }
    }

    /// Brings all visible native windows to the front.
    public func bringAllToFront() {
        host?.bringAllToFront()
    }

    /// Schedules an offscreen composited snapshot of managed native windows (and open child popups).
    public func requestSnapshot(to url: URL, focusedOnly: Bool = false, completion: (() -> Void)? = nil) {
        pendingSnapshots.append((url, focusedOnly, completion))
    }

    /// Returns whether the currently focused native window's `ImGuiContext` has an active text input.
    public var isFocusedWindowWantTextInput: Bool {
        guard isEnabled, let targetCtx = focusedOrLastContext else { return false }
        let prev = ImGui.GetCurrentContext()
        ImGui.SetCurrentContext(targetCtx)
        let result = ImGui.GetIO().pointee.WantTextInput
        ImGui.SetCurrentContext(prev)
        return result
    }

    /// Forwards a Cmd+X/C/V/A text editing shortcut into the currently focused native window's `ImGuiContext`.
    public func sendTextEditShortcutToFocusedWindow(_ key: ImGuiKey) {
        guard isEnabled, let targetCtx = focusedOrLastContext else { return }
        let prev = ImGui.GetCurrentContext()
        ImGui.SetCurrentContext(targetCtx)
        CImGui_SendTextEditShortcut(key)
        ImGui.SetCurrentContext(prev)
    }

    /// Injects a synthetic key press into the currently focused native window's `ImGuiContext`
    /// (used by keyboard QA screenshot captures and automated UI tests).
    public func injectKeyPressToFocusedWindow(_ key: ImGuiKey, shift: Bool = false, command: Bool = false) {
        guard isEnabled, let targetCtx = focusedOrLastContext else { return }
        let prev = ImGui.GetCurrentContext()
        ImGui.SetCurrentContext(targetCtx)
        CImGui_InjectKeyPress(key, shift, command)
        ImGui.SetCurrentContext(prev)
    }

    private var focusedOrLastContext: OpaquePointer? {
        if let focusedKey = host?.focusedWindowKey {
            if let overlay = overlays[focusedKey] { return overlay.handle.imguiContext }
            if let win = windows[focusedKey] { return win.handle.imguiContext }
        }
        if let lastKey = lastFocusedWindowKey, let win = windows[lastKey] {
            return win.handle.imguiContext
        }
        return nil
    }

    /// Helper for platform hosts to look up a managed window handle by key.
    public func handle(forKey key: String) -> NativeWindowHandle? {
        windows[key]?.handle ?? overlays[key]?.handle
    }
}
