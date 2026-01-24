// IconDisplay.swift
// ClassicShareCLI
//
// Icon fetching and rendering for Classic Mac files
//
// This module provides reusable icon fetching that works with any AFPClient.
// It can be used by CLI commands, GUI applications, or any other code that
// needs to display Classic Mac icons.

import Foundation
import AFPProtocol
import Utilities

/// Formatted item data for display (used by ls)
struct FormattedItem {
    let type: String
    let creator: String
    let size: String
    let created: String
    let modified: String
    let name: String
    let icon: String  // Icon string (Kitty escape sequence or Nerd Font character)
    var isInvisible: Bool = false  // True if file has invisible flag (shown dimmed with -a)
}

/// Icon fetching and rendering utilities
///
/// This enum provides both low-level icon data fetching (works with any AFPClient)
/// and high-level rendering for terminal display.
enum IconDisplay {

    // MARK: - Icon Data Result

    /// Result of fetching icon data from a resource fork
    struct IconData {
        let data: Data
        let type: String  // e.g., "ICN#", "ics#"
    }

    // MARK: - Fallback Icons (Nerd Font)

    /// Get Nerd Font fallback icon for an item
    static func getFallbackIcon(for item: AFPFileInfo) -> String {
        return NerdFontIcons.iconFor(
            type: item.finderInfo?.fileType,
            creator: item.finderInfo?.creator,
            isDirectory: item.isDirectory
        )
    }

    // MARK: - Icon Data Fetching (Low-Level API)

    /// Fetch icon data from a file's resource fork
    ///
    /// This is the low-level API that works with any AFPClient. Use this when you
    /// need the raw icon data for custom rendering.
    ///
    /// - Parameters:
    ///   - client: The AFP client to use
    ///   - volumeID: The volume ID
    ///   - directoryID: The directory ID containing the file
    ///   - fileName: Name of the file to fetch icon from
    ///   - iconTypes: Icon types to look for, in preference order (e.g., ["ics#", "ICN#"])
    /// - Returns: Icon data and type, or nil if no icon found
    static func fetchFileIconData(
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        fileName: String,
        iconTypes: [Utilities.FourCharCode]
    ) async throws -> IconData? {
        let forkRef = try await client.openFork(
            volumeID: volumeID,
            directoryID: directoryID,
            path: fileName,
            resourceFork: true,
            accessMode: .readOnly
        )

        defer {
            Task {
                try? await client.closeFork(forkRef)
            }
        }

        return try await readIconFromFork(client: client, forkRef: forkRef, iconTypes: iconTypes)
    }

    /// Fetch icon data from a folder's "Icon\r" file
    ///
    /// On Classic Mac, folder custom icons are stored in a hidden file named "Icon\r"
    /// (Icon followed by a carriage return character, 0x0D) inside the folder.
    ///
    /// - Parameters:
    ///   - client: The AFP client to use
    ///   - volumeID: The volume ID
    ///   - directoryID: The directory ID containing the folder
    ///   - folderName: Name of the folder to fetch icon from
    ///   - iconTypes: Icon types to look for, in preference order
    /// - Returns: Icon data and type, or nil if no icon found
    static func fetchFolderIconData(
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        folderName: String,
        iconTypes: [Utilities.FourCharCode]
    ) async throws -> IconData? {
        // First, get the folder's directory ID
        let folderInfo = try await client.getFileDirParams(
            volumeID: volumeID,
            directoryID: directoryID,
            path: folderName
        )

        guard folderInfo.isDirectory else {
            return nil
        }

        // The icon file is named "Icon" followed by carriage return (0x0D)
        let iconFileName = "Icon\r"

        // Try to open the Icon\r file's resource fork inside the folder
        let forkRef: UInt16
        do {
            forkRef = try await client.openFork(
                volumeID: volumeID,
                directoryID: folderInfo.nodeID,
                path: iconFileName,
                resourceFork: true,
                accessMode: .readOnly
            )
        } catch {
            // No Icon\r file or can't access it
            return nil
        }

        defer {
            Task {
                try? await client.closeFork(forkRef)
            }
        }

        return try await readIconFromFork(client: client, forkRef: forkRef, iconTypes: iconTypes)
    }

    /// Read icon data from an already-opened resource fork
    private static func readIconFromFork(
        client: AFPClient,
        forkRef: UInt16,
        iconTypes: [Utilities.FourCharCode]
    ) async throws -> IconData? {
        // Step 1: Read header (16 bytes)
        let headerData = try await client.read(forkRefNum: forkRef, offset: 0, length: 16)
        guard let header = ResourceFork.Header.parse(headerData) else {
            return nil
        }

        // Step 2: Read resource map
        let mapData = try await client.read(
            forkRefNum: forkRef,
            offset: Int32(header.mapOffset),
            length: Int32(header.mapLength)
        )

        // Step 3: Find icon resource locations
        let locations = ResourceFork.findResourceLocations(
            header: header,
            mapData: mapData,
            types: iconTypes,
            ids: nil
        )

        // Build list of icons to try: each type in preference order, lowest ID first
        var iconsToTry: [ResourceFork.ResourceLocation] = []
        for iconType in iconTypes {
            let matching = locations.filter { $0.type == iconType }
            if let loc = matching.min(by: { $0.id < $1.id }) {
                iconsToTry.append(loc)
            }
        }

        guard !iconsToTry.isEmpty else {
            return nil
        }

        // Step 4: Try to read each icon type until one works
        for location in iconsToTry {
            // Read icon data (length prefix + data)
            let iconData = try await client.read(
                forkRefNum: forkRef,
                offset: Int32(location.dataOffset),
                length: 1104  // 4 byte length + max icon size
            )
            guard iconData.count >= 4 else { continue }

            let resourceLength = Int(iconData.readBigEndianUInt32(at: 0))
            guard resourceLength > 0, resourceLength <= 1100,
                  iconData.count >= 4 + resourceLength else { continue }

            let resourceData = iconData.subdata(in: 4..<(4 + resourceLength))
            return IconData(data: resourceData, type: location.type.stringValue)
        }

        return nil
    }

