// SettingsView.swift
// AfterTalk
//
// Application preferences - Mac OS 9 Platinum style

import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            AboutView()
                .tabItem {
                    Label("About", systemImage: "info.circle")
                }
        }
        .font(PlatinumFonts.system)
        .background(PlatinumColors.windowBackground)
        .frame(width: 420, height: 280)
    }
}

// MARK: - About View

struct AboutView: View {
    private var appVersion: String {
        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let buildVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "Version \(shortVersion) (\(buildVersion))"
    }

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 48))
                .foregroundStyle(PlatinumColors.selection)

            Text("AfterTalk")
                .font(PlatinumFonts.systemBold)
                .foregroundColor(PlatinumColors.text)

            Text(appVersion)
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
