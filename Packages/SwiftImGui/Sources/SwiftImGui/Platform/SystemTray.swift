// SystemTray.swift
// SwiftImGui
//
// Cross-platform menu bar (macOS NSStatusItem) / system tray (Linux SDL3 SDL_Tray) icon and menu.

import Foundation

#if os(macOS)
import AppKit
import CoreGraphics
#elseif os(Linux)
import CSDL3
#endif

// MARK: - Cross-Platform Tray Model

/// RGBA8888 icon data for a menu bar / system tray item.
public struct TrayIcon: Equatable, Sendable {
    public let rgba: [UInt8]
    public let width: Int
    public let height: Int
    /// On macOS, renders as a template image that adapts to Light/Dark menu bar appearances.
    /// Ignored on Linux.
    public let isTemplate: Bool

    public init(rgba: [UInt8], width: Int, height: Int, isTemplate: Bool = false) {
        self.rgba = rgba
        self.width = width
        self.height = height
        self.isTemplate = isTemplate
    }

    public var isValid: Bool {
        width > 0 && height > 0 && rgba.count == width * height * 4
    }
}

/// Cross-platform menu item model for a macOS menu bar item or Linux system tray menu.
public enum TrayMenuItem {
    /// A clickable menu item.
    /// - Parameters:
    ///   - title: Label displayed in the menu.
    ///   - isChecked: `nil` for a standard button item; `false`/`true` for a checkable toggle item.
    ///   - isEnabled: Whether the item can be clicked.
    ///   - action: Closure invoked on `@MainActor` when the item is activated.
    case action(
        title: String,
        isChecked: Bool? = nil,
        isEnabled: Bool = true,
        action: @MainActor () -> Void
    )

    /// A nested submenu.
    case submenu(
        title: String,
        isEnabled: Bool = true,
        items: [TrayMenuItem]
    )

    /// A horizontal separator line.
    case separator

    /// A native section header dividing logical groups of menu items.
    /// Uses `NSMenuItem.sectionHeader(title:)` on macOS 14+ and falls back to
    /// a disabled label item on Linux (`SDL_Tray`).
    case sectionHeader(title: String)

    /// Deterministic structural signature used to detect menu changes without comparing closures.
    public var structuralSignature: String {
        switch self {
        case .separator:
            return "---"
        case .sectionHeader(let title):
            return "h:\(title)"
        case .action(let title, let isChecked, let isEnabled, _):
            let checkTag: String
            switch isChecked {
            case nil: checkTag = "b"
            case false?: checkTag = "u"
            case true?: checkTag = "c"
            }
            return "a:\(checkTag):\(isEnabled ? "1" : "0"):\(title)"
        case .submenu(let title, let isEnabled, let items):
            let inner = items.map(\.structuralSignature).joined(separator: "\u{1F}")
            return "s:\(isEnabled ? "1" : "0"):\(title)[\(inner)]"
        }
    }

    /// Computes a single signature string for an array of menu items.
    public static func signature(for items: [TrayMenuItem]) -> String {
        items.map(\.structuralSignature).joined(separator: "\u{1E}")
    }
}

// MARK: - macOS Implementation (NSStatusBar / NSStatusItem)

#if os(macOS)

/// The app's icon in the menu bar or system tray, and its menu.
@MainActor
public final class SystemTray {
    private static var activeTrays: [ObjectIdentifier: WeakTrayRef] = [:]

    private struct WeakTrayRef {
        weak var tray: SystemTray?
    }

    private final class MenuDelegate: NSObject, NSMenuDelegate {
        weak var owner: SystemTray?

        func menuNeedsUpdate(_ menu: NSMenu) {
            MainActor.assumeIsolated {
                owner?.rebuildMenu(menu)
            }
        }
    }

    private final class ActionTarget: NSObject {
        private let closure: @MainActor () -> Void

        init(_ closure: @escaping @MainActor () -> Void) {
            self.closure = closure
        }

