// Mac68KDisassembler.swift
// ClassicMacArchives
//
// Pure-Swift, WASI-safe, strict-memory-safe Motorola 68000 disassembler for Classic Mac OS
// code resources ('CODE', 'WDEF', 'CDEF', 'MDEF', 'LDEF', 'INIT', 'DRVR', 'cdev') with
// Classic Mac A-line OS/Toolbox trap annotations, Jump Table ('CODE' 0) decoding,
// Segment header parsing ('CODE' >= 1), and Device Driver ('DRVR') header parsing.
//
// Authoritative specifications:
// - Motorola M68000 Family Programmer's Reference Manual (M68000PM/AD, Section 4 & Section 8)
// - Inside Macintosh: Processes, Ch. 7 "Segment Manager" (pp. 7-4–7-9: CODE 0 Jump Table & CODE >= 1 headers)
// - Inside Macintosh: Devices, Ch. 1 "Device Manager" (pp. 1-14–1-18: DRVR resource header)
// - Inside Macintosh: Operating System Utilities, Ch. 8 "Trap Manager" (pp. 8-6–8-12: A-line traps)
// - Apple Universal Interfaces 3.4.2 CIncludes/Traps.h

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import ClassicMacFormats
import Utilities

/// Complete disassembly output produced by ``Mac68KDisassembler``.
public struct Mac68KDisassembly: Sendable, Equatable, Codable {
    /// A single decoded Motorola 68000 instruction (or data word / MacsBug symbol).
    public struct Instruction: Sendable, Equatable, Codable {
        /// Byte offset from the start of the resource payload.
        public let offset: Int
        /// Raw instruction bytes (typically 2..10 bytes).
        public let bytes: [UInt8]
        /// Optional symbolic label at this offset (e.g. `drvrOpen`, `seg_start`).
        public let label: String?
        /// Mnemonic (e.g. `"LINK"`, `"MOVE.L"`, `"_GetNextEvent"`, `"DC.W"`).
        public let mnemonic: String
        /// Formatted operand string (e.g. `"A6,#-$0010"`, `"D0,(A0)+"`).
        public let operands: String
        /// Optional trailing annotation comment (e.g. Classic Mac trap name, branch target, or MacsBug symbol).
        public let comment: String?
        /// Resolved Classic Mac A-line trap name when this instruction is an A-line trap (`0xA000..0xAFFF`).
        public let trapName: String?

        /// Formatted hex bytes string (big-endian 16-bit words separated by spaces, e.g. `"4E56 FFF0"`).
        public var hexWords: String {
            var parts: [String] = []
            var i = 0
            while i < bytes.count {
                if i + 1 < bytes.count {
                    let w = (UInt16(bytes[i]) << 8) | UInt16(bytes[i + 1])
                    parts.append(w.hex(4))
                    i += 2
                } else {
                    parts.append(bytes[i].hex(2))
                    i += 1
                }
            }
            return parts.joined(separator: " ")
        }
    }

    /// Resource type being disassembled (`"CODE"`, `"DRVR"`, `"WDEF"`, etc.).
    public let resourceType: String
    /// Resource ID (`0` for Jump Table `'CODE' 0`, etc.).
    public let resourceID: Int16
    /// Structured header description lines (Jump Table, Segment Header, or DRVR header).
    public let headerLines: [String]
    /// Byte offset where executable 68K code begins.
    public let codeStartOffset: Int
    /// Decoded 68K instructions.
    public let instructions: [Instruction]
    /// Distinct Classic Mac A-line trap names referenced in this resource, sorted alphabetically.
    public let referencedTraps: [String]
    /// Whether output was capped at `maxInstructions` for very large code segments.
    public let wasTruncated: Bool

    /// Formats the complete disassembly as classic MPW/ResEdit-style `.s` assembly text.
    public func formattedAssembly() -> String {
        var lines: [String] = []
        lines.append("; Classic Mac 68K Disassembly — '\(resourceType)' ID \(resourceID)")
        for h in headerLines {
            lines.append("; \(h)")
        }
        if !referencedTraps.isEmpty {
            lines.append("; Traps (\(referencedTraps.count)): \(referencedTraps.prefix(12).joined(separator: ", "))\(referencedTraps.count > 12 ? ", ..." : "")")
        }
        lines.append("")

        for ins in instructions {
            if let label = ins.label {
                lines.append("\(label):")
            }
            let addrStr = ins.offset.hex(6)
            let hexRaw = ins.hexWords
            let hexPad = hexRaw.count < 20 ? hexRaw + String(repeating: " ", count: 20 - hexRaw.count) : hexRaw
            let mnemRaw = ins.mnemonic
            let mnemPad = mnemRaw.count < 12 ? mnemRaw + String(repeating: " ", count: 12 - mnemRaw.count) : mnemRaw
            var line = "\(addrStr):  \(hexPad)  \(mnemPad)\(ins.operands)"
            if let c = ins.comment, !c.isEmpty {
                if line.count < 60 {
                    line += String(repeating: " ", count: 60 - line.count)
                } else {
                    line += "  "
                }
                line += "; \(c)"
            }
            lines.append(line)
        }

        if wasTruncated {
            lines.append("")
            lines.append("; ... disassembly truncated at \(instructions.count) instructions ...")
        }
        return lines.joined(separator: "\n")
    }
}

/// Pure-Swift Motorola 68000 disassembler specialized for Classic Macintosh code resources.
///
/// Supports `'CODE'` (Jump Table ID 0 and Near/Far code segments ID ≥ 1), `'DRVR'` (Device Driver
/// header & Open/Prime/Control/Status/Close routines), `'WDEF'`, `'CDEF'`, `'MDEF'`, `'LDEF'`,
/// `'INIT'`, and `'cdev'`, annotating every Classic Mac A-line (`0xA000..0xAFFF`) OS and Toolbox
/// trap using ``Mac68KTrapTable``.
public enum Mac68KDisassembler {
    /// Resource types automatically recognized as 68K executable code resources.
    public static let codeResourceTypes: Set<String> = [
        "CODE", "WDEF", "CDEF", "MDEF", "LDEF", "INIT", "DRVR", "cdev",
        "PDEF", "RDEV", "PACK", "PTCH", "dcmp", "snth", "sift", "XCMD", "XFCN",
    ]

