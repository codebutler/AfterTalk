// StuffItTests.swift
// ClassicMacArchivesTests

import Foundation
import Testing
import ClassicMacFormats
import Utilities
@testable import ClassicMacArchives

@Suite("StuffIt Classic & StuffIt 5 Archives")
struct StuffItTests {

    // MARK: - Synthetic Archive Builders & Test Encoders

    private struct BitWriterLSB {
        var bytes: [UInt8] = []
        var buffer: UInt64 = 0
        var bitCount: Int = 0

        mutating func writeBits(_ value: UInt32, count: Int) {
            buffer |= UInt64(value) << bitCount
            bitCount += count
            while bitCount >= 8 {
                bytes.append(UInt8(buffer & 0xFF))
                buffer >>= 8
                bitCount -= 8
            }
        }

        mutating func flush() -> Data {
            if bitCount > 0 {
                bytes.append(UInt8(buffer & 0xFF))
                buffer = 0
                bitCount = 0
            }
            return Data(bytes)
        }
    }

    private struct BitWriterMSB {
        var bytes: [UInt8] = []
        var buffer: UInt64 = 0
        var bitCount: Int = 0

        mutating func writeBits(_ value: UInt32, count: Int) {
            buffer = (buffer << count) | UInt64(value & ((1 << count) - 1))
            bitCount += count
            while bitCount >= 8 {
                bitCount -= 8
                bytes.append(UInt8((buffer >> bitCount) & 0xFF))
            }
        }

        mutating func writeBit(_ bit: UInt32) {
            writeBits(bit, count: 1)
        }

        mutating func flush() -> Data {
            if bitCount > 0 {
                bytes.append(UInt8((buffer << (8 - bitCount)) & 0xFF))
                buffer = 0
                bitCount = 0
            }
            return Data(bytes)
        }
    }

    /// Reference 14-bit LSB-first Unix compress / StuffIt Method 2 encoder for test fixtures.
    private static func encodeLZW14(_ input: Data, forceClearAfter: Int? = nil) -> Data {
        var writer = BitWriterLSB()
        var dict: [Int: Int] = [:] // (prefix << 8 | byte) -> code
        var codeBits = 9
        var nextCode = 257
        var maxCode = (1 << codeBits) - 1
        var codesInBlock = 0

        func emitCode(_ code: Int) {
            writer.writeBits(UInt32(code), count: codeBits)
            codesInBlock = (codesInBlock + 1) & 7
            if nextCode > maxCode && codeBits < 14 {
                alignBlock()
                codeBits += 1
                maxCode = (1 << codeBits) - 1
            }
        }

        func alignBlock() {
            if codesInBlock > 0 {
                let remaining = 8 - codesInBlock
                for _ in 0..<remaining {
                    writer.writeBits(0, count: codeBits)
                }
                codesInBlock = 0
            }
        }

        let bytes = Array(input)
        guard !bytes.isEmpty else { return Data() }

        var w = Int(bytes[0])
        var emittedCount = 0

        for i in 1..<bytes.count {
            let k = Int(bytes[i])
            let key = (w << 8) | k
            if let existing = dict[key] {
                w = existing
            } else {
                emitCode(w)
                emittedCount += 1

                if nextCode < (1 << 14) {
                    dict[key] = nextCode
                    nextCode += 1
                }

                if let clearAt = forceClearAfter, emittedCount == clearAt {
                    emitCode(256)
                    alignBlock()
                    dict.removeAll()
                    codeBits = 9
                    nextCode = 257
                    maxCode = (1 << codeBits) - 1
                }

                w = k
            }
        }
        emitCode(w)
        return writer.flush()
    }

    /// Reference Method 3 static Huffman encoder (MSB-first pre-order tree + coded bits).
    private static func encodeHuffman(_ input: Data) -> Data {
        indirect enum Node {
            case leaf(UInt8, Int)
            case branch(Node, Node, Int)
            var weight: Int {
                switch self {
                case .leaf(_, let w), .branch(_, _, let w): return w
                }
            }
        }

        var counts: [UInt8: Int] = [:]
        for b in input { counts[b, default: 0] += 1 }
        var nodes: [Node] = counts.map { .leaf($0.key, $0.value) }.sorted {
            if $0.weight != $1.weight { return $0.weight < $1.weight }
            if case .leaf(let a, _) = $0, case .leaf(let b, _) = $1 { return a < b }
            return false
        }
        if nodes.count == 1, case .leaf(let only, let w) = nodes[0] {
            nodes.append(.leaf(only ^ 0xFF, 0))
            _ = w
        }
        while nodes.count > 1 {
            nodes.sort { $0.weight < $1.weight }
            let left = nodes.removeFirst()
            let right = nodes.removeFirst()
            nodes.append(.branch(left, right, left.weight + right.weight))
        }
        let root = nodes[0]

        var writer = BitWriterMSB()
        var codes: [UInt8: (bits: UInt32, len: Int)] = [:]

        func serialize(_ node: Node, prefix: UInt32, len: Int) {
            switch node {
            case .leaf(let b, _):
                writer.writeBit(1)
                writer.writeBits(UInt32(b), count: 8)
                codes[b] = (prefix, len)
            case .branch(let l, let r, _):
                writer.writeBit(0)
                serialize(l, prefix: prefix << 1, len: len + 1)
                serialize(r, prefix: (prefix << 1) | 1, len: len + 1)
            }
        }
        serialize(root, prefix: 0, len: 0)

        for b in input {
            let c = codes[b]!
            writer.writeBits(c.bits, count: c.len)
        }
        return writer.flush()
    }

