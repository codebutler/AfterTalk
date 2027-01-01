// OneWayTests.swift
// AfterTalkGUITests

import Foundation
import Testing

/// Reads the app's source and fails when a UI element that has one shared implementation is made
/// some other way. To cover another element, add a row to `rules` and to the table in CLAUDE.md
/// under "One way to make each UI element".
@Suite("One way to make each UI element")
struct OneWayTests {
    struct Rule: CustomTestStringConvertible, Sendable {
        let element: String
        /// Text that must not appear in the source.
        let banned: [String]
        /// Files that implement the element and so may contain the banned text.
        let allowedFiles: Set<String>
        let useInstead: String

        var testDescription: String { element }
    }

    static let rules = [
        Rule(
            element: "Tooltip",
            banned: [
                "BeginTooltip", "BeginItemTooltip", "SetTooltip(", "SetTooltipV", "SetItemTooltip",
                "enqueueTooltip", "func drawTooltip", "func drawPlatinumTooltip",
            ],
            // NativeWindowManager opens the OS window that Tooltip draws in.
            allowedFiles: ["Tooltip.swift", "NativeWindowManager.swift"],
            useInstead: "the .tooltip(_:) modifier, or Tooltip.show(_:at:) for something drawn on a Canvas"
        ),
        Rule(
            element: "Window or dialog",
            banned: ["ImGui.Begin(", "BeginPopupModal", "ImGuiWindowFlags_NoResize"],
            allowedFiles: ["Window.swift", "Popups.swift", "NativeWindowManager.swift"],
            useInstead: "Window(_:style:), or PopupModal inside a window"
        ),
        Rule(
            element: "Alert",
            banned: ["NSAlert"],
            allowedFiles: [],
            useInstead: "Alert, shown by AlertWindow or AlertModal"
        ),
        Rule(
            element: "List with columns",
            banned: ["BeginTable(", " Table("],
            allowedFiles: ["Tables.swift", "PlatinumLists.swift"],
            useInstead: "ListTable"
        ),
        Rule(
            element: "List without columns",
            banned: [" SelectableList("],
            // The Chooser and the Settings sidebar have rows of their own: big icons, sections, badges.
            allowedFiles: ["SelectableList.swift", "PlatinumLists.swift", "ChooserScreen.swift", "SettingsScreen.swift"],
            useInstead: "PlainList"
        ),
        Rule(
            element: "Buttons below a list",
            banned: ["Button(\"Add...", "Button(\"Edit..."],
            // One has its list's buttons in the dialog's own button row, the other edits a single line.
            allowedFiles: ["HostSwitcherDialog.swift", "SettingsNetBootTab.swift"],
            useInstead: "ListButtonBar"
        ),
        Rule(
            element: "Text field",
            banned: ["ImGui.InputText"],
            allowedFiles: ["InputText.swift", "CodeEditor.swift"],
            useInstead: "InputText or InputTextMultiline, with hint: for the gray text"
        ),
        Rule(
            element: "Button",
            banned: ["ImGui.Button(", "ImGui.SmallButton(", "ImGui.ArrowButton("],
            allowedFiles: ["Buttons.swift"],
            useInstead: "Button, DialogButton, PlatinumBevelButton or SegmentedControl"
        ),
        Rule(
            element: "Emoji palette",
            banned: ["EmojiNames.groups", "EmojiNames.search("],
            allowedFiles: ["EmojiPalette.swift"],
            useInstead: "EmojiButton with an EmojiInput"
        ),
        Rule(
            element: "Status dot",
            banned: ["AddCircleFilled"],
            // These draw round controls and shapes of old Mac documents.
            allowedFiles: ["HyperCardQuickLookView.swift", "ResourceViewerPreviews.swift"],
            useInstead: "StatusDot, or StatusDot.draw on a Canvas"
        ),
        Rule(
            element: "Menu",
            banned: ["BeginMainMenuBar", "BeginMenuBar", "BeginMenu(", "ImGui.MenuItem("],
            allowedFiles: ["MenuBar.swift", "Menus.swift"],
            useInstead: "AppMenuBar for the menu bar, Menu and MenuItem for a menu in a window"
        ),
        Rule(
            element: "Tabs",
            banned: ["BeginTabBar"],
            allowedFiles: ["Tabs.swift"],
            useInstead: "PlatinumTabView"
        ),
        Rule(
            element: "Packed color",
            banned: ["<< 24"],
            allowedFiles: ["Colors.swift"],
            useInstead: "IM_COL32, or UI.blendedU32 to mix two colors"
        ),
    ]

    private static let sources: [(path: String, text: String)] = {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return ["Sources/AfterTalkGUI", "Packages/SwiftImGui/Sources/SwiftImGui"].flatMap { folder in
            let base = root.appendingPathComponent(folder).path
            let paths = (try? FileManager.default.subpathsOfDirectory(atPath: base)) ?? []
            return paths.filter { $0.hasSuffix(".swift") }.compactMap { path in
                (try? String(contentsOfFile: "\(base)/\(path)", encoding: .utf8)).map { ("\(folder)/\(path)", $0) }
            }
        }
    }()

    @Test("Only the shared implementation makes it", arguments: rules)
    func onlySharedImplementation(rule: Rule) {
        #expect(Self.sources.count > 100, "The source files were not found")
        for source in Self.sources where !rule.allowedFiles.contains((source.path as NSString).lastPathComponent) {
            for text in rule.banned where source.text.contains(text) {
                Issue.record("\(source.path) contains \"\(text)\". Use \(rule.useInstead).")
            }
        }
    }
}
