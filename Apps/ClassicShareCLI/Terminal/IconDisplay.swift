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
    let date: String  // Single date field (modification or creation depending on flags)
    let name: String  // Sanitized display name (control chars escaped as ^X)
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
        let maskData: Data?  // Mask from companion B&W icon (ics# or ICN#) for color icons
    }

    // MARK: - Icon Type Classification

    /// Color icon types that need a mask from the companion B&W icon
    private static let colorIconTypes: Set<String> = ["ics4", "ics8", "icl4", "icl8"]

    /// Small icons use ics# mask, large icons use ICN# mask
    private static func maskTypeForColorIcon(_ type: String) -> Utilities.FourCharCode? {
        switch type {
        case "ics4", "ics8":
            return Utilities.FourCharCode("ics#")
        case "icl4", "icl8":
            return Utilities.FourCharCode("ICN#")
        default:
            return nil
        }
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

    /// Custom icon resource ID (set via Get Info in Finder)
    static let customIconID: Int16 = -16455
    /// Application icon resource ID (standard for APPL files)
    static let applicationIconID: Int16 = 128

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
    ///   - preferredID: Preferred resource ID to use (e.g., -16455 for custom icons, 128 for apps)
    /// - Returns: Icon data and type, or nil if no icon found
    static func fetchFileIconData(
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        fileName: String,
        iconTypes: [Utilities.FourCharCode],
        preferredID: Int16? = nil
    ) async throws -> IconData? {
        let forkRef: UInt16
        do {
            forkRef = try await client.openFork(
                volumeID: volumeID,
                directoryID: directoryID,
                path: fileName,
                resourceFork: true,
                accessMode: .readOnly
            )
        } catch {
            throw error
        }

        // Read icon, ensuring fork is closed in both success and error paths
        do {
            let result = try await readIconFromFork(client: client, forkRef: forkRef, iconTypes: iconTypes, preferredID: preferredID)
            try? await client.closeFork(forkRef)
            return result
        } catch {
            try? await client.closeFork(forkRef)
            throw error
        }
    }

    /// Fetch icon data from a folder's "Icon\r" file
    ///
    /// On Classic Mac, folder custom icons are stored in a hidden file named "Icon\r"
    /// (Icon followed by a carriage return character, 0x0D) inside the folder.
    ///
    /// - Parameters:
    ///   - client: The AFP client to use
    ///   - volumeID: The volume ID
    ///   - folderNodeID: The folder's own directory ID (from enumerate results)
    ///   - iconTypes: Icon types to look for, in preference order
    /// - Returns: Icon data and type, or nil if no icon found
    static func fetchFolderIconData(
        client: AFPClient,
        volumeID: UInt16,
        folderNodeID: UInt32,
        iconTypes: [Utilities.FourCharCode]
    ) async throws -> IconData? {
        // The icon file is named "Icon" followed by carriage return (0x0D)
        let iconFileName = "Icon\r"

        // Try to open the Icon\r file's resource fork inside the folder
        let forkRef: UInt16
        do {
            forkRef = try await client.openFork(
                volumeID: volumeID,
                directoryID: folderNodeID,
                path: iconFileName,
                resourceFork: true,
                accessMode: .readOnly
            )
        } catch {
            // No Icon\r file or can't access it - this is normal for folders without custom icons
            return nil
        }

        // Folder custom icons always use ID -16455
        // Read icon, ensuring fork is closed in both success and error paths
        do {
            let result = try await readIconFromFork(client: client, forkRef: forkRef, iconTypes: iconTypes, preferredID: customIconID)
            try? await client.closeFork(forkRef)
            return result
        } catch {
            try? await client.closeFork(forkRef)
            throw error
        }
    }

    /// Read icon data from an already-opened resource fork using streaming parser
    ///
    /// Uses StreamingResourceFork to read only what's needed:
    /// 1. Header (16 bytes) - to find map location
    /// 2. Resource map (~100-500 bytes) - to find icon resources
    /// 3. Individual icon resources - only the ones we need
    ///
    /// This is much more efficient than reading entire resource forks, which
    /// can be 100KB+ for applications with CODE, PICT, snd resources.
    ///
    /// - Parameters:
    ///   - client: The AFP client
    ///   - forkRef: Open resource fork reference
    ///   - iconTypes: Icon types to look for, in preference order
    ///   - preferredID: If specified, only look for icons with this resource ID
    private static func readIconFromFork(
        client: AFPClient,
        forkRef: UInt16,
        iconTypes: [Utilities.FourCharCode],
        preferredID: Int16? = nil
    ) async throws -> IconData? {
        // Create streaming reader that fetches data on demand
        let streamer = StreamingResourceFork { offset, length in
            try await client.read(forkRefNum: forkRef, offset: offset, length: length)
        }

        // Read resource map (internally reads header first, then map)
        // Header: 16 bytes, Map: typically 100-500 bytes
        let map: ResourceMap
        do {
            map = try await streamer.readResourceMap()
        } catch {
            return nil
        }

        // Find icon entries matching our types
        let iconEntries = map.resources(ofTypes: iconTypes)
        guard !iconEntries.isEmpty else {
            return nil
        }

        // Build lookup by type for efficient searching
        var entriesByType: [String: [ResourceEntry]] = [:]
        for entry in iconEntries {
            let typeStr = entry.type.stringValue
            entriesByType[typeStr, default: []].append(entry)
        }

        // Try each icon type in preference order
        for iconType in iconTypes {
            let typeStr = iconType.stringValue
            guard let matching = entriesByType[typeStr], !matching.isEmpty else {
                continue
            }

            // Select resource by ID preference
            let entry: ResourceEntry?
            if let prefID = preferredID, prefID == customIconID {
                // Custom icon - must be exactly ID -16455
                entry = matching.first { $0.id == prefID }
            } else {
                // App or default - use lowest ID (typically 128)
                entry = matching.min { $0.id < $1.id }
            }

            guard let selectedEntry = entry else { continue }

            // Read the icon resource data
            let iconData: Data
            do {
                iconData = try await streamer.readResource(selectedEntry)
            } catch {
                continue  // Try next icon type if this one fails
            }

            // For color icons, get the mask from companion B&W icon
            var maskData: Data? = nil
            if colorIconTypes.contains(typeStr),
               let maskType = maskTypeForColorIcon(typeStr) {
                let maskTypeStr = maskType.stringValue
                if let maskEntries = entriesByType[maskTypeStr] {
                    // Find mask with matching ID
                    if let maskEntry = maskEntries.first(where: { $0.id == selectedEntry.id }) {
                        maskData = try? await streamer.readResource(maskEntry)
                    }
                }
            }

            // Verify the icon can be parsed
            if MacIconParser.parseIcon(data: iconData, type: typeStr, maskData: maskData) != nil {
                return IconData(data: iconData, type: typeStr, maskData: maskData)
            }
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

    // MARK: - Desktop Database Icon Types

    /// AFP Desktop Database icon type codes
    /// These map to resource types but use numeric codes for the protocol
    private enum DesktopIconType: UInt8 {
        case icnMask = 1   // ICN# (32x32 1-bit + mask)
        case icl4 = 2      // icl4 (32x32 4-bit color)
        case icl8 = 3      // icl8 (32x32 8-bit color)
        case icsMask = 4   // ics# (16x16 1-bit + mask)
        case ics4 = 5      // ics4 (16x16 4-bit color)
        case ics8 = 6      // ics8 (16x16 8-bit color)

        var resourceTypeString: String {
            switch self {
            case .icnMask: return "ICN#"
            case .icl4: return "icl4"
            case .icl8: return "icl8"
            case .icsMask: return "ics#"
            case .ics4: return "ics4"
            case .ics8: return "ics8"
            }
        }

        /// The mask type needed for color icons (ICN# for large, ics# for small)
        var maskType: DesktopIconType? {
            switch self {
            case .icl4, .icl8: return .icnMask
            case .ics4, .ics8: return .icsMask
            default: return nil
            }
        }
    }

    /// Fetch icon from Desktop Database for a file type/creator pair
    /// Tries color icons first (icl8, icl4) then falls back to b&w (ICN#)
    private static func fetchIconFromDesktopDB(
        client: AFPClient,
        dtRefNum: UInt16,
        creator: Utilities.FourCharCode,
        fileType: Utilities.FourCharCode
    ) async -> IconData? {
        // Try icons in preference order: highest color depth first
        // Large icons (32x32) preferred over small (16x16)
        let iconTypesToTry: [DesktopIconType] = [
            .icl8, .icl4, .icnMask,  // Large icons
            .ics8, .ics4, .icsMask   // Small icons (fallback)
        ]

        for iconType in iconTypesToTry {
            guard let iconData = try? await client.getIcon(
                dtRefNum: dtRefNum,
                creator: creator,
                fileType: fileType,
                iconType: iconType.rawValue
            ) else {
                continue
            }

            // For color icons, we need the mask from the companion b&w icon
            var maskData: Data? = nil
            if let maskType = iconType.maskType {
                maskData = try? await client.getIcon(
                    dtRefNum: dtRefNum,
                    creator: creator,
                    fileType: fileType,
                    iconType: maskType.rawValue
                )
            }

            // Verify icon can be parsed before returning
            if MacIconParser.parseIcon(data: iconData, type: iconType.resourceTypeString, maskData: maskData) != nil {
                return IconData(data: iconData, type: iconType.resourceTypeString, maskData: maskData)
            }
        }

        return nil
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

        // Icon type preference for resource fork icons (custom icons)
        let iconTypes: [Utilities.FourCharCode] = [
            Utilities.FourCharCode("icl8"),  // 32x32 8-bit color (best)
            Utilities.FourCharCode("icl4"),  // 32x32 4-bit color
            Utilities.FourCharCode("ICN#"),  // 32x32 1-bit with mask
            Utilities.FourCharCode("ics8"),  // 16x16 8-bit color (fallback)
            Utilities.FourCharCode("ics4"),  // 16x16 4-bit color
            Utilities.FourCharCode("ics#"),  // 16x16 1-bit with mask
        ]

        // Process each item
        for (index, item) in items.enumerated() {
            var iconData: IconData? = nil

            if item.isDirectory {
                // Folders: only custom icons (Icon\r file inside folder)
                if let finderInfo = item.finderInfo,
                   finderInfo.finderFlags.contains(.hasCustomIcon) {
                    iconData = try? await fetchFolderIconData(
                        client: client,
                        volumeID: volumeID,
                        folderNodeID: item.nodeID,
                        iconTypes: iconTypes
                    )
                }
            } else {
                // Files: check for custom icon first
                if let finderInfo = item.finderInfo,
                   finderInfo.finderFlags.contains(.hasCustomIcon),
                   item.resourceForkLength > 256 {
                    // Custom icon in file's resource fork (ID -16455)
                    iconData = try? await fetchFileIconData(
                        client: client,
                        volumeID: volumeID,
                        directoryID: directoryID,
                        fileName: item.name,
                        iconTypes: iconTypes,
                        preferredID: customIconID
                    )
                } else if let dtRef = dtRefNum,
                          let finderInfo = item.finderInfo {
                    // No custom icon - query Desktop Database
                    iconData = await fetchIconFromDesktopDB(
                        client: client,
                        dtRefNum: dtRef,
                        creator: finderInfo.creator,
                        fileType: finderInfo.fileType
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
