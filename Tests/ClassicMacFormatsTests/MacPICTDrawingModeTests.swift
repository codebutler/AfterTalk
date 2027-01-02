import Foundation
import Testing
@testable import ClassicMacFormats
@testable import Utilities

/// How copied pixels, clip regions and images inside a picture are drawn.
@Suite("PICT: transfer modes, regions and images")
struct MacPICTDrawingModeTests {
    private static func words(_ values: [Int]) -> [UInt8] {
        values.flatMap { [UInt8(($0 >> 8) & 0xFF), UInt8($0 & 0xFF)] }
    }

    /// A version 2 picture, 8 by 2 pixels.
    private static func picture(_ opcodes: [[UInt8]]) -> Data {
        var bytes = words([0, 0, 0, 2, 8, 0x0011, 0x02FF, 0x0C00, 0xFFFF, 0xFFFF]) + words([0, 0, 0, 0, 8, 0, 2, 0, 0, 0])
        for opcode in opcodes {
            bytes += opcode
            if !bytes.count.isMultiple(of: 2) { bytes.append(0) }
        }
        return Data(bytes + words([0x00FF]))
    }

    /// `BitsRect` or `BitsRgn` with one byte for each of the two rows.
    private static func bits(_ rows: [UInt8], mode: Int, region: [UInt8] = []) -> [UInt8] {
        words([region.isEmpty ? 0x0090 : 0x0091, 2, 0, 0, 2, 8, 0, 0, 2, 8, 0, 0, 2, 8, mode]) + region + rows.flatMap { [$0, 0] }
    }

    /// The left half of the first row and the right half of the second.
    private static let region: [UInt8] = {
        let lines = [0, 0, 2, 8, 0, 0, 4, 32767, 1, 0, 4, 4, 8, 32767, 2, 4, 8, 32767, 32767]
        return words([lines.count * 2 + 2] + lines)
    }()

    private func rows(_ data: Data) throws -> [String] {
        let picture = try #require(MacPICTDecoder.decode(data))
        return (0..<picture.height).map { y in
            String((0..<picture.width).map { picture.rgba[(y * picture.width + $0) * 4] < 128 ? "#" : "." })
        }
    }

    @Test("Copied pixels follow their transfer mode")
    func transferModes() throws {
        let image: [UInt8] = [0b0001_1000, 0b0001_1000], mask: [UInt8] = [0b0111_1110, 0b0111_1110]
        // srcBic clears the place of an icon, srcOr draws it.
        #expect(try rows(Self.picture([Self.bits(mask, mode: 3), Self.bits(image, mode: 1)]))[0] == "...##...")
        #expect(try rows(Self.picture([Self.bits(mask, mode: 0), Self.bits(image, mode: 3)]))[0] == ".##..##.")
        #expect(try rows(Self.picture([Self.bits(image, mode: 4)]))[0] == "###..###")
        #expect(try rows(Self.picture([Self.bits(image, mode: 2), Self.bits(image, mode: 2)]))[0] == "........")
    }

    @Test("A mask region and a clip region can have any shape")
    func regions() throws {
        #expect(try rows(Self.picture([Self.bits([0xFF, 0xFF], mode: 0, region: Self.region)])) == ["####....", "....####"])
        #expect(try rows(Self.picture([Self.words([1]) + Self.region, Self.bits([0xFF, 0xFF], mode: 0)])) == ["####....", "....####"])
    }

    /// `CompressedQuickTime` with the image moved to the right by `left` pixels.
    private static func quickTime(_ file: Data, left: Int, width: Int, height: Int) -> [UInt8] {
        let matrix = [1, 0, 0, 0, 1, 0, left, 0, 1].flatMap { words([$0, 0]) }
        let header = words([0]) + matrix + words([0, 0, 0, 0, 0, 0, 0, 0, 0, height, width, 0, 0, 0, 0])
        let payload = header + [UInt8](repeating: 0, count: 86) + file
        return words([0x8200, 0, payload.count]) + payload
    }

    @Test("A PNG image is drawn in its place beside the rest of the picture")
    func embeddedPNG() throws {
        let red = Data((0..<8).flatMap { _ in [200, 0, 0, 255] as [UInt8] })
        let png = try #require(MacIconParser.encodePNG(rgba: red, width: 4, height: 2))
        let data = Self.picture([Self.bits([0xF0, 0xF0], mode: 0), Self.quickTime(png, left: 4, width: 4, height: 2)])

        let decoded = try #require(MacPICTDecoder.decode(data))
        #expect(decoded.embeddedImages == [png])
        #expect(decoded.embeddedImageData == nil)

        let host = try #require(MacClipboardCodec.classicPICTToHostPNG(data))
        let image = try MacPNGDecoder.decode(host.png)
        #expect((0..<8).map { image.rgba[$0 * 4] } == [0, 0, 0, 0, 200, 200, 200, 200])
    }

    @Test("One image stands for the whole picture only if it fills it", arguments: [(0, 8, true), (4, 4, false), (0, 4, false)])
    func wholePicture(left: Int, width: Int, isWhole: Bool) throws {
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0, 0, 0, 0, 0xFF, 0xD9])
        let decoded = try #require(MacPICTDecoder.decode(
            Self.picture([Self.quickTime(jpeg, left: left, width: width, height: 2)])
        ))
        #expect((decoded.embeddedImageData == jpeg) == isWhole)
    }

    @Test("Every JPEG image is kept when a picture has several")
    func severalJPEGs() throws {
        func jpeg(_ fill: UInt8) -> Data { Data([0xFF, 0xD8, 0xFF, 0xE0] + [UInt8](repeating: fill, count: 8) + [0xFF, 0xD9]) }
        let bands = Self.picture([Self.quickTime(jpeg(1), left: 0, width: 4, height: 2), Self.quickTime(jpeg(2), left: 4, width: 4, height: 2)])
        let decoded = try #require(MacPICTDecoder.decode(bands))
        #expect(decoded.embeddedImages == [jpeg(1), jpeg(2)])
        #expect(decoded.embeddedImageData == nil)
    }
}