        @objc func invoke() {
            MainActor.assumeIsolated {
                closure()
            }
        }
    }

    private var statusItem: NSStatusItem?
    private let menu: NSMenu
    private let delegate = MenuDelegate()
    private let menuBuilder: @MainActor () -> [TrayMenuItem]
    private var actionTargets: [ActionTarget] = []
    private var currentIcon: TrayIcon
    private var currentTooltip: String

    /// Whether the native menu bar status item is currently active.
    public var isAvailable: Bool {
        statusItem != nil
    }

    public init(
        icon: TrayIcon,
        tooltip: String = "",
        menuBuilder: @escaping @MainActor () -> [TrayMenuItem]
    ) {
        self.currentIcon = icon
        self.currentTooltip = tooltip
        self.menuBuilder = menuBuilder
        self.menu = NSMenu()
        self.menu.autoenablesItems = false
        self.delegate.owner = self
        self.menu.delegate = self.delegate

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = Self.makeNSImage(from: icon)
            button.imagePosition = .imageOnly
            button.toolTip = tooltip.isEmpty ? nil : tooltip
        }
        item.menu = menu
        self.statusItem = item

        Self.activeTrays[ObjectIdentifier(self)] = WeakTrayRef(tray: self)
    }

    public func setIcon(_ icon: TrayIcon) {
        guard icon != currentIcon else { return }
        currentIcon = icon
        statusItem?.button?.image = Self.makeNSImage(from: icon)
    }

    public func setTooltip(_ tooltip: String) {
        guard tooltip != currentTooltip else { return }
        currentTooltip = tooltip
        statusItem?.button?.toolTip = tooltip.isEmpty ? nil : tooltip
    }

    /// Rebuilds the menu immediately if needed. On macOS, `NSMenuDelegate` also refreshes
    /// lazily whenever the user opens the status item menu.
    public func refreshMenuIfNeeded() {
        // No-op on macOS; NSMenuDelegate.menuNeedsUpdate rebuilds on open.
    }

    /// Removes the status item from the macOS menu bar.
    public func destroy() {
        Self.activeTrays.removeValue(forKey: ObjectIdentifier(self))
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
        menu.removeAllItems()
        actionTargets.removeAll()
    }

    /// Called by `Application` on each frame (no-op on macOS).
    static func tickAll() {}

    /// Called by `Application` during shutdown to cleanly remove all active status items.
    static func destroyAll() {
        let trays = activeTrays.values.compactMap(\.tray)
        activeTrays.removeAll()
        for tray in trays {
            tray.destroy()
        }
    }

    // MARK: - Private

    private func rebuildMenu(_ targetMenu: NSMenu) {
        targetMenu.removeAllItems()
        actionTargets.removeAll()
        let items = menuBuilder()
        populate(targetMenu, with: items)
    }

    private func populate(_ nsMenu: NSMenu, with items: [TrayMenuItem]) {
        for element in items {
            switch element {
            case .separator:
                nsMenu.addItem(.separator())

            case .sectionHeader(let title):
                if !nsMenu.items.isEmpty && nsMenu.items.last?.isSeparatorItem == false {
                    nsMenu.addItem(.separator())
                }
                nsMenu.addItem(.sectionHeader(title: title))

            case .action(let title, let isChecked, let isEnabled, let action):
                let target = ActionTarget(action)
                actionTargets.append(target)
                let item = NSMenuItem(
                    title: title,
                    action: isEnabled ? #selector(ActionTarget.invoke) : nil,
                    keyEquivalent: ""
                )
                item.target = isEnabled ? target : nil
                item.isEnabled = isEnabled
                if let isChecked {
                    item.state = isChecked ? .on : .off
                }
                nsMenu.addItem(item)

            case .submenu(let title, let isEnabled, let children):
                let sub = NSMenu(title: title)
                sub.autoenablesItems = false
                populate(sub, with: children)
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.isEnabled = isEnabled
                item.submenu = sub
                nsMenu.addItem(item)
            }
        }
    }

    private static func makeNSImage(from icon: TrayIcon) -> NSImage? {
        guard icon.isValid else { return nil }
        let data = Data(icon.rgba)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.union(
            CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        )
        guard let cgImage = CGImage(
            width: icon.width,
            height: icon.height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: icon.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else {
            return nil
        }
        // Standard macOS menu bar icon point size is 18x18 pt (36x36 px @2x).
        let image = NSImage(cgImage: cgImage, size: NSSize(width: 18, height: 18))
        image.isTemplate = icon.isTemplate
        return image
    }
}

