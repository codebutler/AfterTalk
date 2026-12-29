// UnpackSummaryBanner.swift
// AfterTalkGUI
//
// Dismissible Classic Mac OS 9 Platinum CDEF 21 window-header placard strip
// shown flush beneath the Finder status bar after a local or remote multi-layer
// Classic Mac archive unpack completes.
//
// Strictly period-authentic Platinum HIG:
// - Authentic CDEF 21 beveled #DDDDDD surface (`PlatinumWindowHeaderBackground`)
// - Classic 16x16 Mac icon (AppleShare / Caution triangle for warnings)
// - Black Charcoal Small headline + Geneva summary detail (layer chain & counts)
// - Single right-aligned Platinum Dismiss button; zero web/toast styling.

import Foundation
import SwiftImGui
import CImGui

@MainActor
struct UnpackSummaryBanner: Screen {
    let session: BrowserSession

    @UIBuilder var body: Void {
        if let notice = session.unpackSummary {
            renderPlacardRow(notice: notice)
            CursorOffsetY(-UI.itemSpacing.y)
        }
    }

    @UIBuilder private func renderPlacardRow(notice: UnpackSummaryNotice) -> Void {
        let titleFont = AppFonts.charcoalSmall ?? AppFonts.charcoal
        let bodyFont = AppFonts.genevaList ?? AppFonts.geneva
        let buttonFont = AppFonts.geneva ?? AppFonts.charcoalSmall

        let availWidth = max(200, UI.contentRegionAvail.x)
        let leftPad: Float = 10
        let iconSize: Float = 16
        let iconGap: Float = 8
        let rightPad: Float = 10

        let dismissLabel = "Dismiss"
        let dismissW = max(58, UI.calcTextSize(dismissLabel, font: buttonFont).x + 16)

        let textX = leftPad + iconSize + iconGap
        let textWrapW = max(80, availWidth - textX - dismissW - rightPad - 10)

        let headline = "Unpacked \(notice.sourceName)"
        let filePart = notice.filesWritten == 1 ? "1 file" : "\(notice.filesWritten) files"
        let dirPart: String = {
            guard notice.directoriesCreated > 0 else { return "" }
            return notice.directoriesCreated == 1 ? ", 1 folder" : ", \(notice.directoriesCreated) folders"
        }()
        let sizePart = Formatters.formatSize(notice.totalBytes)
        let warnPart: String = {
            guard !notice.warnings.isEmpty else { return "" }
            let count = notice.warnings.count
            return count == 1 ? " (1 note)" : " (\(count) notes)"
        }()
        let layerPrefix = notice.layerChain.isEmpty ? "" : "\(notice.layerChain) — "
        let detail = "\(layerPrefix)\(filePart)\(dirPart) (\(sizePart))\(warnPart)"

        let headlineSize = UI.calcTextSize(headline, font: titleFont, wrapWidth: textWrapW)
        let detailSize = UI.calcTextSize(detail, font: bodyFont, wrapWidth: textWrapW)
        let textBlockH = headlineSize.y + 2 + detailSize.y
        let verticalPad: Float = 7
        let bannerH = min(72, max(36, ceil(textBlockH + verticalPad * 2)))

        let childFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoScrollbar.rawValue |
            ImGuiWindowFlags_NoScrollWithMouse.rawValue
        )

        Child("##unpack_banner_\(session.id)", size: ImVec2(-1, bannerH), windowFlags: childFlags) { [self] in
            let rowW = max(1, UI.contentRegionAvail.x)

            // Authentic Mac OS 9 CDEF 21 beveled Platinum window header background
            PlatinumWindowHeaderBackground(height: bannerH)

            // Classic 16x16 Mac icon (Caution triangle if notes/warnings, AppleShare icon otherwise)
            let iconY = max(4, floor((bannerH - iconSize) * 0.5))
            SetCursorPos(x: leftPad, y: iconY)
            if notice.warnings.isEmpty {
                Image(textureID: SystemIconTextures.shared.appleShare16, size: ImVec2(iconSize, iconSize))
            } else {
                renderCautionIcon(size: iconSize)
            }

            // Charcoal Small headline + Geneva layer/count summary
            let textStartY = max(4, floor((bannerH - textBlockH) * 0.5))
            SetCursorPos(x: textX, y: textStartY)
            WithFont(titleFont) {
                Text(headline).wrapped(at: textX + textWrapW)
            }

            SetCursorPos(x: textX, y: textStartY + headlineSize.y + 2)
            WithFont(bodyFont) {
                if !notice.warnings.isEmpty {
                    Text(detail)
                        .wrapped(at: textX + textWrapW)
                        .tooltip(notice.warnings.joined(separator: "\n"))
                } else {
                    Text(detail).wrapped(at: textX + textWrapW)
                }
            }

            // Right-aligned Platinum Dismiss button
            let btnH: Float = 20
            let btnY = max(4, floor((bannerH - btnH) * 0.5))
            let dismissX = max(textX + 20, rowW - dismissW - rightPad)

            WithFont(buttonFont) {
                SetCursorPos(x: dismissX, y: btnY)
                Button("\(dismissLabel)##dismiss_unpack_\(session.id)", size: ImVec2(dismissW, btnH)) { [self] in
                    session.unpackSummary = nil
                }
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumWindowBgColor)
        .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(0, 0))
    }

    @UIBuilder private func renderCautionIcon(size: Float) -> Void {
        Canvas(width: size, height: size) { dl, rect in
            let top = ImVec2(rect.minX + size * 0.5, rect.minY + 1)
            let botLeft = ImVec2(rect.minX + 1, rect.maxY - 1.5)
            let botRight = ImVec2(rect.maxX - 1, rect.maxY - 1.5)
            let fillCol = IM_COL32(255, 204, 0, 255)
            let borderCol = IM_COL32(0, 0, 0, 255)
            dl.pointee.AddTriangleFilled(top, botRight, botLeft, fillCol)
            dl.pointee.AddTriangle(top, botRight, botLeft, borderCol, 1.25)
            let cx = rect.minX + size * 0.5
            dl.pointee.AddRectFilled(
                ImVec2(cx - 1.0, rect.minY + 5.0),
                ImVec2(cx + 1.0, rect.minY + 10.2),
                borderCol,
                0,
                0
            )
            dl.pointee.AddRectFilled(
                ImVec2(cx - 1.0, rect.minY + 11.5),
                ImVec2(cx + 1.0, rect.minY + 13.3),
                borderCol,
                0,
                0
            )
        }
    }
}
