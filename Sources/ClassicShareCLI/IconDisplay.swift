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

    // MARK: - BNDL/FREF Parsing for Application Icons

    /// Parse BNDL resource to get ICN# local-ID to resource-ID mappings
    /// BNDL format:
    ///   - 4 bytes: signature (creator code)
    ///   - 2 bytes: signature resource ID (always 0)
    ///   - 2 bytes: array count (number of type arrays)
    ///   - For each type array:
    ///     - 4 bytes: resource type ('ICN#' or 'FREF')
    ///     - 2 bytes: count minus 1
    ///     - For each entry: 2 bytes local ID, 2 bytes resource ID
    private static func parseICNMappingsFromBNDL(_ data: Data) -> [Int16: Int16]? {
        guard data.count >= 8 else { return nil }

        // Skip signature (4 bytes) and signature resource ID (2 bytes)
        var offset = 6

        // Read array count
        guard offset + 2 <= data.count else { return nil }
        let arrayCount = Int(data.readBigEndianUInt16(at: offset))
        offset += 2

        // Look for ICN# array
        for _ in 0..<arrayCount {
            guard offset + 6 <= data.count else { return nil }

            let typeCode = String(bytes: data[offset..<offset+4], encoding: .macOSRoman) ?? ""
            offset += 4

            let countMinus1 = Int(data.readBigEndianUInt16(at: offset))
            offset += 2

            let entryCount = countMinus1 + 1

            if typeCode == "ICN#" {
                // Found ICN# mappings - parse them
                var mappings: [Int16: Int16] = [:]
                for _ in 0..<entryCount {
                    guard offset + 4 <= data.count else { return mappings }
                    let localID = Int16(bitPattern: data.readBigEndianUInt16(at: offset))
                    let resourceID = Int16(bitPattern: data.readBigEndianUInt16(at: offset + 2))
                    mappings[localID] = resourceID
                    offset += 4
                }
                return mappings
            } else {
                // Skip this array's entries
                offset += entryCount * 4
            }
        }

        return nil
    }

    /// Parse FREF resource to get file type and local ID
    /// FREF format:
    ///   - 4 bytes: file type (e.g., 'APPL')
    ///   - 2 bytes: local ID
    ///   - 1 byte: empty string length (always 0)
    private static func parseFREF(_ data: Data) -> (fileType: String, localID: Int16)? {
        guard data.count >= 6 else { return nil }

        let fileType = String(bytes: data[0..<4], encoding: .macOSRoman) ?? ""
        let localID = Int16(bitPattern: data.readBigEndianUInt16(at: 4))

        return (fileType, localID)
    }

    /// Find the icon resource ID for an application by parsing BNDL and FREF resources
    private static func findAppIconID(
        client: AFPClient,
        forkRef: UInt16,
        header: ResourceFork.Header,
        mapData: Data
    ) async throws -> Int16? {
        // Find BNDL and FREF resources
        let bndlType = Utilities.FourCharCode("BNDL")
        let frefType = Utilities.FourCharCode("FREF")

        let bndlLocations = ResourceFork.findResourceLocations(
            header: header,
            mapData: mapData,
            types: [bndlType],
            ids: nil
        )

        let frefLocations = ResourceFork.findResourceLocations(
            header: header,
            mapData: mapData,
            types: [frefType],
            ids: nil
        )

        // First, find the FREF for 'APPL' to get the local ID
        var applLocalID: Int16? = nil
        for frefLoc in frefLocations {
            let frefRaw = try await client.read(
                forkRefNum: forkRef,
                offset: Int32(frefLoc.dataOffset),
                length: 16
            )
            guard frefRaw.count >= 4 else { continue }
            let frefLength = Int(frefRaw.readBigEndianUInt32(at: 0))
            guard frefLength >= 6, frefRaw.count >= 4 + frefLength else { continue }
            let frefData = frefRaw.subdata(in: 4..<(4 + frefLength))

            if let parsed = parseFREF(frefData), parsed.fileType == "APPL" {
                applLocalID = parsed.localID
                break
            }
        }

        guard let localID = applLocalID else { return nil }

        // If BNDL exists, use it to map local ID to resource ID
        if let bndlLoc = bndlLocations.first {
            let bndlRaw = try await client.read(
                forkRefNum: forkRef,
                offset: Int32(bndlLoc.dataOffset),
                length: 512
            )
            if bndlRaw.count >= 4 {
                let bndlLength = Int(bndlRaw.readBigEndianUInt32(at: 0))
                if bndlLength > 0, bndlRaw.count >= 4 + bndlLength {
                    let bndlData = bndlRaw.subdata(in: 4..<(4 + bndlLength))
                    if let icnMappings = parseICNMappingsFromBNDL(bndlData),
                       let resourceID = icnMappings[localID] {
                        return resourceID
                    }
                }
            }
        }

        // No BNDL or mapping not found
        // Some apps store colored icons at different IDs than the FREF suggests
        // In this case, return nil to trigger offset-based fallback in the caller
        return nil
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
    /// Optimized to read 4KB upfront to minimize round trips. Most icon resource forks
    /// fit within 4KB (header + map + icon data). Falls back to additional reads only
    /// if needed.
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
        // Read 4KB upfront - covers header, map, and icon data for most files
        let initialReadSize: Int32 = 4096
        let buffer = try await client.read(forkRefNum: forkRef, offset: 0, length: initialReadSize)

        guard buffer.count >= 16 else { return nil }

        // Parse header from buffer
        let headerData = buffer.prefix(16)
        guard let header = ResourceFork.Header.parse(Data(headerData)) else {
            return nil
        }

        // Check if map is within our buffer
        let mapEnd = Int(header.mapOffset) + Int(header.mapLength)
        let mapData: Data
        if mapEnd <= buffer.count {
            // Map is in buffer
            let mapStart = Int(header.mapOffset)
            mapData = buffer.subdata(in: mapStart..<mapEnd)
        } else {
            // Map extends beyond buffer - need additional read
            mapData = try await client.read(
                forkRefNum: forkRef,
                offset: Int32(header.mapOffset),
                length: Int32(header.mapLength)
            )
        }

        // Determine the icon resource ID to use
        var effectiveID: Int16? = preferredID
        if preferredID == 0 {
            // APPL file - parse BNDL/FREF to find correct icon ID
            if let appIconID = try? await findAppIconID(
                client: client,
                forkRef: forkRef,
                header: header,
                mapData: mapData
            ) {
                effectiveID = appIconID
            } else {
                // No BNDL found - default to ID 128 (standard app icon)
                effectiveID = 128
            }
        }

        // Find icon resource locations - get all icons first
        let allLocations = ResourceFork.findResourceLocations(
            header: header,
            mapData: mapData,
            types: iconTypes,
            ids: nil
        )

        // Build list of icons to try: each type in preference order
        var iconsToTry: [ResourceFork.ResourceLocation] = []
        for iconType in iconTypes {
            let matching = allLocations.filter { $0.type == iconType }
            if matching.isEmpty { continue }

            if let prefID = effectiveID, prefID != 0 {
                // Try specific ID (from BNDL parsing, default 128, or -16455 for custom icons)
                if let loc = matching.first(where: { $0.id == prefID }) {
                    iconsToTry.append(loc)
                } else {
                    // Preferred ID not found - fall back to lowest ID
                    if let loc = matching.min(by: { $0.id < $1.id }) {
                        iconsToTry.append(loc)
                    }
                }
            } else {
                // No preferred ID - use lowest ID (most likely to be the main icon)
                if let loc = matching.min(by: { $0.id < $1.id }) {
                    iconsToTry.append(loc)
                }
            }
        }

        guard !iconsToTry.isEmpty else {
            return nil
        }

        // Try to read each icon type until one works
        for location in iconsToTry {
            let iconStart = Int(location.dataOffset)
            let iconReadSize = 1104  // 4 byte length + max icon size
            let iconEnd = iconStart + iconReadSize

            let iconData: Data
            if iconEnd <= buffer.count {
                // Icon data is in buffer
                iconData = buffer.subdata(in: iconStart..<min(iconEnd, buffer.count))
            } else if iconStart < buffer.count {
                // Partial overlap - use what we have from buffer, may be enough
                iconData = buffer.subdata(in: iconStart..<buffer.count)
            } else {
                // Icon data beyond buffer - need additional read
                iconData = try await client.read(
                    forkRefNum: forkRef,
                    offset: Int32(location.dataOffset),
                    length: Int32(iconReadSize)
                )
            }

            guard iconData.count >= 4 else { continue }

            let resourceLength = Int(iconData.readBigEndianUInt32(at: 0))
            guard resourceLength > 0, resourceLength <= 1100,
                  iconData.count >= 4 + resourceLength else { continue }

            let resourceData = iconData.subdata(in: 4..<(4 + resourceLength))
            let iconTypeStr = location.type.stringValue

            // For color icons, try to fetch the mask from the companion B&W icon
            var maskData: Data? = nil
            if colorIconTypes.contains(iconTypeStr),
               let maskType = maskTypeForColorIcon(iconTypeStr) {
                // Look for the mask resource with matching ID
                let maskLocations = ResourceFork.findResourceLocations(
                    header: header,
                    mapData: mapData,
                    types: [maskType],
                    ids: [location.id]
                )

                if let maskLocation = maskLocations.first {
                    let maskStart = Int(maskLocation.dataOffset)
                    let maskReadSize = 260  // 4 byte length + max mask size (256 for ICN#)
                    let maskEnd = maskStart + maskReadSize

                    let rawMaskData: Data
                    if maskEnd <= buffer.count {
                        rawMaskData = buffer.subdata(in: maskStart..<min(maskEnd, buffer.count))
                    } else if maskStart < buffer.count {
                        rawMaskData = buffer.subdata(in: maskStart..<buffer.count)
                    } else {
                        rawMaskData = try await client.read(
                            forkRefNum: forkRef,
                            offset: Int32(maskLocation.dataOffset),
                            length: Int32(maskReadSize)
                        )
                    }

                    if rawMaskData.count >= 4 {
                        let maskLength = Int(rawMaskData.readBigEndianUInt32(at: 0))
                        if maskLength > 0, maskLength <= 256,
                           rawMaskData.count >= 4 + maskLength {
                            maskData = rawMaskData.subdata(in: 4..<(4 + maskLength))
                        }
                    }
                }
            }

            return IconData(data: resourceData, type: iconTypeStr, maskData: maskData)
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
                // Files: check for hasCustomIcon or APPL type
                guard let finderInfo = item.finderInfo,
                      item.resourceForkLength > 64 else {
                    continue
                }

                let hasCustomIcon = finderInfo.finderFlags.contains(.hasCustomIcon)
                let isApp = finderInfo.fileType.stringValue == "APPL"

                if hasCustomIcon {
                    // Custom icon set via Get Info uses ID -16455
                    iconCandidates.append((index: index, name: item.name, isFolder: false, nodeID: item.nodeID, preferredID: customIconID))
                } else if isApp {
                    // Application icons - don't specify ID, let it pick first by offset
                    // (proper solution would parse BNDL to find correct ID)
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
