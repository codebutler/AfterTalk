import CImGui

#if os(macOS)
import AppKit
import CoreGraphics
import ImageIO
import Metal
import MetalKit
import UniformTypeIdentifiers

/// The main application class that owns the NSWindow, Metal device, and ImGui context.
/// Drives the main render loop via MTKViewDelegate.
public final class Application {
    /// When `false`, the main OS window is hidden and only viewport windows
    /// are shown. Requires `ImGuiConfigFlags_ViewportsEnable`. The render
    /// loop continues to run via timer even with the main window hidden.
    public var showsMainWindow = true
    public var initialWindowSize = NSSize(width: 1280, height: 720)
    /// Application display name used for the native macOS application menu (About/Hide/Quit).
    public var appName: String?

    /// If set, the next Metal main-window frame is written to this PNG path after encoding.
    nonisolated(unsafe) public static var pendingFramebufferCapturePath: String?

    public init() {}

    /// Callback invoked on the main thread when files are dropped onto any app window from macOS Finder.
    @MainActor public static var onDropFile: ((URL) -> Void)?

    /// Callback invoked on the main thread when the Dock icon is clicked with no visible windows (or on app reopen).
    @MainActor public static var onReopen: ((Bool) -> Void)?

    /// Optional callback to veto or confirm application termination (e.g., when background services are running).
    @MainActor public static var onShouldTerminate: (() -> NSApplication.TerminateReply)?

    /// Pending offscreen Metal snapshot request (captured cleanly after the next rendered frame).
    @MainActor private static var pendingSnapshot: (url: URL, focusedOnly: Bool, completion: (() -> Void)?)?

    /// Request a crisp Retina PNG snapshot of currently visible ImGui viewport windows.
    /// Pass `focusedOnly: true` to capture only the active/frontmost viewport window.
    @MainActor
    public static func requestSnapshot(to url: URL, focusedOnly: Bool = false, completion: (() -> Void)? = nil) {
        pendingSnapshot = (url, focusedOnly, completion)
    }

    /// Runs the main application loop with native macOS menus.
    /// This method does not return until the application exits.
    /// - Parameter onConfigure: Called after ImGui context and base font are
    ///   set up but before the render loop starts. Receives the DPI scale so
    ///   callers can load additional fonts at the correct pixel size.
    /// - Parameter onWillTerminate: Called just before the application terminates.
    @MainActor
    public func run<S: Scene>(
        _ scene: S,
        onConfigure: ((Float) -> Void)? = nil,
        onSettings: (() -> Void)? = nil,
        onWillTerminate: (() -> Void)? = nil,
        @NativeMenuBuilder menus: () -> [NativeMenuElement]
    ) {
        let menuElements = menus()
        run(scene, menuElements: menuElements, onConfigure: onConfigure, onSettings: onSettings, onWillTerminate: onWillTerminate)
    }

    /// Runs the main application loop, rendering the given scene each frame.
    /// This method does not return until the application exits.
    @MainActor
    public func run<S: Scene>(
        _ scene: S,
        onConfigure: ((Float) -> Void)? = nil,
        onWillTerminate: (() -> Void)? = nil
    ) {
        run(scene, menuElements: nil, onConfigure: onConfigure, onSettings: nil, onWillTerminate: onWillTerminate)
    }

