#if os(macOS)
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Metal
import QuartzCore
import UniformTypeIdentifiers
import CImGui

// MARK: - Borderless Platinum NSWindow

final class PlatinumNSWindow: NSWindow {
    var isPopupWindow: Bool = false
    var isTooltipWindow: Bool = false
    var isPaletteWindow: Bool = false

    override var canBecomeKey: Bool {
        !isTooltipWindow
    }

    override var canBecomeMain: Bool {
        !isPopupWindow && !isTooltipWindow && !isPaletteWindow
    }
}

// MARK: - Layer-Backed CAMetalLayer View

/// Layer-backed `NSView` owning a `CAMetalLayer` directly (matching upstream Dear ImGui's
/// Metal multi-viewport backend). Acquiring drawables via `metalLayer.nextDrawable()` only
/// on presentation avoids `MTKView`'s cached `currentDrawable` staying stuck at the
/// pre-settle window size when driven outside `-[MTKView draw]`.
@MainActor
final class PlatinumMetalView: NSView {
    let metalLayer: CAMetalLayer

    init(frame: NSRect, device: MTLDevice) {
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.displaySyncEnabled = false
        layer.isOpaque = true
        self.metalLayer = layer
        super.init(frame: frame)
        self.wantsLayer = true
        self.layerContentsRedrawPolicy = .duringViewResize
        syncMetalLayerSize()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func makeBackingLayer() -> CALayer {
        metalLayer
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncMetalLayerSize()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncMetalLayerSize()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncMetalLayerSize()
    }

    func syncMetalLayerSize() {
        let scale = max(1.0, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1.0)
        if metalLayer.contentsScale != scale {
            metalLayer.contentsScale = scale
        }
        let targetW = max(1.0, (bounds.size.width * scale).rounded())
        let targetH = max(1.0, (bounds.size.height * scale).rounded())
        let wantSize = CGSize(width: targetW, height: targetH)
        if metalLayer.drawableSize != wantSize {
            metalLayer.drawableSize = wantSize
        }
    }
}

// MARK: - macOS Window Handle

@MainActor
final class MacNativeWindowHandle: NativeWindowHandle {
    let window: PlatinumNSWindow
    let metalView: PlatinumMetalView
    let windowDelegate: MacWindowDelegate
    let renderPassDescriptor = MTLRenderPassDescriptor()
    var constraints: WindowSizeConstraints
    var isModalWindow: Bool
    var isPaletteWindow: Bool
    var hasPresentedFirstFrame: Bool = false

    init(
        key: String,
        title: String,
        imguiContext: OpaquePointer,
        window: PlatinumNSWindow,
        metalView: PlatinumMetalView,
        windowDelegate: MacWindowDelegate,
        initialSize: ImVec2,
        constraints: WindowSizeConstraints,
        isPopup: Bool,
        isTooltip: Bool,
        isPalette: Bool,
        isModal: Bool,
        parentKey: String?
    ) {
        self.window = window
        self.metalView = metalView
        self.windowDelegate = windowDelegate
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

@MainActor
final class MacWindowDelegate: NSObject, NSWindowDelegate {
    weak var host: MacNativeWindowHost?
    let windowKey: String

    init(host: MacNativeWindowHost, windowKey: String) {
        self.host = host
        self.windowKey = windowKey
    }

    func windowDidBecomeKey(_ notification: Notification) {
        host?.handleWindowDidBecomeKey(windowKey)
    }

    func windowDidResignKey(_ notification: Notification) {
        host?.handleWindowDidResignKey(windowKey)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let handle = host?.handle(forKey: windowKey) {
            handle.pendingOSClose = true
        }
        return false
    }

    func windowDidResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let handle = host?.handle(forKey: windowKey) else { return }
        let bounds = window.contentView?.bounds.size ?? window.frame.size
        handle.currentSize = ImVec2(Float(bounds.width), Float(bounds.height))
        handle.metalView.syncMetalLayerSize()
        window.invalidateShadow()
    }
}

// MARK: - MacNativeWindowHost

/// Native macOS AppKit + Metal multi-window host.
/// Each top-level Platinum window and overflowing child popup owns a real borderless `NSWindow`
/// with native macOS shadow, a `CAMetalLayer`-backed view, and its own `ImGuiContext` sharing
/// one `ImFontAtlas` and one `MTLDevice` / `MTLCommandQueue`.
@MainActor
final class MacNativeWindowHost: NativeWindowHost {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let dpiScale: Float

