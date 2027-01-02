// ANALinuxCaptureParser.swift
// AppleNetworkAssistant
//
// Reads what Linux programs print about screens and windows.

public import Foundation
import Utilities

// MARK: - Pure-Swift Linux Wayland & X11 Source-Enumeration Parsers

/// Reads what Linux tools print about screens and windows.
///
/// The tools are `swaymsg -t get_outputs` and `get_tree`, `hyprctl monitors -j` and `clients -j`,
/// `wlr-randr`, `xrandr --query`, and `wmctrl -lGx` or `-lG`.
///
/// Kept platform-independent (outside `#if os(Linux)`) so every parser is exercised by cross-platform
/// unit tests on macOS, Linux, and WASI without spawning external tools, using `JSONDecoder` and
/// structured tokenization (no regex chains).
public enum ANALinuxCaptureParser {

    // MARK: Sway (`swaymsg -t get_outputs` / `swaymsg -t get_tree`)

    private struct SwayRect: Decodable {
        let x: Int
        let y: Int
        let width: Int
        let height: Int
    }

    private struct SwayOutput: Decodable {
        let name: String
        let make: String?
        let model: String?
        let active: Bool?
        let primary: Bool?
        let rect: SwayRect?
    }

    private struct SwayWindowProps: Decodable {
        let `class`: String?
        let instance: String?
        let title: String?
    }

    private struct SwayNode: Decodable {
        let id: Int?
        let name: String?
        let type: String?
        let visible: Bool?
        let pid: Int?
        let app_id: String?
        let rect: SwayRect?
        let window_properties: SwayWindowProps?
        let nodes: [SwayNode]?
        let floating_nodes: [SwayNode]?
    }

