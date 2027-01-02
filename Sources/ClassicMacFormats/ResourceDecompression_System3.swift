// ResourceDecompression_System3.swift
// ClassicMacFormats
//
// dcmp 3 decompressor - Variable-length backreference compression
// Ported from resource_dasm by Martin Michelsen
// https://github.com/fuzziqersoftware/resource_dasm
// Copyright (c) 2023 Martin Michelsen

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

extension ResourceDecompression {

    /// Decompress using dcmp 3 algorithm
    static func decompressSystem3(header: CompressedHeader, data: Data) -> Data? {
        guard header.decompressedSize >= 0, header.decompressedSize <= maxDecompressedSize else {
            return nil
        }

        var reader = BitReader(data)
        var output = Data()
        output.reserveCapacity(initialOutputCapacity(headerSize: header.decompressedSize, inputCount: data.count))

        // Main decompression loop
        var streamBlockAllowed = true
        while output.count < header.decompressedSize {
            let bytesWrittenBefore = output.count

            // Decode next command - first get backreference byte count
            guard let backrefBytesRaw = decodeInt0To2042(&reader) else { return nil }
            var backreferenceBytes = backrefBytesRaw
            var streamBytes: UInt32 = 0

            if backreferenceBytes == 0 && streamBlockAllowed {
                // Stream block (literal bytes)
                guard let sb = decodeInt1To63(&reader) else { return nil }
                streamBytes = sb
                streamBlockAllowed = (streamBytes >= 0x3F)
            } else {
                // Backreference
                backreferenceBytes += 2
                if !streamBlockAllowed {
                    backreferenceBytes += 1
                }
                streamBlockAllowed = true
            }

            // Execute command
            if backrefBytesRaw == 0 && streamBytes > 0 {
                // Literal stream
                let remaining = header.decompressedSize - output.count
                let toWrite = min(Int(streamBytes), remaining + 64)
                guard toWrite <= maxDecompressedSize - output.count else { return nil }
                for _ in 0..<streamBytes {
                    guard let byte = reader.readBits(8) else { return nil }
                    output.append(UInt8(byte))
                    if output.count > maxDecompressedSize { return nil }
                }
            } else if backreferenceBytes > 0 {
                // Backreference - offset is relative to bytes written so far
                guard let writtenU32 = UInt32(exactly: bytesWrittenBefore),
                      let offset = readIntMax(writtenU32, &reader) else { return nil }
                let backrefOffset = Int(offset)

                if backrefOffset > output.count || backrefOffset == 0 {
                    return nil
                }

                // Copy bytes - can overlap to create repeating patterns
                for _ in 0..<backreferenceBytes {
                    let idx = output.count - backrefOffset
                    output.append(output[idx])
                    if output.count >= header.decompressedSize { break }
                }
            }

            if output.count <= bytesWrittenBefore {
                return nil  // No progress made
            }
        }

        // Trim to exact size
        if output.count > header.decompressedSize {
            output = Data(output.prefix(header.decompressedSize))
        }

        return output
    }

    // MARK: - Integer Decoding Functions

    /// Decode integer 0-2042 using leading 1-bit count encoding
    private static func decodeInt0To2042(_ reader: inout BitReader) -> UInt32? {
        // Count leading 1 bits (up to 10)
        var which = 0
        while which < 10 {
            guard let bit = reader.readBit() else { return nil }
            if bit == 0 { break }
            which += 1
        }

        switch which {
        case 0:
            guard let v = reader.readBit() else { return nil }
            return UInt32(v)
        case 1:
            guard let bit = reader.readBit() else { return nil }
            if bit == 0 {
                return 2
            } else {
                guard let v = reader.readBit() else { return nil }
                return UInt32(v) + 3
            }
        case 2:
            guard let bit = reader.readBit() else { return nil }
            if bit == 0 {
                guard let v = reader.readBit() else { return nil }
                return UInt32(v) + 5
            } else {
                guard let v = reader.readBits(2) else { return nil }
                return v + 7
            }
        case 3:
            guard let v = reader.readBits(3) else { return nil }
            return v + 11
        case 4:
            guard let v = reader.readBits(3) else { return nil }
            return v + 19
        case 5:
            guard let v = reader.readBits(5) else { return nil }
            return v + 27
        case 6:
            guard let v = reader.readBits(6) else { return nil }
            return v + 59
        case 7:
            guard let v = reader.readBits(7) else { return nil }
            return v + 123
        case 8:
            guard let v = reader.readBits(8) else { return nil }
            return v + 251
        case 9:
            guard let v = reader.readBits(9) else { return nil }
            return v + 507
        case 10:
            guard let v = reader.readBits(10) else { return nil }
            return v + 1019
        default:
            return nil
        }
    }

