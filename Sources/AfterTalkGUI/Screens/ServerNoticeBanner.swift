// ServerNoticeBanner.swift
// AfterTalkGUI
//
// Reusable Classic Mac OS 9 Platinum CDEF 21 window-header placard banner
// (`PlatinumBanner`) and its AFP `ServerNoticeBanner` consumer (rendered flush
// beneath the Finder status bar for login greetings, live server broadcast
// messages, and shutdown countdown warnings).
//
// Strictly period-appropriate Platinum chrome:
// - Authentic CDEF 21 beveled #DDDDDD surface (white top/left bevel, #AAAAAA
//   bottom/right shadow, 1px black frame when active; flat #555555 frame and
//   dimmed text when inactive).
// - Classic Mac 16x16 icons (AppleShare / Remote Management / Caution triangle
//   / Stop sign) convey severity — no modern web pastel tints or colored left
//   accent stripes.
// - Charcoal Small headline + optional Geneva detail line and right-aligned
//   Platinum push buttons.
// - Never steals focus or blocks interaction with modal dialogs.

import Foundation
import SwiftImGui
import CImGui
import AFPProtocol

/// Leading 16x16 classic Mac icon displayed inside a `PlatinumBanner`.
enum PlatinumBannerIcon {
    case texture(ImTextureID)
    case caution
}

/// Right-aligned Platinum push button action inside a `PlatinumBanner`.
struct PlatinumBannerAction {
    let label: String
    let idSuffix: String
    let tooltip: String?
    let action: () -> Void

    init(
        _ label: String,
        idSuffix: String? = nil,
        tooltip: String? = nil,
        action: @escaping () -> Void
    ) {
        self.label = label
        self.idSuffix = idSuffix ?? label.lowercased().replacingOccurrences(of: " ", with: "_")
        self.tooltip = tooltip
        self.action = action
    }
}

/// Reusable Classic Mac OS 9 Platinum CDEF 21 beveled placard banner.
///
/// Shared by `ServerNoticeBanner` (AFP login greetings, server broadcasts,
/// shutdown countdowns) and `RemoteHostHeaderBar` (remote daemon connection
/// header in both the native app and Browser `/admin/`).
@MainActor
struct PlatinumBanner: Screen {
    let id: String
    let icon: PlatinumBannerIcon
    let headline: String
    let detail: String?
    let detailTooltip: String?
    let detailTooltipWhenTruncatedOnly: Bool
    let actions: [PlatinumBannerAction]
    let explicitWidth: Float?
    let maxDetailLines: Int

    private static let leftPad: Float = 10
    private static let iconSize: Float = 16
    private static let iconGap: Float = 8
    private static let rightPad: Float = 10
    private static let buttonGap: Float = 6
    /// Uniform compact Classic Mac OS 9 Platinum banner button height, minimum width,
    /// horizontal padding, and font shared by EVERY `PlatinumBanner` consumer (Finder
    /// notices, native remote-client header, and Browser `/admin/`).
    static let buttonHeight: Float = 20
    static let buttonMinWidth: Float = 58
    static let buttonHorizontalPad: Float = 16
    private static let verticalPad: Float = 7

    private static var buttonFont: UnsafeMutablePointer<ImFont>? {
        AppFonts.geneva ?? AppFonts.charcoalSmall
    }

    init(
        id: String,
        icon: PlatinumBannerIcon,
        headline: String,
        detail: String? = nil,
        detailTooltip: String? = nil,
        detailTooltipWhenTruncatedOnly: Bool = false,
        actions: [PlatinumBannerAction] = [],
        explicitWidth: Float? = nil,
        maxDetailLines: Int = 2
    ) {
        self.id = id
        self.icon = icon
        self.headline = headline
        self.detail = detail
        self.detailTooltip = detailTooltip
        self.detailTooltipWhenTruncatedOnly = detailTooltipWhenTruncatedOnly
        self.actions = actions
        self.explicitWidth = explicitWidth
        self.maxDetailLines = maxDetailLines
    }

    /// Computes the exact logical height of a `PlatinumBanner` for a given width
    /// and content so callers using explicit cursor positioning (`MainWindowScreen`)
    /// can advance layout cleanly with zero gap or overlap.
    static func measureHeight(
        width: Float,
        availableHeight: Float = 600,
        headline: String,
        detail: String?,
        actionLabels: [String],
        maxDetailLines: Int = 2
    ) -> Float {
        let layout = computeLayout(
            availWidth: max(200, width),
            availHeight: max(120, availableHeight),
            headline: headline,
            detail: detail,
            actionLabels: actionLabels,
            maxDetailLines: maxDetailLines
        )
        return layout.bannerH
    }

