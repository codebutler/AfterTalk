// IconDisplay.swift
// AfterTalkCLI
//
// Draws the icons of Classic Mac files in a terminal. AFPIconFetcher reads them from the server.

import Foundation
import AFPProtocol
import ClassicMacFormats
import Utilities

/// Formatted item data for display (used by ls)
struct FormattedItem {
    let type: String
    let creator: String
    let size: String
    let date: String  // Single date field (modification or creation depending on flags)
    let name: String  // Sanitized display name (control chars escaped as ^X)
    let icon: String  // Icon string (Kitty escape sequence or Nerd Font character)
    var isInvisible: Bool = false  // True if file has invisible flag (shown dimmed with -a)
}

/// Icons for the `ls` command.
enum IconDisplay {

    // MARK: - Fallback Icons (Nerd Font)

    /// Get Nerd Font fallback icon for an item
    static func getFallbackIcon(for item: AFPFileInfo) -> String {
        return NerdFontIcons.iconFor(
            type: item.finderInfo?.fileType,
            creator: item.finderInfo?.creator,
            isDirectory: item.isDirectory
        )
    }

    // MARK: - Icon Rendering

    /// Render icon data to a Kitty graphics escape sequence
    ///
    /// - Parameters:
    ///   - iconData: The raw icon data from `AFPIconFetcher`
    ///   - useLargeIcons: Whether to render as large (32x32) or small (16x16) icon
    /// - Returns: Kitty graphics escape sequence, or nil if parsing failed
    static func renderIcon(_ iconData: AFPIconData, useLargeIcons: Bool) -> String? {
        guard let icon = MacIconParser.parseIcon(
            data: iconData.data,
            type: iconData.type,
            maskData: iconData.maskData
        ) else {
            return nil
        }

        if useLargeIcons {
            return KittyGraphics.encodeRGBALargeIconInline(rgba: icon.rgba, width: icon.width, height: icon.height)
        } else {
            return KittyGraphics.encodeRGBAIconInline(rgba: icon.rgba, width: icon.width, height: icon.height)
        }
    }

    // MARK: - Batch Icon Fetching for ls Command

    /// Fetch and render icons for files and folders
    ///
    /// This is a convenience method for the ls command that handles batch fetching
    /// and updates formattedItems in place with Kitty graphics escape sequences.
    ///
    /// Icon lookup strategy:
    /// 1. Custom icons (hasCustomIcon flag): Read from resource fork (ID -16455)
    /// 2. Regular files: Query Desktop Database by creator/type
    /// 3. Fallback: Nerd Font icon (already set in formattedItems)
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
        // Open desktop database once for all lookups
        let dtRefNum = try? await client.openDT(volumeID: volumeID)
        defer {
            if let dt = dtRefNum {
                Task { try? await client.closeDT(dtRefNum: dt) }
            }
        }

        // Process each item
        for (index, item) in items.enumerated() {
            var iconData: AFPIconData? = nil

            if item.isDirectory {
                // Folders: only custom icons (Icon\r file inside folder)
                if let finderInfo = item.finderInfo,
                   finderInfo.finderFlags.contains(.hasCustomIcon) {
                    iconData = try? await AFPIconFetcher.fetchCustomIcon(
                        client: client, volumeID: volumeID, directoryID: directoryID, item: item
                    )
                }
            } else {
                // Files: check for custom icon first. A resource fork has a 256-byte header, so a
                // fork no longer than that holds no icon.
                if let finderInfo = item.finderInfo,
                   finderInfo.finderFlags.contains(.hasCustomIcon),
                   item.resourceForkLength > 256 {
                    iconData = try? await AFPIconFetcher.fetchCustomIcon(
                        client: client, volumeID: volumeID, directoryID: directoryID, item: item
                    )
                } else if let dtRef = dtRefNum,
                          let finderInfo = item.finderInfo {
                    // No custom icon - query Desktop Database
                    iconData = await AFPIconFetcher.fetchFromDesktopDB(
                        client: client, dtRefNum: dtRef,
                        creator: finderInfo.creator, fileType: finderInfo.fileType,
                        includeSmallIcons: true
                    )
                }
            }

            // Render and update if we got icon data
            if let data = iconData,
               let icon = renderIcon(data, useLargeIcons: useLargeIcons) {
                formattedItems[index] = FormattedItem(
                    type: formattedItems[index].type,
                    creator: formattedItems[index].creator,
                    size: formattedItems[index].size,
                    date: formattedItems[index].date,
                    name: formattedItems[index].name,
                    icon: icon,
                    isInvisible: formattedItems[index].isInvisible
                )
            }
        }
    }
}
