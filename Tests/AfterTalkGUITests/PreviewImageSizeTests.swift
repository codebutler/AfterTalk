// PreviewImageSizeTests.swift
// AfterTalkGUITests

import Foundation
import Testing
@testable import AfterTalkGUI

@Suite("Sizes of pictures in previews")
struct PreviewImageSizeTests {
    @Test("A picture that is too long for a texture is made smaller and keeps its shape and colors")
    func fitsTexture() {
        let width = 8192, height = 4
        var rgba: [UInt8] = []
        for _ in 0..<height {
            for x in 0..<width { rgba += x < width / 2 ? [255, 0, 0, 255] : [0, 0, 200, 255] }
        }
        let result = PreviewImageSize.fitTexture(rgba, width: width, height: height)
        #expect(result.width == 4096)
        #expect(result.height == 2)
        #expect(result.rgba.count == 4096 * 2 * 4)
        #expect(Array(result.rgba.prefix(4)) == [255, 0, 0, 255])
        #expect(Array(result.rgba.suffix(4)) == [0, 0, 200, 255])
    }

    @Test("A picture that fits is not touched")
    func smallPicture() {
        let result = PreviewImageSize.fitTexture([1, 2, 3, 4], width: 1, height: 1)
        #expect(result.rgba == [1, 2, 3, 4])
    }

    @Test("Only pictures up to the limit are decoded")
    func limit() {
        #expect(PreviewImageSize.canDecode(width: 8192, height: 8192))
        #expect(!PreviewImageSize.canDecode(width: 8192, height: 8193))
        #expect(!PreviewImageSize.canDecode(width: 0, height: 10))
        #expect(!PreviewImageSize.canDecode(width: .max, height: .max))

        // A header for 60000 x 60000 pixels, without pixels.
        let header: [UInt8] = [
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52,
            0, 0, 0xEA, 0x60, 0, 0, 0xEA, 0x60, 8, 6, 0, 0, 0,
        ]
        #expect(PlatformBridge.decodePNG(Data(header)) == nil)
    }
}
