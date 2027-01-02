# SwiftImGui

The interface library of the desktop app. The rules for writing app code with it are in [AGENTS.md](../../AGENTS.md#swiftimgui-declarative-ui-framework).

## Architecture
- SwiftImGui wraps Dear ImGui with a SwiftUI-inspired declarative API
- `Screen` protocol (like SwiftUI's `View`) — implement `@UIBuilder var body: Void`
- `@UIBuilder` is closure-based: `buildExpression` renders components immediately when the closure is evaluated
- Container components (`Window`, `Child`, `PopupModal`) store `() -> Void` closures, evaluate them at render time between Begin/End — this is what makes modifiers work correctly
- Pre-modifiers (`.styleColor`) work because the builder renders the FINAL `ModifiedComponent`, not the unwrapped base
- `.render()` is only called on top-level `Screen` instances in main.swift — never on individual components

## Common Mistakes (DO NOT REPEAT)
```swift
// WRONG: calling .render() on a component
Button("OK") { ... }.render()

// WRONG: using Raw {} for code that has declarative equivalents
Raw { ImGui.Spacing(); ImGui.Separator() }

// WRONG: using ImGui API directly
ImGui.TextUnformatted("hello", nil)

// WRONG: making a component a free function
func Icon(...) { IconRenderer.drawIcon(...) }

// CORRECT: component inside @UIBuilder body
@UIBuilder var body: Void {
    Button("OK") { ... }
    Spacing()
    Separator()
    Text("hello")
    Icon(for: item, size: 32, cache: cache)  // struct UIComponent
}

// CORRECT: imperative method becomes @UIBuilder
@UIBuilder func renderControls() -> Void {
    Text("Label:").alignTextToFramePadding()
    SameLine(spacing: 8)
    InputText("##field", text: $value)
}
```

## Component Quick Reference

| ImGui API | SwiftImGui Component |
|-----------|---------------------|
| `ImGui.Begin/End` | `Window(name, open:, flags:) { }` |
| `ImGui.BeginChild/EndChild` | `Child(id, size:, childFlags:) { }` |
| `ImGui.BeginPopupModal/EndPopup` | `PopupModal(name, flags:) { }` |
| `ImGui.Button` | `Button(label, size:) { action }` |
| `ImGui.TextUnformatted` | `Text(string)` |
| `ImGui.TextWrapped` | `TextWrapped(string)` |
| `ImGui.TextDisabled` | `TextDisabled(string)` |
| `ImGui.InputText` | `InputText(id, text: $binding)` |
| `ImGui.Separator` | `Separator()` |
| `ImGui.Spacing` | `Spacing()` |
| `ImGui.SameLine` | `SameLine(offsetFromStartX:, spacing:)` |
| `ImGui.Dummy` | `Dummy(size:)` |
| `ImGui.SetCursorPosX/Y` | `SetCursorPosX(x)` / `SetCursorPosY(y)` |
| `ImGui.SetCursorPos` | `SetCursorPos(pos)` |
| `ImGui.SetNextWindowSize` | `Window(name, size:, sizeCondition:) { }` |
| Custom `ImDrawList` drawing | `Canvas(width:, height:) { dl, rect in }` |
| `ImGui.SetNextItemWidth` | `SetNextItemWidth(width)` |
| `ImGui.BeginDisabled/EndDisabled` | `BeginDisabled(cond) { }` |
| `ImGui.BeginGroup/EndGroup` | `Group { }` |
| `ImGui.Image` | `Image(textureID:, size:)` |
| `ImGui.ProgressBar` | `ProgressBar(fraction:, size:)` |
| `ImGui.RadioButton` | `RadioButtonInt(label, value: $binding, buttonValue:)` |
| `ImGui.Checkbox` | `Checkbox(label, value: $binding)` |
| `ImGui.OpenPopup` | `OpenPopupTrigger(name, trigger: $binding)` |
| `ImGui.CloseCurrentPopup` | `CloseCurrentPopup()` |
| `ImGui.GetContentRegionAvail` | `ContentRegion { avail in }` |
| `ImGui.SetWindowFocus` | `SetWindowFocus(name)` |
| `ImGui.PushStyleColor/Pop` | `.styleColor(idx, color)` modifier |
| `ImGui.PushStyleVar/Pop` | `.styleVar(idx, val)` modifier |
| `ImGui.BeginTooltip` / `SetTooltip` | `.tooltip(string)` modifier (or `Tooltip.show` on a `Canvas`) |
| Custom hit testing | `TapArea(id, size:) { }.onTap { }.onDoubleTap { }` |
| `ImGui.Combo` | `Combo(id, currentItem: $binding, items:)` |

## Platform Fixes (Hard-Won Knowledge)
- **Window shadows**: Viewport windows need `window.hasShadow = YES` in `imgui_impl_osx.mm` (borderless NSWindows don't get shadows by default)
- **Scroll wheel routing**: `imgui_impl_osx.mm` scroll handler must update mouse position and viewport before dispatching wheel events, or scrolls go to wrong viewport
- **Get Info windows**: Use `NoResize` flag to prevent Platinum WDEF grow box/scroll gutters on dialog windows
