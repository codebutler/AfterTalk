// ServerNoticeBanner.swift
// AfterTalkGUI
//
// Non-intrusive, dismissible Classic Mac OS 9 Platinum inline banners rendered
// at the top of Finder File Browser windows for AFP login greetings, live server
// broadcast messages, and shutdown countdown warnings.
//
// Never steals focus or blocks interaction with modal dialogs.

import Foundation
import SwiftImGui
import CImGui
import AFPProtocol

@MainActor
struct ServerNoticeBanner: Screen {
    let session: BrowserSession
    let noticeState: ClientNoticeState
    var onOpenHistory: (() -> Void)?

    private enum Style {
        case info
        case shutdownWarning
        case serverCrash
    }

    @UIBuilder var body: Void {
        if noticeState.isShutdownBannerVisible, let shutdown = noticeState.activeShutdown {
            let now = Date()
            let style: Style = shutdown.isServerCrash ? .serverCrash : .shutdownWarning
            let headline = shutdown.headline(at: now)
            renderBannerRow(
                id: "shutdown_\(session.id)",
                style: style,
                category: shutdown.isServerCrash
                    ? "Server Disconnected"
                    : (shutdown.isUserDisconnect ? "Disconnect Warning" : "Shutdown Warning"),
                headline: headline,
                detail: shutdown.message,
                historyCount: noticeState.history.count,
                onDismiss: { noticeState.dismissShutdownBanner() }
            )
            CursorOffsetY(-UI.itemSpacing.y)
        }

        if let notice = noticeState.activeInfoNotice {
            let bodyText = notice.messageText ?? notice.summaryText
            renderBannerRow(
                id: "info_\(session.id)",
                style: .info,
                category: notice.categoryLabel,
                headline: "\(notice.categoryLabel) — \(noticeState.serverName)",
                detail: bodyText,
                historyCount: noticeState.history.count,
                onDismiss: { noticeState.dismissInfoBanner() }
            )
            CursorOffsetY(-UI.itemSpacing.y)
        }
    }

    @UIBuilder private func renderBannerRow(
        id: String,
        style: Style,
        category: String,
        headline: String,
        detail: String?,
        historyCount: Int,
        onDismiss: @escaping () -> Void
    ) -> Void {
        let titleFont = AppFonts.charcoalSmall ?? AppFonts.charcoal
        let bodyFont = AppFonts.genevaList ?? AppFonts.geneva
        let buttonFont = AppFonts.geneva ?? AppFonts.charcoalSmall

        let availWidth = max(200, UI.contentRegionAvail.x)
        let leftPad: Float = 12
        let iconSize: Float = 16
        let iconGap: Float = 8
        let rightPad: Float = 10
        let buttonGap: Float = 6

        let showHistoryBtn = onOpenHistory != nil && historyCount > 0
        let dismissLabel = "Dismiss"
        let historyLabel = historyCount > 1 ? "Info (\(historyCount))" : "Info"

        let dismissW = max(56, UI.calcTextSize(dismissLabel, font: buttonFont).x + 16)
        let historyW: Float = showHistoryBtn ? max(46, UI.calcTextSize(historyLabel, font: buttonFont).x + 14) : 0
        let buttonsBlockW = dismissW + (showHistoryBtn ? historyW + buttonGap : 0)

        let textX = leftPad + iconSize + iconGap
        let textWrapW = max(80, availWidth - textX - buttonsBlockW - rightPad - 10)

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

        let palette = bannerPalette(for: style)
        let childFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoScrollbar.rawValue |
            ImGuiWindowFlags_NoScrollWithMouse.rawValue
        )

