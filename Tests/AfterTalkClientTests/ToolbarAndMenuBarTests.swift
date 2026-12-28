// ToolbarAndMenuBarTests.swift
// AfterTalkClientTests

import XCTest
@testable import AfterTalkClient

final class ToolbarAndMenuBarTests: XCTestCase {
    // MARK: - ToolbarServiceButton Visibility Logic

    func testDefaultPinnedSetContainsCoreServicesOnly() {
        XCTAssertEqual(
            ToolbarServiceButton.defaultPinned,
            [.appleShare, .printing, .peers]
        )

        let visibleWhenAllStopped = ToolbarServiceButton.visibleServices(
            pinned: ToolbarServiceButton.defaultPinned,
            states: [:]
        )
        XCTAssertEqual(visibleWhenAllStopped, [.appleShare, .printing, .peers])
    }

    func testSetupWizardEnabledServicesPinning() {
        // Default Setup Assistant draft enables AppleShare, Printing, Proxy (HTTP), Peers, and MCP
        let recommended = SetupWizardDefaults.makeRecommendedDraft(hostName: "Quadra 800")
        XCTAssertEqual(
            ToolbarServiceButton.servicesEnabled(in: recommended),
            [.appleShare, .printing, .peers, .proxy, .mcp]
        )

        // Enabling optional extras + TLS bridge pins those services too
        var allEnabled = recommended
        allEnabled.enableRouter = true
        allEnabled.enableMacIPGateway = true
        allEnabled.enableTimeServer = true
        allEnabled.enableNetBootServer = true
        allEnabled.enableARAPServer = true
        allEnabled.enableHTTPProxy = false
        allEnabled.enableTLSBridge = true
        XCTAssertEqual(
            ToolbarServiceButton.servicesEnabled(in: allEnabled),
            Set(ToolbarServiceButton.allCases)
        )

        // Disabling everything yields an empty set
        var allDisabled = recommended
        allDisabled.enableFileSharing = false
        allDisabled.enablePrinting = false
        allDisabled.enableP2P = false
        allDisabled.enableHTTPProxy = false
        allDisabled.enableTLSBridge = false
        allDisabled.enableMCP = false
        XCTAssertTrue(ToolbarServiceButton.servicesEnabled(in: allDisabled).isEmpty)
    }

    func testAutoShowWhenRunningStartingErrorOrPendingBadge() {
        let pinned = ToolbarServiceButton.defaultPinned

        // Unpinned services appear automatically while active, starting, errored, or badged
        let states: [ToolbarServiceButton: ToolbarServiceRuntimeState] = [
            .proxy: ToolbarServiceRuntimeState(isRunning: true),
            .router: ToolbarServiceRuntimeState(isStarting: true),
            .dialIn: ToolbarServiceRuntimeState(hasError: true),
            .mcp: ToolbarServiceRuntimeState(pendingBadgeCount: 2),
        ]

        let visible = ToolbarServiceButton.visibleServices(pinned: pinned, states: states)
        XCTAssertEqual(visible, [.appleShare, .printing, .peers, .proxy, .router, .dialIn, .mcp])

        // Full-color icon applies only while running or starting (not errored/stopped)
        XCTAssertTrue(states[.proxy]!.isActiveForIcon)
        XCTAssertTrue(states[.router]!.isActiveForIcon)
        XCTAssertFalse(states[.dialIn]!.isActiveForIcon)
        XCTAssertFalse(states[.mcp]!.isActiveForIcon)

        // Once stopped with no error or badge, unpinned services disappear again
        let stoppedStates: [ToolbarServiceButton: ToolbarServiceRuntimeState] = [
            .proxy: .stopped,
            .router: .stopped,
            .dialIn: .stopped,
            .mcp: .stopped,
        ]
        XCTAssertEqual(
            ToolbarServiceButton.visibleServices(pinned: pinned, states: stoppedStates),
            [.appleShare, .printing, .peers]
        )
    }

