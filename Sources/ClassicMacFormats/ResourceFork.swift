// ResourceFork.swift
// ClassicMacFormats
//
// Parser for Classic Mac resource fork format

import BinaryParsing
#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

/// Parser for Classic Mac resource fork format
///
/// Resource Fork Layout:
/// - Header (16 bytes at offset 0):
///   - dataOffset: UInt32 (offset to resource data area)
///   - mapOffset: UInt32 (offset to resource map)
///   - dataLength: UInt32 (length of resource data)
///   - mapLength: UInt32 (length of resource map)
///
/// - Resource Data Area (starts at dataOffset):
///   - Each resource data entry: length (4 bytes) + data (variable)
///
/// - Resource Map (starts at mapOffset):
///   - Header copy (16 bytes, reserved)
///   - Next map handle (4 bytes, reserved)
///   - File ref (2 bytes, reserved)
///   - Attributes (2 bytes)
///   - Type list offset (2 bytes, relative to map)
///   - Name list offset (2 bytes, relative to map)
///   - Type count - 1 (2 bytes)
///   - Type list entries...
///   - Reference list entries...
///   - Name list entries...
public enum ResourceFork {

    /// Maximum total resource entries parsed from a single resource fork (Classic Mac Resource Manager cap)
    public static let maxTotalResources: Int = 65_535

    /// Maximum resource map or individual resource size for streaming reads (16 MiB)
    public static let maxStreamingSize: Int = 16 * 1024 * 1024

    /// Largest resource fork that is read whole. Offsets of resource data have 24 bits (*Inside
    /// Macintosh: More Macintosh Toolbox*, Resource Manager, "Resource File Format"), so the data
    /// ends near 16 MB, with the map usually after it.
    public static let maxForkSize: Int = 2 * maxStreamingSize

    /// Maximum total bytes expanded from compressed resources (`0xA89F6572`) in one ``parse(_:)`` call.
    ///
    /// Reference entries hold 24-bit data offsets (*Inside Macintosh: More Macintosh Toolbox*, Chapter 1
    /// "Resource Manager", "Resource File Format"), so a fork addresses at most 16 MB of resource data.
    /// 64 MiB allows every byte of the largest possible fork to expand four times over; the `dcmp`
    /// formats target roughly 2:1.
    static let maxTotalDecompressedSize: Int = 64 * 1024 * 1024

    /// Minimum allowance for resource bytes copied out of one fork (see ``parse(_:)``).
    static let minCopiedDataAllowance: Int = 64 * 1024 * 1024

    /// A parsed resource entry
    public struct Resource: Sendable {
        public let type: FourCharCode
        public let id: Int16
        public let name: String?
        public let data: Data

        public init(type: FourCharCode, id: Int16, name: String?, data: Data) {
            self.type = type
            self.id = id
            self.name = name
            self.data = data
        }
    }

