import SwiftImGui
import CImGui

// MARK: - Demo Application

/// Demonstrates SwiftImGui's declarative API with common widget patterns.
final class DemoState {
    @State var showDemoWindow = true
    @State var showAnotherWindow = false
    @State var clearColor = ImVec4(x: 0.45, y: 0.55, z: 0.60, w: 1.00)
    @State var sliderValue: Float = 0.0
    @State var counter: Int = 0
    @State var inputText = ""
    @State var checkboxValue = false
    @State var comboIndex: Int32 = 0
    @State var dragValue: Float = 0.0
    @State var colorValue = ImVec4(x: 1.0, y: 0.0, z: 0.0, w: 1.0)
}

struct DemoScene: Scene {
    let state = DemoState()

    public func render() {
        // Main demo window
        Window("SwiftImGui Demo", flags: []) {
            Text("Welcome to SwiftImGui!")
            Text("A SwiftUI-like wrapper for Dear ImGui")

            Separator()

            // Basic widgets
            CollapsingHeader("Basic Widgets") {
                // Button with counter
                HStack {
                    Button("Click Me") {
                        state.counter += 1
                    }
                    Text("Count: \(state.counter)")
                }

                // Slider
                Slider("Speed", value: state.$sliderValue, in: 0...1)

                // Checkbox
                Checkbox("Enable Feature", isOn: state.$checkboxValue)

                // Text input
                InputText("Name", text: state.$inputText)

                // Drag
                DragFloat("Drag Value", value: state.$dragValue, speed: 0.01, min: 0, max: 1)
            }

            Separator()

            // Color editing
            CollapsingHeader("Colors") {
                ColorEdit4("Pick Color", color: state.$colorValue)
            }

            Separator()

            // Tree nodes
            CollapsingHeader("Trees") {
                TreeNode("Root") {
                    Text("Leaf A")
                    TreeNode("Branch") {
                        Text("Leaf B")
                        Text("Leaf C")
                    }
                }
            }

            Separator()

            // Tables
            CollapsingHeader("Tables") {
                Table("demo_table", columns: 3, flags: .Borders) {
                    TableSetupColumn("Name")
                    TableSetupColumn("Value")
                    TableSetupColumn("Action")
                    TableHeadersRow()

                    TableNextRow()
                    TableNextColumn()
                    Text("Item 1")
                    TableNextColumn()
                    Text("100")
                    TableNextColumn()
                    SmallButton("Edit") { }

                    TableNextRow()
                    TableNextColumn()
                    Text("Item 2")
                    TableNextColumn()
                    Text("200")
                    TableNextColumn()
                    SmallButton("Edit") { }
                }
            }

            Separator()

            // Tabs
            CollapsingHeader("Tabs") {
                TabBar("demo_tabs") {
                    TabItem("First") {
                        Text("Content of the first tab")
                    }
                    TabItem("Second") {
                        Text("Content of the second tab")
                    }
                    TabItem("Third") {
                        Text("Content of the third tab")
                    }
                }
            }

            Separator()

            // Menu bar example
            CollapsingHeader("Popups") {
                Button("Open Popup") {
                    ImGui.OpenPopup("demo_popup")
                }
                Popup("demo_popup") {
                    Text("This is a popup!")
                    Button("Close") {
                        ImGui.CloseCurrentPopup()
                    }
                }
            }

            Separator()

            // Raw escape hatch
            CollapsingHeader("Raw ImGui") {
                Raw {
                    ImGui.TextColored(ImVec4(x: 1, y: 1, z: 0, w: 1), "Direct ImGui call!")
                    ImGui.BulletText("Full API access when needed")
                }
            }

            Separator()

            // Modifier example
            Text("Styled Text")
                .styleColor(.Text, ImVec4(x: 0, y: 1, z: 0, w: 1))

            Button("Hover for tooltip") { }
                .tooltip("This is a tooltip!")
        }

        // Second window
        if state.showAnotherWindow {
            Window("Another Window", open: state.$showAnotherWindow) {
                Text("Hello from another window!")
                Button("Close") {
                    state.showAnotherWindow = false
                }
            }
        }
    }
}

// Entry point
let app = Application()
app.run(DemoScene())