#elseif os(Linux)

// MARK: - Linux Implementation (SDL3 SDL_Tray)

/// Tells the C callback of a menu item which item it is.
private final class SDL3TrayCallbackBox: @unchecked Sendable {
    let id: UInt64
    weak var owner: SystemTray?

    init(id: UInt64, owner: SystemTray) {
        self.id = id
        self.owner = owner
    }
}

private func sdl3TrayEntryTrampoline(
    _ userdata: UnsafeMutableRawPointer?,
    _ entry: OpaquePointer?
) {
    guard let userdata else { return }
    let box = Unmanaged<SDL3TrayCallbackBox>.fromOpaque(userdata).takeUnretainedValue()
    box.owner?.enqueueCallback(id: box.id)
}

/// The app's icon in the menu bar or system tray, and its menu.
@MainActor
public final class SystemTray {
    private static var activeTrays: [ObjectIdentifier: WeakTrayRef] = [:]

    private struct WeakTrayRef {
        weak var tray: SystemTray?
    }

    private var tray: OpaquePointer?
    private var rootMenu: OpaquePointer?
    private let menuBuilder: @MainActor () -> [TrayMenuItem]

    private var currentIcon: TrayIcon
    private var currentTooltip: String
    private var lastSignature: String = ""
    private var lastRefreshTick: UInt64 = 0

    // Callback storage (main-actor owned for lookup; pending queue is lock-protected for SDL/GTK callbacks)
    private var nextCallbackID: UInt64 = 1
    private var callbacksByID: [UInt64: @MainActor () -> Void] = [:]
    private var callbackBoxes: [SDL3TrayCallbackBox] = []
    private let pendingLock = NSLock()
    private nonisolated(unsafe) var pendingCallbackIDs: [UInt64] = []

    /// Whether the native Linux system tray item was created successfully.
    public var isAvailable: Bool {
        tray != nil
    }

    public init(
        icon: TrayIcon,
        tooltip: String = "",
        menuBuilder: @escaping @MainActor () -> [TrayMenuItem]
    ) {
        self.currentIcon = icon
        self.currentTooltip = tooltip
        self.menuBuilder = menuBuilder

        let surface = Self.makeSurface(from: icon)
        defer {
            if let surface {
                SDL_DestroySurface(surface)
            }
        }

        let createdTray: OpaquePointer? = tooltip.withCString { cTip in
            SDL_CreateTray(surface, tooltip.isEmpty ? nil : cTip)
        }

        if let createdTray {
            self.tray = createdTray
            self.rootMenu = SDL_CreateTrayMenu(createdTray)
            Self.activeTrays[ObjectIdentifier(self)] = WeakTrayRef(tray: self)
            refreshMenuIfNeeded()
        }
    }

    public func setIcon(_ icon: TrayIcon) {
        guard icon != currentIcon else { return }
        currentIcon = icon
        guard let tray else { return }
        let surface = Self.makeSurface(from: icon)
        SDL_SetTrayIcon(tray, surface)
        if let surface {
            SDL_DestroySurface(surface)
        }
    }

    public func setTooltip(_ tooltip: String) {
        guard tooltip != currentTooltip else { return }
        currentTooltip = tooltip
        guard let tray else { return }
        tooltip.withCString { cTip in
            SDL_SetTrayTooltip(tray, tooltip.isEmpty ? nil : cTip)
        }
    }