    /// Returns `true` if `resourceType` is a Classic Mac 68K code resource type.
    public static func isCodeResourceType(_ resourceType: String) -> Bool {
        codeResourceTypes.contains(resourceType)
    }

    /// Disassembles a Classic Mac 68K code resource.
    ///
    /// - Parameters:
    ///   - data: Raw resource bytes.
    ///   - resourceType: 4-character resource type (`"CODE"`, `"DRVR"`, `"WDEF"`, etc.).
    ///   - resourceID: Signed 16-bit resource ID (controls `'CODE' 0` Jump Table handling).
    ///   - maxInstructions: Upper bound on decoded instructions (default `2000`).
    /// - Returns: A structured ``Mac68KDisassembly``.
    public static func disassemble(
        _ data: Data,
        resourceType: String,
        resourceID: Int16 = 1,
        maxInstructions: Int = 2000
    ) -> Mac68KDisassembly {
        // 1. Special case: 'CODE' ID 0 is the Classic Mac Segment Loader Jump Table, not raw instructions.
        if resourceType == "CODE" && resourceID == 0 {
            return disassembleCode0JumpTable(data)
        }

        var headerLines: [String] = []
        var labelsByOffset: [Int: String] = [:]
        var codeStart = 0

        // 2. Parse resource-specific code headers.
        if resourceType == "CODE" && resourceID >= 1 {
            if data.count >= 40, data.readUInt16(at: 0) == 0xFFFF, data.readUInt16(at: 2) == 0x0000 {
                // Far-model (32-bit everything) CODE segment header (Inside Macintosh: Processes, p. 7-9)
                let jtEntries = data.readUInt32(at: 16)
                let firstJTOff = data.readUInt32(at: 12)
                headerLines.append("CODE Segment (Far Model, 40-byte header): \(jtEntries) JT entries, first JT offset 0x\(firstJTOff.hex(4))")
                codeStart = 40
                labelsByOffset[codeStart] = "seg_\(resourceID)_entry"
            } else if data.count >= 4 {
                // Classic near-model 4-byte segment header (Inside Macintosh: Processes, p. 7-8)
                let firstJTOff = data.readUInt16(at: 0)
                let jtEntries = data.readUInt16(at: 2)
                headerLines.append("CODE Segment (Near Model, 4-byte header): \(jtEntries) JT entries, first JT offset 0x\(firstJTOff.hex(4))")
                codeStart = 4
                labelsByOffset[codeStart] = "seg_\(resourceID)_entry"
            }
        } else if resourceType == "DRVR" && data.count >= 18 {
            // Classic Mac Device Driver header (Inside Macintosh: Devices, Ch. 1 pp. 1-14–1-18)
            let flags = data.readUInt16(at: 0)
            let delay = data.readUInt16(at: 2)
            let eMask = data.readUInt16(at: 4)
            let menuID = Int16(bitPattern: data.readUInt16(at: 6))
            let openOff = Int(data.readUInt16(at: 8))
            let primeOff = Int(data.readUInt16(at: 10))
            let ctlOff = Int(data.readUInt16(at: 12))
            let statusOff = Int(data.readUInt16(at: 14))
            let closeOff = Int(data.readUInt16(at: 16))
            let nameParsed = MacResStringHelper.readPascalString(from: data, at: 18)
            let drvrName = nameParsed?.text ?? ""

            var flagNames: [String] = []
            if (flags & 0x0100) != 0 { flagNames.append("dReadEnable") }
            if (flags & 0x0200) != 0 { flagNames.append("dWritEnable") }
            if (flags & 0x0400) != 0 { flagNames.append("dCtlEnable") }
            if (flags & 0x0800) != 0 { flagNames.append("dStatEnable") }
            if (flags & 0x1000) != 0 { flagNames.append("dNeedGoodBye") }
            if (flags & 0x2000) != 0 { flagNames.append("dNeedTime") }
            if (flags & 0x4000) != 0 { flagNames.append("dNeedLock") }

            headerLines.append("DRVR Header: name=\"\(drvrName)\" flags=0x\(flags.hex(4)) [\(flagNames.joined(separator: "|"))]")
            headerLines.append("DRVR Params: delay=\(delay) ticks, eMask=0x\(eMask.hex(4)), menuID=\(menuID)")
            headerLines.append("DRVR Entry Points: Open=0x\(openOff.hex(4)), Prime=0x\(primeOff.hex(4)), Control=0x\(ctlOff.hex(4)), Status=0x\(statusOff.hex(4)), Close=0x\(closeOff.hex(4))")

            let entryPairs: [(Int, String)] = [
                (openOff, "drvrOpen"),
                (primeOff, "drvrPrime"),
                (ctlOff, "drvrControl"),
                (statusOff, "drvrStatus"),
                (closeOff, "drvrClose"),
            ]
            var minEntry = data.count
            for (off, name) in entryPairs where off >= 18 && off < data.count {
                if let existing = labelsByOffset[off] {
                    labelsByOffset[off] = "\(existing) / \(name)"
                } else {
                    labelsByOffset[off] = name
                }
                if off < minEntry { minEntry = off }
            }
            let afterName = ((nameParsed?.nextOffset ?? 18) + 1) & ~1
            codeStart = (minEntry < data.count && minEntry >= afterName) ? minEntry : min(afterName, data.count)
        } else {
            // Standard standalone 68K code resources (WDEF, CDEF, MDEF, LDEF, INIT, cdev, etc.)
            headerLines.append("68K Code Resource ('\(resourceType)' ID \(resourceID), \(data.count) bytes)")
            if data.count >= 12, data.byte(at: 0) == 0x60 {
                // Common MPW/Think C header convention: BRA.S +n followed by flags, 4CC type, ID, version
                if let sigBytes = data.safeSubdata(offset: 4, length: 4),
                   let sigCode = FourCharCode(parsing: sigBytes),
                   sigCode.stringValue == resourceType {
                    let hdrID = Int16(bitPattern: data.readUInt16(at: 8))
                    let hdrVer = data.readUInt16(at: 10)
                    headerLines.append("Standard Resource Header: '\(sigCode.stringValue)' ID \(hdrID) ver 0x\(hdrVer.hex(4))")
                }
            }
            labelsByOffset[0] = "\(resourceType.filter { $0 != " " })_\(resourceID)_entry"
        }

        // 3. Disassemble instruction stream from `codeStart`.
        var cursor = codeStart
        var instructions: [Mac68KDisassembly.Instruction] = []
        var trapSet = Set<String>()
        var truncated = false
        var prevEndedSubroutine = false

        while cursor < data.count {
            if instructions.count >= maxInstructions {
                truncated = true
                break
            }

            // Detect MPW / MacsBug trailing ASCII symbol right after RTS / RTD / JMP (A0)
            if prevEndedSubroutine, let sym = tryReadMacsBugSymbol(data, at: cursor) {
                let slice = [UInt8](data.safeSubdata(offset: cursor, length: sym.byteLength) ?? Data())
                instructions.append(Mac68KDisassembly.Instruction(
                    offset: cursor,
                    bytes: slice,
                    label: labelsByOffset[cursor],
                    mnemonic: "DC.B",
                    operands: "\"\(sym.name)\"",
                    comment: "MacsBug symbol",
                    trapName: nil
                ))
                cursor += sym.byteLength
                prevEndedSubroutine = false
                continue
            }

            if cursor + 1 >= data.count {
                // Trailing odd byte at end of resource
                let b = data.byte(at: cursor) ?? 0
                instructions.append(Mac68KDisassembly.Instruction(
                    offset: cursor,
                    bytes: [b],
                    label: labelsByOffset[cursor],
                    mnemonic: "DC.B",
                    operands: "$\(b.hex(2))",
                    comment: nil,
                    trapName: nil
                ))
                break
            }

            let decoded = decodeInstruction(data, at: cursor, label: labelsByOffset[cursor])
            instructions.append(decoded.instruction)
            if let t = decoded.instruction.trapName {
                trapSet.insert(t)
            }
            prevEndedSubroutine = decoded.endsSubroutine
            cursor = decoded.nextOffset
        }

        return Mac68KDisassembly(
            resourceType: resourceType,
            resourceID: resourceID,
            headerLines: headerLines,
            codeStartOffset: codeStart,
            instructions: instructions,
            referencedTraps: trapSet.sorted(),
            wasTruncated: truncated
        )
    }

