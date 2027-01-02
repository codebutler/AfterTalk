import CImGui

#if os(macOS)
import AppKit
import CoreGraphics
import Metal
import MetalKit
import QuartzCore

/// The main application class that owns the Metal device, ImGui contexts, and native OS windows.
///
/// - When `showsMainWindow == false` (default for multi-window Platinum apps like `AfterTalkGUI`),
///   each top-level `Window(...)` owns its own borderless `NSWindow` + `MTKView` + `ImGuiContext`
///   sharing one `ImFontAtlas` and one Metal device via `NativeWindowManager` / `MacNativeWindowHost`.
/// - When `showsMainWindow == true` (e.g. `--widget-gallery`), renders all ImGui windows inside a
///   single classic OS window and `ImGuiContext`.
public final class Application {
    /// When `false`, each top-level `Window(...)` is hosted in its own native borderless `NSWindow`.
    /// When `true`, renders inside a single standard macOS window.
    public var showsMainWindow = true
    public var initialWindowSize = NSSize(width: 1280, height: 720)
    /// Application display name used for the native macOS application menu (About/Hide/Quit).
    public var appName: String?

    /// If set, the next Metal main-window frame is written to this PNG path after encoding.
    @MainActor public static var pendingFramebufferCapturePath: String?

    /// Optional completion callback invoked after `pendingFramebufferCapturePath` is written.
    @MainActor internal static var pendingFramebufferCaptureCompletion: (() -> Void)?

    public init() {}

    /// Callback invoked on the main thread when files are dropped onto any app window from macOS Finder.
    @MainActor public static var onDropFile: ((URL) -> Void)?

    /// Callback invoked on the main thread with all dropped URLs and exact drop coordinates/window key.
    @MainActor public static var onDropFiles: ((ExternalFileDropEvent) -> Void)?

    /// Live OS-level external file drag-hover state updated continuously while files are dragged over an app window.
    @MainActor public static var externalFileDragState: ExternalFileDragState = .inactive

    /// Callback invoked on the main thread when the Dock icon is clicked with no visible windows (or on app reopen).
    @MainActor public static var onReopen: ((Bool) -> Void)?

    /// Callback invoked on the main thread when macOS opens custom URL schemes (e.g. `aftertalk://admin/...`).
    @MainActor public static var onOpenURLs: (([URL]) -> Void)? {
        didSet {
            if let handler = onOpenURLs, !pendingOpenURLs.isEmpty {
                let queued = pendingOpenURLs
                pendingOpenURLs.removeAll()
                handler(queued)
            }
        }
    }
    @MainActor private static var pendingOpenURLs: [URL] = []