    private struct Layout {
        let availWidth: Float
        let textX: Float
        let textWrapW: Float
        let cleanDetail: String?
        let wasTruncated: Bool
        let headlineSize: ImVec2
        let textBlockH: Float
        let bannerH: Float
        let buttonWidths: [Float]
    }

    private static func computeLayout(
        availWidth: Float,
        availHeight: Float,
        headline: String,
        detail: String?,
        actionLabels: [String],
        maxDetailLines: Int
    ) -> Layout {
        let titleFont = AppFonts.charcoalSmall ?? AppFonts.charcoal
        let bodyFont = AppFonts.genevaList ?? AppFonts.geneva
        let btnFont = Self.buttonFont

        let buttonWidths = actionLabels.map { label in
            max(Self.buttonMinWidth, ceil(UI.calcTextSize(label, font: btnFont).x + Self.buttonHorizontalPad))
        }
        let buttonsTotalW: Float = buttonWidths.isEmpty
            ? 0
            : buttonWidths.reduce(0, +) + buttonGap * Float(max(0, buttonWidths.count - 1))

        let textX = leftPad + iconSize + iconGap
        let trailingReserve = buttonsTotalW > 0 ? (buttonsTotalW + rightPad + 10) : rightPad
        let textWrapW = max(80, availWidth - textX - trailingReserve)

        let (cleanDetail, wasTruncated): (String?, Bool) = {
            guard let detail else { return (nil, false) }
            let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return (nil, false) }
            return clampDetailText(trimmed, font: bodyFont, wrapWidth: textWrapW, maxLines: maxDetailLines)
        }()

        let headlineSize = UI.calcTextSize(headline, font: titleFont, wrapWidth: textWrapW)
        let detailSize = cleanDetail.map { UI.calcTextSize($0, font: bodyFont, wrapWidth: textWrapW) } ?? ImVec2(0, 0)
        let textBlockH = headlineSize.y + (cleanDetail != nil ? 2 + detailSize.y : 0)
        let maxBannerH = max(34, min(72, floor(availHeight * 0.25)))
        let bannerH = min(maxBannerH, max(34, ceil(textBlockH + verticalPad * 2)))