    /// Parse a resource fork and return all resources (slice-safe, bounded)
    ///
    /// Several reference entries may point at the same data. That data is copied and decompressed
    /// once and then shared. Total work is also bounded, because a hostile map can aim thousands of
    /// entries at overlapping data:
    /// - Entries that would copy more than `max(dataLength, minCopiedDataAllowance)` bytes in total are
    ///   skipped. Resource data entries do not overlap in a well-formed fork, so their sum never
    ///   exceeds `dataLength`.
    /// - Compressed resources past ``maxTotalDecompressedSize`` are returned still compressed, as
    ///   happens for any resource whose decompression fails.
    public static func parse(_ data: Data) -> [Resource]? {
        guard data.count >= 16 else { return nil }

        // Read header
        let dataOffset = data.readLength(at: 0)
        let mapOffset = data.readLength(at: 4)
        let dataLength = data.readLength(at: 8)
        let mapLength = data.readLength(at: 12)

        // Validate offsets (overflow-safe)
        guard dataOffset >= 0, dataLength >= 0,
              mapOffset >= 0, mapLength >= 30,
              dataOffset <= data.count, dataLength <= data.count - dataOffset,
              mapOffset <= data.count, mapLength <= data.count - mapOffset else {
            return nil
        }

        let mapEnd = mapOffset + mapLength
        let dataEnd = dataOffset + dataLength

        // Parse resource map
        let typeListOffset = Int(data.readUInt16(at: mapOffset + 24))
        let nameListOffset = Int(data.readUInt16(at: mapOffset + 26))

        // Validate type list offset lies within the map
        guard typeListOffset <= mapLength - 2 else { return nil }

        // Type count is stored as count - 1; 0xFFFF (-1) represents a valid empty resource fork (0 types)
        let rawTypeCount = data.readUInt16(at: mapOffset + typeListOffset)
        if rawTypeCount == 0xFFFF {
            return []
        }
        let typeCount = Int(rawTypeCount) + 1
        guard typeCount > 0 && typeCount < 10_000 else { return nil }

        var resources: [Resource] = []
        let typeListStart = mapOffset + typeListOffset + 2
        // Extracted data by offset, so entries that share data also share its storage.
        var extractedData: [Int: Data] = [:]
        var copyAllowance = max(dataLength, minCopiedDataAllowance)
        var decompressionAllowance = maxTotalDecompressedSize
        var examinedReferences = 0

        for typeIndex in 0..<typeCount {
            let typeEntryOffset = typeListStart + (typeIndex * 8)
            guard typeEntryOffset <= mapEnd - 8 else { break }

            // Type entry: type (4) + count-1 (2) + refListOffset (2)
            guard let typeData = data.safeSubdata(offset: typeEntryOffset, length: 4),
                  let typeCode = FourCharCode(parsing: typeData) else { break }
            let resourceCount = Int(data.readUInt16(at: typeEntryOffset + 4)) + 1
            let refListOffset = Int(data.readUInt16(at: typeEntryOffset + 6))

            // Reference list for this type starts at mapOffset + typeListOffset + refListOffset
            let refListStart = mapOffset + typeListOffset + refListOffset
            guard refListStart >= mapOffset && refListStart <= mapEnd else { continue }

            for refIndex in 0..<resourceCount {
                // Count every entry examined, not only those returned: types may share one reference
                // list, so entries with bad data offsets could otherwise be revisited without limit.
                guard examinedReferences < maxTotalResources else { return resources }
                examinedReferences += 1

                let refEntryOffset = refListStart + (refIndex * 12)
                guard refEntryOffset <= mapEnd - 12 else { break }

                // Reference entry: id (2) + nameOffset (2) + attributes+dataOffset (4) + handle (4)
                let resourceID = Int16(bitPattern: data.readUInt16(at: refEntryOffset))
                let nameOffset = Int(data.readUInt16(at: refEntryOffset + 2))

                // Extract 24-bit data offset (relative to resource data area)
                let attrAndOffset = data.readUInt32(at: refEntryOffset + 4)
                let resourceDataOffset = Int(attrAndOffset & 0x00FFFFFF)

                // Get resource name if present (MacRoman cross-platform)
                var resourceName: String? = nil
                if nameOffset != 0xFFFF {
                    let nameStart = mapOffset + nameListOffset + nameOffset
                    if nameStart >= mapOffset && nameStart < mapEnd,
                       let nameLengthByte = data.byte(at: nameStart) {
                        let nameLength = Int(nameLengthByte)
                        if nameStart + 1 + nameLength <= mapEnd,
                           let nameData = data.safeSubdata(offset: nameStart + 1, length: nameLength) {
                            resourceName = MacRomanCodec.decode(nameData)
                        }
                    }
                }

                // Get resource data within data area bounds
                let absoluteDataOffset = dataOffset + resourceDataOffset
                guard absoluteDataOffset >= dataOffset, absoluteDataOffset <= dataEnd - 4 else { continue }

                let resourceData: Data
                if let shared = extractedData[absoluteDataOffset] {
                    resourceData = shared
                } else {
                    let resourceLength = data.readLength(at: absoluteDataOffset)
                    let resourceDataStart = absoluteDataOffset + 4
                    guard resourceLength >= 0,
                          resourceLength <= dataEnd - resourceDataStart,
                          resourceLength <= copyAllowance,
                          var extracted = data.safeSubdata(offset: resourceDataStart, length: resourceLength) else {
                        continue
                    }
                    copyAllowance -= resourceLength

                    // Automatically decompress compressed resources (without stdout print spam).
                    // The declared size is charged before decompressing, whether or not that succeeds.
                    if let header = ResourceDecompression.parseHeader(extracted),
                       header.decompressedSize <= decompressionAllowance {
                        decompressionAllowance -= header.decompressedSize
                        if let decompressed = ResourceDecompression.decompress(extracted) {
                            extracted = decompressed
                        }
                    }
                    extractedData[absoluteDataOffset] = extracted
                    resourceData = extracted
                }

                resources.append(Resource(
                    type: typeCode,
                    id: resourceID,
                    name: resourceName,
                    data: resourceData
                ))
            }
        }

        return resources
    }