    @MainActor internal static func dispatchOpenURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if let handler = onOpenURLs {
            handler(urls)
        } else {
            pendingOpenURLs.append(contentsOf: urls)
        }
    }

    /// Optional callback to veto or confirm application termination (e.g., when background services are running).
    @MainActor public static var onShouldTerminate: (() -> NSApplication.TerminateReply)?
    /// What to finish before the program ends, once it may quit. It goes on drawing and handling events meanwhile.
    @MainActor public static var onFinishQuitting: (@MainActor () async -> Void)?

    /// True whenever an active view animation (e.g., Network Map packet pulses, transceiver LEDs,
    /// or smooth camera pan) requires continuous animation frames; `false` at rest.
    @MainActor public static private(set) var needsAnimationFrame: Bool = false

    private static let redrawLock = NSLock()
    /// Only used while holding `redrawLock`.
    nonisolated(unsafe) private static var pendingRedrawFlag: Bool = false

    /// Requests that the render loop stay awake for active view animations until they settle.
    @MainActor
    public static func requestAnimationFrame() {
        needsAnimationFrame = true
    }

    /// Thread-safely marks the GUI dirty when background network I/O arrives between frames.
    nonisolated public static func requestRedraw() {
        redrawLock.lock()
        pendingRedrawFlag = true
        redrawLock.unlock()
    }

    /// True if background activity requested a redraw since the last rendered frame.
    nonisolated public static var hasPendingRedraw: Bool {
        redrawLock.lock()
        defer { redrawLock.unlock() }
        return pendingRedrawFlag
    }

    @MainActor
    internal static func beginAnimationFrameCycle() {
        needsAnimationFrame = false
        redrawLock.lock()
        pendingRedrawFlag = false
        redrawLock.unlock()
    }

    /// Request a crisp Retina PNG snapshot of currently visible native windows (and open child popups).
    /// Pass `focusedOnly: true` to capture only the active/frontmost window (plus any child popup).
    @MainActor
    public static func requestSnapshot(to url: URL, focusedOnly: Bool = false, completion: (() -> Void)? = nil) {
        if NativeWindowManager.shared.isEnabled {
            NativeWindowManager.shared.requestSnapshot(to: url, focusedOnly: focusedOnly, completion: completion)
        } else {
            pendingFramebufferCapturePath = url.path
            pendingFramebufferCaptureCompletion = completion
        }
    }

    /// Runs the main application loop with native macOS menus.
    @MainActor
    public func run<S: Scene>(
        _ scene: S,
        onConfigure: ((Float) -> Void)? = nil,
        onAbout: (() -> Void)? = nil,
        onCheckForUpdates: (() -> Void)? = nil,
        onSettings: (() -> Void)? = nil,
        onWillTerminate: (() -> Void)? = nil,
        menus: [any MenuBarElement]
    ) {
        run(scene, menuElements: menus, onConfigure: onConfigure, onAbout: onAbout, onCheckForUpdates: onCheckForUpdates, onSettings: onSettings, onWillTerminate: onWillTerminate)
    }

    /// Runs the main application loop, rendering the given scene each frame.
    @MainActor
    public func run<S: Scene>(
        _ scene: S,
        onConfigure: ((Float) -> Void)? = nil,
        onWillTerminate: (() -> Void)? = nil
    ) {
        run(scene, menuElements: nil, onConfigure: onConfigure, onAbout: nil, onCheckForUpdates: nil, onSettings: nil, onWillTerminate: onWillTerminate)
    }

    @MainActor
    private func run<S: Scene>(
        _ scene: S,
        menuElements: [any MenuBarElement]?,
        onConfigure: ((Float) -> Void)?,
        onAbout: (() -> Void)?,
        onCheckForUpdates: (() -> Void)?,
        onSettings: (() -> Void)?,
        onWillTerminate: (() -> Void)?
    ) {
        let isHeadless = HeadlessCaptureConfig.isHeadlessCaptureMode()
        let app = NSApplication.shared
        app.setActivationPolicy(isHeadless ? .prohibited : .regular)

        guard let device = MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue() else {
            return
        }

        let screenScale = Float(NSScreen.main?.backingScaleFactor ?? 1.0)
        let dpiScale = HeadlessCaptureConfig.effectiveBackingScale(screenScale: screenScale)
        ImGui_ImplMetal_Bridge_SetDevice(Unmanaged.passUnretained(device).toOpaque())
        if !isHeadless {
            ImGui_ImplOSX_Bridge_SetFileDragHoverCallback { active, x, y, cFilenames, count, hasDirectory, winPtr in
                let names = Application.strings(cFilenames, count: count)
                let winAddress = winPtr.map { UInt(bitPattern: $0) } ?? 0
                DispatchQueue.main.async {
                    if !active {
                        Application.externalFileDragState = .inactive
                        return
                    }
                    let windowKey: String? = {
                        guard NativeWindowManager.shared.isEnabled,
                              winAddress != 0,
                              let ptr = UnsafeRawPointer(bitPattern: winAddress) else {
                            return nil
                        }
                        return NativeWindowManager.shared.windowKey(forNativeWindowPtr: ptr)
                    }()
                    Application.externalFileDragState = ExternalFileDragState(
                        isActive: true,
                        windowKey: windowKey,
                        position: ImVec2(x, y),
                        filenames: names,
                        hasDirectory: hasDirectory
                    )
                }
            }

            ImGui_ImplOSX_Bridge_SetFileDropWithPositionCallback { cPaths, count, x, y, winPtr in
                let paths = Application.strings(cPaths, count: count)
                guard !paths.isEmpty else { return }
                let urls = paths.map { URL(fileURLWithPath: $0) }
                let winAddress = winPtr.map { UInt(bitPattern: $0) } ?? 0
                DispatchQueue.main.async {
                    Application.externalFileDragState = .inactive
                    let windowKey: String? = {
                        guard NativeWindowManager.shared.isEnabled,
                              winAddress != 0,
                              let ptr = UnsafeRawPointer(bitPattern: winAddress) else {
                            return nil
                        }
                        return NativeWindowManager.shared.windowKey(forNativeWindowPtr: ptr)
                    }()
                    if let onDropFiles = Application.onDropFiles {
                        onDropFiles(ExternalFileDropEvent(
                            urls: urls,
                            windowKey: windowKey,
                            position: ImVec2(x, y)
                        ))
                    } else {
                        for url in urls {
                            Application.onDropFile?(url)
                        }
                    }
                }
            }

            ImGui_ImplOSX_Bridge_SetFileDropCallback { cPath, _ in
                guard let cPath else { return }
                let path = String(cString: cPath)
                let url = URL(fileURLWithPath: path)
                DispatchQueue.main.async {
                    Application.externalFileDragState = .inactive
                    if let onDropFiles = Application.onDropFiles {
                        onDropFiles(ExternalFileDropEvent(urls: [url]))
                    } else {
                        Application.onDropFile?(url)
                    }
                }
            }
        }

        if showsMainWindow {
            if isHeadless {
                runSingleWindowHeadlessMode(
                    app: app,
                    device: device,
                    commandQueue: commandQueue,
                    dpiScale: dpiScale,
                    scene: scene,
                    onConfigure: onConfigure,
                    onWillTerminate: onWillTerminate
                )
            } else {
                runSingleWindowMode(
                    app: app,
                    device: device,
                    commandQueue: commandQueue,
                    dpiScale: dpiScale,
                    scene: scene,
                    menuElements: menuElements,
                    onConfigure: onConfigure,
                    onAbout: onAbout,
                    onCheckForUpdates: onCheckForUpdates,
                    onSettings: onSettings,
                    onWillTerminate: onWillTerminate
                )
            }
        } else {
            runNativeMultiWindowMode(
                app: app,
                device: device,
                commandQueue: commandQueue,
                dpiScale: dpiScale,
                isHeadless: isHeadless,
                scene: scene,
                menuElements: menuElements,
                onConfigure: onConfigure,
                onAbout: onAbout,
                onCheckForUpdates: onCheckForUpdates,
                onSettings: onSettings,
                onWillTerminate: onWillTerminate
            )
        }
    }

    // MARK: - Native Multi-Window Mode (macOS)

    @MainActor
    private func runNativeMultiWindowMode<S: Scene>(
        app: NSApplication,
        device: MTLDevice,
        commandQueue: MTLCommandQueue,
        dpiScale: Float,
        isHeadless: Bool,
        scene: S,
        menuElements: [any MenuBarElement]?,
        onConfigure: ((Float) -> Void)?,
        onAbout: (() -> Void)?,
        onCheckForUpdates: (() -> Void)?,
        onSettings: (() -> Void)?,
        onWillTerminate: (() -> Void)?
    ) {
        // Create one shared ImFontAtlas owned for the app lifetime and a root ImGuiContext
        // holding it so fonts loaded in onConfigure are shared by every per-window ImGuiContext.
        guard let sharedAtlas = CImGui_CreateSharedFontAtlas(),
              let rootCtx = ImGuiBootstrap.configureContext(
                dpiScale: dpiScale,
                showsMainWindow: false,
                sharedFontAtlas: sharedAtlas,
                nativeWindowMode: true,
                iniFilename: Self.iniFilePath()
              ) else {
            return
        }

        onConfigure?(dpiScale)
        if ImGuiBootstrap.loadedFontCount == 0 {
            CImGui_LoadDefaultVectorFont(13.0 * dpiScale)
        }

        let macHost = MacNativeWindowHost(
            device: device,
            commandQueue: commandQueue,
            dpiScale: dpiScale,
            isHeadless: isHeadless
        )
        NativeWindowManager.shared.start(
            host: macHost,
            rootContext: rootCtx,
            sharedFontAtlas: sharedAtlas,
            iniFilename: Self.iniFilePath()
        )

        let renderNativeFrame: @MainActor () -> Void = {
            Application.beginAnimationFrameCycle()
            ImGuiBootstrap.prepareFrame()
            NativeWindowManager.shared.beginFrame()
            scene.render()
            WindowFocusTracker.shared.endFrame()
            NativeWindowManager.shared.endFrame()
        }
        macHost.onLiveResizeRender = renderNativeFrame

        let renderInterval: TimeInterval = isHeadless
            ? HeadlessCaptureConfig.headlessFrameInterval
            : (1.0 / 60.0)
        let renderTimer = Timer(timeInterval: renderInterval, repeats: true) { _ in
            MainActor.assumeIsolated {
                renderNativeFrame()
            }
        }
        RunLoop.current.add(renderTimer, forMode: .common)

        let appDelegate = AppDelegate(showsMainWindow: false, onWillTerminate: onWillTerminate)
        app.delegate = appDelegate

        var menuController: NativeMenuController?
        if !isHeadless {
            menuController = menuElements.map {
                NativeMenuController(appName: appName, menus: $0, onAbout: onAbout, onCheckForUpdates: onCheckForUpdates, onSettings: onSettings)
            }
            if let menuController {
                app.mainMenu = menuController.mainMenu
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                NSApp.activate()
            }
        }
        app.run()

        // Clean shutdown: destroy all native windows, then root context & shared font atlas.
        SystemTray.destroyAll()
        renderTimer.invalidate()
        NativeWindowManager.shared.stop()
        macHost.shutdown()
        ImGui.DestroyContext(rootCtx)
        CImGui_DestroySharedFontAtlas(sharedAtlas)
        _ = menuController
    }

    // MARK: - Headless Offscreen Single-Window Mode (macOS)

    @MainActor
    private func runSingleWindowHeadlessMode<S: Scene>(
        app: NSApplication,
        device: MTLDevice,
        commandQueue: MTLCommandQueue,
        dpiScale: Float,
        scene: S,
        onConfigure: ((Float) -> Void)?,
        onWillTerminate: (() -> Void)?
    ) {
        ImGuiBootstrap.configureContext(
            dpiScale: dpiScale,
            showsMainWindow: true,
            nativeWindowMode: false,
            iniFilename: Self.iniFilePath()
        )

        ImGui_ImplMetal_Bridge_Init(Unmanaged.passUnretained(device).toOpaque())

        onConfigure?(dpiScale)
        if ImGuiBootstrap.loadedFontCount == 0 {
            CImGui_LoadDefaultVectorFont(13.0 * dpiScale)
        }

        let logicalWidth = max(1.0, Float(initialWindowSize.width))
        let logicalHeight = max(1.0, Float(initialWindowSize.height))
        guard let renderer = HeadlessMetalRenderer(
            device: device,
            commandQueue: commandQueue,
            logicalWidth: logicalWidth,
            logicalHeight: logicalHeight,
            dpiScale: dpiScale,
            scene: scene
        ) else {
            ImGui_ImplMetal_Bridge_Shutdown()
            ImGui.DestroyContext(nil)
            return
        }

        let renderTimer = Timer(
            timeInterval: HeadlessCaptureConfig.headlessFrameInterval,
            repeats: true
        ) { _ in
            MainActor.assumeIsolated {
                renderer.renderFrame()
            }
        }
        RunLoop.current.add(renderTimer, forMode: .common)

        let appDelegate = AppDelegate(showsMainWindow: false, onWillTerminate: onWillTerminate)
        app.delegate = appDelegate
        app.run()

        SystemTray.destroyAll()
        renderTimer.invalidate()
        ImGui_ImplMetal_Bridge_Shutdown()
        ImGui.DestroyContext(nil)
    }

    // MARK: - Single-Window Mode (e.g. --widget-gallery)

    @MainActor
    private func runSingleWindowMode<S: Scene>(
        app: NSApplication,
        device: MTLDevice,
        commandQueue: MTLCommandQueue,
        dpiScale: Float,
        scene: S,
        menuElements: [any MenuBarElement]?,
        onConfigure: ((Float) -> Void)?,
        onAbout: (() -> Void)?,
        onCheckForUpdates: (() -> Void)?,
        onSettings: (() -> Void)?,
        onWillTerminate: (() -> Void)?
    ) {
        ImGuiBootstrap.configureContext(
            dpiScale: dpiScale,
            showsMainWindow: true,
            nativeWindowMode: false,
            iniFilename: Self.iniFilePath()
        )

        let windowRect = NSRect(x: 0, y: 0, width: initialWindowSize.width, height: initialWindowSize.height)
        let win = NSWindow(
            contentRect: windowRect,
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = appName ?? "SwiftImGui"
        win.center()

        let mtk = MTKView(frame: windowRect, device: device)
        mtk.clearColor = MTLClearColor(
            red: 102.0 / 255.0, green: 102.0 / 255.0, blue: 153.0 / 255.0, alpha: 1.0
        )
        win.contentView = mtk

        ImGui_ImplMetal_Bridge_Init(Unmanaged.passUnretained(device).toOpaque())
        ImGui_ImplOSX_Bridge_Init(Unmanaged.passUnretained(mtk).toOpaque())

        onConfigure?(dpiScale)
        if ImGuiBootstrap.loadedFontCount == 0 {
            CImGui_LoadDefaultVectorFont(13.0 * dpiScale)
        }

        let delegate = MetalViewDelegate(device: device, commandQueue: commandQueue, view: mtk, scene: scene)
        mtk.delegate = delegate
        mtk.isPaused = true
        mtk.enableSetNeedsDisplay = false

        let renderTimer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak mtk] _ in
            MainActor.assumeIsolated {
                guard let mtk, mtk.window?.occlusionState.contains(.visible) == true else { return }
                mtk.draw()
            }
        }
        RunLoop.current.add(renderTimer, forMode: .common)

        let appDelegate = AppDelegate(showsMainWindow: true, onWillTerminate: onWillTerminate)
        app.delegate = appDelegate

        let menuController = menuElements.map {
            NativeMenuController(appName: appName, menus: $0, onAbout: onAbout, onCheckForUpdates: onCheckForUpdates, onSettings: onSettings)
        }
        if let menuController {
            app.mainMenu = menuController.mainMenu
        }

        win.makeKeyAndOrderFront(nil)
        app.activate()
        app.run()

        SystemTray.destroyAll()
        renderTimer.invalidate()
        ImGui_ImplMetal_Bridge_Shutdown()
        ImGui_ImplOSX_Bridge_Shutdown()
        ImGui.DestroyContext(nil)
        _ = delegate
        _ = menuController
    }

    /// Signals the application to quit after the current frame.
    @MainActor
    public static func quit() {
        NSApplication.shared.terminate(nil)
    }

    /// Activates the application, bringing it to the foreground.
    /// No-op in headless offscreen capture mode.
    @MainActor
    public static func activate() {
        guard !HeadlessCaptureConfig.isHeadlessCaptureMode() else { return }
        NSApplication.shared.activate()
    }

    /// Brings all visible application windows to the front.
    /// No-op in headless offscreen capture mode.
    @MainActor
    public static func bringAllWindowsToFront() {
        guard !HeadlessCaptureConfig.isHeadlessCaptureMode() else { return }
        if NativeWindowManager.shared.isEnabled {
            NativeWindowManager.shared.bringAllToFront()
        } else {
            NSApplication.shared.activate()
            NSApplication.shared.arrangeInFront(nil)
        }
    }

    /// Cached C string pointer for the imgui.ini path, allocated once for the lifetime of the process.
    private static let cachedIniFilePath: UnsafePointer<CChar>? = {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            return nil
        }
        let dir = appSupport.appendingPathComponent("SwiftImGui")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("imgui.ini").path
        let utf8Count = path.utf8.count
        let cStr = UnsafeMutablePointer<CChar>.allocate(capacity: utf8Count + 1)
        path.withCString { src in
            cStr.initialize(from: src, count: utf8Count + 1)
        }
        return UnsafePointer(cStr)
    }()

    private nonisolated static func strings(
        _ pointers: UnsafePointer<UnsafePointer<CChar>?>?, count: Int32
    ) -> [String] {
        UnsafeBufferPointer(start: pointers, count: Int(count)).compactMap { $0.map { String(cString: $0) } }
    }

    private static func iniFilePath() -> UnsafePointer<CChar>? {
        cachedIniFilePath
    }
}