    // MARK: - Icon Rendering (High-Level API)

    /// Render icon data to a Kitty graphics escape sequence
    ///
    /// - Parameters:
    ///   - iconData: The raw icon data from fetchFileIconData or fetchFolderIconData
    ///   - useLargeIcons: Whether to render as large (32x32) or small (16x16) icon
    /// - Returns: Kitty graphics escape sequence, or nil if parsing failed
    static func renderIcon(_ iconData: IconData, useLargeIcons: Bool) -> String? {
        guard let icon = MacIconParser.parseIcon(data: iconData.data, type: iconData.type) else {
            return nil
        }

        if useLargeIcons {
            return KittyGraphics.encodeRGBALargeIconInline(rgba: icon.rgba, width: icon.width, height: icon.height)
        } else {
            return KittyGraphics.encodeRGBAIconInline(rgba: icon.rgba, width: icon.width, height: icon.height)
        }
    }

    // MARK: - Batch Icon Fetching for ls Command

    /// Fetch and render custom icons for files and folders (in parallel)
    ///
    /// This is a convenience method for the ls command that handles batch fetching
    /// and updates formattedItems in place with Kitty graphics escape sequences.
    ///
    /// - Parameters:
    ///   - items: The file/folder items to fetch icons for
    ///   - formattedItems: The formatted items array to update (must match items order)
    ///   - client: The AFP client to use
    ///   - volumeID: The volume ID
    ///   - directoryID: The current directory ID
    ///   - useLargeIcons: Whether to fetch/render large icons
    static func fetchAndRenderIcons(
        items: [AFPFileInfo],
        formattedItems: inout [FormattedItem],
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        useLargeIcons: Bool
    ) async {
        // Find items that might have custom icons:
        // - Files with hasCustomIcon flag (custom icon in file's resource fork)
        // - Applications (APPL type - have built-in icons in resource fork)
        // - Folders with hasCustomIcon flag (custom icon in folder's Icon\r file)
        var iconCandidates: [(index: Int, name: String, isFolder: Bool)] = []

        for (index, item) in items.enumerated() {
            if item.isDirectory {
                // Folders: check for hasCustomIcon flag
                if let finderInfo = item.finderInfo,
                   finderInfo.finderFlags.contains(.hasCustomIcon) {
                    iconCandidates.append((index: index, name: item.name, isFolder: true))
                }
            } else {
                // Files: check for hasCustomIcon or APPL type
                guard let finderInfo = item.finderInfo,
                      item.resourceForkLength > 64 else {
                    continue
                }

                let hasCustomIcon = finderInfo.finderFlags.contains(.hasCustomIcon)
                let isApp = finderInfo.fileType.stringValue == "APPL"

                if hasCustomIcon || isApp {
                    iconCandidates.append((index: index, name: item.name, isFolder: false))
                }
            }
        }

        guard !iconCandidates.isEmpty else {
            return
        }

        // Determine icon type preference
        let iconTypes: [Utilities.FourCharCode]
        if useLargeIcons {
            iconTypes = [Utilities.FourCharCode("ICN#"), Utilities.FourCharCode("ics#")]
        } else {
            iconTypes = [Utilities.FourCharCode("ics#"), Utilities.FourCharCode("ICN#")]
        }

        // Spawn all icon fetches - ASPClient serializes commands internally for AppleTalk
        await withTaskGroup(of: (Int, String?).self) { group in
            for candidate in iconCandidates {
                group.addTask {
                    do {
                        let iconData: IconData?
                        if candidate.isFolder {
                            iconData = try await fetchFolderIconData(
                                client: client,
                                volumeID: volumeID,
                                directoryID: directoryID,
                                folderName: candidate.name,
                                iconTypes: iconTypes
                            )
                        } else {
                            iconData = try await fetchFileIconData(
                                client: client,
                                volumeID: volumeID,
                                directoryID: directoryID,
                                fileName: candidate.name,
                                iconTypes: iconTypes
                            )
                        }

                        if let data = iconData {
                            return (candidate.index, renderIcon(data, useLargeIcons: useLargeIcons))
                        }
                        return (candidate.index, nil)
                    } catch {
                        return (candidate.index, nil)
                    }
                }
            }

            for await (index, iconStr) in group {
                if let icon = iconStr {
                    formattedItems[index] = FormattedItem(
                        type: formattedItems[index].type,
                        creator: formattedItems[index].creator,
                        size: formattedItems[index].size,
                        created: formattedItems[index].created,
                        modified: formattedItems[index].modified,
                        name: formattedItems[index].name,
                        icon: icon,
                        isInvisible: formattedItems[index].isInvisible
                    )
                }
            }
        }
    }
}
