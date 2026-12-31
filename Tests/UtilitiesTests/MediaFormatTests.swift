// Sounds, pictures, recordings and icons, compared with other programs or with small expected results.

import Foundation
import Testing
@testable import Utilities

@Suite("Sound, picture and icon formats")
struct MediaFormatTests {
    private static func be16(_ v: Int) -> [UInt8] { [UInt8((v >> 8) & 255), UInt8(v & 255)] }
    private static func be32(_ v: Int) -> [UInt8] { be16(v >> 16) + be16(v & 0xFFFF) }

    /// A resource fork in which every type has `references` resources that share the same data.
    private static func fork(_ types: [(name: String, data: [UInt8], references: Int)]) -> Data {
        var data: [UInt8] = [], offsets: [Int] = []
        for type in types {
            offsets.append(data.count)
            data += be32(type.data.count) + type.data
        }
        var list = be16(types.count - 1), references: [UInt8] = []
        for (type, offset) in zip(types, offsets) {
            list += Array(type.name.utf8) + be16(type.references - 1) + be16(2 + types.count * 8 + references.count)
            for n in 0..<type.references {
                references += be16(128 + n) + [255, 255, 0] + be32(offset).suffix(3) + [0, 0, 0, 0]
            }
        }
        let map = [UInt8](repeating: 0, count: 24) + be16(28) + be16(28 + list.count + references.count) + list + references
        return Data(be32(16) + be32(16 + data.count) + be32(data.count) + be32(map.count) + data + map)
    }

    /// `snd ` resource with one `bufferCmd` and a compressed sound header (*Inside Macintosh: Sound*, Ch. 2).
    private static func compressedSound(_ data: [UInt8], format: String, compressionID: Int, frames: Int) -> Data {
        var sound = be16(1) + be16(1) + be16(5) + be32(0xA0) + be16(1) + be16(0x8051) + be16(0) + be32(20)
        sound += be32(0) + be32(1) + be32(22254 << 16) + be32(0) + be32(0) + [0xFE, 60]
        sound += be32(frames) + [UInt8](repeating: 0, count: 10) + be32(0) + Array(format.utf8) + be32(0) + be32(0) + be32(0)
        return Data(sound + be16(compressionID) + be16(6) + be16(0) + be16(8) + data)
    }

