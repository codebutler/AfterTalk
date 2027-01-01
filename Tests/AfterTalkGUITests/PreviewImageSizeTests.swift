// PreviewImageSizeTests.swift
// AfterTalkGUITests

import Foundation
import Testing
@testable import AfterTalkGUI
#if os(macOS)
import CoreGraphics
import ImageIO
#endif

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

    #if os(macOS)
    @Test("A photo taken with the phone held upright is shown upright")
    func uprightPhoto() throws {
        // As the sensor saw it: red at the left, blue at the right. With orientation 6, left is the top.
        let context = try #require(CGContext(
            data: nil, width: 80, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 40, y: 0, width: 40, height: 40))
        let jpeg = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(jpeg, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), [kCGImagePropertyOrientation: 6] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))

        let shown = try #require(PlatformBridge.decodeImage(jpeg as Data))
        #expect(shown.width == 40 && shown.height == 80)
        let top = 4 * (5 * shown.width + 20), bottom = 4 * (75 * shown.width + 20)
        #expect(shown.rgba[top] > 150 && shown.rgba[top + 2] < 100)
        #expect(shown.rgba[bottom] < 100 && shown.rgba[bottom + 2] > 150)
    }
    #endif
}