    /// Rebuilds the SDL3 tray menu if its structure or item states changed.
    public func refreshMenuIfNeeded() {
        guard let rootMenu else { return }
        let items = menuBuilder()
        let sig = TrayMenuItem.signature(for: items)
        guard sig != lastSignature else { return }
        lastSignature = sig
        rebuildSDLMenu(rootMenu, with: items)
    }

    /// Destroys the SDL3 tray icon and releases resources.
    public func destroy() {
        Self.activeTrays.removeValue(forKey: ObjectIdentifier(self))
        if let tray {
            SDL_DestroyTray(tray)
            self.tray = nil
            self.rootMenu = nil
        }
        callbacksByID.removeAll()
        callbackBoxes.removeAll()
        pendingLock.lock()
        pendingCallbackIDs.removeAll()
        pendingLock.unlock()
    }

    nonisolated fileprivate func enqueueCallback(id: UInt64) {
        pendingLock.lock()
        pendingCallbackIDs.append(id)
        pendingLock.unlock()
    }

    /// Drains pending tray callbacks and refreshes tray menus at ~4 Hz on the main loop.
    static func tickAll() {
        let now = SDL_GetTicks()
        for ref in activeTrays.values {
            guard let tray = ref.tray else { continue }
            tray.drainPendingCallbacks()
            if now &- tray.lastRefreshTick >= 250 {
                tray.lastRefreshTick = now
                tray.refreshMenuIfNeeded()
            }
        }
    }

    /// Destroys all active trays cleanly before `SDL_Quit()`.
    static func destroyAll() {
        let trays = activeTrays.values.compactMap(\.tray)
        activeTrays.removeAll()
        for tray in trays {
            tray.destroy()
        }
    }

    // MARK: - Private

    private func drainPendingCallbacks() {
        pendingLock.lock()
        let ids = pendingCallbackIDs
        pendingCallbackIDs.removeAll(keepingCapacity: true)
        pendingLock.unlock()

        guard !ids.isEmpty else { return }
        for id in ids {
            callbacksByID[id]?()
        }
        // GTK has toggled the check mark of the clicked item itself, also when the service did not start.
        lastSignature = ""
        // Immediately reflect any state change caused by the clicked item.
        refreshMenuIfNeeded()
    }

    private func rebuildSDLMenu(_ menu: OpaquePointer, with items: [TrayMenuItem]) {
        clearEntries(in: menu)
        callbacksByID.removeAll(keepingCapacity: true)
        callbackBoxes.removeAll(keepingCapacity: true)
        populateSDLMenu(menu, with: items)
    }

    private func clearEntries(in menu: OpaquePointer) {
        var count: Int32 = 0
        guard let entriesPtr = SDL_GetTrayEntries(menu, &count), count > 0 else { return }
        let entries = Array(UnsafeBufferPointer(start: entriesPtr, count: Int(count)))
        for entry in entries {
            if let entry {
                SDL_RemoveTrayEntry(entry)
            }
        }
    }

