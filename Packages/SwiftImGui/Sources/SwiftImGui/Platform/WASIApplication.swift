// WASIApplication.swift
// SwiftImGui
//
// Browser/WebAssembly single-canvas desktop application driver for SwiftImGui
// (matching MacNativeWindowHost.swift / LinuxNativeWindowHost.swift platform separation).

#if os(WASI)

import CImGui
import Foundation

/// Browser/WebAssembly single-canvas desktop application driver for SwiftImGui.
///
/// Instead of owning a blocking OS run loop, the browser's `requestAnimationFrame`
/// drives `stepFrame(dt:width:height:dpiScale:)`, which executes the full SwiftImGui
/// scene and returns a zero-copy `CImGui_WasiFrameHeader` pointer in WASM linear memory
/// for WebGL2 rendering.
public final class Application {
    public static let shared = Application()

    public var showsMainWindow = true
    public var initialWindowSize: (width: Int32, height: Int32) = (1280, 800)
    public var appName: String?

    @MainActor public static var pendingFramebufferCapturePath: String?

    @MainActor public static var onDropFile: ((URL) -> Void)?
    @MainActor public static var onDropFiles: ((ExternalFileDropEvent) -> Void)?
    @MainActor public static var externalFileDragState: ExternalFileDragState = .inactive
    @MainActor public static var onReopen: ((Bool) -> Void)?
    @MainActor public static var onOpenURLs: (([URL]) -> Void)?

    /// True whenever a rendered view (e.g., Network Map packet pulses, transceiver LEDs, or
    /// smooth camera panning) requires another animation frame; resets cleanly to `false` at rest.
    @MainActor public static private(set) var needsAnimationFrame: Bool = false

    /// Thread-safe dirty flag set when asynchronous background I/O (such as incoming/outgoing
    /// EtherTalk frames) arrives between frames and should wake the browser render loop.
    /// The browser module has one thread.
    nonisolated(unsafe) private static var pendingRedrawFlag: Bool = false

    /// Requests that the host keep advancing animation frames while an active visual animation runs.
    @MainActor
    public static func requestAnimationFrame() {
        needsAnimationFrame = true
    }

    /// Marks the GUI dirty so the host schedules a redraw on the next tick (throttled idempotently).
    nonisolated public static func requestRedraw() {
        pendingRedrawFlag = true
    }

    /// True if asynchronous network/background activity requested a redraw since the last rendered frame.
    nonisolated public static var hasPendingRedraw: Bool {
        pendingRedrawFlag
    }

    @MainActor private var renderScene: (() -> Void)?
    @MainActor private var onWillTerminateHandler: (() -> Void)?
    @MainActor private var isInitialized = false

    public init() {}

    @MainActor
    public static func requestSnapshot(to url: URL, focusedOnly: Bool = false, completion: (() -> Void)? = nil) {
        _ = (url, focusedOnly)
        completion?()
    }

    @MainActor
    public static func activate() {}

    @MainActor
    public static func bringAllWindowsToFront() {}

    @MainActor
    public static func quit() {
        shared.onWillTerminateHandler?()
    }

    /// Initializes the Dear ImGui context and WASI/WebGL2 backend for frame-by-frame browser rendering.
    @MainActor
    public func startWASI<S: Scene>(
        _ scene: S,
        width: Float,
        height: Float,
        dpiScale: Float,
        macOSBehaviors: Bool = true,
        onConfigure: ((Float) -> Void)? = nil,
        onWillTerminate: (() -> Void)? = nil
    ) {
        guard !isInitialized else { return }
        isInitialized = true
        onWillTerminateHandler = onWillTerminate
        renderScene = { scene.render() }

        ImGuiBootstrap.configureContext(
            dpiScale: dpiScale,
            showsMainWindow: true,
            nativeWindowMode: false,
            iniFilename: nil
        )
        CImGui_WASI_Init(width, height, dpiScale, macOSBehaviors)

        onConfigure?(dpiScale)
        if ImGuiBootstrap.loadedFontCount == 0 {
            CImGui_LoadDefaultVectorFont(13.0 * dpiScale)
        }
    }

    /// Renders a single frame and returns the flattened WebGL2 draw packet in WASM linear memory.
    @MainActor
    public func stepFrame(
        dt: Float,
        width: Float,
        height: Float,
        dpiScale: Float
    ) -> UnsafePointer<CImGui_WasiFrameHeader>? {
        guard isInitialized else { return nil }
        Application.needsAnimationFrame = false
        Application.pendingRedrawFlag = false
        ImGuiBootstrap.prepareFrame()
        CImGui_WASI_NewFrame(dt, width, height, dpiScale)
        ImGui.NewFrame()

        renderScene?()
        WindowFocusTracker.shared.endFrame()

        return CImGui_WASI_EndFrameAndBuildPacket()
    }

    /// Shuts down the WASI ImGui context and releases GPU textures.
    @MainActor
    public func shutdownWASI() {
        guard isInitialized else { return }
        onWillTerminateHandler?()
        CImGui_WASI_Shutdown()
        ImGui.DestroyContext(nil)
        renderScene = nil
        isInitialized = false
    }
}

#endif