    // MARK: - 'CODE' 0 Jump Table Decoder

    /// Decodes a Classic Mac `'CODE' 0` Segment Loader Jump Table resource.
    ///
    /// Reference: *Inside Macintosh: Processes*, Ch. 7 "Segment Manager" (pp. 7-4–7-8):
    /// - `0..3`: `aboveA5Size` (bytes above A5: jump table + app parameters)
    /// - `4..7`: `belowA5Size` (bytes below A5: QuickDraw globals + app globals)
    /// - `8..11`: `jumpTableSize` (total byte size of jump table entries)
    /// - `12..15`: `jumpTableOffset` (offset from A5 to jump table, normally `0x0020`)
    /// - `16..`: 8-byte Jump Table entries (`offset: UInt16`, `0x3F3C` `MOVE.W #seg,-(SP)`, `0xA9F0` `_LoadSeg`).
    private static func disassembleCode0JumpTable(_ data: Data) -> Mac68KDisassembly {
        guard data.count >= 16 else {
            return Mac68KDisassembly(
                resourceType: "CODE",
                resourceID: 0,
                headerLines: ["CODE 0 Jump Table (truncated: \(data.count) bytes)"],
                codeStartOffset: 0,
                instructions: [],
                referencedTraps: [],
                wasTruncated: false
            )
        }
        let aboveA5 = data.readUInt32(at: 0)
        let belowA5 = data.readUInt32(at: 4)
        let jtSize = data.readUInt32(at: 8)
        let jtOffset = data.readUInt32(at: 12)
        let entryCount = jtSize / 8

        let headers = [
            "CODE 0 Jump Table (Segment Loader Header, 16 bytes)",
            "Above A5: \(aboveA5) bytes (0x\(aboveA5.hex(4)))   Below A5 (Globals): \(belowA5) bytes (0x\(belowA5.hex(4)))",
            "Jump Table Size: \(jtSize) bytes (\(entryCount) entries)   A5 Offset: 0x\(jtOffset.hex(4))",
        ]

        var instructions: [Mac68KDisassembly.Instruction] = []
        var traps = Set<String>()
        var off = 16
        var idx = 0

        while off + 8 <= data.count && idx < 1024 {
            let entryBytes = [UInt8](data.safeSubdata(offset: off, length: 8) ?? Data())
            let w0 = data.readUInt16(at: off)
            let w1 = data.readUInt16(at: off + 2)
            let w2 = data.readUInt16(at: off + 4)
            let w3 = data.readUInt16(at: off + 6)
            let a5Disp = UInt64(jtOffset) + UInt64(idx * 8)

            if w1 == 0x3F3C && w3 == 0xA9F0 {
                // Standard unloaded jump table entry: DC.W offset; MOVE.W #segNum,-(SP); _LoadSeg
                traps.insert("_LoadSeg")
                instructions.append(Mac68KDisassembly.Instruction(
                    offset: off,
                    bytes: entryBytes,
                    label: "JT_\(idx) (A5+$\(a5Disp.hex(4)))",
                    mnemonic: "_LoadSeg",
                    operands: "CODE #\(w2) + $\(w0.hex(4))",
                    comment: "Unloaded JT entry -> segment \(w2) offset 0x\(w0.hex(4))",
                    trapName: "_LoadSeg"
                ))
            } else {
                instructions.append(Mac68KDisassembly.Instruction(
                    offset: off,
                    bytes: entryBytes,
                    label: "JT_\(idx) (A5+$\(a5Disp.hex(4)))",
                    mnemonic: "DC.W",
                    operands: "$\(w0.hex(4)),$\(w1.hex(4)),$\(w2.hex(4)),$\(w3.hex(4))",
                    comment: "Jump table entry \(idx)",
                    trapName: nil
                ))
            }
            off += 8
            idx += 1
        }

        return Mac68KDisassembly(
            resourceType: "CODE",
            resourceID: 0,
            headerLines: headers,
            codeStartOffset: 16,
            instructions: instructions,
            referencedTraps: traps.sorted(),
            wasTruncated: false
        )
    }

