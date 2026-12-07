import SwiftImGui
import CImGui
#if os(macOS)
import AppKit
#endif

// MARK: - Viewport Demo State

final class ViewportDemoState {
    @State var showColorPicker = true
    @State var showControls = true
    @State var showAbout = false
    @State var color = ImVec4(0.4, 0.7, 1.0, 1.0)
    @State var sliderValue: Float = 0.5
    @State var counter: Int = 0
    @State var inputText = ""
    @State var checkboxA = false
    @State var checkboxB = true
}

// MARK: - Viewport Demo Scene

/// Demonstrates multi-viewport support: each ImGui window can be dragged
/// outside the main application window to become its own OS-level window.
struct ViewportDemoScene: Scene {
    let state: ViewportDemoState

    init(state: ViewportDemoState = ViewportDemoState()) {
        self.state = state
    }

    func render() {
        // Floating color picker window
        if state.showColorPicker {
            Raw {
                ImGui.SetNextWindowPos(ImVec2(100, 100), Int32(ImGuiCond_FirstUseEver.rawValue), ImVec2(0, 0))
                ImGui.SetNextWindowSize(ImVec2(300, 400), Int32(ImGuiCond_FirstUseEver.rawValue))
            }
            Window("Color Picker", open: state.$showColorPicker) {
                Text("Pick a color:")
                Raw {
                    var col = state.color
                    if ImGui.ColorPicker4("##picker", &col.x, 0, nil) {
                        state.color = col
                    }
                }

                Separator()

                Raw {
                    let c = state.color
                    ImGui.TextUnformatted(
                        String(format: "RGBA: (%.2f, %.2f, %.2f, %.2f)", c.x, c.y, c.z, c.w),
                        nil
                    )
                }
            }
        }

        // Floating controls window
        if state.showControls {
            Raw {
                ImGui.SetNextWindowPos(ImVec2(420, 100), Int32(ImGuiCond_FirstUseEver.rawValue), ImVec2(0, 0))
                ImGui.SetNextWindowSize(ImVec2(350, 400), Int32(ImGuiCond_FirstUseEver.rawValue))
            }
            Window("Controls", open: state.$showControls) {
                Text("Interactive Controls")
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(1.0, 0.8, 0.3, 1.0))

                Separator()

                Slider("Value", value: state.$sliderValue, in: 0...1)

                HStack {
                    Button("Increment") {
                        state.counter += 1
                    }
                    Button("Reset") {
                        state.counter = 0
                    }
                    Text("Count: \(state.counter)")
                }

                InputText("Text", text: state.$inputText)

                Separator()

                Checkbox("Option A", value: state.$checkboxA)
                Checkbox("Option B", value: state.$checkboxB)

                Separator()

                // Preview area using the selected color
                Raw {
                    let c = state.color
                    ImGui.ColorButton("##preview", c, 0, ImVec2(200, 40))
                }
                Text("Preview rectangle using selected color")

                Separator()

                Raw {
                    let io = ImGui.GetIO()
                    ImGui.TextUnformatted("Framerate: \(String(format: "%.1f", io.pointee.Framerate)) FPS", nil)
                }
            }
        }

        // About window
        if state.showAbout {
            Raw {
                ImGui.SetNextWindowPos(ImVec2(790, 100), Int32(ImGuiCond_FirstUseEver.rawValue), ImVec2(0, 0))
                ImGui.SetNextWindowSize(ImVec2(320, 250), Int32(ImGuiCond_FirstUseEver.rawValue))
            }
            Window("About", open: state.$showAbout) {
                Text("SwiftImGui")
                    .foregroundColor(ImVec4(0.4, 0.8, 1.0, 1.0))
                    + Text(" Viewport Demo")
                Separator()
                Text("This demo shows Dear ImGui's multi-viewport feature, which allows windows to be dragged outside the main application window to become independent OS-level windows.")
                    .wrapped()

                Spacing()

                Text("Powered by:")
                BulletText("Dear ImGui (docking branch)")
                    .wrapped()
                BulletText("Metal + AppKit backends")
                    .wrapped()
                BulletText("SwiftImGui declarative wrapper")
                    .wrapped()
            }
        }
    }
}

// MARK: - Entry Point

MainActor.assumeIsolated {
    let app = Application()
    app.showsMainWindow = false
    let state = ViewportDemoState()
    #if os(macOS)
    app.run(ViewportDemoScene(state: state)) {
        NativeMenu("File") {
            NativeMenuItem("New", shortcut: "n") { print("New") }
            NativeMenuSeparator()
            NativeMenuItem("Quit", shortcut: "q", action: #selector(NSApplication.terminate(_:)))
        }
        NativeMenu("Edit") {
            NativeMenuItem("Cut", shortcut: "x", action: #selector(NSText.cut(_:)))
            NativeMenuItem("Copy", shortcut: "c", action: #selector(NSText.copy(_:)))
            NativeMenuItem("Paste", shortcut: "v", action: #selector(NSText.paste(_:)))
        }
        NativeMenu("View") {
            NativeMenuItem("Show Color Picker", isChecked: { state.showColorPicker }) {
                state.showColorPicker.toggle()
            }
            NativeMenuItem("Show Controls", isChecked: { state.showControls }) {
                state.showControls.toggle()
            }
            NativeMenuItem("Show About", isChecked: { state.showAbout }) {
                state.showAbout.toggle()
            }
        }
    }
    #else
    app.run(ViewportDemoScene(state: state))
    #endif
}