    private func populateSDLMenu(_ menu: OpaquePointer, with items: [TrayMenuItem]) {
        var addedAny = false
        var lastWasSeparator = false
        for element in items {
            switch element {
            case .separator:
                _ = SDL_InsertTrayEntryAt(menu, -1, nil, 0)
                addedAny = true
                lastWasSeparator = true

            case .sectionHeader(let title):
                if addedAny && !lastWasSeparator {
                    _ = SDL_InsertTrayEntryAt(menu, -1, nil, 0)
                }
                let flags = CSDL3_TRAYENTRY_BUTTON() | CSDL3_TRAYENTRY_DISABLED()
                _ = title.withCString { cTitle in
                    SDL_InsertTrayEntryAt(menu, -1, cTitle, flags)
                }
                addedAny = true
                lastWasSeparator = false

            case .action(let title, let isChecked, let isEnabled, let action):
                var flags: SDL_TrayEntryFlags
                if let isChecked {
                    flags = CSDL3_TRAYENTRY_CHECKBOX()
                    if isChecked {
                        flags |= CSDL3_TRAYENTRY_CHECKED()
                    }
                } else {
                    flags = CSDL3_TRAYENTRY_BUTTON()
                }
                if !isEnabled {
                    flags |= CSDL3_TRAYENTRY_DISABLED()
                }
                let entry = title.withCString { cTitle in
                    SDL_InsertTrayEntryAt(menu, -1, cTitle, flags)
                }
                if let entry, isEnabled {
                    let id = nextCallbackID
                    nextCallbackID &+= 1
                    callbacksByID[id] = action
                    let box = SDL3TrayCallbackBox(id: id, owner: self)
                    callbackBoxes.append(box)
                    SDL_SetTrayEntryCallback(
                        entry,
                        sdl3TrayEntryTrampoline,
                        Unmanaged.passUnretained(box).toOpaque()
                    )
                }
                addedAny = true
                lastWasSeparator = false

            case .submenu(let title, let isEnabled, let children):
                var flags = CSDL3_TRAYENTRY_SUBMENU()
                if !isEnabled {
                    flags |= CSDL3_TRAYENTRY_DISABLED()
                }
                let entry = title.withCString { cTitle in
                    SDL_InsertTrayEntryAt(menu, -1, cTitle, flags)
                }
                if let entry, let submenu = SDL_CreateTraySubmenu(entry) {
                    populateSDLMenu(submenu, with: children)
                }
                addedAny = true
                lastWasSeparator = false
            }
        }
    }

    private static func makeSurface(from icon: TrayIcon) -> UnsafeMutablePointer<SDL_Surface>? {
        guard icon.isValid else { return nil }
        return icon.rgba.withUnsafeBytes { buf -> UnsafeMutablePointer<SDL_Surface>? in
            guard let base = buf.baseAddress else { return nil }
            return CSDL3_CreateSurfaceFromRGBA32(base, Int32(icon.width), Int32(icon.height))
        }
    }
}

#elseif os(WASI)

/// Browser/WebAssembly `SystemTray` backend bridged into the browser taskbar's
/// persistent AfterTalk system tray icon via `wasi_tray_get_menu_json` and
/// `wasi_tray_invoke_item`.
@MainActor
public final class SystemTray {
    private static var activeTrays: [ObjectIdentifier: WeakTrayRef] = [:]
    private static var lastSnapshotActions: [Int32: @MainActor () -> Void] = [:]

    private struct WeakTrayRef {
        weak var tray: SystemTray?
    }

    public private(set) var icon: TrayIcon
    public private(set) var tooltip: String
    private let menuBuilder: @MainActor () -> [TrayMenuItem]
    private var isDestroyed = false

    public init(
        icon: TrayIcon,
        tooltip: String = "",
        menuBuilder: @escaping @MainActor () -> [TrayMenuItem]
    ) {
        self.icon = icon
        self.tooltip = tooltip
        self.menuBuilder = menuBuilder
        Self.activeTrays[ObjectIdentifier(self)] = WeakTrayRef(tray: self)
    }

    public func setIcon(_ icon: TrayIcon) {
        guard !isDestroyed else { return }
        self.icon = icon
    }

    public func setTooltip(_ tooltip: String) {
        guard !isDestroyed else { return }
        self.tooltip = tooltip
    }

    public func refreshMenuIfNeeded() {}

    public func destroy() {
        guard !isDestroyed else { return }
        isDestroyed = true
        Self.activeTrays.removeValue(forKey: ObjectIdentifier(self))
    }

    public static func tickAll() {}

    public static func destroyAll() {
        let trays = activeTrays.values.compactMap(\.tray)
        for tray in trays {
            tray.destroy()
        }
        activeTrays.removeAll()
        lastSnapshotActions.removeAll()
    }