/// Passes the Mac's application events on to the app: quitting, opening files and links.
private class AppDelegate: NSObject, NSApplicationDelegate {
    var showsMainWindow: Bool
    var onWillTerminate: (() -> Void)?
    private var isFinishing = false

    init(showsMainWindow: Bool = true, onWillTerminate: (() -> Void)? = nil) {
        self.showsMainWindow = showsMainWindow
        self.onWillTerminate = onWillTerminate
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return showsMainWindow
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated {
            Application.onReopen?(flag)
        }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            Application.dispatchOpenURLs(urls)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            if isFinishing { return .terminateLater }
            let reply = Application.onShouldTerminate?() ?? .terminateNow
            guard reply == .terminateNow, let finish = Application.onFinishQuitting else { return reply }
            isFinishing = true
            Task { @MainActor in
                await finish()
                NSApplication.shared.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        onWillTerminate?()
    }
}

/// Draws the app into a picture instead of a window, for screenshots.
@MainActor
private final class HeadlessMetalRenderer<S: Scene> {
    let commandQueue: MTLCommandQueue
    let offscreenTexture: MTLTexture
    let renderPassDescriptor: MTLRenderPassDescriptor
    let logicalWidth: Float
    let logicalHeight: Float
    let dpiScale: Float
    let scene: S
    private var lastFrameTime: CFTimeInterval = 0

