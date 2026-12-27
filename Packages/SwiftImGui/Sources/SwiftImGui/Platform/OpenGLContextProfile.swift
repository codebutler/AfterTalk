import Foundation

/// Describes a Linux SDL3 OpenGL / OpenGL ES context configuration and its matching
/// Dear ImGui `imgui_impl_opengl3` GLSL `#version` header string.
///
/// Desktop Linux systems with full OpenGL 3.3+ drivers use Desktop OpenGL 3.3 Core
/// (`#version 330`). Single-board computers such as Raspberry Pi 4 / Pi 5 (Broadcom V3D
/// GPU, exposing Desktop OpenGL 3.1 and OpenGL ES 3.1) fall back cleanly to OpenGL ES 3.0
/// (`#version 300 es`) when creating a Desktop OpenGL 3.3 Core context fails.
public struct OpenGLContextProfile: Equatable, Sendable {
    /// Human-readable profile name for diagnostics and logging.
    public let name: String
    /// `true` for OpenGL ES (`SDL_GL_CONTEXT_PROFILE_ES`), `false` for Desktop OpenGL Core (`SDL_GL_CONTEXT_PROFILE_CORE`).
    public let isES: Bool
    /// Major context version passed to `SDL_GL_CONTEXT_MAJOR_VERSION`.
    public let majorVersion: Int32
    /// Minor context version passed to `SDL_GL_CONTEXT_MINOR_VERSION`.
    public let minorVersion: Int32
    /// GLSL shader version directive passed to `ImGui_ImplOpenGL3_Init`.
    public let glslVersion: String

    /// Desktop OpenGL 3.3 Core profile (`#version 330`).
    public static let desktopGL33 = OpenGLContextProfile(
        name: "OpenGL 3.3 Core",
        isES: false,
        majorVersion: 3,
        minorVersion: 3,
        glslVersion: "#version 330"
    )

    /// OpenGL ES 3.0 profile (`#version 300 es`) for Raspberry Pi 4/5 V3D and embedded GPUs.
    public static let gles30 = OpenGLContextProfile(
        name: "OpenGL ES 3.0",
        isES: true,
        majorVersion: 3,
        minorVersion: 0,
        glslVersion: "#version 300 es"
    )

    /// Returns the ordered list of OpenGL context profiles to attempt during Linux startup.
    ///
    /// - Parameter forceGLES: When `true` (e.g. `AFTERTALK_FORCE_GLES=1`), skips Desktop OpenGL 3.3
    ///   and initializes OpenGL ES 3.0 directly.
    public static func fallbackOrder(forceGLES: Bool = false) -> [OpenGLContextProfile] {
        if forceGLES {
            return [.gles30]
        }
        return [.desktopGL33, .gles30]
    }
}
