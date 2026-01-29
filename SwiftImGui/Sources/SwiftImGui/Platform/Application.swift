import CImGui

#if os(macOS)
import AppKit
import Metal
import MetalKit

/// The main application class that owns the NSWindow, Metal device, and ImGui context.
/// Drives the main render loop via MTKViewDelegate.
public final class Application {
    public init() {}

    /// Runs the main application loop, rendering the given scene each frame.
    /// This method does not return until the application exits.
    @MainActor
    public func run<S: Scene>(_ scene: S) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)

        // Create Metal device
        guard let device = MTLCreateSystemDefaultDevice() else {
            return
        }

        let commandQueue = device.makeCommandQueue()!

        // Create window
        let windowRect = NSRect(x: 0, y: 0, width: 1280, height: 720)
        let window = NSWindow(
            contentRect: windowRect,
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "SwiftImGui"
        window.center()

        // Create MTKView
        let mtkView = MTKView(frame: windowRect, device: device)
        mtkView.clearColor = MTLClearColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1.0)
        window.contentView = mtkView

        // Create ImGui context
        _ = ImGui.CreateContext(nil)
        let io = ImGui.GetIO()
        io.pointee.ConfigFlags |= Int32(ImGuiConfigFlags_NavEnableKeyboard.rawValue)
        io.pointee.ConfigFlags |= Int32(ImGuiConfigFlags_DockingEnable)

        // Initialize backends via C bridge
        ImGui_ImplMetal_Bridge_Init(Unmanaged.passUnretained(device).toOpaque())
        ImGui_ImplOSX_Bridge_Init(Unmanaged.passUnretained(mtkView).toOpaque())

        // Set up delegate for render loop
        let delegate = MetalViewDelegate(
            device: device,
            commandQueue: commandQueue,
            view: mtkView,
            scene: scene
        )
        mtkView.delegate = delegate

        // Disable MTKView's internal display link. It stops firing when the
        // window is fully occluded, and takes ~1.5s to restart when the window
        // becomes visible again (e.g. Cmd+Tab back). Instead, drive rendering
        // with our own timer that never stops but skips draws when occluded.
        // This avoids CAMetalLayer.nextDrawable() blocking the main thread
        // (1s default timeout) while occluded. The moment the window becomes
        // visible, the next timer tick (~16ms) renders a frame immediately.
        mtkView.isPaused = true
        mtkView.enableSetNeedsDisplay = false
        let renderTimer = DispatchSource.makeTimerSource(queue: .main)
        renderTimer.schedule(
            deadline: .now(),
            repeating: 1.0 / Double(mtkView.preferredFramesPerSecond),
            leeway: .milliseconds(1)
        )
        renderTimer.setEventHandler { [weak mtkView] in
            guard let mtkView = mtkView,
                  mtkView.window?.occlusionState.contains(.visible) == true else {
                return
            }
            mtkView.draw()
        }
        renderTimer.resume()

        // Set up app delegate for quit handling
        let appDelegate = AppDelegate()
        app.delegate = appDelegate

        // Show window and run
        window.makeKeyAndOrderFront(nil)
        app.activate()
        app.run()

        // Cleanup
        renderTimer.cancel()
        ImGui_ImplMetal_Bridge_Shutdown()
        ImGui_ImplOSX_Bridge_Shutdown()
        ImGui.DestroyContext(nil)

        // prevent delegate from being deallocated
        _ = delegate
    }

    /// Signals the application to quit after the current frame.
    public static func quit() {
        NSApplication.shared.terminate(nil)
    }
}

private class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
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
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}

#else

import CSDL3

/// The main application class that owns the SDL3 window, OpenGL context, and ImGui context.
/// Drives the main render loop each frame.
public final class Application {
    /// Shared singleton instance.
    public static let shared = Application()

    private var window: OpaquePointer?
    private var glContext: SDL_GLContext?
    private var running = false

    public init() {}

