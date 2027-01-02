// HelperMonitorService.swift
// AfterTalkGUI
//
// Connects to the AfterTalkHelper LaunchDaemon over XPC and automatically polls
// live connections and helper logs while the Helper Monitor window is open.

import Foundation
import Shared
import SwiftImGui

/// A line of AfterTalk Helper's log.
struct HelperLogRow: Identifiable, Sendable {
    let id = UUID()
    let timestamp: Date
    let level: String
    let category: String
    let message: String
}

/// A connection that AfterTalk Helper holds.
struct HelperConnectionRow: Identifiable, Sendable {
    let id: String
    let transportType: String
    let serverAddress: String
    let connectedAt: Date
    let isSessionOpen: Bool
}

/// Asks AfterTalk Helper for its connections and log while the Helper Monitor window is open.
@MainActor
final class HelperMonitorService {
    @State var selectedTabIndex: Int32 = 0
    @State var isConnected: Bool = false
    @State var connectionCount: Int = 0
    @State var activeConnections: [HelperConnectionRow] = []
    @State var logs: [HelperLogRow] = []
    @State var errorMessage: String = ""
    /// When the user last chose Clear. The helper keeps the older messages and sends them each time.
    private var logsClearedAt: Date?

    #if os(macOS)
    private var connection: NSXPCConnection?
    private var pollTask: Task<Void, Never>?
    #endif

    func connectAndRefresh() {
        #if os(macOS)
        errorMessage = ""
        if connection == nil {
            let conn = NSXPCConnection(machServiceName: AfterTalkHelperServiceName, options: .privileged)
            conn.remoteObjectInterface = AfterTalkCombinedXPC.interface()
            conn.invalidationHandler = { [weak self] in
                Task { @MainActor [weak self] in
                    self?.isConnected = false
                    self?.connection = nil
                }
            }
            conn.interruptionHandler = { [weak self] in
                Task { @MainActor [weak self] in
                    self?.isConnected = false
                }
            }
            conn.resume()
            connection = conn
        }
        refresh()
        startPollingIfNeeded()
        #else
        isConnected = false
        errorMessage = "AfterTalk Helper is only used on macOS."
        #endif
    }

    #if os(macOS)
    private func startPollingIfNeeded() {
        guard pollTask == nil else { return }
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { break }
                self.refresh()
            }
        }
    }
    #endif

    func refresh() {
        #if os(macOS)
        guard let conn = connection else {
            connectAndRefresh()
            return
        }

        let proxy = conn.remoteObjectProxyWithErrorHandler { [weak self] error in
            Task { @MainActor [weak self] in
                self?.isConnected = false
                self?.errorMessage = PlatinumForm.friendlyError(error)
            }
        } as? any AfterTalkNewMonitorProtocol

        guard let proxy else {
            isConnected = false
            errorMessage = "Could not connect to AfterTalk Helper."
            return
        }

        proxy.subscribeToLogs { [weak self] messages in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let rows = messages.map {
                    HelperLogRow(timestamp: $0.timestamp, level: $0.level, category: $0.category, message: $0.message)
                }
                self.isConnected = true
                self.errorMessage = ""
                self.show(rows)
            }
        }

        proxy.getConnectionCount { [weak self] count in
            Task { @MainActor [weak self] in
                self?.connectionCount = count
            }
        }

        proxy.getActiveConnections { [weak self] infos in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let rows = infos.map {
                    HelperConnectionRow(
                        id: $0.connectionID,
                        transportType: $0.transportType,
                        serverAddress: $0.serverAddress,
                        connectedAt: $0.connectedAt,
                        isSessionOpen: $0.isSessionOpen
                    )
                }
                self.activeConnections = rows
            }
        }
        #else
        isConnected = false
        #endif
    }

    /// Lists the newest messages of the helper, without those that the user cleared.
    func show(_ rows: [HelperLogRow]) {
        let wanted = logsClearedAt.map { cleared in rows.filter { $0.timestamp > cleared } } ?? rows
        logs = Array(wanted.suffix(500))
    }

    func clearLogs() {
        logsClearedAt = Date()
        logs.removeAll()
    }

    func disconnect() {
        #if os(macOS)
        pollTask?.cancel()
        pollTask = nil
        if let conn = connection {
            if let proxy = conn.remoteObjectProxy as? any AfterTalkNewMonitorProtocol {
                proxy.unsubscribeFromLogs { }
            }
            conn.invalidate()
        }
        connection = nil
        #endif
        isConnected = false
    }
}