    /// Parse `swaymsg -t get_outputs` JSON into `ANAHostDisplay` records.
    public static func parseSwayOutputs(_ jsonData: Data) -> [ANAHostDisplay] {
        guard let outputs = try? JSONDecoder().decode([SwayOutput].self, from: jsonData) else {
            return []
        }
        let activeOutputs = outputs.filter { $0.active ?? true }
        guard !activeOutputs.isEmpty else { return [] }

        // Sort primary output first, then left-to-right, top-to-bottom.
        let sorted = activeOutputs.sorted { a, b in
            let ap = a.primary ?? false
            let bp = b.primary ?? false
            if ap != bp { return ap }
            let ax = a.rect?.x ?? 0
            let bx = b.rect?.x ?? 0
            if ax != bx { return ax < bx }
            return (a.rect?.y ?? 0) < (b.rect?.y ?? 0)
        }

        return sorted.enumerated().map { offset, out in
            let w = out.rect?.width ?? 0
            let h = out.rect?.height ?? 0
            let modelText = [out.make, out.model]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && $0 != "Unknown" }
                .joined(separator: " ")
            let baseName = modelText.isEmpty ? out.name : "\(out.name) — \(modelText)"
            let label = (w > 0 && h > 0) ? "\(baseName) (\(w)×\(h))" : baseName
            return ANAHostDisplay(
                index: offset + 1,
                name: label,
                width: w,
                height: h,
                nativeID: out.name,
                x: out.rect?.x ?? 0,
                y: out.rect?.y ?? 0,
                isPrimary: (out.primary ?? false) || offset == 0
            )
        }
    }

    /// Parse `swaymsg -t get_tree` JSON recursively into visible application `ANAHostWindow` records.
    public static func parseSwayTreeWindows(
        _ jsonData: Data,
        displays: [ANAHostDisplay] = []
    ) -> [ANAHostWindow] {
        guard let root = try? JSONDecoder().decode(SwayNode.self, from: jsonData) else {
            return []
        }
        var results: [ANAHostWindow] = []
        collectSwayWindows(from: root, displays: displays, into: &results)
        return results
    }

    private static func collectSwayWindows(
        from node: SwayNode,
        displays: [ANAHostDisplay],
        into results: inout [ANAHostWindow]
    ) {
        let children = (node.nodes ?? []) + (node.floating_nodes ?? [])
        let isLeafContainer = (node.type == "con" || node.type == "floating_con") && children.isEmpty
        if isLeafContainer {
            let rect = node.rect
            let w = rect?.width ?? 0
            let h = rect?.height ?? 0
            let isVisible = node.visible ?? true
            let rawApp = (node.app_id ?? node.window_properties?.class ?? node.window_properties?.instance ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let rawTitle = (node.name ?? node.window_properties?.title ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let hasIdentity = (node.pid ?? 0) > 0 || !rawApp.isEmpty || !rawTitle.isEmpty
            if isVisible && hasIdentity && w >= 40 && h >= 40 {
                let x = rect?.x ?? 0
                let y = rect?.y ?? 0
                let nodeID = node.id ?? (results.count + 1)
                let winID = UInt32(clamping: max(0, nodeID))
                results.append(ANAHostWindow(
                    id: String(nodeID),
                    windowID: winID,
                    title: rawTitle,
                    appName: rawApp,
                    x: x,
                    y: y,
                    width: w,
                    height: h,
                    displayIndex: findContainingDisplayIndex(x: x, y: y, width: w, height: h, displays: displays)
                ))
            }
        }
        for child in children {
            collectSwayWindows(from: child, displays: displays, into: &results)
        }
    }

    // MARK: Hyprland (`hyprctl monitors -j` / `hyprctl clients -j`)

    private struct HyprMonitor: Decodable {
        let id: Int?
        let name: String
        let description: String?
        let width: Int
        let height: Int
        let x: Int
        let y: Int
        let focused: Bool?
        let disabled: Bool?
        let scale: Double?
        let activeWorkspace: HyprWorkspace?
        let specialWorkspace: HyprWorkspace?
    }

    private struct HyprWorkspace: Decodable {
        let id: Int
    }

    /// A number since Hyprland 0.42, and `true` or `false` before.
    private struct HyprFullscreen: Decodable {
        let isOn: Bool

        init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            isOn = if let flag = try? value.decode(Bool.self) { flag } else { try value.decode(Int.self) != 0 }
        }
    }

    private struct HyprClient: Decodable {
        let address: String
        let mapped: Bool?
        let hidden: Bool?
        let at: [Int]?
        let size: [Int]?
        let `class`: String?
        let initialClass: String?
        let title: String?
        let monitor: Int?
        let floating: Bool?
        let pinned: Bool?
        let fullscreen: HyprFullscreen?
        let workspace: HyprWorkspace?
    }

    /// Parse `hyprctl monitors -j` JSON into `ANAHostDisplay` records.
    public static func parseHyprlandMonitors(_ jsonData: Data) -> [ANAHostDisplay] {
        guard let monitors = try? JSONDecoder().decode([HyprMonitor].self, from: jsonData) else {
            return []
        }
        let active = monitors.filter { !($0.disabled ?? false) }
        guard !active.isEmpty else { return [] }

        let sorted = active.sorted { a, b in
            let af = a.focused ?? false
            let bf = b.focused ?? false
            if af != bf { return af }
            if a.x != b.x { return a.x < b.x }
            return a.y < b.y
        }

        return sorted.enumerated().map { offset, mon in
            let desc = mon.description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let base = desc.isEmpty ? mon.name : "\(mon.name) — \(desc)"
            let label = (mon.width > 0 && mon.height > 0) ? "\(base) (\(mon.width)×\(mon.height))" : base
            return ANAHostDisplay(
                index: offset + 1,
                name: label,
                width: mon.width,
                height: mon.height,
                nativeID: mon.name,
                x: mon.x,
                y: mon.y,
                isPrimary: (mon.focused ?? false) || offset == 0,
                scale: mon.scale ?? 1
            )
        }
    }

    /// Parse `hyprctl clients -j` JSON into visible `ANAHostWindow` records.
    public static func parseHyprlandClients(
        _ jsonData: Data,
        displays: [ANAHostDisplay] = []
    ) -> [ANAHostWindow] {
        guard let clients = try? JSONDecoder().decode([HyprClient].self, from: jsonData) else {
            return []
        }
        var out: [ANAHostWindow] = []
        for client in clients {
            if client.mapped == false || client.hidden == true { continue }
            guard let at = client.at, at.count >= 2,
                  let size = client.size, size.count >= 2 else { continue }
            let x = at[0], y = at[1], w = size[0], h = size[1]
            guard w >= 40 && h >= 40 else { continue }
            let app = (client.class ?? client.initialClass ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (client.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !app.isEmpty || !title.isEmpty else { continue }
            out.append(ANAHostWindow(
                id: client.address,
                windowID: 0,
                title: title,
                appName: app,
                x: x,
                y: y,
                width: w,
                height: h,
                displayIndex: findContainingDisplayIndex(x: x, y: y, width: w, height: h, displays: displays)
            ))
        }
        return out
    }

    // MARK: `wlr-randr` (Generic wlroots Wayland Compositors)

    /// Parse `wlr-randr` plain-text output into `ANAHostDisplay` records.
    public static func parseWlrRandr(_ text: String) -> [ANAHostDisplay] {
        struct PendingOutput {
            var name: String
            var description: String = ""
            var enabled: Bool = true
            var width: Int = 0
            var height: Int = 0
            var x: Int = 0
            var y: Int = 0
            var scale: Double = 1
        }

        var entries: [PendingOutput] = []
        var current: PendingOutput?

        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard !line.isEmpty else { continue }
            let isIndented = line.first == " " || line.first == "\t"
            if !isIndented {
                if let prev = current { entries.append(prev) }
                // Format: `<output-name> "<description>"` or `<output-name>`
                let parts = line.split(separator: " ", maxSplits: 1)
                let outName = String(parts[0])
                var desc = ""
                if parts.count > 1 {
                    desc = String(parts[1])
                        .trimmingCharacters(in: .whitespaces)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                }
                current = PendingOutput(name: outName, description: desc)
            } else if var cur = current {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("Enabled:") {
                    let val = trimmed.dropFirst("Enabled:".count).trimmingCharacters(in: .whitespaces).lowercased()
                    cur.enabled = (val == "yes" || val == "true")
                } else if trimmed.hasPrefix("Scale:") {
                    cur.scale = Double(trimmed.dropFirst("Scale:".count).trimmingCharacters(in: .whitespaces)) ?? 1
                } else if trimmed.hasPrefix("Position:") {
                    let val = trimmed.dropFirst("Position:".count).trimmingCharacters(in: .whitespaces)
                    let coords = val.split(separator: ",")
                    if coords.count == 2, let px = Int(coords[0].trimmingCharacters(in: .whitespaces)),
                       let py = Int(coords[1].trimmingCharacters(in: .whitespaces)) {
                        cur.x = px
                        cur.y = py
                    }
                } else if trimmed.contains("current") {
                    // Example: `1920x1080 px, 60.000000 Hz (preferred, current)`
                    if let firstToken = trimmed.split(separator: " ").first,
                       let (w, h) = parseDimensionsToken(String(firstToken)) {
                        cur.width = w
                        cur.height = h
                    }
                }
                current = cur
            }
        }
        if let last = current { entries.append(last) }

        let active = entries.filter { $0.enabled }
        return active.enumerated().map { offset, item in
            let base = item.description.isEmpty ? item.name : "\(item.name) — \(item.description)"
            let label = (item.width > 0 && item.height > 0) ? "\(base) (\(item.width)×\(item.height))" : base
            return ANAHostDisplay(
                index: offset + 1,
                name: label,
                width: item.width,
                height: item.height,
                nativeID: item.name,
                x: item.x,
                y: item.y,
                isPrimary: offset == 0,
                scale: item.scale
            )
        }
    }

    // MARK: Capture area

    /// The scale for `grim -s`: how many pixels of the picture one unit of the compositor's coordinates gets.
    ///
    /// Without it `grim` uses the scale of the display, so the picture can be larger than the limits even if the
    /// window is not. If nothing limits the size, the result is `nil` unless the screen is larger than what the
    /// protocol allows. The scale of a display isn't always known, so ``ANAPPMDecoder`` also makes pictures smaller.
    static func grimScale(for target: ANAResolvedCaptureTarget, maxWidth: Int?, maxHeight: Int?) -> Double? {
        guard target.width > 0, target.height > 0 else { return nil }
        if maxWidth == nil, maxHeight == nil, max(target.width, target.height) <= ANAConstants.maxScreenDimension { return nil }
        let size = ANAPixelConverter.computeCaptureSize(
            sourceWidth: target.width, sourceHeight: target.height, maxWidth: maxWidth, maxHeight: maxHeight
        )
        let reduction = min(Double(size.width) / Double(target.width), Double(size.height) / Double(target.height))
        // Window sizes are in the compositor's units already.
        return reduction * (target.window == nil ? target.display?.scale ?? 1 : 1)
    }

    /// Where a window of a Wayland desktop is.
    enum WindowPlace: Equatable {
        /// It is on the screen and no other window is in front of it.
        case visible(ANAHostWindow)
        /// Another window covers a part of it, or its workspace isn't shown.
        case hidden
        case closed
    }

    /// A window with what decides whether it covers another one. The lists have them from the back to the front.
    private struct StackedWindow {
        let window: ANAHostWindow
        /// 0 for tiled windows, 1 for floating ones and 2 for what is in front of those.
        let layer: Int

        func overlaps(_ other: ANAHostWindow) -> Bool {
            window.x < other.x + other.width && other.x < window.x + window.width
                && window.y < other.y + other.height && other.y < window.y + window.height
        }
    }

    /// - Parameter visible: All windows that are on the screen, from the back to the front.
    private static func place(of id: String, visible: [StackedWindow], exists: Bool) -> WindowPlace {
        guard let index = visible.firstIndex(where: { $0.window.id == id }) else { return exists ? .hidden : .closed }
        let target = visible[index]
        let isCovered = visible.enumerated().contains { other in
            guard other.offset != index, other.element.overlaps(target.window) else { return false }
            // Tiled windows don't overlap, so one that does is not what it seems. Better no picture than a wrong one.
            return other.element.layer > target.layer
                || other.element.layer == target.layer && (target.layer == 0 || other.offset > index)
        }
        return isCovered ? .hidden : .visible(target.window)
    }

    /// Finds a window in `swaymsg -t get_tree`. Sway doesn't list menus and notifications there.
    static func placeOfSwayWindow(id: String, tree: Data) -> WindowPlace? {
        guard let root = try? JSONDecoder().decode(SwayNode.self, from: tree) else { return nil }
        var visible: [StackedWindow] = []
        var exists = false
        func collect(_ node: SwayNode, isFloating: Bool) {
            let tiled = node.nodes ?? [], floating = node.floating_nodes ?? []
            if tiled.isEmpty, floating.isEmpty, node.type == "con" || node.type == "floating_con",
               let nodeID = node.id, let rect = node.rect {
                if String(nodeID) == id { exists = true }
                guard node.visible ?? false else { return }
                visible.append(StackedWindow(
                    window: ANAHostWindow(
                        id: String(nodeID), title: node.name ?? "", appName: node.app_id ?? "",
                        x: rect.x, y: rect.y, width: rect.width, height: rect.height
                    ),
                    layer: isFloating ? 1 : 0
                ))
            }
            for child in tiled { collect(child, isFloating: isFloating) }
            for child in floating { collect(child, isFloating: true) }
        }
        collect(root, isFloating: false)
        return place(of: id, visible: visible, exists: exists)
    }

    /// Finds a window in `hyprctl clients -j`. Hyprland doesn't list menus and notifications there.
    static func placeOfHyprlandWindow(id: String, clients: Data, monitors: Data) -> WindowPlace? {
        guard let clients = try? JSONDecoder().decode([HyprClient].self, from: clients),
              let monitors = try? JSONDecoder().decode([HyprMonitor].self, from: monitors) else { return nil }
        let shownWorkspaces = Set(monitors.flatMap { [$0.activeWorkspace?.id, $0.specialWorkspace?.id] }.compactMap { $0 })
        let visible = clients.compactMap { client -> StackedWindow? in
            guard client.mapped != false, client.hidden != true,
                  let workspace = client.workspace?.id, client.pinned == true || shownWorkspaces.contains(workspace),
                  let at = client.at, at.count >= 2, let size = client.size, size.count >= 2 else { return nil }
            // Special workspaces, which have negative numbers, are in front of the others.
            let isInFront = client.fullscreen?.isOn == true || workspace < 0 || client.pinned == true
            return StackedWindow(
                window: ANAHostWindow(
                    id: client.address, title: client.title ?? "", appName: client.class ?? "",
                    x: at[0], y: at[1], width: size[0], height: size[1]
                ),
                layer: isInFront ? 2 : client.floating == true ? 1 : 0
            )
        }
        return place(of: id, visible: visible, exists: clients.contains { $0.address == id })
    }

    // MARK: X11 (`xrandr --query` & `wmctrl -lGx` / `wmctrl -lG`)

    /// Parse `xrandr --query` output into connected active `ANAHostDisplay` records.
    public static func parseXrandr(_ text: String) -> [ANAHostDisplay] {
        struct ParsedOutput {
            let name: String
            let width: Int
            let height: Int
            let x: Int
            let y: Int
            let isPrimary: Bool
        }

        var parsed: [ParsedOutput] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let tokens = rawLine.split(whereSeparator: \.isWhitespace).map(String.init)
            guard tokens.count >= 3, tokens[1] == "connected" else { continue }
            let name = tokens[0]
            let isPrimary = tokens.contains("primary")
            // Find the geometry token `<W>x<H>+<X>+<Y>` (e.g. `1920x1080+0+0`).
            guard let geomToken = tokens.dropFirst(2).first(where: { parseXGeometryToken($0) != nil }),
                  let geom = parseXGeometryToken(geomToken) else {
                continue
            }
            parsed.append(ParsedOutput(
                name: name,
                width: geom.w,
                height: geom.h,
                x: geom.x,
                y: geom.y,
                isPrimary: isPrimary
            ))
        }

        let sorted = parsed.sorted { a, b in
            if a.isPrimary != b.isPrimary { return a.isPrimary }
            if a.x != b.x { return a.x < b.x }
            return a.y < b.y
        }

        return sorted.enumerated().map { offset, item in
            let primarySuffix = item.isPrimary ? " (Primary)" : ""
            let label = "\(item.name)\(primarySuffix) (\(item.width)×\(item.height))"
            return ANAHostDisplay(
                index: offset + 1,
                name: label,
                width: item.width,
                height: item.height,
                nativeID: item.name,
                x: item.x,
                y: item.y,
                isPrimary: item.isPrimary || offset == 0
            )
        }
    }

    /// Parse `wmctrl -lGx` (includes WM_CLASS column) or `wmctrl -lG` output into `ANAHostWindow` records.
    ///
    /// Expected column layouts:
    /// - `wmctrl -lGx`: `<hex_id> <desktop> <x> <y> <w> <h> <wm_class> <host> <title...>`
    /// - `wmctrl -lG`:  `<hex_id> <desktop> <x> <y> <w> <h> <host> <title...>`
    public static func parseWmctrl(
        _ text: String,
        includesWMClass: Bool = true,
        displays: [ANAHostDisplay] = []
    ) -> [ANAHostWindow] {
        var windows: [ANAHostWindow] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            // Extract fixed leading whitespace-delimited tokens while preserving internal spaces in title.
            let leadingCount = includesWMClass ? 8 : 7
            guard let (cols, remainder) = splitLeadingColumns(line, count: leadingCount) else {
                continue
            }
            let hexID = cols[0]
            guard let desktop = Int(cols[1]), desktop >= 0 else {
                // Skip sticky desktop/dock chrome (`desktop == -1`) such as panels/taskbars.
                continue
            }
            guard let x = Int(cols[2]),
                  let y = Int(cols[3]),
                  let w = Int(cols[4]),
                  let h = Int(cols[5]),
                  w >= 40, h >= 40 else {
                continue
            }

            let appName: String
            if includesWMClass {
                // `wm_class` is formatted as `instance.Class` (e.g. `Navigator.Firefox`).
                let wmClass = cols[6]
                if let dotIdx = wmClass.lastIndex(of: ".") {
                    appName = String(wmClass[wmClass.index(after: dotIdx)...])
                } else {
                    appName = wmClass == "N/A" ? "" : wmClass
                }
            } else {
                appName = ""
            }
            let title = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty || !appName.isEmpty else { continue }

            let numericID: UInt32
            if hexID.lowercased().hasPrefix("0x") {
                numericID = UInt32(hexID.dropFirst(2), radix: 16) ?? 0
            } else {
                numericID = UInt32(hexID) ?? 0
            }

            windows.append(ANAHostWindow(
                id: hexID,
                windowID: numericID,
                title: title,
                appName: appName,
                x: x,
                y: y,
                width: w,
                height: h,
                displayIndex: findContainingDisplayIndex(x: x, y: y, width: w, height: h, displays: displays)
            ))
        }
        return windows
    }

    // MARK: Tokenization Helpers (Zero Regexes)

    private static func parseDimensionsToken(_ token: String) -> (Int, Int)? {
        let parts = token.split(separator: "x")
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]), w > 0, h > 0 else {
            return nil
        }
        return (w, h)
    }

    private static func parseXGeometryToken(_ token: String) -> (w: Int, h: Int, x: Int, y: Int)? {
        // Parse `<W>x<H>+<X>+<Y>` (also tolerates negative offsets like `1920x1080+-1920+0` or `-1920`).
        guard let xIdx = token.firstIndex(of: "x") else { return nil }
        guard let w = Int(token[..<xIdx]), w > 0 else { return nil }
        let afterX = token[token.index(after: xIdx)...]
        guard let firstSign = afterX.firstIndex(where: { $0 == "+" || $0 == "-" }) else { return nil }
        guard let h = Int(afterX[..<firstSign]), h > 0 else { return nil }

        let rest = afterX[firstSign...]
        guard let secondSign = rest.dropFirst().firstIndex(where: { $0 == "+" || $0 == "-" }) else { return nil }
        guard let ox = Int(rest[..<secondSign]), let oy = Int(rest[secondSign...]) else { return nil }
        return (w, h, ox, oy)
    }

    private static func splitLeadingColumns(_ line: String, count: Int) -> ([String], String)? {
        var cols: [String] = []
        cols.reserveCapacity(count)
        var idx = line.startIndex
        while cols.count < count {
            while idx < line.endIndex && line[idx].isWhitespace {
                idx = line.index(after: idx)
            }
            guard idx < line.endIndex else { return nil }
            let start = idx
            while idx < line.endIndex && !line[idx].isWhitespace {
                idx = line.index(after: idx)
            }
            cols.append(String(line[start..<idx]))
        }
        while idx < line.endIndex && line[idx].isWhitespace {
            idx = line.index(after: idx)
        }
        return (cols, String(line[idx...]))
    }

    internal static func findContainingDisplayIndex(
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        displays: [ANAHostDisplay]
    ) -> Int? {
        guard !displays.isEmpty else { return nil }
        let cx = x + width / 2
        let cy = y + height / 2
        for d in displays where d.width > 0 && d.height > 0 {
            if cx >= d.x && cx < d.x + d.width && cy >= d.y && cy < d.y + d.height {
                return d.index
            }
        }
        return displays.first?.index
    }
}
