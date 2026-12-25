import CImGui

/// Wraps a base component with before/after hooks for applying
/// ImGui style pushes and pops around the component's render call.
public struct ModifiedComponent: UIComponent {
    let base: UIComponent
    let before: () -> Void
    let after: () -> Void

    public func render() {
        before()
        base.render()
        after()
    }
}

extension UIComponent {
    /// Creates a modified component with arbitrary before/after hooks.
    public func modifier(before: @escaping () -> Void = {}, after: @escaping () -> Void = {}) -> ModifiedComponent {
        ModifiedComponent(base: self, before: before, after: after)
    }

    /// Pushes a style color before rendering and pops it after.
    public func styleColor(_ idx: ImGuiCol, _ color: ImVec4) -> ModifiedComponent {
        modifier(
            before: { ImGui.PushStyleColor(idx, color) },
            after: { ImGui.PopStyleColor() }
        )
    }

    /// Pushes a float style variable before rendering and pops it after.
    public func styleVar(_ idx: ImGuiStyleVar, _ value: Float) -> ModifiedComponent {
        modifier(
            before: { ImGui.PushStyleVar(idx, value) },
            after: { ImGui.PopStyleVar() }
        )
    }

    /// Pushes an ImVec2 style variable before rendering and pops it after.
    public func styleVar(_ idx: ImGuiStyleVar, _ value: ImVec2) -> ModifiedComponent {
        modifier(
            before: { ImGui.PushStyleVar(idx, value) },
            after: { ImGui.PopStyleVar() }
        )
    }

    /// Pushes a font before rendering and pops it after.
    public func font(_ font: UnsafeMutablePointer<ImFont>) -> ModifiedComponent {
        modifier(
            before: { ImGui.PushFont(font) },
            after: { ImGui.PopFont() }
        )
    }

    /// Pushes an item width before rendering and pops it after.
    public func itemWidth(_ width: Float) -> ModifiedComponent {
        modifier(
            before: { ImGui.PushItemWidth(width) },
            after: { ImGui.PopItemWidth() }
        )
    }

    /// Pushes a text wrap position before rendering and pops it after.
    public func textWrapPos(_ wrapLocalPosX: Float = 0) -> ModifiedComponent {
        modifier(
            before: { ImGui.PushTextWrapPos(wrapLocalPosX) },
            after: { ImGui.PopTextWrapPos() }
        )
    }

    /// Pushes a disabled state before rendering and pops it after.
    public func disabled(_ disabled: Bool = true) -> ModifiedComponent {
        modifier(
            before: { ImGui.BeginDisabled(disabled) },
            after: { ImGui.EndDisabled() }
        )
    }

    /// Pushes a string ID before rendering and pops it after.
    public func id(_ strId: String) -> ModifiedComponent {
        modifier(
            before: {
                strId.withCString { cStr in
                    ImGui.PushID(cStr, cStr + strlen(cStr))
                }
            },
            after: { ImGui.PopID() }
        )
    }

    /// Pushes an integer ID before rendering and pops it after.
    public func id(_ intId: Int) -> ModifiedComponent {
        modifier(
            before: { ImGui.PushID(Int32(intId)) },
            after: { ImGui.PopID() }
        )
    }

    /// Pushes a clip rect before rendering and pops it after.
    public func clipRect(_ min: ImVec2, _ max: ImVec2, intersect: Bool = true) -> ModifiedComponent {
        modifier(
            before: { ImGui.PushClipRect(min, max, intersect) },
            after: { ImGui.PopClipRect() }
        )
    }

    /// Marks the control (e.g. `Checkbox`, `InputText`) as displaying a mixed/indeterminate value
    /// using Dear ImGui v1.93+'s official `ImGuiItemFlags_MixedValue`.
    public func mixedValue(_ isMixed: Bool = true) -> ModifiedComponent {
        modifier(
            before: { ImGui.PushItemFlag(ImGuiItemFlags(ImGuiItemFlags_MixedValue.rawValue), isMixed) },
            after: { ImGui.PopItemFlag() }
        )
    }

    /// Controls whether `InputText` applies edits on every keystroke (`true`, default) or only
    /// on validation / focus loss (`false`) using Dear ImGui v1.93+'s `ImGuiItemFlags_LiveEditOnInputText`.
    public func liveEdit(_ enabled: Bool) -> ModifiedComponent {
        modifier(
            before: { ImGui.PushItemFlag(ImGuiItemFlags(ImGuiItemFlags_LiveEditOnInputText.rawValue), enabled) },
            after: { ImGui.PopItemFlag() }
        )
    }

    /// Renders texture-backed widgets (e.g. classic 16×16 / 32×32 Mac icons) using crisp
    /// nearest-neighbor texture sampling via Dear ImGui v1.93.1's `DrawCallback_SetSamplerNearest`,
    /// restoring linear sampling immediately afterward.
    public func pixelArt(_ enabled: Bool = true) -> ModifiedComponent {
        modifier(
            before: {
                if enabled { CImGui_SetDrawListSamplerNearest(true) }
            },
            after: {
                if enabled { CImGui_SetDrawListSamplerNearest(false) }
            }
        )
    }
}
