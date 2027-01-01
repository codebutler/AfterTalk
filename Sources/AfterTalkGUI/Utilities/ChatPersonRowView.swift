// ChatPersonRowView.swift
// AfterTalkGUI

import AfterTalkClient
import CImGui
import SwiftImGui

/// A row in the list of people of a chat window, with the presence at the right: a computer with AfterTalk as a gray
/// heading, someone at a vintage Mac with a picture and the name of the model, or a name alone.
@MainActor
struct ChatPersonRowView: Screen {
    let row: ChatPersonRow
    let isSelected: Bool

    private static let lineHeight: Float = 20
    private static let macHeight: Float = 34

    static func height(of row: ChatPersonRow) -> Float { row.device == nil ? lineHeight : macHeight }

    @UIBuilder var body: Void {
        Canvas(size: ImVec2(UI.contentRegionAvail.x - 6, Self.height(of: row))) { dl, rect in draw(dl, rect) }
            .tooltip(row.detail)
    }

    private func draw(_ dl: UnsafeMutablePointer<ImDrawList>, _ rect: Canvas.Rect) {
        let isHeading = row.kind == .computer
        if isHeading, !isSelected {
            // From border to border, like the highlight of a selected row.
            let (left, right) = (dl.pointee.GetClipRectMin().x, dl.pointee.GetClipRectMax().x)
            let gap = (UI.itemSpacing.y / 2).rounded(.down)
            platinum_draw_list_header_cell(
                dl, Int32(left), Int32(rect.minY - gap), Int32(right.rounded(.up)), Int32(rect.maxY + gap),
                PlatinumIsWindowActive(), false, false, true, false, false
            )
        }

        let icons = SystemIconTextures.shared
        var icon = icons.peer16
        let text = ImVec2(rect.minX + 22, rect.minY + 4)
        if let device = row.device {
            // The same model as in the Network Map.
            icon = icons.vintageHardwareIcon16(for: VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: device))
            draw(
                device, at: ImVec2(text.x, rect.minY + 19), to: rect.maxX, font: AppFonts.geneva, size: 12, color: detailColor, dl
            )
        }
        if icon != ImTextureID_Invalid {
            let corner = ImVec2(rect.minX, rect.minY + 2)
            dl.pointee.AddImage(
                ImTextureRef(icon), corner, ImVec2(corner.x + 16, corner.y + 16), ImVec2(0, 0), ImVec2(1, 1), 0xFFFF_FFFF
            )
        }

        StatusDot.draw(dl: dl, x: rect.maxX - StatusDot.diameter, y: text.y + 3, state: presence.light)
        let end = rect.maxX - StatusDot.diameter - 4
        let word = row.isThisComputer ? "This computer" : presence.word
        let start = end - UI.calcTextSize(word, font: AppFonts.geneva).x
        draw(word, at: ImVec2(start, text.y), to: end + 1, font: AppFonts.geneva, size: 12, color: detailColor, dl)
        draw(
            row.title, at: text, to: start - 6, font: isHeading ? AppFonts.charcoalSmall : AppFonts.genevaList, size: 13,
            color: textColor, dl
        )
    }

    private var presence: (light: StatusDot.State, word: String) {
        switch row.presence {
        case .here: (.active, "Online")
        case .idle: (.caution, "Idle")
        case .away: (.inactive, "Away")
        case .blocked: (.inactive, "Blocked")
        }
    }

    private var textColor: ImU32 { UI.colorU32(ImGuiCol(ImGuiCol_Text.rawValue)) }
    private var detailColor: ImU32 {
        isSelected ? textColor : UI.isDarkMode ? IM_COL32(0xA4, 0xA4, 0xAE, 0xFF) : IM_COL32(0x66, 0x66, 0x66, 0xFF)
    }

    /// Draws `text` in one line, shortened to end at `right`.
    private func draw(
        _ text: String, at corner: ImVec2, to right: Float, font: UnsafeMutablePointer<ImFont>?, size: Float, color: ImU32,
        _ dl: UnsafeMutablePointer<ImDrawList>
    ) {
        // Not even "…" fits there.
        guard let font, !text.isEmpty, right - corner.x > 12 else { return }
        let fitted = TextFit.line(text, font: font, maxWidth: right - corner.x)
        dl.pointee.AddText(font, size, corner, color, fitted, nil, 0, nil)
    }
}