    // MARK: - MacsBug Symbol Detection

    private struct MacsBugSymbol {
        let name: String
        let byteLength: Int
    }

    /// Detects a Classic Mac MPW/CodeWarrior MacsBug inline symbol immediately following `RTS`/`RTD`/`JMP (A0)`.
    ///
    /// Convention: first byte `b0` has bit 7 set (`0x80..0xFF`).
    /// - If `b0` is `0x81...0x9F`: its low 5 bits are the symbol length (`1...31`), followed by ASCII bytes + optional
    ///   pad byte. This is what compilers write for names of up to 31 characters.
    /// - If `b0 == 0x80`: next byte is the symbol length, for longer names. The rest is the same.
    /// - If `(b0 & 0x7F)` is printable ASCII (`0x20..0x7E`): fixed 8-byte symbol where the first byte has bit 7 set.
    private static func tryReadMacsBugSymbol(_ data: Data, at offset: Int) -> MacsBugSymbol? {
        guard let b0 = data.byte(at: offset), (b0 & 0x80) != 0 else { return nil }
        if b0 < 0xA0 {
            let len: Int
            let textOffset: Int
            if b0 == 0x80 {
                len = Int(data.byte(at: offset + 1) ?? 0)
                textOffset = 2
            } else {
                len = Int(b0 & 0x1F)
                textOffset = 1
            }
            guard len >= 1, offset + textOffset + len <= data.count else { return nil }
            var chars: [UInt8] = []
            for i in 0..<len {
                let c = data.byte(at: offset + textOffset + i) ?? 0
                guard c >= 0x20 && c < 0x7F else { return nil }
                chars.append(c)
            }
            // MacsBug symbol + trailing 2-byte constant-pool size word, word-aligned.
            var total = textOffset + len
            if total % 2 != 0 { total += 1 }
            if offset + total + 2 <= data.count && data.readUInt16(at: offset + total) == 0 {
                total += 2
            }
            return MacsBugSymbol(name: String(decoding: chars, as: UTF8.self), byteLength: total)
        }

        // Fixed 8-byte MacsBug symbol (first byte has bit 7 set, bits 6..0 are printable ASCII)
        let firstChar = b0 & 0x7F
        guard firstChar >= 0x20 && firstChar < 0x7F, offset + 8 <= data.count else { return nil }
        var chars: [UInt8] = [firstChar]
        for i in 1..<8 {
            let c = data.byte(at: offset + i) ?? 0
            guard c >= 0x20 && c < 0x7F else { return nil }
            chars.append(c)
        }
        // Trim trailing spaces cleanly in pure Swift
        while chars.last == 0x20 { chars.removeLast() }
        guard !chars.isEmpty else { return nil }
        var total = 8
        if offset + 10 <= data.count && data.readUInt16(at: offset + 8) == 0 {
            total = 10
        }
        return MacsBugSymbol(name: String(decoding: chars, as: UTF8.self), byteLength: total)
    }

    // MARK: - Core Motorola 68000 Instruction Decoder

    private struct DecodedStep {
        let instruction: Mac68KDisassembly.Instruction
        let nextOffset: Int
        let endsSubroutine: Bool
    }

    private struct Reader {
        let data: Data
        let startOffset: Int
        var cursor: Int

        init(data: Data, at offset: Int) {
            self.data = data
            self.startOffset = offset
            self.cursor = offset
        }

        mutating func readUInt16() -> UInt16? {
            guard cursor + 2 <= data.count else { return nil }
            let val = data.readUInt16(at: cursor)
            cursor += 2
            return val
        }

        mutating func readUInt32() -> UInt32? {
            guard cursor + 4 <= data.count else { return nil }
            let val = data.readUInt32(at: cursor)
            cursor += 4
            return val
        }

        func consumedBytes() -> [UInt8] {
            let len = max(0, cursor - startOffset)
            return [UInt8](data.safeSubdata(offset: startOffset, length: len) ?? Data())
        }
    }

    private static let conditionCodes: [String] = [
        "T", "F", "HI", "LS", "CC", "CS", "NE", "EQ",
        "VC", "VS", "PL", "MI", "GE", "LT", "GT", "LE",
    ]

    private static func signedHex16(_ val: Int16) -> String {
        if val < 0 {
            let mag = Int(-Int32(val))
            return "-$\(mag.hex(mag <= 0xFF ? 2 : 4))"
        }
        return "$\(Int(val).hex(val <= 0xFF ? 2 : 4))"
    }

    private static func signedHex8(_ val: Int8) -> String {
        if val < 0 {
            let mag = Int(-Int16(val))
            return "-$\(mag.hex(2))"
        }
        return "$\(Int(val).hex(2))"
    }

    private static func sizeSuffix(_ bits: UInt16) -> String? {
        switch bits {
        case 0: return ".B"
        case 1: return ".W"
        case 2: return ".L"
        default: return nil
        }
    }

    private static func byteSize(_ bits: UInt16) -> Int {
        switch bits {
        case 0: return 1
        case 1: return 2
        default: return 4
        }
    }

