import AfterTalkChat
import AfterTalkClient
import AFPProtocol
import SwiftImGui
import Testing
@testable import AfterTalkGUI

@MainActor
@Suite("The app's menus")
struct AppMenuBarTests {
    private let app = AppState(isInteractiveMockMode: true)

    private func items(in elements: [any MenuBarElement], path: String = "") -> [(path: String, item: MenuBarItem)] {
        elements.flatMap { element -> [(path: String, item: MenuBarItem)] in
            switch element {
            case let menu as MenuBarMenu: items(in: menu.children, path: path + menu.title + " > ")
            case let item as MenuBarItem: [(path + item.title, item)]
            case let dynamic as MenuBarDynamic: items(in: dynamic.content(), path: path)
            default: []
            }
        }
    }

    private func item(_ path: String) throws -> MenuBarItem {
        try #require(items(in: AppMenuBar.menus(for: app)).first { $0.path == path }?.item)
    }

    @Test("No command or shortcut is there twice")
    func unique() {
        let all = items(in: [AppMenuBar.applicationMenu(for: app)] + AppMenuBar.menus(for: app))
        #expect(Set(all.map(\.path)).count == all.count)
        let shortcuts = all.compactMap(\.item.shortcut?.label)
        #expect(Set(shortcuts).count == shortcuts.count - 1)
        // Get Info and Italic have the same one, and only one of them can be used at a time.
        #expect(shortcuts.filter { $0.hasSuffix("+I") }.count == 2)
    }

    @Test("The Style menu changes the message of the window in front, and Get Info lets go of its key")
    func style() throws {
        #expect(try !item("Style > Bold").isEnabled())
        let window = ChatWindow(title: "Room", place: .own)
        window.phase = .joined
        app._focusedWindow = .chatRoom(window)
        defer { app._focusedWindow = nil }
        #expect(try item("Style > Plain Text").isChecked())
        try #require(MenuBarItem.enabled(for: "i", in: AppMenuBar.menus(for: app))).action()
        try item("Style > Color > Green").action()
        #expect(try item("Style > Italic").isChecked() && !item("File > Get Info").isEnabled())
        #expect(window.styleInput.current == ChatStyle.italic.with(.green))
        try item("Style > Color > Default").action()
        try item("Style > Italic").action()
        #expect(window.styleInput.current == .plain)
    }

    @Test("Rooms with GlobalTalk Chat's protocol take no styles")
    func plainRooms() {
        let window = ChatWindow(title: "Room", place: .network(DiscoveredServer(
            object: "Room", type: "", zone: "*", network: 1, node: 2, socket: 3, interface: "en0"
        )))
        window.phase = .joined
        #expect(window.canSend == false && !window.canStyle)
    }

    @Test("The key of a menu item finds it, also in a submenu, while it can be used")
    func shortcuts() throws {
        var isOn = false
        var ran: [String] = []
        let menus: [any MenuBarElement] = [
            MenuBarMenu("File") {
                MenuBarMenu("More") {
                    MenuBarItem("Close", shortcut: "w", isEnabled: { isOn }) { ran.append("Close") }
                }
                MenuBarItem("Up", shortcut: .upArrow) { ran.append("Up") }
            },
        ]
        #expect(MenuBarItem.enabled(for: "w", in: menus)?.title == nil)
        isOn = true
        try #require(MenuBarItem.enabled(for: "w", in: menus)).action()
        try #require(MenuBarItem.enabled(for: .upArrow, in: menus)).action()
        #expect(MenuBarItem.enabled(for: "k", in: menus)?.title == nil)
        #expect(ran == ["Close", "Up"])

        let chooser = MenuBarItem.enabled(for: "k", in: AppMenuBar.menus(for: app))
        #expect(chooser?.title == "Connect to Server...")
    }

    @Test("Shortcuts are named after the keys of the computer")
    func shortcutText() {
        #expect(ShortcutText.shown("Cmd+K", usesControl: true) == "Ctrl+K")
        #expect(ShortcutText.shown("Cmd+Delete", usesControl: true) == "Ctrl+Backspace")
        #expect(ShortcutText.shown("Cmd+K", usesControl: false) == "Cmd+K")
    }

    @Test("Commands that change files are off for a read-only volume", arguments: [false, true])
    func readOnly(isReadOnly: Bool) throws {
        let session = BrowserSession(
            client: AFPClient(host: "127.0.0.1", port: 1), volumeID: 1, volumeName: "V", serverName: "S",
            ownsVolume: false, isReadOnly: isReadOnly
        )
        app.browserSessions = [session]
        #expect(try !item("File > New Folder...").isEnabled())
        app._focusedWindow = .browser(session)
        for path in ["File > New Folder...", "File > Upload...", "File > Unpack Local Archive Here..."] {
            #expect(try item(path).isEnabled() == !isReadOnly, "\(path)")
        }
        #expect(try item("View > Refresh").isEnabled())
        #expect(try !item("File > Duplicate").isEnabled())
    }

    @Test("The Window menu lists the open windows and checks the focused one")
    func windowMenu() throws {
        app.openActivityWindow(of: app.timeServerService)
        app.showLaserWriterUtility = true
        app._focusedWindow = .activity(app.timeServerService.activityWindow)
        #expect(try item("Window > Time Activity").isChecked())
        #expect(try !item("Window > LaserWriter Utility").isChecked())
        for id: UInt32 in [1, 2] {
            app.openGetInfo(
                item: AFPFileInfo(nodeID: id, parentDirectoryID: 2, isDirectory: false, name: "Read Me"),
                session: BrowserSession(
                    client: AFPClient(host: "127.0.0.1", port: 1), volumeID: 1, volumeName: "V", serverName: "S",
                    ownsVolume: false
                )
            )
        }
        let sameTitle = items(in: AppMenuBar.menus(for: app)).filter { $0.path == "Window > Read Me Info" }
        #expect(sameTitle.count == 2 && sameTitle[0].item.id != sameTitle[1].item.id)
        app._focusedWindow = .activity(app.timeServerService.activityWindow)
        app.closeCurrentWindow()
        #expect(!app.openWindows.contains { $0.title == "Time Activity" })
    }
}