    private var handlesByKey: [String: MacNativeWindowHandle] = [:]
    private var handlesByViewPtr: [UnsafeRawPointer: MacNativeWindowHandle] = [:]
    private var cascadeIndex: Int = 0
    private var appActiveState: Bool = true
    private var activeObserver: NSObjectProtocol?
    private var resignObserver: NSObjectProtocol?

    /// Active host reference used by the C pre-handle event callback.
    private static weak var activeHost: MacNativeWindowHost?

    private(set) var focusedWindowKey: String?

    var isAppActive: Bool {
        if ProcessInfo.processInfo.environment["AFTERTALK_CAPTURE_DIR"]?.isEmpty == false {
            return true
        }
        return appActiveState
    }

    init(device: MTLDevice, commandQueue: MTLCommandQueue, dpiScale: Float) {
        self.device = device
        self.commandQueue = commandQueue
        self.dpiScale = dpiScale
        Self.activeHost = self

        let nc = NotificationCenter.default
        activeObserver = nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.appActiveState = true
            }
        }
        resignObserver = nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.appActiveState = false
            }
        }

        ImGui_ImplOSX_Bridge_SetPreHandleEventCallback { eventPtr, viewPtr in
            guard let eventPtr, let viewPtr else { return false }
            return MainActor.assumeIsolated {
                guard let host = MacNativeWindowHost.activeHost else { return false }
                let event = Unmanaged<NSEvent>.fromOpaque(eventPtr).takeUnretainedValue()
                return host.preHandleEvent(event, viewPtr: UnsafeRawPointer(viewPtr))
            }
        }
    }

    func shutdown() {
        let nc = NotificationCenter.default
        if let activeObserver { nc.removeObserver(activeObserver) }
        if let resignObserver { nc.removeObserver(resignObserver) }
        activeObserver = nil
        resignObserver = nil
        ImGui_ImplOSX_Bridge_SetPreHandleEventCallback(nil)
        if Self.activeHost === self {
            Self.activeHost = nil
        }
    }

    func handle(forKey key: String) -> MacNativeWindowHandle? {
        handlesByKey[key]
    }

    // MARK: - Focus Tracking

    fileprivate func handleWindowDidBecomeKey(_ key: String) {
        focusedWindowKey = key
        // Keep KeyEventResponder (added as subview of metalView by ImGui_ImplOSX_Init)
        // as firstResponder so Tab, Shift-Tab, arrows, Return, Space, Escape, Cmd+.,
        // and type-ahead characters always reach ImGui cleanly.
        if let handle = handlesByKey[key],
           let responder = handle.metalView.subviews.first,
           handle.window.firstResponder !== responder {
            handle.window.makeFirstResponder(responder)
        }
    }

    fileprivate func handleWindowDidResignKey(_ key: String) {
        if focusedWindowKey == key {
            focusedWindowKey = nil
        }
    }

    // MARK: - Coordinate Helpers

    private var primaryScreenHeight: CGFloat {
        NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 900.0
    }

    private func appKitFrame(topLeftX: Float, topLeftY: Float, width: Float, height: Float) -> NSRect {
        let screenH = primaryScreenHeight
        let y = screenH - CGFloat(topLeftY) - CGFloat(height)
        return NSRect(x: CGFloat(topLeftX), y: y, width: CGFloat(width), height: CGFloat(height))
    }

    private func topLeftPosition(of window: NSWindow) -> ImVec2 {
        let frame = window.frame
        let screenH = primaryScreenHeight
        let topY = screenH - frame.origin.y - frame.size.height
        return ImVec2(Float(frame.origin.x), Float(topY))
    }

    private func computeDefaultRect(width: Float, height: Float, parentKey: String?, isModal: Bool) -> NSRect {
        if isModal, let parentKey, let parentHandle = handlesByKey[parentKey] {
            let pFrame = parentHandle.window.frame
            let x = (pFrame.midX - CGFloat(width) * 0.5).rounded()
            let y = (pFrame.midY - CGFloat(height) * 0.5).rounded()
            return NSRect(x: x, y: y, width: CGFloat(width), height: CGFloat(height))
        }
        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let offset = CGFloat((cascadeIndex % 8) * 26)
        cascadeIndex += 1
        let x = (visible.midX - CGFloat(width) * 0.5 + offset - 60).rounded()
        let y = (visible.midY - CGFloat(height) * 0.5 - offset + 40).rounded()
        return NSRect(x: x, y: y, width: CGFloat(width), height: CGFloat(height))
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
        sharedFontAtlas: UnsafeMutablePointer<ImFontAtlas>,
        iniFilename: UnsafePointer<CChar>?
    ) -> NativeWindowHandle? {
        let rect: NSRect
        if let initialPosition {
            rect = appKitFrame(topLeftX: initialPosition.x, topLeftY: initialPosition.y, width: initialSize.x, height: initialSize.y)
        } else {
            rect = computeDefaultRect(width: initialSize.x, height: initialSize.y, parentKey: parentKey, isModal: isModal)
        }

        let window = PlatinumNSWindow(
            contentRect: rect,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.isOpaque = true
        window.hasShadow = true
        window.backgroundColor = .clear
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        window.isPaletteWindow = isPalette
        window.collectionBehavior = [.managed, .participatesInCycle]
        if isPalette {
            window.level = .floating
        }

        let metalView = PlatinumMetalView(frame: NSRect(origin: .zero, size: rect.size), device: device)
        metalView.autoresizingMask = [.width, .height]
        window.contentView = metalView
        metalView.syncMetalLayerSize()

        let delegate = MacWindowDelegate(host: self, windowKey: key)
        window.delegate = delegate

        // Create dedicated ImGuiContext sharing the single ImFontAtlas.
        let prevCtx = ImGui.GetCurrentContext()
        guard let ctx = ImGuiBootstrap.configureContext(
            dpiScale: dpiScale,
            showsMainWindow: false,
            sharedFontAtlas: sharedFontAtlas,
            nativeWindowMode: true,
            iniFilename: iniFilename
        ) else {
            ImGui.SetCurrentContext(prevCtx)
            return nil
        }

        ImGui_ImplMetal_Bridge_Init(Unmanaged.passUnretained(device).toOpaque())
        ImGui_ImplOSX_Bridge_Init(Unmanaged.passUnretained(metalView).toOpaque())
        ImGui.SetCurrentContext(prevCtx)

        let handle = MacNativeWindowHandle(
            key: key,
            title: title,
            imguiContext: ctx,
            window: window,
            metalView: metalView,
            windowDelegate: delegate,
            initialSize: initialSize,
            constraints: constraints,
            isPopup: false,
            isTooltip: false,
            isPalette: isPalette,
            isModal: isModal,
            parentKey: parentKey
        )

        handlesByKey[key] = handle
        handlesByViewPtr[UnsafeRawPointer(Unmanaged.passUnretained(metalView).toOpaque())] = handle
        return handle
    }

    func createPopupWindow(
        key: String,
        parentKey: String,
        relativeAnchor: ImVec2,
        initialSize: ImVec2,
        isTooltip: Bool,
        sharedFontAtlas: UnsafeMutablePointer<ImFontAtlas>
    ) -> NativeWindowHandle? {
        let rect = computePopupRect(parentKey: parentKey, relativeAnchor: relativeAnchor, size: initialSize)

        let window = PlatinumNSWindow(
            contentRect: rect,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.title = ""
        window.isOpaque = true
        window.hasShadow = true
        window.backgroundColor = .clear
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        window.isPopupWindow = true
        window.isTooltipWindow = isTooltip
        window.ignoresMouseEvents = isTooltip
        window.level = .popUpMenu

        let metalView = PlatinumMetalView(frame: NSRect(origin: .zero, size: rect.size), device: device)
        metalView.autoresizingMask = [.width, .height]
        window.contentView = metalView
        metalView.syncMetalLayerSize()

        let delegate = MacWindowDelegate(host: self, windowKey: key)
        window.delegate = delegate

        let prevCtx = ImGui.GetCurrentContext()
        guard let ctx = ImGuiBootstrap.configureContext(
            dpiScale: dpiScale,
            showsMainWindow: false,
            sharedFontAtlas: sharedFontAtlas,
            nativeWindowMode: true,
            iniFilename: nil
        ) else {
            ImGui.SetCurrentContext(prevCtx)
            return nil
        }

        ImGui_ImplMetal_Bridge_Init(Unmanaged.passUnretained(device).toOpaque())
        ImGui_ImplOSX_Bridge_Init(Unmanaged.passUnretained(metalView).toOpaque())
        ImGui.SetCurrentContext(prevCtx)

        let constraints = WindowSizeConstraints.compute(
            isResizable: false,
            currentWidth: initialSize.x,
            currentHeight: initialSize.y
        )
        let handle = MacNativeWindowHandle(
            key: key,
            title: "",
            imguiContext: ctx,
            window: window,
            metalView: metalView,
            windowDelegate: delegate,
            initialSize: initialSize,
            constraints: constraints,
            isPopup: true,
            isTooltip: isTooltip,
            isPalette: false,
            isModal: false,
            parentKey: parentKey
        )

        handlesByKey[key] = handle
        handlesByViewPtr[UnsafeRawPointer(Unmanaged.passUnretained(metalView).toOpaque())] = handle
        return handle
    }

    func destroyWindow(_ handle: NativeWindowHandle) {
        guard let mac = handle as? MacNativeWindowHandle else { return }

        handlesByKey.removeValue(forKey: mac.key)
        handlesByViewPtr.removeValue(forKey: UnsafeRawPointer(Unmanaged.passUnretained(mac.metalView).toOpaque()))
        if focusedWindowKey == mac.key {
            focusedWindowKey = nil
        }

        let prevCtx = ImGui.GetCurrentContext()
        ImGui.SetCurrentContext(mac.imguiContext)
        ImGui_ImplOSX_Bridge_Shutdown()
        ImGui_ImplMetal_Bridge_Shutdown()
        ImGui.DestroyContext(mac.imguiContext)
        if prevCtx != mac.imguiContext {
            ImGui.SetCurrentContext(prevCtx)
        } else {
            ImGui.SetCurrentContext(nil)
        }

        if let parent = mac.window.parent {
            parent.removeChildWindow(mac.window)
        }
        mac.window.delegate = nil
        mac.window.orderOut(nil)
        mac.window.contentView = nil
        mac.window.close()
        mac.isVisible = false
    }

    func beginWindowFrame(_ handle: NativeWindowHandle) -> Bool {
        guard let mac = handle as? MacNativeWindowHandle else { return false }
        let bounds = mac.metalView.bounds.size
        if bounds.width > 0, bounds.height > 0 {
            mac.currentSize = ImVec2(Float(bounds.width), Float(bounds.height))
        }

        // Only pass a format-compatible descriptor to ImGui_ImplMetal_NewFrame here;
        // acquire CAMetalDrawable exclusively in endWindowFrameAndPresent() so settle
        // pre-passes never acquire or cache a drawable at the pre-resize dimensions.
        guard let rpd = makePipelineRenderPassDescriptor() else { return false }

        ImGui_ImplMetal_Bridge_NewFrame(Unmanaged.passUnretained(rpd).toOpaque())
        ImGui_ImplOSX_Bridge_NewFrame(Unmanaged.passUnretained(mac.metalView).toOpaque())
        return true
    }

    func endWindowFrameAndPresent(_ handle: NativeWindowHandle) {
        guard let mac = handle as? MacNativeWindowHandle else { return }

        // Always render the first frame before showWindow() to avoid an initial black flash.
        // Afterwards, skip completely occluded windows so nextDrawable() never stalls ~1s.
        if mac.hasPresentedFirstFrame && !mac.window.occlusionState.contains(.visible) {
            return
        }

        mac.metalView.syncMetalLayerSize()

        guard let drawData = ImGui.GetDrawData(),
              drawData.pointee.CmdListsCount > 0,
              let drawable = mac.metalView.metalLayer.nextDrawable(),
              let cmdBuf = commandQueue.makeCommandBuffer() else {
            return
        }

        let rpd = mac.renderPassDescriptor
        rpd.colorAttachments[0].texture = drawable.texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        guard let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: rpd) else {
            return
        }

        ImGui_ImplMetal_Bridge_RenderDrawData(
            drawData,
            Unmanaged.passUnretained(cmdBuf as MTLCommandBuffer).toOpaque(),
            Unmanaged.passUnretained(encoder as MTLRenderCommandEncoder).toOpaque()
        )
        encoder.endEncoding()
        cmdBuf.present(drawable)
        cmdBuf.commit()
        mac.hasPresentedFirstFrame = true
    }

    func updateWindowMetadata(
        _ handle: NativeWindowHandle,
        title: String,
        constraints: WindowSizeConstraints,
        hitTestMetrics: PlatinumHitTest.Metrics,
        isModal: Bool,
        parentKey: String?
    ) {
        guard let mac = handle as? MacNativeWindowHandle else { return }
        if mac.title != title {
            mac.title = title
            mac.window.title = title
        }
        mac.constraints = constraints
        mac.hitTestMetrics = hitTestMetrics
        mac.isModalWindow = isModal
        mac.parentKey = parentKey
    }

    func resizeWindow(_ handle: NativeWindowHandle, size: ImVec2, keepTopAnchored: Bool) {
        guard let mac = handle as? MacNativeWindowHandle else { return }
        let targetW = max(16.0, size.x.rounded())
        let targetH = max(16.0, size.y.rounded())

        var frame = mac.window.frame
        if keepTopAnchored {
            let geom = WindowShadeGeometry.transition(
                currentOriginY: Float(frame.origin.y),
                currentHeight: Float(frame.size.height),
                expandedHeight: targetH,
                collapsedHeight: targetH,
                collapsing: false,
                yGrowsUp: true
            )
            frame.origin.y = CGFloat(geom.originY)
            frame.size.height = CGFloat(geom.height)
        } else {
            frame.size.height = CGFloat(targetH)
        }
        frame.size.width = CGFloat(targetW)

        mac.currentSize = ImVec2(targetW, targetH)
        mac.window.setFrame(frame, display: true)
        mac.metalView.frame = NSRect(origin: .zero, size: frame.size)
        mac.metalView.syncMetalLayerSize()
        mac.window.invalidateShadow()
    }

    func repositionPopup(_ handle: NativeWindowHandle, parentKey: String, relativeAnchor: ImVec2, size: ImVec2) {
        guard let mac = handle as? MacNativeWindowHandle else { return }
        let targetW = max(24.0, size.x.rounded())
        let targetH = max(16.0, size.y.rounded())
        let rect = computePopupRect(parentKey: parentKey, relativeAnchor: relativeAnchor, size: ImVec2(targetW, targetH))
        mac.currentSize = ImVec2(targetW, targetH)
        mac.window.setFrame(rect, display: true)
        mac.metalView.frame = NSRect(origin: .zero, size: rect.size)
        mac.metalView.syncMetalLayerSize()
        mac.window.invalidateShadow()
    }

    func showWindow(_ handle: NativeWindowHandle, focus: Bool) {
        guard let mac = handle as? MacNativeWindowHandle else { return }
        if mac.isPopup, let parentKey = mac.parentKey, let parent = handlesByKey[parentKey] {
            if mac.window.parent == nil {
                parent.window.addChildWindow(mac.window, ordered: .above)
            }
            if focus && !mac.isTooltip {
                mac.window.makeKeyAndOrderFront(nil)
                focusedWindowKey = mac.key
            } else {
                mac.window.orderFront(nil)
            }
        } else {
            if focus {
                mac.window.makeKeyAndOrderFront(nil)
                focusedWindowKey = mac.key
            } else {
                mac.window.orderFront(nil)
            }
        }
        mac.window.invalidateShadow()
        mac.isVisible = true
    }

    func focusWindow(_ handle: NativeWindowHandle) {
        guard let mac = handle as? MacNativeWindowHandle else { return }
        if mac.window.isMiniaturized {
            mac.window.deminiaturize(nil)
        }
        mac.window.makeKeyAndOrderFront(nil)
        focusedWindowKey = mac.key
    }

    func setWindowPosition(_ handle: NativeWindowHandle, x: Float, y: Float) {
        guard let mac = handle as? MacNativeWindowHandle else { return }
        mac.preferredPosition = ImVec2(x, y)
        let frame = appKitFrame(topLeftX: x, topLeftY: y, width: mac.currentSize.x, height: mac.currentSize.y)
        mac.window.setFrame(frame, display: true)
        mac.window.invalidateShadow()
    }

    func bringAllToFront() {
        NSApp.activate()
        for (_, mac) in handlesByKey where mac.isVisible && !mac.isPopup {
            mac.window.orderFront(nil)
        }
    }

    // MARK: - Popup Screen Placement

    private func computePopupRect(parentKey: String, relativeAnchor: ImVec2, size: ImVec2) -> NSRect {
        guard let parent = handlesByKey[parentKey] else {
            return appKitFrame(topLeftX: relativeAnchor.x, topLeftY: relativeAnchor.y, width: size.x, height: size.y)
        }
        let parentTopLeft = topLeftPosition(of: parent.window)
        let screen = parent.window.screen ?? NSScreen.main ?? NSScreen.screens.first
        let screenH = primaryScreenHeight
        let vis = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let screenMinX = Float(vis.minX)
        let screenMaxX = Float(vis.maxX)
        let screenMinY = Float(screenH - vis.maxY)
        let screenMaxY = Float(screenH - vis.minY)

        let placed = NativePopupPlacement.computeScreenPosition(
            parentOriginX: parentTopLeft.x,
            parentOriginY: parentTopLeft.y,
            relativeAnchorX: relativeAnchor.x,
            relativeAnchorY: relativeAnchor.y,
            popupWidth: size.x,
            popupHeight: size.y,
            screenMinX: screenMinX,
            screenMinY: screenMinY,
            screenMaxX: screenMaxX,
            screenMaxY: screenMaxY
        )
        return appKitFrame(topLeftX: placed.x, topLeftY: placed.y, width: size.x, height: size.y)
    }

    // MARK: - Native Platinum Chrome Event Handling (Drag, Resize, WindowShade, Popup Dismiss)

    private func preHandleEvent(_ event: NSEvent, viewPtr: UnsafeRawPointer) -> Bool {
        guard let handle = handlesByViewPtr[viewPtr] else { return false }

        // Dismiss open menu/combo popups when clicking inside a different window.
        if event.type == .leftMouseDown || event.type == .rightMouseDown {
            if NativeWindowManager.shared.hasOpenMenuOrComboPopup,
               !NativeWindowManager.shared.isMenuOrComboPopup(windowKey: handle.key) {
                NativeWindowManager.shared.dismissAllPopups(recordForToggleSuppression: true)
            }
        }

        // Only intercept left mouse down on non-popup Platinum windows for native chrome actions.
        guard event.type == .leftMouseDown, !handle.isPopup else { return false }

        // Ctrl+Cmd+click drags any Platinum window from anywhere.
        if event.modifierFlags.contains([.control, .command]) {
            NSApp.activate()
            handle.window.makeKeyAndOrderFront(nil)
            handle.window.performDrag(with: event)
            return true
        }

        let view = handle.metalView
        let pt = view.convert(event.locationInWindow, from: nil)
        let lx = Float(pt.x)
        let ly = Float(view.isFlipped ? pt.y : view.bounds.height - pt.y)

        let region = PlatinumHitTest.classify(x: lx, y: ly, metrics: handle.hitTestMetrics)
        switch region {
        case .titleBar:
            NSApp.activate()
            handle.window.makeKeyAndOrderFront(nil)
            focusedWindowKey = handle.key
            if event.clickCount == 2 && handle.hitTestMetrics.hasCollapseButton {
                handle.pendingCollapseToggle = true
            } else {
                handle.window.performDrag(with: event)
            }
            return true

        case .growBox:
            NSApp.activate()
            handle.window.makeKeyAndOrderFront(nil)
            focusedWindowKey = handle.key
            runNativeGrowBoxResizeLoop(handle: handle, initialEvent: event)
            return true

        case .closeBox, .zoomBox, .collapseBox, .normal:
            if !handle.window.isKeyWindow {
                handle.window.makeKeyAndOrderFront(nil)
                focusedWindowKey = handle.key
            }
            return false
        }
    }

    /// Runs a smooth native bottom-right resize loop anchoring the top-left corner of `handle.window`.
    private func runNativeGrowBoxResizeLoop(handle: MacNativeWindowHandle, initialEvent: NSEvent) {
        let window = handle.window
        let startMouse = NSEvent.mouseLocation
        let startFrame = window.frame
        let topLeftY = startFrame.origin.y + startFrame.size.height
        let minW = CGFloat(max(120, handle.constraints.minWidth))
        let minH = CGFloat(max(80, handle.constraints.minHeight))
        let maxW = handle.constraints.maxWidth > 0 ? CGFloat(handle.constraints.maxWidth) : CGFloat(100_000)
        let maxH = handle.constraints.maxHeight > 0 ? CGFloat(handle.constraints.maxHeight) : CGFloat(100_000)

        while true {
            guard let nextEvent = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) else {
                break
            }
            if nextEvent.type == .leftMouseUp {
                break
            }
            let mouse = NSEvent.mouseLocation
            let dx = mouse.x - startMouse.x
            let dy = startMouse.y - mouse.y // dragging down increases height
            let newW = min(maxW, max(minW, (startFrame.size.width + dx).rounded()))
            let newH = min(maxH, max(minH, (startFrame.size.height + dy).rounded()))
            let newFrame = NSRect(x: startFrame.origin.x, y: topLeftY - newH, width: newW, height: newH)
            window.setFrame(newFrame, display: true)
            handle.currentSize = ImVec2(Float(newW), Float(newH))
            handle.metalView.frame = NSRect(origin: .zero, size: newFrame.size)
            handle.metalView.syncMetalLayerSize()
            window.invalidateShadow()
        }
    }

    // MARK: - Pipeline Format RenderPassDescriptor

    private var cachedPipelineTexture: MTLTexture?

    private func makePipelineRenderPassDescriptor() -> MTLRenderPassDescriptor? {
        if cachedPipelineTexture == nil {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false
            )
            desc.usage = .renderTarget
            cachedPipelineTexture = device.makeTexture(descriptor: desc)
        }
        guard let tex = cachedPipelineTexture else { return nil }
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = tex
        rpd.colorAttachments[0].loadAction = .dontCare
        rpd.colorAttachments[0].storeAction = .dontCare
        return rpd
    }

    // MARK: - Retina Offscreen Snapshot Compositor

    func captureSnapshot(
        handles: [NativeWindowHandle],
        focusedKey: String?,
        focusedOnly: Bool,
        to url: URL
    ) {
        let scale = max(1.0, dpiScale)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bgraBitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )

        struct CapturedWindow {
            let key: String
            let parentKey: String?
            let isPopup: Bool
            let image: CGImage
            let pos: ImVec2
            let size: ImVec2
            let isFocused: Bool
        }

        let prevCtx = ImGui.GetCurrentContext()
        defer { ImGui.SetCurrentContext(prevCtx) }

        var captured: [CapturedWindow] = []
        for rawHandle in handles {
            guard let mac = rawHandle as? MacNativeWindowHandle, mac.isVisible else { continue }
            let sz = mac.currentSize
            guard sz.x > 4, sz.y > 4 else { continue }

            ImGui.SetCurrentContext(mac.imguiContext)
            guard let drawData = ImGui.GetDrawData(),
                  drawData.pointee.CmdListsCount > 0 else { continue }

            let pixelW = max(1, Int(roundf(sz.x * scale)))
            let pixelH = max(1, Int(roundf(sz.y * scale)))

            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: pixelW,
                height: pixelH,
                mipmapped: false
            )
            desc.usage = [.renderTarget, .shaderRead]
            desc.storageMode = .shared
            guard let tex = device.makeTexture(descriptor: desc) else { continue }

            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = tex
            rpd.colorAttachments[0].loadAction = .clear
            rpd.colorAttachments[0].storeAction = .store
            rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

            let savedScale = drawData.pointee.FramebufferScale
            drawData.pointee.FramebufferScale = ImVec2(scale, scale)

            guard let cmdBuf = commandQueue.makeCommandBuffer(),
                  let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: rpd) else {
                drawData.pointee.FramebufferScale = savedScale
                continue
            }

            ImGui_ImplMetal_Bridge_RenderDrawData(
                drawData,
                Unmanaged.passUnretained(cmdBuf as MTLCommandBuffer).toOpaque(),
                Unmanaged.passUnretained(encoder as MTLRenderCommandEncoder).toOpaque()
            )
            encoder.endEncoding()
            cmdBuf.commit()
            cmdBuf.waitUntilCompleted()
            drawData.pointee.FramebufferScale = savedScale

            let bytesPerRow = pixelW * 4
            var bytes = Data(count: bytesPerRow * pixelH)
            bytes.withUnsafeMutableBytes { ptr in
                guard let base = ptr.baseAddress else { return }
                tex.getBytes(base, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, pixelW, pixelH), mipmapLevel: 0)
            }

            guard let provider = CGDataProvider(data: bytes as CFData),
                  let cgImage = CGImage(
                      width: pixelW, height: pixelH,
                      bitsPerComponent: 8, bitsPerPixel: 32,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bgraBitmapInfo,
                      provider: provider,
                      decode: nil,
                      shouldInterpolate: false,
                      intent: .defaultIntent
                  ) else { continue }

            let topLeft = topLeftPosition(of: mac.window)
            let isFocused = (mac.key == focusedKey) || mac.window.isKeyWindow
            captured.append(CapturedWindow(
                key: mac.key,
                parentKey: mac.parentKey,
                isPopup: mac.isPopup,
                image: cgImage,
                pos: topLeft,
                size: sz,
                isFocused: isFocused
            ))
        }

        if focusedOnly {
            if let focused = captured.last(where: { $0.isFocused && !$0.isPopup }) {
                let childPopups = captured.filter { $0.isPopup && $0.parentKey == focused.key }
                captured = [focused] + childPopups
            } else if let focusedPopup = captured.last(where: { $0.isFocused && $0.isPopup }),
                      let parent = captured.first(where: { $0.key == focusedPopup.parentKey }) {
                captured = [parent, focusedPopup]
            } else if let last = captured.last {
                captured = [last]
            }
        }

        guard !captured.isEmpty else { return }

        var minX: Float = .greatestFiniteMagnitude
        var minY: Float = .greatestFiniteMagnitude
        var maxX: Float = -.greatestFiniteMagnitude
        var maxY: Float = -.greatestFiniteMagnitude
        for c in captured {
            minX = min(minX, c.pos.x)
            minY = min(minY, c.pos.y)
            maxX = max(maxX, c.pos.x + c.size.x)
            maxY = max(maxY, c.pos.y + c.size.y)
        }

        let padPts: Float = 28
        let canvasW = Int(ceilf((maxX - minX + padPts * 2) * scale))
        let canvasH = Int(ceilf((maxY - minY + padPts * 2) * scale))
        guard canvasW > 0, canvasH > 0 else { return }

        let outBitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )
        guard let ctx = CGContext(
            data: nil, width: canvasW, height: canvasH,
            bitsPerComponent: 8, bytesPerRow: canvasW * 4,
            space: colorSpace, bitmapInfo: outBitmapInfo.rawValue
        ) else { return }

        // Subtle Classic Mac OS 9 Platinum desktop backdrop (#666699)
        ctx.setFillColor(CGColor(red: 0.40, green: 0.40, blue: 0.60, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: canvasW, height: canvasH))

        let shadowColor = CGColor(red: 0, green: 0, blue: 0, alpha: 0.42)
        for c in captured {
            let x = CGFloat((c.pos.x - minX + padPts) * scale)
            let w = CGFloat(c.size.x * scale)
            let h = CGFloat(c.size.y * scale)
            let yFromTop = CGFloat((c.pos.y - minY + padPts) * scale)
            let y = CGFloat(canvasH) - yFromTop - h

            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: CGFloat(-5.0 * scale)),
                blur: CGFloat(14.0 * scale),
                color: shadowColor
            )
            ctx.draw(c.image, in: CGRect(x: x, y: y, width: w, height: h))
            ctx.restoreGState()
        }

        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard let finalImage = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            return
        }
        CGImageDestinationAddImage(dest, finalImage, nil)
        CGImageDestinationFinalize(dest)
    }
}
#endif