    /// Formats a Motorola 68000 Effective Address (`mode: 0..7`, `reg: 0..7`), consuming any
    /// extension words from `r`. `opSizeBytes` is 1, 2, or 4 for `#imm` decoding.
    private static func decodeEA(
        mode: UInt16,
        reg: UInt16,
        opSizeBytes: Int,
        reader r: inout Reader
    ) -> String? {
        switch mode {
        case 0: return "D\(reg)"
        case 1: return "A\(reg)"
        case 2: return "(A\(reg))"
        case 3: return "(A\(reg))+"
        case 4: return "-(A\(reg))"
        case 5:
            guard let ext = r.readUInt16() else { return nil }
            let disp = Int16(bitPattern: ext)
            return "\(signedHex16(disp))(A\(reg))"
        case 6:
            guard let ext = r.readUInt16() else { return nil }
            let disp = Int8(bitPattern: UInt8(ext & 0xFF))
            let isAddr = (ext & 0x8000) != 0
            let idxReg = (ext >> 12) & 0x07
            let isLong = (ext & 0x0800) != 0
            let idxName = "\(isAddr ? "A" : "D")\(idxReg).\(isLong ? "L" : "W")"
            return "\(signedHex8(disp))(A\(reg),\(idxName))"
        case 7:
            switch reg {
            case 0:
                guard let w = r.readUInt16() else { return nil }
                return "($\(w.hex(4))).W"
            case 1:
                guard let l = r.readUInt32() else { return nil }
                return "($\(l.hex(8))).L"
            case 2:
                let pcBase = r.cursor
                guard let ext = r.readUInt16() else { return nil }
                let disp = Int16(bitPattern: ext)
                let target = pcBase + Int(disp)
                return "\(signedHex16(disp))(PC) /* $\(max(0, target).hex(6)) */"
            case 3:
                guard let ext = r.readUInt16() else { return nil }
                let disp = Int8(bitPattern: UInt8(ext & 0xFF))
                let isAddr = (ext & 0x8000) != 0
                let idxReg = (ext >> 12) & 0x07
                let isLong = (ext & 0x0800) != 0
                let idxName = "\(isAddr ? "A" : "D")\(idxReg).\(isLong ? "L" : "W")"
                return "\(signedHex8(disp))(PC,\(idxName))"
            case 4:
                if opSizeBytes == 4 {
                    guard let l = r.readUInt32() else { return nil }
                    return "#$\(l.hex(8))"
                } else if opSizeBytes == 1 {
                    guard let w = r.readUInt16() else { return nil }
                    return "#$\(UInt8(w & 0xFF).hex(2))"
                } else {
                    guard let w = r.readUInt16() else { return nil }
                    return "#$\(w.hex(4))"
                }
            default:
                return nil
            }
        default:
            return nil
        }
    }

    /// Formats a 16-bit `MOVEM` register mask (handling bit reversal for `-(An)` predecrement mode).
    private static func formatRegisterList(_ mask: UInt16, reversed: Bool) -> String {
        var bits: [Bool] = Array(repeating: false, count: 16)
        for i in 0..<16 {
            let bitIdx = reversed ? (15 - i) : i
            bits[i] = ((mask >> bitIdx) & 1) != 0
        }
        func formatGroup(prefix: String, offset: Int) -> [String] {
            var runs: [String] = []
            var i = 0
            while i < 8 {
                if bits[offset + i] {
                    let start = i
                    while i + 1 < 8 && bits[offset + i + 1] { i += 1 }
                    if i > start {
                        runs.append("\(prefix)\(start)-\(prefix)\(i)")
                    } else {
                        runs.append("\(prefix)\(start)")
                    }
                }
                i += 1
            }
            return runs
        }
        let parts = formatGroup(prefix: "D", offset: 0) + formatGroup(prefix: "A", offset: 8)
        return parts.isEmpty ? "#$0000" : parts.joined(separator: "/")
    }

