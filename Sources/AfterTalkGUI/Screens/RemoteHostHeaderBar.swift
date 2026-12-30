// RemoteHostHeaderBar.swift
// AfterTalkGUI
//
// Authentic Classic Mac OS 8/9 Finder-style sunken Platinum header placard
// displayed directly beneath the window titlebar and ABOVE the main toolbar
// ONLY when attached to a remote AfterTalk daemon (hidden in `.local` mode).
//
// Strictly follows Platinum HIG:
// - Standard Appearance Manager CDEF 21 sunken/etched Platinum placard (30pt)
// - Dedicated 16x16 Classic Mac Remote Management icon with crisp horizontal inset
// - Charcoal 12pt system font status label (`Connected to Studio Pi` /
//   `Connected to Studio Pi (Read-Only)` / `Reconnecting to Studio Pi...`) with
//   transport & role detail in a hover tooltip
// - Standard 22pt Platinum push button (`Disconnect` / `Sign Out`) vertically
//   centered with 4pt top/bottom margin and zero bevel collision
// - Zero modern web pills, colored callout banners, or accent background fills

import Foundation
import SwiftImGui
import CImGui

@MainActor
struct RemoteHostHeaderBar: Screen {
    /// Comfortable 30pt bar height accommodating a standard 22pt Platinum push button
    /// with 4pt top/bottom breathing room.
    static let barHeight: Float = 30
    /// Horizontal margin on both left and right edges (clear of the Platinum WDEF frame bevel).
    static let horizontalInset: Float = 12

    let session: RemoteHostSession
    let width: Float
    let onDisconnect: () -> Void

    @UIBuilder var body: Void {
        let origin = UI.cursorScreenPos
        let dark = UI.isDarkMode
        let bgCol: ImU32 = dark ? IM_COL32(0x32, 0x32, 0x38, 255) : IM_COL32(0xD4, 0xD4, 0xD4, 255)
        let topShadow: ImU32 = dark ? IM_COL32(0x1E, 0x1E, 0x22, 255) : IM_COL32(0x9E, 0x9E, 0x9E, 255)
        let bottomHighlight: ImU32 = dark ? IM_COL32(0x4A, 0x4A, 0x52, 255) : IM_COL32(0xF6, 0xF6, 0xF6, 255)
        let bottomRule: ImU32 = dark ? IM_COL32(0x18, 0x18, 0x1C, 255) : IM_COL32(0x78, 0x78, 0x78, 255)
        let textCol: ImU32 = dark ? IM_COL32(0xEE, 0xEE, 0xF2, 255) : IM_COL32(0x00, 0x00, 0x00, 255)

        let iconTex = SystemIconTextures.shared.remoteManagement16
        let summaryText = session.headerSummaryText
        let tooltipText = session.headerTooltipText
        let buttonTitle: String
        if PlatformBridge.isBrowserHosted {
            buttonTitle = session.connectionState == .reconnecting ? "Cancel###remote_host_disconnect" : "Sign Out###remote_host_disconnect"
        } else {
            buttonTitle = session.connectionState == .reconnecting ? "Cancel###remote_host_disconnect" : "Disconnect###remote_host_disconnect"
        }
        let buttonW: Float = 92
        let buttonH: Float = 22
        let labelAreaW = max(80, width - buttonW - Self.horizontalInset * 2 - 8)

        // Draw sunken Finder-style Platinum placard directly on window draw list
        DrawList(.window) { dl in
            let x0 = origin.x
            let y0 = origin.y
            let x1 = origin.x + width
            let y1 = origin.y + Self.barHeight

            // Recessed Platinum fill
            dl.pointee.AddRectFilled(ImVec2(x0, y0), ImVec2(x1, y1), bgCol, 0, 0)
            // Top inset shadow + bottom bevel highlight + crisp separator line above the toolbar
            dl.pointee.AddLine(ImVec2(x0, y0), ImVec2(x1, y0), topShadow, 1.0)
            dl.pointee.AddLine(ImVec2(x0, y1 - 2), ImVec2(x1, y1 - 2), bottomHighlight, 1.0)
            dl.pointee.AddLine(ImVec2(x0, y1 - 1), ImVec2(x1, y1 - 1), bottomRule, 1.0)

            // 16x16 dedicated Classic Mac Remote Management icon inset cleanly from left edge
            let iconX = (x0 + Self.horizontalInset).rounded()
            let iconY = (y0 + (Self.barHeight - 16) * 0.5).rounded()
            dl.pointee.AddImage(
                ImTextureRef(iconTex),
                ImVec2(iconX, iconY),
                ImVec2(iconX + 16, iconY + 16),
                ImVec2(0, 0),
                ImVec2(1, 1),
                0xFFFFFFFF
            )

            // Crisp Charcoal 12pt system font vertically centered alongside the 16x16 icon
            let textX = iconX + 22
            let charcoalFont = AppFonts.charcoal
            let textH = UI.calcTextSize(summaryText, font: charcoalFont).y
            let textY = (y0 + (Self.barHeight - textH) * 0.5).rounded()
            let clipMaxX = max(textX + 40, x1 - buttonW - Self.horizontalInset - 8)
            dl.pointee.PushClipRect(ImVec2(textX, y0), ImVec2(clipMaxX, y1), true)
            summaryText.withCString { cstr in
                dl.pointee.AddText(charcoalFont, 12.0, ImVec2(textX, textY), textCol, cstr, nil, 0, nil)
            }
            dl.pointee.PopClipRect()
        }

        // Hover tooltip over icon + label exposing transport & permission details
        let localOrigin = UI.cursorPos
        SetCursorPos(ImVec2(localOrigin.x + Self.horizontalInset, localOrigin.y))
        InvisibleButton("##remote_host_bar_info", size: ImVec2(labelAreaW, Self.barHeight))
            .tooltip(tooltipText)

        // Right-aligned standard 22pt Platinum push button (Disconnect / Sign Out / Cancel)
        let btnX = localOrigin.x + max(Self.horizontalInset, width - buttonW - Self.horizontalInset)
        let btnY = localOrigin.y + ((Self.barHeight - buttonH) * 0.5).rounded()
        SetCursorPos(ImVec2(btnX, btnY))
        Button(buttonTitle, size: ImVec2(buttonW, buttonH)) {
            onDisconnect()
        }

        // Advance cursor cleanly to the exact bottom of the placard
        SetCursorPos(ImVec2(localOrigin.x, localOrigin.y + Self.barHeight))
    }
}
