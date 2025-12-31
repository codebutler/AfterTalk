// DataReaderTests.swift
// Tests
//
// Unit tests for DataReader

import XCTest
@testable import Utilities

final class DataReaderTests: XCTestCase {

    func testReadUInt8() throws {
        let data = Data([0x42])
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readUInt8(), 0x42)
    }

    func testReadUInt16BigEndian() throws {
        let data = Data([0x12, 0x34])
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readUInt16(), 0x1234)
    }

    func testReadUInt32BigEndian() throws {
        let data = Data([0x12, 0x34, 0x56, 0x78])
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readUInt32(), 0x12345678)
    }

    func testReadInt32Negative() throws {
        let data = Data([0xFF, 0xFF, 0xFF, 0xFE])  // -2 in big endian
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readInt32(), -2)
    }

    func testReadPascalString() throws {
        let data = Data([0x05, 0x48, 0x65, 0x6C, 0x6C, 0x6F])  // "Hello"
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readPascalString(), "Hello")
    }

    func testReadPascalStringEmpty() throws {
        let data = Data([0x00])
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readPascalString(), "")
    }

    func testReadData() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04, 0x05])
        var reader = DataReader(data: data)
        _ = try reader.readUInt8()
        let subdata = try reader.readData(count: 3)
        XCTAssertEqual(subdata, Data([0x02, 0x03, 0x04]))
    }

    func testInsufficientData() throws {
        let data = Data([0x01])
        var reader = DataReader(data: data)
        XCTAssertThrowsError(try reader.readUInt32()) { error in
            guard case DataReaderError.insufficientData = error else {
                XCTFail("Expected insufficientData error")
                return
            }
        }
    }

    func testSkip() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04])
        var reader = DataReader(data: data)
        try reader.skip(2)
        XCTAssertEqual(try reader.readUInt8(), 0x03)
    }

    func testAlign() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04])
        var reader = DataReader(data: data)
        _ = try reader.readUInt8()  // offset is now 1
        reader.align(to: 2)          // should move to 2
        XCTAssertEqual(try reader.readUInt8(), 0x03)
    }

    func testRemaining() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04])
        var reader = DataReader(data: data)
        XCTAssertEqual(reader.remaining, 4)
        _ = try reader.readUInt16()
        XCTAssertEqual(reader.remaining, 2)
    }
}
