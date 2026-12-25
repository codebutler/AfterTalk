// WidgetGalleryScreen.swift
// AfterTalkGUI
//
// Side-by-side visual catalog of every Platinum control AfterTalk draws.
// Layout mirrors the appearence reference demo so screenshots can be compared.

import Foundation
import CImGui
import SwiftImGui

@MainActor
final class WidgetGalleryState {
    static let shared = WidgetGalleryState()

    @State var checkboxOff = false
    @State var checkboxOn = true
    @State var checkboxMixed = false
    @State var radio: Int32 = 1
    @State var combo: Int32 = 0
    @State var comboInactive: Int32 = 0
    @State var editNormal = "Input field"
    @State var editFocused = "Focused"
    @State var editInactive = "Inactive"
    @State var captureFrames = 0
    @State var captured = false
}

private func galleryCol32(_ r: UInt8, _ g: UInt8, _ b: UInt8, _ a: UInt8 = 255) -> ImU32 {
    ImU32(r) | (ImU32(g) << 8) | (ImU32(b) << 16) | (ImU32(a) << 24)
}

/// Reserves a rect and draws a Platinum CDEF into it.
struct CDEFBox: UIComponent {
    let width: Float
    let height: Float
    var label: String? = nil
    var labelActive: Bool = true
    var labelPressed: Bool = false
    let draw: (UnsafeMutablePointer<ImDrawList>, Int32, Int32, Int32, Int32) -> Void

    func render() {
        let pos = ImGui.GetCursorScreenPos()
        if let dl = ImGui.GetWindowDrawList() {
            draw(dl,
                 Int32(pos.x.rounded(.down)),
                 Int32(pos.y.rounded(.down)),
                 Int32((pos.x + width).rounded(.down)),
                 Int32((pos.y + height).rounded(.down)))
            if let label {
                let size = ImGui.CalcTextSize(label, nil, false, 0)
                let color: ImU32
                if labelPressed {
                    color = galleryCol32(0xFF, 0xFF, 0xFF)
                } else if labelActive {
                    color = galleryCol32(0x00, 0x00, 0x00)
                } else {
                    color = galleryCol32(0x88, 0x88, 0x88)
                }
                dl.pointee.AddText(
                    nil, 0,
                    ImVec2(pos.x + (width - size.x) / 2,
                           pos.y + (height - size.y) / 2),
                    color, label, nil)
            }
        }
        ImGui.Dummy(ImVec2(width, height))
    }
}

/// Checkbox forced into ImGui's mixed/indeterminate glyph.
struct MixedCheckbox: UIComponent {
    let label: String
    let value: Binding<Bool>

    func render() {
        ImGui.PushItemFlag(ImGuiItemFlags(1 << 12), true)
        value.withUnsafeMutablePointer { ptr in
            _ = ImGui.Checkbox(label, ptr)
        }
        ImGui.PopItemFlag()
    }
}

@MainActor
struct WidgetGalleryScreen: Screen {
    let appState: AppState
    let state = WidgetGalleryState.shared

