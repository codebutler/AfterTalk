// ConnectionsView.swift
// ClassicShare
//
// View showing active AFP connections from ClassicShareHelper

import SwiftUI

struct ConnectionsView: View {
    @ObservedObject var logService: XPCLogService
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            // Toolbar
            HStack(spacing: 8) {
                // Connection count
                HStack(spacing: 4) {
                    Circle()
                        .fill(logService.isConnected ? Color.green : Color.red)
                        .frame(width: 8, height: 8)
                    Text("\(logService.activeConnections.count) active")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }

                Spacer()

                // Refresh button
                Button {
                    logService.refreshConnections()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .foregroundColor(.secondary)
                .help("Refresh connections")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(colorScheme == .dark ? Color(white: 0.15) : Color(white: 0.92))

            Divider()

            // Connections list
            if logService.activeConnections.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "network.slash")
                        .font(.system(size: 32))
                        .foregroundColor(.secondary)
                    Text("No active connections")
                        .font(.system(size: 13))
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(logService.activeConnections) { connection in
                        ConnectionRow(connection: connection)
                    }
                }
                .listStyle(.plain)
            }

            Divider()

            // Status bar
            HStack {
                if !logService.isConnected {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                        .font(.system(size: 10))
                    Text("Helper not connected")
                        .font(.system(size: 10))
                        .foregroundColor(.orange)
                } else {
                    Text("Live updates")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }

                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(colorScheme == .dark ? Color(white: 0.12) : Color(white: 0.95))
        }
        .onAppear {
            logService.refreshConnections()
        }
    }
}

// MARK: - Connection Row

struct ConnectionRow: View {
    let connection: AFPConnectionEntry
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 12) {
            // Transport icon
            Image(systemName: connection.transportIcon)
                .font(.system(size: 16))
                .foregroundColor(.accentColor)
                .frame(width: 24)

            // Connection info
            VStack(alignment: .leading, spacing: 2) {
                // Server address
                Text(connection.serverAddress)
                    .font(.system(size: 12, weight: .medium))

                // User and status
                HStack(spacing: 8) {
                    // Username
                    HStack(spacing: 4) {
                        Image(systemName: "person.fill")
                            .font(.system(size: 9))
                        Text(connection.displayName)
                            .font(.system(size: 10))
                    }
                    .foregroundColor(connection.username.isEmpty ? .secondary : .primary)

                    // Status indicator
                    HStack(spacing: 4) {
                        Circle()
                            .fill(connection.isSessionOpen ? Color.green : Color.orange)
                            .frame(width: 6, height: 6)
                        Text(connection.statusString)
                            .font(.system(size: 10))
                    }
                    .foregroundColor(.secondary)
                }
            }

            Spacer()

            // Duration
            VStack(alignment: .trailing, spacing: 2) {
                Text(connection.durationString)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)

                Text(connection.transportName)
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Preview

#Preview {
    ConnectionsView(logService: XPCLogService.shared)
        .frame(width: 400, height: 300)
}
