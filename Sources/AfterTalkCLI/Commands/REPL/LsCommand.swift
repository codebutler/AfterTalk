// LsCommand.swift
// AfterTalkCLI
//
// List directory contents command

import ArgumentParser
import AFPProtocol
import Shared
import AFPSession
import Foundation
import ClassicMacFormats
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
        let listing = try await state.listDirectory(path: path.map { AFPPath($0) })

        // For single file queries, always show the file (user explicitly asked for it)
        let visibleItems = all || listing.isSingleFile ? listing.items : listing.items.filter { !$0.isHiddenInListing }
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

        let useLargeIcons = long && iconSize == .large
        var rows = sorted.map(long ? longRow : shortRow)

        // Custom icons come from the resource forks of the files and folders that have them.
        if await KittyGraphics.isSupportedAsync(), let volumeID = await state.currentVolumeID {
            await IconDisplay.fetchAndRenderIcons(
                items: sorted,
                formattedItems: &rows,
                client: await state.afpClient,
                volumeID: volumeID,
                directoryID: listing.directoryID,  // The directory that was listed
                useLargeIcons: useLargeIcons
            )
        }

        if long {
            printTable(rows, useLargeIcons: useLargeIcons, showHeader: !listing.isSingleFile)
        } else {
            printColumns(rows)
        }
    }

    private func shortRow(for item: AFPFileInfo) -> FormattedItem {
        FormattedItem(
            type: "",
            creator: "",
            size: "",
            date: "",
            // Escapes control characters, such as the CR in "Icon^M".
            name: (item.name + (item.isDirectory ? "/" : "")).sanitizedForDisplay(),
            icon: IconDisplay.getFallbackIcon(for: item),
            isInvisible: item.isHiddenInListing
        )
    }

    private func longRow(for item: AFPFileInfo) -> FormattedItem {
        let type: String
        let creator: String
        let size: String
        if item.isDirectory {
            type = "<dir>"
            creator = ""
            size = "-"
        } else {
            type = item.finderInfo?.fileType.stringValue ?? "????"
            creator = item.finderInfo?.creator.stringValue ?? "????"
            let dataSize = REPLHelpers.formatSize(item.dataForkLength)
            size = item.resourceForkLength > 0
                ? "\(dataSize)+\(REPLHelpers.formatSize(item.resourceForkLength))"
                : dataSize
        }

        // Show creation time (-U) or modification time (default), like Unix ls
        let date = creationTime ? item.creationDate : item.modificationDate
        return FormattedItem(
            type: type,
            creator: creator,
            size: size,
            date: date.map { REPLHelpers.formatDateCompact($0) } ?? "-",
            name: item.name.sanitizedForDisplay(),
            icon: IconDisplay.getFallbackIcon(for: item),
            isInvisible: item.isHiddenInListing
        )
    }

    /// Prints only icons and names, in as many columns as fit the terminal.
    private func printColumns(_ rows: [FormattedItem]) {
        let iconColumnWidth = 3
        // At least two spaces between columns.
        let columnWidth = (rows.map { iconColumnWidth + $0.name.count }.max() ?? 20) + 2
        let numColumns = max(1, REPLHelpers.getTerminalWidth() / columnWidth)

        var column = 0
        for row in rows {
            let padding = String(repeating: " ", count: max(0, columnWidth - iconColumnWidth - row.name.count))
            print(dimmed("\(iconCell(row.icon, width: iconColumnWidth))\(row.name)", if: row.isInvisible) + padding, terminator: "")

            column += 1
            if column >= numColumns {
                print("")
                column = 0
            }
        }
        if column > 0 {
            print("")
        }
    }

    /// Prints one line for each item, with its type, creator, size and date.
    private func printTable(_ rows: [FormattedItem], useLargeIcons: Bool, showHeader: Bool) {
        let iconColumnWidth = useLargeIcons ? 5 : 3
        let sizeWidth = max("Size".count, rows.map(\.size.count).max() ?? 0)

        if showHeader {
            let dateHeader = creationTime ? "Created" : "Modified"
            let iconHeader = String(repeating: " ", count: iconColumnWidth)
            let sizeHeader = "Size".leftPadding(toLength: sizeWidth, withPad: " ")
            let sizeDashes = "----".leftPadding(toLength: sizeWidth, withPad: " ")
            print("Type     Creator  \(sizeHeader)  \(dateHeader.padding(toLength: 16, withPad: " ", startingAt: 0))  \(iconHeader)Name")
            print("----     -------  \(sizeDashes)  \(String(repeating: "-", count: dateHeader.count).padding(toLength: 16, withPad: " ", startingAt: 0))  \(iconHeader)----")
        }

        for row in rows {
            let type = row.type.padding(toLength: 8, withPad: " ", startingAt: 0)
            let creator = row.creator.padding(toLength: 8, withPad: " ", startingAt: 0)
            let size = row.size.leftPadding(toLength: sizeWidth, withPad: " ")
            let date = row.date.padding(toLength: 16, withPad: " ", startingAt: 0)
            let icon = iconCell(row.icon, width: iconColumnWidth)
            print(dimmed("\(type) \(creator) \(size)  \(date)  \(icon)\(row.name)", if: row.isInvisible))

            // A large icon takes two lines.
            if useLargeIcons {
                print("")
            }
        }
    }

    /// Pads an icon to the width of its column. A Kitty graphics image takes all but one cell of
    /// it, a Nerd Font character one cell.
    private func iconCell(_ icon: String, width: Int) -> String {
        icon.hasPrefix("\u{1b}_G") ? "\(icon) " : icon + String(repeating: " ", count: width - 1)
    }

    private func dimmed(_ text: String, if isDimmed: Bool) -> String {
        isDimmed ? "\(TerminalProgress.colorDim)\(text)\(TerminalProgress.colorReset)" : text
    }
}

private extension AFPFileInfo {
    /// Whether `ls` leaves the item out without `-a`.
    var isHiddenInListing: Bool {
        attributes.contains(.invisible)
            || (finderInfo?.finderFlags.contains(.isInvisible) ?? false)
            || isSystemFolder
    }
}
