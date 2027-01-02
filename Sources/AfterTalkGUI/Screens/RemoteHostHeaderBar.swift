// RemoteHostHeaderBar.swift
// AfterTalkGUI
//
// Remote daemon connection banner displayed directly beneath the window
// titlebar and above the host's services ONLY when attached to a remote
// AfterTalk daemon (hidden in `.local` mode).
//
// Built directly on the shared Classic Mac OS 9 CDEF 21 `PlatinumBanner`
// component so native remote-client mode and Browser `/admin/` share the
// exact same crisp beveled Platinum chrome as Finder server notice banners.

import Foundation
import SwiftImGui

/// The banner that says which other computer the app manages.
@MainActor
struct RemoteHostHeaderBar: Screen {
    let session: RemoteHostSession
    let width: Float
    let onSwitchHost: (() -> Void)?
    let onDisconnect: () -> Void
    /// Offered once the connection is lost.
    let onReconnect: () -> Void

    init(
        session: RemoteHostSession,
        width: Float,
        onSwitchHost: (() -> Void)? = nil,
        onDisconnect: @escaping () -> Void,
        onReconnect: @escaping () -> Void
    ) {
        self.session = session
        self.width = width
        self.onSwitchHost = onSwitchHost
        self.onDisconnect = onDisconnect
        self.onReconnect = onReconnect
    }

    private static func disconnectLabel(for session: RemoteHostSession) -> String {
        if session.connectionState == .reconnecting {
            return "Cancel"
        }
        return PlatformBridge.isBrowserHosted ? "Sign Out" : "Disconnect"
    }

    private static func isLost(_ session: RemoteHostSession) -> Bool {
        if case .disconnected = session.connectionState { return true }
        return false
    }

    private static func actionLabels(
        for session: RemoteHostSession,
        width: Float,
        hasSwitchHost: Bool
    ) -> [String] {
        var labels: [String] = []
        if hasSwitchHost && width >= 430 {
            labels.append("Switch Host...")
        }
        if isLost(session) { labels.append("Reconnect") }
        labels.append(disconnectLabel(for: session))
        return labels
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
            actionLabels: actionLabels(for: session, width: width, hasSwitchHost: hasSwitchHost),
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
                    tooltip: "Switch to another saved host or this computer",
                    action: onSwitchHost
                ))
            }
            if Self.isLost(session) {
                list.append(PlatinumBannerAction("Reconnect", idSuffix: "reconnect", action: onReconnect))
            }
            list.append(PlatinumBannerAction(
                disconnectTitle,
                idSuffix: "disconnect",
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