        Child("##srvr_banner_\(id)", size: ImVec2(-1, bannerH), windowFlags: childFlags) { [self] in
            let origin = UI.cursorScreenPos
            let rowW = max(1, UI.contentRegionAvail.x)

            // Crisp Platinum bevel lines + left accent stripe
            DrawList(.window) { dl in
                let pMin = origin
                let pMax = ImVec2(origin.x + rowW, origin.y + bannerH)
                // Top 1px light bevel highlight
                dl.pointee.AddLine(
                    ImVec2(pMin.x, pMin.y),
                    ImVec2(pMax.x, pMin.y),
                    palette.topHighlightU32,
                    1.0
                )
                // Left 3px category accent stripe
                dl.pointee.AddRectFilled(
                    ImVec2(pMin.x, pMin.y),
                    ImVec2(pMin.x + 3, pMax.y - 1),
                    palette.accentU32,
                    0,
                    0
                )
                // Bottom 1px separator border
                dl.pointee.AddLine(
                    ImVec2(pMin.x, pMax.y - 1),
                    ImVec2(pMax.x, pMax.y - 1),
                    palette.bottomBorderU32,
                    1.0
                )
            }

            // Left icon (vertically centered)
            let iconY = max(4, floor((bannerH - iconSize) * 0.5))
            SetCursorPos(x: leftPad, y: iconY)
            renderBannerIcon(style: style, size: iconSize)

            // Middle text stack (headline + optional wrapped message body)
            let textStartY = max(4, floor((bannerH - textBlockH) * 0.5))
            SetCursorPos(x: textX, y: textStartY)
            WithFont(titleFont) {
                Text(headline)
                    .wrapped(at: textX + textWrapW)
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), palette.titleColor)
            }

            if let cleanDetail {
                SetCursorPos(x: textX, y: textStartY + headlineSize.y + 2)
                WithFont(bodyFont) {
                    Text(cleanDetail)
                        .wrapped(at: textX + textWrapW)
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.10, 0.10, 0.10, 1.0))
                }
            }

            // Right-aligned compact Platinum controls (never steal focus)
            let btnH: Float = 20
            let btnY = max(4, floor((bannerH - btnH) * 0.5))
            let buttonsStartX = max(textX + 20, rowW - buttonsBlockW - rightPad)

            WithFont(buttonFont) {
                if showHistoryBtn, let onOpenHistory {
                    SetCursorPos(x: buttonsStartX, y: btnY)
                    Button("\(historyLabel)##hist_\(id)", size: ImVec2(historyW, btnH)) {
                        onOpenHistory()
                    }
                    .tooltip("Show Connection & Volume Info and message history")
                }

                let dismissX = showHistoryBtn ? (buttonsStartX + historyW + buttonGap) : buttonsStartX
                SetCursorPos(x: dismissX, y: btnY)
                Button("\(dismissLabel)##dismiss_\(id)", size: ImVec2(dismissW, btnH)) {
                    onDismiss()
                }
                .tooltip("Dismiss \(category.lowercased()) banner (remains in Connection Info)")
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), palette.backgroundColor)
        .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(0, 0))
    }

    @UIBuilder private func renderBannerIcon(style: Style, size: Float) -> Void {
        switch style {
        case .info:
            Image(textureID: SystemIconTextures.shared.appleShare16, size: ImVec2(size, size))
        case .serverCrash:
            Image(textureID: SystemIconTextures.shared.stop32, size: ImVec2(size, size))
        case .shutdownWarning:
            // Classic Mac OS 9 16x16 yellow caution triangle with black outline and '!'
            Canvas(width: size, height: size) { dl, rect in
                let top = ImVec2(rect.minX + size * 0.5, rect.minY + 1)
                let botLeft = ImVec2(rect.minX + 1, rect.maxY - 1.5)
                let botRight = ImVec2(rect.maxX - 1, rect.maxY - 1.5)
                let fillCol = IM_COL32(255, 208, 40, 255)
                let borderCol = IM_COL32(30, 24, 0, 255)
                dl.pointee.AddTriangleFilled(top, botRight, botLeft, fillCol)
                dl.pointee.AddTriangle(top, botRight, botLeft, borderCol, 1.25)
                // Exclamation stem
                let cx = rect.minX + size * 0.5
                dl.pointee.AddRectFilled(
                    ImVec2(cx - 1.0, rect.minY + 5.0),
                    ImVec2(cx + 1.0, rect.minY + 10.2),
                    borderCol,
                    0,
                    0
                )
                // Exclamation dot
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

    private struct BannerPalette {
        let backgroundColor: ImVec4
        let titleColor: ImVec4
        let topHighlightU32: ImU32
        let accentU32: ImU32
        let bottomBorderU32: ImU32
    }

    private func bannerPalette(for style: Style) -> BannerPalette {
        switch style {
        case .info:
            // Soft Classic Platinum cool slate-blue tint
            return BannerPalette(
                backgroundColor: ImVec4(0.90, 0.925, 0.97, 1.0),
                titleColor: ImVec4(0.08, 0.13, 0.28, 1.0),
                topHighlightU32: IM_COL32(252, 253, 255, 255),
                accentU32: IM_COL32(92, 118, 184, 255),
                bottomBorderU32: IM_COL32(138, 152, 182, 255)
            )
        case .shutdownWarning:
            // Subtle Classic Mac warm cream-amber caution tint
            return BannerPalette(
                backgroundColor: ImVec4(1.0, 0.96, 0.83, 1.0),
                titleColor: ImVec4(0.32, 0.19, 0.0, 1.0),
                topHighlightU32: IM_COL32(255, 252, 240, 255),
                accentU32: IM_COL32(204, 138, 18, 255),
                bottomBorderU32: IM_COL32(182, 146, 62, 255)
            )
        case .serverCrash:
            // Soft Classic Mac stop/alert rose tint
            return BannerPalette(
                backgroundColor: ImVec4(0.99, 0.90, 0.90, 1.0),
                titleColor: ImVec4(0.45, 0.06, 0.06, 1.0),
                topHighlightU32: IM_COL32(255, 245, 245, 255),
                accentU32: IM_COL32(196, 48, 48, 255),
                bottomBorderU32: IM_COL32(184, 96, 96, 255)
            )
        }
    }
}
