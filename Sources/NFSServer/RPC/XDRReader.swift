// XDRReader.swift
// NFSServer
//
// XDR (External Data Representation) decoder for ONC RPC
// XDR is big-endian with 4-byte alignment

import Foundation

/// Reads XDR-encoded data according to RFC 4506
public struct XDRReader {
    private var data: Data
    private var offset: Int

    public init(data: Data) {
        self.data = data
        self.offset = 0
    }

    /// Remaining bytes available to read
    public var remaining: Int {
        return max(0, data.count - offset)
    }

    /// Current read position
    public var position: Int {
        return offset
    }

    /// Check if we have at least n bytes remaining
    public func hasRemaining(_ count: Int) -> Bool {
        return remaining >= count
    }

    // MARK: - Basic Types

    /// Read a 32-bit signed integer
    public mutating func readInt32() throws -> Int32 {
        guard remaining >= 4 else {
            throw XDRError.insufficientData
        }
        let value = Int32(bigEndian: data.withUnsafeBytes {
            $0.load(fromByteOffset: offset, as: Int32.self)
        })
        offset += 4
        return value
    }

    /// Read a 32-bit unsigned integer
    public mutating func readUInt32() throws -> UInt32 {
        guard remaining >= 4 else {
            throw XDRError.insufficientData
        }
        let value = UInt32(bigEndian: data.withUnsafeBytes {
            $0.load(fromByteOffset: offset, as: UInt32.self)
        })
        offset += 4
        return value
    }

    /// Read a 64-bit signed integer (hyper)
    public mutating func readInt64() throws -> Int64 {
        guard remaining >= 8 else {
            throw XDRError.insufficientData
        }
        let value = Int64(bigEndian: data.withUnsafeBytes {
            $0.load(fromByteOffset: offset, as: Int64.self)
        })
        offset += 8
        return value
    }

    /// Read a 64-bit unsigned integer (unsigned hyper)
    public mutating func readUInt64() throws -> UInt64 {
        guard remaining >= 8 else {
            throw XDRError.insufficientData
        }
        let value = UInt64(bigEndian: data.withUnsafeBytes {
            $0.load(fromByteOffset: offset, as: UInt64.self)
        })
        offset += 8
        return value
    }

    /// Read a boolean (encoded as int32: 0=false, 1=true)
    public mutating func readBool() throws -> Bool {
        let value = try readUInt32()
        return value != 0
    }

    // MARK: - Variable-Length Types

    /// Read an opaque byte array with explicit length (variable-length opaque)
    public mutating func readOpaque() throws -> Data {
        let length = try readUInt32()
        return try readFixedOpaque(Int(length))
    }

    /// Read a fixed-length opaque byte array (padded to 4-byte boundary)
    public mutating func readFixedOpaque(_ length: Int) throws -> Data {
        guard remaining >= length else {
            throw XDRError.insufficientData
        }
        let value = data.subdata(in: offset..<(offset + length))
        offset += length
        // Skip padding to 4-byte boundary
        let padding = (4 - (length % 4)) % 4
        offset += padding
        return value
    }

    /// Read a string (encoded as variable-length opaque)
    public mutating func readString() throws -> String {
        let opaque = try readOpaque()
        guard let string = String(data: opaque, encoding: .utf8) else {
            throw XDRError.invalidString
        }
        return string
    }

    /// Read fixed-size raw bytes (no padding)
    public mutating func readBytes(_ count: Int) throws -> Data {
        guard remaining >= count else {
            throw XDRError.insufficientData
        }
        let value = data.subdata(in: offset..<(offset + count))
        offset += count
        return value
    }

    /// Skip n bytes
    public mutating func skip(_ count: Int) throws {
        guard remaining >= count else {
            throw XDRError.insufficientData
        }
        offset += count
    }

    /// Read remaining data as raw bytes
    public mutating func readRemaining() -> Data {
        let value = data.subdata(in: offset..<data.count)
        offset = data.count
        return value
    }
}

/// XDR encoding/decoding errors
public enum XDRError: Error {
    case insufficientData
    case invalidString
    case valueTooLarge
}
