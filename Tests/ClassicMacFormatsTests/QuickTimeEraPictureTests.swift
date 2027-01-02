import Foundation
import Testing
@testable import ClassicMacFormats
@testable import Utilities

@Suite("Pictures and stacks as HyperCard, QuickTime and QuickDraw write them")
struct QuickTimeEraPictureTests {
    private static func words(_ values: [Int]) -> [UInt8] {
        values.flatMap { [UInt8(truncatingIfNeeded: $0 >> 8), UInt8(truncatingIfNeeded: $0)] }
    }

    /// A version 2 picture (*Inside Macintosh: Imaging With QuickDraw*, App. A, "Version 2 Picture Format").
    private static func picture(frame: [Int], header: [UInt8]? = nil, _ opcodes: [UInt8]) -> Data {
        let header = header ?? words([-1, -1]) + [UInt8](repeating: 0, count: 20)
        return Data(words([0]) + words(frame) + words([0x0011, 0x02FF, 0x0C00]) + header + opcodes + words([0x00FF]))
    }

    private static func red(_ picture: DecodedPICT, _ x: Int, _ y: Int) -> UInt8 {
        picture.rgba[(y * picture.width + x) * 4]
    }

    @Test("A 144 dpi picture is drawn in the coordinates of its source rectangle")
    func highResolution() throws {
        let header = Self.words([-2, 0, 144, 0, 144, 0, 0, 0, 200, 200, 0, 0])
        let data = Self.picture(frame: [0, 0, 100, 100], header: header, Self.words([0x0031, 100, 100, 200, 200]))
        let picture = try #require(MacPICTDecoder.decode(data))
        let (w, h) = (picture.width, picture.height)
        #expect(Self.red(picture, w * 3 / 4, h * 3 / 4) == 0)
        #expect(Self.red(picture, w / 4, h / 4) == 255)
    }

    @Test("Inverting stays inside the clipping region")
    func clippedInversion() throws {
        let data = Self.picture(
            frame: [0, 0, 100, 100], Self.words([0x0001, 10, 0, 0, 50, 50]) + Self.words([0x0033, 0, 0, 100, 100])
        )
        let picture = try #require(MacPICTDecoder.decode(data))
        #expect(Self.red(picture, 20, 20) == 0)
        #expect(Self.red(picture, 80, 80) == 255)
    }

    @Test("A line is drawn with the pen pattern")
    func patternedLine() throws {
        let line = Self.words([0x0020, 10, 10, 10, 90])
        let white = try #require(MacPICTDecoder.decode(Self.picture(frame: [0, 0, 100, 100], Self.words([0x0009, 0, 0, 0, 0]) + line)))
        #expect(Self.red(white, 50, 10) == 255)
        let black = try #require(MacPICTDecoder.decode(Self.picture(frame: [0, 0, 100, 100], line)))
        #expect(Self.red(black, 50, 10) == 0)
    }

    @Test("A JPEG inside a picture is handed on, and never becomes a white picture")
    func jpeg() throws {
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0] + [UInt8](repeating: 0x11, count: 200) + [0xFF, 0xD9])
        func quickTime(_ image: Data) -> Data {
            let payload = [UInt8](repeating: 0, count: 154) + image
            return Self.picture(frame: [0, 0, 32, 32], Self.words([0x8200, 0, payload.count]) + payload)
        }
        #expect(MacClipboardCodec.classicPICTToHostPNG(quickTime(jpeg)) == nil)
        let content = MacClipboardCodec.content(fromScrapFlavors: [MacScrapFlavor(type: MacScrapFlavor.typePICT, data: quickTime(jpeg))])
        #expect(content.pngImage == nil)
        #expect(content.jpegImage?.starts(with: jpeg.prefix(4)) == true)
        #expect(content.imageFile?.mimeType == "image/jpeg")
        #expect(!content.isEmpty)
    }

    @Test("The size of a JPEG comes from its frame header")
    func jpegSize() throws {
        let app0: [UInt8] = [0xFF, 0xE0, 0, 4, 0xFF, 0xC0]
        let frame: [UInt8] = [0xFF, 0xFF, 0xC2, 0, 11, 8, 0x01, 0xE0, 0x02, 0x80, 1, 1, 0x11, 0]
        let size = try #require(JPEGFrame.size(of: Data([0xFF, 0xD8] + app0 + frame)))
        #expect(size.width == 640 && size.height == 480)
        #expect(JPEGFrame.size(of: Data([0xFF, 0xD8] + app0 + [0xFF, 0xDA, 0, 2] + frame)) == nil)
        #expect(JPEGFrame.size(of: Data([0xFF, 0xD8, 0xFF, 0xC0, 0, 11, 8])) == nil)
    }

    @Test("The orientation of a photo is read from its first bytes, in both byte orders")
    func jpegOrientation() {
        func photo(_ tiff: [UInt8]) -> Data {
            let exif = Array("Exif\0\0".utf8) + tiff
            let other: [UInt8] = [0xFF, 0xE1, 0, 6, 0x68, 0x74, 0x74, 0x70]
            return Data([0xFF, 0xD8] + other + [0xFF, 0xE1, 0, UInt8(exif.count + 2)] + exif)
        }
        // Two entries: the maker (271) and the orientation (274)
        let big: [UInt8] = [0x4D, 0x4D, 0, 42, 0, 0, 0, 8, 0, 2, 1, 15, 0, 2, 0, 0, 0, 1, 0x41, 0, 0, 0, 1, 18, 0, 3, 0, 0, 0, 1, 0, 6, 0, 0]
        let little: [UInt8] = [0x49, 0x49, 42, 0, 8, 0, 0, 0, 1, 0, 18, 1, 3, 0, 1, 0, 0, 0, 8, 0, 0, 0]
        #expect(JPEGFrame.orientation(of: photo(big)) == 6)
        #expect(JPEGFrame.orientation(of: photo(little)) == 8)
        #expect(JPEGFrame.orientation(of: Data([0]) + photo(big)) == 1)
        #expect(JPEGFrame.orientation(of: (Data([0]) + photo(big)).dropFirst()) == 6)
        // Cut off before it is clear
        for end in 2..<photo(big).count { #expect(JPEGFrame.orientation(of: photo(big).prefix(end)) == nil) }
        // Pointing outside of the file, or without an orientation
        #expect(JPEGFrame.orientation(of: photo([0x4D, 0x4D, 0, 42, 0xFF, 0xFF, 0xFF, 0xFF])) == 1)
        #expect(JPEGFrame.orientation(of: Data([0xFF, 0xD8, 0xFF, 0xDA, 0, 2])) == 1)
    }

    /// The `STAK` block of a 640 x 480 stack by HyperCard 2.x has the height at +440 and the width at +442,
    /// after the IDs of the font and style tables (+432 and +436). Checked with 23 real stacks.
    @Test("The size of a card comes from the right place in the stack")
    func stackSize() throws {
        var data = HyperCardStackDecoder.buildStack(backgrounds: [.init(id: 2)], cards: [.init(id: 3, backgroundID: 2)])
        for (index, byte) in Self.words([0, 2700, 0, 2800, 480, 640]).enumerated() { data[432 + index] = byte }
        let stack = try #require(HyperCardStackDecoder.decode(data))
        #expect(stack.cardWidth == 640)
        #expect(stack.cardHeight == 480)
    }
}
