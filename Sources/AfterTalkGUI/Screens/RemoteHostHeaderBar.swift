// RemoteHostHeaderBar.swift
// AfterTalkGUI
//
// Remote daemon connection banner displayed directly beneath the window
// titlebar and ABOVE the main toolbar ONLY when attached to a remote
// AfterTalk daemon (hidden in `.local` mode).
//
// Built directly on the shared Classic Mac OS 9 CDEF 21 `PlatinumBanner`
// component so native remote-client mode and Browser `/admin/` share the
// exact same crisp beveled Platinum chrome as Finder server notice banners.

import Foundation
import SwiftImGui

@MainActor
struct RemoteHostHeaderBar: Screen {
    let session: RemoteHostSession
    let width: Float
    let onSwitchHost: (() -> Void)?
    let onDisconnect: () -> Void

    init(
        session: RemoteHostSession,
        width: Float,
        onSwitchHost: (() -> Void)? = nil,
        onDisconnect: @escaping () -> Void
    ) {
        self.session = session
        self.width = width
        self.onSwitchHost = onSwitchHost
        self.onDisconnect = onDisconnect
    }

    private static func disconnectLabel(for session: RemoteHostSession) -> String {
        if session.connectionState == .reconnecting {
            return "Cancel"
        }
        return PlatformBridge.isBrowserHosted ? "Sign Out" : "Disconnect"
    }

    private static func actionSpecs(
        for session: RemoteHostSession,
        width: Float,
        hasSwitchHost: Bool
    ) -> [(label: String, minWidth: Float)] {
        var specs: [(String, Float)] = []
        if hasSwitchHost && width >= 430 {
            specs.append(("Switch Host...", 92))
        }
        specs.append((disconnectLabel(for: session), 76))
        return specs
    }

    /// Computes the exact rendered height of this banner for explicit cursor
    /// positioning inside `MainWindowScreen`.
    static func bannerHeight(
        for session: RemoteHostSession,
        width: Float,
        hasSwitchHost: Bool
    ) -> Float {
        PlatinumBanner.measureHeight(
            width: width,
            headline: session.headerSummaryText,
            detail: session.headerTooltipText,
            actionLabels: actionSpecs(for: session, width: width, hasSwitchHost: hasSwitchHost),
            maxDetailLines: 1
        )
    }

    @UIBuilder var body: Void {
        let disconnectTitle = Self.disconnectLabel(for: session)
        let actions: [PlatinumBannerAction] = {
            var list: [PlatinumBannerAction] = []
            if let onSwitchHost, width >= 430 {
                list.append(PlatinumBannerAction(
                    "Switch Host...",
                    idSuffix: "switch_host",
                    tooltip: "Switch to another saved host or local machine",
                    minWidth: 92,
                    action: onSwitchHost
                ))
            }
            list.append(PlatinumBannerAction(
                disconnectTitle,
                idSuffix: "disconnect",
                minWidth: 76,
                action: onDisconnect
            ))
            return list
        }()

        PlatinumBanner(
            id: "remote_host_banner",
            icon: .texture(SystemIconTextures.shared.remoteManagement16),
            headline: session.headerSummaryText,
            detail: session.headerTooltipText,
            actions: actions,
            explicitWidth: width,
            maxDetailLines: 1
        )
    }
}
