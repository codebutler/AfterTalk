import SwiftImGui
import CImGui
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// MARK: - Node Editor Data Model

struct Pin {
    let id: Int
    let name: String
}

struct Node {
    let id: Int
    var name: String
    var pos: ImVec2
    var size: ImVec2
    let inputs: [Pin]
    let outputs: [Pin]
    var color: ImVec4
}

struct Connection {
    let id: Int
    let outputNodeId: Int
    let outputPinIndex: Int
    let inputNodeId: Int
    let inputPinIndex: Int
}

// MARK: - Node Editor State

final class NodeEditorState {
    @State var nodes: [Node] = [
        Node(
            id: 0, name: "Number",
            pos: ImVec2(50, 100), size: ImVec2(150, 80),
            inputs: [],
            outputs: [Pin(id: 0, name: "Value")],
            color: ImVec4(0.2, 0.4, 0.7, 1.0)
        ),
        Node(
            id: 1, name: "Multiply",
            pos: ImVec2(300, 80), size: ImVec2(150, 100),
            inputs: [Pin(id: 1, name: "A"), Pin(id: 2, name: "B")],
            outputs: [Pin(id: 3, name: "Result")],
            color: ImVec4(0.3, 0.6, 0.3, 1.0)
        ),
        Node(
            id: 2, name: "Output",
            pos: ImVec2(550, 120), size: ImVec2(150, 80),
            inputs: [Pin(id: 4, name: "Display")],
            outputs: [],
            color: ImVec4(0.7, 0.3, 0.3, 1.0)
        ),
    ]

    @State var connections: [Connection] = [
        Connection(id: 0, outputNodeId: 0, outputPinIndex: 0, inputNodeId: 1, inputPinIndex: 0),
        Connection(id: 1, outputNodeId: 1, outputPinIndex: 0, inputNodeId: 2, inputPinIndex: 0),
    ]

    @State var scrollOffset: ImVec2 = ImVec2(0, 0)
    @State var draggedNodeIndex: Int = -1
    @State var selectedNodeIndex: Int = -1
    @State var showGrid: Bool = true
    @State var nextConnectionId: Int = 2
}

// MARK: - Node Editor Scene

struct NodeEditorScene: Scene {
    let state = NodeEditorState()

    let gridColor = ImGui.ColorConvertFloat4ToU32(ImVec4(0.3, 0.3, 0.3, 0.4))
    let connectionColor = ImGui.ColorConvertFloat4ToU32(ImVec4(0.8, 0.8, 0.2, 0.8))
    let pinColor = ImGui.ColorConvertFloat4ToU32(ImVec4(0.9, 0.9, 0.9, 1.0))
    let pinRadius: Float = 5.0
    let gridStep: Float = 64.0

    func render() {
        // Main canvas window
        Window("Node Editor", flags: Int32(ImGuiWindowFlags_NoScrollbar.rawValue | ImGuiWindowFlags_NoScrollWithMouse.rawValue)) {
            // Toolbar
            HStack(spacing: 20) {
                Checkbox("Show Grid", value: state.$showGrid)
                Button("Reset View") {
                    state.scrollOffset = ImVec2(0, 0)
                }
                TextDisabled("Drag nodes to move them. Right-drag = pan canvas.")
            }

            Separator()

            // Canvas area
            Raw {
                renderCanvas()
            }
        }

        // Properties panel
        Window("Properties") {
            if state.selectedNodeIndex >= 0 && state.selectedNodeIndex < state.nodes.count {
                let node = state.nodes[state.selectedNodeIndex]
                SeparatorText("Node Properties")
                LabelText("ID", content: "\(node.id)")
                LabelText("Name", content: node.name)
                LabelText("Position", content: "(\(Int(node.pos.x)), \(Int(node.pos.y)))")

                Separator()

                SeparatorText("Inputs")
                if node.inputs.isEmpty {
                    TextDisabled("No inputs")
                }
                for pin in node.inputs {
                    BulletText(pin.name)
                }

                SeparatorText("Outputs")
                if node.outputs.isEmpty {
                    TextDisabled("No outputs")
                }
                for pin in node.outputs {
                    BulletText(pin.name)
                }

                Separator()

                SeparatorText("Connections")
                for conn in state.connections {
                    if conn.outputNodeId == node.id || conn.inputNodeId == node.id {
                        let srcName = state.nodes.first(where: { $0.id == conn.outputNodeId })?.name ?? "?"
                        let dstName = state.nodes.first(where: { $0.id == conn.inputNodeId })?.name ?? "?"
                        BulletText("\(srcName) -> \(dstName)")
                    }
                }
            } else {
                TextDisabled("Select a node to view properties.")
                Spacing()
                Text("Nodes: \(state.nodes.count)")
                Text("Connections: \(state.connections.count)")
            }
        }
    }