    /// Get a specific resource by type and ID
    public static func getResource(from data: Data, type: FourCharCode, id: Int16) -> Data? {
        guard let resources = parse(data) else { return nil }
        return resources.first { $0.type == type && $0.id == id }?.data
    }

    /// Get a specific resource by type code string and ID
    public static func getResource(from data: Data, type: String, id: Int16) -> Data? {
        return getResource(from: data, type: FourCharCode(type), id: id)
    }

    /// Get all resources of a specific type
    public static func getResources(from data: Data, type: FourCharCode) -> [Resource] {
        guard let resources = parse(data) else { return [] }
        return resources.filter { $0.type == type }
    }

    /// Get all resources of a specific type by type code string
    public static func getResources(from data: Data, type: String) -> [Resource] {
        return getResources(from: data, type: FourCharCode(type))
    }

    // MARK: - Partial Reading Support

    /// Information about where a resource is located (for partial reading)
    public struct ResourceLocation: Sendable {
        public let type: FourCharCode
        public let id: Int16
        public let dataOffset: Int      // Absolute offset in resource fork
        public let dataLength: Int      // Length of the resource data

        public init(type: FourCharCode, id: Int16, dataOffset: Int, dataLength: Int) {
            self.type = type
            self.id = id
            self.dataOffset = dataOffset
            self.dataLength = dataLength
        }
    }

    /// Header information from a resource fork
    public struct Header: Sendable {
        public let dataOffset: Int
        public let mapOffset: Int
        public let dataLength: Int
        public let mapLength: Int

        /// Parse header from first 16 bytes of resource fork
        public static func parse(_ data: Data) -> Header? {
            guard data.count >= 16 else { return nil }
            return Header(
                dataOffset: data.readLength(at: 0),
                mapOffset: data.readLength(at: 4),
                dataLength: data.readLength(at: 8),
                mapLength: data.readLength(at: 12)
            )
        }
    }

    /// Find resource locations from header + map data (for targeted reading)
    public static func findResourceLocations(
        header: Header,
        mapData: Data,
        types: [FourCharCode]? = nil,
        ids: [Int16]? = nil
    ) -> [ResourceLocation] {
        guard mapData.count >= 30 else { return [] }

        let typeListOffset = Int(mapData.readUInt16(at: 24))
        guard typeListOffset <= mapData.count - 2 else { return [] }

        let rawTypeCount = mapData.readUInt16(at: typeListOffset)
        if rawTypeCount == 0xFFFF { return [] }
        let typeCount = Int(rawTypeCount) + 1
        guard typeCount > 0 && typeCount < 10_000 else { return [] }

        var locations: [ResourceLocation] = []
        let typeListStart = typeListOffset + 2

        for typeIndex in 0..<typeCount {
            let typeEntryOffset = typeListStart + (typeIndex * 8)
            guard typeEntryOffset <= mapData.count - 8 else { break }

            guard let typeData = mapData.safeSubdata(offset: typeEntryOffset, length: 4),
                  let typeCode = FourCharCode(parsing: typeData) else { break }

            if let types = types, !types.contains(typeCode) {
                continue
            }

            let resourceCount = Int(mapData.readUInt16(at: typeEntryOffset + 4)) + 1
            let refListOffset = Int(mapData.readUInt16(at: typeEntryOffset + 6))
            let refListStart = typeListOffset + refListOffset

            for refIndex in 0..<resourceCount {
                guard locations.count < maxTotalResources else { return locations }

                let refEntryOffset = refListStart + (refIndex * 12)
                guard refEntryOffset >= 0, refEntryOffset <= mapData.count - 12 else { break }

                let resourceID = Int16(bitPattern: mapData.readUInt16(at: refEntryOffset))
                if let ids = ids, !ids.contains(resourceID) {
                    continue
                }

                let attrAndOffset = mapData.readUInt32(at: refEntryOffset + 4)
                let relativeDataOffset = Int(attrAndOffset & 0x00FFFFFF)
                let absoluteDataOffset = header.dataOffset.saturatingAdd(relativeDataOffset)

                locations.append(ResourceLocation(
                    type: typeCode,
                    id: resourceID,
                    dataOffset: absoluteDataOffset,
                    dataLength: 0
                ))
            }
        }

        return locations
    }

