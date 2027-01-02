// AFPIconFetcher.swift
// AFPProtocol
//
// Shared icon fetching logic for Classic Mac AFP file icons.
// Used by both the CLI (IconDisplay) and the GUI (IconTextureCache).
//
// Handles:
// - Custom folder icons from Icon\r file resource fork
// - Custom file icons from file resource fork (ID -16455)
// - Desktop Database icon lookup by type/creator
// - Resource fork streaming for efficient network access

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import ClassicMacFormats

/// Result of fetching icon data from an AFP server
public struct AFPIconData: Sendable {
    public let data: Data
    public let type: String      // e.g., "ICN#", "icl8", "ics8"
    public let maskData: Data?   // Mask from companion B&W icon
}

/// Fetches Classic Mac icons from AFP servers.
///
/// Supports three icon sources:
/// 1. Custom icons (hasCustomIcon flag) — from resource fork ID -16455
/// 2. Folder icons — from Icon\r file inside the folder
/// 3. Desktop Database — by type/creator codes
public enum AFPIconFetcher {

    /// Custom icon resource ID (set via Get Info in Finder)
    public static let customIconID: Int16 = -16455

    /// Default icon type preference (best quality first)
    public static let defaultIconTypes: [ClassicMacFormats.FourCharCode] = [
        ClassicMacFormats.FourCharCode("icl8"),  // 32x32 8-bit color (best)
        ClassicMacFormats.FourCharCode("icl4"),  // 32x32 4-bit color
        ClassicMacFormats.FourCharCode("ICN#"),  // 32x32 1-bit with mask
        ClassicMacFormats.FourCharCode("ics8"),  // 16x16 8-bit color
        ClassicMacFormats.FourCharCode("ics4"),  // 16x16 4-bit color
        ClassicMacFormats.FourCharCode("ics#"),  // 16x16 1-bit with mask
    ]

    /// Color icon types that need a mask from the companion B&W icon
    private static let colorIconTypes: Set<String> = ["ics4", "ics8", "icl4", "icl8"]

    /// Map color icon type to its mask type
    private static func maskTypeForColorIcon(_ type: String) -> ClassicMacFormats.FourCharCode? {
        switch type {
        case "ics4", "ics8": return ClassicMacFormats.FourCharCode("ics#")
        case "icl4", "icl8": return ClassicMacFormats.FourCharCode("ICN#")
        default: return nil
        }
    }

    // MARK: - High-Level API

    /// Fetch the best available icon for any AFP file/folder item.
    ///
    /// Checks in order:
    /// 1. Custom icon from resource fork (if hasCustomIcon flag set)
    /// 2. Desktop Database lookup by type/creator (files only)
    ///
    /// - Returns: Parsed icon as MacIcon (RGBA), or nil
    public static func fetchIcon(
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        item: AFPFileInfo,
        dtRefNum: UInt16? = nil
    ) async -> MacIconParser.MacIcon? {
        // 1. Custom icon (from resource fork)
        if let fi = item.finderInfo, fi.finderFlags.contains(.hasCustomIcon) {
            if let iconData = try? await fetchCustomIcon(
                client: client, volumeID: volumeID, directoryID: directoryID, item: item
            ) {
                if let icon = MacIconParser.parseIcon(data: iconData.data, type: iconData.type, maskData: iconData.maskData) {
                    return icon
                }
            }
        }

        // 2. Desktop Database (files only — folders don't have type/creator)
        if !item.isDirectory, let fi = item.finderInfo, let dtRef = dtRefNum {
            if fi.fileType.value != 0 && fi.creator.value != 0 {
                if let iconData = await fetchFromDesktopDB(
                    client: client, dtRefNum: dtRef, creator: fi.creator, fileType: fi.fileType
                ) {
                    if let icon = MacIconParser.parseIcon(data: iconData.data, type: iconData.type, maskData: iconData.maskData) {
                        return icon
                    }
                }
            }
        }

        return nil
    }

    // MARK: - Custom Icon Fetching

    /// Fetch custom icon from an item's resource fork or Icon\r file
    public static func fetchCustomIcon(
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        item: AFPFileInfo
    ) async throws -> AFPIconData? {
        if item.isDirectory {
            return try await fetchFolderIconData(
                client: client, volumeID: volumeID,
                folderNodeID: item.nodeID, iconTypes: defaultIconTypes
            )
        } else {
            return try await fetchFileIconData(
                client: client, volumeID: volumeID,
                directoryID: directoryID, fileName: item.name,
                iconTypes: defaultIconTypes, preferredID: customIconID
            )
        }
    }

    /// Fetch icon data from a file's resource fork
    public static func fetchFileIconData(
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        fileName: String,
        iconTypes: [ClassicMacFormats.FourCharCode],
        preferredID: Int16? = nil
    ) async throws -> AFPIconData? {
        let forkRef = try await client.openFork(
            volumeID: volumeID,
            directoryID: directoryID,
            path: fileName,
            resourceFork: true,
            accessMode: .readOnly
        )
        do {
            let result = try await readIconFromFork(client: client, forkRef: forkRef,
                                                     iconTypes: iconTypes, preferredID: preferredID)
            try? await client.closeFork(forkRef)
            return result
        } catch {
            try? await client.closeFork(forkRef)
            throw error
        }
    }

