// SettingsView.swift
// ClassicShare
//
// Application preferences

import SwiftUI

struct SettingsView: View {
    @AppStorage("autoReconnect") private var autoReconnect = true
    @AppStorage("showNotifications") private var showNotifications = true
    @AppStorage("defaultTimeout") private var defaultTimeout = 30
    @AppStorage("cacheSize") private var cacheSize = 100  // MB

    var body: some View {
        TabView {
            GeneralSettingsView(
                autoReconnect: $autoReconnect,
                showNotifications: $showNotifications
            )
            .tabItem {
                Label("General", systemImage: "gearshape")
            }

            ConnectionSettingsView(
                defaultTimeout: $defaultTimeout
            )
            .tabItem {
                Label("Connection", systemImage: "network")
            }

            AdvancedSettingsView(
                cacheSize: $cacheSize
            )
            .tabItem {
                Label("Advanced", systemImage: "wrench.and.screwdriver")
            }

            AboutView()
                .tabItem {
                    Label("About", systemImage: "info.circle")
                }
        }
        .frame(width: 450, height: 300)
    }
}

// MARK: - General Settings

struct GeneralSettingsView: View {
    @Binding var autoReconnect: Bool
    @Binding var showNotifications: Bool

    var body: some View {
        Form {
            Toggle("Auto-reconnect to servers on launch", isOn: $autoReconnect)

            Toggle("Show notifications for mount/unmount", isOn: $showNotifications)
        }
        .padding()
    }
}

// MARK: - Connection Settings

struct ConnectionSettingsView: View {
    @Binding var defaultTimeout: Int

    var body: some View {
        Form {
            Section {
                Picker("Connection timeout:", selection: $defaultTimeout) {
                    Text("15 seconds").tag(15)
                    Text("30 seconds").tag(30)
                    Text("60 seconds").tag(60)
                    Text("120 seconds").tag(120)
                }
            }

            Section {
                Text("Tip: Increase the timeout if connecting to older or slower Macs.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
    }
}

// MARK: - Advanced Settings

struct AdvancedSettingsView: View {
    @Binding var cacheSize: Int

    var body: some View {
        Form {
            Section {
                Picker("Directory cache size:", selection: $cacheSize) {
                    Text("50 MB").tag(50)
                    Text("100 MB").tag(100)
                    Text("200 MB").tag(200)
                    Text("500 MB").tag(500)
                }
            }

            Section {
                Text("The directory cache stores file listings to improve browsing performance.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
    }
}

// MARK: - About View

struct AboutView: View {
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 48))
                .foregroundStyle(.blue)

            Text("ClassicShare")
                .font(.title)
                .fontWeight(.bold)

            Text("Version 1.0")
                .foregroundStyle(.secondary)

            Text("Connect to Classic Mac OS file shares\nusing AFP 2.1/2.2")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .font(.callout)

            Divider()
                .frame(width: 200)

            Text("For System 7, 8, and 9 Macs\nwith Personal File Sharing enabled")
                .multilineTextAlignment(.center)
                .font(.caption)
                .foregroundStyle(.secondary)

            Spacer()
        }
        .padding()
    }
}

#Preview {
    SettingsView()
}