    /// Decode integer 1-63 using prefix codes
    private static func decodeInt1To63(_ reader: inout BitReader) -> UInt32? {
        // 0 => 1
        // 100 => 2
        // 101 => 3
        // 110xx => 4 + x (4-7)
        // 1110xxx => 8 + x (8-15)
        // 11110xxyy => 16 + x.y (16-31)
        // 11111xxyyy => 32 + x.y (32-63)

        guard let bit0 = reader.readBit() else { return nil }
        if bit0 == 0 {
            return 1
        }

        guard let bits = reader.readBits(2) else { return nil }
        switch bits {
        case 0:
            return 2
        case 1:
            return 3
        case 2:
            guard let v = reader.readBits(2) else { return nil }
            return v + 4
        case 3:
            guard let which = reader.readBits(4) else { return nil }
            if which < 8 {
                return which + 8
            } else if which < 12 {
                guard let v = reader.readBits(2) else { return nil }
                return v + ((which - 8) << 2) + 0x10
            } else {
                guard let v = reader.readBits(3) else { return nil }
                return v + ((which - 12) << 3) + 0x20
            }
        default:
            return nil
        }
    }

    // MARK: - Adaptive Integer Reading (read_int_max family)

    /// Dispatch to appropriate read_int_max function based on max value
    /// Thresholds match C++ resource_dasm exactly
    private static func readIntMax(_ maxValue: UInt32, _ reader: inout BitReader) -> UInt32? {
        if maxValue == 0 { return 0 }

        if maxValue <= 0x0A {
            return readIntMax15(maxValue, &reader)
        } else if maxValue <= 0x14 {
            return readIntMax2A(maxValue, &reader)
        } else if maxValue <= 0x28 {
            return readIntMax54(maxValue, &reader)
        } else if maxValue <= 0x50 {
            return readIntMaxA8(maxValue, &reader)
        } else if maxValue <= 0xA0 {
            return readIntMax150(maxValue, &reader)
        } else if maxValue <= 0x2A0 {
            return readIntMax2A0(maxValue, &reader)
        } else if maxValue <= 0x3E8 {
            return readIntMax540(maxValue, &reader)
        } else if maxValue <= 0xA80 {
            return readIntMaxA80(maxValue, &reader)
        } else if maxValue <= 0x1500 {
            return readIntMax1500(maxValue, &reader)
        } else if maxValue <= 0x2A00 {
            return readIntMax2A00(maxValue, &reader)
        } else if maxValue <= 0x5400 {
            return readIntMax5400(maxValue, &reader)
        } else if maxValue <= 0xA800 {
            return readIntMaxA800(maxValue, &reader)
        } else if maxValue <= 0x11170 {
            return readIntMax15000(maxValue, &reader)
        } else if maxValue <= 0x2A000 {
            return readIntMax2A000(maxValue, &reader)
        } else {
            return readIntMax54000(maxValue, &reader)
        }
    }

    private static func readIntMax15(_ maxValue: UInt32, _ reader: inout BitReader) -> UInt32? {
        guard let b0 = reader.readBit() else { return nil }
        if b0 == 0 { return 1 }
        guard let b1 = reader.readBit() else { return nil }
        if b1 == 0 {
            guard let v = reader.readBits(2) else { return nil }
            return v + 2
        }
        let bits: Int
        if maxValue <= 7 { bits = 1 }
        else if maxValue <= 9 { bits = 2 }
        else if maxValue <= 13 { bits = 3 }
        else { bits = 4 }
        guard let v = reader.readBits(bits) else { return nil }
        return v + 6
    }

    private static func readIntMax2A(_ maxValue: UInt32, _ reader: inout BitReader) -> UInt32? {
        guard let b0 = reader.readBit() else { return nil }
        if b0 == 0 {
            guard let v = reader.readBit() else { return nil }
            return UInt32(v) + 1
        }
        guard let b1 = reader.readBit() else { return nil }
        if b1 == 0 {
            guard let v = reader.readBits(3) else { return nil }
            return v + 3
        }
        let bits: Int
        if maxValue <= 12 { bits = 1 }
        else if maxValue <= 14 { bits = 2 }
        else if maxValue <= 18 { bits = 3 }
        else if maxValue <= 26 { bits = 4 }
        else { bits = 5 }
        guard let v = reader.readBits(bits) else { return nil }
        return v + 11
    }