    init?(
        device: MTLDevice,
        commandQueue: MTLCommandQueue,
        logicalWidth: Float,
        logicalHeight: Float,
        dpiScale: Float,
        scene: S
    ) {
        let texDesc = HeadlessCaptureConfig.makeOffscreenTextureDescriptor(
            logicalWidth: logicalWidth,
            logicalHeight: logicalHeight,
            scale: dpiScale,
            hasUnifiedMemory: device.hasUnifiedMemory
        )
        guard let offscreenTexture = device.makeTexture(descriptor: texDesc) else {
            return nil
        }
        let renderPassDescriptor = MTLRenderPassDescriptor()
        renderPassDescriptor.colorAttachments[0].texture = offscreenTexture
        renderPassDescriptor.colorAttachments[0].loadAction = .clear
        renderPassDescriptor.colorAttachments[0].storeAction = .store

        self.commandQueue = commandQueue
        self.offscreenTexture = offscreenTexture
        self.renderPassDescriptor = renderPassDescriptor
        self.logicalWidth = logicalWidth
        self.logicalHeight = logicalHeight
        self.dpiScale = dpiScale
        self.scene = scene
    }

    func renderFrame() {
        if PlatinumIsDarkMode() {
            renderPassDescriptor.colorAttachments[0].clearColor = MTLClearColor(
                red: 32.0 / 255.0, green: 32.0 / 255.0, blue: 46.0 / 255.0, alpha: 1.0
            )
        } else {
            renderPassDescriptor.colorAttachments[0].clearColor = MTLClearColor(
                red: 102.0 / 255.0, green: 102.0 / 255.0, blue: 153.0 / 255.0, alpha: 1.0
            )
        }

        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
            return
        }

        Application.beginAnimationFrameCycle()
        ImGuiBootstrap.prepareFrame()
        ImGui_ImplMetal_Bridge_NewFrame(Unmanaged.passUnretained(renderPassDescriptor).toOpaque())