    @MainActor
    private func run<S: Scene>(
        _ scene: S,
        menuElements: [NativeMenuElement]?,
        onConfigure: ((Float) -> Void)?,
        onSettings: (() -> Void)?,
        onWillTerminate: (() -> Void)?
    ) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)

        // Create Metal device
        guard let device = MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue() else {
            return
        }

        // Create ImGui context
        _ = ImGui.CreateContext(nil)
        let io = ImGui.GetIO()
        io.pointee.ConfigFlags |= Int32(ImGuiConfigFlags_NavEnableKeyboard.rawValue)
        io.pointee.ConfigFlags |= Int32(ImGuiConfigFlags_ViewportsEnable.rawValue)
        io.pointee.ConfigWindowsMoveFromTitleBarOnly = true
        // Viewport windows are borderless — ImGui draws its own title bar.

        // Use a stable absolute path for imgui.ini so window positions are
        // restored regardless of the working directory at launch time.
        let iniPath = Self.iniFilePath()
        io.pointee.IniFilename = iniPath

        // When the main window is not shown, force every ImGui window into
        // its own OS-level viewport.
        if !showsMainWindow {
            io.pointee.ConfigViewportsNoAutoMerge = true
        }

        // Create the main window + MTKView (or a bare NSView when windowless)
        let window: NSWindow?
        let hostView: NSView
        let mtkView: MTKView?

        if showsMainWindow {
            let windowRect = NSRect(x: 0, y: 0, width: initialWindowSize.width, height: initialWindowSize.height)
            let win = NSWindow(
                contentRect: windowRect,
                styleMask: [.titled, .closable, .resizable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            win.title = "SwiftImGui"
            win.center()

            let mtk = MTKView(frame: windowRect, device: device)
            mtk.clearColor = MTLClearColor(
                red: 102.0 / 255.0, green: 102.0 / 255.0, blue: 153.0 / 255.0, alpha: 1.0)
            win.contentView = mtk

            window = win
            hostView = mtk
            mtkView = mtk
        } else {
            // No visible main window. The OSX backend requires the view's
            // window to be non-nil (it queries minimized/focus state), so
            // create a 1x1 offscreen window. The tiny size ensures all
            // ImGui windows fall outside the main viewport bounds and get
            // their own platform (OS-level) windows rendered by
            // RenderPlatformWindowsDefault().
            let screenFrame = (NSScreen.main ?? NSScreen.screens.first)?.frame ?? NSRect(x: 0, y: 0, width: 1280, height: 720)
            let offscreen = NSWindow(
                contentRect: NSRect(
                    x: screenFrame.midX,
                    y: screenFrame.midY,
                    width: 1,
                    height: 1
                ),
                styleMask: .borderless,
                backing: .buffered,
                defer: false
            )
            offscreen.isReleasedWhenClosed = false
            let view = NSView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
            offscreen.contentView = view

            // Briefly order the window so NSWindow.screen is set (the OSX
            // backend uses bd->Window.screen for viewport window placement).
            // orderOut immediately hides it again.
            offscreen.orderBack(nil)
            offscreen.orderOut(nil)

            hostView = view
            window = offscreen
            mtkView = nil
        }

        // Scale UI for Retina displays. Load fonts at native pixel size for
        // crisp text, then set FontScaleDpi so ImGui maps back to logical points.
        // All style dimensions below are in logical points (no ScaleAllSizes double-scaling).
        let dpiScale = Float(NSScreen.main?.backingScaleFactor ?? 1.0)
        let style = ImGui.GetStyle()
        style.pointee.FontScaleDpi = 1.0 / dpiScale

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
        style.pointee.WindowTitleAlign = ImVec2(0.5, 0.5) // Centered title
        // Platinum frame: titlebar_inset(2) + FramePadding.x = 4 → FramePadding.x = 2
        style.pointee.FramePadding = ImVec2(2.0, 3.0)
        style.pointee.WindowPadding = ImVec2(8.0, 6.0)
        style.pointee.ItemSpacing = ImVec2(8.0, 4.0)
        style.pointee.ItemInnerSpacing = ImVec2(4.0, 4.0)
        style.pointee.CellPadding = ImVec2(6.0, 3.0)
        // Mac OS 9 scrollbar interior track is 15pt (matches WDEF 64 grow box: 22 - 7 = 15pt)
        style.pointee.ScrollbarSize = 15.0

        // Complete Platinum base color palette (eliminates all dark ImGui defaults)
        withUnsafeMutablePointer(to: &style.pointee.Colors) { colorsPtr in
            colorsPtr.withMemoryRebound(to: ImVec4.self, capacity: Int(ImGuiCol_COUNT.rawValue)) { colors in
                colors[Int(ImGuiCol_Text.rawValue)]                 = ImVec4(0.0, 0.0, 0.0, 1.0)
                colors[Int(ImGuiCol_TextDisabled.rawValue)]         = ImVec4(0.47, 0.47, 0.47, 1.0) // #777777
                colors[Int(ImGuiCol_WindowBg.rawValue)]             = ImVec4(0.87, 0.87, 0.87, 1.0) // #DDDDDD
                colors[Int(ImGuiCol_ChildBg.rawValue)]              = ImVec4(0.0, 0.0, 0.0, 0.0)
                colors[Int(ImGuiCol_PopupBg.rawValue)]              = ImVec4(0.87, 0.87, 0.87, 1.0) // #DDDDDD Platinum menu
                colors[Int(ImGuiCol_Border.rawValue)]               = ImVec4(0.0, 0.0, 0.0, 1.0)
                colors[Int(ImGuiCol_BorderShadow.rawValue)]         = ImVec4(0.0, 0.0, 0.0, 0.0)
                colors[Int(ImGuiCol_FrameBg.rawValue)]              = ImVec4(1.0, 1.0, 1.0, 1.0)
                colors[Int(ImGuiCol_FrameBgHovered.rawValue)]       = ImVec4(0.96, 0.96, 0.96, 1.0)
                colors[Int(ImGuiCol_FrameBgActive.rawValue)]        = ImVec4(0.93, 0.93, 0.93, 1.0)
                colors[Int(ImGuiCol_TitleBg.rawValue)]              = ImVec4(0.87, 0.87, 0.87, 1.0)
                colors[Int(ImGuiCol_TitleBgActive.rawValue)]        = ImVec4(0.80, 0.80, 0.80, 1.0)
                colors[Int(ImGuiCol_TitleBgCollapsed.rawValue)]     = ImVec4(0.87, 0.87, 0.87, 1.0)
                colors[Int(ImGuiCol_MenuBarBg.rawValue)]            = ImVec4(0.87, 0.87, 0.87, 1.0)
                colors[Int(ImGuiCol_ScrollbarBg.rawValue)]          = ImVec4(0.93, 0.93, 0.93, 1.0)
                colors[Int(ImGuiCol_ScrollbarGrab.rawValue)]        = ImVec4(0.73, 0.73, 0.73, 1.0)
                colors[Int(ImGuiCol_ScrollbarGrabHovered.rawValue)] = ImVec4(0.67, 0.67, 0.67, 1.0)
                colors[Int(ImGuiCol_ScrollbarGrabActive.rawValue)]  = ImVec4(0.60, 0.60, 0.60, 1.0)
                colors[Int(ImGuiCol_CheckMark.rawValue)]            = ImVec4(0.0, 0.0, 0.0, 1.0)
                colors[Int(ImGuiCol_SliderGrab.rawValue)]           = ImVec4(0.60, 0.60, 0.60, 1.0)
                colors[Int(ImGuiCol_SliderGrabActive.rawValue)]     = ImVec4(0.40, 0.40, 0.40, 1.0)
                colors[Int(ImGuiCol_Button.rawValue)]               = ImVec4(0.87, 0.87, 0.87, 1.0)
                colors[Int(ImGuiCol_ButtonHovered.rawValue)]        = ImVec4(0.80, 0.80, 0.80, 1.0)
                colors[Int(ImGuiCol_ButtonActive.rawValue)]         = ImVec4(0.60, 0.60, 0.60, 1.0)
                colors[Int(ImGuiCol_Separator.rawValue)]            = ImVec4(0.73, 0.73, 0.73, 1.0)
                colors[Int(ImGuiCol_SeparatorHovered.rawValue)]     = ImVec4(0.53, 0.53, 0.53, 1.0)
                colors[Int(ImGuiCol_SeparatorActive.rawValue)]      = ImVec4(0.33, 0.33, 0.33, 1.0)
                // WDEF 64 draws its own diagonal grow box — hide ImGui's resize triangle
                colors[Int(ImGuiCol_ResizeGrip.rawValue)]           = ImVec4(0.0, 0.0, 0.0, 0.0)
                colors[Int(ImGuiCol_ResizeGripHovered.rawValue)]    = ImVec4(0.0, 0.0, 0.0, 0.0)
                colors[Int(ImGuiCol_ResizeGripActive.rawValue)]     = ImVec4(0.0, 0.0, 0.0, 0.0)
                colors[Int(ImGuiCol_Tab.rawValue)]                  = ImVec4(0.80, 0.80, 0.80, 1.0)
                colors[Int(ImGuiCol_TabHovered.rawValue)]           = ImVec4(0.87, 0.87, 0.87, 1.0)
                colors[Int(ImGuiCol_TabSelected.rawValue)]          = ImVec4(0.93, 0.93, 0.93, 1.0)
                colors[Int(ImGuiCol_TableHeaderBg.rawValue)]        = ImVec4(0.87, 0.87, 0.87, 1.0)
                colors[Int(ImGuiCol_TableBorderStrong.rawValue)]    = ImVec4(0.60, 0.60, 0.60, 1.0)
                // Translucent black blends cleanly on both white rows and dark selected rows
                colors[Int(ImGuiCol_TableBorderLight.rawValue)]     = ImVec4(0.0, 0.0, 0.0, 0.13)
                colors[Int(ImGuiCol_TableRowBg.rawValue)]           = ImVec4(1.0, 1.0, 1.0, 1.0)
                colors[Int(ImGuiCol_TableRowBgAlt.rawValue)]        = ImVec4(0.97, 0.97, 0.97, 1.0)
                colors[Int(ImGuiCol_ModalWindowDimBg.rawValue)]     = ImVec4(0.0, 0.0, 0.0, 0.12)
                // Hide ImGui's nav cursor — Platinum uses its own focus ring (CDEF 17)
                colors[Int(ImGuiCol_NavCursor.rawValue)]            = ImVec4(0.0, 0.0, 0.0, 0.0)
                colors[Int(ImGuiCol_DragDropTarget.rawValue)]       = ImVec4(0.20, 0.20, 0.40, 0.75)
            }
        }

        // Apply default color scheme (Lavender)
        // c0=(0x99,0x99,0xCC), c1=(0xBB,0xBB,0xEE), c2=(0x77,0x77,0xAA), c3=(0x55,0x55,0x88), c4=(0x33,0x33,0x66)
        PlatinumSetColorScheme(
            0x99, 0x99, 0xCC,  // c0
            0xBB, 0xBB, 0xEE,  // c1
            0x77, 0x77, 0xAA,  // c2
            0x55, 0x55, 0x88,  // c3
            0x33, 0x33, 0x66   // c4
        )

        // Initialize backends via C bridge
        ImGui_ImplMetal_Bridge_Init(Unmanaged.passUnretained(device).toOpaque())
        ImGui_ImplMetal_Bridge_SetDevice(Unmanaged.passUnretained(device).toOpaque())
        ImGui_ImplOSX_Bridge_Init(Unmanaged.passUnretained(hostView).toOpaque())
        ImGui_ImplOSX_Bridge_SetFileDropCallback { cPath, _ in
            guard let cPath else { return }
            let path = String(cString: cPath)
            let url = URL(fileURLWithPath: path)
            DispatchQueue.main.async {
                Application.onDropFile?(url)
            }
        }

        // Let callers load additional fonts or configure ImGui.
        // Called after backend init so atlas builds (e.g. threshold) work.
        onConfigure?(dpiScale)

        // Build a fallback render pass descriptor with the correct pixel format
        // for windowless mode (Metal backend reads pixel format during NewFrame).
        guard let fallbackTexture = device.makeTexture(descriptor: {
            let texDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
            texDesc.usage = .renderTarget
            return texDesc
        }()) else {
            ImGui_ImplMetal_Bridge_Shutdown()
            ImGui_ImplOSX_Bridge_Shutdown()
            ImGui.DestroyContext(nil)
            return
        }
        let fallbackRPD: MTLRenderPassDescriptor = {
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = fallbackTexture
            rpd.colorAttachments[0].loadAction = .dontCare
            rpd.colorAttachments[0].storeAction = .dontCare
            return rpd
        }()

        // Set up delegate for MTKView-driven render loop (windowed mode)
        let delegate: MetalViewDelegate<S>?
        if let mtkView = mtkView {
            let d = MetalViewDelegate(
                device: device,
                commandQueue: commandQueue,
                view: mtkView,
                scene: scene
            )
            mtkView.delegate = d
            delegate = d

            // Disable MTKView's internal display link so we can drive
            // rendering with our own timer (see below).
            mtkView.isPaused = true
            mtkView.enableSetNeedsDisplay = false
        } else {
            delegate = nil
        }

        // Timer-driven render loop. Use NSTimer (via Timer) so it is
        // naturally integrated with NSApplication's run loop.
        let hasWindow = showsMainWindow
        nonisolated(unsafe) let fallbackRPDRef = fallbackRPD
        let renderTimer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak mtkView] _ in
            if hasWindow {
                // Windowed: drive through MTKView (which calls the delegate)
                guard let mtkView = mtkView else { return }
                if mtkView.window?.occlusionState.contains(.visible) != true {
                    return
                }
                mtkView.draw()
            } else {
                // Windowless: run ImGui frame directly, only viewport windows render
                DeferredActionQueue.shared.flush()

                ImGui_ImplMetal_Bridge_NewFrame(Unmanaged.passUnretained(fallbackRPDRef).toOpaque())
                ImGui_ImplOSX_Bridge_NewFrame(Unmanaged.passUnretained(hostView).toOpaque())
                if ProcessInfo.processInfo.environment["AFTERTALK_FORCE_INACTIVE"] == "1" {
                    ImGui.GetIO().pointee.AppFocused = false
                }
                ImGui.NewFrame()

                scene.render()

                ImGui.Render()

                ImGui.UpdatePlatformWindows()
                ImGui.RenderPlatformWindowsDefault()

                if let req = Application.pendingSnapshot {
                    Application.pendingSnapshot = nil
                    Application.captureViewportsPNG(
                        device: device,
                        commandQueue: commandQueue,
                        dpiScale: dpiScale,
                        focusedOnly: req.focusedOnly,
                        to: req.url
                    )
                    req.completion?()
                }
            }
        }
        RunLoop.current.add(renderTimer, forMode: .common)

        // Set up app delegate for quit handling
        let appDelegate = AppDelegate(showsMainWindow: showsMainWindow, onWillTerminate: onWillTerminate)
        app.delegate = appDelegate

        // Set native menu bar if provided (materialized after ImGui context exists)
        let menuController = menuElements.map {
            NativeMenuController(appName: appName, menus: $0, onSettings: onSettings)
        }
        if let menuController = menuController {
            app.mainMenu = menuController.mainMenu
        }

        // Show window and run
        if showsMainWindow {
            window?.makeKeyAndOrderFront(nil)
            app.activate()
        } else {
            // In windowless mode, viewport windows don't exist until the
            // first render tick. Activate after a short delay so that
            // AppKit brings the newly-created viewport windows to front.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                NSApp.activate()
            }
        }
        app.run()

        // Cleanup
        renderTimer.invalidate()
        ImGui_ImplMetal_Bridge_Shutdown()
        ImGui_ImplOSX_Bridge_Shutdown()
        ImGui.DestroyContext(nil)

        // prevent these from being deallocated during app.run()
        _ = delegate
        _ = menuController
    }

    /// Signals the application to quit after the current frame.
    @MainActor
    public static func quit() {
        NSApplication.shared.terminate(nil)
    }

    /// Brings all visible application windows to the front.
    @MainActor
    public static func bringAllWindowsToFront() {
        NSApplication.shared.activate()
        NSApplication.shared.arrangeInFront(nil)
    }

    /// Renders all visible ImGui viewports offscreen via Metal and saves a composited Retina PNG.
    @MainActor
    private static func captureViewportsPNG(
        device: MTLDevice,
        commandQueue: MTLCommandQueue,
        dpiScale: Float,
        focusedOnly: Bool,
        to url: URL
    ) {
        let scale = max(1.0, dpiScale)
        let platformIO = ImGui.GetPlatformIO()
        let vpVector = platformIO.pointee.Viewports
        guard vpVector.Size > 0, let vpData = vpVector.Data else { return }

        struct CapturedViewport {
            let image: CGImage
            let pos: ImVec2
            let size: ImVec2
            let isFocused: Bool
        }

        var captured: [CapturedViewport] = []
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bgraBitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)

        for i in 0..<Int(vpVector.Size) {
            guard let vp = vpData[i] else { continue }
            let sz = vp.pointee.Size
            guard sz.x > 4, sz.y > 4,
                  let drawData = vp.pointee.DrawData,
                  drawData.pointee.CmdListsCount > 0 else { continue }
            let isFocused = (vp.pointee.PlatformHandle != nil)
                && (Unmanaged<NSWindow>.fromOpaque(vp.pointee.PlatformHandle!).takeUnretainedValue().isKeyWindow)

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

            captured.append(CapturedViewport(image: cgImage, pos: vp.pointee.Pos, size: sz, isFocused: isFocused))
        }

        if focusedOnly {
            if let focused = captured.last(where: { $0.isFocused }) {
                captured = [focused]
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

        let outBitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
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

        guard let finalImage = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            return
        }
        CGImageDestinationAddImage(dest, finalImage, nil)
        CGImageDestinationFinalize(dest)
    }

    /// Cached C string pointer for the imgui.ini path, allocated once for the
    /// lifetime of the process. Uses ~/Library/Application Support/SwiftImGui/.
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

    private static func iniFilePath() -> UnsafePointer<CChar>? {
        cachedIniFilePath
    }
}

