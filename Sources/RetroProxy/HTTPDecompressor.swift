// HTTPDecompressor.swift
// RetroProxy
//
// Zero-dependency pure-Swift decompressor implementing:
// - RFC 1951 (DEFLATE Compressed Data Format Specification v1.3)
// - RFC 1950 (ZLIB Compressed Data Format Specification v3.3)
// - RFC 1952 (GZIP File Format Specification v4.3, including concatenated multi-member streams)
//
// Runs identically on macOS, Linux, and WebAssembly (WASI) with no C zlib modulemap
// dependencies, ensuring Classic Mac browsers (which do not support HTTP compression)
// always receive uncompressed response bodies.

public import Foundation
import Utilities

/// Errors thrown by ``HTTPDecompressor`` when inflating gzip, zlib, or raw DEFLATE
/// HTTP response bodies (RFC 9110 §8.4).
public enum HTTPDecompressionError: Error, LocalizedError, Equatable, Sendable {
    /// Gzip (RFC 1952 §2.3) or zlib (RFC 1950 §2.2) framing header was truncated or invalid.
    case invalidHeader
    /// Encountered an unsupported `Content-Encoding` token (e.g. `br` or `zstd`).
    case unsupportedEncoding(String)
    /// Malformed DEFLATE block header, invalid Huffman code, or out-of-range LZ77 back-reference (RFC 1951 §3.2).
    case corruptedStream
    /// Inflated byte count exceeded the configured decompression bomb guard (`maxOutputBytes`).
    case outputLimitExceeded
    /// More encodings on top of each other, or more gzip members one after the other, than any real server sends.
    case tooManyLayers

    public var errorDescription: String? {
        switch self {
        case .invalidHeader: return "Invalid compressed stream header"
        case .unsupportedEncoding(let enc): return "Unsupported Content-Encoding: \(enc)"
        case .corruptedStream: return "Corrupted DEFLATE compressed data"
        case .outputLimitExceeded: return "Decompressed body exceeds safety limit"
        case .tooManyLayers: return "The body is compressed too many times"
        }
    }
}

/// Unpacks the compressed body of a web server's answer (RFC 9110 §8.4).
///
/// It knows `gzip`, `x-gzip`, `deflate` (with the zlib header of RFC 1950 and without, RFC 1951) and
/// `identity`. Names that are no encoding at all, such as `none` or `utf-8`, come from misconfigured servers and mean
/// nothing, as in today's browsers.
public enum HTTPDecompressor {
    /// Default safety ceiling (64 MiB) preventing zip-bomb memory exhaustion.
    public static let defaultMaxOutputBytes = 64 * 1024 * 1024
    /// Encodings on top of each other. Two can happen by mistake, when a file that is already compressed is served.
    static let maxEncodings = 2
    /// Encodings that exist but can't be undone here (IANA "HTTP Content Coding Registry").
    private static let unsupportedEncodings: Set<String> = [
        "aes128gcm", "br", "compress", "x-compress", "dcb", "dcz", "exi", "pack200-gzip", "zstd",
    ]
    /// Members of one gzip stream. Tools that write many put about 64 KB in each.
    static let maxMembers = 16_384

    /// Decompresses `data` according to an HTTP `Content-Encoding` header value
    /// (RFC 9110 §8.4). When multiple comma-separated encodings are listed, they are
    /// undone in reverse application order per RFC 9110 §8.4.
    public static func decompress(
        _ data: Data,
        contentEncoding: String?,
        maxOutputBytes: Int = defaultMaxOutputBytes
    ) throws -> Data {
        guard let rawEncoding = contentEncoding?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawEncoding.isEmpty else {
            return data
        }

        let encodings = encodings(in: rawEncoding)
        guard !encodings.isEmpty else { return data }
        guard encodings.count <= maxEncodings else { throw HTTPDecompressionError.tooManyLayers }

        // RFC 9110 §8.4: unwind stacked content-codings from last-applied to first-applied.
        var current = data
        for encoding in encodings.reversed() {
            switch encoding {
            case "gzip", "x-gzip":
                current = try gunzip(current, maxOutputBytes: maxOutputBytes)
            case "deflate":
                current = try inflateZlibOrRaw(current, maxOutputBytes: maxOutputBytes)
            default:
                throw HTTPDecompressionError.unsupportedEncoding(encoding)
            }
        }
        return current
    }