        let io = ImGui.GetIO()
        io.pointee.DisplaySize = ImVec2(logicalWidth, logicalHeight)
        io.pointee.DisplayFramebufferScale = ImVec2(dpiScale, dpiScale)
        let now = CACurrentMediaTime()
        if lastFrameTime > 0 {
            io.pointee.DeltaTime = max(1.0 / 240.0, min(0.1, Float(now - lastFrameTime)))
        } else {
            io.pointee.DeltaTime = 1.0 / 60.0
        }
        lastFrameTime = now
        io.pointee.AppFocused = true

        ImGuiBootstrap.applyFrameEnvironmentOverrides()
        ImGui.NewFrame()

        scene.render()
        WindowFocusTracker.shared.endFrame()

        ImGui.Render()

        guard let renderEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
            return
        }
        ImGui_ImplMetal_Bridge_RenderDrawData(
            ImGui.GetDrawData(),
            Unmanaged.passUnretained(commandBuffer as MTLCommandBuffer).toOpaque(),
            Unmanaged.passUnretained(renderEncoder as MTLRenderCommandEncoder).toOpaque()
        )
        renderEncoder.endEncoding()

        let capturePath = Application.pendingFramebufferCapturePath
        let captureCompletion = Application.pendingFramebufferCaptureCompletion
        if capturePath != nil {
            Application.pendingFramebufferCapturePath = nil
            Application.pendingFramebufferCaptureCompletion = nil
            HeadlessCaptureConfig.synchronizeTextureIfManaged(offscreenTexture, commandBuffer: commandBuffer)
        }
        commandBuffer.commit()
        if let path = capturePath {
            commandBuffer.waitUntilCompleted()
            HeadlessCaptureConfig.writeBGRA8Texture(offscreenTexture, to: path)
            captureCompletion?()
        }
    }
}

/// Draws the app into its single window.
private class MetalViewDelegate<S: Scene>: NSObject, MTKViewDelegate {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let view: MTKView
    let scene: S

    init(device: MTLDevice, commandQueue: MTLCommandQueue, view: MTKView, scene: S) {
        self.device = device
        self.commandQueue = commandQueue
        self.view = view
        self.scene = scene
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        if PlatinumIsDarkMode() {
            view.clearColor = MTLClearColor(
                red: 32.0 / 255.0, green: 32.0 / 255.0, blue: 46.0 / 255.0, alpha: 1.0
            )
        } else {
            view.clearColor = MTLClearColor(
                red: 102.0 / 255.0, green: 102.0 / 255.0, blue: 153.0 / 255.0, alpha: 1.0
            )
        }
        guard let renderPassDescriptor = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let drawable = view.currentDrawable else {
            return
        }

        ImGuiBootstrap.prepareFrame()

        ImGui_ImplMetal_Bridge_NewFrame(Unmanaged.passUnretained(renderPassDescriptor).toOpaque())
        ImGui_ImplOSX_Bridge_NewFrame(Unmanaged.passUnretained(self.view).toOpaque())
        ImGuiBootstrap.applyFrameEnvironmentOverrides()
        ImGui.NewFrame()

        scene.render()
        WindowFocusTracker.shared.endFrame()

        ImGui.Render()

        guard let renderEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
            return
        }

        ImGui_ImplMetal_Bridge_RenderDrawData(
            ImGui.GetDrawData(),
            Unmanaged.passUnretained(commandBuffer as MTLCommandBuffer).toOpaque(),
            Unmanaged.passUnretained(renderEncoder as MTLRenderCommandEncoder).toOpaque()
        )

        renderEncoder.endEncoding()
        let capturePath = Application.pendingFramebufferCapturePath
        let captureCompletion = Application.pendingFramebufferCaptureCompletion
        var captureTexture: MTLTexture?
        if capturePath != nil {
            Application.pendingFramebufferCapturePath = nil
            Application.pendingFramebufferCaptureCompletion = nil
            captureTexture = Self.blitToShared(drawable.texture, device: device, commandBuffer: commandBuffer)
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
        if let path = capturePath {
            if let shared = captureTexture {
                commandBuffer.waitUntilCompleted()
                HeadlessCaptureConfig.writeBGRA8Texture(shared, to: path)
            }
            captureCompletion?()
        }
    }

    private static func blitToShared(
        _ texture: MTLTexture,
        device: MTLDevice,
        commandBuffer: MTLCommandBuffer
    ) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: texture.pixelFormat,
            width: texture.width,
            height: texture.height,
            mipmapped: false
        )
        desc.storageMode = device.hasUnifiedMemory ? .shared : .managed
        desc.usage = [.shaderRead]
        guard let readable = device.makeTexture(descriptor: desc),
              let blit = commandBuffer.makeBlitCommandEncoder()
        else {
            fputs("Framebuffer capture: could not make blit target\n", stderr)
            return nil
        }
        blit.copy(from: texture, to: readable)
        if readable.storageMode == .managed {
            blit.synchronize(resource: readable)
        }
        blit.endEncoding()
        return readable
    }
}

#elseif os(Linux)

import Foundation
import CSDL3

/// The main application class for Linux (SDL3 + OpenGL 3.3, native Wayland & X11).
///
/// - When `showsMainWindow == false` (default for multi-window Platinum apps like `AfterTalkGUI`),
///   each top-level `Window(...)` owns its own native `SDL_Window` (`xdg_toplevel` on Wayland) and
///   dedicated `ImGuiContext` sharing a single `ImFontAtlas` and `SDL_GLContext`.
/// - When `showsMainWindow == true` (e.g. `--widget-gallery`), renders inside a single `SDL_Window`.
public final class Application {
    /// Shared singleton instance.
    public static let shared = Application()
    @MainActor private static var activeInstance: Application?

    /// When `false`, each top-level `Window(...)` owns its own native `SDL_Window` (Wayland/X11).
    public var showsMainWindow = true
    public var initialWindowSize: (width: Int32, height: Int32) = (1280, 720)
    public var appName: String?

    /// If set, the next OpenGL main-window frame is written to this PNG path.
    @MainActor public static var pendingFramebufferCapturePath: String?