    private static func readIntMax54(_ maxValue: UInt32, _ reader: inout BitReader) -> UInt32? {
        guard let b0 = reader.readBit() else { return nil }
        if b0 == 0 {
            guard let v = reader.readBits(2) else { return nil }
            return v + 1
        }
        guard let b1 = reader.readBit() else { return nil }
        if b1 == 0 {
            guard let v = reader.readBits(4) else { return nil }
            return v + 5
        }
        let bits: Int
        if maxValue <= 0x16 { bits = 1 }
        else if maxValue <= 0x18 { bits = 2 }
        else if maxValue <= 0x1C { bits = 3 }
        else if maxValue <= 0x24 { bits = 4 }
        else if maxValue <= 0x34 { bits = 5 }
        else { bits = 6 }
        guard let v = reader.readBits(bits) else { return nil }
        return v + 0x15
    }

    private static func readIntMaxA8(_ maxValue: UInt32, _ reader: inout BitReader) -> UInt32? {
        guard let b0 = reader.readBit() else { return nil }
        if b0 == 0 {
            guard let v = reader.readBits(3) else { return nil }
            return v + 1
        }
        guard let b1 = reader.readBit() else { return nil }
        if b1 == 0 {
            guard let v = reader.readBits(5) else { return nil }
            return v + 9
        }
        let bits: Int
        if maxValue <= 0x2A { bits = 1 }
        else if maxValue <= 0x2C { bits = 2 }
        else if maxValue <= 0x30 { bits = 3 }
        else if maxValue <= 0x38 { bits = 4 }
        else if maxValue <= 0x48 { bits = 5 }
        else if maxValue <= 0x68 { bits = 6 }
        else { bits = 7 }
        guard let v = reader.readBits(bits) else { return nil }
        return v + 0x29
    }

    private static func readIntMax150(_ maxValue: UInt32, _ reader: inout BitReader) -> UInt32? {
        guard let b0 = reader.readBit() else { return nil }
        if b0 == 0 {
            guard let v = reader.readBits(4) else { return nil }
            return v + 1
        }
        guard let b1 = reader.readBit() else { return nil }
        if b1 == 0 {
            guard let v = reader.readBits(6) else { return nil }
            return v + 0x11
        }
        let bits: Int
        if maxValue <= 0x52 { bits = 1 }
        else if maxValue <= 0x54 { bits = 2 }
        else if maxValue <= 0x58 { bits = 3 }
        else if maxValue <= 0x60 { bits = 4 }
        else if maxValue <= 0x70 { bits = 5 }
        else if maxValue <= 0x90 { bits = 6 }
        else if maxValue <= 0xD0 { bits = 7 }
        else { bits = 8 }
        guard let v = reader.readBits(bits) else { return nil }
        return v + 0x51
    }

    private static func readIntMax2A0(_ maxValue: UInt32, _ reader: inout BitReader) -> UInt32? {
        guard let b0 = reader.readBit() else { return nil }
        if b0 == 0 {
            guard let v = reader.readBits(5) else { return nil }
            return v + 1
        }
        guard let b1 = reader.readBit() else { return nil }
        if b1 == 0 {
            guard let v = reader.readBits(7) else { return nil }
            return v + 0x21
        }
        let bits: Int
        if maxValue <= 0xA2 { bits = 1 }
        else if maxValue <= 0xA4 { bits = 2 }
        else if maxValue <= 0xA8 { bits = 3 }
        else if maxValue <= 0xB0 { bits = 4 }
        else if maxValue <= 0xC0 { bits = 5 }
        else if maxValue <= 0xE0 { bits = 6 }
        else if maxValue <= 0x120 { bits = 7 }
        else if maxValue <= 0x1A0 { bits = 8 }
        else { bits = 9 }
        guard let v = reader.readBits(bits) else { return nil }
        return v + 0xA1
    }

