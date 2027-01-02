// ResourceForkInspector.swift
// AFPSession
//
// Shared streaming Classic Mac resource-fork inspector and Desktop Database
// (DTDB) query helpers returning Sendable/Codable models reused by
// AfterTalkCLI (`resdump`, `dtdb`), AfterTalkGUI, and AfterTalkMCP.
//
// Authoritative specifications:
// - Inside Macintosh: More Macintosh Toolbox (1993), Chapter 1 "Resource Manager",
//   Section "The Resource File Format" (pp. 1-121 to 1-126).
// - Inside AppleTalk, Second Edition (1990), Chapter 13 "AppleTalk Filing Protocol"
//   & AFP 2.1 Specification, Desktop Database calls (FPOpenDT, FPGetIconInfo, FPCloseDT).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import AFPProtocol
import ClassicMacFormats
import Utilities

// MARK: - Resource Fork Inspection Models

/// Summary of a Classic Mac resource fork header (`Inside Macintosh: More Macintosh Toolbox`, p. 1-122).
public struct ResourceForkHeaderSummary: Codable, Equatable, Sendable {
    public let dataOffset: UInt32
    public let mapOffset: UInt32
    public let dataLength: UInt32
    public let mapLength: UInt32

    public init(dataOffset: UInt32, mapOffset: UInt32, dataLength: UInt32, mapLength: UInt32) {
        self.dataOffset = dataOffset
        self.mapOffset = mapOffset
        self.dataLength = dataLength
        self.mapLength = mapLength
    }
}

/// Summary of a single resource entry inside a Classic Mac resource fork.
public struct ResourceEntrySummary: Codable, Equatable, Sendable {
    public let type: String
    public let id: Int16
    public let name: String?
    public let dataOffset: UInt32
    public let length: Int

    public init(type: String, id: Int16, name: String?, dataOffset: UInt32, length: Int) {
        self.type = type
        self.id = id
        self.name = name
        self.dataOffset = dataOffset
        self.length = length
    }
}

/// Full resource-map summary for a Classic Mac file's resource fork.
public struct ResourceForkListing: Codable, Equatable, Sendable {
    public let header: ResourceForkHeaderSummary
    public let totalResources: Int
    public let entries: [ResourceEntrySummary]

    public init(header: ResourceForkHeaderSummary, entries: [ResourceEntrySummary]) {
        self.header = header
        self.totalResources = entries.count
        self.entries = entries
    }
}

/// Errors thrown while inspecting a Classic Mac resource fork.
public enum ResourceForkInspectionError: Error, LocalizedError, Sendable {
    case emptyOrMissingResourceFork
    case invalidHeader
    case resourceNotFound(type: String, id: Int16)
    case resourceTooLarge(type: String, id: Int16, length: Int)
    case resourceIncomplete(type: String, id: Int16, expected: Int, received: Int)

    public var errorDescription: String? {
        switch self {
        case .emptyOrMissingResourceFork:
            return "File has no resource fork."
        case .invalidHeader:
            return "Failed to parse Classic Mac resource fork header."
        case .resourceNotFound(let type, let id):
            return "Resource '\(type)' ID \(id) not found."
        case .resourceTooLarge(let type, let id, let length):
            return "Resource '\(type)' ID \(id) has \(length) bytes, more than the \(ResourceFork.maxStreamingSize) that can be read."
        case .resourceIncomplete(let type, let id, let expected, let received):
            return "The resource fork ends inside resource '\(type)' ID \(id): \(received) of \(expected) bytes were read."
        }
    }
}