    /// Parse a single resource's data (reads length prefix + data, slice-safe)
    public static func parseResourceData(_ data: Data, location: ResourceLocation) -> Data? {
        guard data.count >= 4 else { return nil }
        let length = data.readLength(at: 0)
        return data.safeSubdata(offset: 4, length: length)
    }
}

// Note: readBigEndianUInt32(at:) and readBigEndianUInt16(at:) are now in DataExtensions.swift

// MARK: - Streaming Resource Fork Parser

/// Closure type for reading data from a resource fork at a specific offset
/// Uses Int32 for offset to match AFP protocol limits (resource forks are always < 2GB)
public typealias ForkReader = @Sendable (_ offset: Int32, _ length: Int32) async throws -> Data

/// Errors that can occur during streaming resource fork parsing
public enum StreamingResourceForkError: Error, Sendable {
    case insufficientData(expected: Int, got: Int)
    case invalidHeader
    case invalidMap(reason: String)
    case resourceNotFound(type: FourCharCode, id: Int16)
    case decompressionFailed(type: FourCharCode, id: Int16, dcmpID: Int16)
}

/// A single resource entry from the resource map
public struct ResourceEntry: Sendable {
    public let type: FourCharCode
    public let id: Int16
    public let name: String?
    public let attributes: UInt8
    public let dataOffset: Int  // Absolute offset to length prefix

    public init(type: FourCharCode, id: Int16, name: String?, attributes: UInt8, dataOffset: Int) {
        self.type = type
        self.id = id
        self.name = name
        self.attributes = attributes
        self.dataOffset = dataOffset
    }
}

/// Parsed resource map with query methods
public struct ResourceMap: Sendable {
    public let attributes: UInt16
    public let entries: [ResourceEntry]

    public init(attributes: UInt16, entries: [ResourceEntry]) {
        self.attributes = attributes
        self.entries = entries
    }

    /// Get all resources of a specific type
    public func resources(ofType type: FourCharCode) -> [ResourceEntry] {
        entries.filter { $0.type == type }
    }

    /// Get all resources matching any of the given types
    public func resources(ofTypes types: [FourCharCode]) -> [ResourceEntry] {
        let typeSet = Set(types)
        return entries.filter { typeSet.contains($0.type) }
    }

    /// Find a specific resource by type and ID
    public func resource(type: FourCharCode, id: Int16) -> ResourceEntry? {
        entries.first { $0.type == type && $0.id == id }
    }
}