private class AppDelegate: NSObject, NSApplicationDelegate {
    var showsMainWindow: Bool
    var onWillTerminate: (() -> Void)?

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

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            Application.onShouldTerminate?() ?? .terminateNow
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        onWillTerminate?()
    }
}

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

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        // Nothing needed — ImGui picks up size from io.DisplaySize each frame.
    }

    func draw(in view: MTKView) {
        guard let renderPassDescriptor = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let drawable = view.currentDrawable else {
            return
        }

        // Flush deferred actions from last frame before starting the new one
        DeferredActionQueue.shared.flush()

        // Start new ImGui frame
        ImGui_ImplMetal_Bridge_NewFrame(Unmanaged.passUnretained(renderPassDescriptor).toOpaque())
        ImGui_ImplOSX_Bridge_NewFrame(Unmanaged.passUnretained(self.view).toOpaque())
        if ProcessInfo.processInfo.environment["AFTERTALK_FORCE_INACTIVE"] == "1" {
            ImGui.GetIO().pointee.AppFocused = false
        }
        ImGui.NewFrame()

        // Render user scene
        scene.render()

        // Finalize ImGui frame
        ImGui.Render()

        // Encode Metal commands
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
        var captureTexture: MTLTexture?
        if capturePath != nil {
            Application.pendingFramebufferCapturePath = nil
            captureTexture = Self.blitToShared(drawable.texture, device: device, commandBuffer: commandBuffer)
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
        if let path = capturePath, let shared = captureTexture {
            commandBuffer.waitUntilCompleted()
            Self.writePNG(shared, to: path)
        }

        // Update and render additional platform windows (multi-viewport support).
        let io = ImGui.GetIO()
        if io.pointee.ConfigFlags & Int32(ImGuiConfigFlags_ViewportsEnable.rawValue) != 0 {
            ImGui.UpdatePlatformWindows()
            ImGui.RenderPlatformWindowsDefault()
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
            mipmapped: false)
        desc.storageMode = .shared
        desc.usage = [.shaderRead]
        guard let readable = device.makeTexture(descriptor: desc),
              let blit = commandBuffer.makeBlitCommandEncoder()
        else {
            fputs("Framebuffer capture: could not make blit target\n", stderr)
            return nil
        }
        blit.copy(from: texture, to: readable)
        blit.endEncoding()
        return readable
    }

    private static func writePNG(_ texture: MTLTexture, to path: String) {
        let width = texture.width
        let height = texture.height
        let bytesPerRow = width * 4
        var pixels = Data(count: bytesPerRow * height)
        pixels.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            texture.getBytes(
                base, bytesPerRow: bytesPerRow,
                from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.union(
            CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue))
        guard let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(
                width: width, height: height,
                bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
                space: colorSpace, bitmapInfo: bitmapInfo,
                provider: provider, decode: nil, shouldInterpolate: false,
                intent: .defaultIntent)
        else {
            fputs("Framebuffer capture: could not build CGImage\n", stderr)
            return
        }

        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else {
            fputs("Framebuffer capture: could not create PNG destination\n", stderr)
            return
        }
        CGImageDestinationAddImage(dest, image, nil)
        if CGImageDestinationFinalize(dest) {
            fputs("Wrote framebuffer capture to \(path)\n", stderr)
        } else {
            fputs("Framebuffer capture: PNG finalize failed\n", stderr)
        }
    }
}

