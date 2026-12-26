// AppState+ServerNotices.swift
// AfterTalkGUI
//
// Get Info windows, Connection Info windows, and AFP server notice/attention listeners.

import Foundation
import SwiftImGui
import AfterTalkClient
import AFPProtocol
import AppleTalkCore
import ClassicMacArchives
import PAPProtocol
import Shared

extension AppState {
    // MARK: - Get Info

    func openGetInfo(item: AFPFileInfo, session: BrowserSession) {
        if let existing = getInfoWindows.first(where: {
            $0.id == item.nodeID && $0.session.volumeID == session.volumeID
                && ObjectIdentifier($0.session.client) == ObjectIdentifier(session.client)
                && $0.isOpen
        }) {
            existing.refreshFrom(item: item)
            SetWindowFocus.now("###getinfo_\(existing.windowID)")
            return
        }
        getInfoWindows.append(GetInfoEntry(item: item, session: session))
    }

    /// Return (or lazily create) the shared `ClientNoticeState` for an `AFPClient`.
    func noticeState(for client: AFPClient, serverName: String = "") -> ClientNoticeState {
        let key = ObjectIdentifier(client)
        if let existing = clientNoticeStates[key] {
            if existing.serverName.isEmpty && !serverName.isEmpty {
                existing.serverName = serverName
            }
            return existing
        }
        let created = ClientNoticeState(serverName: serverName)
        clientNoticeStates[key] = created
        return created
    }

    /// Open (or focus) the Volume & Connection Info window for `session`, showing
    /// connection metadata and the recorded server message history.
    func openConnectionInfo(for session: BrowserSession) {
        if let existing = connectionInfoWindows.first(where: {
            $0.isOpen
                && ObjectIdentifier($0.session.client) == ObjectIdentifier(session.client)
                && $0.session.volumeID == session.volumeID
        }) {
            SetWindowFocus.now("###conninfo_\(existing.windowID)")
            return
        }
        let notices = noticeState(for: session.client, serverName: session.serverName)
        let entry = ConnectionInfoEntry(session: session, noticeState: notices)
        connectionInfoWindows.append(entry)
    }

    /// Begin streaming live server messages & attention notices from `client` into
    /// `ClientNoticeState`, firing a background OS notification when `AfterTalkGUI`
    /// is inactive and a live broadcast or shutdown warning arrives.
    func startListeningForServerEvents(
        client: AFPClient,
        serverName: String,
        machineType: String = "",
        afpVersionString: String = ""
    ) {
        let clientID = ObjectIdentifier(client)
        let notices = noticeState(for: client, serverName: serverName)
        notices.serverName = serverName
        if !machineType.isEmpty { notices.machineType = machineType }
        if !afpVersionString.isEmpty { notices.afpVersionString = afpVersionString }

        clientEventTasks[clientID]?.cancel()
        clientEventTasks[clientID] = Task { @MainActor [weak self] in
            // Subscribe before reading the history snapshot so no notice arriving between
            // snapshot and stream registration can be missed (ClientNoticeState deduplicates by id).
            let stream = await client.serverEvents()

            // Ingest any messages already fetched during login (e.g. login greeting).
            let existing = await client.serverMessages
            for notice in existing {
                notices.record(notice)
            }

            for await notice in stream {
                guard !Task.isCancelled else { break }
                let isNew = notices.record(notice)
                if isNew && notice.isLiveAttention {
                    let title = "\(notice.categoryLabel) — \(notices.serverName)"
                    PlatformBridge.postBackgroundNotification(title: title, body: notice.summaryText)
                }
            }
            self?.clientEventTasks.removeValue(forKey: clientID)
        }
    }

}