    func testPinnedToolbarServicesUserDefaultsPersistence() {
        let suiteName = "AfterTalkTests.ToolbarPinned.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Missing key returns defaultPinned
        XCTAssertEqual(
            ToolbarServiceButton.loadPinned(from: defaults),
            ToolbarServiceButton.defaultPinned
        )

        // Saving custom set round-trips cleanly
        let custom: Set<ToolbarServiceButton> = [.appleShare, .proxy, .router, .mcp]
        ToolbarServiceButton.savePinned(custom, to: defaults)
        XCTAssertEqual(ToolbarServiceButton.loadPinned(from: defaults), custom)

        // Saving an explicitly empty set is preserved (does not silently revert to defaults)
        ToolbarServiceButton.savePinned([], to: defaults)
        XCTAssertEqual(ToolbarServiceButton.loadPinned(from: defaults), [])
    }

    // MARK: - StatusBarMenuBuilder Section Headers & Flat Layout

    func testStatusBarMenuOmitsSavedServersSectionWhenEmpty() {
        let snapshot = StatusBarMenuSnapshot(
            isCompactMode: true,
            savedServers: [],
            mountedVolumes: [
                StatusBarMenuItemRef(id: "vol-1", title: "Macintosh HD"),
            ],
            visibleServices: [.appleShare, .printing, .peers],
            serviceStates: [
                .appleShare: ToolbarServiceRuntimeState(isRunning: true, canToggle: true),
                .printing: ToolbarServiceRuntimeState(isStarting: true, canToggle: true),
                .peers: ToolbarServiceRuntimeState(isRunning: false, canToggle: true),
            ],
            supportsHelperDaemon: true
        )

        let items = StatusBarMenuBuilder.buildDescriptors(from: snapshot)

        // Extract section headers in order
        let headers = items.compactMap { item -> String? in
            if case .sectionHeader(let title) = item { return title }
            return nil
        }
        XCTAssertEqual(headers, ["Mounted Volumes", "Services", "Utilities"])

        // Top quick items
        XCTAssertEqual(items[0], .action(id: .openChooser, title: "Chooser...", isChecked: nil, isEnabled: true))
        XCTAssertEqual(items[1], .action(id: .openServerAddress, title: "Server Address...", isChecked: nil, isEnabled: true))
        XCTAssertEqual(items[2], .action(id: .toggleCompactMode, title: "Compact Mode", isChecked: true, isEnabled: true))

        // Mounted Volumes section includes header, window opener, and direct 1-click volume
        XCTAssertTrue(items.contains(.action(id: .openMountedVolumes, title: "Mounted Volumes...", isChecked: nil, isEnabled: true)))
        XCTAssertTrue(items.contains(.action(id: .revealMountedVolume(index: 0), title: "Macintosh HD", isChecked: nil, isEnabled: true)))

        // Services section mirrors toolbar list with running checkmark & starting suffix
        XCTAssertTrue(items.contains(.action(id: .toggleService(.appleShare), title: "AppleShare", isChecked: true, isEnabled: true)))
        XCTAssertTrue(items.contains(.action(id: .toggleService(.printing), title: "Virtual Printers (Starting...)", isChecked: false, isEnabled: true)))
        XCTAssertTrue(items.contains(.action(id: .toggleService(.peers), title: "Peer Sharing", isChecked: false, isEnabled: true)))

        // Utilities section includes Helper Monitor on macOS and excludes Network Assistant
        XCTAssertTrue(items.contains(.action(id: .openNetworkInspector, title: "Network Inspector...", isChecked: nil, isEnabled: true)))
        XCTAssertTrue(items.contains(.action(id: .openPacketMonitor, title: "Packet Monitor...", isChecked: nil, isEnabled: true)))
        XCTAssertTrue(items.contains(.action(id: .openProgramLinking, title: "Program Linking...", isChecked: nil, isEnabled: true)))
        XCTAssertTrue(items.contains(.action(id: .openHelperMonitor, title: "Helper Monitor...", isChecked: nil, isEnabled: true)))
        XCTAssertTrue(items.contains(.action(id: .bringAllToFront, title: "Bring All to Front", isChecked: nil, isEnabled: true)))
        XCTAssertFalse(items.contains { item in
            if case .action(_, let title, _, _) = item { return title.contains("Network Assistant") }
            return false
        })

        // Footer items after separator
        let tail = Array(items.suffix(6))
        XCTAssertEqual(tail, [
            .separator,
            .action(id: .openCustomizeToolbar, title: "Customize Toolbar...", isChecked: nil, isEnabled: true),
            .action(id: .openSetupAssistant, title: "Setup Assistant...", isChecked: nil, isEnabled: true),
            .action(id: .openSettings, title: "Settings...", isChecked: nil, isEnabled: true),
            .action(id: .checkForUpdates, title: "Check for Updates...", isChecked: nil, isEnabled: true),
            .action(id: .quit, title: "Quit AfterTalk", isChecked: nil, isEnabled: true),
        ])
    }

