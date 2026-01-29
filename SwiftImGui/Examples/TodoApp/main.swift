import SwiftImGui
import CImGui
import Foundation

// MARK: - Todo Model

struct Todo: Identifiable {
    let id: Int
    var title: String
    var completed: Bool
}

// MARK: - Todo App State

final class TodoState {
    @State var todos: [Todo] = [
        Todo(id: 0, title: "Learn SwiftImGui", completed: false),
        Todo(id: 1, title: "Build a cool app", completed: false),
        Todo(id: 2, title: "Ship it!", completed: false),
    ]
    @State var newTodoText: String = ""
    @State var nextId: Int = 3
    @State var filterMode: Int32 = 0  // 0 = All, 1 = Active, 2 = Completed
}

// MARK: - Todo Scene

struct TodoScene: Scene {
    let state = TodoState()

    func render() {
        Window("Todo App", flags: Int32(ImGuiWindowFlags_MenuBar.rawValue)) {
            // Menu bar with filter options
            MenuBar {
                Menu("Filter") {
                    MenuItem("All") {
                        state.filterMode = 0
                    }
                    MenuItem("Active") {
                        state.filterMode = 1
                    }
                    MenuItem("Completed") {
                        state.filterMode = 2
                    }
                }
            }

            // Show current filter
            Raw {
                let filterNames = ["All", "Active", "Completed"]
                let name = filterNames[Int(state.filterMode)]
                ImGui.TextUnformatted("Filter: \(name)", nil)
            }

            // Header
            Text("My Todo List")
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.4, 0.8, 1.0, 1.0))

            Separator()

            // Input area for new todos
            HStack {
                InputTextWithHint("##new_todo", hint: "What needs to be done?", text: state.$newTodoText)
                    .itemWidth(300)
                Button("Add") {
                    addTodo()
                }
                    .disabled(state.newTodoText.isEmpty)
            }

            Spacing()

            // Statistics
            Raw {
                let total = state.todos.count
                let completed = state.todos.filter { $0.completed }.count
                let active = total - completed
                ImGui.TextUnformatted("\(active) active, \(completed) completed, \(total) total", nil)
            }

            // Progress bar
            Raw {
                let total = state.todos.count
                let completed = state.todos.filter { $0.completed }.count
                let fraction: Float = total > 0 ? Float(completed) / Float(total) : 0
                ImGui.ProgressBar(fraction, ImVec2(-Float.leastNormalMagnitude, 0), "\(completed)/\(total)")
            }

            Separator()

            // Todo list
            Child("todo_list", size: ImVec2(0, -30), childFlags: Int32(ImGuiChildFlags_Borders.rawValue)) {
                let filteredIndices = filteredTodoIndices()

                if filteredIndices.isEmpty {
                    Spacing()
                    TextDisabled("No items to show.")
                } else {
                    ForEachIndex(0..<filteredIndices.count) { i in
                        let todoIndex = filteredIndices[i]
                        todoRow(at: todoIndex)
                    }
                }
            }

            // Bottom action bar
            HStack(spacing: 20) {
                Button("Clear Completed") {
                    clearCompleted()
                }
                    .disabled(!state.todos.contains(where: { $0.completed }))

                Button("Mark All Complete") {
                    markAllComplete()
                }
                    .disabled(state.todos.allSatisfy(\.completed))
            }
        }
    }

    // MARK: - Subviews

    @UIBuilder
    private func todoRow(at index: Int) -> [UIComponent] {
        let todo = state.todos[index]

        Raw {
            ImGui.PushID(Int32(todo.id))
        }

        HStack {
            // Checkbox for completion
            Raw {
                var completed = todo.completed
                if ImGui.Checkbox("##completed", &completed) {
                    state.todos[index].completed = completed
                }
            }

            // Title text - strikethrough style if completed
            if todo.completed {
                TextDisabled(todo.title)
            } else {
                Text(todo.title)
            }

            // Delete button aligned to the right
            Raw {
                let availWidth = ImGui.GetContentRegionAvail().x
                let buttonWidth: Float = 60
                if availWidth > buttonWidth + 10 {
                    ImGui.SameLine(ImGui.GetCursorPosX() + availWidth - buttonWidth, -1)
                }
            }

            SmallButton("Delete") {
                removeTodo(at: index)
            }
                .styleColor(ImGuiCol(ImGuiCol_Button.rawValue), ImVec4(0.6, 0.2, 0.2, 1.0))
                .styleColor(ImGuiCol(ImGuiCol_ButtonHovered.rawValue), ImVec4(0.8, 0.3, 0.3, 1.0))
                .styleColor(ImGuiCol(ImGuiCol_ButtonActive.rawValue), ImVec4(0.9, 0.1, 0.1, 1.0))
        }

        Separator()

        Raw {
            ImGui.PopID()
        }
    }

    // MARK: - Actions

    private func addTodo() {
        let text = state.newTodoText.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        let todo = Todo(id: state.nextId, title: text, completed: false)
        state.todos.append(todo)
        state.nextId += 1
        state.newTodoText = ""
    }

    private func removeTodo(at index: Int) {
        state.todos.remove(at: index)
    }

    private func clearCompleted() {
        state.todos.removeAll { $0.completed }
    }

    private func markAllComplete() {
        for i in state.todos.indices {
            state.todos[i].completed = true
        }
    }

    private func filteredTodoIndices() -> [Int] {
        switch state.filterMode {
        case 1: // Active
            return state.todos.indices.filter { !state.todos[$0].completed }
        case 2: // Completed
            return state.todos.indices.filter { state.todos[$0].completed }
        default: // All
            return Array(state.todos.indices)
        }
    }
}

// MARK: - Entry Point

MainActor.assumeIsolated {
    let app = Application()
    app.run(TodoScene())
}