    /// Runs the main application loop, rendering the given scene each frame.
    /// This method does not return until the application exits.
    @MainActor
    public func run<S: Scene>(_ scene: S) {
        guard setup() else { return }
        running = true

        while running {
            pollEvents()

            // Flush deferred actions from last frame before starting the new one
            DeferredActionQueue.shared.flush()

            ImGui_ImplOpenGL3_NewFrame()
            ImGui_ImplSDL3_NewFrame()
            ImGui.NewFrame()

            scene.render()

            ImGui.Render()

            var displayW: Int32 = 0
            var displayH: Int32 = 0
            SDL_GetWindowSizeInPixels(window, &displayW, &displayH)
            glViewport(0, 0, displayW, displayH)

            glClearColor(0.1, 0.1, 0.1, 1.0)
            glClear(UInt32(GL_COLOR_BUFFER_BIT))

            ImGui_ImplOpenGL3_RenderDrawData(ImGui.GetDrawData())

            // Update and render additional platform windows (multi-viewport support).
            let io = ImGui.GetIO()
            if io.pointee.ConfigFlags & Int32(ImGuiConfigFlags_ViewportsEnable) != 0 {
                let backupWindow = SDL_GL_GetCurrentWindow()
                let backupContext = SDL_GL_GetCurrentContext()
                ImGui.UpdatePlatformWindows()
                ImGui.RenderPlatformWindowsDefault()
                SDL_GL_MakeCurrent(backupWindow, backupContext)
            }

            SDL_GL_SwapWindow(window)
        }

        shutdown()
    }

    /// Signals the application to quit after the current frame.
    public static func quit() {
        shared.running = false
    }

    // MARK: - Private

    private func setup() -> Bool {
        // Initialize SDL
        guard SDL_Init(SDL_INIT_VIDEO) else {
            return false
        }

        // OpenGL 3.3 Core
        SDL_GL_SetAttribute(SDL_GL_CONTEXT_FLAGS, 0)
        SDL_GL_SetAttribute(SDL_GL_CONTEXT_PROFILE_MASK, Int32(SDL_GL_CONTEXT_PROFILE_CORE))
        SDL_GL_SetAttribute(SDL_GL_CONTEXT_MAJOR_VERSION, 3)
        SDL_GL_SetAttribute(SDL_GL_CONTEXT_MINOR_VERSION, 3)

        // Double buffer and sRGB
        SDL_GL_SetAttribute(SDL_GL_DOUBLEBUFFER, 1)
        SDL_GL_SetAttribute(SDL_GL_DEPTH_SIZE, 24)
        SDL_GL_SetAttribute(SDL_GL_STENCIL_SIZE, 8)

        // Create window - use raw values since SDL_WINDOW_* are macros not importable to Swift
        let windowFlags: SDL_WindowFlags = 0x0000000000000002  // SDL_WINDOW_OPENGL
            | 0x0000000000000020  // SDL_WINDOW_RESIZABLE
            | 0x0000000000002000  // SDL_WINDOW_HIGH_PIXEL_DENSITY
        window = SDL_CreateWindow(
            "SwiftImGui",
            1280, 720,
            windowFlags
        )
        guard window != nil else {
            SDL_Quit()
            return false
        }

        // Create OpenGL context
        glContext = SDL_GL_CreateContext(window)
        guard glContext != nil else {
            SDL_DestroyWindow(window)
            SDL_Quit()
            return false
        }
        SDL_GL_MakeCurrent(window, glContext)
        SDL_GL_SetSwapInterval(1)  // VSync

        // Create ImGui context
        _ = ImGui.CreateContext(nil)
        let io = ImGui.GetIO()
        io.pointee.ConfigFlags |= Int32(ImGuiConfigFlags_NavEnableKeyboard.rawValue)
        io.pointee.ConfigFlags |= Int32(ImGuiConfigFlags_DockingEnable)
        io.pointee.ConfigFlags |= Int32(ImGuiConfigFlags_ViewportsEnable)

        // When viewports are enabled, tweak WindowRounding so platform windows
        // look consistent with the main viewport.
        if io.pointee.ConfigFlags & Int32(ImGuiConfigFlags_ViewportsEnable) != 0 {
            let style = ImGui.GetStyle()
            style.pointee.WindowRounding = 0.0
        }

        // Initialize platform/renderer backends
        ImGui_ImplSDL3_InitForOpenGL(window, UnsafeMutableRawPointer(glContext))
        ImGui_ImplOpenGL3_Init("#version 330")

        return true
    }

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
        }
    }

    private func shutdown() {
        ImGui_ImplOpenGL3_Shutdown()
        ImGui_ImplSDL3_Shutdown()
        ImGui.DestroyContext(nil)

        SDL_GL_DestroyContext(glContext)
        SDL_DestroyWindow(window)
        SDL_Quit()

        window = nil
        glContext = nil
    }
}

#endif
