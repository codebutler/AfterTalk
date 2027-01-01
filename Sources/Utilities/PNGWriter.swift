// PNGWriter.swift
// Utilities

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// The one writer of PNG files (ISO/IEC 15948, also RFC 2083), for every platform.
///
/// It writes 8-bit RGBA pictures without interlacing, and every row with filter type 0 (None).
public enum PNGWriter {
    /// The first 8 bytes of every PNG file (ISO/IEC 15948 §5.2).
    public static let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    /// A PNG file with the given pixels.
    ///
    /// - Parameters:
    ///   - rgba: Four bytes per pixel, row by row. Rows that are missing at the end are left out.
    ///   - pixelsPerMeter: The resolution for a `pHYs` chunk (§11.3.5.3), for pictures that get printed.
    ///   - compress: Turns the rows into a zlib stream. The default stores them without compression.
    public static func png(
        width: Int,
        height: Int,
        rgba: [UInt8],
        pixelsPerMeter: (x: UInt32, y: UInt32)? = nil,
        compress: ([UInt8]) -> Data = storedZlibStream
    ) -> Data {
        var file = Data(signature)

        // IHDR (§11.2.2): size, 8 bits per sample, color type 6 (RGBA), then deflate, adaptive
        // filtering and no interlacing, which are all 0.
        appendChunk("IHDR", UInt32(width).bigEndianBytes + UInt32(height).bigEndianBytes + [8, 6, 0, 0, 0], to: &file)
        if let pixelsPerMeter {
            // The last byte says that the unit is the meter.
            appendChunk("pHYs", pixelsPerMeter.x.bigEndianBytes + pixelsPerMeter.y.bigEndianBytes + [1], to: &file)
        }

        // Each row starts with its filter type (§9.2).
        let rowLength = width * 4
        var rows = [UInt8]()
        rows.reserveCapacity(height * (1 + rowLength))
        for row in 0..<height {
            rows.append(0)
            let start = min(rgba.count, row * rowLength)
            rows.append(contentsOf: rgba[start..<min(rgba.count, start + rowLength)])
        }
        appendChunk("IDAT", compress(rows), to: &file)
        appendChunk("IEND", [], to: &file)
        return file
    }

    /// A zlib stream (RFC 1950) that holds `bytes` in stored blocks (RFC 1951 §3.2.4), which need no compressor.
    public static func storedZlibStream(_ bytes: [UInt8]) -> Data {
        let blockLimit = 65_535
        var stream = Data(capacity: bytes.count + (bytes.count / blockLimit + 1) * 5 + 6)
        stream.append(contentsOf: [0x78, 0x01])
        var start = 0
        while start < bytes.count {
            let end = min(bytes.count, start + blockLimit)
            let length = UInt16(end - start)
            // 1 marks the last block. The length and its complement are little-endian.
            stream.append(end == bytes.count ? 1 : 0)
            stream.append(contentsOf: [UInt8(length & 0xFF), UInt8(length >> 8), UInt8(~length & 0xFF), UInt8(~length >> 8)])
            stream.append(contentsOf: bytes[start..<end])
            start = end
        }
        stream.append(contentsOf: adler32(bytes).bigEndianBytes)
        return stream
    }

    /// A chunk is its length, its type, its data and a checksum over type and data (§5.3).
    private static func appendChunk(_ type: String, _ data: some Collection<UInt8>, to file: inout Data) {
        file.append(contentsOf: UInt32(data.count).bigEndianBytes)
        file.append(contentsOf: type.utf8)
        file.append(contentsOf: data)
        file.append(contentsOf: CRC32.pngChunk(type: type.utf8, data: data).bigEndianBytes)
    }
}