/// Shared streaming Classic Mac resource fork inspector.
///
/// Reads only the 16-byte resource header and resource map on remote AFP files
/// (avoiding downloading multi-megabyte resource forks just to enumerate types/IDs).
public enum ResourceForkInspector {
    /// Lists resource entries from an in-memory resource fork `Data` buffer.
    public static func list(from data: Data, filterType: String? = nil) throws -> ResourceForkListing {
        guard data.count >= 16, let header = ResourceFork.Header.parse(data) else {
            throw data.isEmpty ? ResourceForkInspectionError.emptyOrMissingResourceFork : ResourceForkInspectionError.invalidHeader
        }
        guard let parsed = ResourceFork.parse(data) else {
            throw ResourceForkInspectionError.invalidHeader
        }
        let filtered = parsed.filter { res in
            guard let filterType, !filterType.isEmpty else { return true }
            return res.type.stringValue == filterType
        }
        let entries = filtered.map { res in
            ResourceEntrySummary(
                type: res.type.stringValue,
                id: res.id,
                name: res.name,
                dataOffset: 0,
                length: res.data.count
            )
        }
        return ResourceForkListing(
            header: ResourceForkHeaderSummary(
                dataOffset: UInt32(header.dataOffset),
                mapOffset: UInt32(header.mapOffset),
                dataLength: UInt32(header.dataLength),
                mapLength: UInt32(header.mapLength)
            ),
            entries: entries
        )
    }

    /// Reads one resource's raw bytes from an in-memory resource fork `Data` buffer.
    public static func read(from data: Data, type: String, id: Int16) throws -> (name: String?, data: Data) {
        guard let parsed = ResourceFork.parse(data) else {
            throw data.isEmpty ? ResourceForkInspectionError.emptyOrMissingResourceFork : ResourceForkInspectionError.invalidHeader
        }
        guard let match = parsed.first(where: { $0.type.stringValue == type && $0.id == id }) else {
            throw ResourceForkInspectionError.resourceNotFound(type: type, id: id)
        }
        return (name: match.name, data: match.data)
    }

    /// Reads the header and the resource map. Both come from the file, so an offset or length that no
    /// resource fork can have is refused.
    private static func readHeaderAndMap(
        session: AFPSession,
        path: String,
        directoryID: UInt32?
    ) async throws -> (header: ResourceFork.Header, map: Data) {
        let headerData = try await session.readResourceForkRange(path, in: directoryID, offset: 0, length: 16)
        guard let header = ResourceFork.Header.parse(headerData) else {
            throw headerData.isEmpty ? ResourceForkInspectionError.emptyOrMissingResourceFork : ResourceForkInspectionError.invalidHeader
        }
        // Resource data starts at most 0xFFFFFF past `dataOffset`; with its 4-byte length it must
        // stay below 2^31 (Inside Macintosh: More Macintosh Toolbox, pp. 1-121 to 1-124).
        guard let mapOffset = Int32(exactly: header.mapOffset),
              header.mapLength <= ResourceFork.maxStreamingSize, let mapLength = Int32(exactly: header.mapLength),
              header.dataOffset <= Int(Int32.max) - 0xFF_FFFF - 4 else {
            throw ResourceForkInspectionError.invalidHeader
        }
        let map = try await session.readResourceForkRange(path, in: directoryID, offset: mapOffset, length: mapLength)
        return (header, map)
    }

    /// Streaming resource-map listing over an open ``AFPSession`` without downloading full resource payloads.
    public static func listRemote(
        session: AFPSession,
        path: String,
        directoryID: UInt32? = nil,
        filterType: String? = nil
    ) async throws -> ResourceForkListing {
        let (header, mapData) = try await readHeaderAndMap(session: session, path: path, directoryID: directoryID)
        let typeFilter: [ClassicMacFormats.FourCharCode]? = filterType.map { [ClassicMacFormats.FourCharCode($0)] }
        let locations = ResourceFork.findResourceLocations(
            header: header,
            mapData: mapData,
            types: typeFilter,
            ids: nil
        )

        var entries: [ResourceEntrySummary] = []
        entries.reserveCapacity(locations.count)
        for loc in locations {
            let lenData = try await session.readResourceForkRange(
                path,
                in: directoryID,
                offset: Int32(loc.dataOffset),
                length: 4
            )
            let length = lenData.count >= 4 ? Int(lenData.readBigEndianUInt32(at: 0)) : 0
            entries.append(ResourceEntrySummary(
                type: loc.type.stringValue,
                id: loc.id,
                name: nil,
                dataOffset: UInt32(loc.dataOffset),
                length: length
            ))
        }

        return ResourceForkListing(
            header: ResourceForkHeaderSummary(
                dataOffset: UInt32(header.dataOffset),
                mapOffset: UInt32(header.mapOffset),
                dataLength: UInt32(header.dataLength),
                mapLength: UInt32(header.mapLength)
            ),
            entries: entries
        )
    }