    // MARK: - Canvas Rendering

    private func renderCanvas() {
        let canvasPos = ImGui.GetCursorScreenPos()
        let canvasSize = ImGui.GetContentRegionAvail()
        let canvasMin = canvasPos
        let canvasMax = ImVec2(canvasPos.x + canvasSize.x, canvasPos.y + canvasSize.y)

        // Background
        let drawList = ImGui.GetWindowDrawList()!
        let bgColor = ImGui.ColorConvertFloat4ToU32(ImVec4(0.13, 0.13, 0.15, 1.0))
        drawList.pointee.AddRectFilled(canvasMin, canvasMax, bgColor, 0, 0)

        // Clip to canvas
        drawList.pointee.PushClipRect(canvasMin, canvasMax, true)

        // Draw grid
        if state.showGrid {
            let offset = state.scrollOffset
            var x = fmodf(offset.x, gridStep)
            while x < canvasSize.x {
                let lineX = canvasPos.x + x
                drawList.pointee.AddLine(
                    ImVec2(lineX, canvasMin.y),
                    ImVec2(lineX, canvasMax.y),
                    gridColor, 1.0
                )
                x += gridStep
            }
            var y = fmodf(offset.y, gridStep)
            while y < canvasSize.y {
                let lineY = canvasPos.y + y
                drawList.pointee.AddLine(
                    ImVec2(canvasMin.x, lineY),
                    ImVec2(canvasMax.x, lineY),
                    gridColor, 1.0
                )
                y += gridStep
            }
        }

        let offset = ImVec2(canvasPos.x + state.scrollOffset.x, canvasPos.y + state.scrollOffset.y)

        // Draw connections (bezier curves)
        for conn in state.connections {
            guard let srcNode = state.nodes.first(where: { $0.id == conn.outputNodeId }),
                  let dstNode = state.nodes.first(where: { $0.id == conn.inputNodeId }) else {
                continue
            }
            let srcPos = outputPinPosition(node: srcNode, pinIndex: conn.outputPinIndex, offset: offset)
            let dstPos = inputPinPosition(node: dstNode, pinIndex: conn.inputPinIndex, offset: offset)

            let dx = abs(dstPos.x - srcPos.x) * 0.5
            let cp1 = ImVec2(srcPos.x + dx, srcPos.y)
            let cp2 = ImVec2(dstPos.x - dx, dstPos.y)
            drawList.pointee.AddBezierCubic(srcPos, cp1, cp2, dstPos, connectionColor, 2.5, 0)
        }

        // Draw nodes
        for i in 0..<state.nodes.count {
            drawNode(drawList: drawList, nodeIndex: i, offset: offset)
        }

        // Draw pin circles on top of nodes
        for node in state.nodes {
            for j in 0..<node.inputs.count {
                let pos = inputPinPosition(node: node, pinIndex: j, offset: offset)
                drawList.pointee.AddCircleFilled(pos, pinRadius, pinColor, 12)
            }
            for j in 0..<node.outputs.count {
                let pos = outputPinPosition(node: node, pinIndex: j, offset: offset)
                drawList.pointee.AddCircleFilled(pos, pinRadius, pinColor, 12)
            }
        }

        drawList.pointee.PopClipRect()

        // Invisible button to capture mouse interactions on the canvas
        _ = ImGui.InvisibleButton("canvas", canvasSize, ImGuiButtonFlags(0))
        let isCanvasHovered = ImGui.IsItemHovered()

        // Handle scrolling (pan)
        if isCanvasHovered {
            let io = ImGui.GetIO()
            if ImGui.IsMouseDragging(ImGuiMouseButton(1), -1) {
                let delta = io.pointee.MouseDelta
                state.scrollOffset = ImVec2(
                    state.scrollOffset.x + delta.x,
                    state.scrollOffset.y + delta.y
                )
            }
        }

        // Handle node dragging
        let mousePos = ImGui.GetIO().pointee.MousePos

        if ImGui.IsMouseClicked(ImGuiMouseButton(0)) && isCanvasHovered {
            state.draggedNodeIndex = -1
            state.selectedNodeIndex = -1
            // Check nodes in reverse order (top-most first)
            for i in stride(from: state.nodes.count - 1, through: 0, by: -1) {
                let node = state.nodes[i]
                let nodeMin = ImVec2(offset.x + node.pos.x, offset.y + node.pos.y)
                let nodeMax = ImVec2(nodeMin.x + node.size.x, nodeMin.y + node.size.y)
                if mousePos.x >= nodeMin.x && mousePos.x <= nodeMax.x &&
                   mousePos.y >= nodeMin.y && mousePos.y <= nodeMax.y {
                    state.draggedNodeIndex = Int(i)
                    state.selectedNodeIndex = Int(i)
                    break
                }
            }
        }

        if ImGui.IsMouseDragging(ImGuiMouseButton(0), -1) && state.draggedNodeIndex >= 0 {
            let delta = ImGui.GetIO().pointee.MouseDelta
            let idx = state.draggedNodeIndex
            state.nodes[idx].pos = ImVec2(
                state.nodes[idx].pos.x + delta.x,
                state.nodes[idx].pos.y + delta.y
            )
        }

        if ImGui.IsMouseReleased(ImGuiMouseButton(0)) {
            state.draggedNodeIndex = -1
        }
    }

