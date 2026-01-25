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

        return try await readIconFromFork(client: client, forkRef: forkRef, iconTypes: iconTypes, preferredID: preferredID)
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
            // No Icon\r file or can't access it
            return nil
        }

        defer {
            Task {
                try? await client.closeFork(forkRef)
            }
        }

        // Folder custom icons always use ID -16455
        return try await readIconFromFork(client: client, forkRef: forkRef, iconTypes: iconTypes, preferredID: customIconID)
    }

    /// Read icon data from an already-opened resource fork
    ///
    /// Reads the resource fork and uses ResourceFork.parse() which automatically
    /// handles compressed resources.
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
        // Read enough to cover most icon resource forks
        // Start with 8KB - if fork is larger, we'll read more
        let initialReadSize: Int32 = 8192
        var buffer = try await client.read(forkRefNum: forkRef, offset: 0, length: initialReadSize)

        guard buffer.count >= 16 else { return nil }

        // Check if we need to read more (resource fork larger than initial read)
        let header = ResourceFork.Header.parse(buffer)
        if let header = header {
            let totalSize = max(
                header.dataOffset + header.dataLength,
                header.mapOffset + header.mapLength
            )
            if totalSize > buffer.count {
                // Need to read the full fork
                buffer = try await client.read(forkRefNum: forkRef, offset: 0, length: Int32(totalSize))
            }
        }

        // Parse all resources (automatically decompresses compressed ones)
        guard let resources = ResourceFork.parse(buffer) else {
            return nil
        }

        // Build lookup by type
        var resourcesByType: [String: [ResourceFork.Resource]] = [:]
        for resource in resources {
            let typeStr = resource.type.stringValue
            resourcesByType[typeStr, default: []].append(resource)
        }

        // Try each icon type in preference order
        for iconType in iconTypes {
            let typeStr = iconType.stringValue
            guard let matching = resourcesByType[typeStr], !matching.isEmpty else {
                continue
            }

            // Select resource by ID preference
            let resource: ResourceFork.Resource?
            if let prefID = preferredID, prefID == customIconID {
                // Custom icon - must be exactly ID -16455
                resource = matching.first { $0.id == prefID }
            } else {
                // App or default - use lowest ID (typically 128)
                resource = matching.min { $0.id < $1.id }
            }

            guard let res = resource else { continue }

            // For color icons, get the mask from companion B&W icon
            var maskData: Data? = nil
            if colorIconTypes.contains(typeStr),
               let maskType = maskTypeForColorIcon(typeStr) {
                let maskTypeStr = maskType.stringValue
                if let maskResources = resourcesByType[maskTypeStr] {
                    // Find mask with matching ID
                    if let maskRes = maskResources.first(where: { $0.id == res.id }) {
                        maskData = maskRes.data
                    }
                }
            }

            // Verify the icon can be parsed
            if MacIconParser.parseIcon(data: res.data, type: typeStr, maskData: maskData) != nil {
                return IconData(data: res.data, type: typeStr, maskData: maskData)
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
        // - Files with hasCustomIcon flag (custom icon in file's resource fork, ID -16455)
        // - Applications (APPL type - have built-in icons in resource fork, ID 128)
        // - Folders with hasCustomIcon flag (custom icon in folder's Icon\r file, ID -16455)
        var iconCandidates: [(index: Int, name: String, isFolder: Bool, nodeID: UInt32, preferredID: Int16)] = []

        for (index, item) in items.enumerated() {
            if item.isDirectory {
                // Folders: check for hasCustomIcon flag
                if let finderInfo = item.finderInfo,
                   finderInfo.finderFlags.contains(.hasCustomIcon) {
                    iconCandidates.append((index: index, name: item.name, isFolder: true, nodeID: item.nodeID, preferredID: customIconID))
                }
            } else {
                // Files: check for hasCustomIcon or any file with a substantial resource fork
                // Many file types (APPL, INIT, cdev, dbgr, etc.) have icons in their resource fork
                guard let finderInfo = item.finderInfo,
                      item.resourceForkLength > 256 else {  // Need at least header + some resources
                    continue
                }

                let hasCustomIcon = finderInfo.finderFlags.contains(.hasCustomIcon)

                if hasCustomIcon {
                    // Custom icon set via Get Info uses ID -16455
                    iconCandidates.append((index: index, name: item.name, isFolder: false, nodeID: item.nodeID, preferredID: customIconID))
                } else {
                    // Try to find any icon resources - don't specify ID, let it pick by lowest ID
                    iconCandidates.append((index: index, name: item.name, isFolder: false, nodeID: item.nodeID, preferredID: 0))
                }
            }
        }

        guard !iconCandidates.isEmpty else {
            return
        }

        // Icon type preference: always prefer larger icons (32x32) with highest color depth
        // Larger icons have more detail and scale down better than small icons scale up
        // Color depth priority: 8-bit → 4-bit → 1-bit
        let iconTypes: [Utilities.FourCharCode] = [
            Utilities.FourCharCode("icl8"),  // 32x32 8-bit color (best)
            Utilities.FourCharCode("icl4"),  // 32x32 4-bit color
            Utilities.FourCharCode("ICN#"),  // 32x32 1-bit with mask
            Utilities.FourCharCode("ics8"),  // 16x16 8-bit color (fallback)
            Utilities.FourCharCode("ics4"),  // 16x16 4-bit color
            Utilities.FourCharCode("ics#"),  // 16x16 1-bit with mask
        ]

        // Spawn all icon fetches - ASPClient serializes commands internally for AppleTalk
        await withTaskGroup(of: (Int, String?).self) { group in
            for candidate in iconCandidates {
                group.addTask {
                    do {
                        let iconData: IconData?
                        if candidate.isFolder {
                            // Use nodeID directly - no need to re-lookup folder info
                            iconData = try await fetchFolderIconData(
                                client: client,
                                volumeID: volumeID,
                                folderNodeID: candidate.nodeID,
                                iconTypes: iconTypes
                            )
                        } else {
                            iconData = try await fetchFileIconData(
                                client: client,
                                volumeID: volumeID,
                                directoryID: directoryID,
                                fileName: candidate.name,
                                iconTypes: iconTypes,
                                preferredID: candidate.preferredID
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