#else

import Foundation
import CSDL3

/// The main application class that owns the SDL3 window, OpenGL context, and ImGui context.
/// Drives the main render loop each frame.
public final class Application {
    /// Shared singleton instance.
    public static let shared = Application()
    nonisolated(unsafe) private static var activeInstance: Application?

    /// When `false`, the main OS window is hidden and only floating viewport windows are shown.
    public var showsMainWindow = true
    public var initialWindowSize: (width: Int32, height: Int32) = (1280, 720)
    public var appName: String?

    /// If set, the next OpenGL main-window frame is written to this PNG path.
    nonisolated(unsafe) public static var pendingFramebufferCapturePath: String?

    @MainActor public static var onDropFile: ((URL) -> Void)?
    @MainActor public static var onReopen: ((Bool) -> Void)?
    @MainActor private static var pendingSnapshot: (url: URL, focusedOnly: Bool, completion: (() -> Void)?)?

    private var window: OpaquePointer?
    private var glContext: SDL_GLContext?
    private var running = false
    private var iniFilenamePtr: UnsafeMutablePointer<CChar>?

    public init() {}

    @MainActor
    public static func requestSnapshot(to url: URL, focusedOnly: Bool = false, completion: (() -> Void)? = nil) {
        pendingSnapshot = (url, focusedOnly, completion)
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

            // Flush deferred actions from last frame before starting the new one
            DeferredActionQueue.shared.flush()

            ImGui_ImplOpenGL3_NewFrame()
            ImGui_ImplSDL3_NewFrame()
            ImGui.NewFrame()

            scene.render()

            ImGui.Render()

            if showsMainWindow {
                var displayW: Int32 = 0
                var displayH: Int32 = 0
                SDL_GetWindowSizeInPixels(window, &displayW, &displayH)
                glViewport(0, 0, displayW, displayH)
                glClearColor(102.0 / 255.0, 102.0 / 255.0, 153.0 / 255.0, 1.0)
                glClear(UInt32(GL_COLOR_BUFFER_BIT))
                ImGui_ImplOpenGL3_RenderDrawData(ImGui.GetDrawData())

                if let capturePath = Application.pendingFramebufferCapturePath {
                    Application.pendingFramebufferCapturePath = nil
                    if displayW > 0, displayH > 0 {
                        var pixels = [UInt8](repeating: 0, count: Int(displayW * displayH * 4))
                        pixels.withUnsafeMutableBytes { ptr in
                            glReadPixels(0, 0, displayW, displayH, GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), ptr.baseAddress)
                        }
                        pixels.withUnsafeBytes { ptr in
                            _ = CImGui_WritePNG(capturePath, ptr.baseAddress, displayW, displayH, true)
                        }
                    }
                }
                SDL_GL_SwapWindow(window)
            }