    /// Fetch icon data from a folder's "Icon\r" file
    public static func fetchFolderIconData(
        client: AFPClient,
        volumeID: UInt16,
        folderNodeID: UInt32,
        iconTypes: [ClassicMacFormats.FourCharCode]
    ) async throws -> AFPIconData? {
        let iconFileName = "Icon\r"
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
            return nil  // No Icon\r file — normal for folders without custom icons
        }
        do {
            let result = try await readIconFromFork(client: client, forkRef: forkRef,
                                                     iconTypes: iconTypes, preferredID: customIconID)
            try? await client.closeFork(forkRef)
            return result
        } catch {
            try? await client.closeFork(forkRef)
            throw error
        }
    }

    // MARK: - Desktop Database Lookup

    /// The FPGetIcon type codes (*Inside AppleTalk, 2nd Ed.*, Ch. 13) of the 32×32 and 16×16 icons, best
    /// quality first, each with the code of the 1-bit icon that holds its mask.
    private static let largeDesktopIcons: [(code: UInt8, type: String, mask: UInt8?)] = [
        (3, "icl8", 1), (2, "icl4", 1), (1, "ICN#", nil),
    ]
    private static let smallDesktopIcons: [(code: UInt8, type: String, mask: UInt8?)] = [
        (6, "ics8", 4), (5, "ics4", 4), (4, "ics#", nil),
    ]

    /// Fetch icon from Desktop Database by type/creator
    ///
    /// - Parameter includeSmallIcons: Also ask for a 16×16 icon if there is no 32×32 one. That costs three more
    ///   requests for every type and creator without an icon.
    public static func fetchFromDesktopDB(
        client: AFPClient,
        dtRefNum: UInt16,
        creator: ClassicMacFormats.FourCharCode,
        fileType: ClassicMacFormats.FourCharCode,
        includeSmallIcons: Bool = false
    ) async -> AFPIconData? {
        for icon in largeDesktopIcons + (includeSmallIcons ? smallDesktopIcons : []) {
            guard let data = try? await client.getIcon(
                dtRefNum: dtRefNum, creator: creator, fileType: fileType, iconType: icon.code
            ) else { continue }

            var maskData: Data? = nil
            if let mask = icon.mask {
                maskData = try? await client.getIcon(
                    dtRefNum: dtRefNum, creator: creator, fileType: fileType, iconType: mask
                )
            }

            // Verify it parses
            if MacIconParser.parseIcon(data: data, type: icon.type, maskData: maskData) != nil {
                return AFPIconData(data: data, type: icon.type, maskData: maskData)
            }
        }
        return nil
    }

    // MARK: - Resource Fork Reading

    /// Read icon data from an open resource fork using StreamingResourceFork
    private static func readIconFromFork(
        client: AFPClient,
        forkRef: UInt16,
        iconTypes: [ClassicMacFormats.FourCharCode],
        preferredID: Int16? = nil
    ) async throws -> AFPIconData? {
        let streamer = StreamingResourceFork { @Sendable offset, length in
            try await client.read(forkRefNum: forkRef, offset: offset, length: length)
        }

        let map: ResourceMap
        do {
            map = try await streamer.readResourceMap()
        } catch {
            return nil
        }

        let iconEntries = map.resources(ofTypes: iconTypes)
        guard !iconEntries.isEmpty else { return nil }

        var entriesByType: [String: [ResourceEntry]] = [:]
        for entry in iconEntries {
            entriesByType[entry.type.stringValue, default: []].append(entry)
        }

        for iconType in iconTypes {
            let typeStr = iconType.stringValue
            guard let matching = entriesByType[typeStr], !matching.isEmpty else { continue }

            let entry: ResourceEntry?
            if let prefID = preferredID, prefID == customIconID {
                entry = matching.first { $0.id == prefID }
            } else {
                entry = matching.min { $0.id < $1.id }
            }

            guard let selectedEntry = entry else { continue }

            let iconData: Data
            do {
                iconData = try await streamer.readResource(selectedEntry)
            } catch {
                continue
            }

            var maskData: Data? = nil
            if colorIconTypes.contains(typeStr),
               let maskType = maskTypeForColorIcon(typeStr) {
                let maskTypeStr = maskType.stringValue
                if let maskEntries = entriesByType[maskTypeStr] {
                    if let maskEntry = maskEntries.first(where: { $0.id == selectedEntry.id }) {
                        maskData = try? await streamer.readResource(maskEntry)
                    }
                }
            }

            if MacIconParser.parseIcon(data: iconData, type: typeStr, maskData: maskData) != nil {
                return AFPIconData(data: iconData, type: typeStr, maskData: maskData)
            }
        }

        return nil
    }
}