    /// Streaming single-resource read over an open ``AFPSession``.
    public static func readRemote(
        session: AFPSession,
        path: String,
        directoryID: UInt32? = nil,
        type: String,
        id: Int16
    ) async throws -> (dataOffset: UInt32, data: Data) {
        let (header, mapData) = try await readHeaderAndMap(session: session, path: path, directoryID: directoryID)
        let locations = ResourceFork.findResourceLocations(
            header: header,
            mapData: mapData,
            types: [ClassicMacFormats.FourCharCode(type)],
            ids: [id]
        )
        guard let loc = locations.first else {
            throw ResourceForkInspectionError.resourceNotFound(type: type, id: id)
        }
        let lenData = try await session.readResourceForkRange(path, in: directoryID, offset: Int32(loc.dataOffset), length: 4)
        guard lenData.count >= 4 else {
            throw ResourceForkInspectionError.resourceNotFound(type: type, id: id)
        }
        let length = Int(lenData.readBigEndianUInt32(at: 0))
        guard length > 0 else {
            return (UInt32(loc.dataOffset), Data())
        }
        // Like `ResourceFork` for a local file.
        guard length <= ResourceFork.maxStreamingSize else {
            throw ResourceForkInspectionError.resourceTooLarge(type: type, id: id, length: length)
        }
        let payload = try await session.readResourceForkRange(
            path,
            in: directoryID,
            offset: Int32(loc.dataOffset) + 4,
            length: Int32(length)
        )
        guard payload.count == length else {
            throw ResourceForkInspectionError.resourceIncomplete(
                type: type, id: id, expected: length, received: payload.count)
        }
        return (UInt32(loc.dataOffset), payload)
    }
}

// MARK: - Desktop Database (DTDB) Inspector

/// A single icon entry registered in an AFP volume's Desktop Database (`FPGetIconInfo`).
public struct DesktopDBIconEntry: Codable, Equatable, Sendable {
    public let creator: String
    public let fileType: String
    public let iconType: UInt8
    public let iconTypeName: String
    public let iconSize: Int

    public init(creator: String, fileType: String, iconType: UInt8, iconSize: Int) {
        self.creator = creator
        self.fileType = fileType
        self.iconType = iconType
        self.iconTypeName = DesktopDBInspector.iconTypeName(iconType)
        self.iconSize = iconSize
    }
}

/// Shared Desktop Database (`DTDB`) inspection helper over ``AFPClient``.
public enum DesktopDBInspector {
    /// Maps an AFP `FPGetIconInfo` icon type byte to its Classic Mac resource type label.
    public static func iconTypeName(_ type: UInt8) -> String {
        switch type {
        case 1: return "ICN#"
        case 2: return "icl4"
        case 3: return "icl8"
        case 4: return "ics#"
        case 5: return "ics4"
        case 6: return "ics8"
        default: return "?\(type)"
        }
    }

    /// Queries an AFP volume's Desktop Database for icon records registered under `creator` (and optional `fileType`).
    public static func queryIcons(
        client: AFPClient,
        volumeID: UInt16,
        creator: String,
        fileType: String? = nil
    ) async throws -> [DesktopDBIconEntry] {
        let creatorCode = ClassicMacFormats.FourCharCode(creator)
        let dtRef = try await client.openDT(volumeID: volumeID)
        defer { Task { try? await client.closeDT(dtRefNum: dtRef) } }

        let infos = try await client.getIconInfos(dtRefNum: dtRef, creator: creatorCode)
        let filtered = infos.filter { info in
            guard let fileType, !fileType.isEmpty else { return true }
            return info.fileType == ClassicMacFormats.FourCharCode(fileType)
        }
        return filtered
            .sorted { ($0.fileType.stringValue, $0.iconType) < ($1.fileType.stringValue, $1.iconType) }
            .map { info in
                DesktopDBIconEntry(
                    creator: creator,
                    fileType: info.fileType.stringValue,
                    iconType: info.iconType,
                    iconSize: Int(info.iconSize)
                )
            }
    }
}
