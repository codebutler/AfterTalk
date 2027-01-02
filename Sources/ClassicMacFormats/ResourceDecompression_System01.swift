// ResourceDecompression_System01.swift
// ClassicMacFormats
//
// dcmp 0 & 1 decompressors - Memoization with lookup tables
// Ported from resource_dasm by Martin Michelsen
// https://github.com/fuzziqersoftware/resource_dasm
// Copyright (c) 2023 Martin Michelsen

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

extension ResourceDecompression {

    // MARK: - dcmp 0 & 1: Memoization with Lookup Tables

    /// Lookup table for dcmp 0 (179 entries, opcodes `0x4B...0xFD`; verified against System 7.6.1/8.1/9.2.2 `dcmp 0` `0x0200`–`0x09FC`)
    private static let dcmp0ConstTable: [UInt16] = [
        0x0000, 0x4EBA, 0x0008, 0x4E75, 0x000C,
        0x4EAD, 0x2053, 0x2F0B, 0x6100, 0x0010, 0x7000, 0x2F00, 0x486E,
        0x2050, 0x206E, 0x2F2E, 0xFFFC, 0x48E7, 0x3F3C, 0x0004, 0xFFF8,
        0x2F0C, 0x2006, 0x4EED, 0x4E56, 0x2068, 0x4E5E, 0x0001, 0x588F,
        0x4FEF, 0x0002, 0x0018, 0x6000, 0xFFFF, 0x508F, 0x4E90, 0x0006,
        0x266E, 0x0014, 0xFFF4, 0x4CEE, 0x000A, 0x000E, 0x41EE, 0x4CDF,
        0x48C0, 0xFFF0, 0x2D40, 0x0012, 0x302E, 0x7001, 0x2F28, 0x2054,
        0x6700, 0x0020, 0x001C, 0x205F, 0x1800, 0x266F, 0x4878, 0x0016,
        0x41FA, 0x303C, 0x2840, 0x7200, 0x286E, 0x200C, 0x6600, 0x206B,
        0x2F07, 0x558F, 0x0028, 0xFFFE, 0xFFEC, 0x22D8, 0x200B, 0x000F,
        0x598F, 0x2F3C, 0xFF00, 0x0118, 0x81E1, 0x4A00, 0x4EB0, 0xFFE8,
        0x48C7, 0x0003, 0x0022, 0x0007, 0x001A, 0x6706, 0x6708, 0x4EF9,
        0x0024, 0x2078, 0x0800, 0x6604, 0x002A, 0x4ED0, 0x3028, 0x265F,
        0x6704, 0x0030, 0x43EE, 0x3F00, 0x201F, 0x001E, 0xFFF6, 0x202E,
        0x42A7, 0x2007, 0xFFFA, 0x6002, 0x3D40, 0x0C40, 0x6606, 0x0026,
        0x2D48, 0x2F01, 0x70FF, 0x6004, 0x1880, 0x4A40, 0x0040, 0x002C,
        0x2F08, 0x0011, 0xFFE4, 0x2140, 0x2640, 0xFFF2, 0x426E, 0x4EB9,
        0x3D7C, 0x0038, 0x000D, 0x6006, 0x422E, 0x203C, 0x670C, 0x2D68,
        0x6608, 0x4A2E, 0x4AAE, 0x002E, 0x4840, 0x225F, 0x2200, 0x670A,
        0x3007, 0x4267, 0x0032, 0x2028, 0x0009, 0x487A, 0x0200, 0x2F2B,
        0x0005, 0x226E, 0x6602, 0xE580, 0x670E, 0x660A, 0x0050, 0x3E00,
        0x660C, 0x2E00, 0xFFEE, 0x206D, 0x2040, 0xFFE0, 0x5340, 0x6008,
        0x0480, 0x0068, 0x0B7C, 0x4400, 0x41E8, 0x4841,
    ]

    /// Lookup table for dcmp 1 (41 entries, opcodes `0xD5...0xFD`; verified against System 7.6.1/8.1/9.2.2 `dcmp 1` `0x0280`–`0x03C8`)
    private static let dcmp1ConstTable: [UInt16] = [
        0x0000, 0x0001, 0x0002,
        0x0003, 0x2E01, 0x3E01, 0x0101, 0x1E01, 0xFFFF, 0x0E01, 0x3100,
        0x1112, 0x0107, 0x3332, 0x1239, 0xED10, 0x0127, 0x2322, 0x0137,
        0x0706, 0x0117, 0x0123, 0x00FF, 0x002F, 0x070E, 0xFD3C, 0x0135,
        0x0115, 0x0102, 0x0007, 0x003E, 0x05D5, 0x0201, 0x0607, 0x0708,
        0x3001, 0x0133, 0x0010, 0x1716, 0x373E, 0x3637,
    ]

