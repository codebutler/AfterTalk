// ClientNoticeState.swift
// AfterTalkGUI
//
// Per-AFPClient observable state for login greetings, live server broadcast
// messages, shutdown countdown warnings, and persistent message history.
// Shared across all Finder browser windows connected to the same server.

import Foundation
import AFPProtocol

/// The messages of one server: its greeting, broadcasts and shutdown warnings.
@MainActor
final class ClientNoticeState {
    var serverName: String
    var machineType: String
    var afpVersionString: String

    /// All received server messages and attention notices in chronological order.
    private(set) var history: [AFPServerNotice] = []
    private var seenIDs: Set<UUID> = []

    /// Current non-shutdown inline banner notice (login greeting, server broadcast,
    /// shutdown cancelled), or `nil` when dismissed / none.
    private(set) var activeInfoNotice: AFPServerNotice?

    /// Active server shutdown / crash state, if announced by the server.
    private(set) var activeShutdown: AFPShutdownState?
    private var activeShutdownNoticeID: UUID?
    private var dismissedShutdownNoticeID: UUID?

    private static let maxHistoryCount = 50

    init(serverName: String, machineType: String = "", afpVersionString: String = "") {
        self.serverName = serverName
        self.machineType = machineType
        self.afpVersionString = afpVersionString
    }

    /// True if a shutdown/crash warning banner should currently be displayed inline.
    var isShutdownBannerVisible: Bool {
        activeShutdown != nil && activeShutdownNoticeID != dismissedShutdownNoticeID
    }

    /// True if any inline banner (shutdown warning or info message) is visible.
    var hasVisibleBanner: Bool {
        isShutdownBannerVisible || activeInfoNotice != nil
    }

    /// Record a new notice from `AFPClient` (deduplicated by `notice.id`).
    /// Returns `true` if the notice was newly recorded.
    @discardableResult
    func record(_ notice: AFPServerNotice) -> Bool {
        guard seenIDs.insert(notice.id).inserted else { return false }

        history.append(notice)
        if history.count > Self.maxHistoryCount {
            let excess = history.count - Self.maxHistoryCount
            for item in history.prefix(excess) {
                seenIDs.remove(item.id)
            }
            history.removeFirst(excess)
        }

        switch notice.kind {
        case .loginMessage, .serverMessage, .attention:
            activeInfoNotice = notice

        case .serverNotification:
            // AFP 2.2+ 0x3001 cache-invalidation notification (DRVR 41 @ 0x282e); silent in UI banner.
            break

        case .shutdownWarning(let minutes, let isUserDisconnect, let message):
            activeShutdown = AFPShutdownState(
                minutesRemaining: minutes,
                isUserDisconnect: isUserDisconnect,
                isServerCrash: false,
                message: message,
                receivedAt: notice.receivedAt
            )
            activeShutdownNoticeID = notice.id

        case .serverCrash:
            activeShutdown = AFPShutdownState(
                minutesRemaining: 0,
                isUserDisconnect: notice.attentionCode?.isDisconnect ?? false,
                isServerCrash: true,
                message: nil,
                receivedAt: notice.receivedAt
            )
            activeShutdownNoticeID = notice.id

        case .shutdownCancelled:
            activeShutdown = nil
            activeShutdownNoticeID = nil
            dismissedShutdownNoticeID = nil
            activeInfoNotice = notice
        }

        return true
    }

    /// Dismiss the currently shown inline info/greeting banner (remains in `history`).
    func dismissInfoBanner() {
        activeInfoNotice = nil
    }

    /// Dismiss the currently shown inline shutdown warning banner (remains in `history`,
    /// and will reappear automatically if the server sends an updated countdown or crash).
    func dismissShutdownBanner() {
        dismissedShutdownNoticeID = activeShutdownNoticeID
    }

    /// Clear recorded message history from Connection Info.
    func clearHistory() {
        history.removeAll()
        seenIDs.removeAll()
    }
}