    @MainActor public static var onDropFile: ((URL) -> Void)?
    @MainActor public static var onDropFiles: ((ExternalFileDropEvent) -> Void)?
    @MainActor public static var externalFileDragState: ExternalFileDragState = .inactive
    @MainActor public static var onReopen: ((Bool) -> Void)?
    @MainActor public static var onOpenURLs: (([URL]) -> Void)?
    /// Optional callback that returns `false` to keep the application running, for example while it asks the user.
    @MainActor public static var onShouldQuit: (() -> Bool)?
    /// What to finish before the program ends, once it may quit. It goes on drawing and handling events meanwhile.
    @MainActor public static var onFinishQuitting: (@MainActor () async -> Void)?
    @MainActor private static var isFinishing = false

    /// The picture that another program copied, if it offers it as PNG.
    @MainActor public static func clipboardPNG() -> Data? {
        var size = 0
        guard let bytes = SDL_GetClipboardData("image/png", &size) else { return nil }
        defer { SDL_free(bytes) }
        return size > 0 ? Data(bytes: bytes, count: size) : nil
    }

    /// The app's menus. There is no menu bar here, but Ctrl with the key of a menu item runs the item.
    @MainActor public static var menus: [any MenuBarElement] = []
    /// Whether the focused window takes all keys with Ctrl itself, because it controls another computer.
    @MainActor public static var forwardsControlKeys: () -> Bool = { false }
    @MainActor public static private(set) var needsAnimationFrame: Bool = false
    private static let redrawLock = NSLock()
    /// Only used while holding `redrawLock`.
    nonisolated(unsafe) private static var pendingRedrawFlag: Bool = false
    @MainActor private static var pendingSnapshots: [(url: URL, focusedOnly: Bool, completion: (() -> Void)?)] = []

    @MainActor
    public static func requestAnimationFrame() {
        needsAnimationFrame = true
    }

    nonisolated public static func requestRedraw() {
        redrawLock.lock()
        pendingRedrawFlag = true
        redrawLock.unlock()
    }

    nonisolated public static var hasPendingRedraw: Bool {
        redrawLock.lock()
        defer { redrawLock.unlock() }
        return pendingRedrawFlag
    }

    @MainActor
    internal static func beginAnimationFrameCycle() {
        needsAnimationFrame = false
        redrawLock.lock()
        pendingRedrawFlag = false
        redrawLock.unlock()
    }

    private var window: OpaquePointer?
    private var glContext: SDL_GLContext?
    private var rootContext: OpaquePointer?
    private var sharedFontAtlas: UnsafeMutablePointer<ImFontAtlas>?
    private var linuxHost: LinuxNativeWindowHost?
    private var pendingSingleWindowDropURLs: [URL] = []
    private var pendingSingleWindowDropPos: ImVec2?
    private var running = false
    private var iniFilenamePtr: UnsafeMutablePointer<CChar>?

    public init() {}

    @MainActor
    public static func requestSnapshot(to url: URL, focusedOnly: Bool = false, completion: (() -> Void)? = nil) {
        if NativeWindowManager.shared.isEnabled {
            NativeWindowManager.shared.requestSnapshot(to: url, focusedOnly: focusedOnly, completion: completion)
        } else {
            pendingSnapshots.append((url, focusedOnly, completion))
        }
    }

    @MainActor
    public static func activate() {
        // On Linux/Wayland, focusing/opening the target window raises it.
    }

    @MainActor
    public static func bringAllWindowsToFront() {
        if NativeWindowManager.shared.isEnabled {
            NativeWindowManager.shared.bringAllToFront()
        }
    }

    /// Runs the main application loop, rendering the given scene each frame.
    @MainActor
    public func run<S: Scene>(
        _ scene: S,
        onConfigure: ((Float) -> Void)? = nil,
        onWillTerminate: (() -> Void)? = nil
    ) {
        guard setup(onConfigure: onConfigure) else { return }
        Application.activeInstance = self
        defer { Application.activeInstance = nil }
        running = true

        while running {
            let frameStart = SDL_GetTicks()
            pollEvents()
            SystemTray.tickAll()

            if showsMainWindow {
                Application.beginAnimationFrameCycle()
                ImGuiBootstrap.prepareFrame()

                ImGui_ImplOpenGL3_NewFrame()
                ImGui_ImplSDL3_NewFrame()
                ImGuiBootstrap.applyFrameEnvironmentOverrides()
                ImGui.NewFrame()

                scene.render()
                WindowFocusTracker.shared.endFrame()

                ImGui.Render()

                var displayW: Int32 = 0
                var displayH: Int32 = 0
                SDL_GetWindowSizeInPixels(window, &displayW, &displayH)
                if PlatinumIsDarkMode() {
                    CImGui_GLClearViewport(displayW, displayH, 32.0 / 255.0, 32.0 / 255.0, 46.0 / 255.0, 1.0)
                } else {
                    CImGui_GLClearViewport(displayW, displayH, 102.0 / 255.0, 102.0 / 255.0, 153.0 / 255.0, 1.0)
                }
                ImGui_ImplOpenGL3_RenderDrawData(ImGui.GetDrawData())

                if let capturePath = Application.pendingFramebufferCapturePath {
                    Application.pendingFramebufferCapturePath = nil
                    captureGLFramebuffer(displayW: displayW, displayH: displayH, to: capturePath)
                }
                SDL_GL_SwapWindow(window)

                let snapshots = Application.pendingSnapshots
                Application.pendingSnapshots.removeAll()
                for snap in snapshots {
                    captureGLFramebuffer(displayW: displayW, displayH: displayH, to: snap.url.path)
                    snap.completion?()
                }
            } else {
                // Native Multi-Window Mode (Wayland xdg_toplevel / xdg_popup & X11)
                Application.beginAnimationFrameCycle()
                ImGuiBootstrap.prepareFrame()
                NativeWindowManager.shared.beginFrame()
                scene.render()
                WindowFocusTracker.shared.endFrame()
                NativeWindowManager.shared.endFrame()
            }

            // Pace to ~60 FPS while draining Foundation RunLoop / libdispatch / Swift MainActor
            let elapsed = SDL_GetTicks() - frameStart
            let remainingMs = elapsed < 16 ? (16 - elapsed) : 1
            _ = RunLoop.main.run(
                mode: .default,
                before: Date(timeIntervalSinceNow: Double(remainingMs) / 1000.0)
            )
        }

        onWillTerminate?()
        shutdown()
    }

