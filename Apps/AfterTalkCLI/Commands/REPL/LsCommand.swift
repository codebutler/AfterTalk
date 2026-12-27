// LsCommand.swift
// AfterTalkCLI
//
// List directory contents command

import ArgumentParser
import AFPProtocol
import Shared
import AFPSession
import Foundation
import Utilities

struct Ls: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "ls", abstract: "List directory contents")
    @Argument(help: "Path to list") var path: String?
    @Flag(name: .shortAndLong, help: "Show invisible files") var all: Bool = false
    @Flag(name: .shortAndLong, help: "Long format (type, creator, size, date)") var long: Bool = false
    @Flag(name: .customShort("U"), help: "Show creation time instead of modification time") var creationTime: Bool = false

    /// Icon size - small icons shown by default
    var iconSize: REPLCommands.IconSize { .small }

    func run() async throws {
        let state = REPLCommands.state
        let result = try await state.listDirectory(path: path.map { AFPPath($0) })
        let items = result.items
        let listingDirectoryID = result.directoryID  // The directory we're actually listing
        let isSingleFile = result.isSingleFile

        // Filter invisible files unless showAll is set
        // For single file queries, always show the file (user explicitly asked for it)
        let visibleItems: [AFPFileInfo]
        if all || isSingleFile {
            visibleItems = items
        } else {
            visibleItems = items.filter { item in
                !item.attributes.contains(.invisible) &&
                !(item.finderInfo?.finderFlags.contains(.isInvisible) ?? false) &&
                !item.isSystemFolder
            }
        }

        if visibleItems.isEmpty {
            print("(empty directory)")
            return
        }

        // Sort: directories first, then by name
        let sorted = visibleItems.sorted { a, b in
            if a.isDirectory != b.isDirectory {
                return a.isDirectory
            }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }

        // Simple format (default): multi-column with icons, like lsd
        if !long {
            // Check Kitty support once (for custom icons from resource forks)
            let kittySupported = await KittyGraphics.isSupportedAsync()

            // Build display entries with fallback icons first
            var formattedItems: [FormattedItem] = sorted.map { item in
                let icon = IconDisplay.getFallbackIcon(for: item)
                let isInvisible = item.attributes.contains(.invisible) ||
                    (item.finderInfo?.finderFlags.contains(.isInvisible) ?? false) ||
                    item.isSystemFolder
                // Sanitize filename for display (escapes control chars like CR in "Icon^M")
                let suffix = item.isDirectory ? "/" : ""
                let sanitizedName = (item.name + suffix).sanitizedForDisplay()
                return FormattedItem(
                    type: "",
                    creator: "",
                    size: "",
                    date: "",
                    name: sanitizedName,
                    icon: icon,
                    isInvisible: isInvisible
                )
            }

            // Fetch custom icons for files/folders that have them (in parallel)
            if kittySupported, let volumeID = await state.currentVolumeID {
                await IconDisplay.fetchAndRenderIcons(
                    items: sorted,
                    formattedItems: &formattedItems,
                    client: await state.afpClient,
                    volumeID: volumeID,
                    directoryID: listingDirectoryID,  // Use the directory we actually enumerated
                    useLargeIcons: false  // Always use small icons in simple mode
                )
            }

            // Get terminal width
            let terminalWidth = REPLHelpers.getTerminalWidth()

            // Icon area is 3 cells: 2 for icon + 1 space
            let iconAreaWidth = 3

            // Find max entry width (icon area + name)
            let maxWidth = formattedItems.map { iconAreaWidth + $0.name.count }.max() ?? 20

            // Calculate columns (minimum 2 chars gap between columns)
            let columnWidth = maxWidth + 2
            let numColumns = max(1, terminalWidth / columnWidth)

            // Print in columns
            var column = 0
            for item in formattedItems {
                let dimStart = item.isInvisible ? TerminalProgress.colorDim : ""
                let dimEnd = item.isInvisible ? TerminalProgress.colorReset : ""

                // All icons get same width: 3 cells (icon takes 2, then 1 space)
                // For Kitty graphics: image is 2 cells + 1 space
                // For Nerd Font: icon is 1-2 cells, pad to 2 + 1 space
                let iconPart: String
                if item.icon.hasPrefix("\u{1b}_G") {
                    // Kitty graphics (2 cells) + space
                    iconPart = "\(item.icon) "
                } else {
                    // Nerd Font icon + space to make 3 cells total
                    iconPart = "\(item.icon)  "
                }

                // Visual width: icon area (3) + name
                let visualWidth = 3 + item.name.count
                let padding = String(repeating: " ", count: max(0, columnWidth - visualWidth))

                print("\(dimStart)\(iconPart)\(item.name)\(dimEnd)\(padding)", terminator: "")

                column += 1
                if column >= numColumns {
                    print("")  // newline
                    column = 0
                }
            }

            // Final newline if we didn't just print one
            if column > 0 {
                print("")
            }
            return
        }

        // Long format (-l): detailed listing with type, creator, size, dates, icons
        let useLargeIcons = iconSize == .large

        // Check Kitty support once (for custom icons from resource forks)
        let kittySupported = await KittyGraphics.isSupportedAsync()

        // First pass: calculate column widths and collect items
        var maxSizeWidth = 4  // minimum for "Size" header
        var formattedItems: [FormattedItem] = []

        for item in sorted {
            let typeStr: String
            let creatorStr: String
            let sizeStr: String

            if item.isDirectory {
                typeStr = "<dir>"
                creatorStr = ""
                sizeStr = "-"
            } else {
                if let finderInfo = item.finderInfo {
                    typeStr = finderInfo.fileType.stringValue
                    creatorStr = finderInfo.creator.stringValue
                } else {
                    typeStr = "????"
                    creatorStr = "????"
                }
                // Show resource fork size if non-zero
                if item.resourceForkLength > 0 {
                    sizeStr = "\(REPLHelpers.formatSize(item.dataForkLength))+\(REPLHelpers.formatSize(item.resourceForkLength))"
                } else {
                    sizeStr = REPLHelpers.formatSize(item.dataForkLength)
                }
            }

            // Show creation time (-U) or modification time (default), like Unix ls
            let dateStr: String
            if creationTime {
                dateStr = item.creationDate.map { REPLHelpers.formatDateCompact($0) } ?? "-"
            } else {
                dateStr = item.modificationDate.map { REPLHelpers.formatDateCompact($0) } ?? "-"
            }

            // Get icon (Nerd Font fallback)
            let iconStr = IconDisplay.getFallbackIcon(for: item)

            // Check if file is invisible (only relevant when showAll=true)
            let isInvisible = item.attributes.contains(.invisible) ||
                (item.finderInfo?.finderFlags.contains(.isInvisible) ?? false) ||
                item.isSystemFolder

            // Sanitize filename for display (escapes control chars)
            let sanitizedName = item.name.sanitizedForDisplay()

            maxSizeWidth = max(maxSizeWidth, sizeStr.count)
            formattedItems.append(FormattedItem(
                type: typeStr,
                creator: creatorStr,
                size: sizeStr,
                date: dateStr,
                name: sanitizedName,
                icon: iconStr,
                isInvisible: isInvisible
            ))
        }

        // Fetch custom icons for files/folders that have them (in parallel)
        // Only attempt Kitty graphics if terminal supports it
        if kittySupported, let volumeID = await state.currentVolumeID {
            await IconDisplay.fetchAndRenderIcons(
                items: sorted,
                formattedItems: &formattedItems,
                client: await state.afpClient,
                volumeID: volumeID,
                directoryID: listingDirectoryID,  // Use the directory we actually enumerated
                useLargeIcons: useLargeIcons
            )
        }

        // Print header with dynamic size column width (skip for single file)
        // Icon column (before Name): small = 3 chars (2 icon + 1 space), large = 5 chars (4 icon + 1 space)
        let iconColWidth = useLargeIcons ? 5 : 3
        let dateHeader = creationTime ? "Created" : "Modified"
        if !isSingleFile {
            let iconHeader = String(repeating: " ", count: iconColWidth)
            let sizeHeader = "Size".leftPadding(toLength: maxSizeWidth, withPad: " ")
            let sizeDashes = String(repeating: "-", count: 4).leftPadding(toLength: maxSizeWidth, withPad: " ")
            print("Type     Creator  \(sizeHeader)  \(dateHeader.padding(toLength: 16, withPad: " ", startingAt: 0))  \(iconHeader)Name")
            print("----     -------  \(sizeDashes)  \(String(repeating: "-", count: dateHeader.count).padding(toLength: 16, withPad: " ", startingAt: 0))  \(iconHeader)----")
        }

        // Second pass: print items
        for item in formattedItems {
            // Kitty graphics: small = 2 cols, large = 4 cols
            // Nerd Font icons are ~1-2 cols
            // Add spaces to reach iconColWidth
            let iconPart: String
            if item.icon.hasPrefix("\u{1b}_G") {
                // Kitty graphics - add single space after
                iconPart = "\(item.icon) "
            } else {
                // Nerd Font icon - pad to column width (icon + spaces)
                let padding = String(repeating: " ", count: iconColWidth - 1)
                iconPart = "\(item.icon)\(padding)"
            }
            let typePad = item.type.padding(toLength: 8, withPad: " ", startingAt: 0)
            let creatorPad = item.creator.padding(toLength: 8, withPad: " ", startingAt: 0)
            let sizePad = item.size.leftPadding(toLength: maxSizeWidth, withPad: " ")
            let datePad = item.date.padding(toLength: 16, withPad: " ", startingAt: 0)

            // Dim invisible files when shown with -a
            let dimStart = item.isInvisible ? TerminalProgress.colorDim : ""
            let dimEnd = item.isInvisible ? TerminalProgress.colorReset : ""
            print("\(dimStart)\(typePad) \(creatorPad) \(sizePad)  \(datePad)  \(iconPart)\(item.name)\(dimEnd)")

            // Add blank line after each row for large icons (2x2 takes 2 rows)
            if useLargeIcons {
                print("")
            }
        }
    }
}