    /// The encodings that a `Content-Encoding` header names, in the order they were applied.
    static func encodings(in header: String) -> [String] {
        header
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { ["gzip", "x-gzip", "deflate"].contains($0) || unsupportedEncodings.contains($0) }
    }

    /// Whether the browser gets the body as it is: `.Z` files of Unix's `compress`, which old servers mark as an encoding.
    /// Browsers of that time know it, and no page is sent that way.
    static func passesOn(_ header: String) -> Bool {
        encodings(in: header).contains { $0 == "compress" || $0 == "x-compress" }
    }

    /// Decompresses a single or concatenated multi-member RFC 1952 gzip stream.
    ///
    /// Per RFC 1952 §2.2, a gzip file/stream consists of a series of one or more
    /// concatenated members ("multiple members appear one after the other"). Each member
    /// has a 10-byte fixed header (`ID1=0x1F`, `ID2=0x8B`, `CM=0x08` DEFLATE, `FLG`,
    /// `MTIME`, `XFL`, `OS`), optional `FEXTRA`/`FNAME`/`FCOMMENT`/`FHCRC` fields
    /// (RFC 1952 §2.3.1), a DEFLATE payload, and an 8-byte `CRC32` + `ISIZE` trailer.
    /// The combined `maxOutputBytes` safety limit is enforced across all members. Bytes after the
    /// last member that do not begin another one, such as padding, are ignored, as browsers do.
    public static func gunzip(_ data: Data, maxOutputBytes: Int = defaultMaxOutputBytes) throws -> Data {
        let bytes = [UInt8](data)
        guard bytes.count >= 18 else { throw HTTPDecompressionError.invalidHeader }

        var offset = 0
        var combined: [UInt8] = []
        var members = 0

        while offset < bytes.count {
            if offset > 0, !bytes[offset...].starts(with: [0x1F, 0x8B]) { break }
            members += 1
            guard members <= maxMembers else { throw HTTPDecompressionError.tooManyLayers }
            // Minimum valid gzip member: 10-byte header + 8-byte CRC32/ISIZE trailer.
            guard bytes.count - offset >= 18 else { throw HTTPDecompressionError.invalidHeader }
            // RFC 1952 §2.3.1: ID1 = 0x1F, ID2 = 0x8B, CM = 8 (DEFLATE).
            guard bytes[offset] == 0x1F, bytes[offset + 1] == 0x8B, bytes[offset + 2] == 0x08 else {
                throw HTTPDecompressionError.invalidHeader
            }
            let flags = bytes[offset + 3]
            offset += 10

            // Bit 2 (0x04): FEXTRA — 2-byte little-endian XLEN followed by XLEN extra bytes.
            if (flags & 0x04) != 0 {
                guard offset + 2 <= bytes.count else { throw HTTPDecompressionError.invalidHeader }
                let xlen = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
                guard xlen <= bytes.count - (offset + 2) else { throw HTTPDecompressionError.invalidHeader }
                offset += 2 + xlen
            }
            // Bit 3 (0x08): FNAME — NUL-terminated original filename (ISO-8859-1).
            if (flags & 0x08) != 0 {
                while offset < bytes.count && bytes[offset] != 0 { offset += 1 }
                guard offset < bytes.count else { throw HTTPDecompressionError.invalidHeader }
                offset += 1
            }
            // Bit 4 (0x10): FCOMMENT — NUL-terminated file comment.
            if (flags & 0x10) != 0 {
                while offset < bytes.count && bytes[offset] != 0 { offset += 1 }
                guard offset < bytes.count else { throw HTTPDecompressionError.invalidHeader }
                offset += 1
            }
            // Bit 1 (0x02): FHCRC — 2-byte CRC16 of the gzip header.
            if (flags & 0x02) != 0 {
                guard offset + 2 <= bytes.count else { throw HTTPDecompressionError.invalidHeader }
                offset += 2
            }

            // Ensure at least 8 trailer bytes remain after the compressed payload.
            guard offset <= bytes.count - 8 else {
                throw HTTPDecompressionError.invalidHeader
            }

            let remainingBudget = maxOutputBytes - combined.count
            let (memberOutput, consumed) = try inflateRawWithConsumed(
                bytes,
                startOffset: offset,
                maxOutputBytes: remainingBudget
            )
            combined.append(contentsOf: memberOutput)

            // Advance past the DEFLATE bitstream and the 8-byte RFC 1952 CRC32 + ISIZE trailer.
            let afterMember = offset + consumed + 8
            guard afterMember <= bytes.count else {
                throw HTTPDecompressionError.invalidHeader
            }
            offset = afterMember
        }

        return Data(combined)
    }