    /// Read variable-length encoded integer (dcmp 0/1)
    private static func readEncodedInt(_ reader: inout DcmpDataReader) -> Int32? {
        guard let first = reader.readUInt8() else { return nil }

        if first & 0x80 == 0 {
            // Single byte (0-127)
            return Int32(first)
        }

        if first == 0xFF {
            // Full 32-bit value follows
            guard let value = reader.readUInt32BE() else { return nil }
            return Int32(bitPattern: value)
        }

        // Two bytes: ((first - 0xC0) << 8) | second
        guard let second = reader.readUInt8() else { return nil }
        var result = Int32((Int(first) - 0xC0) << 8) | Int32(second)

        // Sign extend if bit 14 set
        if result & 0x4000 != 0 {
            result |= Int32(bitPattern: 0xFFFF8000)
        }

        return result
    }

    static func decompressSystem0(header: CompressedHeader, data: Data) -> Data? {
        return decompressSystem01(header: header, data: data, isSystem1: false)
    }

    static func decompressSystem1(header: CompressedHeader, data: Data) -> Data? {
        return decompressSystem01(header: header, data: data, isSystem1: true)
    }

    private static func decompressSystem01(header: CompressedHeader, data: Data, isSystem1: Bool) -> Data? {
        guard header.decompressedSize >= 0, header.decompressedSize <= maxDecompressedSize else {
            return nil
        }
        // Allow modest slack (up to 256 bytes) over decompressedSize for final chunk trimming,
        // strictly capped at maxDecompressedSize to prevent decompression bombs.
        let maxAllowedOutput = min(maxDecompressedSize, header.decompressedSize + 256)
        let maxMemoBytes = maxDecompressedSize

        var reader = DcmpDataReader(data)
        var output = Data()
        output.reserveCapacity(initialOutputCapacity(headerSize: header.decompressedSize + 1, inputCount: data.count))

        // Memoization table for repeated sequences
        var memo: [Data] = []
        var totalMemoBytes = 0

        func canAppend(_ additionalBytes: Int) -> Bool {
            additionalBytes >= 0 && additionalBytes <= maxAllowedOutput - output.count
        }

        func appendMemo(_ entry: Data) -> Bool {
            guard entry.count <= maxMemoBytes - totalMemoBytes else { return false }
            memo.append(entry)
            totalMemoBytes += entry.count
            return true
        }

        // Extension command handler for special sequences
        func executeExtensionCommand() -> Bool {
            guard let extCmd = reader.readUInt8() else { return false }

            switch extCmd {
            case 0:
                // Export table entries: count * 8 + 6 bytes
                var index: UInt16 = 6
                guard let segmentNum = readEncodedInt(&reader),
                      let countRaw = readEncodedInt(&reader) else { return false }
                let count = Int(UInt32(bitPattern: countRaw) & 0xFFFF)
                guard canAppend(count * 8 + 6) else { return false }

                for _ in 0..<count {
                    guard let delta = readEncodedInt(&reader) else { return false }
                    index = UInt16(truncatingIfNeeded: Int(index) + Int(delta) - 6)
                    output.appendUInt16BE(0x3F3C)
                    output.appendUInt16BE(UInt16(truncatingIfNeeded: segmentNum))
                    output.appendUInt16BE(0xA9F0)
                    output.appendUInt16BE(index)
                }
                output.appendUInt16BE(0x3F3C)
                output.appendUInt16BE(UInt16(truncatingIfNeeded: segmentNum))
                output.appendUInt16BE(0xA9F0)

            case 1:
                // Jump table entries: count * 8 bytes
                guard let targetOffsetRaw = readEncodedInt(&reader),
                      let a5OffsetDeltaRaw = readEncodedInt(&reader),
                      let countRaw = readEncodedInt(&reader),
                      let a5OffsetInitial = readEncodedInt(&reader) else { return false }

                var targetOffset = UInt16(truncatingIfNeeded: targetOffsetRaw)
                let a5OffsetDelta = UInt16(truncatingIfNeeded: a5OffsetDeltaRaw)
                let count = Int(UInt32(bitPattern: countRaw) & 0xFFFF) + 1
                var a5Offset = UInt16(truncatingIfNeeded: a5OffsetInitial)
                guard canAppend(count * 8) else { return false }

                for x in 0..<count {
                    if x > 0 {
                        targetOffset = targetOffset &- 8
                        if a5OffsetDelta == 0 {
                            guard let newOffset = readEncodedInt(&reader) else { return false }
                            a5Offset = UInt16(truncatingIfNeeded: newOffset)
                        } else {
                            a5Offset = a5Offset &+ a5OffsetDelta
                        }
                    }
                    output.appendUInt16BE(0x6100)
                    output.appendUInt16BE(targetOffset)
                    output.appendUInt16BE(0x4EED)
                    output.appendUInt16BE(a5Offset)
                }

            case 2:
                // Byte RLE
                guard let valueRaw = readEncodedInt(&reader),
                      let countRaw = readEncodedInt(&reader) else { return false }
                let value = UInt8(truncatingIfNeeded: valueRaw)
                let count = Int(UInt32(bitPattern: countRaw) & 0xFFFF) + 1
                guard canAppend(count) else { return false }
                output.append(contentsOf: repeatElement(value, count: count))

            case 3:
                // Word RLE
                guard let valueRaw = readEncodedInt(&reader),
                      let countRaw = readEncodedInt(&reader) else { return false }
                let value = UInt16(truncatingIfNeeded: valueRaw)
                let count = Int(UInt32(bitPattern: countRaw) & 0xFFFF) + 1
                guard canAppend(count * 2) else { return false }
                for _ in 0..<count {
                    output.appendUInt16BE(value)
                }

            case 4:
                // Delta encoding with 8-bit deltas
                guard let valueRaw = readEncodedInt(&reader),
                      let countRaw = readEncodedInt(&reader) else { return false }
                var value = UInt16(truncatingIfNeeded: valueRaw)
                let count = Int(UInt32(bitPattern: countRaw) & 0xFFFF) + 1
                guard canAppend(count * 2) else { return false }

                for x in 0..<count {
                    if x > 0 {
                        guard let delta = reader.readUInt8() else { return false }
                        var signedDelta = Int16(delta)
                        if delta & 0x80 != 0 {
                            signedDelta |= Int16(bitPattern: 0xFF00)
                        }
                        value = UInt16(truncatingIfNeeded: Int(value) + Int(signedDelta))
                    }
                    output.appendUInt16BE(value)
                }

            case 5:
                // Delta encoding with variable-length deltas
                guard let valueRaw = readEncodedInt(&reader),
                      let countRaw = readEncodedInt(&reader) else { return false }
                var value = UInt16(truncatingIfNeeded: valueRaw)
                let count = Int(UInt32(bitPattern: countRaw) & 0xFFFF) + 1
                guard canAppend(count * 2) else { return false }

                for x in 0..<count {
                    if x > 0 {
                        guard let delta = readEncodedInt(&reader) else { return false }
                        value = UInt16(truncatingIfNeeded: Int(value) + Int(delta))
                    }
                    output.appendUInt16BE(value)
                }

            case 6:
                // 32-bit delta encoding
                guard let valueRaw = readEncodedInt(&reader),
                      let countRaw = readEncodedInt(&reader) else { return false }
                var value = UInt32(bitPattern: valueRaw)
                let count = Int(UInt32(bitPattern: countRaw) & 0xFFFF) + 1
                guard canAppend(count * 4) else { return false }

                for x in 0..<count {
                    if x > 0 {
                        guard let delta = readEncodedInt(&reader) else { return false }
                        value = UInt32(truncatingIfNeeded: Int64(value) + Int64(delta))
                    }
                    output.appendUInt32BE(value)
                }

            default:
                return false
            }

            return true
        }

        if isSystem1 {
            // dcmp 1: operates on single bytes
            while true {
                guard let command = reader.readUInt8() else { break }

                if command < 0x10 {
                    // Literal bytes: command + 1 bytes
                    let count = Int(command) + 1
                    guard canAppend(count), let bytes = reader.readBytes(count) else { return nil }
                    output.append(contentsOf: bytes)
                } else if command < 0x20 {
                    // Memorize and output: command - 0x0F bytes
                    let count = Int(command) - 0x0F
                    guard canAppend(count), let bytes = reader.readBytes(count) else { return nil }
                    guard appendMemo(Data(bytes)) else { return nil }
                    output.append(contentsOf: bytes)
                } else if command < 0xD0 {
                    // Recall from memo
                    let index = Int(command) - 0x20
                    guard index < memo.count, canAppend(memo[index].count) else { return nil }
                    output.append(memo[index])
                } else if command == 0xD0 {
                    // Extended literal
                    guard let countRaw = readEncodedInt(&reader), countRaw >= 0 else { return nil }
                    let count = Int(countRaw)
                    guard canAppend(count), let bytes = reader.readBytes(count) else { return nil }
                    output.append(contentsOf: bytes)
                } else if command == 0xD1 {
                    // Extended memorize and output
                    guard let countRaw = readEncodedInt(&reader), countRaw >= 0 else { return nil }
                    let count = Int(countRaw)
                    guard canAppend(count), let bytes = reader.readBytes(count) else { return nil }
                    guard appendMemo(Data(bytes)) else { return nil }
                    output.append(contentsOf: bytes)
                } else if command == 0xD2 {
                    // Extended memo recall (offset 0xB0)
                    guard let index = reader.readUInt8() else { return nil }
                    let memoIndex = Int(index) + 0xB0
                    guard memoIndex < memo.count, canAppend(memo[memoIndex].count) else { return nil }
                    output.append(memo[memoIndex])
                } else if command == 0xD3 {
                    // Extended memo recall (offset 0x1B0)
                    guard let index = reader.readUInt8() else { return nil }
                    let memoIndex = Int(index) + 0x1B0
                    guard memoIndex < memo.count, canAppend(memo[memoIndex].count) else { return nil }
                    output.append(memo[memoIndex])
                } else if command == 0xD4 {
                    // Extended memo recall (16-bit index + 0xB0)
                    guard let index = reader.readUInt16BE() else { return nil }
                    let memoIndex = Int(index) + 0xB0
                    guard memoIndex < memo.count, canAppend(memo[memoIndex].count) else { return nil }
                    output.append(memo[memoIndex])
                } else if command < 0xFE {
                    // Constant table lookup
                    let index = Int(command) - 0xD5
                    guard index < dcmp1ConstTable.count, canAppend(2) else { return nil }
                    output.appendUInt16BE(dcmp1ConstTable[index])
                } else if command == 0xFE {
                    // Extension command
                    guard executeExtensionCommand() else { return nil }
                } else if command == 0xFF {
                    // End of data
                    break
                }
            }
        } else {
            // dcmp 0: operates on 2-byte units
            while true {
                guard let command = reader.readUInt8() else { break }

                if command == 0 {
                    // Extended literal words
                    guard let countRaw = readEncodedInt(&reader), countRaw >= 0 else { return nil }
                    let (count, ov) = Int(countRaw).multipliedReportingOverflow(by: 2)
                    guard !ov, canAppend(count), let bytes = reader.readBytes(count) else { return nil }
                    output.append(contentsOf: bytes)
                } else if command < 0x10 {
                    // Literal words: command * 2 bytes
                    let count = Int(command) * 2
                    guard canAppend(count), let bytes = reader.readBytes(count) else { return nil }
                    output.append(contentsOf: bytes)
                } else if command == 0x10 {
                    // Extended memorize words
                    guard let countRaw = readEncodedInt(&reader), countRaw >= 0 else { return nil }
                    let (count, ov) = Int(countRaw).multipliedReportingOverflow(by: 2)
                    guard !ov, canAppend(count), let bytes = reader.readBytes(count) else { return nil }
                    guard appendMemo(Data(bytes)) else { return nil }
                    output.append(contentsOf: bytes)
                } else if command < 0x20 {
                    // Memorize words: (command - 0x10) * 2 bytes
                    let count = (Int(command) - 0x10) * 2
                    guard canAppend(count), let bytes = reader.readBytes(count) else { return nil }
                    guard appendMemo(Data(bytes)) else { return nil }
                    output.append(contentsOf: bytes)
                } else if command == 0x20 {
                    // Extended memo recall (offset 0x28)
                    guard let index = reader.readUInt8() else { return nil }
                    let memoIndex = Int(index) + 0x28
                    guard memoIndex < memo.count, canAppend(memo[memoIndex].count) else { return nil }
                    output.append(memo[memoIndex])
                } else if command == 0x21 {
                    // Extended memo recall (offset 0x128)
                    guard let index = reader.readUInt8() else { return nil }
                    let memoIndex = Int(index) + 0x128
                    guard memoIndex < memo.count, canAppend(memo[memoIndex].count) else { return nil }
                    output.append(memo[memoIndex])
                } else if command == 0x22 {
                    // Extended memo recall (16-bit index + 0x28)
                    guard let index = reader.readUInt16BE() else { return nil }
                    let memoIndex = Int(index) + 0x28
                    guard memoIndex < memo.count, canAppend(memo[memoIndex].count) else { return nil }
                    output.append(memo[memoIndex])
                } else if command < 0x4B {
                    // Memo recall
                    let index = Int(command) - 0x23
                    guard index < memo.count, canAppend(memo[index].count) else { return nil }
                    output.append(memo[index])
                } else if command < 0xFE {
                    // Constant table lookup
                    let index = Int(command) - 0x4B
                    guard index < dcmp0ConstTable.count, canAppend(2) else { return nil }
                    output.appendUInt16BE(dcmp0ConstTable[index])
                } else if command == 0xFE {
                    // Extension command
                    guard executeExtensionCommand() else { return nil }
                } else if command == 0xFF {
                    // End of data
                    break
                }
            }
        }

        // Trim to exact size
        if output.count > header.decompressedSize {
            output = Data(output.prefix(header.decompressedSize))
        }

        return output
    }
}