    private static func readIntMax540(_ maxValue: UInt32, _ reader: inout BitReader) -> UInt32? {
        guard let b0 = reader.readBit() else { return nil }
        if b0 == 0 {
            guard let v = reader.readBits(6) else { return nil }
            return v + 1
        }
        guard let b1 = reader.readBit() else { return nil }
        if b1 == 0 {
            guard let v = reader.readBits(8) else { return nil }
            return v + 0x41
        }
        let bits: Int
        if maxValue <= 0x142 { bits = 1 }
        else if maxValue <= 0x144 { bits = 2 }
        else if maxValue <= 0x148 { bits = 3 }
        else if maxValue <= 0x150 { bits = 4 }
        else if maxValue <= 0x160 { bits = 5 }
        else if maxValue <= 0x180 { bits = 6 }
        else if maxValue <= 0x1C0 { bits = 7 }
        else if maxValue <= 0x240 { bits = 8 }
        else if maxValue <= 0x340 { bits = 9 }
        else { bits = 10 }
        guard let v = reader.readBits(bits) else { return nil }
        return v + 0x141
    }

    private static func readIntMaxA80(_ maxValue: UInt32, _ reader: inout BitReader) -> UInt32? {
        guard let b0 = reader.readBit() else { return nil }
        if b0 == 0 {
            guard let v = reader.readBits(7) else { return nil }
            return v + 1
        }
        guard let b1 = reader.readBit() else { return nil }
        if b1 == 0 {
            guard let v = reader.readBits(9) else { return nil }
            return v + 0x81
        }
        let bits: Int
        if maxValue <= 0x282 { bits = 1 }
        else if maxValue <= 0x284 { bits = 2 }
        else if maxValue <= 0x288 { bits = 3 }  // Authentic System 7.6.1/8.1/9.2.2 dcmp 3 FUN_00000CA0 reads 3 bits
        else if maxValue <= 0x290 { bits = 4 }
        else if maxValue <= 0x2A0 { bits = 5 }
        else if maxValue <= 0x2C0 { bits = 6 }
        else if maxValue <= 0x300 { bits = 7 }
        else if maxValue <= 0x380 { bits = 8 }
        else if maxValue <= 0x480 { bits = 9 }
        else if maxValue <= 0x66C { bits = 10 }  // Authentic Apple dcmp 3 FUN_00000CA0 threshold (0x66D, not 0x680)
        else { bits = 11 }
        guard let v = reader.readBits(bits) else { return nil }
        return v + 0x281
    }

    private static func readIntMax1500(_ maxValue: UInt32, _ reader: inout BitReader) -> UInt32? {
        guard let b0 = reader.readBit() else { return nil }
        if b0 == 0 {
            guard let v = reader.readBits(8) else { return nil }
            return v + 1
        }
        guard let b1 = reader.readBit() else { return nil }
        if b1 == 0 {
            guard let v = reader.readBits(10) else { return nil }
            return v + 0x101
        }
        let bits: Int
        if maxValue <= 0x502 { bits = 1 }
        else if maxValue <= 0x504 { bits = 2 }
        else if maxValue <= 0x508 { bits = 3 }
        else if maxValue <= 0x510 { bits = 4 }
        else if maxValue <= 0x520 { bits = 5 }
        else if maxValue <= 0x540 { bits = 6 }
        else if maxValue <= 0x580 { bits = 7 }
        else if maxValue <= 0x600 { bits = 8 }
        else if maxValue <= 0x700 { bits = 9 }
        else if maxValue <= 0x900 { bits = 10 }
        else if maxValue <= 0xD00 { bits = 11 }
        else { bits = 12 }
        guard let v = reader.readBits(bits) else { return nil }
        return v + 0x501
    }

    private static func readIntMax2A00(_ maxValue: UInt32, _ reader: inout BitReader) -> UInt32? {
        guard let b0 = reader.readBit() else { return nil }
        if b0 == 0 {
            guard let v = reader.readBits(9) else { return nil }
            return v + 1
        }
        guard let b1 = reader.readBit() else { return nil }
        if b1 == 0 {
            guard let v = reader.readBits(11) else { return nil }
            return v + 0x201
        }
        let bits: Int
        if maxValue <= 0xA02 { bits = 1 }
        else if maxValue <= 0xA04 { bits = 2 }
        else if maxValue <= 0xA08 { bits = 3 }
        else if maxValue <= 0xA10 { bits = 4 }
        else if maxValue <= 0xA20 { bits = 5 }
        else if maxValue <= 0xA40 { bits = 6 }
        else if maxValue <= 0xA80 { bits = 7 }
        else if maxValue <= 0xB00 { bits = 8 }
        else if maxValue <= 0xC00 { bits = 9 }
        else if maxValue <= 0xE00 { bits = 10 }
        else if maxValue <= 0x1200 { bits = 11 }
        else if maxValue <= 0x1A00 { bits = 12 }
        else { bits = 13 }
        guard let v = reader.readBits(bits) else { return nil }
        return v + 0xA01
    }

