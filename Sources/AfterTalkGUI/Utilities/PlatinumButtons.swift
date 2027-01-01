// PlatinumButtons.swift
// AfterTalkGUI
//
// The one way to make the small button of banners and Quick Look, and the row of buttons below a list.

import SwiftImGui
import CImGui

/// The small push button of banners and the Quick Look title bar.
@MainActor
struct CompactButton: Screen {
    static let height: Float = 20
    /// Space between two compact buttons.
    static let spacing: Float = 6

    let title: String
    /// Tells apart buttons with the same title, or one whose title changes.
    let id: String
    var tooltip: String? = nil
    let action: () -> Void

    static var font: UnsafeMutablePointer<ImFont>? {
        AppFonts.geneva ?? AppFonts.charcoalSmall
    }

    static func width(_ title: String) -> Float {
        max(58, (UI.calcTextSize(title, font: font).x + 16).rounded(.up))
    }

    /// Width of a row of compact buttons with `spacing` between them.
    static func rowWidth(_ titles: [String]) -> Float {
        titles.reduce(0) { $0 + width($1) } + spacing * Float(max(0, titles.count - 1))
    }

    @UIBuilder var body: Void {
        let button = Button("\(title)###\(id)", size: ImVec2(Self.width(title), Self.height), action: action)
        WithFont(Self.font) {
            if let tooltip {
                button.tooltip(tooltip)
            } else {
                button
            }
        }
    }
}

/// The buttons that change a list, below the list: always Add, Edit, Remove, from the left. Leave out
/// the ones a list doesn't have. Buttons that do something else go in `others`, on the right.
@MainActor
struct ListButtonBar: Screen {
    struct Item {
        var title: String
        var isEnabled: Bool
        var tooltip: String?
        var action: () -> Void

        /// - Parameter title: Only for a list where the usual word is wrong, such as "Revoke".
        init(_ title: String = "", enabled: Bool = true, tooltip: String? = nil, action: @escaping () -> Void = {}) {
            self.title = title
            self.isEnabled = enabled
            self.tooltip = tooltip
            self.action = action
        }
    }

    private static let spacing: Float = 8

    let id: String
    /// Width of the list, for `others`.
    let width: Float
    var add: Item? = nil
    var edit: Item? = nil
    var remove: Item? = nil
    var others: [Item] = []
    private var addMenu: (() -> Void)?

    init(
        id: String, width: Float = 0, add: Item? = nil, edit: Item? = nil, remove: Item? = nil, others: [Item] = []
    ) {
        self.id = id
        self.width = width
        self.add = add
        self.edit = edit
        self.remove = remove
        self.others = others
    }

    /// Makes the Add button open a menu, for a list that holds several kinds of things.
    func addMenu(@UIBuilder _ content: @escaping () -> Void) -> ListButtonBar {
        var copy = self
        let menuID = menuID
        copy.addMenu = content
        copy.add?.action = { OpenPopup.now(menuID) }
        return copy
    }

    @UIBuilder var body: Void {
        let changes = [(add, "Add..."), (edit, "Edit..."), (remove, "Remove")].compactMap { item, title -> Item? in
            guard var item else { return nil }
            if item.title.isEmpty { item.title = title }
            return item
        }
        let startX = UI.cursorPos.x
        ForEachIndex(changes.indices) { i in
            if i > 0 { SameLine(spacing: Self.spacing) }
            button(changes[i])
            // In the loop, because its ID is part of the menu's, and the button opens the menu from here.
            if i == 0, add != nil, let addMenu {
                Popup(menuID) { addMenu() }
            }
        }
        if !others.isEmpty {
            let othersWidth = Self.width(of: others)
            if !changes.isEmpty { SameLine(spacing: Self.spacing) }
            SetCursorPosX(max(UI.cursorPos.x, startX + width - othersWidth))
            ForEachIndex(others.indices) { i in
                if i > 0 { SameLine(spacing: Self.spacing) }
                button(others[i])
            }
        }
    }

    private var menuID: String { "##\(id)_add_menu" }

    /// Width of a row of `items`.
    static func width(of items: [Item]) -> Float {
        items.reduce(0) { $0 + buttonWidth($1.title) } + spacing * Float(max(0, items.count - 1))
    }

    private static func buttonWidth(_ title: String) -> Float {
        max(76, (UI.calcTextSize(title).x + 24).rounded(.up))
    }

    @UIBuilder private func button(_ item: Item) -> Void {
        BeginDisabled(!item.isEnabled) {
            let button = Button("\(item.title)##\(id)_\(item.title)", size: ImVec2(Self.buttonWidth(item.title), 0)) {
                item.action()
            }
            if let tooltip = item.tooltip {
                button.tooltip(tooltip, allowWhenDisabled: true)
            } else {
                button
            }
        }
    }
}