    /// Reference Method 15 (Arsenic) encoder matching the StuffIt 5 Arsenic spec for round-trip verification.
    private static func encodeArsenic(_ input: Data, randomized: Bool = false) -> Data {
        // 1. Apply RLE4 pre-pass (after 4 identical bytes, emit count of extra copies 0..255)
        var rle4: [UInt8] = []
        let bytes = Array(input)
        var idx = 0
        while idx < bytes.count {
            let b = bytes[idx]
            var run = 1
            while idx + run < bytes.count && bytes[idx + run] == b && run < 259 {
                run += 1
            }
            if run >= 4 {
                for _ in 0..<4 { rle4.append(b) }
                rle4.append(UInt8(run - 4))
            } else {
                for _ in 0..<run { rle4.append(b) }
            }
            idx += run
        }

        // Optional randomization pre-pass matching UnStuffEnginePPC.pef FUN_1002d970 (table @ 0x1003BE6C).
        if randomized {
            let randTable = StuffItDecompressor.arsenicRandomTable
            var rIdx = 0
            var rCount = randTable[0]
            for i in 0..<rle4.count {
                if rCount == 0 {
                    rle4[i] ^= 1
                    rIdx = (rIdx + 1) & 0xFF
                    rCount = randTable[rIdx]
                }
                rCount -= 1
            }
        }

        // 2. Forward BWT on rle4
        let n = rle4.count
        var rotations = Array(0..<n)
        rotations.sort { a, b in
            for k in 0..<n {
                let ca = rle4[(a + k) % n]
                let cb = rle4[(b + k) % n]
                if ca != cb { return ca < cb }
            }
            return a < b
        }
        var bwt = [UInt8](repeating: 0, count: n)
        var primaryIndex = 0
        for (pos, rot) in rotations.enumerated() {
            if rot == 0 { primaryIndex = pos }
            bwt[pos] = rle4[(rot + n - 1) % n]
        }

        // 3. MTF transform
        var mtfTable = (0..<256).map { UInt8($0) }
        var mtfIndices: [Int] = []
        mtfIndices.reserveCapacity(n)
        for byte in bwt {
            let pos = mtfTable.firstIndex(of: byte)!
            mtfIndices.append(pos)
            if pos > 0 {
                for k in stride(from: pos, through: 1, by: -1) {
                    mtfTable[k] = mtfTable[k - 1]
                }
                mtfTable[0] = byte
            }
        }

        // 4. Arithmetic encoder matching ArsenicArithmeticDecoder (26-bit range, carryless byte-buffered)
        struct Model {
            let first: Int
            let last: Int
            let inc: Int
            let limit: Int
            var freq: [Int]
            var total: Int
            init(_ first: Int, _ last: Int, _ inc: Int, _ limit: Int) {
                self.first = first; self.last = last; self.inc = inc; self.limit = limit
                let c = last - first + 1
                self.freq = [Int](repeating: inc, count: c)
                self.total = c * inc
            }
            mutating func update(_ idx: Int) {
                freq[idx] += inc
                total += inc
                if total > limit {
                    total = 0
                    for i in 0..<freq.count {
                        freq[i] = (freq[i] + 1) >> 1
                        total += freq[i]
                    }
                }
            }
        }

        struct ArithEncoder {
            static let one: UInt64 = 1 << 25
            static let half: UInt64 = 1 << 24
            var low: UInt64 = 0
            var range: UInt64 = one
            var bits: [UInt8] = []

            mutating func writeSymbol(_ sym: Int, model: inout Model) {
                let idx = sym - model.first
                var cum: UInt64 = 0
                for i in 0..<idx { cum += UInt64(model.freq[i]) }
                let renorm = range / UInt64(model.total)
                let symFreq = UInt64(model.freq[idx])
                low += renorm * cum
                // Authentic StuffIt Expander 5.5 (UnStuffEnginePPC.pef FUN_1002b9d4) last-symbol remainder rule:
                if cum + symFreq == UInt64(model.total) {
                    range -= renorm * cum
                } else {
                    range = renorm * symFreq
                }

                while range <= Self.half {
                    let outBit = UInt8((low >> 25) & 1)
                    if (low >> 26) != 0 {
                        // Propagate carry backwards into previously emitted bits
                        var back = bits.count - 1
                        while back >= 0 && bits[back] == 1 {
                            bits[back] = 0
                            back -= 1
                        }
                        if back >= 0 {
                            bits[back] = 1
                        }
                        low &= (UInt64(1) << 26) - 1
                    }
                    bits.append(outBit)
                    low = (low << 1) & ((UInt64(1) << 26) - 1)
                    range <<= 1
                }
                model.update(idx)
            }

            mutating func writeBitString(_ val: UInt32, bitCount: Int, model: inout Model) {
                for i in 0..<bitCount {
                    writeSymbol(Int((val >> i) & 1), model: &model)
                }
            }

            mutating func finish() -> Data {
                // Flush remaining 26 bits of `low`
                if (low >> 26) != 0 {
                    var back = bits.count - 1
                    while back >= 0 && bits[back] == 1 {
                        bits[back] = 0
                        back -= 1
                    }
                    if back >= 0 { bits[back] = 1 }
                    low &= (UInt64(1) << 26) - 1
                }
                for shift in stride(from: 25, through: 0, by: -1) {
                    bits.append(UInt8((low >> shift) & 1))
                }
                var out = Data()
                var cur: UInt8 = 0
                var cnt = 0
                for b in bits {
                    cur = (cur << 1) | b
                    cnt += 1
                    if cnt == 8 {
                        out.append(cur)
                        cur = 0
                        cnt = 0
                    }
                }
                if cnt > 0 {
                    out.append(cur << (8 - cnt))
                }
                return out
            }
        }

        var enc = ArithEncoder()
        var initialModel = Model(0, 1, 1, 256)
        var selectorModel = Model(0, 10, 8, 1024)
        var mtfModels = [
            Model(2, 3, 8, 1024),
            Model(4, 7, 4, 1024),
            Model(8, 15, 4, 1024),
            Model(16, 31, 4, 1024),
            Model(32, 63, 2, 1024),
            Model(64, 127, 2, 1024),
            Model(128, 255, 1, 1024),
        ]

        enc.writeBitString(0x41, bitCount: 8, model: &initialModel) // 'A'
        enc.writeBitString(0x73, bitCount: 8, model: &initialModel) // 's'
        let blockBits = 14 // 16384-byte block
        enc.writeBitString(UInt32(blockBits - 9), bitCount: 4, model: &initialModel)
        enc.writeSymbol(0, model: &initialModel) // endOfBlocks = false
        enc.writeSymbol(randomized ? 1 : 0, model: &initialModel) // randomized flag
        enc.writeBitString(UInt32(primaryIndex), bitCount: blockBits, model: &initialModel)

        var pos = 0
        while pos < mtfIndices.count {
            let v = mtfIndices[pos]
            if v == 0 {
                var zrun = 0
                while pos < mtfIndices.count && mtfIndices[pos] == 0 {
                    zrun += 1
                    pos += 1
                }
                // Bijective base-2 encoding of zrun
                var rem = zrun
                while rem > 0 {
                    if (rem & 1) == 1 {
                        enc.writeSymbol(0, model: &selectorModel)
                        rem = (rem - 1) >> 1
                    } else {
                        enc.writeSymbol(1, model: &selectorModel)
                        rem = (rem - 2) >> 1
                    }
                }
            } else {
                pos += 1
                if v == 1 {
                    enc.writeSymbol(2, model: &selectorModel)
                } else {
                    let bucket: Int
                    switch v {
                    case 2...3: bucket = 0
                    case 4...7: bucket = 1
                    case 8...15: bucket = 2
                    case 16...31: bucket = 3
                    case 32...63: bucket = 4
                    case 64...127: bucket = 5
                    default: bucket = 6
                    }
                    enc.writeSymbol(3 + bucket, model: &selectorModel)
                    enc.writeSymbol(v, model: &mtfModels[bucket])
                }
            }
        }

        enc.writeSymbol(10, model: &selectorModel) // end of block
        enc.writeSymbol(1, model: &initialModel)   // endOfBlocks = true
        enc.writeBitString(ClassicMacCRC.crc32(input), bitCount: 32, model: &initialModel)
        return enc.finish()
    }

    /// Build a synthetic StuffIt Classic (`SIT!` / `rLau`) archive.
    private struct ClassicSpec {
        enum Kind {
            case startFolder(String)
            case endFolder
            case file(
                name: String,
                type: String,
                creator: String,
                flags: UInt16,
                dataMethod: UInt8,
                rsrcMethod: UInt8,
                dataUncomp: Data,
                dataComp: Data,
                rsrcUncomp: Data,
                rsrcComp: Data,
                encrypted: Bool
            )
        }
        let kind: Kind
    }

    private static func buildClassicArchive(_ specs: [ClassicSpec]) -> Data {
        var body = Data()
        var topLevelCount: UInt16 = 0
        var depth = 0

        for spec in specs {
            var hdr = Data(count: 112)
            switch spec.kind {
            case .startFolder(let name):
                if depth == 0 { topLevelCount += 1 }
                depth += 1
                hdr[0] = 32
                hdr[1] = 32
                let nb = Array(MacRomanCodec.encodeWithReplacement(name).prefix(63))
                hdr[2] = UInt8(nb.count)
                for (i, b) in nb.enumerated() { hdr[3 + i] = b }
                let crc = ClassicMacCRC.ibm(hdr.subdata(in: 0..<110))
                hdr[110] = UInt8(crc >> 8); hdr[111] = UInt8(crc & 0xFF)
                body.append(hdr)

            case .endFolder:
                depth = max(0, depth - 1)
                hdr[0] = 33
                hdr[1] = 33
                let crc = ClassicMacCRC.ibm(hdr.subdata(in: 0..<110))
                hdr[110] = UInt8(crc >> 8); hdr[111] = UInt8(crc & 0xFF)
                body.append(hdr)

            case .file(let name, let type, let creator, let flags, let dMethod, let rMethod, let dUncomp, let dComp, let rUncomp, let rComp, let encrypted):
                if depth == 0 { topLevelCount += 1 }
                let encBit: UInt8 = encrypted ? 0x80 : 0
                hdr[0] = rMethod | encBit
                hdr[1] = dMethod | encBit
                let nb = Array(MacRomanCodec.encodeWithReplacement(name).prefix(63))
                hdr[2] = UInt8(nb.count)
                for (i, b) in nb.enumerated() { hdr[3 + i] = b }

                let tb = ClassicMacFormats.FourCharCode(type).bytes
                let cb = ClassicMacFormats.FourCharCode(creator).bytes
                for i in 0..<4 { hdr[66 + i] = tb[i]; hdr[70 + i] = cb[i] }
                hdr[74] = UInt8(flags >> 8); hdr[75] = UInt8(flags & 0xFF)

                let macTime = ClassicMacDate.macTimestamp(from: Date(timeIntervalSince1970: 946_684_800)).bigEndianBytes
                for i in 0..<4 { hdr[76 + i] = macTime[i]; hdr[80 + i] = macTime[i] }

                func put32(_ off: Int, _ val: Int) {
                    let b = UInt32(val).bigEndianBytes
                    for i in 0..<4 { hdr[off + i] = b[i] }
                }
                put32(84, rUncomp.count)
                put32(88, dUncomp.count)
                put32(92, rComp.count)
                put32(96, dComp.count)

                let rCRC = ClassicMacCRC.ibm(rUncomp)
                let dCRC = ClassicMacCRC.ibm(dUncomp)
                hdr[100] = UInt8(rCRC >> 8); hdr[101] = UInt8(rCRC & 0xFF)
                hdr[102] = UInt8(dCRC >> 8); hdr[103] = UInt8(dCRC & 0xFF)

                let hCRC = ClassicMacCRC.ibm(hdr.subdata(in: 0..<110))
                hdr[110] = UInt8(hCRC >> 8); hdr[111] = UInt8(hCRC & 0xFF)
                body.append(hdr)
                body.append(rComp)
                body.append(dComp)
            }
        }

        let totalLen = 22 + body.count
        var archive = Data()
        archive.append(contentsOf: "SIT!".utf8)
        archive.appendUInt16BE(topLevelCount)
        archive.appendUInt32BE(UInt32(totalLen))
        archive.append(contentsOf: "rLau".utf8)
        archive.append(2) // version 2
        archive.append(Data(count: 7))
        archive.append(body)
        return archive
    }