    @Test("MACE sounds decode as in FFmpeg", arguments: [
        ("MAC3", 3, 2, "a631fe8eec589aa892255388facd850a"),
        ("MAC6", 4, 1, "186ae559119c37e80a89b3798ad96a48"),
    ])
    func mace(format: String, compressionID: Int, bytesPerFrame: Int, md5: String) throws {
        // 4,096 pseudorandom bytes. The checksums are of what FFmpeg 6.1 makes of the same bytes in an AIFF-C file.
        var state: UInt32 = 1
        let data = (0..<4_096).map { _ -> UInt8 in
            state = (state &* 1_103_515_245 &+ 12_345) & 0x7FFF_FFFF
            return UInt8(truncatingIfNeeded: state >> 16)
        }
        let sound = try #require(MacSoundDecoder.decode(
            Self.compressedSound(data, format: format, compressionID: compressionID, frames: data.count / bytesPerFrame)
        ))
        #expect(sound.pcm16.count == data.count / bytesPerFrame * 6)
        // FFmpeg repeats the upper 8 bits of each sample in the lower ones.
        let bytes = sound.pcm16.flatMap { [UInt8(truncatingIfNeeded: $0 >> 8), UInt8(truncatingIfNeeded: $0 >> 8)] }
        #expect(MD5Hash.hash(bytes).map { String(format: "%02x", $0) }.joined() == md5)
    }

    @Test("Sounds that share their data don't fill the memory")
    func sharedSounds() {
        let pcm = [UInt8](repeating: 0x90, count: 200_000)
        var sound = Self.be16(1) + Self.be16(1) + Self.be16(5) + Self.be32(0xA0) + Self.be16(1) + Self.be16(0x8051) + Self.be16(0) + Self.be32(20)
        sound += Self.be32(0) + Self.be32(pcm.count) + Self.be32(22254 << 16) + Self.be32(0) + Self.be32(0) + [0, 60] + pcm
        let fork = Self.fork([("snd ", sound, 300)])
        #expect(MacSoundDecoder.decodeAll(inResourceFork: fork, maxTotalSamples: 1_000_000).count == 5)
        #expect(MacSoundDecoder.decodeAll(inResourceFork: fork).map(\.id) == (128..<272).map { Int16($0) })
    }

    @Test("Bundles that share their data are not read again and again", .timeLimit(.minutes(1)))
    func sharedBundles() {
        let count = 65_536
        var bundle = Array("TEST".utf8) + Self.be16(0) + Self.be16(0) + Array("ICN#".utf8) + Self.be16(count - 2)
        for i in 0..<(count - 1) { bundle += Self.be16(i) + Self.be16(i) }
        let fork = Self.fork([("BNDL", bundle, 500), ("ICN#", [UInt8](repeating: 0xFF, count: 256), 1)])
        #expect(MacIconParser.extractIconWithMetadata(from: fork, preferSmall: false) != nil)
    }

    // MARK: Pictures

    /// Draws `operations` in a 32 x 32 picture. One character per pixel, "#" for black.
    private func picture(_ operations: [UInt8]) throws -> [String] {
        let frame = Self.be16(0) + Self.be16(0) + Self.be16(32) + Self.be16(32)
        var data = Self.be16(0) + frame + [0x11, 0x01, 0x01] + Self.be16(10) + frame + operations + [0xFF]
        data.replaceSubrange(0..<2, with: Self.be16(data.count))
        let decoded = try #require(MacPICTDecoder.decode(Data(data), hasFileHeader: false))
        return (0..<decoded.height).map { y in
            String((0..<decoded.width).map { decoded.rgba[(y * decoded.width + $0) * 4] < 128 ? "#" : "." })
        }
    }

    private static let grayPen: [UInt8] = [0x09, 0xAA, 0x55, 0xAA, 0x55, 0xAA, 0x55, 0xAA, 0x55]

    @Test("Shapes use the pen pattern", arguments: ["rect", "oval", "polygon", "region"])
    func patterns(shape: String) throws {
        let frame = Self.be16(0) + Self.be16(0) + Self.be16(32) + Self.be16(32)
        let corners = [0, 0, 0, 32, 32, 32, 32, 0].flatMap(Self.be16)
        let operation: [UInt8] = switch shape {
        case "rect": [0x31] + frame
        case "oval": [0x51] + frame
        case "polygon": [0x71] + Self.be16(10 + 16) + frame + corners
        default: [0x81] + Self.be16(10) + frame
        }
        let rows = try picture(Self.grayPen + operation)
        #expect(rows[16].dropFirst(12).prefix(8) == "#.#.#.#." || rows[16].dropFirst(12).prefix(8) == ".#.#.#.#")
        #expect(rows[16].dropFirst(12).prefix(8) != rows[17].dropFirst(12).prefix(8))
    }

    /// A region whose rows from `top` to `bottom` have the runs between the given pairs of x coordinates.
    private static func region(top: Int, bottom: Int, right: Int, _ changes: [(row: Int, edges: [Int])]) -> [UInt8] {
        let body = [top, 0, bottom, right].flatMap(be16)
            + changes.flatMap { ([$0.row] + $0.edges + [0x7FFF]).flatMap(be16) } + be16(0x7FFF)
        return be16(body.count + 2) + body
    }

    @Test("The outline of a region also follows its holes")
    func regionOutline() throws {
        // A square of 32 with a hole of 16 in the middle, and FrameRgn with a pen of one pixel
        let ring = Self.region(top: 0, bottom: 32, right: 32, [(0, [0, 32]), (8, [8, 24]), (24, [8, 24]), (32, [0, 32])])
        let rows = try picture([0x80] + ring)
        #expect(rows[0] == String(repeating: "#", count: 32))
        #expect(rows[4] == "#" + String(repeating: ".", count: 30) + "#")
        #expect(rows[7] == "#......" + String(repeating: ".", count: 1) + String(repeating: "#", count: 16) + ".......#")
        #expect(rows[16] == "#......#" + String(repeating: ".", count: 16) + "#......#")
    }

    @Test("The outline of a region with thousands of runs per row is drawn quickly")
    func manyRuns() throws {
        // Runs of 3 pixels, 4 apart: 8,000 on each row
        let edges = (0..<8000).flatMap { [$0 * 4, $0 * 4 + 3] }
        let start = ContinuousClock.now
        let rows = try picture([0x80] + Self.region(top: 0, bottom: 32, right: 32000, [(0, edges), (32, edges)]))
        #expect(rows[16] == String(repeating: "#.#.", count: 8))
        // Comparing every run with every other takes minutes.
        #expect(ContinuousClock.now - start < .seconds(10))
    }

    @Test("An arc is a wedge, clockwise from the top")
    func arc() throws {
        let frame = Self.be16(0) + Self.be16(0) + Self.be16(32) + Self.be16(32)
        let rows = try picture([0x61] + frame + Self.be16(0) + Self.be16(90))
        #expect(rows[8] == String(repeating: ".", count: 16) + rows[8].dropFirst(16))
        #expect(rows[8].dropFirst(17).prefix(10) == "##########")
        #expect(rows[20] == String(repeating: ".", count: 32))
    }

    // MARK: Recordings

    @Test("A recording keeps the last picture before the screen stood still")
    func throttledFrame() async throws {
        func recording(_ frames: [(value: UInt8, time: Double)]) async throws -> Int {
            let session = RemoteGIFRecordingSession()
            for frame in frames {
                session.submitFrame(rgba: Data(repeating: frame.value, count: 64), width: 4, height: 4, timestamp: frame.time)
            }
            let gif = [UInt8](try #require(await session.finish(endTimestamp: 10)))
            return zip(gif, gif.dropFirst()).count { $0 == (0x21, 0xF9) }
        }
        #expect(try await recording([(0, 0), (0x66, 1), (0xFF, 1.01)]) == 3)
        #expect(try await recording([(0, 0), (0x66, 1), (0xFF, 1.01), (0, 5)]) == 4)
        #expect(try await recording([(0, 0), (0x66, 1)]) == 2)
    }

    // MARK: Text

    @Test("Shift-JIS has the extra characters of Japanese Macs")
    func shiftJIS() {
        #expect(ShiftJISCodec.encode("A\u{2014}B").map { [UInt8]($0) } == [0x41, 0x81, 0x5C, 0x42])
        #expect(ShiftJISCodec.encode("\u{A9}\u{2122}\u{2026}").map { [UInt8]($0) }?.count == 3)
        #expect(MacScriptEncoding.shiftJIS.decodeLossy([0x41, 0x81, 0x5C, 0xFD, 0xFE]) == "A\u{2014}\u{A9}\u{2122}")
        #expect(MacScriptEncoding.shiftJIS.decodeLossy([0x80]) == "\\")
    }
}