    /// Decompresses an HTTP `Content-Encoding: deflate` payload.
    ///
    /// Per RFC 9110 §8.4.2, `deflate` specifies a zlib-wrapped stream (RFC 1950 §2.2),
    /// yet many legacy HTTP servers erroneously emit raw RFC 1951 DEFLATE without the
    /// 2-byte zlib header (`CMF`/`FLG`). This decoder validates the RFC 1950 header
    /// check (`(CMF*256 + FLG) % 31 == 0`) first and seamlessly falls back to raw
    /// DEFLATE if absent.
    public static func inflateZlibOrRaw(_ data: Data, maxOutputBytes: Int = defaultMaxOutputBytes) throws -> Data {
        let bytes = [UInt8](data)
        guard !bytes.isEmpty else { return Data() }

        // RFC 1950 §2.2: 2-byte CMF/FLG header + 4-byte Adler-32 trailer minimum = 6 bytes.
        if bytes.count >= 6 {
            let cmf = bytes[0]
            let flg = bytes[1]
            let isDeflate = (cmf & 0x0F) == 8
            let headerCheck = (UInt16(cmf) * 256 + UInt16(flg)) % 31 == 0
            if isDeflate && headerCheck {
                // Bit 5 (0x20): FDICT indicates a 4-byte preset dictionary ID after FLG.
                let hasDict = (flg & 0x20) != 0
                let startOffset = hasDict ? 6 : 2
                if startOffset < bytes.count {
                    if let (out, _) = try? inflateRawWithConsumed(bytes, startOffset: startOffset, maxOutputBytes: maxOutputBytes) {
                        return Data(out)
                    }
                }
            }
        }
        // Fallback: raw RFC 1951 DEFLATE stream without zlib wrapper.
        let inflated = try inflateRaw(bytes, maxOutputBytes: maxOutputBytes)
        return Data(inflated)
    }

    // MARK: - RFC 1951 DEFLATE

    /// Inflates a raw RFC 1951 DEFLATE bitstream.
    public static func inflateRaw(_ bytes: [UInt8], maxOutputBytes: Int = defaultMaxOutputBytes) throws -> [UInt8] {
        try inflateRawWithConsumed(bytes, startOffset: 0, maxOutputBytes: maxOutputBytes).output
    }

    /// Inflates a raw RFC 1951 DEFLATE stream beginning at `startOffset` and returns both
    /// the inflated bytes and the exact byte count consumed (byte-aligned after `BFINAL`),
    /// enabling concatenated multi-member gzip framing per RFC 1952 §2.2.
    public static func inflateRawWithConsumed(
        _ bytes: [UInt8],
        startOffset: Int = 0,
        maxOutputBytes: Int = defaultMaxOutputBytes
    ) throws -> (output: [UInt8], bytesConsumed: Int) {
        do {
            return try Inflate.raw(bytes, startOffset: startOffset, maxOutputBytes: maxOutputBytes)
        } catch Inflate.Failure.outputLimitExceeded {
            throw HTTPDecompressionError.outputLimitExceeded
        } catch let error as WorkLimit.Stopped {
            throw error
        } catch {
            throw HTTPDecompressionError.corruptedStream
        }
    }
}