    // MARK: - Tests

    @Test("Positions are read from StuffIt Classic archives that have them", arguments: [true, false])
    func classicLocation(hasExtendedInfo: Bool) throws {
        let text = Data("text".utf8)
        var archive = Self.buildClassicArchive([ClassicSpec(kind: .file(
            name: "Note", type: "TEXT", creator: "ttxt", flags: 0, dataMethod: 0, rsrcMethod: 0,
            dataUncomp: text, dataComp: text, rsrcUncomp: Data(), rsrcComp: Data(), encrypted: false
        ))])
        func put16(_ offset: Int, _ value: UInt16) {
            archive[22 + offset] = UInt8(value >> 8)
            archive[22 + offset + 1] = UInt8(value & 0xFF)
        }
        // The checksum over the name field, at 34, tells newer archives from those with names of 63 characters.
        if hasExtendedInfo { put16(34, ClassicMacCRC.ibm(archive.subdata(in: 24..<56))) }
        put16(62, 40)
        put16(64, 300)
        put16(110, ClassicMacCRC.ibm(archive.subdata(in: 22..<132)))
        let parsed = try StuffItArchive.parse(archive)
        let file = try parsed.extract(parsed.entries[0])
        #expect(file.location.v == (hasExtendedInfo ? 40 : 0) && file.location.h == (hasExtendedInfo ? 300 : 0))
    }

    @Test("StuffIt Classic extracts folder hierarchy and Methods 0, 1 (RLE90), 2 (LZW14), 3 (Huffman)")
    func stuffItClassicMethods0123() throws {
        let plainData = Data("Uncompressed Classic Mac text file!".utf8)
        let plainRsrc = Data([0x00, 0x00, 0x01, 0x00, 0x11, 0x22, 0x33, 0x44])

        let rleRaw = Data(Array(repeating: UInt8(0x42), count: 60) + [0x90, 0x90, 0x55] + Array(repeating: UInt8(0x00), count: 30))
        let rleComp = BinHex4.encodeRLE90(rleRaw)

        let lzwRaw = Data(String(repeating: "AfterTalk AppleTalk AFP Filing Protocol! ", count: 40).utf8)
        let lzwComp = Self.encodeLZW14(lzwRaw, forceClearAfter: 50)

        let huffRaw = Data("AAAAABBBBCCCDDE Macintosh System 7.5.5 Huffman Compression Test!".utf8)
        let huffComp = Self.encodeHuffman(huffRaw)

        let archiveData = Self.buildClassicArchive([
            ClassicSpec(kind: .startFolder("Software")),
            ClassicSpec(kind: .file(
                name: "ReadMe",
                type: "TEXT",
                creator: "ttxt",
                flags: FinderFlags.hasBeenInited.rawValue,
                dataMethod: 0,
                rsrcMethod: 0,
                dataUncomp: plainData,
                dataComp: plainData,
                rsrcUncomp: plainRsrc,
                rsrcComp: plainRsrc,
                encrypted: false
            )),
            ClassicSpec(kind: .file(
                name: "RLEFile",
                type: "BINA",
                creator: "MACS",
                flags: 0,
                dataMethod: 1,
                rsrcMethod: 1,
                dataUncomp: rleRaw,
                dataComp: rleComp,
                rsrcUncomp: rleRaw,
                rsrcComp: rleComp,
                encrypted: false
            )),
            ClassicSpec(kind: .file(
                name: "LZWApp",
                type: "APPL",
                creator: "AFTK",
                flags: FinderFlags.hasBundle.rawValue,
                dataMethod: 2,
                rsrcMethod: 3,
                dataUncomp: lzwRaw,
                dataComp: lzwComp,
                rsrcUncomp: huffRaw,
                rsrcComp: huffComp,
                encrypted: false
            )),
            ClassicSpec(kind: .endFolder),
        ])

        #expect(StuffItArchive.isStuffIt(archiveData))
        let archive = try StuffItArchive.parse(archiveData)
        #expect(archive.version == .classic(2))
        #expect(archive.entries.count == 4)

        let folder = archive.entries[0]
        #expect(folder.isDirectory)
        #expect(folder.pathComponents == ["Software"])

        let readme = try archive.extract(archive.entries[1])
        #expect(archive.entries[1].pathComponents == ["Software", "ReadMe"])
        #expect(readme.fileType == ClassicMacFormats.FourCharCode("TEXT"))
        #expect(readme.creator == ClassicMacFormats.FourCharCode("ttxt"))
        #expect(readme.dataFork == plainData)
        #expect(readme.resourceFork == plainRsrc)

        let rleFile = try archive.extract(archive.entries[2])
        #expect(rleFile.dataFork == rleRaw)
        #expect(rleFile.resourceFork == rleRaw)

        let lzwApp = try archive.extract(archive.entries[3])
        #expect(lzwApp.fileType == ClassicMacFormats.FourCharCode("APPL"))
        #expect(lzwApp.creator == ClassicMacFormats.FourCharCode("AFTK"))
        #expect(lzwApp.dataFork == lzwRaw)
        #expect(lzwApp.resourceFork == huffRaw)
    }

