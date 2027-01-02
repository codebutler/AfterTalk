// HeadlessFrames.swift
// AfterTalkGUITests

import CImGui
@testable import SwiftImGui

/// Draws components without a window and a graphics device, and moves and clicks a pointer in them.
@MainActor
enum HeadlessFrames {
    static func run(size: ImVec2 = ImVec2(800, 600), _ body: () throws -> Void) rethrows {
        let previous = ImGui.GetCurrentContext()
        ImGuiBootstrap.configureContext(dpiScale: 1, showsMainWindow: true)
        let context = ImGui.GetCurrentContext()
        defer {
            ImGui.DestroyContext(context)
            ImGui.SetCurrentContext(previous)
        }
        let io = ImGui.GetIO()
        io.pointee.DisplaySize = size
        io.pointee.DeltaTime = 1.0 / 60
        io.pointee.IniFilename = nil
        io.pointee.BackendFlags |= Int32(ImGuiBackendFlags_RendererHasTextures.rawValue)
        io.pointee.AppFocused = true
        CImGui_LoadDefaultVectorFont(13)
        try body()
    }

    /// Draws one frame in which the next window fills the display from its top left corner.
    static func draw(pointer: ImVec2? = nil, button: Int32 = 0, isDown: Bool = false, @UIBuilder _ body: () -> Void) {
        let io = ImGui.GetIO()
        if let pointer {
            io.pointee.AddMousePosEvent(pointer.x, pointer.y)
            io.pointee.AddMouseButtonEvent(button, isDown)
        }
        ImGuiBootstrap.prepareFrame()
        ImGui.NewFrame()
        ImGui.SetNextWindowPos(ImVec2(0, 0), ImGuiCond(ImGuiCond_Always.rawValue), ImVec2(0, 0))
        body()
        WindowFocusTracker.shared.endFrame()
        ImGui.Render()
    }
}