/// Streaming resource fork parser that reads only what's needed
///
/// Use this actor to efficiently read resources from AFP servers without
/// downloading entire resource forks. It caches the header and resource map
/// after the first read, then reads only the specific resource data needed.
///
/// Example usage:
/// ```swift
/// let streamer = StreamingResourceFork { offset, length in
///     try await client.read(forkRefNum: forkRef, offset: offset, length: length)
/// }
///
/// // Read header (16 bytes)
/// let header = try await streamer.readHeader()
///
/// // Read resource map (typically 100-500 bytes)
/// let map = try await streamer.readResourceMap()
///
/// // Find and read only the icon resources we need
/// for entry in map.resources(ofType: FourCharCode("ICN#")) {
///     let data = try await streamer.readResource(entry)
///     // Use the icon data...
/// }
/// ```
public actor StreamingResourceFork {
    private let reader: ForkReader
    private var cachedHeader: ResourceFork.Header?
    private var cachedMap: ResourceMap?

    public init(reader: @escaping ForkReader) {
        self.reader = reader
    }

    /// Read the 16-byte resource fork header (cached after first read)
    public func readHeader() async throws -> ResourceFork.Header {
        if let cached = cachedHeader {
            return cached
        }

        let data = try await reader(0, 16)
        guard data.count >= 16 else {
            throw StreamingResourceForkError.insufficientData(expected: 16, got: data.count)
        }

        guard let header = ResourceFork.Header.parse(data) else {
            throw StreamingResourceForkError.invalidHeader
        }

        cachedHeader = header
        return header
    }

    /// Read and parse the resource map (cached after first read)
    public func readResourceMap() async throws -> ResourceMap {
        if let cached = cachedMap {
            return cached
        }

        let header = try await readHeader()

        // Validate map offset and length safely before Int32 conversion
        guard header.mapLength >= 30 else {
            throw StreamingResourceForkError.invalidMap(reason: "Map too short: \(header.mapLength) bytes")
        }
        guard header.mapLength <= ResourceFork.maxStreamingSize,
              let mapOffset32 = Int32(exactly: header.mapOffset), mapOffset32 >= 0,
              let mapLength32 = Int32(exactly: header.mapLength) else {
            throw StreamingResourceForkError.invalidMap(reason: "Invalid map offset/length: offset=\(header.mapOffset), length=\(header.mapLength)")
        }

        // Read the entire resource map
        let mapData = try await reader(mapOffset32, mapLength32)
        guard mapData.count >= 30 else {
            throw StreamingResourceForkError.insufficientData(expected: 30, got: mapData.count)
        }

        let mapAttributes = mapData.readUInt16(at: 22)
        let typeListOffset = Int(mapData.readUInt16(at: 24))
        let nameListOffset = Int(mapData.readUInt16(at: 26))

        // Type count is the first 2 bytes of the type list (count-1 format; 0xFFFF = 0 types)
        guard typeListOffset <= mapData.count - 2 else {
            throw StreamingResourceForkError.invalidMap(reason: "Type list offset out of bounds")
        }
        let rawTypeCount = mapData.readUInt16(at: typeListOffset)
        if rawTypeCount == 0xFFFF {
            let emptyMap = ResourceMap(attributes: mapAttributes, entries: [])
            cachedMap = emptyMap
            return emptyMap
        }
        let typeCount = Int(rawTypeCount) + 1

        guard typeCount > 0 && typeCount < 10_000 else {
            throw StreamingResourceForkError.invalidMap(reason: "Invalid type count: \(typeCount)")
        }

        var entries: [ResourceEntry] = []
        let typeListStart = typeListOffset + 2

        for typeIndex in 0..<typeCount {
            let typeEntryOffset = typeListStart + (typeIndex * 8)
            guard typeEntryOffset <= mapData.count - 8 else { break }

            guard let typeData = mapData.safeSubdata(offset: typeEntryOffset, length: 4),
                  let typeCode = FourCharCode(parsing: typeData) else { break }
            let resourceCount = Int(mapData.readUInt16(at: typeEntryOffset + 4)) + 1
            let refListOffset = Int(mapData.readUInt16(at: typeEntryOffset + 6))
            let refListStart = typeListOffset + refListOffset

            for refIndex in 0..<resourceCount {
                guard entries.count < ResourceFork.maxTotalResources else { break }

                let refEntryOffset = refListStart + (refIndex * 12)
                guard refEntryOffset >= 0, refEntryOffset <= mapData.count - 12 else { break }

                let resourceID = Int16(bitPattern: mapData.readUInt16(at: refEntryOffset))
                let nameOffset = Int(mapData.readUInt16(at: refEntryOffset + 2))

                let attrAndOffset = mapData.readUInt32(at: refEntryOffset + 4)
                let attributes = UInt8(attrAndOffset >> 24)
                let relativeDataOffset = Int(attrAndOffset & 0x00FFFFFF)

                // Get resource name if present (MacRoman cross-platform)
                var resourceName: String? = nil
                if nameOffset != 0xFFFF {
                    let nameStart = nameListOffset + nameOffset
                    if nameStart >= 0 && nameStart < mapData.count,
                       let nameLengthByte = mapData.byte(at: nameStart) {
                        let nameLength = Int(nameLengthByte)
                        if let nameData = mapData.safeSubdata(offset: nameStart + 1, length: nameLength) {
                            resourceName = MacRomanCodec.decode(nameData)
                        }
                    }
                }

                let absoluteDataOffset = header.dataOffset.saturatingAdd(relativeDataOffset)

                entries.append(ResourceEntry(
                    type: typeCode,
                    id: resourceID,
                    name: resourceName,
                    attributes: attributes,
                    dataOffset: absoluteDataOffset
                ))
            }
        }

        let map = ResourceMap(attributes: mapAttributes, entries: entries)
        cachedMap = map
        return map
    }

    /// Read a specific resource's data
    public func readResource(_ entry: ResourceEntry, decompress: Bool = true) async throws -> Data {
        guard let lengthOffset32 = Int32(exactly: entry.dataOffset), lengthOffset32 >= 0 else {
            throw StreamingResourceForkError.invalidMap(reason: "Resource offset out of range: \(entry.dataOffset)")
        }

        // First read the 4-byte length prefix
        let lengthData = try await reader(lengthOffset32, 4)
        guard lengthData.count >= 4 else {
            throw StreamingResourceForkError.insufficientData(expected: 4, got: lengthData.count)
        }

        let resourceLength = lengthData.readLength(at: 0)

        // Handle zero-length resources
        if resourceLength == 0 {
            return Data()
        }

        guard resourceLength <= ResourceFork.maxStreamingSize,
              let payloadOffset32 = Int32(exactly: entry.dataOffset.saturatingAdd(4)), payloadOffset32 >= 0,
              let payloadLength32 = Int32(exactly: resourceLength) else {
            throw StreamingResourceForkError.invalidMap(reason: "Resource length/offset out of range: \(resourceLength)")
        }

        // Read the actual resource data
        var resourceData = try await reader(payloadOffset32, payloadLength32)
        guard resourceData.count >= resourceLength else {
            throw StreamingResourceForkError.insufficientData(expected: resourceLength, got: resourceData.count)
        }

        // Auto-decompress if needed
        if decompress && ResourceDecompression.isCompressed(resourceData) {
            if let decompressed = ResourceDecompression.decompress(resourceData) {
                resourceData = decompressed
            } else {
                // Decompression failed
                if let header = ResourceDecompression.parseHeader(resourceData) {
                    throw StreamingResourceForkError.decompressionFailed(
                        type: entry.type,
                        id: entry.id,
                        dcmpID: header.decompressorID
                    )
                } else {
                    throw StreamingResourceForkError.decompressionFailed(
                        type: entry.type,
                        id: entry.id,
                        dcmpID: -1
                    )
                }
            }
        }

        return resourceData
    }

    /// Convenience method to read a resource by type and ID
    ///
    /// - Parameters:
    ///   - type: The resource type (e.g., FourCharCode("ICN#"))
    ///   - id: The resource ID
    ///   - decompress: Whether to automatically decompress compressed resources (default: true)
    /// - Returns: The resource data
    public func readResource(type: FourCharCode, id: Int16, decompress: Bool = true) async throws -> Data {
        let map = try await readResourceMap()

        guard let entry = map.resource(type: type, id: id) else {
            throw StreamingResourceForkError.resourceNotFound(type: type, id: id)
        }

        return try await readResource(entry, decompress: decompress)
    }
}
