// SettingsView.swift
// ClassicShare
//
// Application preferences - Mac OS 9 Platinum style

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
        .font(PlatinumFonts.system)
        .background(PlatinumColors.windowBackground)
        .frame(width: 450, height: 300)
    }
}

// MARK: - General Settings

struct GeneralSettingsView: View {
    @Binding var autoReconnect: Bool
    @Binding var showNotifications: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Toggle("Auto-reconnect to servers on launch", isOn: $autoReconnect)
                .toggleStyle(.platinum)

            Toggle("Show notifications for mount/unmount", isOn: $showNotifications)
                .toggleStyle(.platinum)

            Spacer()
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(PlatinumColors.windowBackground)
    }
}

// MARK: - Connection Settings

struct ConnectionSettingsView: View {
    @Binding var defaultTimeout: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Connection timeout:")
                    .font(PlatinumFonts.system)
                    .foregroundColor(PlatinumColors.text)

                Picker("", selection: $defaultTimeout) {
                    Text("15 seconds").tag(15)
                    Text("30 seconds").tag(30)
                    Text("60 seconds").tag(60)
                    Text("120 seconds").tag(120)
                }
                .pickerStyle(.menu)
                .font(PlatinumFonts.system)
            }

            // 3D separator
            VStack(spacing: 0) {
                Rectangle().fill(PlatinumColors.shadow).frame(height: 1)
                Rectangle().fill(PlatinumColors.highlight).frame(height: 1)
            }

            Text("Tip: Increase the timeout if connecting to older or slower Macs.")
                .font(PlatinumFonts.system)
                .foregroundStyle(PlatinumColors.inactiveText)

            Spacer()
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(PlatinumColors.windowBackground)
    }
}

// MARK: - Advanced Settings

struct AdvancedSettingsView: View {
    @Binding var cacheSize: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Directory cache size:")
                    .font(PlatinumFonts.system)
                    .foregroundColor(PlatinumColors.text)

                Picker("", selection: $cacheSize) {
                    Text("50 MB").tag(50)
                    Text("100 MB").tag(100)
                    Text("200 MB").tag(200)
                    Text("500 MB").tag(500)
                }
                .pickerStyle(.menu)
                .font(PlatinumFonts.system)
            }

            // 3D separator
            VStack(spacing: 0) {
                Rectangle().fill(PlatinumColors.shadow).frame(height: 1)
                Rectangle().fill(PlatinumColors.highlight).frame(height: 1)
            }

            Text("The directory cache stores file listings to improve browsing performance.")
                .font(PlatinumFonts.system)
                .foregroundStyle(PlatinumColors.inactiveText)

            Spacer()
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(PlatinumColors.windowBackground)
    }
}

// MARK: - About View

struct AboutView: View {
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 48))
                .foregroundStyle(PlatinumColors.selection)

            Text("ClassicShare")
                .font(PlatinumFonts.systemBold)
                .foregroundColor(PlatinumColors.text)

            Text("Version 1.0")
                .font(PlatinumFonts.system)
                .foregroundStyle(PlatinumColors.inactiveText)

            Text("Connect to Classic Mac OS file shares\nusing AFP 2.1/2.2")
                .font(PlatinumFonts.system)
                .multilineTextAlignment(.center)
                .foregroundStyle(PlatinumColors.inactiveText)

            // 3D separator
            VStack(spacing: 0) {
                Rectangle().fill(PlatinumColors.shadow).frame(height: 1)
                Rectangle().fill(PlatinumColors.highlight).frame(height: 1)
            }
            .frame(width: 200)

            Text("For System 7, 8, and 9 Macs\nwith Personal File Sharing enabled")
                .font(PlatinumFonts.small)
                .multilineTextAlignment(.center)
                .foregroundStyle(PlatinumColors.inactiveText)

            Spacer()
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PlatinumColors.windowBackground)
    }
}

#Preview {
    SettingsView()
}