    @UIBuilder var body: Void {
        let isCaptureMode = appState.widgetGalleryCapturePath != nil
        let windowCond = ImGuiCond(isCaptureMode ? ImGuiCond_Always.rawValue : ImGuiCond_FirstUseEver.rawValue)
        SetNextWindowPos(ImVec2(16, 16))
            .condition(windowCond)
        SetNextWindowSize(ImVec2(1080, 700))
            .condition(windowCond)
        Window("Platinum Widget Gallery", open: appState.$showWidgetGallery) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .widgetGallery }
            TextDisabled("AfterTalk Platinum CDEF / WDEF drawing — \(platinumSchemes[appState.currentSchemeIndex].name) scheme")
            Spacing()
            Group {
                renderButtons()
                Spacing()
                Separator()
                Spacing()
                renderSelection()
                Spacing()
                Separator()
                Spacing()
                renderText()
                Spacing()
                Separator()
                Spacing()
                renderIndicators()
            }
            SameLine(spacing: 24)
            Group {
                renderSliders()
                Spacing()
                Separator()
                Spacing()
                renderContainers()
            }
            captureIfNeeded()
        }
    }

    // MARK: - Buttons (CDEF 23 / 2 / 25)

    @UIBuilder private func renderButtons() -> Void {
        Text("Push Button")
        Button("Normal", size: ImVec2(80, 20)) {}
        SameLine(spacing: 10)
        CDEFBox(width: 80, height: 20, label: "Pressed", labelPressed: true) { dl, l, t, r, b in
            platinum_draw_push_button(dl, l, t, r, b, true, true, false)
        }
        SameLine(spacing: 10)
        CDEFBox(width: 86, height: 26, label: "Default") { dl, l, t, r, b in
            platinum_draw_push_button(dl, l + 3, t + 3, r - 3, b - 3, true, false, true)
        }
        SameLine(spacing: 10)
        BeginDisabled(true) {
            Button("Inactive", size: ImVec2(80, 20)) {}
        }

        Spacing()
        Text("Bevel Button")
        CDEFBox(width: 80, height: 22, label: "Normal") { dl, l, t, r, b in
            platinum_draw_bevel_button(dl, l, t, r, b, true, false, false, 0)
        }
        SameLine(spacing: 10)
        CDEFBox(width: 80, height: 22, label: "Pressed", labelPressed: true) { dl, l, t, r, b in
            platinum_draw_bevel_button(dl, l, t, r, b, true, true, false, 0)
        }
        SameLine(spacing: 10)
        CDEFBox(width: 80, height: 22, label: "Toggle On") { dl, l, t, r, b in
            platinum_draw_bevel_button(dl, l, t, r, b, true, false, true, 0)
        }
        SameLine(spacing: 10)
        CDEFBox(width: 80, height: 22, label: "Inactive", labelActive: false) { dl, l, t, r, b in
            platinum_draw_bevel_button(dl, l, t, r, b, false, false, false, 0)
        }

        Spacing()
        Text("Popup Button")
        SetNextItemWidth(120)
        Combo("##popup_normal", currentItem: state.$combo, items: ["Menu Item", "Other"])
        SameLine(spacing: 10)
        CDEFBox(width: 120, height: 20, label: "Pressed", labelPressed: true) { dl, l, t, r, b in
            platinum_draw_popup_button(dl, l, t, r, b, true, true)
        }
        SameLine(spacing: 10)
        BeginDisabled(true) {
            SetNextItemWidth(100)
            Combo("##popup_off", currentItem: state.$comboInactive, items: ["Inactive"])
        }
    }

    // MARK: - Selection (CDEF 23 / 4)

    @UIBuilder private func renderSelection() -> Void {
        Text("Checkbox")
        Checkbox("Unchecked", value: state.$checkboxOff)
        SameLine(spacing: 16)
        Checkbox("Checked", value: state.$checkboxOn)
        SameLine(spacing: 16)
        MixedCheckbox(label: "Mixed", value: state.$checkboxMixed)
        SameLine(spacing: 16)
        BeginDisabled(true) {
            Checkbox("Inactive", value: state.$checkboxOff)
        }

        Spacing()
        Text("Radio Button")
        RadioButtonInt("Unselected", value: state.$radio, buttonValue: 0)
        SameLine(spacing: 16)
        RadioButtonInt("Selected", value: state.$radio, buttonValue: 1)
        SameLine(spacing: 16)
        BeginDisabled(true) {
            RadioButton("Inactive", active: false)
        }

        Spacing()
        Text("Disclosure")
        CDEFBox(width: 16, height: 16) { dl, l, t, r, b in
            platinum_draw_disclosure_triangle(dl, l, t, r, b, false, true, false)
        }
        SameLine(spacing: 6)
        Text("Closed")
        SameLine(spacing: 16)
        CDEFBox(width: 16, height: 16) { dl, l, t, r, b in
            platinum_draw_disclosure_triangle(dl, l, t, r, b, true, true, false)
        }
        SameLine(spacing: 6)
        Text("Open")
        SameLine(spacing: 16)
        CDEFBox(width: 16, height: 16) { dl, l, t, r, b in
            platinum_draw_disclosure_triangle(dl, l, t, r, b, false, true, true)
        }
        SameLine(spacing: 6)
        Text("Pressed")
        SameLine(spacing: 16)
        CDEFBox(width: 16, height: 16) { dl, l, t, r, b in
            platinum_draw_disclosure_triangle(dl, l, t, r, b, false, false, false)
        }
        SameLine(spacing: 6)
        Text("Inactive")
    }

    // MARK: - Sliders / scrollbars / progress / steppers (CDEF 3 / 24 / 5 / 6 / 7)

    @UIBuilder private func renderSliders() -> Void {
        Text("Slider")
        CDEFBox(width: 200, height: 24) { dl, l, t, r, b in
            platinum_draw_slider(dl, l, t, r, b, 0.30, true, false, true, 5)
        }
        SameLine(spacing: 16)
        CDEFBox(width: 24, height: 80) { dl, l, t, r, b in
            platinum_draw_slider(dl, l, t, r, b, 0.60, true, false, false, 5)
        }
        SameLine(spacing: 8)
        TextDisabled("Vertical")
        SameLine(spacing: 16)
        Group {
            CDEFBox(width: 130, height: 24) { dl, l, t, r, b in
                platinum_draw_slider(dl, l, t, r, b, 0.50, false, false, true, 0)
            }
            TextDisabled("Inactive")
        }

        Spacing()
        Text("Scrollbar")
        CDEFBox(width: 200, height: 16) { dl, l, t, r, b in
            platinum_draw_scrollbar_value(dl, l, t, r, b, 1, 30, 0, 100, true, false, 0)
        }
        SameLine(spacing: 16)
        CDEFBox(width: 16, height: 80) { dl, l, t, r, b in
            platinum_draw_scrollbar_value(dl, l, t, r, b, 0, 50, 0, 100, true, false, 0)
        }
        SameLine(spacing: 8)
        TextDisabled("Vertical")
        SameLine(spacing: 16)
        Group {
            CDEFBox(width: 200, height: 16) { dl, l, t, r, b in
                platinum_draw_scrollbar_value(dl, l, t, r, b, 1, 50, 0, 100, false, false, 0)
            }
            TextDisabled("Inactive")
        }

        Spacing()
        Text("Progress Bar")
        ProgressBar(fraction: 0.0, size: ImVec2(110, 14), overlay: "")
        SameLine(spacing: 12)
        ProgressBar(fraction: 0.5, size: ImVec2(110, 14), overlay: "")
        SameLine(spacing: 12)
        ProgressBar(fraction: 1.0, size: ImVec2(110, 14), overlay: "")
        SameLine(spacing: 12)
        ProgressBar(fraction: -1.0, size: ImVec2(120, 14), overlay: "")
        TextDisabled("   0%              50%             100%            Indeterminate")

        Spacing()
        Text("Steppers")
        CDEFBox(width: 13, height: 23) { dl, l, t, r, b in
            platinum_draw_little_arrows(dl, l, t, r, b, true, 0)
        }
        SameLine(spacing: 6)
        TextDisabled("Normal")
        SameLine(spacing: 16)
        CDEFBox(width: 13, height: 23) { dl, l, t, r, b in
            platinum_draw_little_arrows(dl, l, t, r, b, true, 1)
        }
        SameLine(spacing: 6)
        TextDisabled("Up")
        SameLine(spacing: 16)
        CDEFBox(width: 13, height: 23) { dl, l, t, r, b in
            platinum_draw_little_arrows(dl, l, t, r, b, true, 2)
        }
        SameLine(spacing: 6)
        TextDisabled("Down")
        SameLine(spacing: 24)
        Text("Chasing:")
        SameLine(spacing: 8)
        CDEFBox(width: 16, height: 16) { dl, l, t, r, b in
            platinum_draw_chasing_arrows(dl, l, t, r, b, 0, true)
        }
        SameLine(spacing: 9)
        CDEFBox(width: 16, height: 16) { dl, l, t, r, b in
            platinum_draw_chasing_arrows(dl, l, t, r, b, 2, true)
        }
        SameLine(spacing: 9)
        CDEFBox(width: 16, height: 16) { dl, l, t, r, b in
            platinum_draw_chasing_arrows(dl, l, t, r, b, 4, true)
        }
        SameLine(spacing: 9)
        CDEFBox(width: 16, height: 16) { dl, l, t, r, b in
            platinum_draw_chasing_arrows(dl, l, t, r, b, 6, true)
        }
    }

    // MARK: - Text (CDEF 17 / 18)

    @UIBuilder private func renderText() -> Void {
        Text("Static Text")
        Text("Normal label text")
        SameLine(spacing: 24)
        TextDisabled("Inactive label")

        Spacing()
        Text("Edit Text")
        SetNextItemWidth(150)
        InputText("##edit_normal", text: state.$editNormal)
        SameLine(spacing: 10)
        SetNextItemWidth(150)
        InputText("##edit_focus", text: state.$editFocused)
        SameLine(spacing: 10)
        BeginDisabled(true) {
            SetNextItemWidth(150)
            InputText("##edit_off", text: state.$editInactive)
        }
    }

    // MARK: - Containers (CDEF 10 / 8 / 22 / 11 / 14 / 21)

    @UIBuilder private func renderContainers() -> Void {
        Text("Group Box")
        CDEFBox(width: 140, height: 55) { dl, l, t, r, b in
            platinum_draw_group_box_titled(dl, l, t, r, b, true, 0, "Primary")
        }
        SameLine(spacing: 10)
        CDEFBox(width: 140, height: 55) { dl, l, t, r, b in
            platinum_draw_group_box_titled(dl, l, t, r, b, true, 1, "Secondary")
        }
        SameLine(spacing: 10)
        CDEFBox(width: 140, height: 55) { dl, l, t, r, b in
            platinum_draw_group_box_titled(dl, l, t, r, b, false, 0, "Inactive")
        }

        Spacing()
        Text("Tabs")
        CDEFBox(width: 300, height: 100) { dl, l, t, r, b in
            "Tab One".withCString { p0 in
                "Tab Two".withCString { p1 in
                    "Tab Three".withCString { p2 in
                        let ptrs: [UnsafePointer<CChar>?] = [p0, p1, p2]
                        ptrs.withUnsafeBufferPointer { buf in
                            platinum_draw_tabs_labeled(dl, l, t, r, b, buf.baseAddress, 3, 0, true, false)
                        }
                    }
                }
            }
        }

        Spacing()
        Group {
            CDEFBox(width: 120, height: 55) { dl, l, t, r, b in
                platinum_draw_list_box_frame(dl, l, t, r, b, true, false)
            }
            TextDisabled("List Box")
        }
        SameLine(spacing: 20)
        Group {
            CDEFBox(width: 60, height: 55) { dl, l, t, r, b in
                platinum_draw_image_well(dl, l, t, r, b, true, true)
            }
            TextDisabled("Image Well")
        }
        SameLine(spacing: 20)
        Group {
            CDEFBox(width: 100, height: 25) { dl, l, t, r, b in
                platinum_draw_placard(dl, l, t, r, b, true)
            }
            CDEFBox(width: 100, height: 25) { dl, l, t, r, b in
                platinum_draw_placard(dl, l, t, r, b, false)
            }
            TextDisabled("Placard")
        }
        SameLine(spacing: 20)
        Group {
            CDEFBox(width: 180, height: 20) { dl, l, t, r, b in
                platinum_draw_window_header(dl, l, t, r, b, true, 0)
            }
            TextDisabled("Window Header")
        }
    }

    // MARK: - Indicators (CDEF 9 / 12 / 19 / 20 / 16)

    @UIBuilder private func renderIndicators() -> Void {
        Text("Separator")
        CDEFBox(width: 170, height: 3) { dl, l, t, r, b in
            platinum_draw_separator(dl, l, t, r, b, true)
        }
        SameLine(spacing: 8)
        TextDisabled("(H)")
        SameLine(spacing: 16)
        CDEFBox(width: 3, height: 16) { dl, l, t, r, b in
            platinum_draw_separator(dl, l, t, r, b, true)
        }
        SameLine(spacing: 8)
        TextDisabled("(V)")

        Spacing()
        Text("Popup Arrow")
        CDEFBox(width: 9, height: 9) { dl, l, t, r, b in
            platinum_draw_popup_arrow(dl, l, t, r, b, 3, false, true, false)
        }
        SameLine(spacing: 6)
        TextDisabled("S")
        SameLine(spacing: 16)
        CDEFBox(width: 9, height: 9) { dl, l, t, r, b in
            platinum_draw_popup_arrow(dl, l, t, r, b, 2, false, true, false)
        }
        SameLine(spacing: 6)
        TextDisabled("N")
        SameLine(spacing: 16)
        CDEFBox(width: 9, height: 9) { dl, l, t, r, b in
            platinum_draw_popup_arrow(dl, l, t, r, b, 0, false, true, false)
        }
        SameLine(spacing: 6)
        TextDisabled("E")
        SameLine(spacing: 16)
        CDEFBox(width: 9, height: 9) { dl, l, t, r, b in
            platinum_draw_popup_arrow(dl, l, t, r, b, 1, false, true, false)
        }
        SameLine(spacing: 6)
        TextDisabled("W")

        Spacing()
        Group {
            CDEFBox(width: 50, height: 35) { dl, l, t, r, b in
                platinum_draw_picture_frame(dl, l, t, r, b)
            }
            TextDisabled("Picture")
        }
        SameLine(spacing: 20)
        Group {
            CDEFBox(width: 40, height: 35) { dl, l, t, r, b in
                platinum_draw_icon_frame(dl, l, t, r, b)
            }
            TextDisabled("Icon")
        }
        SameLine(spacing: 20)
        Group {
            CDEFBox(width: 70, height: 35) { _, _, _, _, _ in }
            TextDisabled("User Pane")
        }
    }

    // MARK: - Capture

    private func captureIfNeeded() {
        guard let path = appState.widgetGalleryCapturePath, !state.captured else { return }
        state.captureFrames += 1
        guard state.captureFrames >= 24 else { return }
        state.captured = true
        Application.pendingFramebufferCapturePath = path
        if appState.widgetGalleryShouldExit {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                Application.quit()
            }
        }
    }
}
