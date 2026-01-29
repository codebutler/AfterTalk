import CImGui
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