    func testStatusBarMenuIncludesSavedServersAllTenServicesAndHidesHelperOnLinux() {
        let allStates = Dictionary(
            uniqueKeysWithValues: ToolbarServiceButton.allCases.map {
                ($0, ToolbarServiceRuntimeState(isRunning: $0 == .mcp, canToggle: true))
            }
        )
        let snapshot = StatusBarMenuSnapshot(
            isCompactMode: false,
            savedServers: [
                StatusBarMenuItemRef(id: "s1", title: "Quadra 800"),
                StatusBarMenuItemRef(id: "s2", title: "PowerMac G4"),
            ],
            mountedVolumes: [],
            visibleServices: ToolbarServiceButton.allCases,
            serviceStates: allStates,
            supportsHelperDaemon: false
        )

        let items = StatusBarMenuBuilder.buildDescriptors(from: snapshot)
        let headers = items.compactMap { item -> String? in
            if case .sectionHeader(let title) = item { return title }
            return nil
        }
        XCTAssertEqual(headers, ["Saved Servers", "Mounted Volumes", "Services", "Utilities"])

        // Direct 1-click saved server items (flat, no nested submenu)
        XCTAssertTrue(items.contains(.action(id: .connectSavedServer(index: 0), title: "Quadra 800", isChecked: nil, isEnabled: true)))
        XCTAssertTrue(items.contains(.action(id: .connectSavedServer(index: 1), title: "PowerMac G4", isChecked: nil, isEnabled: true)))

        // All 10 services present in canonical order
        let serviceActions = items.compactMap { item -> ToolbarServiceButton? in
            if case .action(.toggleService(let service), _, _, _) = item { return service }
            return nil
        }
        XCTAssertEqual(serviceActions, ToolbarServiceButton.allCases)

        // Helper Monitor omitted on Linux (supportsHelperDaemon == false)
        XCTAssertFalse(items.contains { item in
            if case .action(.openHelperMonitor, _, _, _) = item { return true }
            return false
        })
    }

    func testStatusBarMenuDisablesCheckForUpdatesOnWebAndOmitsOnMacAppStore() {
        let webSnapshot = StatusBarMenuSnapshot(
            showsCheckForUpdates: true,
            canCheckForUpdates: false
        )
        let webItems = StatusBarMenuBuilder.buildDescriptors(from: webSnapshot)
        XCTAssertTrue(webItems.contains(
            .action(id: .checkForUpdates, title: "Check for Updates...", isChecked: nil, isEnabled: false)
        ))

        let masSnapshot = StatusBarMenuSnapshot(
            showsCheckForUpdates: false,
            canCheckForUpdates: false
        )
        let masItems = StatusBarMenuBuilder.buildDescriptors(from: masSnapshot)
        XCTAssertFalse(masItems.contains { item in
            if case .action(.checkForUpdates, _, _, _) = item { return true }
            return false
        })
    }
}
