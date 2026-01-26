// ResourceFork.swift
// Utilities
//
// Parser for Classic Mac resource fork format

import Foundation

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

    /// A parsed resource entry
    public struct Resource {
        public let type: FourCharCode
        public let id: Int16
        public let name: String?
        public let data: Data
    }

    /// Parse a resource fork and return all resources
    public static func parse(_ data: Data) -> [Resource]? {
        guard data.count >= 16 else { return nil }

        // Read header
        let dataOffset = Int(data.readBigEndianUInt32(at: 0))
        let mapOffset = Int(data.readBigEndianUInt32(at: 4))
        let dataLength = Int(data.readBigEndianUInt32(at: 8))
        let mapLength = Int(data.readBigEndianUInt32(at: 12))

        // Validate offsets
        guard dataOffset + dataLength <= data.count,
              mapOffset + mapLength <= data.count,
              mapLength >= 30 else {
            return nil
        }

        // Parse resource map
        // Skip header copy (16 bytes), next map handle (4), file ref (2), attributes (2)
        // Total: 24 bytes before type list offset
        let typeListOffset = Int(data.readBigEndianUInt16(at: mapOffset + 24))
        let nameListOffset = Int(data.readBigEndianUInt16(at: mapOffset + 26))
        // Type count is the first 2 bytes of the type list (count-1 format)
        let typeCount = Int(data.readBigEndianUInt16(at: mapOffset + typeListOffset)) + 1

        guard typeCount > 0 && typeCount < 10000 else { return nil }

        var resources: [Resource] = []

        // Type list starts at mapOffset + typeListOffset + 2 (skip the count we already read)
        let typeListStart = mapOffset + typeListOffset + 2

        for typeIndex in 0..<typeCount {
            let typeEntryOffset = typeListStart + (typeIndex * 8)
            guard typeEntryOffset + 8 <= data.count else { break }

            // Type entry: type (4) + count-1 (2) + refListOffset (2)
            let typeCode = FourCharCode(data: data.subdata(in: typeEntryOffset..<(typeEntryOffset + 4)))
            let resourceCount = Int(data.readBigEndianUInt16(at: typeEntryOffset + 4)) + 1
            let refListOffset = Int(data.readBigEndianUInt16(at: typeEntryOffset + 6))

            // Reference list for this type starts at mapOffset + typeListOffset + refListOffset
            let refListStart = mapOffset + typeListOffset + refListOffset

            for refIndex in 0..<resourceCount {
                let refEntryOffset = refListStart + (refIndex * 12)
                guard refEntryOffset + 12 <= data.count else { break }

                // Reference entry: id (2) + nameOffset (2) + attributes+dataOffset (4) + handle (4)
                let resourceID = Int16(bitPattern: data.readBigEndianUInt16(at: refEntryOffset))
                let nameOffset = Int(data.readBigEndianUInt16(at: refEntryOffset + 2))

                // Data offset is in bytes 4-7, but high byte is attributes
                // Extract 24-bit data offset (relative to resource data area)
                let attrAndOffset = data.readBigEndianUInt32(at: refEntryOffset + 4)
                let resourceDataOffset = Int(attrAndOffset & 0x00FFFFFF)

                // Get resource name if present
                var resourceName: String? = nil
                if nameOffset != 0xFFFF {
                    let nameStart = mapOffset + nameListOffset + nameOffset
                    if nameStart < data.count {
                        let nameLength = Int(data[nameStart])
                        if nameStart + 1 + nameLength <= data.count {
                            let nameData = data.subdata(in: (nameStart + 1)..<(nameStart + 1 + nameLength))
                            resourceName = String(data: nameData, encoding: .macOSRoman)
                        }
                    }
                }

                // Get resource data
                let absoluteDataOffset = dataOffset + resourceDataOffset
                guard absoluteDataOffset + 4 <= data.count else { continue }

                let resourceLength = Int(data.readBigEndianUInt32(at: absoluteDataOffset))
                let resourceDataStart = absoluteDataOffset + 4
                guard resourceDataStart + resourceLength <= data.count else { continue }

                var resourceData = data.subdata(in: resourceDataStart..<(resourceDataStart + resourceLength))

                // Automatically decompress compressed resources
                if ResourceDecompression.isCompressed(resourceData) {
                    print("[ResourceFork] Found compressed \(typeCode.stringValue) ID \(resourceID), \(resourceData.count) bytes")
                    if let decompressed = ResourceDecompression.decompress(resourceData) {
                        print("[ResourceFork] Decompressed to \(decompressed.count) bytes")
                        resourceData = decompressed
                    } else {
                        // Decompression failed - log for debugging
                        // Parse header to see what decompressor was requested
                        if let header = ResourceDecompression.parseHeader(resourceData) {
                            print("[ResourceFork] Decompression FAILED for \(typeCode.stringValue) ID \(resourceID): dcmp \(header.decompressorID), expected \(header.decompressedSize) bytes")
                        } else {
                            print("[ResourceFork] Decompression FAILED for \(typeCode.stringValue) ID \(resourceID): invalid header")
                        }
                    }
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
    public struct ResourceLocation {
        public let type: FourCharCode
        public let id: Int16
        public let dataOffset: Int      // Absolute offset in resource fork
        public let dataLength: Int      // Length of the resource data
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
                dataOffset: Int(data.readBigEndianUInt32(at: 0)),
                mapOffset: Int(data.readBigEndianUInt32(at: 4)),
                dataLength: Int(data.readBigEndianUInt32(at: 8)),
                mapLength: Int(data.readBigEndianUInt32(at: 12))
            )
        }
    }

    /// Find resource locations from header + map data (for targeted reading)
    /// - Parameters:
    ///   - header: The parsed header
    ///   - mapData: The resource map data (read from mapOffset, length mapLength)
    ///   - types: Optional filter for specific resource types (nil = all types)
    ///   - ids: Optional filter for specific resource IDs (nil = all IDs)
    /// - Returns: Array of resource locations
    public static func findResourceLocations(
        header: Header,
        mapData: Data,
        types: [FourCharCode]? = nil,
        ids: [Int16]? = nil
    ) -> [ResourceLocation] {
        guard mapData.count >= 30 else { return [] }

        // Map structure (relative to start of map):
        // 0-15: Header copy (reserved)
        // 16-19: Next map handle (reserved)
        // 20-21: File ref (reserved)
        // 22-23: Attributes
        // 24-25: Type list offset (relative to map start)
        // 26-27: Name list offset (relative to map start)
        //
        // Type list structure (at typeListOffset):
        // 0-1: Type count - 1
        // 2+: Type entries (8 bytes each)

        let typeListOffset = Int(mapData.readBigEndianUInt16(at: 24))

        // Type count is the first 2 bytes of the type list, not at a fixed offset
        guard typeListOffset + 2 <= mapData.count else { return [] }
        let typeCount = Int(mapData.readBigEndianUInt16(at: typeListOffset)) + 1

        guard typeCount > 0 && typeCount < 10000 else { return [] }

        var locations: [ResourceLocation] = []

        // Type list starts at typeListOffset + 2 (skip the count we already read)
        let typeListStart = typeListOffset + 2

        for typeIndex in 0..<typeCount {
            let typeEntryOffset = typeListStart + (typeIndex * 8)
            guard typeEntryOffset + 8 <= mapData.count else { break }

            let typeCode = FourCharCode(data: mapData.subdata(in: typeEntryOffset..<(typeEntryOffset + 4)))

            // Filter by type if specified
            if let types = types, !types.contains(typeCode) {
                continue
            }

            let resourceCount = Int(mapData.readBigEndianUInt16(at: typeEntryOffset + 4)) + 1
            let refListOffset = Int(mapData.readBigEndianUInt16(at: typeEntryOffset + 6))

            // Reference list starts at typeListOffset + refListOffset
            let refListStart = typeListOffset + refListOffset

            for refIndex in 0..<resourceCount {
                let refEntryOffset = refListStart + (refIndex * 12)
                guard refEntryOffset + 12 <= mapData.count else { break }

                let resourceID = Int16(bitPattern: mapData.readBigEndianUInt16(at: refEntryOffset))

                // Filter by ID if specified
                if let ids = ids, !ids.contains(resourceID) {
                    continue
                }

                // Data offset is in bytes 4-7, high byte is attributes
                let attrAndOffset = mapData.readBigEndianUInt32(at: refEntryOffset + 4)
                let relativeDataOffset = Int(attrAndOffset & 0x00FFFFFF)

                // Get resource length from the data area
                // Each resource entry in data area: 4-byte length + data
                let absoluteDataOffset = header.dataOffset + relativeDataOffset

                locations.append(ResourceLocation(
                    type: typeCode,
                    id: resourceID,
                    dataOffset: absoluteDataOffset,
                    dataLength: 0  // Will be filled in when reading
                ))
            }
        }

        return locations
    }

    /// Parse a single resource's data (reads length prefix + data)
    /// - Parameters:
    ///   - data: Data read from the resource's dataOffset (should include 4-byte length prefix)
    ///   - location: The resource location info
    /// - Returns: The resource data (without length prefix), or nil if invalid
    public static func parseResourceData(_ data: Data, location: ResourceLocation) -> Data? {
        guard data.count >= 4 else { return nil }
        let length = Int(data.readBigEndianUInt32(at: 0))
        guard data.count >= 4 + length else { return nil }
        return data.subdata(in: 4..<(4 + length))
    }
}

// MARK: - Data Extensions for Big-Endian Reading

public extension Data {
    func readBigEndianUInt32(at offset: Int) -> UInt32 {
        guard offset + 4 <= count else { return 0 }
        return UInt32(self[offset]) << 24 |
               UInt32(self[offset + 1]) << 16 |
               UInt32(self[offset + 2]) << 8 |
               UInt32(self[offset + 3])
    }

    func readBigEndianUInt16(at offset: Int) -> UInt16 {
        guard offset + 2 <= count else { return 0 }
        return UInt16(self[offset]) << 8 | UInt16(self[offset + 1])
    }
}

// MARK: - Streaming Resource Fork Parser

/// Closure type for reading data from a resource fork at a specific offset
/// Uses Int32 for offset to match AFP protocol limits (resource forks are always < 2GB)
public typealias ForkReader = (_ offset: Int32, _ length: Int32) async throws -> Data

/// Errors that can occur during streaming resource fork parsing
public enum StreamingResourceForkError: Error {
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

        // Validate map length
        guard header.mapLength >= 30 else {
            throw StreamingResourceForkError.invalidMap(reason: "Map too short: \(header.mapLength) bytes")
        }

        // Read the entire resource map
        let mapData = try await reader(Int32(header.mapOffset), Int32(header.mapLength))
        guard mapData.count >= 30 else {
            throw StreamingResourceForkError.insufficientData(expected: 30, got: mapData.count)
        }

        // Parse map structure
        // Map layout (relative to start of map):
        // 0-15: Header copy (reserved)
        // 16-19: Next map handle (reserved)
        // 20-21: File ref (reserved)
        // 22-23: Attributes
        // 24-25: Type list offset (relative to map start)
        // 26-27: Name list offset (relative to map start)

        let mapAttributes = mapData.readBigEndianUInt16(at: 22)
        let typeListOffset = Int(mapData.readBigEndianUInt16(at: 24))
        let nameListOffset = Int(mapData.readBigEndianUInt16(at: 26))

        // Type count is the first 2 bytes of the type list (count-1 format)
        guard typeListOffset + 2 <= mapData.count else {
            throw StreamingResourceForkError.invalidMap(reason: "Type list offset out of bounds")
        }
        let typeCount = Int(mapData.readBigEndianUInt16(at: typeListOffset)) + 1

        guard typeCount > 0 && typeCount < 10000 else {
            throw StreamingResourceForkError.invalidMap(reason: "Invalid type count: \(typeCount)")
        }

        var entries: [ResourceEntry] = []

        // Type list starts at typeListOffset + 2 (skip the count)
        let typeListStart = typeListOffset + 2

        for typeIndex in 0..<typeCount {
            let typeEntryOffset = typeListStart + (typeIndex * 8)
            guard typeEntryOffset + 8 <= mapData.count else { break }

            // Type entry: type (4) + count-1 (2) + refListOffset (2)
            let typeCode = FourCharCode(data: mapData.subdata(in: typeEntryOffset..<(typeEntryOffset + 4)))
            let resourceCount = Int(mapData.readBigEndianUInt16(at: typeEntryOffset + 4)) + 1
            let refListOffset = Int(mapData.readBigEndianUInt16(at: typeEntryOffset + 6))

            // Reference list starts at typeListOffset + refListOffset
            let refListStart = typeListOffset + refListOffset

            for refIndex in 0..<resourceCount {
                let refEntryOffset = refListStart + (refIndex * 12)
                guard refEntryOffset + 12 <= mapData.count else { break }

                // Reference entry: id (2) + nameOffset (2) + attributes+dataOffset (4) + handle (4)
                let resourceID = Int16(bitPattern: mapData.readBigEndianUInt16(at: refEntryOffset))
                let nameOffset = Int(mapData.readBigEndianUInt16(at: refEntryOffset + 2))

                // Data offset is in bytes 4-7, but high byte is attributes
                let attrAndOffset = mapData.readBigEndianUInt32(at: refEntryOffset + 4)
                let attributes = UInt8(attrAndOffset >> 24)
                let relativeDataOffset = Int(attrAndOffset & 0x00FFFFFF)

                // Get resource name if present
                var resourceName: String? = nil
                if nameOffset != 0xFFFF {
                    let nameStart = nameListOffset + nameOffset
                    if nameStart < mapData.count {
                        let nameLength = Int(mapData[nameStart])
                        if nameStart + 1 + nameLength <= mapData.count {
                            let nameData = mapData.subdata(in: (nameStart + 1)..<(nameStart + 1 + nameLength))
                            resourceName = String(data: nameData, encoding: .macOSRoman)
                        }
                    }
                }

                // Calculate absolute data offset
                let absoluteDataOffset = header.dataOffset + relativeDataOffset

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
    ///
    /// - Parameters:
    ///   - entry: The resource entry from the resource map
    ///   - decompress: Whether to automatically decompress compressed resources (default: true)
    /// - Returns: The resource data
    public func readResource(_ entry: ResourceEntry, decompress: Bool = true) async throws -> Data {
        // First read the 4-byte length prefix
        let lengthData = try await reader(Int32(entry.dataOffset), 4)
        guard lengthData.count >= 4 else {
            throw StreamingResourceForkError.insufficientData(expected: 4, got: lengthData.count)
        }

        let resourceLength = Int(lengthData.readBigEndianUInt32(at: 0))

        // Handle zero-length resources
        if resourceLength == 0 {
            return Data()
        }

        // Read the actual resource data
        var resourceData = try await reader(Int32(entry.dataOffset + 4), Int32(resourceLength))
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