            // Update and render additional platform windows (multi-viewport support).
            let io = ImGui.GetIO()
            if io.pointee.ConfigFlags & Int32(ImGuiConfigFlags_ViewportsEnable.rawValue) != 0 {
                let backupWindow = SDL_GL_GetCurrentWindow()
                let backupContext = SDL_GL_GetCurrentContext()
                ImGui.UpdatePlatformWindows()
                ImGui.RenderPlatformWindowsDefault()
                SDL_GL_MakeCurrent(backupWindow, backupContext)
            }

            if let snap = Application.pendingSnapshot {
                Application.pendingSnapshot = nil
                if showsMainWindow {
                    var displayW: Int32 = 0
                    var displayH: Int32 = 0
                    SDL_GetWindowSizeInPixels(window, &displayW, &displayH)
                    if displayW > 0, displayH > 0 {
                        var pixels = [UInt8](repeating: 0, count: Int(displayW * displayH * 4))
                        pixels.withUnsafeMutableBytes { ptr in
                            glReadPixels(0, 0, displayW, displayH, GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), ptr.baseAddress)
                        }
                        pixels.withUnsafeBytes { ptr in
                            _ = CImGui_WritePNG(snap.url.path, ptr.baseAddress, displayW, displayH, true)
                        }
                    }
                }
                snap.completion?()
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