    @Test("StuffIt Method 15 (Arsenic BWT + Arithmetic + RLE4 + CRC32) round-trip inside StuffIt 5 archive")
    func stuffIt5AndArsenicMethod15() throws {
        let payload = Data((
            "StuffIt 5 Arsenic BWT compression test: AAAAAAAA BBBBBB CCCCCCCC "
            + String(repeating: "Macintosh Quadra 800 running Mac OS 8.1! ", count: 12)
        ).utf8)
        let arsenicData = Self.encodeArsenic(payload)
        let rsrcPayload = Data([0x00, 0x00, 0x01, 0x00, 0x52, 0x53, 0x52, 0x43])

        // Build minimal StuffIt 5 archive with 100-byte header + 1 entry
        var archive = Data()
        let banner = "StuffIt (c)1997-2002 Aladdin Systems, Inc., http://www.aladdinsys.com/StuffIt/\r\n"
        archive.append(contentsOf: banner.utf8)
        if archive.count < 80 {
            archive.append(Data(count: 80 - archive.count))
        }
        archive.append(contentsOf: [0x00, 0x00, 0x05, 0x10]) // version/flags (80..83)
        archive.appendUInt32BE(0)          // archive length placeholder (84..87)
        archive.appendUInt32BE(0xDEAD_BEEF) // bytes 88..91 intentionally distinct from firstEntryOffset!
        archive.appendUInt16BE(1)          // rootItemCount (92..93)
        archive.appendUInt32BE(100)        // firstEntryOffset at bytes 94..97 per StuffIt 5 spec
        archive.appendUInt16BE(0)          // padding to 100

        let entryName = Data("ArsenicApp".utf8)
        let headerSize = 48 + entryName.count
        var entryHdr = Data(count: headerSize)
        let magic = UInt32(0xA5A5_A5A5).bigEndianBytes
        for i in 0..<4 { entryHdr[i] = magic[i] }
        entryHdr[4] = 1 // version 1
        entryHdr[6] = UInt8(headerSize >> 8); entryHdr[7] = UInt8(headerSize & 0xFF)
        entryHdr[9] = 0x10 // file with resource fork
        entryHdr[30] = UInt8(entryName.count >> 8); entryHdr[31] = UInt8(entryName.count & 0xFF)
        let uLen = UInt32(payload.count).bigEndianBytes
        let cLen = UInt32(arsenicData.count).bigEndianBytes
        for i in 0..<4 {
            entryHdr[34 + i] = uLen[i]
            entryHdr[38 + i] = cLen[i]
        }
        entryHdr[46] = 15 // Method 15 (Arsenic)
        for (i, b) in entryName.enumerated() { entryHdr[48 + i] = b }

        let hdrCRC = ClassicMacCRC.ibm(entryHdr)
        entryHdr[32] = UInt8(hdrCRC >> 8); entryHdr[33] = UInt8(hdrCRC & 0xFF)

        // Secondary header (36 bytes base for v1 Mac + 14 bytes rsrc metadata per FUN_1000d334/FUN_1000ef30)
        var sec = Data(count: 36 + 14)
        sec[1] = 0x01 // flags2: has resource fork
        let tb = ClassicMacFormats.FourCharCode("APPL").bytes
        let cb = ClassicMacFormats.FourCharCode("SIT!").bytes
        for i in 0..<4 { sec[4 + i] = tb[i]; sec[8 + i] = cb[i] }
        sec[12] = 0x20 // hasBundle
        let rULen = UInt32(rsrcPayload.count).bigEndianBytes
        for i in 0..<4 {
            sec[36 + i] = rULen[i]
            sec[40 + i] = rULen[i]
        }
        let rCRC = ClassicMacCRC.ibm(rsrcPayload)
        sec[44] = UInt8(rCRC >> 8); sec[45] = UInt8(rCRC & 0xFF)
        sec[48] = 0 // Stored resource fork
        let secCRC = ClassicMacCRC.ibm(sec)
        sec[2] = UInt8(secCRC >> 8); sec[3] = UInt8(secCRC & 0xFF)

        archive.append(entryHdr)
        archive.append(sec)
        archive.append(rsrcPayload)
        archive.append(arsenicData)

        let totalBytes = UInt32(archive.count).bigEndianBytes
        for i in 0..<4 { archive[84 + i] = totalBytes[i] }
        // Archive header CRC-16-IBM over bytes 0..<firstEntryOffset with bytes 98..99 zeroed (FUN_1000f8c0)
        let archCRC = ClassicMacCRC.ibm(archive.subdata(in: 0..<100))
        archive[98] = UInt8(archCRC >> 8); archive[99] = UInt8(archCRC & 0xFF)

        let parsed = try StuffItArchive.parse(archive)
        #expect(parsed.version == .stuffIt5)
        #expect(parsed.entries.count == 1)
        let extracted = try parsed.extract(parsed.entries[0])
        #expect(extracted.filename == "ArsenicApp")
        #expect(extracted.fileType == ClassicMacFormats.FourCharCode("APPL"))
        #expect(extracted.creator == ClassicMacFormats.FourCharCode("SIT!"))
        #expect(extracted.dataFork == payload)
        #expect(extracted.resourceFork == rsrcPayload)
    }

    @Test("StuffIt Method 13 (authentic static preset 1 + dynamic meta-table RLE) decompresses literals, matches, and extended lengths")
    func stuffItMethod13Decompression() throws {
        func buildCanonicalCodes(_ lengths: [Int]) -> [(code: UInt32, len: Int)] {
            let maxLen = lengths.max()!
            var blCount = [Int](repeating: 0, count: maxLen + 1)
            for l in lengths where l > 0 { blCount[l] += 1 }
            var nextCode = [UInt32](repeating: 0, count: maxLen + 1)
            var code: UInt32 = 0
            for bits in 1...maxLen {
                code = (code + UInt32(blCount[bits - 1])) << 1
                nextCode[bits] = code
            }
            return lengths.map { len -> (UInt32, Int) in
                guard len > 0 else { return (0, 0) }
                let c = nextCode[len]
                nextCode[len] += 1
                var rev: UInt32 = 0
                for b in 0..<len {
                    if ((c >> (len - 1 - b)) & 1) != 0 {
                        rev |= 1 << b
                    }
                }
                return (rev, len)
            }
        }

        // 1. Static Preset 1 (meta = 0x10: preset = meta >> 4 = 1, 321-sym first/second + 11-sym offset)
        let preset1 = try #require(StuffItDecompressor.method13StaticPresetLengths(preset: 1))
        let p1First = buildCanonicalCodes(preset1.first)
        let p1Second = buildCanonicalCodes(preset1.second)
        let p1Offset = buildCanonicalCodes(preset1.offset)

        var presetWriter = BitWriterLSB()
        // Emit "ABCD" literals using firstCode
        for ch in Array("ABCD".utf8) {
            let c = p1First[Int(ch)]
            presetWriter.writeBits(c.code, count: c.len)
        }
        // Match length 8 -> symbol 253 + 8 = 261 (using firstCode because previous was literal)
        let len8 = p1First[261]
        presetWriter.writeBits(len8.code, count: len8.len)
        // Distance 4 -> offset symbol 2 (((1 << 1) | 1) + 1 = 4) + 1 extra bit (1)
        let off4 = p1Offset[2]
        presetWriter.writeBits(off4.code, count: off4.len)
        presetWriter.writeBits(1, count: 1)
        // Next token uses secondCode! Emit match length 3 -> symbol 256, distance 1 -> offset symbol 0
        let len3 = p1Second[256]
        presetWriter.writeBits(len3.code, count: len3.len)
        let off1 = p1Offset[0]
        presetWriter.writeBits(off1.code, count: off1.len)
        // EOF -> authentic symbol 320 (0x140) using secondCode
        let eofP1 = p1Second[320]
        presetWriter.writeBits(eofP1.code, count: eofP1.len)

        var presetStream = Data([0x10]) // meta >> 4 == 1
        presetStream.append(presetWriter.flush())
        let presetResult = try StuffItDecompressor.decompress(presetStream, method: 13, uncompressedLength: 15)
        #expect(presetResult == Data("ABCDABCDABCDDDD".utf8))

        // 2. Dynamic single-table mode (meta = 0x08: preset 0, single table bit 3, 10 offset symbols)
        // Encode a 321-symbol literal/length table & 10-symbol offset table using the fixed 37-symbol meta table!
        let metaTable = StuffItDecompressor.method13MetaTable
        func writeMeta(_ w: inout BitWriterLSB, _ sym: Int) {
            let entry = metaTable[sym]
            w.writeBits(entry.code, count: entry.length)
        }
        func writeDynamicLengths(_ w: inout BitWriterLSB, _ lengths: [Int]) {
            var i = 0
            var last = -1 // -1 = none yet; 0 = unused (0xFF)
            while i < lengths.count {
                let target = lengths[i]
                // Count run of identical values if equal to last
                if i > 0 && target == last {
                    var run = 0
                    while i + run < lengths.count && lengths[i + run] == target && run < 74 {
                        run += 1
                    }
                    if run >= 11 {
                        writeMeta(&w, 36) // repeat 11 + 6b
                        w.writeBits(UInt32(run - 11), count: 6)
                        i += run
                        continue
                    } else if run >= 3 {
                        writeMeta(&w, 35) // repeat 3 + 3b
                        w.writeBits(UInt32(run - 3), count: 3)
                        i += run
                        continue
                    } else {
                        writeMeta(&w, 34) // repeat 1 + 1b
                        w.writeBits(UInt32(run - 1), count: 1)
                        i += run
                        continue
                    }
                }
                if target == 0 {
                    writeMeta(&w, 31) // unused (0xFF)
                } else if last > 0 && target == last + 1 {
                    writeMeta(&w, 32) // last + 1
                } else if last > 0 && target == last - 1 {
                    writeMeta(&w, 33) // last - 1
                } else {
                    writeMeta(&w, target - 1) // 0..30 -> len 1..31
                }
                last = target
                i += 1
            }
        }

        // Complete canonical table: 'X'(88)=2, 'Y'(89)=3, 'Z'(90)=2, 318=3, 319=3, 320(EOF)=3
        var dynLitLens = [Int](repeating: 0, count: 321)
        dynLitLens[88] = 2  // 'X'
        dynLitLens[89] = 3  // 'Y'
        dynLitLens[90] = 2  // 'Z'
        dynLitLens[318] = 3 // 10-bit + 65
        dynLitLens[319] = 3 // 15-bit + 65
        dynLitLens[320] = 3 // EOF

        // Active offset symbols (10 total): 0 (dist 1)=len 1, 1 (dist 2)=len 1
        var dynOffLens = [Int](repeating: 0, count: 10)
        dynOffLens[0] = 1
        dynOffLens[1] = 1

        let dynLitCodes = buildCanonicalCodes(dynLitLens)
        let dynOffCodes = buildCanonicalCodes(dynOffLens)

        var dynWriter = BitWriterLSB()
        writeDynamicLengths(&dynWriter, dynLitLens)
        writeDynamicLengths(&dynWriter, dynOffLens)

        // Emit 'X', 'Y', then sym 318 with extra=5 (length 70) at dist 2 (offSym 1, 0 extra bits)
        // -> "XY" + 35x"XY" = 72 bytes; then sym 319 with extra=2 (length 67) at dist 1 (offSym 0) -> 67x'Y'; then EOF 320!
        dynWriter.writeBits(dynLitCodes[88].code, count: dynLitCodes[88].len)
        dynWriter.writeBits(dynLitCodes[89].code, count: dynLitCodes[89].len)
        dynWriter.writeBits(dynLitCodes[318].code, count: dynLitCodes[318].len)
        dynWriter.writeBits(5, count: 10) // len = 5 + 65 = 70
        dynWriter.writeBits(dynOffCodes[1].code, count: dynOffCodes[1].len) // dist = (1 << 0) + 1 = 2
        dynWriter.writeBits(dynLitCodes[319].code, count: dynLitCodes[319].len)
        dynWriter.writeBits(2, count: 15) // len = 2 + 65 = 67
        dynWriter.writeBits(dynOffCodes[0].code, count: dynOffCodes[0].len) // dist = 1
        dynWriter.writeBits(dynLitCodes[320].code, count: dynLitCodes[320].len) // EOF

        var dynStream = Data([0x08]) // preset 0, single table, 10 offset symbols
        dynStream.append(dynWriter.flush())

        let expectedDyn = Data((String(repeating: "XY", count: 36) + String(repeating: "Y", count: 67)).utf8)
        let dynResult = try StuffItDecompressor.decompress(dynStream, method: 13, uncompressedLength: expectedDyn.count)
        #expect(dynResult == expectedDyn)

        // Data without a single match has no offset symbols, so every length in that table is "unused".
        var literalWriter = BitWriterLSB()
        writeDynamicLengths(&literalWriter, dynLitLens)
        writeDynamicLengths(&literalWriter, [Int](repeating: 0, count: 10))
        for symbol in [88, 89, 320] { literalWriter.writeBits(dynLitCodes[symbol].code, count: dynLitCodes[symbol].len) }
        let literals = try StuffItDecompressor.decompress(Data([0x08]) + literalWriter.flush(), method: 13, uncompressedLength: 2)
        #expect(literals == Data("XY".utf8))
    }

