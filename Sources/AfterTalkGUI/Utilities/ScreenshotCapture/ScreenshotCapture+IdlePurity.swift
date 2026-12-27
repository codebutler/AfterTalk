#if !os(WASI)
// ScreenshotCapture+IdlePurity.swift
// AfterTalkGUI
//
// Automated idle-frame purity verification sweeping every Settings pane (and sub-tabs),
// every Service Activity window, and the Setup Wizard. Verifies that rendering idle
// frames with no user interaction triggers ZERO UserDefaults writes and ZERO spurious
// MCP service restarts.
//
// Triggered via:
//   AFTERTALK_IDLE_PURITY_CHECK=1 .build/debug/AfterTalkGUI

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import SwiftImGui
import RetroProxy

extension ScreenshotCapture {
    private final class DefaultsChangeCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var _count = 0

        func increment() {
            lock.lock()
            _count += 1
            lock.unlock()
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return _count
        }
    }

    /// Sweeps every Settings pane, Service Activity window, and the Setup Wizard,
    /// failing with a non-zero exit code if idle rendering triggers any `UserDefaults`
    /// mutation or spurious MCP service restart.
    static func runIdlePurityCheck(appState: AppState) async {
        appState.showMainWindow = false

        // Seed realistic active/editable states so checkboxes, combos, and inputs are
        // exercised across their live branches (including MCP active + HTTP enabled,
        // Printing set to CUPS, Router with ports, Proxy enabled, etc.).
        appState.mcpService.seedDemo(active: true)
        appState.retroProxyService.seedDemo(mode: .retro)
        appState.netBootService.seedDemo(withNetBoot1: false)
        appState.p2pService.seedDemo()
        let routerIface = appState.selectedInterfaceName.isEmpty ? "en0" : appState.selectedInterfaceName
        appState.routerService.seedDemo(primaryInterface: routerIface)

        await waitFrames(150)

        var failures: [String] = []

        func verifyIdle(_ label: String, settleMs: Int = 100, observeMs: Int = 250) async {
            await waitFrames(settleMs)
            let counter = DefaultsChangeCounter()
            let observer = NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification,
                object: nil,
                queue: nil
            ) { _ in
                counter.increment()
            }
            let mcpStartsBefore = appState.mcpService.startInvocationCount

            await waitFrames(observeMs)

            NotificationCenter.default.removeObserver(observer)
            let defaultsWrites = counter.count
            let mcpStarts = appState.mcpService.startInvocationCount - mcpStartsBefore

            if defaultsWrites == 0 && mcpStarts == 0 {
                print("[IDLE PURITY PASS] \(label)")
            } else {
                let msg = "[IDLE PURITY FAIL] \(label): UserDefaults writes=\(defaultsWrites), MCP starts=\(mcpStarts)"
                print(msg)
                failures.append(msg)
            }
            fflush(nil)
        }

        // 1. All 13 Settings panes & sub-tabs
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)

        appState.selectedSettingsTab = 9
        appState.selectedApplicationSettingsTab = 0
        await verifyIdle("Settings -> Application (General)")
        appState.selectedApplicationSettingsTab = 1
        await verifyIdle("Settings -> Application (Appearance)")
        appState.selectedApplicationSettingsTab = 0

        appState.selectedSettingsTab = 1
        await verifyIdle("Settings -> Finder")

        appState.selectedSettingsTab = 0
        appState.selectedNetworkSettingsTab = 0
        await verifyIdle("Settings -> Network (Interfaces)")
        appState.selectedNetworkSettingsTab = 1
        await verifyIdle("Settings -> Network (LocalTalk)")
        appState.selectedNetworkSettingsTab = 2
        await verifyIdle("Settings -> Network (Advanced)")
        appState.selectedNetworkSettingsTab = 0

        let servicePanes: [(Int32, String)] = [
            (2,  "Settings -> AppleShare"),
            (8,  "Settings -> Dial-In"),
            (4,  "Settings -> MacIP"),
            (10, "Settings -> MCP"),
            (7,  "Settings -> NetBoot"),
            (11, "Settings -> Peers"),
            (3,  "Settings -> Printing"),
            (6,  "Settings -> Proxy"),
            (12, "Settings -> Router (Ports)"),
            (5,  "Settings -> Time"),
        ]
        appState.routerService.selectedSettingsTab = 0
        for (tab, name) in servicePanes {
            appState.selectedSettingsTab = tab
            await verifyIdle(name)
            if tab == 12 {
                appState.routerService.selectedSettingsTab = 1
                await verifyIdle("Settings -> Router (AURP)")
                appState.routerService.selectedSettingsTab = 0
            }
        }
        appState.showSettings = false

        // 2. Service Activity windows
        appState.showAppleShareActivity = true
        await verifyIdle("Activity -> AppleShare")
        appState.showAppleShareActivity = false

        appState.arapService.seedDemo(active: true)
        appState.showARAPActivity = true
        await verifyIdle("Activity -> Dial-In")
        appState.showARAPActivity = false
        appState.arapService.clearDemo()

        appState.showMCPActivity = true
        await verifyIdle("Activity -> MCP")
        appState.showMCPActivity = false

        appState.openMCPAgentInstructions(
            source: .settings,
            commandPath: "/Applications/AfterTalk.app/Contents/MacOS/aft"
        )
        await verifyIdle("Window -> Agent Setup Instructions")
        appState.closeMCPAgentInstructions()

        appState.showNetBootActivity = true
        await verifyIdle("Activity -> NetBoot")
        appState.showNetBootActivity = false

        appState.showP2PActivity = true
        await verifyIdle("Activity -> Peers")
        appState.showP2PActivity = false

        appState.showPrinters = true
        await verifyIdle("Activity -> Printing")
        appState.showPrinters = false

        appState.showRetroProxyLog = true
        await verifyIdle("Activity -> Proxy")
        appState.showRetroProxyLog = false

        appState.showRouterActivity = true
        await verifyIdle("Activity -> Router")
        appState.showRouterActivity = false

        // 3. Setup Wizard
        appState.showSetupWizard = true
        await verifyIdle("Setup Wizard")
        appState.showSetupWizard = false

        // Clean up demo state
        appState.mcpService.clearDemo()
        appState.retroProxyService.clearDemo()
        appState.netBootService.clearDemo()
        appState.routerService.clearDemo()

        if failures.isEmpty {
            print("[IDLE PURITY] ALL CHECKS PASSED (0 UserDefaults writes, 0 spurious MCP restarts)")
            fflush(nil)
            Application.quit()
        } else {
            print("[IDLE PURITY] \(failures.count) FAILURE(S) DETECTED")
            fflush(nil)
            exit(1)
        }
    }
}
#endif
