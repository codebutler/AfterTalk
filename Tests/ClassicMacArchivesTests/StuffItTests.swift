// StuffItTests.swift
// ClassicMacArchivesTests

import Foundation
import Testing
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
    private static func encodeArsenic(_ input: Data) -> Data {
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
                low += renorm * cum
                range = renorm * UInt64(model.freq[idx])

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
        let blockBits = 12 // 4096-byte block
        enc.writeBitString(UInt32(blockBits - 9), bitCount: 4, model: &initialModel)
        enc.writeSymbol(0, model: &initialModel) // endOfBlocks = false
        enc.writeSymbol(0, model: &initialModel) // randomized = false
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

                let tb = Utilities.FourCharCode(type).bytes
                let cb = Utilities.FourCharCode(creator).bytes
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
        #expect(readme.fileType == Utilities.FourCharCode("TEXT"))
        #expect(readme.creator == Utilities.FourCharCode("ttxt"))
        #expect(readme.dataFork == plainData)
        #expect(readme.resourceFork == plainRsrc)

        let rleFile = try archive.extract(archive.entries[2])
        #expect(rleFile.dataFork == rleRaw)
        #expect(rleFile.resourceFork == rleRaw)

        let lzwApp = try archive.extract(archive.entries[3])
        #expect(lzwApp.fileType == Utilities.FourCharCode("APPL"))
        #expect(lzwApp.creator == Utilities.FourCharCode("AFTK"))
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

        // Secondary header (32 bytes base for v1 + 14 bytes rsrc metadata)
        var sec = Data(count: 32 + 14)
        sec[1] = 0x01 // flags2: has resource fork
        let tb = Utilities.FourCharCode("APPL").bytes
        let cb = Utilities.FourCharCode("SIT!").bytes
        for i in 0..<4 { sec[4 + i] = tb[i]; sec[8 + i] = cb[i] }
        sec[12] = 0x20 // hasBundle
        let rULen = UInt32(rsrcPayload.count).bigEndianBytes
        for i in 0..<4 {
            sec[32 + i] = rULen[i]
            sec[36 + i] = rULen[i]
        }
        let rCRC = ClassicMacCRC.ibm(rsrcPayload)
        sec[40] = UInt8(rCRC >> 8); sec[41] = UInt8(rCRC & 0xFF)
        sec[44] = 0 // Stored resource fork

        archive.append(entryHdr)
        archive.append(sec)
        archive.append(rsrcPayload)
        archive.append(arsenicData)

        let totalBytes = UInt32(archive.count).bigEndianBytes
        for i in 0..<4 { archive[84 + i] = totalBytes[i] }

        let parsed = try StuffItArchive.parse(archive)
        #expect(parsed.version == .stuffIt5)
        #expect(parsed.entries.count == 1)
        let extracted = try parsed.extract(parsed.entries[0])
        #expect(extracted.filename == "ArsenicApp")
        #expect(extracted.fileType == Utilities.FourCharCode("APPL"))
        #expect(extracted.creator == Utilities.FourCharCode("SIT!"))
        #expect(extracted.dataFork == payload)
        #expect(extracted.resourceFork == rsrcPayload)
    }

    @Test("StuffIt Method 13 (LZSS + Huffman static preset) decompresses literals and back-references")
    func stuffItMethod13Decompression() throws {
        // Build a Method 13 preset-1 stream (meta = 0x81: single table, preset 1)
        // Compute exact canonical codes matching method13StaticLengths(preset: 1)
        var first = [Int](repeating: 9, count: 326)
        for i in 0..<186 { first[i] = 8 }
        first[256] = 10
        for i in 257..<318 { first[i] = 9 }
        for i in 318..<326 { first[i] = 10 }

        var offsetLens = [Int](repeating: 6, count: 51)
        for i in 0..<13 { offsetLens[i] = 5 }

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
                // Bit-reverse for LSB-first stream
                var rev: UInt32 = 0
                for b in 0..<len {
                    if ((c >> (len - 1 - b)) & 1) != 0 {
                        rev |= 1 << b
                    }
                }
                return (rev, len)
            }
        }

        let litCodes = buildCanonicalCodes(first)
        let offCodes = buildCanonicalCodes(offsetLens)

        // Encode "ABCD" literals, then back-reference (length=8, distance=4) -> "ABCDABCDABCD", then EOF (256)
        var writer = BitWriterLSB()
        for ch in Array("ABCD".utf8) {
            let c = litCodes[Int(ch)]
            writer.writeBits(c.code, count: c.len)
        }
        // Length 8 -> symbol 254 + 8 = 262
        let lenSym = litCodes[262]
        writer.writeBits(lenSym.code, count: lenSym.len)
        // Distance 4 -> offset symbol 3 (0 extra bits)
        let offSym = offCodes[3]
        writer.writeBits(offSym.code, count: offSym.len)
        // EOF -> symbol 256
        let eofSym = litCodes[256]
        writer.writeBits(eofSym.code, count: eofSym.len)

        var stream = Data([0x81])
        stream.append(writer.flush())

        let result = try StuffItDecompressor.decompress(stream, method: 13, uncompressedLength: 12)
        #expect(result == Data("ABCDABCDABCD".utf8))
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

        var sec = Data(count: 32 + 14)
        sec[1] = 0x01 // has resource fork
        for (i, b) in UInt32(rsrcPayload.count).bigEndianBytes.enumerated() {
            sec[32 + i] = b; sec[36 + i] = b
        }
        // Deliberately corrupt resource fork CRC-16-IBM while using Method 0 (stored)
        let badRsrcCRC = ClassicMacCRC.ibm(rsrcPayload) ^ 0xFFFF
        sec[40] = UInt8(badRsrcCRC >> 8); sec[41] = UInt8(badRsrcCRC & 0xFF)
        sec[44] = 0 // Resource fork = Method 0 (Stored)

        archive.append(entryHdr)
        archive.append(sec)
        archive.append(rsrcPayload)
        archive.append(arsenicData)
        for (i, b) in UInt32(archive.count).bigEndianBytes.enumerated() { archive[84 + i] = b }

        let parsed = try StuffItArchive.parse(archive)
        #expect(throws: ClassicMacArchiveError.self) {
            _ = try parsed.extract(parsed.entries[0])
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
                low += renorm * cum
                range = renorm * UInt64(model.freq[idx])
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
}