    @Test("StuffIt reports clear descriptive errors for encrypted entries, unknown methods, and StuffIt X")
    func stuffItErrorReporting() throws {
        // Encrypted entry
        let encArchive = Self.buildClassicArchive([
            ClassicSpec(kind: .file(
                name: "Secret",
                type: "TEXT",
                creator: "ttxt",
                flags: 0,
                dataMethod: 0,
                rsrcMethod: 0,
                dataUncomp: Data("hi".utf8),
                dataComp: Data("hi".utf8),
                rsrcUncomp: Data(),
                rsrcComp: Data(),
                encrypted: true
            )),
        ])
        let parsedEnc = try StuffItArchive.parse(encArchive)
        #expect(throws: ClassicMacArchiveError.encryptedArchive("Entry 'Secret' is password-protected")) {
            _ = try parsedEnc.extract(parsedEnc.entries[0])
        }

        // Unsupported compression method (e.g. Method 8 Miller-Wegman)
        let mwArchive = Self.buildClassicArchive([
            ClassicSpec(kind: .file(
                name: "OldMW",
                type: "BINA",
                creator: "SIT!",
                flags: 0,
                dataMethod: 8,
                rsrcMethod: 0,
                dataUncomp: Data("abcd".utf8),
                dataComp: Data("abcd".utf8),
                rsrcUncomp: Data(),
                rsrcComp: Data(),
                encrypted: false
            )),
        ])
        let parsedMW = try StuffItArchive.parse(mwArchive)
        #expect(throws: ClassicMacArchiveError.unsupportedCompressionMethod(8, name: "Miller-Wegman")) {
            _ = try parsedMW.extract(parsedMW.entries[0])
        }

        // StuffIt X (.sitx)
        let sitxData = Data("StuffIt! some compressed sitx bytes...".utf8)
        #expect(throws: ClassicMacArchiveError.self) {
            _ = try StuffItArchive.parse(sitxData)
        }
    }

    @Test("StuffIt 5 still verifies resource fork CRC-16 when only the data fork uses Method 15 (Arsenic)")
    func stuffIt5PerForkCRCVerification() throws {
        let payload = Data("Arsenic data fork with corrupted stored resource fork CRC".utf8)
        let arsenicData = Self.encodeArsenic(payload)
        let rsrcPayload = Data([0x00, 0x00, 0x01, 0x00, 0x52, 0x53, 0x52, 0x43])

        var archive = Data()
        let banner = "StuffIt (c)1997-2002 Aladdin Systems, Inc., http://www.aladdinsys.com/StuffIt/\r\n"
        archive.append(contentsOf: banner.utf8)
        if archive.count < 80 { archive.append(Data(count: 80 - archive.count)) }
        archive.append(contentsOf: [0x00, 0x00, 0x05, 0x10])
        archive.appendUInt32BE(0)
        archive.appendUInt32BE(0x1234_5678) // bytes 88..91 distinct from offset 94..97
        archive.appendUInt16BE(1)
        archive.appendUInt32BE(100)         // real firstEntryOffset at 94..97
        archive.appendUInt16BE(0)

        let entryName = Data("BadRsrcCRC".utf8)
        let headerSize = 48 + entryName.count
        var entryHdr = Data(count: headerSize)
        for (i, b) in UInt32(0xA5A5_A5A5).bigEndianBytes.enumerated() { entryHdr[i] = b }
        entryHdr[4] = 1
        entryHdr[6] = UInt8(headerSize >> 8); entryHdr[7] = UInt8(headerSize & 0xFF)
        entryHdr[9] = 0x10
        entryHdr[30] = UInt8(entryName.count >> 8); entryHdr[31] = UInt8(entryName.count & 0xFF)
        for (i, b) in UInt32(payload.count).bigEndianBytes.enumerated() { entryHdr[34 + i] = b }
        for (i, b) in UInt32(arsenicData.count).bigEndianBytes.enumerated() { entryHdr[38 + i] = b }
        entryHdr[46] = 15 // Data fork = Arsenic (Method 15)
        for (i, b) in entryName.enumerated() { entryHdr[48 + i] = b }
        let hdrCRC = ClassicMacCRC.ibm(entryHdr)
        entryHdr[32] = UInt8(hdrCRC >> 8); entryHdr[33] = UInt8(hdrCRC & 0xFF)

        var sec = Data(count: 36 + 14)
        sec[1] = 0x01 // has resource fork
        for (i, b) in UInt32(rsrcPayload.count).bigEndianBytes.enumerated() {
            sec[36 + i] = b; sec[40 + i] = b
        }
        // Deliberately corrupt resource fork CRC-16-IBM while using Method 0 (stored)
        let badRsrcCRC = ClassicMacCRC.ibm(rsrcPayload) ^ 0xFFFF
        sec[44] = UInt8(badRsrcCRC >> 8); sec[45] = UInt8(badRsrcCRC & 0xFF)
        sec[48] = 0 // Resource fork = Method 0 (Stored)
        let secCRC = ClassicMacCRC.ibm(sec)
        sec[2] = UInt8(secCRC >> 8); sec[3] = UInt8(secCRC & 0xFF)

        archive.append(entryHdr)
        archive.append(sec)
        archive.append(rsrcPayload)
        archive.append(arsenicData)
        for (i, b) in UInt32(archive.count).bigEndianBytes.enumerated() { archive[84 + i] = b }
        let archCRC = ClassicMacCRC.ibm(archive.subdata(in: 0..<100))
        archive[98] = UInt8(archCRC >> 8); archive[99] = UInt8(archCRC & 0xFF)

        let parsed = try StuffItArchive.parse(archive)
        #expect(throws: ClassicMacArchiveError.self) {
            _ = try parsed.extract(parsed.entries[0])
        }
    }

    @Test("StuffIt 5 traverses nested folders via cursor+34, handles dataPassInfoLen/rsrcPassInfoLen, OS versions 2/3/4, and verifies archive & secondary CRCs")
    func stuffIt5FolderOffsetsPassInfoAndCRCs() throws {
        func makeSit5Banner(firstEntryOffset: Int = 100) -> Data {
            var d = Data()
            let banner = "StuffIt (c)1997-2002 Aladdin Systems, Inc., http://www.aladdinsys.com/StuffIt/\r\n"
            d.append(contentsOf: banner.utf8)
            if d.count < 80 { d.append(Data(count: 80 - d.count)) }
            d.append(contentsOf: [0x1A, 0x00, 0x05, 0x00]) // 80..83
            d.appendUInt32BE(0)                             // 84..87 totalSize placeholder
            d.appendUInt32BE(UInt32(firstEntryOffset))      // 88..91 headerSize
            d.appendUInt16BE(1)                             // 92..93 rootItemCount
            d.appendUInt32BE(UInt32(firstEntryOffset))      // 94..97 firstEntryOffset
            d.appendUInt16BE(0)                             // 98..99 archive CRC placeholder
            if d.count < firstEntryOffset { d.append(Data(count: firstEntryOffset - d.count)) }
            return d
        }

        // 1. Folder with firstChildOffset at +34 (and distinct uncompressedFolderSize at +38)
        //    containing a v1 Mac file with non-zero dataPassInfoLen (+44) and rsrcPassInfoLen (+10),
        //    plus a v3 Unix sibling file (32B secondary header).
        let dirOffset = 100
        let dirName = Data("Apps".utf8)
        let dirHdrSize = 48 + dirName.count
        let dirSecSize = 36
        let child1Offset = dirOffset + dirHdrSize + dirSecSize

        let file1Name = Data("MacApp".utf8)
        let dataPassInfo = Data([0xDE, 0xAD, 0xBE, 0xEF]) // 4 bytes before filename at +48
        let rsrcPassInfo = Data([0x11, 0x22, 0x33])       // 3 bytes after 14B rsrc descriptor
        let file1Data = Data("Hello Mac!".utf8)
        let file1Rsrc = Data([0x01, 0x02, 0x03, 0x04])
        let file1HdrSize = 48 + dataPassInfo.count + file1Name.count
        let file1SecSize = 36 + 14 + rsrcPassInfo.count
        let child2Offset = child1Offset + file1HdrSize + file1SecSize + file1Rsrc.count + file1Data.count

        let file2Name = Data("unix.txt".utf8)
        let file2Data = Data("POSIX text".utf8)
        let file2HdrSize = 48 + file2Name.count
        let file2SecSize = 32 // version == 3 (Unix) secondary header is 32 bytes

        var dirHdr = Data(count: dirHdrSize)
        for (i, b) in UInt32(0xA5A5_A5A5).bigEndianBytes.enumerated() { dirHdr[i] = b }
        dirHdr[4] = 1
        dirHdr[6] = UInt8(dirHdrSize >> 8); dirHdr[7] = UInt8(dirHdrSize & 0xFF)
        dirHdr[9] = 0x40 // directory
        dirHdr[30] = UInt8(dirName.count >> 8); dirHdr[31] = UInt8(dirName.count & 0xFF)
        // +34 = firstChildOffset, +38 = uncompressedFolderSize (deliberately bogus offset!)
        for (i, b) in UInt32(child1Offset).bigEndianBytes.enumerated() { dirHdr[34 + i] = b }
        for (i, b) in UInt32(999_999).bigEndianBytes.enumerated() { dirHdr[38 + i] = b }
        for (i, b) in dirName.enumerated() { dirHdr[48 + i] = b }
        let dirCRC = ClassicMacCRC.ibm(dirHdr)
        dirHdr[32] = UInt8(dirCRC >> 8); dirHdr[33] = UInt8(dirCRC & 0xFF)

        var dirSec = Data(count: dirSecSize)
        let dirSecCRC = ClassicMacCRC.ibm(dirSec)
        dirSec[2] = UInt8(dirSecCRC >> 8); dirSec[3] = UInt8(dirSecCRC & 0xFF)

        var f1Hdr = Data(count: file1HdrSize)
        for (i, b) in UInt32(0xA5A5_A5A5).bigEndianBytes.enumerated() { f1Hdr[i] = b }
        f1Hdr[4] = 1
        f1Hdr[6] = UInt8(file1HdrSize >> 8); f1Hdr[7] = UInt8(file1HdrSize & 0xFF)
        f1Hdr[9] = 0x00 // file (unencrypted for extraction check while still testing dataPassInfoLen skip)
        for (i, b) in UInt32(child2Offset).bigEndianBytes.enumerated() { f1Hdr[22 + i] = b }
        for (i, b) in UInt32(dirOffset).bigEndianBytes.enumerated() { f1Hdr[26 + i] = b }
        f1Hdr[30] = UInt8(file1Name.count >> 8); f1Hdr[31] = UInt8(file1Name.count & 0xFF)
        for (i, b) in UInt32(file1Data.count).bigEndianBytes.enumerated() {
            f1Hdr[34 + i] = b; f1Hdr[38 + i] = b
        }
        let f1DataCRC = ClassicMacCRC.ibm(file1Data)
        f1Hdr[42] = UInt8(f1DataCRC >> 8); f1Hdr[43] = UInt8(f1DataCRC & 0xFF)
        f1Hdr[44] = UInt8(dataPassInfo.count) // dataPassInfoLen before filename!
        f1Hdr[46] = 0 // Stored
        for (i, b) in dataPassInfo.enumerated() { f1Hdr[48 + i] = b }
        for (i, b) in file1Name.enumerated() { f1Hdr[48 + dataPassInfo.count + i] = b }
        let f1CRC = ClassicMacCRC.ibm(f1Hdr)
        f1Hdr[32] = UInt8(f1CRC >> 8); f1Hdr[33] = UInt8(f1CRC & 0xFF)

        var f1Sec = Data(count: file1SecSize)
        f1Sec[1] = 0x01 // flags2: has resource fork
        for (i, b) in ClassicMacFormats.FourCharCode("APPL").bytes.enumerated() { f1Sec[4 + i] = b }
        for (i, b) in ClassicMacFormats.FourCharCode("MACS").bytes.enumerated() { f1Sec[8 + i] = b }
        f1Sec[15] = 40                        // fdLocation: v = 40, h = 300
        f1Sec[16] = 1; f1Sec[17] = 44
        for (i, b) in UInt32(file1Rsrc.count).bigEndianBytes.enumerated() {
            f1Sec[36 + i] = b; f1Sec[40 + i] = b
        }
        let f1RsrcCRC = ClassicMacCRC.ibm(file1Rsrc)
        f1Sec[44] = UInt8(f1RsrcCRC >> 8); f1Sec[45] = UInt8(f1RsrcCRC & 0xFF)
        f1Sec[46] = UInt8(rsrcPassInfo.count) // rsrcPassInfoLen at secStart+36+10!
        f1Sec[48] = 0                         // rsrcMethod = Stored
        f1Sec[49] = 0x77                      // rsrcPassLen (+13) intentionally non-zero; must NOT be added to offset!
        for (i, b) in rsrcPassInfo.enumerated() { f1Sec[50 + i] = b }
        let f1SecCRC = ClassicMacCRC.ibm(f1Sec)
        f1Sec[2] = UInt8(f1SecCRC >> 8); f1Sec[3] = UInt8(f1SecCRC & 0xFF)

        var f2Hdr = Data(count: file2HdrSize)
        for (i, b) in UInt32(0xA5A5_A5A5).bigEndianBytes.enumerated() { f2Hdr[i] = b }
        f2Hdr[4] = 3 // Unix (version 3 -> 32-byte secondary header)
        f2Hdr[6] = UInt8(file2HdrSize >> 8); f2Hdr[7] = UInt8(file2HdrSize & 0xFF)
        f2Hdr[9] = 0x00
        // Modification date, which Unix versions of StuffIt write in UTC: 2026-07-15 12:00.
        for (i, b) in (UInt32(1_784_116_800) + 2_082_844_800).bigEndianBytes.enumerated() { f2Hdr[14 + i] = b }
        for (i, b) in UInt32(dirOffset).bigEndianBytes.enumerated() { f2Hdr[26 + i] = b }
        f2Hdr[30] = UInt8(file2Name.count >> 8); f2Hdr[31] = UInt8(file2Name.count & 0xFF)
        for (i, b) in UInt32(file2Data.count).bigEndianBytes.enumerated() {
            f2Hdr[34 + i] = b; f2Hdr[38 + i] = b
        }
        let f2DataCRC = ClassicMacCRC.ibm(file2Data)
        f2Hdr[42] = UInt8(f2DataCRC >> 8); f2Hdr[43] = UInt8(f2DataCRC & 0xFF)
        f2Hdr[46] = 0
        for (i, b) in file2Name.enumerated() { f2Hdr[48 + i] = b }
        let f2CRC = ClassicMacCRC.ibm(f2Hdr)
        f2Hdr[32] = UInt8(f2CRC >> 8); f2Hdr[33] = UInt8(f2CRC & 0xFF)
        let f2Sec = Data(count: file2SecSize)

        var archive = makeSit5Banner(firstEntryOffset: dirOffset)
        archive.append(dirHdr)
        archive.append(dirSec)
        archive.append(f1Hdr)
        archive.append(f1Sec)
        archive.append(file1Rsrc)
        archive.append(file1Data)
        archive.append(f2Hdr)
        archive.append(f2Sec)
        archive.append(file2Data)
        for (i, b) in UInt32(archive.count).bigEndianBytes.enumerated() { archive[84 + i] = b }
        let archCRC = ClassicMacCRC.ibm(archive.subdata(in: 0..<dirOffset))
        archive[98] = UInt8(archCRC >> 8); archive[99] = UInt8(archCRC & 0xFF)

        let parsed = try StuffItArchive.parse(archive)
        #expect(parsed.entries.count == 3)
        #expect(parsed.entries[0].isDirectory && parsed.entries[0].pathComponents == ["Apps"])
        #expect(parsed.entries[1].pathComponents == ["Apps", "MacApp"])
        #expect(parsed.entries[2].pathComponents == ["Apps", "unix.txt"])

        let macFile = try parsed.extract(parsed.entries[1])
        #expect(macFile.dataFork == file1Data)
        #expect(macFile.resourceFork == file1Rsrc)
        #expect(macFile.fileType == ClassicMacFormats.FourCharCode("APPL"))
        #expect(macFile.location.v == 40 && macFile.location.h == 300)

        let unixFile = try parsed.extract(parsed.entries[2])
        #expect(unixFile.modificationDate == Date(timeIntervalSince1970: 1_784_116_800))
        #expect(unixFile.dataFork == file2Data)

        // 1b. Verify StuffIt 5 OS version 2 (DOS = 4B secondary header) and version 4 (Win32 = 14B secondary header)
        for (osVer, secLen) in [(UInt8(2), 4), (UInt8(4), 14)] {
            let fname = Data("os\(osVer).bin".utf8)
            let fdata = Data("payload-\(osVer)".utf8)
            let hSize = 48 + fname.count
            var hdr = Data(count: hSize)
            for (i, b) in UInt32(0xA5A5_A5A5).bigEndianBytes.enumerated() { hdr[i] = b }
            hdr[4] = osVer
            hdr[6] = UInt8(hSize >> 8); hdr[7] = UInt8(hSize & 0xFF)
            hdr[30] = UInt8(fname.count >> 8); hdr[31] = UInt8(fname.count & 0xFF)
            for (i, b) in UInt32(fdata.count).bigEndianBytes.enumerated() {
                hdr[34 + i] = b; hdr[38 + i] = b
            }
            let dCRC = ClassicMacCRC.ibm(fdata)
            hdr[42] = UInt8(dCRC >> 8); hdr[43] = UInt8(dCRC & 0xFF)
            hdr[46] = 0
            for (i, b) in fname.enumerated() { hdr[48 + i] = b }
            let hCRC = ClassicMacCRC.ibm(hdr)
            hdr[32] = UInt8(hCRC >> 8); hdr[33] = UInt8(hCRC & 0xFF)

            var a = makeSit5Banner(firstEntryOffset: 100)
            a.append(hdr)
            a.append(Data(count: secLen))
            a.append(fdata)
            for (i, b) in UInt32(a.count).bigEndianBytes.enumerated() { a[84 + i] = b }
            let aCRC = ClassicMacCRC.ibm(a.subdata(in: 0..<100))
            a[98] = UInt8(aCRC >> 8); a[99] = UInt8(aCRC & 0xFF)

            let p = try StuffItArchive.parse(a)
            #expect(p.entries.count == 1)
            let ex = try p.extract(p.entries[0])
            #expect(ex.dataFork == fdata)
        }

        // 2. Corrupting archive header CRC (98..99) must throw checksumMismatch
        var badArchCRC = archive
        badArchCRC[98] ^= 0xFF
        #expect(throws: ClassicMacArchiveError.self) {
            _ = try StuffItArchive.parse(badArchCRC)
        }

        // 3. Corrupting v1 secondary header CRC (+2..+3) must throw checksumMismatch
        var badSecCRC = archive
        badSecCRC[child1Offset + file1HdrSize + 2] ^= 0xFF
        #expect(throws: ClassicMacArchiveError.self) {
            _ = try StuffItArchive.parse(badSecCRC)
        }
    }

    @Test("StuffIt Classic detects bit 4 (0x10) encryption and encrypted folder markers 48/49 (0x30/0x31)")
    func stuffItClassicBit4EncryptionAndEncryptedFolders() throws {
        func makeClassicHdr(rMethod: UInt8, dMethod: UInt8, name: String, dataLen: Int = 0) -> Data {
            var hdr = Data(count: 112)
            hdr[0] = rMethod
            hdr[1] = dMethod
            let nb = Array(name.utf8.prefix(63))
            hdr[2] = UInt8(nb.count)
            for (i, b) in nb.enumerated() { hdr[3 + i] = b }
            for (i, b) in UInt32(dataLen).bigEndianBytes.enumerated() {
                hdr[88 + i] = b; hdr[96 + i] = b
            }
            let crc = ClassicMacCRC.ibm(hdr.subdata(in: 0..<110))
            hdr[110] = UInt8(crc >> 8); hdr[111] = UInt8(crc & 0xFF)
            return hdr
        }

        let payload = Data("secret".utf8)
        var body = Data()
        body.append(makeClassicHdr(rMethod: 48, dMethod: 48, name: "Vault")) // 0x30 encrypted start folder
        body.append(makeClassicHdr(rMethod: 0x10, dMethod: 0x10, name: "Key.txt", dataLen: payload.count)) // bit 4 encrypted stored file
        body.append(payload)
        body.append(makeClassicHdr(rMethod: 49, dMethod: 49, name: "")) // 0x31 encrypted end folder

        var archive = Data()
        archive.append(contentsOf: "SIT!".utf8)
        archive.appendUInt16BE(1)
        archive.appendUInt32BE(UInt32(22 + body.count))
        archive.append(contentsOf: "rLau".utf8)
        archive.append(2)
        archive.append(Data(count: 7))
        archive.append(body)

        let parsed = try StuffItArchive.parse(archive)
        #expect(parsed.entries.count == 2)
        #expect(parsed.entries[0].isDirectory)
        #expect(parsed.entries[0].isEncrypted)
        #expect(parsed.entries[0].pathComponents == ["Vault"])
        #expect(!parsed.entries[1].isDirectory)
        #expect(parsed.entries[1].isEncrypted)
        #expect(parsed.entries[1].pathComponents == ["Vault", "Key.txt"])
        #expect(throws: ClassicMacArchiveError.encryptedArchive("Entry 'Key.txt' is password-protected")) {
            _ = try parsed.extract(parsed.entries[1])
        }
    }

    @Test("Truncated StuffIt Classic archives and unclosed folders fail with truncatedData")
    func stuffItClassicTruncationChecks() {
        let valid = Self.buildClassicArchive([
            ClassicSpec(kind: .startFolder("Outer")),
            ClassicSpec(kind: .file(
                name: "Item",
                type: "TEXT",
                creator: "ttxt",
                flags: 0,
                dataMethod: 0,
                rsrcMethod: 0,
                dataUncomp: Data("hello".utf8),
                dataComp: Data("hello".utf8),
                rsrcUncomp: Data(),
                rsrcComp: Data(),
                encrypted: false
            )),
            ClassicSpec(kind: .endFolder),
        ])

        // 1. Truncated archive (shorter than declaredArchiveLen)
        let truncated = valid.prefix(valid.count - 50)
        #expect(throws: ClassicMacArchiveError.self) {
            _ = try StuffItArchive.parse(Data(truncated))
        }

        // 2. Unclosed folder (startFolder without endFolder)
        let unclosed = Self.buildClassicArchive([
            ClassicSpec(kind: .startFolder("Unclosed")),
        ])
        #expect(throws: ClassicMacArchiveError.self) {
            _ = try StuffItArchive.parse(unclosed)
        }
    }

    @Test("StuffIt Method 15 (Arsenic) randomized block and authentic 0x1003BE6C randomization table round-trip")
    func stuffItArsenicRandomizedBlock() throws {
        // Verify key entries of arsenicRandomTable past index 62 against UnStuffEnginePPC.pef @ 0x1003BE6C
        let table = StuffItDecompressor.arsenicRandomTable
        #expect(table.count == 256)
        #expect(table[0] == 0xEE)
        #expect(table[63] == 0x7A)
        #expect(table[255] == 0x17)
        #expect(table.reduce(0, +) == 32_740)

        // Build a 10 KB payload (> 75 randomization intervals) to exercise indices past 63 in randomized mode
        var payload = Data(capacity: 10_000)
        for i in 0..<10_000 {
            payload.append(UInt8((i &* 31 &+ (i / 17)) & 0xFF))
        }
        let encoded = Self.encodeArsenic(payload, randomized: true)
        let decoded = try StuffItDecompressor.decompressArsenic(encoded, expectedLength: payload.count)
        #expect(decoded == payload)
    }

    @Test("StuffItDecompressor enforces maxOutputBytes and guards Arsenic against 63-zero-selector overflow")
    func stuffItDecompressorBoundsAndArsenicZeroRunOverflow() {
        // Huge declared uncompressed length must be rejected before allocating
        #expect(throws: ClassicMacArchiveError.self) {
            _ = try StuffItDecompressor.decompress(Data([0x00]), method: 2, uncompressedLength: 1024, maxOutputBytes: 64)
        }
        #expect(throws: ClassicMacArchiveError.self) {
            _ = try StuffItDecompressor.decompressLZW14(Data([0x00]), expectedLength: 1024, maxOutputBytes: 64)
        }
        #expect(throws: ClassicMacArchiveError.self) {
            _ = try StuffItDecompressor.decompressHuffman(Data([0x00]), expectedLength: 1024, maxOutputBytes: 64)
        }
        #expect(throws: ClassicMacArchiveError.self) {
            _ = try StuffItDecompressor.decompressMethod13(Data([0x81]), expectedLength: 1024, maxOutputBytes: 64)
        }
        #expect(throws: ClassicMacArchiveError.self) {
            _ = try StuffItDecompressor.decompressArsenic(Data([0x00]), expectedLength: 1024, maxOutputBytes: 64)
        }

        // Craft an Arsenic stream emitting 70 consecutive zero-run selectors (sel == 0)
        // which would overflow signed 64-bit Int if zeroState were doubled unchecked!
        struct Model {
            let first: Int; let last: Int; let inc: Int; let limit: Int
            var freq: [Int]; var total: Int
            init(_ first: Int, _ last: Int, _ inc: Int, _ limit: Int) {
                self.first = first; self.last = last; self.inc = inc; self.limit = limit
                let c = last - first + 1
                self.freq = [Int](repeating: inc, count: c)
                self.total = c * inc
            }
            mutating func update(_ idx: Int) {
                freq[idx] += inc; total += inc
                if total > limit {
                    total = 0
                    for i in 0..<freq.count { freq[i] = (freq[i] + 1) >> 1; total += freq[i] }
                }
            }
        }
        struct Enc {
            static let one: UInt64 = 1 << 25
            static let half: UInt64 = 1 << 24
            var low: UInt64 = 0; var range: UInt64 = one; var bits: [UInt8] = []
            mutating func write(_ sym: Int, _ model: inout Model) {
                let idx = sym - model.first
                var cum: UInt64 = 0
                for i in 0..<idx { cum += UInt64(model.freq[i]) }
                let renorm = range / UInt64(model.total)
                let symFreq = UInt64(model.freq[idx])
                low += renorm * cum
                // Authentic StuffIt Expander 5.5 (UnStuffEnginePPC.pef FUN_1002b9d4) last-symbol remainder rule:
                if cum + symFreq == UInt64(model.total) {
                    range -= renorm * cum
                } else {
                    range = renorm * symFreq
                }
                while range <= Self.half {
                    let outBit = UInt8((low >> 25) & 1)
                    if (low >> 26) != 0 {
                        var back = bits.count - 1
                        while back >= 0 && bits[back] == 1 { bits[back] = 0; back -= 1 }
                        if back >= 0 { bits[back] = 1 }
                        low &= (UInt64(1) << 26) - 1
                    }
                    bits.append(outBit)
                    low = (low << 1) & ((UInt64(1) << 26) - 1)
                    range <<= 1
                }
                model.update(idx)
            }
            mutating func writeBits(_ v: UInt32, _ n: Int, _ m: inout Model) {
                for i in 0..<n { write(Int((v >> i) & 1), &m) }
            }
            mutating func finish() -> Data {
                for shift in stride(from: 25, through: 0, by: -1) { bits.append(UInt8((low >> shift) & 1)) }
                var out = Data(); var cur: UInt8 = 0; var cnt = 0
                for b in bits {
                    cur = (cur << 1) | b; cnt += 1
                    if cnt == 8 { out.append(cur); cur = 0; cnt = 0 }
                }
                if cnt > 0 { out.append(cur << (8 - cnt)) }
                return out
            }
        }
        var enc = Enc()
        var initM = Model(0, 1, 1, 256)
        var selM = Model(0, 10, 8, 1024)
        enc.writeBits(0x41, 8, &initM) // 'A'
        enc.writeBits(0x73, 8, &initM) // 's'
        enc.writeBits(0, 4, &initM)    // blockBits = 9 (maxBlockSize = 512)
        enc.write(0, &initM)           // endOfBlocks = false
        enc.write(0, &initM)           // randomized = false
        enc.writeBits(0, 9, &initM)    // primaryIndex = 0
        for _ in 0..<70 {
            enc.write(0, &selM)        // 70 consecutive zero-run selectors!
        }
        let crafted = enc.finish()

        #expect(throws: ClassicMacArchiveError.self) {
            _ = try StuffItDecompressor.decompressArsenic(crafted, expectedLength: 16)
        }
    }

    // MARK: - Hostile Input

    @Test("Arsenic stream cut short reports truncation instead of decoding zeros")
    func arsenicTruncatedStream() throws {
        let plain = Data((0..<4000).map { UInt8(truncatingIfNeeded: $0 &* $0 &* 31 &+ $0 >> 3) })
        let encoded = Self.encodeArsenic(plain)
        #expect(try StuffItDecompressor.decompressArsenic(encoded, expectedLength: plain.count) == plain)
        do {
            _ = try StuffItDecompressor.decompressArsenic(encoded.prefix(encoded.count / 2), expectedLength: plain.count)
            Issue.record("Expected a truncation error")
        } catch ClassicMacArchiveError.truncatedData {
            // Expected
        }
    }

    @Test("Arsenic block larger than the declared output is rejected while it is read")
    func arsenicBlockLargerThanOutput() throws {
        let plain = Data((0..<1000).map { UInt8(truncatingIfNeeded: $0) })
        do {
            _ = try StuffItDecompressor.decompressArsenic(Self.encodeArsenic(plain), expectedLength: 100)
            Issue.record("Expected a corruption error")
        } catch ClassicMacArchiveError.corruptedStructure {
            // Expected: refused before the block transform, not by the CRC check at the end.
        }
    }

    @Test("Arsenic accepts the largest RLE4 expansion of a block (runs of exactly four)")
    func arsenicRunsOfFour() throws {
        let plain = Data((0..<250).flatMap { [UInt8](repeating: UInt8($0), count: 4) })
        #expect(try StuffItDecompressor.decompressArsenic(Self.encodeArsenic(plain), expectedLength: plain.count) == plain)
    }

    @Test("Entries inside 64 folders are accepted and deeper ones refused")
    func folderNestingLimit() throws {
        func archive(depth: Int) -> Data {
            Self.buildClassicArchive(
                (0..<depth).map { ClassicSpec(kind: .startFolder("F\($0)")) }
                    + (0..<depth).map { _ in ClassicSpec(kind: .endFolder) }
            )
        }
        let deepest = try StuffItArchive.parse(archive(depth: 64 + 1)).entries.last
        #expect(deepest?.pathComponents.count == 65)
        do {
            _ = try StuffItArchive.parse(archive(depth: 64 + 2))
            Issue.record("Expected archiveLimitExceeded")
        } catch ClassicMacArchiveError.archiveLimitExceeded {
            // Expected
        }
    }

    @Test("Entry limit applies while headers are parsed")
    func entryLimitWhileParsing() throws {
        let data = Self.buildClassicArchive(
            (0..<6).flatMap { [ClassicSpec(kind: .startFolder("F\($0)")), ClassicSpec(kind: .endFolder)] }
        )
        #expect(try StuffItArchive.parse(data, maxEntries: 6).entries.count == 6)
        do {
            _ = try StuffItArchive.parse(data, maxEntries: 5)
            Issue.record("Expected archiveLimitExceeded")
        } catch ClassicMacArchiveError.archiveLimitExceeded {
            // Expected
        }
    }
}
