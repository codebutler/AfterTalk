// ServerNoticeBanner.swift
// AfterTalkGUI
//
// Non-intrusive, dismissible Classic Mac OS 9 Platinum CDEF 21 window-header
// placard strips rendered flush beneath the Finder status bar for AFP login
// greetings, live server broadcast messages, and shutdown countdown warnings.
//
// Strictly period-appropriate Platinum chrome:
// - Authentic CDEF 21 beveled #DDDDDD surface (white top/left bevel, #AAAAAA
//   bottom/right shadow, 1px black frame when active; flat #555555 frame and
//   dimmed text when inactive).
// - Classic Mac icons (AppleShare / Caution triangle / Stop sign) convey
//   severity — no modern web pastel tints or colored left accent stripes.
// - Black Charcoal/Geneva text and a single clean Platinum Dismiss button.
// - Never steals focus or blocks interaction with modal dialogs.

import Foundation
import SwiftImGui
import CImGui
import AFPProtocol

@MainActor
struct ServerNoticeBanner: Screen {
    let session: BrowserSession
    let noticeState: ClientNoticeState

    private enum IconKind {
        case appleShare
        case caution
        case stop
    }

    @UIBuilder var body: Void {
        if noticeState.isShutdownBannerVisible, let shutdown = noticeState.activeShutdown {
            let now = Date()
            let iconKind: IconKind = shutdown.isServerCrash ? .stop : .caution
            let headline = shutdown.headline(at: now)
            renderPlacardRow(
                id: "shutdown_\(session.id)",
                iconKind: iconKind,
                headline: headline,
                detail: shutdown.message,
                onDismiss: { noticeState.dismissShutdownBanner() }
            )
            CursorOffsetY(-UI.itemSpacing.y)
        }

        if let notice = noticeState.activeInfoNotice {
            let bodyText = notice.messageText ?? notice.summaryText
            renderPlacardRow(
                id: "info_\(session.id)",
                iconKind: .appleShare,
                headline: "\(notice.categoryLabel) — \(noticeState.serverName)",
                detail: bodyText,
                onDismiss: { noticeState.dismissInfoBanner() }
            )
            CursorOffsetY(-UI.itemSpacing.y)
        }
    }

    @UIBuilder private func renderPlacardRow(
        id: String,
        iconKind: IconKind,
        headline: String,
        detail: String?,
        onDismiss: @escaping () -> Void
    ) -> Void {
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

        let cleanDetail: String? = {
            guard let detail else { return nil }
            let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }()

        let headlineSize = UI.calcTextSize(headline, font: titleFont, wrapWidth: textWrapW)
        let detailSize = cleanDetail.map { UI.calcTextSize($0, font: bodyFont, wrapWidth: textWrapW) } ?? ImVec2(0, 0)
        let textBlockH = headlineSize.y + (cleanDetail != nil ? 2 + detailSize.y : 0)
        let verticalPad: Float = 7
        let bannerH = max(34, ceil(textBlockH + verticalPad * 2))

        let childFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoScrollbar.rawValue |
            ImGuiWindowFlags_NoScrollWithMouse.rawValue
        )

        Child("##srvr_banner_\(id)", size: ImVec2(-1, bannerH), windowFlags: childFlags) { [self] in
            let rowW = max(1, UI.contentRegionAvail.x)

            // Authentic Mac OS 9 CDEF 21 beveled Platinum window header background
            PlatinumWindowHeaderBackground(height: bannerH)

            // Classic 16x16 Mac icon (vertically centered)
            let iconY = max(4, floor((bannerH - iconSize) * 0.5))
            SetCursorPos(x: leftPad, y: iconY)
            renderBannerIcon(iconKind: iconKind, size: iconSize)

            // Charcoal Small headline + Geneva wrapped body (standard black Platinum text)
            let textStartY = max(4, floor((bannerH - textBlockH) * 0.5))
            SetCursorPos(x: textX, y: textStartY)
            WithFont(titleFont) {
                Text(headline).wrapped(at: textX + textWrapW)
            }

            if let cleanDetail {
                SetCursorPos(x: textX, y: textStartY + headlineSize.y + 2)
                WithFont(bodyFont) {
                    Text(cleanDetail).wrapped(at: textX + textWrapW)
                }
            }

            // Single right-aligned Platinum Dismiss button
            let btnH: Float = 20
            let btnY = max(4, floor((bannerH - btnH) * 0.5))
            let dismissX = max(textX + 20, rowW - dismissW - rightPad)

            WithFont(buttonFont) {
                SetCursorPos(x: dismissX, y: btnY)
                Button("\(dismissLabel)##dismiss_\(id)", size: ImVec2(dismissW, btnH)) {
                    onDismiss()
                }
                .tooltip("Dismiss notice (recorded in Connection Info)")
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(0.867, 0.867, 0.867, 1.0))
        .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(0, 0))
    }

    @UIBuilder private func renderBannerIcon(iconKind: IconKind, size: Float) -> Void {
        switch iconKind {
        case .appleShare:
            Image(textureID: SystemIconTextures.shared.appleShare16, size: ImVec2(size, size))
        case .stop:
            Image(textureID: SystemIconTextures.shared.stop32, size: ImVec2(size, size))
        case .caution:
            // Classic Mac OS 9 Caution triangle (kAlertCautionIcon: yellow fill, black outline, black '!')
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
}
