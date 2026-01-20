// XDRWriter.swift
// NFSServer
//
// XDR (External Data Representation) encoder for ONC RPC
// XDR is big-endian with 4-byte alignment

import Foundation

/// Writes XDR-encoded data according to RFC 4506
public struct XDRWriter {
    private var data: Data

    public init() {
        self.data = Data()
    }

    public init(capacity: Int) {
        self.data = Data(capacity: capacity)
    }

    /// Get the encoded data
    public var bytes: Data {
        return data
    }

    /// Current size of encoded data
    public var count: Int {
        return data.count
    }

    // MARK: - Basic Types

    /// Write a 32-bit signed integer
    public mutating func writeInt32(_ value: Int32) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) {
            data.append(contentsOf: $0)
        }
    }

    /// Write a 32-bit unsigned integer
    public mutating func writeUInt32(_ value: UInt32) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) {
            data.append(contentsOf: $0)
        }
    }

    /// Write a 64-bit signed integer (hyper)
    public mutating func writeInt64(_ value: Int64) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) {
            data.append(contentsOf: $0)
        }
    }

    /// Write a 64-bit unsigned integer (unsigned hyper)
    public mutating func writeUInt64(_ value: UInt64) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) {
            data.append(contentsOf: $0)
        }
    }

    /// Write a boolean (encoded as int32: 0=false, 1=true)
    public mutating func writeBool(_ value: Bool) {
        writeUInt32(value ? 1 : 0)
    }

    // MARK: - Variable-Length Types

    /// Write an opaque byte array with length prefix (variable-length opaque)
    public mutating func writeOpaque(_ value: Data) {
        writeUInt32(UInt32(value.count))
        writeFixedOpaque(value)
    }

    /// Write a fixed-length opaque byte array (padded to 4-byte boundary)
    public mutating func writeFixedOpaque(_ value: Data) {
        data.append(value)
        // Add padding to 4-byte boundary
        let padding = (4 - (value.count % 4)) % 4
        if padding > 0 {
            data.append(contentsOf: repeatElement(UInt8(0), count: padding))
        }
    }

    /// Write a string (encoded as variable-length opaque)
    public mutating func writeString(_ value: String) {
        let bytes = Data(value.utf8)
        writeOpaque(bytes)
    }

    /// Write raw bytes (no length prefix, no padding)
    public mutating func writeBytes(_ value: Data) {
        data.append(value)
    }

    /// Write raw bytes from a byte array
    public mutating func writeBytes(_ bytes: [UInt8]) {
        data.append(contentsOf: bytes)
    }

    /// Append another XDRWriter's data
    public mutating func append(_ other: XDRWriter) {
        data.append(other.data)
    }

    /// Append raw data
    public mutating func append(_ otherData: Data) {
        data.append(otherData)
    }

    // MARK: - NFS3-specific helpers

    /// Write an NFS3 file handle (variable-length opaque, max 64 bytes)
    public mutating func writeFileHandle(_ handle: Data) {
        writeOpaque(handle)
    }

    /// Write an NFS3 filename (string)
    public mutating func writeFilename(_ name: String) {
        writeString(name)
    }

    /// Write an optional value - writes 1 + value if present, 0 if nil
    public mutating func writeOptional<T>(_ value: T?, writer: (inout XDRWriter, T) -> Void) {
        if let v = value {
            writeUInt32(1)  // present
            writer(&self, v)
        } else {
            writeUInt32(0)  // absent
        }
    }
}