    /// Evaluates the active `SystemTray`'s `menuBuilder()` on `@MainActor`, binds every
    /// enabled action item's closure to a sequential integer ID (`1...N`), and serializes
    /// the live menu tree as JSON for the browser taskbar popup menu.
    public static func snapshotActiveMenuJSON() -> String {
        activeTrays = activeTrays.filter { $0.value.tray != nil }
        guard let tray = activeTrays.values.compactMap(\.tray).first else {
            lastSnapshotActions.removeAll()
            return "{\"tooltip\":\"AfterTalk\",\"items\":[]}"
        }
        var nextID: Int32 = 1
        var actions: [Int32: @MainActor () -> Void] = [:]
        let items = tray.menuBuilder()
        let encoded = encodeItems(items, nextID: &nextID, actions: &actions)
        lastSnapshotActions = actions
        return "{\"tooltip\":\(jsonString(tray.tooltip)),\"items\":[\(encoded.joined(separator: ","))]}"
    }

    /// Invokes a previously snapshotted clickable menu item by its integer `id` on `@MainActor`.
    @discardableResult
    public static func invokeAction(id: Int32) -> Bool {
        guard let action = lastSnapshotActions[id] else { return false }
        action()
        return true
    }

    private static func encodeItems(
        _ items: [TrayMenuItem],
        nextID: inout Int32,
        actions: inout [Int32: @MainActor () -> Void]
    ) -> [String] {
        var out: [String] = []
        out.reserveCapacity(items.count)
        for item in items {
            switch item {
            case .separator:
                out.append("{\"kind\":\"separator\",\"isSeparator\":true}")
            case .sectionHeader(let title):
                out.append(
                    "{\"kind\":\"sectionHeader\",\"title\":\(jsonString(title))," +
                    "\"isSeparator\":false,\"isEnabled\":false}"
                )
            case .action(let title, let isChecked, let isEnabled, let action):
                let id: Int32
                if isEnabled {
                    id = nextID
                    nextID &+= 1
                    actions[id] = action
                } else {
                    id = 0
                }
                let checkedJSON: String
                switch isChecked {
                case nil: checkedJSON = "null"
                case false?: checkedJSON = "false"
                case true?: checkedJSON = "true"
                }
                out.append(
                    "{\"kind\":\"action\",\"id\":\(id),\"title\":\(jsonString(title))," +
                    "\"isSeparator\":false,\"isEnabled\":\(isEnabled ? "true" : "false")," +
                    "\"isChecked\":\(checkedJSON)}"
                )
            case .submenu(let title, let isEnabled, let children):
                let childJSON = encodeItems(children, nextID: &nextID, actions: &actions)
                out.append(
                    "{\"kind\":\"submenu\",\"title\":\(jsonString(title))," +
                    "\"isSeparator\":false,\"isEnabled\":\(isEnabled ? "true" : "false")," +
                    "\"submenu\":[\(childJSON.joined(separator: ","))]}"
                )
            }
        }
        return out
    }

    private static func jsonString(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x08: out += "\\b"
            case 0x0C: out += "\\f"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x00..<0x20:
                let hex = String(scalar.value, radix: 16)
                out += "\\u" + String(repeating: "0", count: max(0, 4 - hex.count)) + hex
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
        return out
    }
}

#else

/// The app's icon in the menu bar or system tray, and its menu.
@MainActor
public final class SystemTray {
    public init(icon: TrayIcon? = nil, tooltip: String = "", menuBuilder: @escaping @MainActor () -> [TrayMenuItem]) {}
    public func setIcon(_ icon: TrayIcon) {}
    public func setTooltip(_ tooltip: String) {}
    public func refreshMenuIfNeeded() {}
    public func destroy() {}
    public static func tickAll() {}
    public static func destroyAll() {}
}

#endif