        return Layout(
            availWidth: availWidth,
            textX: textX,
            textWrapW: textWrapW,
            cleanDetail: cleanDetail,
            wasTruncated: wasTruncated,
            headlineSize: headlineSize,
            textBlockH: textBlockH,
            bannerH: bannerH,
            buttonWidths: buttonWidths
        )
    }

    @UIBuilder var body: Void {
        let titleFont = AppFonts.charcoalSmall ?? AppFonts.charcoal
        let bodyFont = AppFonts.genevaList ?? AppFonts.geneva
        let buttonFont = Self.buttonFont

        let availWidth = max(200, explicitWidth ?? UI.contentRegionAvail.x)
        let availHeight = max(120, UI.contentRegionAvail.y)
        let layout = Self.computeLayout(
            availWidth: availWidth,
            availHeight: availHeight,
            headline: headline,
            detail: detail,
            actionLabels: actions.map(\.label),
            maxDetailLines: maxDetailLines
        )

        let childFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoScrollbar.rawValue |
            ImGuiWindowFlags_NoScrollWithMouse.rawValue
        )
        let childW: Float = explicitWidth ?? -1

        Child("##platinum_banner_\(id)", size: ImVec2(childW, layout.bannerH), windowFlags: childFlags) { [self] in
            let rowW = max(1, UI.contentRegionAvail.x)

            // Authentic Mac OS 9 CDEF 21 beveled Platinum window header background
            PlatinumWindowHeaderBackground(height: layout.bannerH)

            // Classic 16x16 Mac icon (vertically centered)
            let iconY = max(4, floor((layout.bannerH - Self.iconSize) * 0.5))
            SetCursorPos(x: Self.leftPad, y: iconY)
            renderIcon()

            // Charcoal Small headline + optional Geneva wrapped detail
            let textStartY = max(4, floor((layout.bannerH - layout.textBlockH) * 0.5))
            SetCursorPos(x: layout.textX, y: textStartY)
            WithFont(titleFont) {
                Text(headline).wrapped(at: layout.textX + layout.textWrapW)
            }

            if let cleanDetail = layout.cleanDetail {
                SetCursorPos(x: layout.textX, y: textStartY + layout.headlineSize.y + 2)
                WithFont(bodyFont) {
                    if let tip = detailTooltip, (!detailTooltipWhenTruncatedOnly || layout.wasTruncated) {
                        Text(cleanDetail)
                            .wrapped(at: layout.textX + layout.textWrapW)
                            .tooltip(tip)
                    } else {
                        Text(cleanDetail).wrapped(at: layout.textX + layout.textWrapW)
                    }
                }
            }

            // Right-aligned Platinum push buttons
            if !actions.isEmpty {
                let btnY = max(4, floor((layout.bannerH - Self.buttonHeight) * 0.5))
                let totalBtnW = layout.buttonWidths.reduce(0, +)
                    + Self.buttonGap * Float(max(0, layout.buttonWidths.count - 1))
                var cursorX = max(layout.textX + 20, rowW - totalBtnW - Self.rightPad)

                WithFont(buttonFont) {
                    ForEachIndex(0..<actions.count) { i in
                        let act = actions[i]
                        let btnW = layout.buttonWidths[i]
                        SetCursorPos(x: cursorX, y: btnY)
                        if let tip = act.tooltip {
                            Button("\(act.label)##\(id)_\(act.idSuffix)", size: ImVec2(btnW, Self.buttonHeight)) {
                                act.action()
                            }
                            .tooltip(tip)
                        } else {
                            Button("\(act.label)##\(id)_\(act.idSuffix)", size: ImVec2(btnW, Self.buttonHeight)) {
                                act.action()
                            }
                        }
                        cursorX += btnW + Self.buttonGap
                    }
                }
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumWindowBgColor)
        .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(0, 0))
    }

    @UIBuilder private func renderIcon() -> Void {
        let size = Self.iconSize
        switch icon {
        case .texture(let tex):
            Image(textureID: tex, size: ImVec2(size, size))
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

    /// Collapse excessive line breaks and truncate detail text to fit within `maxLines`
    /// at `wrapWidth`, appending an ellipsis if shortened.
    static func clampDetailText(
        _ raw: String,
        font: UnsafeMutablePointer<ImFont>?,
        wrapWidth: Float,
        maxLines: Int
    ) -> (String, Bool) {
        let collapsed = raw
            .split(whereSeparator: { $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        guard !collapsed.isEmpty else { return ("", false) }

        let lineHeight = max(12, UI.calcTextSize("Ag", font: font).y)
        let maxHeight = lineHeight * Float(maxLines) + 4
        if UI.calcTextSize(collapsed, font: font, wrapWidth: wrapWidth).y <= maxHeight {
            return (collapsed, false)
        }

        // Binary-search the longest prefix that fits with "…" within maxHeight
        let chars = Array(collapsed)
        var lo = 0
        var hi = chars.count
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            let candidate = String(chars[0..<mid]).trimmingCharacters(in: .whitespaces) + "…"
            if UI.calcTextSize(candidate, font: font, wrapWidth: wrapWidth).y <= maxHeight {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        let prefix = String(chars[0..<max(1, lo)]).trimmingCharacters(in: .whitespaces)
        return (prefix + "…", true)
    }
}

// MARK: - AFP Server Notice Banner

@MainActor
struct ServerNoticeBanner: Screen {
    let session: BrowserSession
    let noticeState: ClientNoticeState

    @UIBuilder var body: Void {
        if noticeState.isShutdownBannerVisible, let shutdown = noticeState.activeShutdown {
            let now = Date()
            let icon: PlatinumBannerIcon = shutdown.isServerCrash
                ? .texture(SystemIconTextures.shared.stop32)
                : .caution
            PlatinumBanner(
                id: "srvr_shutdown_\(session.id)",
                icon: icon,
                headline: shutdown.headline(at: now),
                detail: shutdown.message,
                detailTooltip: "Open Connection & Volume Info to read the full message",
                detailTooltipWhenTruncatedOnly: true,
                actions: [
                    PlatinumBannerAction(
                        "Dismiss",
                        idSuffix: "dismiss",
                        tooltip: "Dismiss notice (recorded in Connection Info)"
                    ) {
                        noticeState.dismissShutdownBanner()
                    }
                ]
            )
            CursorOffsetY(-UI.itemSpacing.y)
        }

        if let notice = noticeState.activeInfoNotice {
            let bodyText = notice.messageText ?? notice.summaryText
            PlatinumBanner(
                id: "srvr_info_\(session.id)",
                icon: .texture(SystemIconTextures.shared.appleShare16),
                headline: "\(notice.categoryLabel) — \(noticeState.serverName)",
                detail: bodyText,
                detailTooltip: "Open Connection & Volume Info to read the full message",
                detailTooltipWhenTruncatedOnly: true,
                actions: [
                    PlatinumBannerAction(
                        "Dismiss",
                        idSuffix: "dismiss",
                        tooltip: "Dismiss notice (recorded in Connection Info)"
                    ) {
                        noticeState.dismissInfoBanner()
                    }
                ]
            )
            CursorOffsetY(-UI.itemSpacing.y)
        }
    }
}
