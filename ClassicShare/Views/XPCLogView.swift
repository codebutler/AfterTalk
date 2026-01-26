// XPCLogView.swift
// ClassicShare
//
// Log viewer window showing ClassicShareHelper activity

import SwiftUI
import AppKit

enum XPCLogTab: String, CaseIterable {
    case logs = "Logs"
    case connections = "Connections"
}

struct XPCLogView: View {
    @ObservedObject var logService: XPCLogService
    @State private var selectedTab: XPCLogTab = .logs
    @State private var autoScroll = true
    @State private var filterText = ""
    @State private var showDebug = true
    @Environment(\.colorScheme) private var colorScheme

    private var filteredEntries: [XPCLogEntry] {
        var entries = logService.logEntries

        // Filter by level
        if !showDebug {
            entries = entries.filter { $0.level != "debug" }
        }

        // Filter by text
        if !filterText.isEmpty {
            entries = entries.filter { entry in
                entry.message.localizedCaseInsensitiveContains(filterText) ||
                entry.category.localizedCaseInsensitiveContains(filterText) ||
                entry.level.localizedCaseInsensitiveContains(filterText)
            }
        }

        return entries
    }

    var body: some View {
        VStack(spacing: 0) {
            // Tab picker header
            HStack {
                Picker("", selection: $selectedTab) {
                    ForEach(XPCLogTab.allCases, id: \.self) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 180)

                Spacer()

                // Service status indicator
                HStack(spacing: 4) {
                    Circle()
                        .fill(logService.isConnected ? Color.green : Color.red)
                        .frame(width: 8, height: 8)
                    Text(logService.isConnected ? "Connected" : "Disconnected")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)

                    if logService.isConnected {
                        Text("(\(logService.connectionCount) clients)")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(colorScheme == .dark ? Color(white: 0.15) : Color(white: 0.92))

            Divider()

            // Content based on selected tab
            switch selectedTab {
            case .logs:
                logsContent
            case .connections:
                ConnectionsView(logService: logService)
            }
        }
        .frame(minWidth: 600, minHeight: 300)
        .onAppear {
            if !logService.isConnected {
                logService.connect()
            }
        }
    }

    private var logsContent: some View {
        VStack(spacing: 0) {
            // Logs toolbar
            HStack(spacing: 8) {
                // Debug toggle
                Toggle("Debug", isOn: $showDebug)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))

                Spacer()

                // Filter field
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                    TextField("Filter", text: $filterText)
                        .font(.system(size: 11))
                        .textFieldStyle(.plain)
                        .frame(width: 100)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(colorScheme == .dark ? Color(white: 0.2) : Color(white: 0.95))
                .cornerRadius(4)
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
                )

                // Auto-scroll toggle
                Button {
                    autoScroll.toggle()
                } label: {
                    Image(systemName: autoScroll ? "arrow.down.to.line" : "arrow.down.to.line.compact")
                        .font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .foregroundColor(autoScroll ? .accentColor : .secondary)
                .help(autoScroll ? "Auto-scroll enabled" : "Auto-scroll disabled")

                // Copy all button
                Button {
                    let text = filteredEntries.map { entry in
                        "\(entry.formattedTime) [\(entry.levelShort)] \(entry.category): \(entry.message)"
                    }.joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .foregroundColor(.secondary)
                .help("Copy all entries")

                // Clear button
                Button {
                    logService.clearLog()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .foregroundColor(.secondary)
                .help("Clear log")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(colorScheme == .dark ? Color(white: 0.18) : Color(white: 0.95))

            Divider()

            // Log list
            ScrollViewReader { proxy in
                List {
                    ForEach(filteredEntries) { entry in
                        LogEntryRow(entry: entry)
                            .id(entry.id)
                    }
                }
                .listStyle(.plain)
                .font(.system(size: 11, design: .monospaced))
                .onChange(of: logService.logEntries.count) { _, _ in
                    if autoScroll, let lastEntry = filteredEntries.last {
                        withAnimation(.easeOut(duration: 0.1)) {
                            proxy.scrollTo(lastEntry.id, anchor: .bottom)
                        }
                    }
                }
            }

            Divider()

            // Status bar
            HStack {
                if let error = logService.errorMessage {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                        .font(.system(size: 10))
                    Text(error)
                        .font(.system(size: 10))
                        .foregroundColor(.orange)
                        .lineLimit(1)
                } else {
                    Text("\(filteredEntries.count) entries")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }

                Spacer()

                if !filterText.isEmpty || !showDebug {
                    Text("Filtered from \(logService.logEntries.count)")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(colorScheme == .dark ? Color(white: 0.12) : Color(white: 0.95))
        }
    }
}

// MARK: - Log Entry Row

struct LogEntryRow: View {
    let entry: XPCLogEntry
    @Environment(\.colorScheme) private var colorScheme

    /// Full text representation for copying
    private var fullText: String {
        "\(entry.formattedTime) [\(entry.levelShort)] \(entry.category): \(entry.message)"
    }

    var body: some View {
        HStack(spacing: 8) {
            // Timestamp
            Text(entry.formattedTime)
                .foregroundColor(.secondary)
                .frame(width: 85, alignment: .leading)

            // Level
            Text(entry.levelShort)
                .foregroundColor(levelColor)
                .frame(width: 30, alignment: .leading)

            // Category
            Text(entry.category)
                .foregroundColor(.secondary)
                .frame(width: 60, alignment: .leading)

            // Message
            Text(entry.message)
                .foregroundColor(messageColor)
                .lineLimit(1)
                .textSelection(.enabled)

            Spacer()
        }
        .padding(.vertical, 1)
        .contextMenu {
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(fullText, forType: .string)
            }
        }
    }

    private var levelColor: Color {
        switch entry.level {
        case "debug": return .secondary
        case "info": return .primary
        case "error": return .orange
        case "fault": return .red
        default: return .primary
        }
    }

    private var messageColor: Color {
        switch entry.level {
        case "error", "fault": return .red
        default: return colorScheme == .dark ? .white : .primary
        }
    }
}

// MARK: - Preview

#Preview {
    XPCLogView(logService: XPCLogService.shared)
        .frame(width: 700, height: 400)
}