    private static func readIntMax5400(_ maxValue: UInt32, _ reader: inout BitReader) -> UInt32? {
        guard let b0 = reader.readBit() else { return nil }
        if b0 == 0 {
            guard let v = reader.readBits(10) else { return nil }
            return v + 1
        }
        guard let b1 = reader.readBit() else { return nil }
        if b1 == 0 {
            guard let v = reader.readBits(12) else { return nil }
            return v + 0x401
        }
        let bits: Int
        if maxValue <= 0x1402 { bits = 1 }
        else if maxValue <= 0x1404 { bits = 2 }
        else if maxValue <= 0x1408 { bits = 3 }
        else if maxValue <= 0x1410 { bits = 4 }
        else if maxValue <= 0x1420 { bits = 5 }
        else if maxValue <= 0x1440 { bits = 6 }
        else if maxValue <= 0x1480 { bits = 7 }
        else if maxValue <= 0x1500 { bits = 8 }
        else if maxValue <= 0x1600 { bits = 9 }
        else if maxValue <= 0x1800 { bits = 10 }
        else if maxValue <= 0x1C00 { bits = 11 }
        else if maxValue <= 0x2400 { bits = 12 }
        else if maxValue <= 0x3400 { bits = 13 }
        else { bits = 14 }
        guard let v = reader.readBits(bits) else { return nil }
        return v + 0x1401
    }

    private static func readIntMaxA800(_ maxValue: UInt32, _ reader: inout BitReader) -> UInt32? {
        guard let b0 = reader.readBit() else { return nil }
        if b0 == 0 {
            guard let v = reader.readBits(11) else { return nil }
            return v + 1
        }
        guard let b1 = reader.readBit() else { return nil }
        if b1 == 0 {
            guard let v = reader.readBits(13) else { return nil }
            return v + 0x801
        }
        let bits: Int
        if maxValue <= 0x2802 { bits = 1 }
        else if maxValue <= 0x2804 { bits = 2 }
        else if maxValue <= 0x2808 { bits = 3 }
        else if maxValue <= 0x2810 { bits = 4 }
        else if maxValue <= 0x2820 { bits = 5 }
        else if maxValue <= 0x2840 { bits = 6 }
        else if maxValue <= 0x2880 { bits = 7 }
        else if maxValue <= 0x2900 { bits = 8 }
        else if maxValue <= 0x2A00 { bits = 9 }
        else if maxValue <= 0x2C00 { bits = 10 }
        else if maxValue <= 0x3000 { bits = 11 }
        else if maxValue <= 0x3800 { bits = 12 }
        else if maxValue <= 0x4800 { bits = 13 }
        else if maxValue <= 0x6800 { bits = 14 }
        else { bits = 15 }
        guard let v = reader.readBits(bits) else { return nil }
        return v + 0x2801
    }

    private static func readIntMax15000(_ maxValue: UInt32, _ reader: inout BitReader) -> UInt32? {
        guard let b0 = reader.readBit() else { return nil }
        if b0 == 0 {
            guard let v = reader.readBits(12) else { return nil }
            return v + 1
        }
        guard let b1 = reader.readBit() else { return nil }
        if b1 == 0 {
            guard let v = reader.readBits(14) else { return nil }
            return v + 0x1001
        }
        let bits: Int
        if maxValue <= 0x5002 { bits = 1 }
        else if maxValue <= 0x5004 { bits = 2 }
        else if maxValue <= 0x5008 { bits = 3 }
        else if maxValue <= 0x5010 { bits = 4 }
        else if maxValue <= 0x5020 { bits = 5 }
        else if maxValue <= 0x5040 { bits = 6 }
        else if maxValue <= 0x5080 { bits = 7 }
        else if maxValue <= 0x5100 { bits = 8 }
        else if maxValue <= 0x5200 { bits = 9 }
        else if maxValue <= 0x5400 { bits = 10 }
        else if maxValue <= 0x5800 { bits = 11 }
        else if maxValue <= 0x6000 { bits = 12 }
        else if maxValue <= 0x7000 { bits = 13 }
        else if maxValue <= 0x9000 { bits = 14 }
        else if maxValue <= 0xD000 { bits = 15 }
        else { bits = 16 }
        guard let v = reader.readBits(bits) else { return nil }
        return v + 0x5001
    }