    /// Signals the application to quit, unless `onShouldQuit` refuses. It ends after `onFinishQuitting`.
    @MainActor
    public static func quit() {
        guard !isFinishing, onShouldQuit?() ?? true else { return }
        guard let onFinishQuitting else { return endRunLoop() }
        isFinishing = true
        Task { @MainActor in
            await onFinishQuitting()
            endRunLoop()
        }
    }

    @MainActor
    private static func endRunLoop() {
        activeInstance?.running = false
        shared.running = false
    }

    // MARK: - Private

    private func captureGLFramebuffer(displayW: Int32, displayH: Int32, to path: String) {
        guard displayW > 0, displayH > 0 else { return }
        var pixels = [UInt8](repeating: 0, count: Int(displayW * displayH * 4))
        pixels.withUnsafeMutableBytes { ptr in
            CImGui_GLReadPixelsRGBA(displayW, displayH, ptr.baseAddress)
        }
        pixels.withUnsafeBytes { ptr in
            _ = CImGui_WritePNG(path, ptr.baseAddress, displayW, displayH, true)
        }
    }

    private static func iniFilePath() -> UnsafeMutablePointer<CChar>? {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/aftertalk", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let iniURL = base.appendingPathComponent("imgui.ini")
        return strdup(iniURL.path)
    }

    /// Attempts to create an SDL3 window and OpenGL context using Desktop OpenGL 3.3 Core first,
    /// falling back to OpenGL ES 3.0 (`#version 300 es`) on GPUs that do not expose Desktop GL 3.3
    /// (such as Raspberry Pi 4 / Pi 5 Broadcom V3D).
    @MainActor
    private func createGLWindowAndContext(
        title: String,
        width: Int32,
        height: Int32,
        flags: SDL_WindowFlags,
        forceGLES: Bool
    ) -> (window: OpaquePointer, context: SDL_GLContext, profile: OpenGLContextProfile)? {
        let profiles = OpenGLContextProfile.fallbackOrder(forceGLES: forceGLES)
        var lastError = ""

        for (index, profile) in profiles.enumerated() {
            SDL_GL_ResetAttributes()
            SDL_GL_SetAttribute(SDL_GL_CONTEXT_FLAGS, 0)
            SDL_GL_SetAttribute(
                SDL_GL_CONTEXT_PROFILE_MASK,
                Int32(profile.isES ? SDL_GL_CONTEXT_PROFILE_ES : SDL_GL_CONTEXT_PROFILE_CORE)
            )
            SDL_GL_SetAttribute(SDL_GL_CONTEXT_MAJOR_VERSION, profile.majorVersion)
            SDL_GL_SetAttribute(SDL_GL_CONTEXT_MINOR_VERSION, profile.minorVersion)
            SDL_GL_SetAttribute(SDL_GL_DOUBLEBUFFER, 1)
            SDL_GL_SetAttribute(SDL_GL_DEPTH_SIZE, 24)
            SDL_GL_SetAttribute(SDL_GL_STENCIL_SIZE, 8)

            guard let candidateWindow = SDL_CreateWindow(title, width, height, flags) else {
                lastError = SDL_GetError().map { String(cString: $0) } ?? "SDL_CreateWindow failed"
                continue
            }

            guard let candidateContext = SDL_GL_CreateContext(candidateWindow) else {
                lastError = SDL_GetError().map { String(cString: $0) } ?? "SDL_GL_CreateContext failed"
                SDL_DestroyWindow(candidateWindow)
                continue
            }

            guard SDL_GL_MakeCurrent(candidateWindow, candidateContext) else {
                lastError = SDL_GetError().map { String(cString: $0) } ?? "SDL_GL_MakeCurrent failed"
                SDL_GL_DestroyContext(candidateContext)
                SDL_DestroyWindow(candidateWindow)
                continue
            }

            guard CImGui_InitOpenGLLoaderForSDL3() else {
                lastError = "Failed to load OpenGL entry points via SDL_GL_GetProcAddress"
                SDL_GL_DestroyContext(candidateContext)
                SDL_DestroyWindow(candidateWindow)
                continue
            }

            if index > 0 {
                fputs(
                    "AfterTalk: Desktop OpenGL 3.3 Core unavailable (\(lastError)); using \(profile.name) (\(profile.glslVersion))\n",
                    stderr
                )
            }
            return (candidateWindow, candidateContext, profile)
        }

        fputs("AfterTalk: Failed to initialize OpenGL 3.3 Core or OpenGL ES 3.0 context: \(lastError)\n", stderr)
        return nil
    }

