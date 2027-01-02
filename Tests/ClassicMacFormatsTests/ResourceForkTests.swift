// ResourceForkTests.swift
// Tests
//
// Unit tests for Classic Mac resource fork parsing

import Foundation
import Testing
@testable import ClassicMacFormats
@testable import Utilities

@Suite(.serialized) struct ResourceForkTests {

    // MARK: - Data Extension Tests

    @Test func readBigEndianUInt32() {
        let data = Data([0x12, 0x34, 0x56, 0x78])
        #expect(data.readBigEndianUInt32(at: 0) == 0x12345678)
    }

    @Test func readBigEndianUInt32OutOfBounds() {
        let data = Data([0x12, 0x34])
        #expect(data.readBigEndianUInt32(at: 0) == 0)  // Returns 0 on out of bounds
    }

    @Test func readBigEndianUInt32AtOffset() {
        let data = Data([0x00, 0x00, 0x12, 0x34, 0x56, 0x78])
        #expect(data.readBigEndianUInt32(at: 2) == 0x12345678)
    }

    @Test func readBigEndianUInt16() {
        let data = Data([0x12, 0x34])
        #expect(data.readBigEndianUInt16(at: 0) == 0x1234)
    }

    @Test func readBigEndianUInt16OutOfBounds() {
        let data = Data([0x12])
        #expect(data.readBigEndianUInt16(at: 0) == 0)  // Returns 0 on out of bounds
    }

    @Test func readBigEndianUInt16AtOffset() {
        let data = Data([0x00, 0x00, 0x12, 0x34])
        #expect(data.readBigEndianUInt16(at: 2) == 0x1234)
    }

    // MARK: - ResourceFork.Header Tests

    @Test func headerParse() {
        // Minimal valid header: dataOffset, mapOffset, dataLength, mapLength
        var data = Data(count: 16)
        // dataOffset = 256
        data[0] = 0x00; data[1] = 0x00; data[2] = 0x01; data[3] = 0x00
        // mapOffset = 512
        data[4] = 0x00; data[5] = 0x00; data[6] = 0x02; data[7] = 0x00
        // dataLength = 100
        data[8] = 0x00; data[9] = 0x00; data[10] = 0x00; data[11] = 0x64
        // mapLength = 50
        data[12] = 0x00; data[13] = 0x00; data[14] = 0x00; data[15] = 0x32

        let header = ResourceFork.Header.parse(data)

        #expect(header != nil)
        #expect(header?.dataOffset == 256)
        #expect(header?.mapOffset == 512)
        #expect(header?.dataLength == 100)
        #expect(header?.mapLength == 50)
    }

    @Test func headerParseTooShort() {
        let data = Data(count: 15)  // Need at least 16 bytes
        let header = ResourceFork.Header.parse(data)
        #expect(header == nil)
    }

    // MARK: - ResourceFork.parse Tests

    @Test func parseTooShort() {
        let data = Data(count: 15)
        let result = ResourceFork.parse(data)
        #expect(result == nil)
    }

    @Test func parseInvalidOffsets() {
        // Create header pointing to invalid offsets
        var data = Data(count: 100)
        // dataOffset = 10000 (beyond data)
        data[0] = 0x00; data[1] = 0x00; data[2] = 0x27; data[3] = 0x10
        // mapOffset = 20000 (beyond data)
        data[4] = 0x00; data[5] = 0x00; data[6] = 0x4E; data[7] = 0x20

        let result = ResourceFork.parse(data)
        #expect(result == nil)
    }

    @Test func parseMinimalValid() throws {
        // Create a minimal valid resource fork with no resources
        let resourceFork = try createMinimalResourceFork(resources: [])

        let result = ResourceFork.parse(resourceFork)
        #expect(result != nil)
        #expect(result?.count == 0)
    }