    private static func readIntMax2A000(_ maxValue: UInt32, _ reader: inout BitReader) -> UInt32? {
        guard let b0 = reader.readBit() else { return nil }
        if b0 == 0 {
            guard let v = reader.readBits(13) else { return nil }
            return v + 1
        }
        guard let b1 = reader.readBit() else { return nil }
        if b1 == 0 {
            guard let v = reader.readBits(15) else { return nil }
            return v + 0x2001
        }
        let bits: Int
        if maxValue <= 0xA002 { bits = 1 }
        else if maxValue <= 0xA004 { bits = 2 }
        else if maxValue <= 0xA008 { bits = 3 }
        else if maxValue <= 0xA010 { bits = 4 }
        else if maxValue <= 0xA020 { bits = 5 }
        else if maxValue <= 0xA040 { bits = 6 }
        else if maxValue <= 0xA080 { bits = 7 }
        else if maxValue <= 0xA100 { bits = 8 }
        else if maxValue <= 0xA200 { bits = 9 }
        else if maxValue <= 0xA400 { bits = 10 }
        else if maxValue <= 0xA800 { bits = 11 }
        else if maxValue <= 0xB000 { bits = 12 }
        else if maxValue <= 0xC000 { bits = 13 }
        else if maxValue <= 0xE000 { bits = 14 }
        else if maxValue <= 0x12000 { bits = 15 }
        else if maxValue <= 0x1A000 { bits = 16 }
        else { bits = 17 }
        guard let v = reader.readBits(bits) else { return nil }
        return v + 0xA001
    }

    private static func readIntMax54000(_ maxValue: UInt32, _ reader: inout BitReader) -> UInt32? {
        guard let b0 = reader.readBit() else { return nil }
        if b0 == 0 {
            guard let v = reader.readBits(14) else { return nil }
            return v + 1
        }
        guard let b1 = reader.readBit() else { return nil }
        if b1 == 0 {
            guard let v = reader.readBits(16) else { return nil }
            return v + 0x4001
        }
        let bits: Int
        if maxValue <= 0x14002 { bits = 1 }
        else if maxValue <= 0x14004 { bits = 2 }
        else if maxValue <= 0x14008 { bits = 3 }
        else if maxValue <= 0x14010 { bits = 4 }
        else if maxValue <= 0x14020 { bits = 5 }
        else if maxValue <= 0x14040 { bits = 6 }
        else if maxValue <= 0x200C { bits = 7 }  // Bug in original code - should be 0x14080
        else if maxValue <= 0x14100 { bits = 8 }
        else if maxValue <= 0x14200 { bits = 9 }
        else if maxValue <= 0x14400 { bits = 10 }
        else if maxValue <= 0x14800 { bits = 11 }
        else if maxValue <= 0x15000 { bits = 12 }
        else if maxValue <= 0x16000 { bits = 13 }
        else if maxValue <= 0x18000 { bits = 14 }
        else if maxValue <= 0x1C000 { bits = 15 }
        else if maxValue <= 0x24000 { bits = 16 }
        else if maxValue <= 0x34000 { bits = 17 }
        else { bits = 18 }
        guard let v = reader.readBits(bits) else { return nil }
        return v + 0x14001
    }
}

// MARK: - Bit Reader

/// Bit-level reader for dcmp 3 compressed data
struct BitReader {
    private let data: Data
    private var bytePosition: Int = 0
    private var bitPosition: Int = 0  // 0-7, 0 = MSB

    init(_ data: Data) {
        self.data = data
    }

    mutating func readBit() -> UInt8? {
        guard bytePosition >= 0, bytePosition < data.count else { return nil }
        let byte = data[data.startIndex + bytePosition]
        let bit = (byte >> (7 - bitPosition)) & 1

        bitPosition += 1
        if bitPosition >= 8 {
            bitPosition = 0
            bytePosition += 1
        }

        return bit
    }

    mutating func readBits(_ count: Int) -> UInt32? {
        var result: UInt32 = 0
        for _ in 0..<count {
            guard let bit = readBit() else { return nil }
            result = (result << 1) | UInt32(bit)
        }
        return result
    }
}