    @MainActor
    private func setup(onConfigure: ((Float) -> Void)?) -> Bool {
        // Set consistent Wayland app_id / X11 WM_CLASS ("aftertalk") before SDL_Init.
        _ = CSDL3_SetAppIDHint("aftertalk")
        _ = SDL_SetAppMetadata(appName ?? "AfterTalk", nil, "aftertalk")

        guard SDL_Init(SDL_INIT_VIDEO) else {
            fputs("SDL_Init failed\n", stderr)
            return false
        }
        let env = ProcessInfo.processInfo.environment
        let isWaylandDemo = env["AFTERTALK_WAYLAND_DEMO"] == "1"
        let forceGLES = env["AFTERTALK_FORCE_GLES"] == "1"
        if isWaylandDemo, let drv = SDL_GetCurrentVideoDriver() {
            fputs("SDL3 active video driver: \(String(cString: drv))\n", stderr)
        }

        let windowFlags: SDL_WindowFlags = showsMainWindow
            ? (CSDL3_WINDOW_OPENGL() | CSDL3_WINDOW_RESIZABLE() | CSDL3_WINDOW_HIGH_PIXEL_DENSITY())
            : (CSDL3_WINDOW_OPENGL() | CSDL3_WINDOW_HIDDEN() | CSDL3_WINDOW_HIGH_PIXEL_DENSITY())

        let title = appName ?? "AfterTalk"
        let winW: Int32 = showsMainWindow ? initialWindowSize.width : 1
        let winH: Int32 = showsMainWindow ? initialWindowSize.height : 1

        guard let created = createGLWindowAndContext(
            title: title,
            width: winW,
            height: winH,
            flags: windowFlags,
            forceGLES: forceGLES
        ) else {
            SDL_Quit()
            return false
        }
        let window = created.window
        let glContext = created.context
        let glProfile = created.profile
        self.window = window
        self.glContext = glContext
        _ = SDL_GL_SetSwapInterval(1)

        if isWaylandDemo {
            let glVersionStr = CImGui_GLGetVersionString().map { String(cString: $0) } ?? "unknown"
            fputs("SDL3 active GL profile: \(glProfile.name) (\(glProfile.glslVersion); \(glVersionStr))\n", stderr)
        }

        let rawScale = SDL_GetWindowDisplayScale(window)
        let dpiScale: Float = rawScale > 0.5 ? rawScale : 1.0
        iniFilenamePtr = Self.iniFilePath()

        if showsMainWindow {
            ImGuiBootstrap.configureContext(
                dpiScale: dpiScale,
                showsMainWindow: true,
                nativeWindowMode: false,
                iniFilename: UnsafePointer(iniFilenamePtr)
            )
            ImGui_ImplSDL3_InitForOpenGL(window, UnsafeMutableRawPointer(glContext))
            ImGui_ImplOpenGL3_Init(glProfile.glslVersion)

            onConfigure?(dpiScale)
            if ImGuiBootstrap.loadedFontCount == 0 {
                CImGui_LoadDefaultVectorFont(13.0 * dpiScale)
            }
        } else {
            guard let atlas = CImGui_CreateSharedFontAtlas(),
                  let rootCtx = ImGuiBootstrap.configureContext(
                    dpiScale: dpiScale,
                    showsMainWindow: false,
                    sharedFontAtlas: atlas,
                    nativeWindowMode: true,
                    iniFilename: UnsafePointer(iniFilenamePtr)
                  ) else {
                SDL_GL_DestroyContext(glContext)
                SDL_DestroyWindow(window)
                SDL_Quit()
                return false
            }
            sharedFontAtlas = atlas
            rootContext = rootCtx

            onConfigure?(dpiScale)
            if ImGuiBootstrap.loadedFontCount == 0 {
                CImGui_LoadDefaultVectorFont(13.0 * dpiScale)
            }

            let host = LinuxNativeWindowHost(
                bootstrapWindow: window,
                sharedGLContext: glContext,
                dpiScale: dpiScale,
                glslVersion: glProfile.glslVersion
            )
            linuxHost = host
            NativeWindowManager.shared.start(
                host: host,
                rootContext: rootCtx,
                sharedFontAtlas: atlas,
                iniFilename: UnsafePointer(iniFilenamePtr)
            )
        }

        return true
    }

    @MainActor
    private func pollEvents() {
        var event = SDL_Event()
        while SDL_PollEvent(&event) {
            if let linuxHost {
                if linuxHost.processEvent(&event) {
                    Application.quit()
                }
            } else {
                ImGui_ImplSDL3_ProcessEvent(&event)

                if event.type == SDL_EVENT_QUIT.rawValue {
                    Application.quit()
                }
                if event.type == SDL_EVENT_WINDOW_CLOSE_REQUESTED.rawValue,
                   event.window.windowID == SDL_GetWindowID(window) {
                    Application.quit()
                }
                if event.type == SDL_EVENT_DROP_BEGIN.rawValue {
                    pendingSingleWindowDropURLs.removeAll()
                    let pos = ImVec2(event.drop.x, event.drop.y)
                    pendingSingleWindowDropPos = pos
                    Application.externalFileDragState = ExternalFileDragState(
                        isActive: true,
                        windowKey: nil,
                        position: pos
                    )
                }
                if event.type == SDL_EVENT_DROP_POSITION.rawValue {
                    let pos = ImVec2(event.drop.x, event.drop.y)
                    pendingSingleWindowDropPos = pos
                    Application.externalFileDragState = ExternalFileDragState(
                        isActive: true,
                        windowKey: nil,
                        position: pos
                    )
                }
                if event.type == SDL_EVENT_DROP_FILE.rawValue,
                   let dataPtr = event.drop.data {
                    let path = String(cString: dataPtr)
                    pendingSingleWindowDropURLs.append(URL(fileURLWithPath: path))
                }
                if event.type == SDL_EVENT_DROP_COMPLETE.rawValue {
                    let urls = pendingSingleWindowDropURLs
                    let pos = pendingSingleWindowDropPos
                    pendingSingleWindowDropURLs.removeAll()
                    pendingSingleWindowDropPos = nil
                    Application.externalFileDragState = .inactive
                    if !urls.isEmpty {
                        if let onDropFiles = Application.onDropFiles {
                            onDropFiles(ExternalFileDropEvent(urls: urls, windowKey: nil, position: pos))
                        } else {
                            for url in urls {
                                Application.onDropFile?(url)
                            }
                        }
                    }
                }
            }
        }
    }

    @MainActor
    private func shutdown() {
        if NativeWindowManager.shared.isEnabled {
            NativeWindowManager.shared.stop()
            linuxHost = nil
            if let rootContext {
                ImGui.DestroyContext(rootContext)
                self.rootContext = nil
            }
            if let sharedFontAtlas {
                CImGui_DestroySharedFontAtlas(sharedFontAtlas)
                self.sharedFontAtlas = nil
            }
        } else {
            ImGui_ImplOpenGL3_Shutdown()
            ImGui_ImplSDL3_Shutdown()
            ImGui.DestroyContext(nil)
        }

        if let ptr = iniFilenamePtr {
            free(ptr)
            iniFilenamePtr = nil
        }

        SystemTray.destroyAll()

        SDL_GL_DestroyContext(glContext)
        SDL_DestroyWindow(window)
        SDL_Quit()

        window = nil
        glContext = nil
    }
}

#endif