    /// Signals the application to quit after the current frame.
    public static func quit() {
        activeInstance?.running = false
        shared.running = false
    }

    // MARK: - Private

    private static func iniFilePath() -> UnsafeMutablePointer<CChar>? {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/aftertalk", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let iniURL = base.appendingPathComponent("imgui.ini")
        return strdup(iniURL.path)
    }

    @MainActor
    private func setup(onConfigure: ((Float) -> Void)?) -> Bool {
        _ = SDL_SetAppMetadata(appName ?? "AfterTalk", nil, nil)
        guard SDL_Init(SDL_INIT_VIDEO) else {
            fputs("SDL_Init failed\n", stderr)
            return false
        }

        // OpenGL 3.3 Core
        SDL_GL_SetAttribute(SDL_GL_CONTEXT_FLAGS, 0)
        SDL_GL_SetAttribute(SDL_GL_CONTEXT_PROFILE_MASK, Int32(SDL_GL_CONTEXT_PROFILE_CORE))
        SDL_GL_SetAttribute(SDL_GL_CONTEXT_MAJOR_VERSION, 3)
        SDL_GL_SetAttribute(SDL_GL_CONTEXT_MINOR_VERSION, 3)
        SDL_GL_SetAttribute(SDL_GL_DOUBLEBUFFER, 1)
        SDL_GL_SetAttribute(SDL_GL_DEPTH_SIZE, 24)
        SDL_GL_SetAttribute(SDL_GL_STENCIL_SIZE, 8)

        // Raw SDL_WindowFlags values (macros are not directly imported to Swift):
        // SDL_WINDOW_OPENGL = 0x2, SDL_WINDOW_HIDDEN = 0x8,
        // SDL_WINDOW_RESIZABLE = 0x20, SDL_WINDOW_HIGH_PIXEL_DENSITY = 0x2000
        let windowFlags: SDL_WindowFlags = showsMainWindow
            ? (0x0000000000000002 | 0x0000000000000020 | 0x0000000000002000)
            : (0x0000000000000002 | 0x0000000000000008 | 0x0000000000002000)

        let title = appName ?? "AfterTalk"
        let winW: Int32 = showsMainWindow ? initialWindowSize.width : 1
        let winH: Int32 = showsMainWindow ? initialWindowSize.height : 1
        window = SDL_CreateWindow(title, winW, winH, windowFlags)
        guard window != nil else {
            fputs("SDL_CreateWindow failed\n", stderr)
            SDL_Quit()
            return false
        }

        glContext = SDL_GL_CreateContext(window)
        guard glContext != nil else {
            fputs("SDL_GL_CreateContext failed\n", stderr)
            SDL_DestroyWindow(window)
            SDL_Quit()
            return false
        }
        SDL_GL_MakeCurrent(window, glContext)
        _ = SDL_GL_SetSwapInterval(1)

        // Create ImGui context
        _ = ImGui.CreateContext(nil)
        let io = ImGui.GetIO()
        io.pointee.ConfigFlags |= Int32(ImGuiConfigFlags_NavEnableKeyboard.rawValue)
        io.pointee.ConfigFlags |= Int32(ImGuiConfigFlags_ViewportsEnable.rawValue)
        io.pointee.ConfigWindowsMoveFromTitleBarOnly = true

        iniFilenamePtr = Self.iniFilePath()
        io.pointee.IniFilename = UnsafePointer(iniFilenamePtr)

        if !showsMainWindow {
            io.pointee.ConfigViewportsNoAutoMerge = true
        }

        // Query DPI scale for crisp font rasterization
        let rawScale = SDL_GetWindowDisplayScale(window)
        let dpiScale: Float = rawScale > 0.5 ? rawScale : 1.0
        let style = ImGui.GetStyle()
        style.pointee.FontScaleDpi = 1.0 / dpiScale

        // Classic Mac OS 9 Platinum appearance (identical to macOS)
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
        style.pointee.FramePadding = ImVec2(2.0, 3.0)
        style.pointee.WindowPadding = ImVec2(8.0, 6.0)
        style.pointee.ItemSpacing = ImVec2(8.0, 4.0)
        style.pointee.ItemInnerSpacing = ImVec2(4.0, 4.0)
        style.pointee.CellPadding = ImVec2(6.0, 3.0)
        style.pointee.ScrollbarSize = 15.0

        withUnsafeMutablePointer(to: &style.pointee.Colors) { colorsPtr in
            colorsPtr.withMemoryRebound(to: ImVec4.self, capacity: Int(ImGuiCol_COUNT.rawValue)) { colors in
                colors[Int(ImGuiCol_Text.rawValue)]                 = ImVec4(0.0, 0.0, 0.0, 1.0)
                colors[Int(ImGuiCol_TextDisabled.rawValue)]         = ImVec4(0.47, 0.47, 0.47, 1.0)
                colors[Int(ImGuiCol_WindowBg.rawValue)]             = ImVec4(0.87, 0.87, 0.87, 1.0)
                colors[Int(ImGuiCol_ChildBg.rawValue)]              = ImVec4(0.0, 0.0, 0.0, 0.0)
                colors[Int(ImGuiCol_PopupBg.rawValue)]              = ImVec4(0.87, 0.87, 0.87, 1.0)
                colors[Int(ImGuiCol_Border.rawValue)]               = ImVec4(0.0, 0.0, 0.0, 1.0)
                colors[Int(ImGuiCol_BorderShadow.rawValue)]         = ImVec4(0.0, 0.0, 0.0, 0.0)
                colors[Int(ImGuiCol_FrameBg.rawValue)]              = ImVec4(1.0, 1.0, 1.0, 1.0)
                colors[Int(ImGuiCol_FrameBgHovered.rawValue)]       = ImVec4(0.96, 0.96, 0.96, 1.0)
                colors[Int(ImGuiCol_FrameBgActive.rawValue)]        = ImVec4(0.93, 0.93, 0.93, 1.0)
                colors[Int(ImGuiCol_TitleBg.rawValue)]              = ImVec4(0.87, 0.87, 0.87, 1.0)
                colors[Int(ImGuiCol_TitleBgActive.rawValue)]        = ImVec4(0.80, 0.80, 0.80, 1.0)
                colors[Int(ImGuiCol_TitleBgCollapsed.rawValue)]     = ImVec4(0.87, 0.87, 0.87, 1.0)
                colors[Int(ImGuiCol_MenuBarBg.rawValue)]            = ImVec4(0.87, 0.87, 0.87, 1.0)
                colors[Int(ImGuiCol_ScrollbarBg.rawValue)]          = ImVec4(0.93, 0.93, 0.93, 1.0)
                colors[Int(ImGuiCol_ScrollbarGrab.rawValue)]        = ImVec4(0.73, 0.73, 0.73, 1.0)
                colors[Int(ImGuiCol_ScrollbarGrabHovered.rawValue)] = ImVec4(0.67, 0.67, 0.67, 1.0)
                colors[Int(ImGuiCol_ScrollbarGrabActive.rawValue)]  = ImVec4(0.60, 0.60, 0.60, 1.0)
                colors[Int(ImGuiCol_CheckMark.rawValue)]            = ImVec4(0.0, 0.0, 0.0, 1.0)
                colors[Int(ImGuiCol_SliderGrab.rawValue)]           = ImVec4(0.60, 0.60, 0.60, 1.0)
                colors[Int(ImGuiCol_SliderGrabActive.rawValue)]     = ImVec4(0.40, 0.40, 0.40, 1.0)
                colors[Int(ImGuiCol_Button.rawValue)]               = ImVec4(0.87, 0.87, 0.87, 1.0)
                colors[Int(ImGuiCol_ButtonHovered.rawValue)]        = ImVec4(0.80, 0.80, 0.80, 1.0)
                colors[Int(ImGuiCol_ButtonActive.rawValue)]         = ImVec4(0.60, 0.60, 0.60, 1.0)
                colors[Int(ImGuiCol_Separator.rawValue)]            = ImVec4(0.73, 0.73, 0.73, 1.0)
                colors[Int(ImGuiCol_SeparatorHovered.rawValue)]     = ImVec4(0.53, 0.53, 0.53, 1.0)
                colors[Int(ImGuiCol_SeparatorActive.rawValue)]      = ImVec4(0.33, 0.33, 0.33, 1.0)
                colors[Int(ImGuiCol_ResizeGrip.rawValue)]           = ImVec4(0.0, 0.0, 0.0, 0.0)
                colors[Int(ImGuiCol_ResizeGripHovered.rawValue)]    = ImVec4(0.0, 0.0, 0.0, 0.0)
                colors[Int(ImGuiCol_ResizeGripActive.rawValue)]     = ImVec4(0.0, 0.0, 0.0, 0.0)
                colors[Int(ImGuiCol_Tab.rawValue)]                  = ImVec4(0.80, 0.80, 0.80, 1.0)
                colors[Int(ImGuiCol_TabHovered.rawValue)]           = ImVec4(0.87, 0.87, 0.87, 1.0)
                colors[Int(ImGuiCol_TabSelected.rawValue)]          = ImVec4(0.93, 0.93, 0.93, 1.0)
                colors[Int(ImGuiCol_TableHeaderBg.rawValue)]        = ImVec4(0.87, 0.87, 0.87, 1.0)
                colors[Int(ImGuiCol_TableBorderStrong.rawValue)]    = ImVec4(0.60, 0.60, 0.60, 1.0)
                colors[Int(ImGuiCol_TableBorderLight.rawValue)]     = ImVec4(0.0, 0.0, 0.0, 0.13)
                colors[Int(ImGuiCol_TableRowBg.rawValue)]           = ImVec4(1.0, 1.0, 1.0, 1.0)
                colors[Int(ImGuiCol_TableRowBgAlt.rawValue)]        = ImVec4(0.97, 0.97, 0.97, 1.0)
                colors[Int(ImGuiCol_ModalWindowDimBg.rawValue)]     = ImVec4(0.0, 0.0, 0.0, 0.12)
                colors[Int(ImGuiCol_NavCursor.rawValue)]            = ImVec4(0.0, 0.0, 0.0, 0.0)
                colors[Int(ImGuiCol_DragDropTarget.rawValue)]       = ImVec4(0.20, 0.20, 0.40, 0.75)
            }
        }

        // Apply default color scheme (Lavender)
        PlatinumSetColorScheme(
            0x99, 0x99, 0xCC,
            0xBB, 0xBB, 0xEE,
            0x77, 0x77, 0xAA,
            0x55, 0x55, 0x88,
            0x33, 0x33, 0x66
        )

        // Initialize platform/renderer backends
        ImGui_ImplSDL3_InitForOpenGL(window, UnsafeMutableRawPointer(glContext))
        ImGui_ImplOpenGL3_Init("#version 330")

        onConfigure?(dpiScale)

        return true
    }

    @MainActor
    private func pollEvents() {
        var event = SDL_Event()
        while SDL_PollEvent(&event) {
            ImGui_ImplSDL3_ProcessEvent(&event)

            if event.type == SDL_EVENT_QUIT.rawValue {
                running = false
            }
            if event.type == SDL_EVENT_WINDOW_CLOSE_REQUESTED.rawValue,
               event.window.windowID == SDL_GetWindowID(window) {
                running = false
            }
            if event.type == SDL_EVENT_DROP_FILE.rawValue,
               let dataPtr = event.drop.data {
                let path = String(cString: dataPtr)
                Application.onDropFile?(URL(fileURLWithPath: path))
            }
        }
    }

    private func shutdown() {
        ImGui_ImplOpenGL3_Shutdown()
        ImGui_ImplSDL3_Shutdown()
        ImGui.DestroyContext(nil)

        if let ptr = iniFilenamePtr {
            free(ptr)
            iniFilenamePtr = nil
        }

        SDL_GL_DestroyContext(glContext)
        SDL_DestroyWindow(window)
        SDL_Quit()

        window = nil
        glContext = nil
    }
}

#endif