    // MARK: - Node Drawing

    private func drawNode(drawList: UnsafeMutablePointer<ImDrawList>, nodeIndex: Int, offset: ImVec2) {
        let node = state.nodes[nodeIndex]
        let nodeMin = ImVec2(offset.x + node.pos.x, offset.y + node.pos.y)
        let nodeMax = ImVec2(nodeMin.x + node.size.x, nodeMin.y + node.size.y)
        let headerMax = ImVec2(nodeMax.x, nodeMin.y + 24)

        let isSelected = (nodeIndex == state.selectedNodeIndex)
        let rounding: Float = 6.0

        // Node body
        let bodyColor = ImGui.ColorConvertFloat4ToU32(ImVec4(0.2, 0.2, 0.22, 0.95))
        drawList.pointee.AddRectFilled(nodeMin, nodeMax, bodyColor, rounding, 0)

        // Node header
        let headerColor = ImGui.ColorConvertFloat4ToU32(node.color)
        drawList.pointee.AddRectFilled(nodeMin, headerMax, headerColor, rounding, Int32(ImDrawFlags_RoundCornersTop.rawValue))

        // Node border
        let borderColor: UInt32
        if isSelected {
            borderColor = ImGui.ColorConvertFloat4ToU32(ImVec4(1.0, 0.8, 0.2, 1.0))
        } else {
            borderColor = ImGui.ColorConvertFloat4ToU32(ImVec4(0.5, 0.5, 0.5, 0.6))
        }
        let thickness: Float = isSelected ? 2.0 : 1.0
        drawList.pointee.AddRect(nodeMin, nodeMax, borderColor, rounding, 0, thickness)

        // Node title
        let titlePos = ImVec2(nodeMin.x + 8, nodeMin.y + 4)
        let white = ImGui.ColorConvertFloat4ToU32(ImVec4(1, 1, 1, 1))
        node.name.withCString { cStr in
            drawList.pointee.AddText(titlePos, white, cStr, cStr + strlen(cStr))
        }

        // Pin labels
        let labelColor = ImGui.ColorConvertFloat4ToU32(ImVec4(0.8, 0.8, 0.8, 1.0))
        for j in 0..<node.inputs.count {
            let pinPos = inputPinPosition(node: node, pinIndex: j, offset: offset)
            let labelPos = ImVec2(pinPos.x + pinRadius + 4, pinPos.y - 6)
            node.inputs[j].name.withCString { cStr in
                drawList.pointee.AddText(labelPos, labelColor, cStr, cStr + strlen(cStr))
            }
        }
        for j in 0..<node.outputs.count {
            let pinPos = outputPinPosition(node: node, pinIndex: j, offset: offset)
            // Right-align: estimate text width
            let textWidth: Float = Float(node.outputs[j].name.count) * 7
            let labelPos = ImVec2(pinPos.x - pinRadius - 4 - textWidth, pinPos.y - 6)
            node.outputs[j].name.withCString { cStr in
                drawList.pointee.AddText(labelPos, labelColor, cStr, cStr + strlen(cStr))
            }
        }
    }

    // MARK: - Pin Positioning

    private func inputPinPosition(node: Node, pinIndex: Int, offset: ImVec2) -> ImVec2 {
        let nodeTop = offset.y + node.pos.y
        let headerHeight: Float = 24
        let pinSpacing: Float = 22
        let y = nodeTop + headerHeight + 14 + Float(pinIndex) * pinSpacing
        let x = offset.x + node.pos.x
        return ImVec2(x, y)
    }

    private func outputPinPosition(node: Node, pinIndex: Int, offset: ImVec2) -> ImVec2 {
        let nodeTop = offset.y + node.pos.y
        let headerHeight: Float = 24
        let pinSpacing: Float = 22
        let y = nodeTop + headerHeight + 14 + Float(pinIndex) * pinSpacing
        let x = offset.x + node.pos.x + node.size.x
        return ImVec2(x, y)
    }
}

// MARK: - Entry Point

MainActor.assumeIsolated {
    let app = Application()
    app.run(NodeEditorScene())
}
