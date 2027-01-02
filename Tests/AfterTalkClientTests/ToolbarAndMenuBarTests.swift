// ToolbarAndMenuBarTests.swift
// AfterTalkClientTests

import Foundation
import Testing
@testable import AfterTalkClient

struct ToolbarAndMenuBarTests {
    private static let appleShare = ToolbarServiceButton(
        id: "appleShare", toolbarLabel: "AppleShare", menuTitle: "AppleShare", isPinnedByDefault: true
    )
    private static let printing = ToolbarServiceButton(
        id: "printing", toolbarLabel: "Virtual Printers", menuTitle: "Virtual Printers", isPinnedByDefault: true
    )
    private static let proxy = ToolbarServiceButton(id: "proxy", toolbarLabel: "Proxy", menuTitle: "Retro Proxy")
    private static let all = [appleShare, printing, proxy]

    @Test("A service shows itself while it is on or needs attention")
    func autoShow() {
        #expect(ToolbarServiceRuntimeState(isRunning: true).shouldAutoShow)
        #expect(ToolbarServiceRuntimeState(isStarting: true).shouldAutoShow)
        #expect(ToolbarServiceRuntimeState(hasError: true).shouldAutoShow)
        #expect(ToolbarServiceRuntimeState(pendingBadgeCount: 2).shouldAutoShow)
        #expect(!ToolbarServiceRuntimeState().shouldAutoShow)
        // The icon has its colors only while the service is on.
        #expect(ToolbarServiceRuntimeState(isRunning: true).isActiveForIcon)
        #expect(ToolbarServiceRuntimeState(isStarting: true).isActiveForIcon)
        #expect(!ToolbarServiceRuntimeState(hasError: true).isActiveForIcon)
        #expect(!ToolbarServiceRuntimeState(pendingBadgeCount: 2).isActiveForIcon)
    }

    @Test("The pinned services are kept, also when there are none")
    func pinnedServices() throws {
        let suiteName = "AfterTalkTests.ToolbarPinned.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        func pinned() -> Set<ToolbarServiceButton> { ToolbarServiceButton.loadPinned(from: defaults, of: Self.all) }

        #expect(pinned() == [Self.appleShare, Self.printing])
        ToolbarServiceButton.savePinned([Self.appleShare, Self.proxy], to: defaults)
        #expect(pinned() == [Self.appleShare, Self.proxy])
        ToolbarServiceButton.savePinned([], to: defaults)
        #expect(pinned() == [])
    }

    // MARK: - StatusBarMenuBuilder Section Headers & Flat Layout

    @Test func statusBarMenuOmitsSavedServersSectionWhenEmpty() {
        let snapshot = StatusBarMenuSnapshot(
            isMainWindowVisible: true,
            savedServers: [],
            services: [
                .init(button: Self.appleShare, state: ToolbarServiceRuntimeState(isRunning: true)),
                .init(button: Self.printing, state: ToolbarServiceRuntimeState(isStarting: true)),
                .init(button: Self.proxy, state: ToolbarServiceRuntimeState(canToggle: false)),
            ]
        )

        let items = StatusBarMenuBuilder.buildDescriptors(from: snapshot)

        // Extract section headers in order
        let headers = items.compactMap { item -> String? in
            if case .sectionHeader(let title) = item { return title }
            return nil
        }
        #expect(headers == ["Services"])

        // Top Show AfterTalk toggle item with checkmark when shown
        #expect(items[0] == .action(id: .toggleMainWindow, title: "Show AfterTalk", isChecked: true, isEnabled: true))
        #expect(items[1] == .sectionHeader(title: "Services"))

        // Services section mirrors toolbar list with running checkmark & starting suffix
        #expect(items.contains(.action(id: .toggleService(Self.appleShare), title: "AppleShare", isChecked: true, isEnabled: true)))
        #expect(items.contains(.action(id: .toggleService(Self.printing), title: "Virtual Printers (Starting...)", isChecked: false, isEnabled: true)))
        #expect(items.contains(.action(id: .toggleService(Self.proxy), title: "Retro Proxy", isChecked: false, isEnabled: false)))

        let allTitles = items.compactMap { item -> String? in
            switch item {
            case .action(_, let title, _, _): return title
            case .sectionHeader(let title): return title
            case .separator: return nil
            }
        }
        for removed in [
            "Chooser...",
            "Server Address...",
            "Saved Servers",
            "Mounted Volumes",
            "Mounted Volumes...",
            "Compact Mode",
            "Utilities",
            "Network Inspector...",
            "Packet Monitor...",
            "Program Linking...",
            "Helper Monitor...",
            "Customize Toolbar...",
            "Setup Assistant...",
            "Bring All to Front",
            "Check for Updates...",
            "Network Assistant",
        ] {
            #expect(!allTitles.contains(where: { $0.contains(removed) }), "Removed or empty tray menu item \"\(removed)\" should not appear in descriptors")
        }

        // Footer items after separator
        let tail = Array(items.suffix(3))
        #expect(tail == [
            .separator,
            .action(id: .openSettings, title: "Settings...", isChecked: nil, isEnabled: true),
            .action(id: .quit, title: "Quit AfterTalk", isChecked: nil, isEnabled: true),
        ])
    }

    @Test func statusBarMenuIncludesSavedServersSectionAllServicesAndUncheckedShowAfterTalk() {
        let snapshot = StatusBarMenuSnapshot(
            isMainWindowVisible: false,
            savedServers: [
                StatusBarMenuItemRef(id: "s1", title: "Quadra 800"),
                StatusBarMenuItemRef(id: "s2", title: "PowerMac G4"),
            ],
            services: Self.all.map { .init(button: $0, state: ToolbarServiceRuntimeState()) }
        )

        let items = StatusBarMenuBuilder.buildDescriptors(from: snapshot)
        let headers = items.compactMap { item -> String? in
            if case .sectionHeader(let title) = item { return title }
            return nil
        }
        #expect(headers == ["Saved Servers", "Services"])

        // Show AfterTalk is unchecked when main window is hidden
        #expect(items[0] == .action(id: .toggleMainWindow, title: "Show AfterTalk", isChecked: false, isEnabled: true))

        // Direct 1-click saved server items (flat top-level section)
        #expect(items[1] == .sectionHeader(title: "Saved Servers"))
        #expect(items[2] == .action(id: .connectSavedServer(index: 0), title: "Quadra 800", isChecked: nil, isEnabled: true))
        #expect(items[3] == .action(id: .connectSavedServer(index: 1), title: "PowerMac G4", isChecked: nil, isEnabled: true))

        // All services, in the same order
        let serviceActions = items.compactMap { item -> ToolbarServiceButton? in
            if case .action(.toggleService(let service), _, _, _) = item { return service }
            return nil
        }
        #expect(serviceActions == Self.all)
    }
}