    private static func decodeInstruction(_ data: Data, at offset: Int, label: String?) -> DecodedStep {
        var r = Reader(data: data, at: offset)
        guard let op = r.readUInt16() else {
            return DecodedStep(
                instruction: Mac68KDisassembly.Instruction(
                    offset: offset, bytes: [], label: label, mnemonic: "DC.W", operands: "$0000", comment: nil, trapName: nil
                ),
                nextOffset: data.count,
                endsSubroutine: false
            )
        }

        func make(_ mnem: String, _ ops: String = "", comment: String? = nil, trap: String? = nil, endsSub: Bool = false) -> DecodedStep {
            DecodedStep(
                instruction: Mac68KDisassembly.Instruction(
                    offset: offset,
                    bytes: r.consumedBytes(),
                    label: label,
                    mnemonic: mnem,
                    operands: ops,
                    comment: comment,
                    trapName: trap
                ),
                nextOffset: r.cursor,
                endsSubroutine: endsSub
            )
        }

        func fallbackDCW() -> DecodedStep {
            var single = Reader(data: data, at: offset)
            _ = single.readUInt16()
            return DecodedStep(
                instruction: Mac68KDisassembly.Instruction(
                    offset: offset,
                    bytes: single.consumedBytes(),
                    label: label,
                    mnemonic: "DC.W",
                    operands: "$\(op.hex(4))",
                    comment: nil,
                    trapName: nil
                ),
                nextOffset: single.cursor,
                endsSubroutine: false
            )
        }

        let top = (op >> 12) & 0x0F
        let eaMode = (op >> 3) & 0x07
        let eaReg = op & 0x07

        switch top {
        // MARK: Group 0x0: Immediate ALU, Bit Ops, MOVEP
        case 0x0:
            // MOVEP (bits 8=1, eaMode=1)
            if (op & 0x0138) == 0x0108 {
                let dReg = (op >> 9) & 0x07
                let aReg = op & 0x07
                let opMode = (op >> 6) & 0x07
                guard let ext = r.readUInt16() else { return fallbackDCW() }
                let disp = signedHex16(Int16(bitPattern: ext))
                switch opMode {
                case 4: return make("MOVEP.W", "\(disp)(A\(aReg)),D\(dReg)")
                case 5: return make("MOVEP.L", "\(disp)(A\(aReg)),D\(dReg)")
                case 6: return make("MOVEP.W", "D\(dReg),\(disp)(A\(aReg))")
                case 7: return make("MOVEP.L", "D\(dReg),\(disp)(A\(aReg))")
                default: return fallbackDCW()
                }
            }
            // Dynamic bit ops (bit 8 == 1): BTST, BCHG, BCLR, BSET
            if (op & 0x0100) != 0 {
                let dReg = (op >> 9) & 0x07
                let bitOp = (op >> 6) & 0x03
                let mnems = ["BTST", "BCHG", "BCLR", "BSET"]
                guard let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: 1, reader: &r) else { return fallbackDCW() }
                return make(mnems[Int(bitOp)], "D\(dReg),\(ea)")
            }
            // Static bit ops (0x0800..0x08FF)
            if (op & 0x0F00) == 0x0800 {
                let bitOp = (op >> 6) & 0x03
                let mnems = ["BTST", "BCHG", "BCLR", "BSET"]
                guard let bitNum = r.readUInt16(),
                      let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: 1, reader: &r) else { return fallbackDCW() }
                return make(mnems[Int(bitOp)], "#$\(UInt8(bitNum & 0xFF).hex(2)),\(ea)")
            }
            // Immediate ALU: ORI(0), ANDI(2), SUBI(4), ADDI(6), EORI(10), CMPI(12)
            let sub = (op >> 8) & 0x0F
            let aluName: String? = switch sub {
            case 0x0: "ORI"
            case 0x2: "ANDI"
            case 0x4: "SUBI"
            case 0x6: "ADDI"
            case 0xA: "EORI"
            case 0xC: "CMPI"
            default: nil
            }
            if let name = aluName {
                let szBits = (op >> 6) & 0x03
                guard let sfx = sizeSuffix(szBits) else { return fallbackDCW() }
                let szBytes = byteSize(szBits)
                let immStr: String
                if szBytes == 4 {
                    guard let v = r.readUInt32() else { return fallbackDCW() }
                    immStr = "#$\(v.hex(8))"
                } else if szBytes == 1 {
                    guard let v = r.readUInt16() else { return fallbackDCW() }
                    immStr = "#$\(UInt8(v & 0xFF).hex(2))"
                } else {
                    guard let v = r.readUInt16() else { return fallbackDCW() }
                    immStr = "#$\(v.hex(4))"
                }
                if eaMode == 7 && eaReg == 4 && (sub == 0x0 || sub == 0x2 || sub == 0xA) {
                    return make("\(name)\(sfx)", "\(immStr),\(szBytes == 1 ? "CCR" : "SR")")
                }
                guard let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: szBytes, reader: &r) else { return fallbackDCW() }
                return make("\(name)\(sfx)", "\(immStr),\(ea)")
            }
            return fallbackDCW()

        // MARK: Groups 0x1, 0x2, 0x3: MOVE.B / MOVE.L / MOVE.W & MOVEA
        case 0x1, 0x2, 0x3:
            let (sfx, szBytes): (String, Int) = switch top {
            case 0x1: (".B", 1)
            case 0x2: (".L", 4)
            default: (".W", 2)
            }
            let dstReg = (op >> 9) & 0x07
            let dstMode = (op >> 6) & 0x07
            guard let srcEA = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: szBytes, reader: &r) else {
                return fallbackDCW()
            }
            if dstMode == 1 {
                guard top != 0x1 else { return fallbackDCW() }
                return make("MOVEA\(sfx)", "\(srcEA),A\(dstReg)")
            }
            guard let dstEA = decodeEA(mode: dstMode, reg: dstReg, opSizeBytes: szBytes, reader: &r) else {
                return fallbackDCW()
            }
            return make("MOVE\(sfx)", "\(srcEA),\(dstEA)")

        // MARK: Group 0x4: Miscellaneous (LINK/UNLK/RTS/JSR/JMP/LEA/PEA/MOVEM/CLR/TST/...)
        case 0x4:
            switch op {
            case 0x4AFC: return make("ILLEGAL")
            case 0x4E70: return make("RESET")
            case 0x4E71: return make("NOP")
            case 0x4E72:
                guard let imm = r.readUInt16() else { return fallbackDCW() }
                return make("STOP", "#$\(imm.hex(4))")
            case 0x4E73: return make("RTE", endsSub: true)
            case 0x4E74:
                guard let disp = r.readUInt16() else { return fallbackDCW() }
                return make("RTD", "#\(signedHex16(Int16(bitPattern: disp)))", endsSub: true)
            case 0x4E75: return make("RTS", endsSub: true)
            case 0x4E76: return make("TRAPV")
            case 0x4E77: return make("RTR", endsSub: true)
            default: break
            }
            if (op & 0xFFF0) == 0x4E40 {
                return make("TRAP", "#\(op & 0x0F)")
            }
            if (op & 0xFFF8) == 0x4E50 {
                guard let disp = r.readUInt16() else { return fallbackDCW() }
                return make("LINK", "A\(eaReg),#\(signedHex16(Int16(bitPattern: disp)))")
            }
            if (op & 0xFFF8) == 0x4E58 {
                return make("UNLK", "A\(eaReg)")
            }
            if (op & 0xFFF8) == 0x4E60 {
                return make("MOVE.L", "A\(eaReg),USP")
            }
            if (op & 0xFFF8) == 0x4E68 {
                return make("MOVE.L", "USP,A\(eaReg)")
            }
            if (op & 0xFFC0) == 0x4E80 {
                guard let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: 4, reader: &r) else { return fallbackDCW() }
                return make("JSR", ea)
            }
            if (op & 0xFFC0) == 0x4EC0 {
                guard let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: 4, reader: &r) else { return fallbackDCW() }
                // Classic Mac tail-call / MacsBug boundary: `JMP (A0)`
                return make("JMP", ea, endsSub: (op == 0x4ED0))
            }
            if (op & 0xF1C0) == 0x41C0 {
                let aReg = (op >> 9) & 0x07
                guard let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: 4, reader: &r) else { return fallbackDCW() }
                return make("LEA", "\(ea),A\(aReg)")
            }
            if (op & 0xF1C0) == 0x4180 {
                let dReg = (op >> 9) & 0x07
                guard let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: 2, reader: &r) else { return fallbackDCW() }
                return make("CHK.W", "\(ea),D\(dReg)")
            }
            if (op & 0xFB80) == 0x4880 && eaMode >= 2 {
                // MOVEM (direction bit 10: 0 = reg-to-mem, 1 = mem-to-reg; size bit 6: 0 = .W, 1 = .L)
                let toReg = (op & 0x0400) != 0
                let isLong = (op & 0x0040) != 0
                guard let mask = r.readUInt16(),
                      let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: isLong ? 4 : 2, reader: &r) else {
                    return fallbackDCW()
                }
                let regList = formatRegisterList(mask, reversed: !toReg && eaMode == 4)
                let sfx = isLong ? ".L" : ".W"
                return make("MOVEM\(sfx)", toReg ? "\(ea),\(regList)" : "\(regList),\(ea)")
            }
            if (op & 0xFFF8) == 0x4840 { return make("SWAP", "D\(eaReg)") }
            if (op & 0xFFF8) == 0x4880 { return make("EXT.W", "D\(eaReg)") }
            if (op & 0xFFF8) == 0x48C0 { return make("EXT.L", "D\(eaReg)") }
            if (op & 0xFFC0) == 0x4840 {
                guard let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: 4, reader: &r) else { return fallbackDCW() }
                return make("PEA", ea)
            }
            if (op & 0xFFC0) == 0x4800 {
                guard let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: 1, reader: &r) else { return fallbackDCW() }
                return make("NBCD", ea)
            }
            if (op & 0xFFC0) == 0x40C0 {
                guard let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: 2, reader: &r) else { return fallbackDCW() }
                return make("MOVE.W", "SR,\(ea)")
            }
            if (op & 0xFFC0) == 0x44C0 {
                guard let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: 2, reader: &r) else { return fallbackDCW() }
                return make("MOVE.W", "\(ea),CCR")
            }
            if (op & 0xFFC0) == 0x46C0 {
                guard let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: 2, reader: &r) else { return fallbackDCW() }
                return make("MOVE.W", "\(ea),SR")
            }
            if (op & 0xFFC0) == 0x4AC0 {
                guard let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: 1, reader: &r) else { return fallbackDCW() }
                return make("TAS", ea)
            }
            // Single-operand ALU: NEGX (0x40xx), CLR (0x42xx), NEG (0x44xx), NOT (0x46xx), TST (0x4Axx)
            let singleKind = (op >> 8) & 0x0F
            let singleName: String? = switch singleKind {
            case 0x0: "NEGX"
            case 0x2: "CLR"
            case 0x4: "NEG"
            case 0x6: "NOT"
            case 0xA: "TST"
            default: nil
            }
            if let name = singleName, let sfx = sizeSuffix((op >> 6) & 0x03) {
                let szBytes = byteSize((op >> 6) & 0x03)
                guard let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: szBytes, reader: &r) else { return fallbackDCW() }
                return make("\(name)\(sfx)", ea)
            }
            return fallbackDCW()

        // MARK: Group 0x5: ADDQ / SUBQ / Scc / DBcc
        case 0x5:
            let szBits = (op >> 6) & 0x03
            if szBits == 3 {
                let cc = conditionCodes[Int((op >> 8) & 0x0F)]
                if eaMode == 1 {
                    let pcBase = r.cursor
                    guard let disp = r.readUInt16() else { return fallbackDCW() }
                    let target = pcBase + Int(Int16(bitPattern: disp))
                    let dbName = cc == "F" ? "DBRA" : "DB\(cc)"
                    return make(dbName, "D\(eaReg),$\(max(0, target).hex(6))")
                }
                guard let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: 1, reader: &r) else { return fallbackDCW() }
                return make("S\(cc)", ea)
            }
            guard let sfx = sizeSuffix(szBits) else { return fallbackDCW() }
            let rawQuick = (op >> 9) & 0x07
            let quickVal = rawQuick == 0 ? 8 : Int(rawQuick)
            let isSub = (op & 0x0100) != 0
            guard let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: byteSize(szBits), reader: &r) else {
                return fallbackDCW()
            }
            return make("\(isSub ? "SUBQ" : "ADDQ")\(sfx)", "#\(quickVal),\(ea)")

        // MARK: Group 0x6: BRA / BSR / Bcc
        case 0x6:
            let condIdx = Int((op >> 8) & 0x0F)
            let mnemBase: String = switch condIdx {
            case 0: "BRA"
            case 1: "BSR"
            default: "B\(conditionCodes[condIdx])"
            }
            let disp8 = Int8(bitPattern: UInt8(op & 0xFF))
            let pcBase = offset + 2
            if disp8 == 0 {
                guard let disp16 = r.readUInt16() else { return fallbackDCW() }
                let signed16 = Int(Int16(bitPattern: disp16))
                let target = pcBase + signed16
                return make("\(mnemBase).W", "$\(max(0, target).hex(6))", comment: "PC\(signed16 >= 0 ? "+" : "")\(signed16)")
            } else if disp8 == -1 {
                // 68020+ 32-bit branch displacement
                guard let disp32 = r.readUInt32() else { return fallbackDCW() }
                let signed32 = Int(Int32(bitPattern: disp32))
                let target = pcBase.saturatingAdd(signed32)
                return make("\(mnemBase).L", "$\(max(0, target).hex(6))")
            } else {
                let target = pcBase + Int(disp8)
                return make("\(mnemBase).S", "$\(max(0, target).hex(6))", comment: "PC\(disp8 >= 0 ? "+" : "")\(disp8)")
            }

        // MARK: Group 0x7: MOVEQ
        case 0x7:
            guard (op & 0x0100) == 0 else { return fallbackDCW() }
            let dReg = (op >> 9) & 0x07
            let imm8 = Int8(bitPattern: UInt8(op & 0xFF))
            return make("MOVEQ", "#\(imm8),D\(dReg)")

        // MARK: Group 0x8: OR / DIVU / DIVS / SBCD
        case 0x8:
            let dReg = (op >> 9) & 0x07
            let opMode = (op >> 6) & 0x07
            if opMode == 3 || opMode == 7 {
                guard let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: 2, reader: &r) else { return fallbackDCW() }
                return make(opMode == 3 ? "DIVU.W" : "DIVS.W", "\(ea),D\(dReg)")
            }
            if opMode == 4 && (eaMode == 0 || eaMode == 1) {
                return make("SBCD", eaMode == 0 ? "D\(eaReg),D\(dReg)" : "-(A\(eaReg)),-(A\(dReg))")
            }
            let szBits = opMode & 0x03
            guard let sfx = sizeSuffix(szBits),
                  let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: byteSize(szBits), reader: &r) else {
                return fallbackDCW()
            }
            return make("OR\(sfx)", (opMode & 0x04) == 0 ? "\(ea),D\(dReg)" : "D\(dReg),\(ea)")

        // MARK: Group 0x9 & 0xD: SUB / SUBX / SUBA & ADD / ADDX / ADDA
        case 0x9, 0xD:
            let baseName = (top == 0x9) ? "SUB" : "ADD"
            let reg = (op >> 9) & 0x07
            let opMode = (op >> 6) & 0x07
            if opMode == 3 || opMode == 7 {
                let isLong = (opMode == 7)
                guard let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: isLong ? 4 : 2, reader: &r) else {
                    return fallbackDCW()
                }
                return make("\(baseName)A\(isLong ? ".L" : ".W")", "\(ea),A\(reg)")
            }
            if (opMode & 0x04) != 0 && (eaMode == 0 || eaMode == 1) {
                guard let sfx = sizeSuffix(opMode & 0x03) else { return fallbackDCW() }
                return make("\(baseName)X\(sfx)", eaMode == 0 ? "D\(eaReg),D\(reg)" : "-(A\(eaReg)),-(A\(reg))")
            }
            let szBits = opMode & 0x03
            guard let sfx = sizeSuffix(szBits),
                  let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: byteSize(szBits), reader: &r) else {
                return fallbackDCW()
            }
            return make("\(baseName)\(sfx)", (opMode & 0x04) == 0 ? "\(ea),D\(reg)" : "D\(reg),\(ea)")

        // MARK: Group 0xA: Classic Mac A-Line OS & Toolbox Traps
        case 0xA:
            if let trapName = Mac68KTrapTable.name(for: op) {
                let isToolbox = (op & 0x0800) != 0
                let kindLabel = isToolbox ? "Toolbox Trap" : "OS Trap"
                return make(trapName, "", comment: "\(kindLabel) $\(op.hex(4))", trap: trapName)
            }
            return make("A-LINE", "$\(op.hex(4))", comment: "Unmapped Mac Trap $\(op.hex(4))")

        // MARK: Group 0xB: CMP / CMPA / CMPM / EOR
        case 0xB:
            let reg = (op >> 9) & 0x07
            let opMode = (op >> 6) & 0x07
            if opMode == 3 || opMode == 7 {
                let isLong = (opMode == 7)
                guard let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: isLong ? 4 : 2, reader: &r) else {
                    return fallbackDCW()
                }
                return make("CMPA\(isLong ? ".L" : ".W")", "\(ea),A\(reg)")
            }
            if (opMode & 0x04) != 0 && eaMode == 1 {
                guard let sfx = sizeSuffix(opMode & 0x03) else { return fallbackDCW() }
                return make("CMPM\(sfx)", "(A\(eaReg))+,(A\(reg))+")
            }
            let szBits = opMode & 0x03
            guard let sfx = sizeSuffix(szBits),
                  let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: byteSize(szBits), reader: &r) else {
                return fallbackDCW()
            }
            if (opMode & 0x04) == 0 {
                return make("CMP\(sfx)", "\(ea),D\(reg)")
            } else {
                return make("EOR\(sfx)", "D\(reg),\(ea)")
            }

        // MARK: Group 0xC: AND / MULU / MULS / ABCD / EXG
        case 0xC:
            let reg = (op >> 9) & 0x07
            let opMode = (op >> 6) & 0x07
            if opMode == 3 || opMode == 7 {
                guard let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: 2, reader: &r) else { return fallbackDCW() }
                return make(opMode == 3 ? "MULU.W" : "MULS.W", "\(ea),D\(reg)")
            }
            if opMode == 4 && (eaMode == 0 || eaMode == 1) {
                return make("ABCD", eaMode == 0 ? "D\(eaReg),D\(reg)" : "-(A\(eaReg)),-(A\(reg))")
            }
            if (op & 0x01F8) == 0x0140 { return make("EXG", "D\(reg),D\(eaReg)") }
            if (op & 0x01F8) == 0x0148 { return make("EXG", "A\(reg),A\(eaReg)") }
            if (op & 0x01F8) == 0x0188 { return make("EXG", "D\(reg),A\(eaReg)") }
            let szBits = opMode & 0x03
            guard let sfx = sizeSuffix(szBits),
                  let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: byteSize(szBits), reader: &r) else {
                return fallbackDCW()
            }
            return make("AND\(sfx)", (opMode & 0x04) == 0 ? "\(ea),D\(reg)" : "D\(reg),\(ea)")

        // MARK: Group 0xE: Shift & Rotate (ASL/ASR/LSL/LSR/ROXL/ROXR/ROL/ROR)
        case 0xE:
            let dir = (op & 0x0100) != 0 ? "L" : "R"
            let szBits = (op >> 6) & 0x03
            let shiftBases = ["AS", "LS", "ROX", "RO"]
            if szBits == 3 {
                // Memory shift/rotate by 1 bit
                let kind = Int((op >> 9) & 0x03)
                guard (op & 0x0800) == 0,
                      let ea = decodeEA(mode: eaMode, reg: eaReg, opSizeBytes: 2, reader: &r) else {
                    return fallbackDCW()
                }
                return make("\(shiftBases[kind])\(dir).W", ea)
            }
            guard let sfx = sizeSuffix(szBits) else { return fallbackDCW() }
            let kind = Int((op >> 3) & 0x03)
            let isRegCount = (op & 0x0020) != 0
            let cntField = (op >> 9) & 0x07
            let src = isRegCount ? "D\(cntField)" : "#\(cntField == 0 ? 8 : Int(cntField))"
            return make("\(shiftBases[kind])\(dir)\(sfx)", "\(src),D\(eaReg)")

        // MARK: Group 0xF: F-Line Coprocessor / FPU
        case 0xF:
            return make("F-LINE", "$\(op.hex(4))", comment: "Coprocessor / 68881 FPU instruction")

        default:
            return fallbackDCW()
        }
    }
}