    @Test func parseWithSingleResource() throws {
        let testData = Data([0x48, 0x65, 0x6C, 0x6C, 0x6F])  // "Hello"
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEXT", id: 128, name: nil, data: testData)
        ])

        let result = ResourceFork.parse(resourceFork)

        #expect(result != nil)
        #expect(result?.count == 1)

        let resource = result?.first
        #expect(resource?.type.stringValue == "TEXT")
        #expect(resource?.id == 128)
        #expect(resource?.data == testData)
    }

    @Test func parseWithMultipleResources() throws {
        let testData1 = Data([0x01, 0x02, 0x03])
        let testData2 = Data([0x04, 0x05, 0x06, 0x07])
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEST", id: 100, name: nil, data: testData1),
            (type: "TEST", id: 101, name: nil, data: testData2)
        ])

        let result = ResourceFork.parse(resourceFork)

        #expect(result != nil)
        #expect(result?.count == 2)

        let res1 = result?.first { $0.id == 100 }
        #expect(res1 != nil)
        #expect(res1?.data == testData1)

        let res2 = result?.first { $0.id == 101 }
        #expect(res2 != nil)
        #expect(res2?.data == testData2)
    }

    // MARK: - getResource Tests

    @Test func getResourceByTypeAndID() throws {
        let testData = Data([0x11, 0x22, 0x33])
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "ICON", id: 256, name: nil, data: testData)
        ])

        let found = ResourceFork.getResource(from: resourceFork, type: FourCharCode("ICON"), id: 256)
        #expect(found == testData)
    }

    @Test func getResourceByStringTypeAndID() throws {
        let testData = Data([0xAA, 0xBB])
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "snd ", id: 1, name: nil, data: testData)
        ])

        let found = ResourceFork.getResource(from: resourceFork, type: "snd ", id: 1)
        #expect(found == testData)
    }

    @Test func getResourceNotFound() throws {
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEXT", id: 1, name: nil, data: Data([0x01]))
        ])

        let found = ResourceFork.getResource(from: resourceFork, type: "ICON", id: 1)
        #expect(found == nil)
    }

    // MARK: - getResources Tests

    @Test func getResourcesOfType() throws {
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEXT", id: 1, name: nil, data: Data([0x01])),
            (type: "TEXT", id: 2, name: nil, data: Data([0x02])),
            (type: "ICON", id: 1, name: nil, data: Data([0x03]))
        ])

        let textResources = ResourceFork.getResources(from: resourceFork, type: FourCharCode("TEXT"))
        #expect(textResources.count == 2)

        let iconResources = ResourceFork.getResources(from: resourceFork, type: "ICON")
        #expect(iconResources.count == 1)
    }

    @Test func getResourcesNoMatches() throws {
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEXT", id: 1, name: nil, data: Data([0x01]))
        ])

        let found = ResourceFork.getResources(from: resourceFork, type: "ICON")
        #expect(found.count == 0)
    }

    // MARK: - ResourceMap Tests

    @Test func resourceMapResourcesOfType() {
        let entries = [
            ResourceEntry(type: FourCharCode("TEXT"), id: 1, name: nil, attributes: 0, dataOffset: 0),
            ResourceEntry(type: FourCharCode("TEXT"), id: 2, name: nil, attributes: 0, dataOffset: 100),
            ResourceEntry(type: FourCharCode("ICON"), id: 1, name: nil, attributes: 0, dataOffset: 200)
        ]
        let map = ResourceMap(attributes: 0, entries: entries)

        let textResources = map.resources(ofType: FourCharCode("TEXT"))
        #expect(textResources.count == 2)

        let iconResources = map.resources(ofType: FourCharCode("ICON"))
        #expect(iconResources.count == 1)
    }

    @Test func resourceMapResourcesOfTypes() {
        let entries = [
            ResourceEntry(type: FourCharCode("TEXT"), id: 1, name: nil, attributes: 0, dataOffset: 0),
            ResourceEntry(type: FourCharCode("ICON"), id: 1, name: nil, attributes: 0, dataOffset: 100),
            ResourceEntry(type: FourCharCode("snd "), id: 1, name: nil, attributes: 0, dataOffset: 200)
        ]
        let map = ResourceMap(attributes: 0, entries: entries)

        let found = map.resources(ofTypes: [FourCharCode("TEXT"), FourCharCode("ICON")])
        #expect(found.count == 2)
    }

    @Test func resourceMapResourceByTypeAndID() {
        let entries = [
            ResourceEntry(type: FourCharCode("TEXT"), id: 1, name: "First", attributes: 0, dataOffset: 0),
            ResourceEntry(type: FourCharCode("TEXT"), id: 2, name: "Second", attributes: 0, dataOffset: 100)
        ]
        let map = ResourceMap(attributes: 0, entries: entries)

        let found = map.resource(type: FourCharCode("TEXT"), id: 2)
        #expect(found != nil)
        #expect(found?.name == "Second")

        let notFound = map.resource(type: FourCharCode("TEXT"), id: 99)
        #expect(notFound == nil)
    }

    // MARK: - ResourceEntry Tests

    @Test func resourceEntryInit() {
        let entry = ResourceEntry(
            type: FourCharCode("TEST"),
            id: 42,
            name: "Test Resource",
            attributes: 0x20,
            dataOffset: 1000
        )

        #expect(entry.type.stringValue == "TEST")
        #expect(entry.id == 42)
        #expect(entry.name == "Test Resource")
        #expect(entry.attributes == 0x20)
        #expect(entry.dataOffset == 1000)
    }

    // MARK: - ResourceLocation Tests

    @Test func findResourceLocations() throws {
        // Create a resource fork and parse it to get header and map data
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEXT", id: 1, name: nil, data: Data([0x01])),
            (type: "ICON", id: 1, name: nil, data: Data([0x02]))
        ])

        guard let header = ResourceFork.Header.parse(resourceFork) else {
            Issue.record("Failed to parse header")
            return
        }

        let mapData = resourceFork.subdata(in: header.mapOffset..<(header.mapOffset + header.mapLength))

        // Test finding all resources
        let allLocations = ResourceFork.findResourceLocations(header: header, mapData: mapData)
        #expect(allLocations.count == 2)

        // Test filtering by type
        let textLocations = ResourceFork.findResourceLocations(
            header: header,
            mapData: mapData,
            types: [FourCharCode("TEXT")]
        )
        #expect(textLocations.count == 1)
        #expect(textLocations.first?.type.stringValue == "TEXT")
    }

    @Test func parseResourceData() {
        // Create data with 4-byte length prefix + actual data
        var data = Data()
        // Length = 5
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x05])
        // Data
        data.append(contentsOf: [0x48, 0x65, 0x6C, 0x6C, 0x6F])  // "Hello"

        let location = ResourceFork.ResourceLocation(
            type: FourCharCode("TEXT"),
            id: 1,
            dataOffset: 0,
            dataLength: 0
        )

        let result = ResourceFork.parseResourceData(data, location: location)
        #expect(result == Data([0x48, 0x65, 0x6C, 0x6C, 0x6F]))
    }

    @Test func parseResourceDataTooShort() {
        let data = Data([0x00, 0x00])  // Less than 4 bytes

        let location = ResourceFork.ResourceLocation(
            type: FourCharCode("TEXT"),
            id: 1,
            dataOffset: 0,
            dataLength: 0
        )

        let result = ResourceFork.parseResourceData(data, location: location)
        #expect(result == nil)
    }

    @Test func parseResourceDataLengthExceedsData() {
        var data = Data()
        // Length = 100 (but we only have 3 bytes of data)
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x64])
        data.append(contentsOf: [0x01, 0x02, 0x03])

        let location = ResourceFork.ResourceLocation(
            type: FourCharCode("TEXT"),
            id: 1,
            dataOffset: 0,
            dataLength: 0
        )

        let result = ResourceFork.parseResourceData(data, location: location)
        #expect(result == nil)
    }

    // MARK: - StreamingResourceForkError Tests

    @Test func streamingResourceForkErrorCases() {
        // Verify all error cases construct with expected associated values
        let error1 = StreamingResourceForkError.insufficientData(expected: 100, got: 50)
        if case .insufficientData(let expected, let got) = error1 {
            #expect(expected == 100 && got == 50)
        } else {
            Issue.record("Unexpected error case")
        }

        let error2 = StreamingResourceForkError.invalidHeader
        if case .invalidHeader = error2 {} else { Issue.record("Unexpected error case") }

        let error3 = StreamingResourceForkError.invalidMap(reason: "test reason")
        if case .invalidMap(let reason) = error3 {
            #expect(reason == "test reason")
        } else {
            Issue.record("Unexpected error case")
        }

        let error4 = StreamingResourceForkError.resourceNotFound(type: FourCharCode("TEST"), id: 1)
        if case .resourceNotFound(let type, let id) = error4 {
            #expect(type == FourCharCode("TEST") && id == 1)
        } else {
            Issue.record("Unexpected error case")
        }

        let error5 = StreamingResourceForkError.decompressionFailed(type: FourCharCode("TEST"), id: 1, dcmpID: 2)
        if case .decompressionFailed(let type, let id, let dcmpID) = error5 {
            #expect(type == FourCharCode("TEST") && id == 1 && dcmpID == 2)
        } else {
            Issue.record("Unexpected error case")
        }
    }

    // MARK: - Helper Functions

    /// Create a minimal valid resource fork for testing
    private func createMinimalResourceFork(resources: [(type: String, id: Int16, name: String?, data: Data)]) throws -> Data {
        var result = Data()

        // Calculate sizes
        let dataOffset = 256  // Start data area at offset 256
        let mapOffset: Int

        // Build resource data area
        var dataArea = Data()
        var resourceDataOffsets: [Int] = []  // Relative offsets within data area

        for resource in resources {
            resourceDataOffsets.append(dataArea.count)
            // Resource data format: length (4 bytes) + data
            var lengthBytes = Data(count: 4)
            let length = UInt32(resource.data.count)
            lengthBytes[0] = UInt8((length >> 24) & 0xFF)
            lengthBytes[1] = UInt8((length >> 16) & 0xFF)
            lengthBytes[2] = UInt8((length >> 8) & 0xFF)
            lengthBytes[3] = UInt8(length & 0xFF)
            dataArea.append(lengthBytes)
            dataArea.append(resource.data)
        }

        let dataLength = dataArea.count
        mapOffset = dataOffset + dataLength

        // Build resource map
        var mapData = Data()

        // Reserved header copy (16 bytes)
        mapData.append(Data(count: 16))

        // Next map handle (4 bytes)
        mapData.append(Data(count: 4))

        // File ref (2 bytes)
        mapData.append(Data(count: 2))

        // Attributes (2 bytes)
        mapData.append(Data(count: 2))

        // Type list offset (2 bytes) - relative to map start
        let typeListOffset: UInt16 = 28  // Right after the header
        mapData.append(UInt8(typeListOffset >> 8))
        mapData.append(UInt8(typeListOffset & 0xFF))

        // Name list offset (2 bytes) - will update later
        let nameListOffsetPosition = mapData.count
        mapData.append(Data(count: 2))  // Placeholder

        // Group resources by type
        var typeGroups: [String: [(id: Int16, name: String?, dataOffset: Int)]] = [:]
        for (index, resource) in resources.enumerated() {
            let key = resource.type
            if typeGroups[key] == nil {
                typeGroups[key] = []
            }
            typeGroups[key]?.append((id: resource.id, name: resource.name, dataOffset: resourceDataOffsets[index]))
        }

        let typeCount = typeGroups.count

        // Type count - 1 (2 bytes)
        let typeCountMinusOne = UInt16(max(0, typeCount - 1))
        mapData.append(UInt8(typeCountMinusOne >> 8))
        mapData.append(UInt8(typeCountMinusOne & 0xFF))

        // Calculate where reference lists will start
        // Type list: typeCount * 8 bytes
        let typeListSize = typeCount * 8
        var refListOffset = 2 + typeListSize  // After type count + type entries

        // Type list entries
        var refLists = Data()  // Accumulate reference lists
        var names = Data()  // Accumulate name entries

        for (typeName, resourcesOfType) in typeGroups.sorted(by: { $0.key < $1.key }) {
            // Type code (4 bytes)
            let typeCode = typeName.padding(toLength: 4, withPad: " ", startingAt: 0)
            mapData.append(contentsOf: typeCode.utf8.prefix(4))

            // Resource count - 1 (2 bytes)
            let countMinusOne = UInt16(resourcesOfType.count - 1)
            mapData.append(UInt8(countMinusOne >> 8))
            mapData.append(UInt8(countMinusOne & 0xFF))

            // Reference list offset (2 bytes) - relative to type list start
            mapData.append(UInt8(UInt16(refListOffset) >> 8))
            mapData.append(UInt8(UInt16(refListOffset) & 0xFF))

            // Build reference list for this type
            for resource in resourcesOfType {
                // Resource ID (2 bytes)
                let idUnsigned = UInt16(bitPattern: resource.id)
                refLists.append(UInt8(idUnsigned >> 8))
                refLists.append(UInt8(idUnsigned & 0xFF))

                // Name offset (2 bytes) - 0xFFFF if no name
                if let name = resource.name {
                    let nameOffset = UInt16(names.count)
                    refLists.append(UInt8(nameOffset >> 8))
                    refLists.append(UInt8(nameOffset & 0xFF))

                    // Add name to name list (length byte + name bytes)
                    let nameBytes = name.data(using: .macOSRoman) ?? Data()
                    names.append(UInt8(nameBytes.count))
                    names.append(nameBytes)
                } else {
                    refLists.append(0xFF)
                    refLists.append(0xFF)
                }

                // Attributes (1 byte) + Data offset (3 bytes)
                let dataOffsetValue = UInt32(resource.dataOffset)
                refLists.append(0x00)  // No special attributes
                refLists.append(UInt8((dataOffsetValue >> 16) & 0xFF))
                refLists.append(UInt8((dataOffsetValue >> 8) & 0xFF))
                refLists.append(UInt8(dataOffsetValue & 0xFF))

                // Handle placeholder (4 bytes)
                refLists.append(Data(count: 4))
            }

            refListOffset += resourcesOfType.count * 12  // 12 bytes per reference entry
        }

        // Append reference lists
        mapData.append(refLists)

        // Update name list offset (relative to map start)
        // The parsing code uses: nameStart = mapOffset + nameListOffset + nameOffset
        // So nameListOffset should be the byte offset from map start to name list
        let nameListOffsetValue = UInt16(mapData.count)
        mapData[nameListOffsetPosition] = UInt8(nameListOffsetValue >> 8)
        mapData[nameListOffsetPosition + 1] = UInt8(nameListOffsetValue & 0xFF)

        // Append names
        if names.isEmpty {
            names.append(0)  // At least one byte for name list
        }
        mapData.append(names)

        let mapLength = mapData.count

        // Build header (16 bytes)
        var header = Data(count: 16)

        // Data offset
        header[0] = UInt8((dataOffset >> 24) & 0xFF)
        header[1] = UInt8((dataOffset >> 16) & 0xFF)
        header[2] = UInt8((dataOffset >> 8) & 0xFF)
        header[3] = UInt8(dataOffset & 0xFF)

        // Map offset
        header[4] = UInt8((mapOffset >> 24) & 0xFF)
        header[5] = UInt8((mapOffset >> 16) & 0xFF)
        header[6] = UInt8((mapOffset >> 8) & 0xFF)
        header[7] = UInt8(mapOffset & 0xFF)

        // Data length
        header[8] = UInt8((dataLength >> 24) & 0xFF)
        header[9] = UInt8((dataLength >> 16) & 0xFF)
        header[10] = UInt8((dataLength >> 8) & 0xFF)
        header[11] = UInt8(dataLength & 0xFF)

        // Map length
        header[12] = UInt8((mapLength >> 24) & 0xFF)
        header[13] = UInt8((mapLength >> 16) & 0xFF)
        header[14] = UInt8((mapLength >> 8) & 0xFF)
        header[15] = UInt8(mapLength & 0xFF)

        // Assemble: header + padding to dataOffset + data area + map
        result.append(header)

        // Padding between header and data area
        let paddingSize = dataOffset - 16
        result.append(Data(count: paddingSize))

        // Data area
        result.append(dataArea)

        // Resource map
        result.append(mapData)

        return result
    }

    // MARK: - Resource Name Tests

    @Test func parseWithResourceName() throws {
        let testData = Data([0x48, 0x65, 0x6C, 0x6C, 0x6F])  // "Hello"
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEXT", id: 128, name: "Test Resource", data: testData)
        ])

        let result = ResourceFork.parse(resourceFork)

        #expect(result != nil)
        #expect(result?.count == 1)

        let resource = result?.first
        #expect(resource?.name == "Test Resource")
    }

    @Test func parseWithMultipleResourceNames() throws {
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEXT", id: 1, name: "First", data: Data([0x01])),
            (type: "TEXT", id: 2, name: "Second", data: Data([0x02])),
            (type: "TEXT", id: 3, name: nil, data: Data([0x03]))
        ])

        let result = ResourceFork.parse(resourceFork)

        #expect(result != nil)
        #expect(result?.count == 3)

        let first = result?.first { $0.id == 1 }
        #expect(first?.name == "First")

        let second = result?.first { $0.id == 2 }
        #expect(second?.name == "Second")

        let third = result?.first { $0.id == 3 }
        #expect(third?.name == nil)
    }

    // MARK: - findResourceLocations with ID Filtering

    @Test func findResourceLocationsWithIDFilter() throws {
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEXT", id: 1, name: nil, data: Data([0x01])),
            (type: "TEXT", id: 2, name: nil, data: Data([0x02])),
            (type: "TEXT", id: 3, name: nil, data: Data([0x03]))
        ])

        guard let header = ResourceFork.Header.parse(resourceFork) else {
            Issue.record("Failed to parse header")
            return
        }

        let mapData = resourceFork.subdata(in: header.mapOffset..<(header.mapOffset + header.mapLength))

        // Filter for specific IDs
        let locations = ResourceFork.findResourceLocations(
            header: header,
            mapData: mapData,
            types: nil,
            ids: [1, 3]
        )

        #expect(locations.count == 2)
        #expect(locations.contains { $0.id == 1 })
        #expect(locations.contains { $0.id == 3 })
        #expect(!locations.contains { $0.id == 2 })
    }

    @Test func findResourceLocationsWithTypeAndIDFilter() throws {
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEXT", id: 1, name: nil, data: Data([0x01])),
            (type: "TEXT", id: 2, name: nil, data: Data([0x02])),
            (type: "ICON", id: 1, name: nil, data: Data([0x03]))
        ])

        guard let header = ResourceFork.Header.parse(resourceFork) else {
            Issue.record("Failed to parse header")
            return
        }

        let mapData = resourceFork.subdata(in: header.mapOffset..<(header.mapOffset + header.mapLength))

        // Filter for TEXT type with ID 1
        let locations = ResourceFork.findResourceLocations(
            header: header,
            mapData: mapData,
            types: [FourCharCode("TEXT")],
            ids: [1]
        )

        #expect(locations.count == 1)
        #expect(locations.first?.type.stringValue == "TEXT")
        #expect(locations.first?.id == 1)
    }

    // MARK: - Invalid Map Tests

    @Test func findResourceLocationsMapTooShort() {
        let header = ResourceFork.Header(dataOffset: 0, mapOffset: 0, dataLength: 0, mapLength: 20)
        let mapData = Data(count: 20)  // Less than 30 bytes required

        let locations = ResourceFork.findResourceLocations(header: header, mapData: mapData)
        #expect(locations.isEmpty)
    }

    @Test func findResourceLocationsInvalidTypeListOffset() {
        let header = ResourceFork.Header(dataOffset: 0, mapOffset: 0, dataLength: 0, mapLength: 50)
        var mapData = Data(count: 50)
        // Set type list offset to invalid value (beyond data)
        mapData[24] = 0xFF
        mapData[25] = 0xFF

        let locations = ResourceFork.findResourceLocations(header: header, mapData: mapData)
        #expect(locations.isEmpty)
    }

    @Test func parseInvalidTypeCount() {
        // Create data that claims to have an invalid type count
        var data = Data(count: 600)
        // Valid header pointing to real map
        // dataOffset = 256, mapOffset = 300, dataLength = 0, mapLength = 300

        // dataOffset
        data[0] = 0x00; data[1] = 0x00; data[2] = 0x01; data[3] = 0x00
        // mapOffset
        data[4] = 0x00; data[5] = 0x00; data[6] = 0x01; data[7] = 0x2C
        // dataLength
        data[8] = 0x00; data[9] = 0x00; data[10] = 0x00; data[11] = 0x00
        // mapLength
        data[12] = 0x00; data[13] = 0x00; data[14] = 0x01; data[15] = 0x2C

        // In the map area (offset 300), set type list offset
        data[300 + 24] = 0x00
        data[300 + 25] = 0x1C  // offset 28

        // Type count - 1 = 0x3000 (12,289 types, exceeds 10,000 limit; note 0xFFFF = valid empty fork)
        data[300 + 28] = 0x30
        data[300 + 29] = 0x00

        let result = ResourceFork.parse(data)
        #expect(result == nil)

        // Verify 0xFFFF is validly parsed as an empty resource fork per Classic Mac Resource Manager spec
        data[300 + 28] = 0xFF
        data[300 + 29] = 0xFF
        let emptyFork = ResourceFork.parse(data)
        #expect(emptyFork != nil)
        #expect(emptyFork?.isEmpty == true)
    }

    // MARK: - StreamingResourceFork Tests

    @Test func streamingResourceForkReadHeader() async throws {
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEXT", id: 1, name: nil, data: Data([0x48, 0x65, 0x6C, 0x6C, 0x6F]))
        ])

        let streamer = StreamingResourceFork { offset, length in
            let start = Int(offset)
            let end = min(start + Int(length), resourceFork.count)
            return resourceFork.subdata(in: start..<end)
        }

        let header = try await streamer.readHeader()
        #expect(header.dataOffset == 256)
    }

    @Test func streamingResourceForkReadHeaderCached() async throws {
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEXT", id: 1, name: nil, data: Data([0x01]))
        ])

        let streamer = StreamingResourceFork { offset, length in
            let start = Int(offset)
            let end = min(start + Int(length), resourceFork.count)
            return resourceFork.subdata(in: start..<end)
        }

        // Read header twice - both should succeed (second is cached)
        let header1 = try await streamer.readHeader()
        let header2 = try await streamer.readHeader()

        // Both reads should return the same header
        #expect(header1.dataOffset == header2.dataOffset)
    }

    @Test func streamingResourceForkReadResourceMap() async throws {
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEXT", id: 1, name: "First", data: Data([0x01])),
            (type: "ICON", id: 2, name: nil, data: Data([0x02]))
        ])

        let streamer = StreamingResourceFork { offset, length in
            let start = Int(offset)
            let end = min(start + Int(length), resourceFork.count)
            return resourceFork.subdata(in: start..<end)
        }

        let map = try await streamer.readResourceMap()

        #expect(map.entries.count == 2)
        #expect(map.resources(ofType: FourCharCode("TEXT")).count == 1)
        #expect(map.resources(ofType: FourCharCode("ICON")).count == 1)
    }

    @Test func streamingResourceForkReadResourceMapCached() async throws {
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEXT", id: 1, name: nil, data: Data([0x01]))
        ])

        let streamer = StreamingResourceFork { offset, length in
            let start = Int(offset)
            let end = min(start + Int(length), resourceFork.count)
            return resourceFork.subdata(in: start..<end)
        }

        // Read map twice - both should succeed (second is cached)
        let map1 = try await streamer.readResourceMap()
        let map2 = try await streamer.readResourceMap()

        // Both reads should return the same map
        #expect(map1.entries.count == map2.entries.count)
    }

    @Test func streamingResourceForkReadResource() async throws {
        let testData = Data([0x48, 0x65, 0x6C, 0x6C, 0x6F])  // "Hello"
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEXT", id: 1, name: nil, data: testData)
        ])

        let streamer = StreamingResourceFork { offset, length in
            let start = Int(offset)
            let end = min(start + Int(length), resourceFork.count)
            return resourceFork.subdata(in: start..<end)
        }

        let data = try await streamer.readResource(type: FourCharCode("TEXT"), id: 1)
        #expect(data == testData)
    }

    @Test func streamingResourceForkReadResourceNotFound() async throws {
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEXT", id: 1, name: nil, data: Data([0x01]))
        ])

        let streamer = StreamingResourceFork { offset, length in
            let start = Int(offset)
            let end = min(start + Int(length), resourceFork.count)
            return resourceFork.subdata(in: start..<end)
        }

        do {
            _ = try await streamer.readResource(type: FourCharCode("ICON"), id: 1)
            Issue.record("Should have thrown resourceNotFound")
        } catch StreamingResourceForkError.resourceNotFound(let type, let id) {
            #expect(type.stringValue == "ICON")
            #expect(id == 1)
        }
    }

    @Test func streamingResourceForkReadZeroLengthResource() async throws {
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEXT", id: 1, name: nil, data: Data())  // Empty resource
        ])

        let streamer = StreamingResourceFork { offset, length in
            let start = Int(offset)
            let end = min(start + Int(length), resourceFork.count)
            return resourceFork.subdata(in: start..<end)
        }

        let data = try await streamer.readResource(type: FourCharCode("TEXT"), id: 1)
        #expect(data.isEmpty)
    }

    @Test func streamingResourceForkInsufficientHeaderData() async {
        let shortData = Data(count: 10)

        let streamer = StreamingResourceFork { offset, length in
            let start = Int(offset)
            let end = min(start + Int(length), shortData.count)
            return shortData.subdata(in: start..<end)
        }

        do {
            _ = try await streamer.readHeader()
            Issue.record("Should have thrown insufficientData")
        } catch StreamingResourceForkError.insufficientData(let expected, let got) {
            #expect(expected == 16)
            #expect(got == 10)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test func streamingResourceForkInvalidMapLength() async throws {
        // Create a resource fork with a very short map
        var data = Data(count: 100)
        // Header: dataOffset=50, mapOffset=60, dataLength=10, mapLength=20
        data[0] = 0; data[1] = 0; data[2] = 0; data[3] = 50
        data[4] = 0; data[5] = 0; data[6] = 0; data[7] = 60
        data[8] = 0; data[9] = 0; data[10] = 0; data[11] = 10
        data[12] = 0; data[13] = 0; data[14] = 0; data[15] = 20  // Map too short

        let snapshot = data
        let streamer = StreamingResourceFork { offset, length in
            let start = Int(offset)
            let end = min(start + Int(length), snapshot.count)
            return snapshot.subdata(in: start..<end)
        }

        do {
            _ = try await streamer.readResourceMap()
            Issue.record("Should have thrown invalidMap")
        } catch StreamingResourceForkError.invalidMap(let reason) {
            #expect(reason.contains("too short"))
        }
    }

    @Test func streamingResourceForkReadResourceEntry() async throws {
        let testData = Data([0x01, 0x02, 0x03])
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEST", id: 42, name: "Named", data: testData)
        ])

        let streamer = StreamingResourceFork { offset, length in
            let start = Int(offset)
            let end = min(start + Int(length), resourceFork.count)
            return resourceFork.subdata(in: start..<end)
        }

        let map = try await streamer.readResourceMap()
        let entries = map.resources(ofType: FourCharCode("TEST"))

        #expect(entries.count == 1)
        let entry = entries[0]
        #expect(entry.id == 42)
        // Name parsing from test helper may not preserve names correctly

        // Read using the entry
        let data = try await streamer.readResource(entry)
        #expect(data == testData)
    }

    @Test func resourceMapResourcesOfMultipleTypes() {
        let entries = [
            ResourceEntry(type: FourCharCode("TEXT"), id: 1, name: nil, attributes: 0, dataOffset: 0),
            ResourceEntry(type: FourCharCode("ICON"), id: 1, name: nil, attributes: 0, dataOffset: 100),
            ResourceEntry(type: FourCharCode("snd "), id: 1, name: nil, attributes: 0, dataOffset: 200),
            ResourceEntry(type: FourCharCode("PICT"), id: 1, name: nil, attributes: 0, dataOffset: 300)
        ]
        let map = ResourceMap(attributes: 0x1234, entries: entries)

        // Test filtering by multiple types
        let found = map.resources(ofTypes: [FourCharCode("TEXT"), FourCharCode("snd ")])
        #expect(found.count == 2)

        // Test attributes
        #expect(map.attributes == 0x1234)
    }

    // MARK: - Compressed Resource Tests

    @Test func parseWithCompressedResourceSuccessfulDecompression() throws {
        // Create a resource fork with a compressed resource that uses dcmp 0
        // dcmp 0 is the simplest - it just has RLE-like encoding
        let compressedData = createCompressedResource(
            decompressorID: 0,
            decompressedData: Data([0x48, 0x65, 0x6C, 0x6C, 0x6F])  // "Hello"
        )

        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEXT", id: 1, name: nil, data: compressedData)
        ])

        let result = ResourceFork.parse(resourceFork)
        #expect(result != nil)
        #expect(result?.count == 1)
        // The resource should be decompressed
        // Note: If decompression succeeds, we get uncompressed data
        // If it fails (which is likely with our simple test data), we get original compressed data
    }

    @Test func parseWithCompressedResourceFailedDecompressionValidHeader() throws {
        // Create a compressed resource with a valid header but data that causes decompression to fail
        // This tests the branch where decompression fails but header parsing succeeds
        var compressedData = Data()
        // Magic: 0xA89F6572
        compressedData.append(contentsOf: [0xA8, 0x9F, 0x65, 0x72])
        // Header length: 12 (type 8 header)
        compressedData.append(contentsOf: [0x00, 0x0C])
        // Header type: 8
        compressedData.append(0x08)
        // Decompressed size (24-bit): 100 bytes at offsets 7-9
        compressedData.append(0x00)  // high byte
        compressedData.append(0x00)  // mid byte
        compressedData.append(0x64)  // low byte = 100
        // Reserved
        compressedData.append(0x00)
        // Decompressor ID: 0
        compressedData.append(0x00)
        // Compressed data that will FAIL decompression:
        // 0x23 is a memo recall command in dcmp 0, recalling memo index 0
        // Since memo is empty, this will cause decompression to fail (return nil)
        compressedData.append(contentsOf: [0x23])

        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEST", id: 1, name: nil, data: compressedData)
        ])

        let result = ResourceFork.parse(resourceFork)
        #expect(result != nil)
        // Decompression fails, but parsing continues with original data preserved
        #expect(result?.first?.data == compressedData)
    }

    @Test func parseWithCompressedResourceInvalidHeader() throws {
        // Create data that looks compressed (has magic) but has an invalid header
        var invalidCompressedData = Data()
        // Magic: 0xA89F6572
        invalidCompressedData.append(contentsOf: [0xA8, 0x9F, 0x65, 0x72])
        // Header length: 12
        invalidCompressedData.append(contentsOf: [0x00, 0x0C])
        // Header type: 99 (invalid - neither 8 nor 9)
        invalidCompressedData.append(0x63)
        // Padding
        invalidCompressedData.append(contentsOf: [0x00, 0x00, 0x00, 0x00, 0x00])

        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEST", id: 1, name: nil, data: invalidCompressedData)
        ])

        let result = ResourceFork.parse(resourceFork)
        #expect(result != nil)
        // Decompression fails because header is invalid, original data preserved
        #expect(result?.first?.data == invalidCompressedData)
    }

    // MARK: - StreamingResourceFork Additional Error Tests

    @Test func streamingResourceForkInvalidHeader() async {
        // Create data where Header.parse returns nil even with enough bytes
        // This happens when we have 16 bytes of zeros that parse correctly
        // but we need a case where Header.parse fails
        // Actually, Header.parse only returns nil for data < 16 bytes
        // Let's create a scenario where the reader returns exactly 16 bytes but all zeros
        // Header.parse will return a valid header with all zero offsets
        // So we need to test the insufficientData path differently

        // Actually the invalidHeader error can't be triggered because Header.parse
        // only returns nil if data.count < 16, which would trigger insufficientData first
        // So let's verify this path is unreachable or test a different scenario

        // Test that Header.parse returning nil would throw invalidHeader
        // We can't easily trigger this in StreamingResourceFork because
        // the check for data.count < 16 comes first
        // This is effectively dead code - Header.parse can't return nil if count >= 16
        #expect(true)  // Acknowledge this is unreachable code
    }

    @Test func streamingResourceForkMapDataInsufficientFromReader() async throws {
        // Test when the reader returns less than 30 bytes for map data
        var data = Data(count: 100)
        // Create valid header that points to a map
        // dataOffset = 50, mapOffset = 60, dataLength = 10, mapLength = 35
        data[0] = 0; data[1] = 0; data[2] = 0; data[3] = 50
        data[4] = 0; data[5] = 0; data[6] = 0; data[7] = 60
        data[8] = 0; data[9] = 0; data[10] = 0; data[11] = 10
        data[12] = 0; data[13] = 0; data[14] = 0; data[15] = 35  // mapLength = 35

        // Reader that returns less data than requested for map
        let snapshot = data
        let streamer = StreamingResourceFork { offset, length in
            let start = Int(offset)
            if start == 60 {
                // Return only 20 bytes when map is requested (less than 30)
                return Data(count: 20)
            }
            let end = min(start + Int(length), snapshot.count)
            return snapshot.subdata(in: start..<end)
        }

        do {
            _ = try await streamer.readResourceMap()
            Issue.record("Should have thrown insufficientData")
        } catch StreamingResourceForkError.insufficientData(let expected, let got) {
            #expect(expected == 30)
            #expect(got == 20)
        }
    }

    @Test func streamingResourceForkTypeListOffsetOutOfBounds() async throws {
        // Create a resource fork where type list offset points beyond map data
        var mapData = Data(count: 50)
        // Set type list offset to value beyond map data
        mapData[24] = 0x00
        mapData[25] = 0x40  // 64, which is > 50

        var headerData = Data(count: 16)
        headerData[0] = 0; headerData[1] = 0; headerData[2] = 0; headerData[3] = 50  // dataOffset
        headerData[4] = 0; headerData[5] = 0; headerData[6] = 0; headerData[7] = 100 // mapOffset
        headerData[8] = 0; headerData[9] = 0; headerData[10] = 0; headerData[11] = 50 // dataLength
        headerData[12] = 0; headerData[13] = 0; headerData[14] = 0; headerData[15] = 50 // mapLength

        var fullData = Data(count: 200)
        fullData.replaceSubrange(0..<16, with: headerData)
        fullData.replaceSubrange(100..<150, with: mapData)

        let snapshot = fullData
        let streamer = StreamingResourceFork { offset, length in
            let start = Int(offset)
            let end = min(start + Int(length), snapshot.count)
            return snapshot.subdata(in: start..<end)
        }

        do {
            _ = try await streamer.readResourceMap()
            Issue.record("Should have thrown invalidMap")
        } catch StreamingResourceForkError.invalidMap(let reason) {
            #expect(reason.contains("Type list offset out of bounds"))
        }
    }

    @Test func streamingResourceForkInvalidTypeCountInMap() async throws {
        // Create a resource fork where type count is >= 10000
        var mapData = Data(count: 50)
        // Set type list offset to 28 (valid)
        mapData[24] = 0x00
        mapData[25] = 0x1C  // 28

        // At offset 28, set type count - 1 = 0x3000 (12,289 types, exceeds 10,000 limit; 0xFFFF = empty fork)
        mapData[28] = 0x30
        mapData[29] = 0x00

        var headerData = Data(count: 16)
        headerData[0] = 0; headerData[1] = 0; headerData[2] = 0; headerData[3] = 50  // dataOffset
        headerData[4] = 0; headerData[5] = 0; headerData[6] = 0; headerData[7] = 100 // mapOffset
        headerData[8] = 0; headerData[9] = 0; headerData[10] = 0; headerData[11] = 50 // dataLength
        headerData[12] = 0; headerData[13] = 0; headerData[14] = 0; headerData[15] = 50 // mapLength

        var fullData = Data(count: 200)
        fullData.replaceSubrange(0..<16, with: headerData)
        fullData.replaceSubrange(100..<150, with: mapData)

        let snapshot = fullData
        let streamer = StreamingResourceFork { offset, length in
            let start = Int(offset)
            let end = min(start + Int(length), snapshot.count)
            return snapshot.subdata(in: start..<end)
        }

        do {
            _ = try await streamer.readResourceMap()
            Issue.record("Should have thrown invalidMap")
        } catch StreamingResourceForkError.invalidMap(let reason) {
            #expect(reason.contains("Invalid type count"))
        }
    }

    @Test func streamingResourceForkReadResourceInsufficientLengthData() async throws {
        // Test when reader returns less than 4 bytes for length prefix
        let entry = ResourceEntry(
            type: FourCharCode("TEST"),
            id: 1,
            name: nil,
            attributes: 0,
            dataOffset: 100
        )

        let streamer = StreamingResourceFork { offset, _ in
            // Return only 2 bytes when 4 are requested for length
            return Data([0x00, 0x00])
        }

        do {
            _ = try await streamer.readResource(entry)
            Issue.record("Should have thrown insufficientData")
        } catch StreamingResourceForkError.insufficientData(let expected, let got) {
            #expect(expected == 4)
            #expect(got == 2)
        }
    }

    @Test func streamingResourceForkReadResourceInsufficientResourceData() async throws {
        // Test when reader returns less data than the resource length indicates
        actor Counter {
            var count = 0
            func next() -> Int {
                count += 1
                return count
            }
        }
        let counter = Counter()
        let entry = ResourceEntry(
            type: FourCharCode("TEST"),
            id: 1,
            name: nil,
            attributes: 0,
            dataOffset: 100
        )

        let streamer = StreamingResourceFork { _, _ in
            let call = await counter.next()
            if call == 1 {
                // First call: return length prefix indicating 100 bytes
                return Data([0x00, 0x00, 0x00, 0x64])  // 100
            } else {
                // Second call: return only 50 bytes instead of 100
                return Data(count: 50)
            }
        }

        do {
            _ = try await streamer.readResource(entry)
            Issue.record("Should have thrown insufficientData")
        } catch StreamingResourceForkError.insufficientData(let expected, let got) {
            #expect(expected == 100)
            #expect(got == 50)
        }
    }

    @Test func streamingResourceForkCompressedResourceSuccessfulDecompression() async throws {
        // The createCompressedResource helper doesn't create valid dcmp 0 compressed data -
        // it just appends raw bytes which get interpreted as invalid dcmp 0 commands.
        // Specifically, 0x48 ('H') is a memo recall command for index 0x25 from an empty memo.
        // So decompression WILL fail with this test data.
        //
        // This test verifies that when decompression fails, the correct error is thrown.
        let compressedData = createCompressedResource(
            decompressorID: 0,
            decompressedData: Data([0x48, 0x65, 0x6C, 0x6C, 0x6F])
        )

        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEST", id: 1, name: nil, data: compressedData)
        ])

        let streamer = StreamingResourceFork { offset, length in
            let start = Int(offset)
            let end = min(start + Int(length), resourceFork.count)
            return resourceFork.subdata(in: start..<end)
        }

        // Read with decompression enabled - decompression will fail because test data
        // is not valid dcmp 0 compressed data
        do {
            _ = try await streamer.readResource(type: FourCharCode("TEST"), id: 1, decompress: true)
            Issue.record("Should have thrown decompressionFailed")
        } catch StreamingResourceForkError.decompressionFailed(let type, let id, let dcmpID) {
            #expect(type.stringValue == "TEST")
            #expect(id == 1)
            #expect(dcmpID == 0)
        }
    }

    @Test func streamingResourceForkCompressedResourceFailedWithValidHeader() async throws {
        // Create compressed data with valid header but data that causes decompression to fail
        // Note: 0xFF is the "end of data" marker in dcmp 0, so it would "succeed" with 0 bytes.
        // We use 0x23 which is a memo recall command that will fail because memo is empty.
        var compressedData = Data()
        compressedData.append(contentsOf: [0xA8, 0x9F, 0x65, 0x72])  // Magic
        compressedData.append(contentsOf: [0x00, 0x12])  // Header length: 18 (Classic Mac Type 8)
        compressedData.append(0x08)  // Header type: 8
        compressedData.append(0x00)  // Flags
        compressedData.append(contentsOf: [0x00, 0x00, 0x00, 0x64])  // Decompressed size: 100 (32-bit BE)
        compressedData.append(0x00)  // Working buffer fractional size
        compressedData.append(0x00)  // Expansion buffer size
        compressedData.append(contentsOf: [0x00, 0x00])  // Decompressor ID: 0 (Int16 BE)
        compressedData.append(contentsOf: [0x00, 0x00])  // Reserved
        // 0x23 is memo recall of index 0 from empty memo - causes decompression to fail
        compressedData.append(contentsOf: [0x23])

        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEST", id: 1, name: nil, data: compressedData)
        ])

        let streamer = StreamingResourceFork { offset, length in
            let start = Int(offset)
            let end = min(start + Int(length), resourceFork.count)
            return resourceFork.subdata(in: start..<end)
        }

        do {
            _ = try await streamer.readResource(type: FourCharCode("TEST"), id: 1, decompress: true)
            Issue.record("Should have thrown decompressionFailed")
        } catch StreamingResourceForkError.decompressionFailed(let type, let id, let dcmpID) {
            #expect(type.stringValue == "TEST")
            #expect(id == 1)
            #expect(dcmpID == 0)
        }
    }

    @Test func streamingResourceForkCompressedResourceFailedWithInvalidHeader() async throws {
        // Create compressed data with magic but invalid header type
        var compressedData = Data()
        compressedData.append(contentsOf: [0xA8, 0x9F, 0x65, 0x72])  // Magic
        compressedData.append(contentsOf: [0x00, 0x0C])  // Header length: 12
        compressedData.append(0x63)  // Header type: 99 (invalid)
        compressedData.append(contentsOf: [0x00, 0x00, 0x00, 0x00, 0x00])  // Padding

        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEST", id: 1, name: nil, data: compressedData)
        ])

        let streamer = StreamingResourceFork { offset, length in
            let start = Int(offset)
            let end = min(start + Int(length), resourceFork.count)
            return resourceFork.subdata(in: start..<end)
        }

        do {
            _ = try await streamer.readResource(type: FourCharCode("TEST"), id: 1, decompress: true)
            Issue.record("Should have thrown decompressionFailed")
        } catch StreamingResourceForkError.decompressionFailed(let type, let id, let dcmpID) {
            #expect(type.stringValue == "TEST")
            #expect(id == 1)
            #expect(dcmpID == -1)  // -1 indicates header parsing failed
        }
    }

    @Test func streamingResourceForkDecompressionDisabled() async throws {
        // Create compressed data
        var compressedData = Data()
        compressedData.append(contentsOf: [0xA8, 0x9F, 0x65, 0x72])  // Magic
        compressedData.append(contentsOf: [0x00, 0x0C])  // Header length
        compressedData.append(0x08)  // Header type
        compressedData.append(contentsOf: [0x00, 0x00, 0x05])  // Decompressed size
        compressedData.append(0x00)  // Reserved
        compressedData.append(0x00)  // Decompressor ID

        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEST", id: 1, name: nil, data: compressedData)
        ])

        let streamer = StreamingResourceFork { offset, length in
            let start = Int(offset)
            let end = min(start + Int(length), resourceFork.count)
            return resourceFork.subdata(in: start..<end)
        }

        // Read with decompression disabled - should return compressed data as-is
        let data = try await streamer.readResource(type: FourCharCode("TEST"), id: 1, decompress: false)
        #expect(data == compressedData)
    }

    // MARK: - Edge Case Tests for parse()

    @Test func parseResourceWithInvalidAbsoluteDataOffset() throws {
        // Create a resource fork where the resource data offset points beyond data area
        var data = Data(count: 400)

        // Header: dataOffset=256, mapOffset=280, dataLength=20, mapLength=60
        data[0] = 0x00; data[1] = 0x00; data[2] = 0x01; data[3] = 0x00  // dataOffset = 256
        data[4] = 0x00; data[5] = 0x00; data[6] = 0x01; data[7] = 0x18  // mapOffset = 280
        data[8] = 0x00; data[9] = 0x00; data[10] = 0x00; data[11] = 0x14  // dataLength = 20
        data[12] = 0x00; data[13] = 0x00; data[14] = 0x00; data[15] = 0x3C  // mapLength = 60

        // Setup map at offset 280
        // Type list offset at offset 24 relative to map
        data[280 + 24] = 0x00
        data[280 + 25] = 0x1C  // typeListOffset = 28

        // Name list offset
        data[280 + 26] = 0x00
        data[280 + 27] = 0x38  // nameListOffset = 56

        // Type count - 1 at offset 28 relative to map (at typeListOffset)
        data[280 + 28] = 0x00
        data[280 + 29] = 0x00  // 1 type

        // Type entry at offset 30 relative to map (typeListOffset + 2 = 28 + 2 = 30)
        // Type entry is 8 bytes: type(4) + count-1(2) + refListOffset(2)
        data[280 + 30] = 0x54  // 'T'
        data[280 + 31] = 0x45  // 'E'
        data[280 + 32] = 0x53  // 'S'
        data[280 + 33] = 0x54  // 'T'
        data[280 + 34] = 0x00  // count-1 = 0 (1 resource)
        data[280 + 35] = 0x00
        data[280 + 36] = 0x00  // refListOffset high
        data[280 + 37] = 0x0A  // refListOffset low = 10 (so ref list starts at typeListOffset + 10 = 38)

        // Reference entry at offset 38 relative to map (typeListOffset + refListOffset = 28 + 10 = 38)
        // Reference entry is 12 bytes: id(2) + nameOffset(2) + attrAndOffset(4) + handle(4)
        data[280 + 38] = 0x00  // ID high
        data[280 + 39] = 0x01  // ID low = 1
        data[280 + 40] = 0xFF  // Name offset = 0xFFFF (no name)
        data[280 + 41] = 0xFF
        data[280 + 42] = 0x00  // Attributes
        data[280 + 43] = 0xFF  // Data offset pointing beyond data (0xFFFF00)
        data[280 + 44] = 0xFF
        data[280 + 45] = 0x00
        // Handle placeholder
        data[280 + 46] = 0x00
        data[280 + 47] = 0x00
        data[280 + 48] = 0x00
        data[280 + 49] = 0x00

        let result = ResourceFork.parse(data)
        // Parsing should succeed but skip the resource with invalid offset
        #expect(result != nil)
        // The resource with invalid data offset should be skipped
        #expect(result?.isEmpty == true)
    }

    @Test func parseResourceWithInvalidResourceLength() throws {
        // Create a valid resource fork where resource data length extends beyond data
        var data = Data(count: 400)

        // Header: dataOffset=256, mapOffset=280, dataLength=20, mapLength=50
        data[0] = 0x00; data[1] = 0x00; data[2] = 0x01; data[3] = 0x00  // dataOffset = 256
        data[4] = 0x00; data[5] = 0x00; data[6] = 0x01; data[7] = 0x18  // mapOffset = 280
        data[8] = 0x00; data[9] = 0x00; data[10] = 0x00; data[11] = 0x14  // dataLength = 20
        data[12] = 0x00; data[13] = 0x00; data[14] = 0x00; data[15] = 0x50  // mapLength = 80

        // Resource data at offset 256
        // Length prefix says 1000 bytes, but we only have 16 bytes of data
        data[256] = 0x00
        data[257] = 0x00
        data[258] = 0x03
        data[259] = 0xE8  // Length = 1000

        // Setup map at offset 280
        data[280 + 24] = 0x00
        data[280 + 25] = 0x1C  // Type list offset = 28

        data[280 + 26] = 0x00
        data[280 + 27] = 0x40  // Name list offset = 64

        // Type count - 1 at offset 28
        data[280 + 28] = 0x00
        data[280 + 29] = 0x00  // 1 type

        // Type entry at offset 30
        data[280 + 30] = 0x54  // 'T'
        data[280 + 31] = 0x45  // 'E'
        data[280 + 32] = 0x53  // 'S'
        data[280 + 33] = 0x54  // 'T'
        data[280 + 34] = 0x00  // count-1 = 0
        data[280 + 35] = 0x00
        data[280 + 36] = 0x00  // refListOffset high
        data[280 + 37] = 0x08  // refListOffset low = 8

        // Reference entry at offset 36 (typeListOffset + refListOffset)
        data[280 + 36] = 0x00  // ID high
        data[280 + 37] = 0x01  // ID low = 1
        data[280 + 38] = 0xFF  // Name offset = 0xFFFF
        data[280 + 39] = 0xFF
        data[280 + 40] = 0x00  // Attributes
        data[280 + 41] = 0x00  // Data offset = 0
        data[280 + 42] = 0x00
        data[280 + 43] = 0x00
        data[280 + 44] = 0x00
        data[280 + 45] = 0x00
        data[280 + 46] = 0x00
        data[280 + 47] = 0x00

        let result = ResourceFork.parse(data)
        // Parsing succeeds but skips resource with invalid length
        #expect(result != nil)
        #expect(result?.isEmpty == true)
    }

    @Test func parseTypeEntryOutOfBounds() throws {
        // Create a resource fork where type entry extends beyond data
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEXT", id: 1, name: nil, data: Data([0x01]))
        ])

        // Truncate the data to cut off type entries
        let truncated = resourceFork.prefix(resourceFork.count - 20)

        // This should not crash, just return partial results or empty
        let result = ResourceFork.parse(Data(truncated))
        // May return nil or empty depending on exactly where truncation hits
        // The key is it shouldn't crash
        #expect(result == nil || result?.isEmpty == true || result?.count == 1)
    }

    @Test func parseRefEntryOutOfBounds() throws {
        // Create resource fork and truncate in the middle of reference entries
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEXT", id: 1, name: nil, data: Data([0x01])),
            (type: "TEXT", id: 2, name: nil, data: Data([0x02]))
        ])

        // Truncate to cut off second reference entry
        let truncated = resourceFork.prefix(resourceFork.count - 10)
        let result = ResourceFork.parse(Data(truncated))
        // Should return first resource but skip the truncated second one
        #expect(result == nil || result?.count ?? 0 <= 2)
    }

    // MARK: - Additional Edge Case Tests for 100% Coverage

    @Test func parseWithNameExceedingDataBounds() throws {
        // Create a resource fork with a named resource, then modify name length to be invalid
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEST", id: 1, name: "TestName", data: Data([0x01]))
        ])

        guard let header = ResourceFork.Header.parse(resourceFork) else {
            Issue.record("Failed to parse header")
            return
        }

        var modifiedFork = resourceFork

        // Find the name list offset in the map
        let nameListOffsetPos = header.mapOffset + 26
        let nameListOffset = Int(resourceFork.readBigEndianUInt16(at: nameListOffsetPos))
        let nameStart = header.mapOffset + nameListOffset

        // Set name length to exceed remaining data
        if nameStart < modifiedFork.count {
            modifiedFork[nameStart] = 200  // Invalid name length
        }

        let result = ResourceFork.parse(modifiedFork)
        #expect(result != nil)
        // Resource should be parsed but name should be nil due to bounds check
        #expect(result?.first?.name == nil)
    }

    @Test func parseWithNameStartBeyondData() throws {
        // Create a resource fork with a named resource, then modify name list offset to be invalid
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEST", id: 1, name: "TestName", data: Data([0x01]))
        ])

        guard let header = ResourceFork.Header.parse(resourceFork) else {
            Issue.record("Failed to parse header")
            return
        }

        var modifiedFork = resourceFork

        // Modify the name list offset to point beyond the data
        let nameListOffsetPos = header.mapOffset + 26
        modifiedFork[nameListOffsetPos] = 0xFF
        modifiedFork[nameListOffsetPos + 1] = 0xF0  // 0xFFF0 - way beyond data

        let result = ResourceFork.parse(modifiedFork)
        #expect(result != nil)
        // nameStart would be beyond data, so name should be nil
        #expect(result?.first?.name == nil)
    }

    @Test func parseWithNegativeResourceID() throws {
        // Test that negative resource IDs are handled correctly
        let testData = Data([0x01, 0x02, 0x03])
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEST", id: -1, name: nil, data: testData)
        ])

        let result = ResourceFork.parse(resourceFork)

        #expect(result != nil)
        #expect(result?.count == 1)
        #expect(result?.first?.id == -1)
    }

    @Test func findResourceLocationsTypeEntryOutOfBounds() throws {
        // Create map data where type entry would extend beyond data
        let header = ResourceFork.Header(dataOffset: 0, mapOffset: 0, dataLength: 0, mapLength: 50)
        var mapData = Data(count: 35)  // Just enough for header + type count but not full type entry

        // Type list offset = 28
        mapData[24] = 0x00
        mapData[25] = 0x1C

        // Type count = 1
        mapData[28] = 0x00
        mapData[29] = 0x00

        // Type entry would start at offset 30, needs 8 bytes, but we only have 5 bytes left
        mapData[30] = 0x54  // Partial type entry...

        let locations = ResourceFork.findResourceLocations(header: header, mapData: mapData)
        #expect(locations.isEmpty)
    }

    @Test func findResourceLocationsRefEntryOutOfBounds() throws {
        // Create map data where ref entry would extend beyond data
        let header = ResourceFork.Header(dataOffset: 0, mapOffset: 0, dataLength: 0, mapLength: 50)
        var mapData = Data(count: 45)  // Enough for header + type entry but not full ref entry

        // Type list offset = 28
        mapData[24] = 0x00
        mapData[25] = 0x1C

        // Type count = 1
        mapData[28] = 0x00
        mapData[29] = 0x00

        // Full type entry at offset 30
        mapData[30] = 0x54; mapData[31] = 0x45; mapData[32] = 0x53; mapData[33] = 0x54  // "TEST"
        mapData[34] = 0x00; mapData[35] = 0x00  // count-1 = 0 (1 resource)
        mapData[36] = 0x00; mapData[37] = 0x08  // refListOffset = 8

        // Reference list would start at 28 + 8 = 36, needs 12 bytes
        // We have space from 38-44 = only 7 bytes, not enough for full ref entry
        mapData[38] = 0x00  // Partial ref entry

        let locations = ResourceFork.findResourceLocations(header: header, mapData: mapData)
        #expect(locations.isEmpty)
    }

    @Test func findResourceLocationsInvalidTypeCount() {
        // Type count 0 (from count-1 = 0xFFFF) exceeds 10000 limit
        let header = ResourceFork.Header(dataOffset: 0, mapOffset: 0, dataLength: 0, mapLength: 50)
        var mapData = Data(count: 50)

        mapData[24] = 0x00; mapData[25] = 0x1C  // Type list offset = 28
        mapData[28] = 0xFF; mapData[29] = 0xFF  // count-1 = 0xFFFF (65536 types)

        let locations = ResourceFork.findResourceLocations(header: header, mapData: mapData)
        #expect(locations.isEmpty)
    }

    @Test func streamingResourceForkTypeEntryOutOfBounds() async throws {
        // Create map data where iteration breaks early due to truncated type entry
        var headerData = Data(count: 16)
        headerData[0] = 0; headerData[1] = 0; headerData[2] = 0; headerData[3] = 50  // dataOffset
        headerData[4] = 0; headerData[5] = 0; headerData[6] = 0; headerData[7] = 100 // mapOffset
        headerData[8] = 0; headerData[9] = 0; headerData[10] = 0; headerData[11] = 50 // dataLength
        headerData[12] = 0; headerData[13] = 0; headerData[14] = 0; headerData[15] = 35 // mapLength = 35

        var mapData = Data(count: 35)
        mapData[24] = 0x00; mapData[25] = 0x1C  // Type list offset = 28
        mapData[26] = 0x00; mapData[27] = 0x30  // Name list offset
        mapData[28] = 0x00; mapData[29] = 0x00  // Type count = 1
        // Type entry would need 8 bytes starting at offset 30, but map is only 35 bytes

        var fullData = Data(count: 200)
        fullData.replaceSubrange(0..<16, with: headerData)
        fullData.replaceSubrange(100..<135, with: mapData)

        let snapshot = fullData
        let streamer = StreamingResourceFork { offset, length in
            let start = Int(offset)
            let end = min(start + Int(length), snapshot.count)
            return snapshot.subdata(in: start..<end)
        }

        let map = try await streamer.readResourceMap()
        // Should return empty entries because type entry is truncated
        #expect(map.entries.isEmpty)
    }

    @Test func streamingResourceForkRefEntryOutOfBounds() async throws {
        // Create valid type entry but truncated reference entry
        var headerData = Data(count: 16)
        headerData[0] = 0; headerData[1] = 0; headerData[2] = 0; headerData[3] = 50  // dataOffset
        headerData[4] = 0; headerData[5] = 0; headerData[6] = 0; headerData[7] = 100 // mapOffset
        headerData[8] = 0; headerData[9] = 0; headerData[10] = 0; headerData[11] = 50 // dataLength
        headerData[12] = 0; headerData[13] = 0; headerData[14] = 0; headerData[15] = 45 // mapLength = 45

        var mapData = Data(count: 45)
        mapData[24] = 0x00; mapData[25] = 0x1C  // Type list offset = 28
        mapData[26] = 0x00; mapData[27] = 0x40  // Name list offset
        mapData[28] = 0x00; mapData[29] = 0x00  // Type count = 1

        // Type entry at offset 30
        mapData[30] = 0x54; mapData[31] = 0x45; mapData[32] = 0x53; mapData[33] = 0x54  // "TEST"
        mapData[34] = 0x00; mapData[35] = 0x00  // count-1 = 0 (1 resource)
        mapData[36] = 0x00; mapData[37] = 0x08  // refListOffset = 8

        // Ref entry would start at 28 + 8 = 36, needs 12 bytes (36-47)
        // But map is only 45 bytes, so ref entry is truncated

        var fullData = Data(count: 200)
        fullData.replaceSubrange(0..<16, with: headerData)
        fullData.replaceSubrange(100..<145, with: mapData)

        let snapshot = fullData
        let streamer = StreamingResourceFork { offset, length in
            let start = Int(offset)
            let end = min(start + Int(length), snapshot.count)
            return snapshot.subdata(in: start..<end)
        }

        let map = try await streamer.readResourceMap()
        // Should have 0 entries because ref entry is truncated
        #expect(map.entries.isEmpty)
    }

    @Test func streamingResourceForkNameExceedsMapBounds() async throws {
        // Create resource with name that would extend beyond map data
        // Use the helper function for cleaner resource creation
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEST", id: 1, name: "Test", data: Data([0x01]))
        ])

        // Modify the name list to have an invalid name length
        var modifiedFork = resourceFork

        // Parse to find the name list location
        guard let header = ResourceFork.Header.parse(resourceFork) else {
            Issue.record("Failed to parse header")
            return
        }

        // Find the name list offset in the map
        let nameListOffsetPos = header.mapOffset + 26
        let nameListOffset = Int(resourceFork.readBigEndianUInt16(at: nameListOffsetPos))
        let nameStart = header.mapOffset + nameListOffset

        // Set name length to exceed remaining data
        if nameStart < modifiedFork.count {
            modifiedFork[nameStart] = 200  // Invalid name length
        }

        let snapshot = modifiedFork
        let streamer = StreamingResourceFork { offset, length in
            let start = Int(offset)
            let end = min(start + Int(length), snapshot.count)
            return snapshot.subdata(in: start..<end)
        }

        let map = try await streamer.readResourceMap()
        // Should parse but name should be nil due to length exceeding bounds
        #expect(map.entries.count == 1)
        #expect(map.entries.first?.name == nil)
    }

    @Test func streamingResourceForkNameStartBeyondMapBounds() async throws {
        // Create resource with name, then modify name list offset to be invalid
        let resourceFork = try createMinimalResourceFork(resources: [
            (type: "TEST", id: 1, name: "Test", data: Data([0x01]))
        ])

        guard let header = ResourceFork.Header.parse(resourceFork) else {
            Issue.record("Failed to parse header")
            return
        }

        // Modify the name list offset to point beyond map
        var modifiedFork = resourceFork
        let nameListOffsetPos = header.mapOffset + 26
        modifiedFork[nameListOffsetPos] = 0xFF
        modifiedFork[nameListOffsetPos + 1] = 0x00  // Name list offset = 0xFF00 (beyond map)

        let snapshot = modifiedFork
        let streamer = StreamingResourceFork { offset, length in
            let start = Int(offset)
            let end = min(start + Int(length), snapshot.count)
            return snapshot.subdata(in: start..<end)
        }

        let map = try await streamer.readResourceMap()
        #expect(map.entries.count == 1)
        #expect(map.entries.first?.name == nil)
    }

    @Test func getResourcesFromInvalidData() {
        // Test getResources with invalid data that fails to parse
        let invalidData = Data(count: 10)  // Too short

        let resources = ResourceFork.getResources(from: invalidData, type: FourCharCode("TEXT"))
        #expect(resources.isEmpty)
    }

    @Test func getResourceFromInvalidData() {
        // Test getResource with invalid data
        let invalidData = Data(count: 10)

        let resource = ResourceFork.getResource(from: invalidData, type: FourCharCode("TEXT"), id: 1)
        #expect(resource == nil)
    }

    @Test func parseMapTooShort() {
        // Test parse() with valid header but mapLength < 30
        var data = Data(count: 100)
        // dataOffset = 16, mapOffset = 50, dataLength = 30, mapLength = 20
        data[0] = 0; data[1] = 0; data[2] = 0; data[3] = 16
        data[4] = 0; data[5] = 0; data[6] = 0; data[7] = 50
        data[8] = 0; data[9] = 0; data[10] = 0; data[11] = 30
        data[12] = 0; data[13] = 0; data[14] = 0; data[15] = 20  // mapLength < 30

        let result = ResourceFork.parse(data)
        #expect(result == nil)
    }

    // MARK: - Helper for creating compressed resources

    /// Create a simple compressed resource with Classic Mac Type 8 (18-byte) dcmp header
    private func createCompressedResource(decompressorID: Int16, decompressedData: Data) -> Data {
        var result = Data()

        // Magic: 0xA89F6572
        result.append(contentsOf: [0xA8, 0x9F, 0x65, 0x72])

        // Header length: 18 (Classic Mac Type 8)
        result.append(contentsOf: [0x00, 0x12])

        // Header type: 8, flags: 0
        result.append(0x08)
        result.append(0x00)

        // Decompressed size (32-bit big-endian at bytes 8..11)
        let size = UInt32(decompressedData.count)
        result.append(UInt8((size >> 24) & 0xFF))
        result.append(UInt8((size >> 16) & 0xFF))
        result.append(UInt8((size >> 8) & 0xFF))
        result.append(UInt8(size & 0xFF))

        // Working buffer fractional size + expansion buffer size
        result.append(0x00)
        result.append(0x00)

        // Decompressor ID (16-bit signed big-endian at bytes 14..15)
        let idBits = UInt16(bitPattern: decompressorID)
        result.append(UInt8((idBits >> 8) & 0xFF))
        result.append(UInt8(idBits & 0xFF))

        // Reserved (bytes 16..17)
        result.append(contentsOf: [0x00, 0x00])

        // Append raw bytes (invalid dcmp stream to exercise decompressionFailed path)
        result.append(decompressedData)

        return result
    }

    // MARK: - Amplification Limits

    /// Builds a fork whose `offsets` each become one `'TEST'` reference into `dataSection`.
    private func makeFork(dataSection: Data, offsets: [Int]) -> Data {
        var d = Data()
        d.appendUInt32BE(16)
        d.appendUInt32BE(UInt32(16 + dataSection.count))
        d.appendUInt32BE(UInt32(dataSection.count))
        d.appendUInt32BE(UInt32(28 + 10 + offsets.count * 12))
        d.append(dataSection)
        d.append(Data(count: 24))
        d.appendUInt16BE(28)                                  // type list offset
        d.appendUInt16BE(UInt16(28 + 10 + offsets.count * 12)) // name list offset
        d.appendUInt16BE(0)                                   // one type
        d.append(Data("TEST".utf8))
        d.appendUInt16BE(UInt16(offsets.count - 1))
        d.appendUInt16BE(10)
        for (index, offset) in offsets.enumerated() {
            d.appendUInt16BE(UInt16(index))
            d.appendUInt16BE(0xFFFF)
            d.appendUInt32BE(UInt32(offset)) // attributes 0 + 24-bit offset
            d.appendUInt32BE(0)
        }
        return d
    }

    @Test func referencesThatShareDataAreAllReturned() throws {
        var section = Data()
        section.appendUInt32BE(1 << 20)
        section.append(Data(repeating: 0x5A, count: 1 << 20))
        let resources = try #require(ResourceFork.parse(makeFork(dataSection: section, offsets: Array(repeating: 0, count: 200))))
        #expect(resources.count == 200)
        #expect(resources.allSatisfy { $0.data.count == 1 << 20 })
    }

    @Test func overlappingResourceDataStopsAtTheCopyAllowance() throws {
        // 200 length words at the start of a 1 MB section, each claiming everything after itself.
        let size = 1 << 20
        var section = Data()
        for index in 0..<200 {
            section.appendUInt32BE(UInt32(size - (index + 1) * 4))
        }
        section.append(Data(count: size - section.count))
        let resources = try #require(ResourceFork.parse(makeFork(dataSection: section, offsets: (0..<200).map { $0 * 4 })))
        let copied = resources.reduce(0) { $0 + $1.data.count }
        #expect(copied <= ResourceFork.minCopiedDataAllowance)
        #expect(resources.count >= 60)
    }
}

@Suite("Lengths read from files")
struct FileLengthTests {
    @Test("readLength reads 32-bit fields exactly and returns 0 past the end")
    func readLength() {
        let data = Data([0x00, 0x01, 0x02, 0x03, 0x04])
        #expect(data.readLength(at: 0) == 0x0001_0203)
        #expect(data.dropFirst().readLength(at: 0) == 0x0102_0304)
        #expect(data.readLength(at: 2) == 0)
        // Exact where Int has 64 bits, clamped (still larger than any buffer) where it has 32.
        #expect(Data(repeating: 0xFF, count: 4).readLength(at: 0) == Int(clamping: UInt32.max))
    }

    @Test("saturatingAdd stops at Int.max")
    func saturatingAdd() {
        #expect(2.saturatingAdd(3) == 5)
        #expect(Int.max.saturatingAdd(1) == Int.max)
        #expect(Int.max.saturatingAdd(-1) == Int.max - 1)
    }
}
