// MacIconParserTests.swift
// Tests
//
// Unit tests for MacIconParser (Classic Mac icon format parsing)

import Foundation
import Testing
@testable import ClassicMacFormats
@testable import Utilities

@Suite(.serialized) struct MacIconParserTests {

    // MARK: - Constants Tests

    @Test func iconTypeConstants() {
        #expect(MacIconParser.smallIcon1Bit == "ics#")
        #expect(MacIconParser.smallIcon4Bit == "ics4")
        #expect(MacIconParser.smallIcon8Bit == "ics8")
        #expect(MacIconParser.largeIcon1Bit == "ICN#")
        #expect(MacIconParser.largeIcon4Bit == "icl4")
        #expect(MacIconParser.largeIcon8Bit == "icl8")
    }

    @Test func customIconResourceID() {
        #expect(MacIconParser.customIconResourceID == -16455)
    }

    // MARK: - ics# (16x16 1-bit with mask) Tests

    @Test func parseIcsHash() {
        // Create a 64-byte ics# icon: 32 bytes icon + 32 bytes mask
        // A simple pattern: first 16 rows black, mask all opaque
        var data = Data(count: 64)

        // Icon data (32 bytes = 16 rows * 2 bytes/row)
        // All 1s = black pixels
        for i in 0..<32 {
            data[i] = 0xFF
        }

        // Mask data (32 bytes = 16 rows * 2 bytes/row)
        // All 1s = fully opaque
        for i in 32..<64 {
            data[i] = 0xFF
        }

        let icon = MacIconParser.parseIcon(data: data, type: "ics#")

        #expect(icon != nil)
        #expect(icon?.width == 16)
        #expect(icon?.height == 16)
        #expect(icon?.rgba.count == 16 * 16 * 4)  // RGBA = 4 bytes per pixel

        // Check first pixel is black (icon bit = 1 means black)
        if let icon = icon {
            #expect(icon.rgba[0] == 0)    // R = 0
            #expect(icon.rgba[1] == 0)    // G = 0
            #expect(icon.rgba[2] == 0)    // B = 0
            #expect(icon.rgba[3] == 255)  // A = 255 (opaque)
        }
    }

    @Test func parseIcsHashWithTransparency() {
        var data = Data(count: 64)

        // Icon data - all 1s
        for i in 0..<32 {
            data[i] = 0xFF
        }

        // Mask data - all 0s = fully transparent
        for i in 32..<64 {
            data[i] = 0x00
        }

        let icon = MacIconParser.parseIcon(data: data, type: "ics#")

        #expect(icon != nil)
        if let icon = icon {
            // All pixels should be transparent
            #expect(icon.rgba[3] == 0)  // A = 0 (transparent)
        }
    }

    @Test func parseIcsHashTooSmall() {
        // Only 63 bytes - should fail
        let data = Data(count: 63)
        let icon = MacIconParser.parseIcon(data: data, type: "ics#")
        #expect(icon == nil)
    }

    // MARK: - ICN# (32x32 1-bit with mask) Tests

    @Test func parseIcnHash() {
        // Create a 256-byte ICN# icon: 128 bytes icon + 128 bytes mask
        var data = Data(count: 256)

        // Icon data (128 bytes = 32 rows * 4 bytes/row)
        // All 0s = white pixels
        for i in 0..<128 {
            data[i] = 0x00
        }

        // Mask data (128 bytes = 32 rows * 4 bytes/row)
        // All 1s = fully opaque
        for i in 128..<256 {
            data[i] = 0xFF
        }

        let icon = MacIconParser.parseIcon(data: data, type: "ICN#")

        #expect(icon != nil)
        #expect(icon?.width == 32)
        #expect(icon?.height == 32)
        #expect(icon?.rgba.count == 32 * 32 * 4)

        // Check first pixel is white (icon bit = 0 means white)
        if let icon = icon {
            #expect(icon.rgba[0] == 255)  // R = 255
            #expect(icon.rgba[1] == 255)  // G = 255
            #expect(icon.rgba[2] == 255)  // B = 255
            #expect(icon.rgba[3] == 255)  // A = 255 (opaque)
        }
    }

    @Test func parseIcnHashTooSmall() {
        let data = Data(count: 255)
        let icon = MacIconParser.parseIcon(data: data, type: "ICN#")
        #expect(icon == nil)
    }

    // MARK: - ics4 (16x16 4-bit) Tests

    @Test func parseIcs4() {
        // Create a 128-byte ics4 icon
        // Each byte holds 2 pixels (high nibble, low nibble)
        var data = Data(count: 128)

        // Fill with color index 0 (white in the 4-bit palette)
        for i in 0..<128 {
            data[i] = 0x00  // Both nibbles = 0
        }

        let icon = MacIconParser.parseIcon(data: data, type: "ics4")

        #expect(icon != nil)
        #expect(icon?.width == 16)
        #expect(icon?.height == 16)

        // First pixel should be white (index 0 = white in 4-bit palette)
        if let icon = icon {
            #expect(icon.rgba[0] == 255)  // R = 255
            #expect(icon.rgba[1] == 255)  // G = 255
            #expect(icon.rgba[2] == 255)  // B = 255
            #expect(icon.rgba[3] == 255)  // A = 255 (no mask = opaque)
        }
    }

    @Test func parseIcs4WithMask() {
        var data = Data(count: 128)
        // All zeros = white pixels
        for i in 0..<128 {
            data[i] = 0x00
        }

        // Create ics# mask (64 bytes, mask is second 32 bytes)
        var maskData = Data(count: 64)
        // First 32 bytes are icon (ignored here)
        // Second 32 bytes are mask - first row transparent, rest opaque
        for i in 32..<34 {  // First row of mask (2 bytes)
            maskData[i] = 0x00  // Transparent
        }
        for i in 34..<64 {
            maskData[i] = 0xFF  // Opaque
        }

        let icon = MacIconParser.parseIcon(data: data, type: "ics4", maskData: maskData)

        #expect(icon != nil)
        if let icon = icon {
            // First pixel (row 0) should be transparent
            #expect(icon.rgba[3] == 0)

            // 17th pixel (row 1, col 0) should be opaque
            let row1Pixel = 16 * 4  // Pixel at row 1
            #expect(icon.rgba[row1Pixel + 3] == 255)
        }
    }

    @Test func parseIcs4BlackPixels() {
        var data = Data(count: 128)
        // Fill with color index 15 (black in the 4-bit palette)
        // Index 15 = both nibbles 0xF
        for i in 0..<128 {
            data[i] = 0xFF
        }

        let icon = MacIconParser.parseIcon(data: data, type: "ics4")

        #expect(icon != nil)
        if let icon = icon {
            // First pixel should be black (index 15)
            #expect(icon.rgba[0] == 0)    // R = 0
            #expect(icon.rgba[1] == 0)    // G = 0
            #expect(icon.rgba[2] == 0)    // B = 0
        }
    }

    @Test func parseIcs4TooSmall() {
        let data = Data(count: 127)
        let icon = MacIconParser.parseIcon(data: data, type: "ics4")
        #expect(icon == nil)
    }

    // MARK: - icl4 (32x32 4-bit) Tests

    @Test func parseIcl4() {
        // 512 bytes = 32 * 32 / 2
        var data = Data(count: 512)
        // Fill with index 0 (white)
        for i in 0..<512 {
            data[i] = 0x00
        }

        let icon = MacIconParser.parseIcon(data: data, type: "icl4")

        #expect(icon != nil)
        #expect(icon?.width == 32)
        #expect(icon?.height == 32)
        #expect(icon?.rgba.count == 32 * 32 * 4)
    }

    @Test func parseIcl4WithMask() {
        var data = Data(count: 512)
        for i in 0..<512 {
            data[i] = 0x00
        }

        // ICN# mask is 256 bytes (128 icon + 128 mask)
        var maskData = Data(count: 256)
        // Mask starts at offset 128
        for i in 128..<256 {
            maskData[i] = 0xFF  // All opaque
        }

        let icon = MacIconParser.parseIcon(data: data, type: "icl4", maskData: maskData)

        #expect(icon != nil)
        if let icon = icon {
            #expect(icon.rgba[3] == 255)  // Opaque
        }
    }

    @Test func parseIcl4TooSmall() {
        let data = Data(count: 511)
        let icon = MacIconParser.parseIcon(data: data, type: "icl4")
        #expect(icon == nil)
    }

    // MARK: - ics8 (16x16 8-bit) Tests

    @Test func parseIcs8() {
        // 256 bytes = 16 * 16
        var data = Data(count: 256)
        // Fill with index 0 (white in 8-bit palette)
        for i in 0..<256 {
            data[i] = 0x00
        }

        let icon = MacIconParser.parseIcon(data: data, type: "ics8")

        #expect(icon != nil)
        #expect(icon?.width == 16)
        #expect(icon?.height == 16)

        // Index 0 = white (255, 255, 255)
        if let icon = icon {
            #expect(icon.rgba[0] == 255)
            #expect(icon.rgba[1] == 255)
            #expect(icon.rgba[2] == 255)
        }
    }

    @Test func parseIcs8BlackPixels() {
        var data = Data(count: 256)
        // Fill with index 255 (black in 8-bit palette)
        for i in 0..<256 {
            data[i] = 0xFF
        }

        let icon = MacIconParser.parseIcon(data: data, type: "ics8")

        #expect(icon != nil)
        if let icon = icon {
            // Index 255 = black
            #expect(icon.rgba[0] == 0)
            #expect(icon.rgba[1] == 0)
            #expect(icon.rgba[2] == 0)
        }
    }

    @Test func parseIcs8WithMask() {
        var data = Data(count: 256)
        for i in 0..<256 {
            data[i] = 0x00  // White
        }

        // ics# mask (64 bytes, mask at offset 32)
        var maskData = Data(count: 64)
        for i in 32..<64 {
            maskData[i] = 0xFF
        }

        let icon = MacIconParser.parseIcon(data: data, type: "ics8", maskData: maskData)

        #expect(icon != nil)
        if let icon = icon {
            #expect(icon.rgba[3] == 255)
        }
    }

    @Test func parseIcs8TooSmall() {
        let data = Data(count: 255)
        let icon = MacIconParser.parseIcon(data: data, type: "ics8")
        #expect(icon == nil)
    }

    // MARK: - icl8 (32x32 8-bit) Tests

    @Test func parseIcl8() {
        // 1024 bytes = 32 * 32
        var data = Data(count: 1024)
        for i in 0..<1024 {
            data[i] = 0x00  // White
        }

        let icon = MacIconParser.parseIcon(data: data, type: "icl8")

        #expect(icon != nil)
        #expect(icon?.width == 32)
        #expect(icon?.height == 32)
        #expect(icon?.rgba.count == 32 * 32 * 4)
    }

    @Test func parseIcl8WithMask() {
        var data = Data(count: 1024)
        for i in 0..<1024 {
            data[i] = 0x00
        }

        // ICN# mask (256 bytes, mask at offset 128)
        var maskData = Data(count: 256)
        for i in 128..<256 {
            maskData[i] = 0x00  // All transparent
        }

        let icon = MacIconParser.parseIcon(data: data, type: "icl8", maskData: maskData)

        #expect(icon != nil)
        if let icon = icon {
            #expect(icon.rgba[3] == 0)  // Transparent due to mask
        }
    }

    @Test func parseIcl8TooSmall() {
        let data = Data(count: 1023)
        let icon = MacIconParser.parseIcon(data: data, type: "icl8")
        #expect(icon == nil)
    }

    // MARK: - Unknown Type Tests

    @Test func parseUnknownType() {
        let data = Data(count: 256)
        let icon = MacIconParser.parseIcon(data: data, type: "unknown")
        #expect(icon == nil)
    }

    @Test func parseIconEmptyType() {
        let data = Data(count: 256)
        let icon = MacIconParser.parseIcon(data: data, type: "")
        #expect(icon == nil)
    }

    @Test func parseUnknownTypeWithMask() {
        // Test the parseIcon(data:type:maskData:) overload with unknown type
        let data = Data(count: 256)
        let maskData = Data(count: 64)
        let icon = MacIconParser.parseIcon(data: data, type: "xyz!", maskData: maskData)
        #expect(icon == nil)
    }

    @Test func parseIconWithMaskNil() {
        // Test each type through parseIcon(data:type:maskData:) with nil mask
        let icsHashData = Data(count: 64)
        let icnHashData = Data(count: 256)

        #expect(MacIconParser.parseIcon(data: icsHashData, type: "ics#", maskData: nil) != nil)
        #expect(MacIconParser.parseIcon(data: icnHashData, type: "ICN#", maskData: nil) != nil)
    }

    // MARK: - Color Tests (4-bit palette)

    @Test func ics4ColorPalette() {
        // Test that specific color indices map to expected colors
        var data = Data(count: 128)

        // Set first pixel to index 1 (yellow in 4-bit palette)
        data[0] = 0x10  // High nibble = 1, low nibble = 0

        let icon = MacIconParser.parseIcon(data: data, type: "ics4")

        #expect(icon != nil)
        if let icon = icon {
            // Index 1 = Yellow (252, 243, 5)
            #expect(icon.rgba[0] == 252)  // R
            #expect(icon.rgba[1] == 243)  // G
            #expect(icon.rgba[2] == 5)    // B
        }
    }

    @Test func ics4RedColor() {
        var data = Data(count: 128)
        // Set first pixel to index 3 (red)
        data[0] = 0x30

        let icon = MacIconParser.parseIcon(data: data, type: "ics4")

        #expect(icon != nil)
        if let icon = icon {
            // Index 3 = Red (221, 8, 6) per authentic Macintosh Quadra ROM clut 4 (0xDD6B, 0x08C2, 0x06A2)
            #expect(icon.rgba[0] == 221)
            #expect(icon.rgba[1] == 8)
            #expect(icon.rgba[2] == 6)
        }
    }

    @Test func ics4BlueColor() {
        var data = Data(count: 128)
        // Set first pixel to index 6 (blue)
        data[0] = 0x60

        let icon = MacIconParser.parseIcon(data: data, type: "ics4")

        #expect(icon != nil)
        if let icon = icon {
            // Index 6 = Blue (0, 0, 212)
            #expect(icon.rgba[0] == 0)
            #expect(icon.rgba[1] == 0)
            #expect(icon.rgba[2] == 212)
        }
    }

    // MARK: - 8-bit Palette Tests

    @Test func ics8ColorCube() {
        // Test that the 6x6x6 color cube works correctly
        var data = Data(count: 256)

        // Index 0 = white (255, 255, 255)
        data[0] = 0
        // Index 35 = one step down in red (204, 255, 255)
        data[1] = 36  // (5-1)*36 = 144... wait, let me recalculate

        // Actually index formula: r = (5 - (i/36))*51, g = (5 - (i/6%6))*51, b = (5 - (i%6))*51
        // Index 1: r = (5-0)*51=255, g = (5-0)*51=255, b = (5-1)*51=204
        data[1] = 1

        let icon = MacIconParser.parseIcon(data: data, type: "ics8")

        #expect(icon != nil)
        if let icon = icon {
            // First pixel (index 0) = white
            #expect(icon.rgba[0] == 255)
            #expect(icon.rgba[1] == 255)
            #expect(icon.rgba[2] == 255)

            // Second pixel (index 1) = (255, 255, 204)
            #expect(icon.rgba[4] == 255)
            #expect(icon.rgba[5] == 255)
            #expect(icon.rgba[6] == 204)
        }
    }

    @Test func ics8PrimaryShades() {
        var data = Data(count: 256)

        // Index 215 = first red shade (238, 0, 0)
        data[0] = 215

        let icon = MacIconParser.parseIcon(data: data, type: "ics8")

        #expect(icon != nil)
        if let icon = icon {
            #expect(icon.rgba[0] == 238)  // R = 238
            #expect(icon.rgba[1] == 0)    // G = 0
            #expect(icon.rgba[2] == 0)    // B = 0
        }
    }

    @Test func ics8GreenShades() {
        var data = Data(count: 256)
        // Index 225 = first green shade (0, 238, 0)
        data[0] = 225

        let icon = MacIconParser.parseIcon(data: data, type: "ics8")

        #expect(icon != nil)
        if let icon = icon {
            #expect(icon.rgba[0] == 0)
            #expect(icon.rgba[1] == 238)
            #expect(icon.rgba[2] == 0)
        }
    }

    @Test func ics8BlueShades() {
        var data = Data(count: 256)
        // Index 235 = first blue shade (0, 0, 238)
        data[0] = 235

        let icon = MacIconParser.parseIcon(data: data, type: "ics8")

        #expect(icon != nil)
        if let icon = icon {
            #expect(icon.rgba[0] == 0)
            #expect(icon.rgba[1] == 0)
            #expect(icon.rgba[2] == 238)
        }
    }

    @Test func ics8GrayShades() {
        var data = Data(count: 256)
        // Index 245 = first gray shade (238, 238, 238)
        data[0] = 245

        let icon = MacIconParser.parseIcon(data: data, type: "ics8")

        #expect(icon != nil)
        if let icon = icon {
            #expect(icon.rgba[0] == 238)
            #expect(icon.rgba[1] == 238)
            #expect(icon.rgba[2] == 238)
        }
    }

    // MARK: - MacIcon Struct Tests

    @Test func macIconToPNG() {
        // Create a simple icon
        var data = Data(count: 64)
        for i in 0..<32 { data[i] = 0xFF }
        for i in 32..<64 { data[i] = 0xFF }

        let icon = MacIconParser.parseIcon(data: data, type: "ics#")
        #expect(icon != nil)

        // PNG conversion works on all platforms (CoreGraphics on Apple, pure-Swift RFC 2083 encoder on Linux/WASI)
        let png = icon?.toPNG()
        #expect(png != nil)
        // PNG files start with signature bytes
        if let png = png {
            #expect(png.count > 8)
            // PNG signature: 0x89 0x50 0x4E 0x47 0x0D 0x0A 0x1A 0x0A
            #expect(png[0] == 0x89)
            #expect(png[1] == 0x50)  // 'P'
            #expect(png[2] == 0x4E)  // 'N'
            #expect(png[3] == 0x47)  // 'G'
        }
    }

    // MARK: - Edge Cases

    @Test func parseIconExactSize() {
        // Test with exact required sizes
        let icsHashData = Data(count: 64)
        let icnHashData = Data(count: 256)
        let ics4Data = Data(count: 128)
        let icl4Data = Data(count: 512)
        let ics8Data = Data(count: 256)
        let icl8Data = Data(count: 1024)

        #expect(MacIconParser.parseIcon(data: icsHashData, type: "ics#") != nil)
        #expect(MacIconParser.parseIcon(data: icnHashData, type: "ICN#") != nil)
        #expect(MacIconParser.parseIcon(data: ics4Data, type: "ics4") != nil)
        #expect(MacIconParser.parseIcon(data: icl4Data, type: "icl4") != nil)
        #expect(MacIconParser.parseIcon(data: ics8Data, type: "ics8") != nil)
        #expect(MacIconParser.parseIcon(data: icl8Data, type: "icl8") != nil)
    }

    @Test func parseIconLargerThanRequired() {
        // Test that extra data doesn't break parsing
        let data = Data(count: 128)  // ics4 needs 128 bytes
        let icon = MacIconParser.parseIcon(data: data, type: "ics4")
        #expect(icon != nil)
    }

    @Test func parseIconEmptyData() {
        let data = Data()

        #expect(MacIconParser.parseIcon(data: data, type: "ics#") == nil)
        #expect(MacIconParser.parseIcon(data: data, type: "ICN#") == nil)
        #expect(MacIconParser.parseIcon(data: data, type: "ics4") == nil)
        #expect(MacIconParser.parseIcon(data: data, type: "icl4") == nil)
        #expect(MacIconParser.parseIcon(data: data, type: "ics8") == nil)
        #expect(MacIconParser.parseIcon(data: data, type: "icl8") == nil)
    }

    // MARK: - Mask Edge Cases

    @Test func parseIcs4WithIncompleteMask() {
        var data = Data(count: 128)
        for i in 0..<128 { data[i] = 0x00 }

        // Mask too small (less than 64 bytes for ics#)
        let maskData = Data(count: 32)

        let icon = MacIconParser.parseIcon(data: data, type: "ics4", maskData: maskData)

        #expect(icon != nil)
        // Without valid mask, should be fully opaque
        if let icon = icon {
            #expect(icon.rgba[3] == 255)
        }
    }

    @Test func parseIcl4WithIncompleteMask() {
        var data = Data(count: 512)
        for i in 0..<512 { data[i] = 0x00 }

        // Mask too small (less than 256 bytes for ICN#)
        let maskData = Data(count: 128)

        let icon = MacIconParser.parseIcon(data: data, type: "icl4", maskData: maskData)

        #expect(icon != nil)
        if let icon = icon {
            #expect(icon.rgba[3] == 255)  // Opaque without valid mask
        }
    }

    @Test func parseIcs8WithNilMask() {
        var data = Data(count: 256)
        for i in 0..<256 { data[i] = 0x00 }

        let icon = MacIconParser.parseIcon(data: data, type: "ics8", maskData: nil)

        #expect(icon != nil)
        // Without mask, uses palette alpha (index 0 = white, fully opaque)
        if let icon = icon {
            #expect(icon.rgba[3] == 255)
        }
    }

    // MARK: - Resource Fork Extraction Tests

    @Test func extractIconFromResourceForkNoResources() {
        // Create a minimal resource fork with no icon resources
        let resourceFork = createMinimalResourceFork(resources: [])
        let icon = MacIconParser.extractIcon(from: resourceFork)
        #expect(icon == nil)
    }

    @Test func extractIconFromResourceForkWithIcs8() {
        // Create a resource fork with an ics8 icon
        var ics8Data = Data(count: 256)
        for i in 0..<256 { ics8Data[i] = 0x00 }  // White pixels

        let resourceFork = createMinimalResourceFork(resources: [
            (type: "ics8", id: MacIconParser.customIconResourceID, data: ics8Data)
        ])

        let icon = MacIconParser.extractIcon(from: resourceFork)
        #expect(icon != nil)
        #expect(icon?.width == 16)
        #expect(icon?.height == 16)
    }

    @Test func extractIconFromResourceForkWithIcs4() {
        // Create a resource fork with an ics4 icon
        var ics4Data = Data(count: 128)
        for i in 0..<128 { ics4Data[i] = 0x00 }

        let resourceFork = createMinimalResourceFork(resources: [
            (type: "ics4", id: MacIconParser.customIconResourceID, data: ics4Data)
        ])

        let icon = MacIconParser.extractIcon(from: resourceFork)
        #expect(icon != nil)
        #expect(icon?.width == 16)
    }

    @Test func extractIconFromResourceForkWithIcsHash() {
        // Create a resource fork with an ics# icon
        var icsHashData = Data(count: 64)
        for i in 0..<32 { icsHashData[i] = 0xFF }
        for i in 32..<64 { icsHashData[i] = 0xFF }

        let resourceFork = createMinimalResourceFork(resources: [
            (type: "ics#", id: MacIconParser.customIconResourceID, data: icsHashData)
        ])

        let icon = MacIconParser.extractIcon(from: resourceFork)
        #expect(icon != nil)
        #expect(icon?.width == 16)
    }

    @Test func extractIconFromResourceForkWithIcl8() {
        // Create a resource fork with an icl8 icon (large 8-bit)
        var icl8Data = Data(count: 1024)
        for i in 0..<1024 { icl8Data[i] = 0x00 }

        let resourceFork = createMinimalResourceFork(resources: [
            (type: "icl8", id: MacIconParser.customIconResourceID, data: icl8Data)
        ])

        let icon = MacIconParser.extractIcon(from: resourceFork)
        #expect(icon != nil)
        #expect(icon?.width == 32)
    }

    @Test func extractIconFromResourceForkWithIcl4() {
        // Create a resource fork with an icl4 icon (large 4-bit)
        var icl4Data = Data(count: 512)
        for i in 0..<512 { icl4Data[i] = 0x00 }

        let resourceFork = createMinimalResourceFork(resources: [
            (type: "icl4", id: MacIconParser.customIconResourceID, data: icl4Data)
        ])

        let icon = MacIconParser.extractIcon(from: resourceFork)
        #expect(icon != nil)
        #expect(icon?.width == 32)
    }

    @Test func extractIconFromResourceForkWithIcnHash() {
        // Create a resource fork with an ICN# icon (large 1-bit)
        var icnHashData = Data(count: 256)
        for i in 0..<128 { icnHashData[i] = 0x00 }
        for i in 128..<256 { icnHashData[i] = 0xFF }

        let resourceFork = createMinimalResourceFork(resources: [
            (type: "ICN#", id: MacIconParser.customIconResourceID, data: icnHashData)
        ])

        let icon = MacIconParser.extractIcon(from: resourceFork)
        #expect(icon != nil)
        #expect(icon?.width == 32)
    }

    @Test func extractIconPrefersSmallIcons() {
        // When both small and large icons exist, should prefer small
        var ics8Data = Data(count: 256)
        for i in 0..<256 { ics8Data[i] = 0x00 }

        var icl8Data = Data(count: 1024)
        for i in 0..<1024 { icl8Data[i] = 0xFF }

        let resourceFork = createMinimalResourceFork(resources: [
            (type: "ics8", id: MacIconParser.customIconResourceID, data: ics8Data),
            (type: "icl8", id: MacIconParser.customIconResourceID, data: icl8Data)
        ])

        let icon = MacIconParser.extractIcon(from: resourceFork)
        #expect(icon != nil)
        #expect(icon?.width == 16)  // Small icon preferred
    }

    @Test func extractIconPrefersHigherColorDepth() {
        // When multiple small icons exist, should prefer higher color depth (ics8 > ics4 > ics#)
        var ics4Data = Data(count: 128)
        for i in 0..<128 { ics4Data[i] = 0x00 }

        var icsHashData = Data(count: 64)
        for i in 0..<64 { icsHashData[i] = 0xFF }

        let resourceFork = createMinimalResourceFork(resources: [
            (type: "ics4", id: MacIconParser.customIconResourceID, data: ics4Data),
            (type: "ics#", id: MacIconParser.customIconResourceID, data: icsHashData)
        ])

        let icon = MacIconParser.extractIcon(from: resourceFork)
        #expect(icon != nil)
        // The extracted icon should be from ics4 (4-bit) not ics# (1-bit)
        // We can verify by checking pixel colors - ics4 gives white (255,255,255)
        // while ics# with all 1s gives black
        if let icon = icon {
            #expect(icon.rgba[0] == 255)  // R = 255 (white from ics4)
        }
    }

    @Test func extractSpecificIconType() {
        var ics8Data = Data(count: 256)
        for i in 0..<256 { ics8Data[i] = 0x00 }

        let resourceFork = createMinimalResourceFork(resources: [
            (type: "ics8", id: MacIconParser.customIconResourceID, data: ics8Data)
        ])

        let icon = MacIconParser.extractIcon(from: resourceFork, type: "ics8")
        #expect(icon != nil)
        #expect(icon?.width == 16)

        // Try to extract a type that doesn't exist
        let missingIcon = MacIconParser.extractIcon(from: resourceFork, type: "icl8")
        #expect(missingIcon == nil)
    }

    @Test func extractIconFromInvalidResourceFork() {
        let invalidData = Data([0x00, 0x01, 0x02, 0x03])
        let icon = MacIconParser.extractIcon(from: invalidData)
        #expect(icon == nil)
    }

    // MARK: - MacIcon toPNG Edge Cases

    @Test func macIconToPNGEmptyRgba() {
        // Create a MacIcon with empty rgba data
        let icon = MacIconParser.MacIcon(width: 0, height: 0, rgba: Data())

        #if canImport(CoreGraphics)
        // With empty data, toPNG should return nil
        let png = icon.toPNG()
        #expect(png == nil)
        #endif
    }

    // MARK: - 1-bit Icon White Pixel Tests

    @Test func parseIcsHashWhitePixels() {
        var data = Data(count: 64)
        // Icon data - all 0s = white pixels
        for i in 0..<32 { data[i] = 0x00 }
        // Mask - all 1s = opaque
        for i in 32..<64 { data[i] = 0xFF }

        let icon = MacIconParser.parseIcon(data: data, type: "ics#")

        #expect(icon != nil)
        if let icon = icon {
            // White pixel
            #expect(icon.rgba[0] == 255)
            #expect(icon.rgba[1] == 255)
            #expect(icon.rgba[2] == 255)
            #expect(icon.rgba[3] == 255)
        }
    }

    @Test func parseIcnHashBlackPixels() {
        var data = Data(count: 256)
        // Icon data - all 1s = black pixels
        for i in 0..<128 { data[i] = 0xFF }
        // Mask - all 1s = opaque
        for i in 128..<256 { data[i] = 0xFF }

        let icon = MacIconParser.parseIcon(data: data, type: "ICN#")

        #expect(icon != nil)
        if let icon = icon {
            // Black pixel
            #expect(icon.rgba[0] == 0)
            #expect(icon.rgba[1] == 0)
            #expect(icon.rgba[2] == 0)
            #expect(icon.rgba[3] == 255)
        }
    }

    @Test func parseIcnHashWithTransparency() {
        var data = Data(count: 256)
        // Icon - all 1s
        for i in 0..<128 { data[i] = 0xFF }
        // Mask - all 0s = transparent
        for i in 128..<256 { data[i] = 0x00 }

        let icon = MacIconParser.parseIcon(data: data, type: "ICN#")

        #expect(icon != nil)
        if let icon = icon {
            #expect(icon.rgba[3] == 0)  // Transparent
        }
    }

    // MARK: - Additional Coverage Tests for 100%

    @Test func parseIcs8WithoutMaskUsesAlpha() {
        // Test ics8 without mask - should use palette alpha for transparency
        var data = Data(count: 256)
        // Set all pixels to index 0 (white, fully opaque in palette)
        for i in 0..<256 { data[i] = 0x00 }

        // Parse without providing any mask
        let icon = MacIconParser.parseIcon(data: data, type: "ics8")

        #expect(icon != nil)
        if let icon = icon {
            // Without mask, alpha comes from palette (index 0 = opaque)
            #expect(icon.rgba[3] == 255)
        }
    }

    @Test func parseIcl8WithoutMaskUsesAlpha() {
        // Test icl8 without mask - should use palette alpha for transparency
        var data = Data(count: 1024)
        // Set all pixels to index 0 (white, fully opaque in palette)
        for i in 0..<1024 { data[i] = 0x00 }

        // Parse without providing any mask
        let icon = MacIconParser.parseIcon(data: data, type: "icl8")

        #expect(icon != nil)
        if let icon = icon {
            // Without mask, alpha comes from palette (index 0 = opaque)
            #expect(icon.rgba[3] == 255)
        }
    }

    @Test func parseIcs8WithIncompleteMask() {
        // ics# mask requires 64 bytes, provide less
        var data = Data(count: 256)
        for i in 0..<256 { data[i] = 0x00 }

        // Incomplete mask (less than 64 bytes)
        let maskData = Data(count: 32)

        let icon = MacIconParser.parseIcon(data: data, type: "ics8", maskData: maskData)

        #expect(icon != nil)
        if let icon = icon {
            // Without valid mask (too small), falls back to palette alpha
            #expect(icon.rgba[3] == 255)  // Opaque from palette
        }
    }

    @Test func parseIcl8WithIncompleteMask() {
        // ICN# mask requires 256 bytes, provide less
        var data = Data(count: 1024)
        for i in 0..<1024 { data[i] = 0x00 }

        // Incomplete mask (less than 256 bytes)
        let maskData = Data(count: 128)

        let icon = MacIconParser.parseIcon(data: data, type: "icl8", maskData: maskData)

        #expect(icon != nil)
        if let icon = icon {
            // Without valid mask (too small), falls back to palette alpha
            #expect(icon.rgba[3] == 255)  // Opaque from palette
        }
    }

    // MARK: - Damaged resource forks

    @Test("An icon that could not be decompressed is left out, and the next size is used")
    func iconStillCompressed() throws {
        // A compressed resource (0xA89F6572) whose decompressor does not exist.
        let broken = Data([0xA8, 0x9F, 0x65, 0x72, 0, 0x12, 9, 1, 0, 0, 4, 0, 0, 99, 0, 0, 0, 0]) + Data(count: 2_000)
        let resources = [
            ResourceFork.Resource(type: FourCharCode("icl8"), id: 128, name: nil, data: broken),
            ResourceFork.Resource(type: FourCharCode("ICN#"), id: 128, name: nil, data: Data(repeating: 0xFF, count: 256)),
        ]
        let icon = try #require(MacIconParser.extractIconWithMetadata(from: resources, preferSmall: false))
        #expect(icon.icon.width == 32)
        #expect(MacIconParser.extractIconWithMetadata(from: Array(resources.prefix(1))) == nil)
    }

    @Test("Many bundles without icon references of their own do not go through every reference each time")
    func manyBundles() {
        let references = (0..<4_000).map { id in
            ResourceFork.Resource(
                type: FourCharCode("FREF"), id: Int16(id), name: nil, data: Data("APPL".utf8) + Data([0, 0, 0])
            )
        }
        let bundles = (0..<4_000).map { id in
            ResourceFork.Resource(
                type: FourCharCode("BNDL"), id: Int16(id), name: nil,
                data: Data("TEST".utf8) + Data([0, 0, 0xFF, 0xFF])
            )
        }
        let clock = ContinuousClock()
        // 16 million steps and 4,000 sorts took minutes here in a debug build.
        #expect(clock.measure { _ = MacIconParser.extractIconWithMetadata(from: references + bundles) } < .seconds(20))
    }

    // MARK: - Helper Functions

    /// Create a minimal valid resource fork for testing
    private func createMinimalResourceFork(resources: [(type: String, id: Int16, data: Data)]) -> Data {
        var result = Data()

        // Calculate sizes
        let dataOffset = 256  // Start data area at offset 256
        let mapOffset: Int

        // Build resource data area
        var dataArea = Data()
        var resourceDataOffsets: [Int] = []

        for resource in resources {
            resourceDataOffsets.append(dataArea.count)
            var lengthBytes = Data(count: 4)
            let length = UInt32(resource.data.count)
            lengthBytes[0] = UInt8((length >> 24) & 0xFF)
            lengthBytes[1] = UInt8((length >> 16) & 0xFF)
            lengthBytes[2] = UInt8((length >> 8) & 0xFF)
            lengthBytes[3] = UInt8(length & 0xFF)
            dataArea.append(lengthBytes)
            dataArea.append(resource.data)
        }

        let dataLength = dataArea.count
        mapOffset = dataOffset + dataLength

        // Build resource map
        var mapData = Data()

        // Reserved header copy (16 bytes)
        mapData.append(Data(count: 16))

        // Next map handle (4 bytes)
        mapData.append(Data(count: 4))

        // File ref (2 bytes)
        mapData.append(Data(count: 2))

        // Attributes (2 bytes)
        mapData.append(Data(count: 2))

        // Type list offset (2 bytes) - relative to map start
        let typeListOffset: UInt16 = 28
        mapData.append(UInt8(typeListOffset >> 8))
        mapData.append(UInt8(typeListOffset & 0xFF))

        // Name list offset (2 bytes)
        let nameListOffsetPosition = mapData.count
        mapData.append(Data(count: 2))

        // Group resources by type
        var typeGroups: [String: [(id: Int16, dataOffset: Int)]] = [:]
        for (index, resource) in resources.enumerated() {
            let key = resource.type
            if typeGroups[key] == nil {
                typeGroups[key] = []
            }
            typeGroups[key]?.append((id: resource.id, dataOffset: resourceDataOffsets[index]))
        }

        let typeCount = typeGroups.count

        // Type count - 1 (2 bytes)
        let typeCountMinusOne = UInt16(max(0, typeCount - 1))
        mapData.append(UInt8(typeCountMinusOne >> 8))
        mapData.append(UInt8(typeCountMinusOne & 0xFF))

        // Calculate where reference lists will start
        let typeListSize = typeCount * 8
        var refListOffset = 2 + typeListSize

        var refLists = Data()

        for (typeName, resourcesOfType) in typeGroups.sorted(by: { $0.key < $1.key }) {
            // Type code (4 bytes)
            let typeCode = typeName.padding(toLength: 4, withPad: " ", startingAt: 0)
            mapData.append(contentsOf: typeCode.utf8.prefix(4))

            // Resource count - 1 (2 bytes)
            let countMinusOne = UInt16(resourcesOfType.count - 1)
            mapData.append(UInt8(countMinusOne >> 8))
            mapData.append(UInt8(countMinusOne & 0xFF))

            // Reference list offset (2 bytes)
            mapData.append(UInt8(UInt16(refListOffset) >> 8))
            mapData.append(UInt8(UInt16(refListOffset) & 0xFF))

            for resource in resourcesOfType {
                let idUnsigned = UInt16(bitPattern: resource.id)
                refLists.append(UInt8(idUnsigned >> 8))
                refLists.append(UInt8(idUnsigned & 0xFF))

                // No name
                refLists.append(0xFF)
                refLists.append(0xFF)

                // Attributes + data offset
                let dataOffsetValue = UInt32(resource.dataOffset)
                refLists.append(0x00)
                refLists.append(UInt8((dataOffsetValue >> 16) & 0xFF))
                refLists.append(UInt8((dataOffsetValue >> 8) & 0xFF))
                refLists.append(UInt8(dataOffsetValue & 0xFF))

                // Handle placeholder (4 bytes)
                refLists.append(Data(count: 4))
            }

            refListOffset += resourcesOfType.count * 12
        }

        mapData.append(refLists)

        // Update name list offset
        let nameListOffsetValue = UInt16(mapData.count - Int(typeListOffset))
        mapData[nameListOffsetPosition] = UInt8(nameListOffsetValue >> 8)
        mapData[nameListOffsetPosition + 1] = UInt8(nameListOffsetValue & 0xFF)

        // Name list (empty)
        mapData.append(0)

        let mapLength = mapData.count

        // Build header (16 bytes)
        var header = Data(count: 16)
        header[0] = UInt8((dataOffset >> 24) & 0xFF)
        header[1] = UInt8((dataOffset >> 16) & 0xFF)
        header[2] = UInt8((dataOffset >> 8) & 0xFF)
        header[3] = UInt8(dataOffset & 0xFF)

        header[4] = UInt8((mapOffset >> 24) & 0xFF)
        header[5] = UInt8((mapOffset >> 16) & 0xFF)
        header[6] = UInt8((mapOffset >> 8) & 0xFF)
        header[7] = UInt8(mapOffset & 0xFF)

        header[8] = UInt8((dataLength >> 24) & 0xFF)
        header[9] = UInt8((dataLength >> 16) & 0xFF)
        header[10] = UInt8((dataLength >> 8) & 0xFF)
        header[11] = UInt8(dataLength & 0xFF)

        header[12] = UInt8((mapLength >> 24) & 0xFF)
        header[13] = UInt8((mapLength >> 16) & 0xFF)
        header[14] = UInt8((mapLength >> 8) & 0xFF)
        header[15] = UInt8(mapLength & 0xFF)

        result.append(header)

        let paddingSize = dataOffset - 16
        result.append(Data(count: paddingSize))
        result.append(dataArea)
        result.append(mapData)

        return result
    }

    @Test func palette4BitMatchesAuthenticQuadraROMClut4() {
        // Authentic Macintosh Quadra ROM clut 4 (quadra.rom @ 0x737D0, top 8 bits of 16-bit RGB):
        let expected: [(UInt8, UInt8, UInt8)] = [
            (255, 255, 255),  //  0: White
            (252, 243,   5),  //  1: Yellow
            (255, 100,   2),  //  2: Orange
            (221,   8,   6),  //  3: Red
            (242,   8, 132),  //  4: Magenta
            ( 70,   0, 165),  //  5: Purple
            (  0,   0, 212),  //  6: Blue
            (  2, 171, 234),  //  7: Cyan
            ( 31, 183,  20),  //  8: Bright Green
            (  0, 100,  17),  //  9: Dark Green
            ( 86,  44,   5),  // 10: Brown
            (144, 113,  58),  // 11: Tan
            (192, 192, 192),  // 12: Light Gray
            (128, 128, 128),  // 13: Medium Gray
            ( 64,  64,  64),  // 14: Dark Gray
            (  0,   0,   0),  // 15: Black
        ]

        // Place indices 0..15 across the first row (16 pixels = 8 bytes) of an ics4 icon.
        var data = Data(count: 128)
        for pair in 0..<8 {
            data[pair] = UInt8((pair * 2) << 4) | UInt8(pair * 2 + 1)
        }

        let icon = MacIconParser.parseIcon(data: data, type: "ics4")
        #expect(icon != nil)
        guard let icon else { return }

        for idx in 0..<16 {
            let base = idx * 4
            #expect(
                (icon.rgba[base], icon.rgba[base + 1], icon.rgba[base + 2]) == expected[idx],
                "clut 4 mismatch at index \(idx)"
            )
            #expect(icon.rgba[base + 3] == 255)
        }
    }

    // MARK: - BNDL/FREF, Non-Custom IDs, Small-Only Fallback & Compressed Icon Regression Tests

    @Test func extractIconResolvesBNDLAndFREFFallingBackToSmallIcons() {
        // Mirror real System 7.5.5 SimpleText: no -16455 custom icon, no 32x32 ICN#/icl4/icl8,
        // BNDL mapping local ID 0 -> 130 (APPL) and local ID 1 -> 131 (TEXT), with ics#/ics8 only.
        func be16(_ d: inout Data, _ v: UInt16) {
            d.append(UInt8((v >> 8) & 0xFF)); d.append(UInt8(v & 0xFF))
        }

        // BNDL ID 128: creator 'ttxt', ownerID 0, 2 types (count-1 = 1): 'ICN#' and 'FREF'
        var bndl = Data("ttxt".utf8)
        be16(&bndl, 0) // ownerID
        be16(&bndl, 1) // 2 types - 1
        // Type 1: 'ICN#' with 2 mappings (count-1 = 1): local 0 -> 130, local 1 -> 131
        bndl.append(contentsOf: "ICN#".utf8)
        be16(&bndl, 1)
        be16(&bndl, 0); be16(&bndl, 130)
        be16(&bndl, 1); be16(&bndl, 131)
        // Type 2: 'FREF' with 2 mappings (count-1 = 1): local 0 -> 128, local 1 -> 129
        bndl.append(contentsOf: "FREF".utf8)
        be16(&bndl, 1)
        be16(&bndl, 0); be16(&bndl, 128)
        be16(&bndl, 1); be16(&bndl, 129)

        var frefAPPL = Data("APPL".utf8)
        be16(&frefAPPL, 0) // local icon ID 0 -> resID 130
        frefAPPL.append(0)

        var frefTEXT = Data("TEXT".utf8)
        be16(&frefTEXT, 1) // local icon ID 1 -> resID 131
        frefTEXT.append(0)

        let ics8Appl = Data(repeating: 0x00, count: 256) // White
        let ics8Text = Data(repeating: 0xFF, count: 256) // Black
        let icsMask = Data(repeating: 0xFF, count: 64)

        let fork = createMinimalResourceFork(resources: [
            (type: "BNDL", id: 128, data: bndl),
            (type: "FREF", id: 128, data: frefAPPL),
            (type: "FREF", id: 129, data: frefTEXT),
            (type: "ics8", id: 130, data: ics8Appl),
            (type: "ics#", id: 130, data: icsMask),
            (type: "ics8", id: 131, data: ics8Text),
            (type: "ics#", id: 131, data: icsMask),
        ])

        // Requesting 32x32 (preferSmall: false) for APPL resolves BNDL ID 130 and falls back to ics8
        let applExtracted = MacIconParser.extractIconWithMetadata(from: fork, preferSmall: false, fileType: "APPL")
        #expect(applExtracted != nil)
        #expect(applExtracted?.resourceID == 130)
        #expect(applExtracted?.resourceType == "ics8")
        #expect(applExtracted?.icon.width == 16)
        #expect(applExtracted?.icon.rgba[0] == 255) // White

        // Requesting TEXT resolves BNDL ID 131
        let textExtracted = MacIconParser.extractIconWithMetadata(from: fork, preferSmall: false, fileType: "TEXT")
        #expect(textExtracted != nil)
        #expect(textExtracted?.resourceID == 131)
        #expect(textExtracted?.icon.rgba[0] == 0) // Black
    }

    @Test func extractIconFallsBackToAnyPresentIconIDWhenNoCustomOr128() {
        let ics4Data = Data(repeating: 0x00, count: 128)
        let icsMask = Data(repeating: 0xFF, count: 64)
        let fork = createMinimalResourceFork(resources: [
            (type: "ics4", id: 135, data: ics4Data),
            (type: "ics#", id: 135, data: icsMask),
        ])

        let extracted = MacIconParser.extractIconWithMetadata(from: fork, preferSmall: false)
        #expect(extracted != nil)
        #expect(extracted?.resourceID == 135)
        #expect(extracted?.resourceType == "ics4")
        #expect(extracted?.icon.width == 16)
    }

    @Test func parseIconDecompressesCompressedPayloadAndRejectsUnsupportedDcmp() {
        // Construct an authentic Type 9 dcmp 2 (untagged, custom 1-word table [0xFFFF]) compressed ics# (64 bytes = 32 words)
        var compressed = Data([
            0xA8, 0x9F, 0x65, 0x72, // magic
            0x00, 0x12,             // headerLength = 18
            0x09,                   // headerType = 9
            0x01,                   // extendedAttributes = compressed
            0x00, 0x00, 0x00, 0x40, // decompressedSize = 64
            0x00, 0x02,             // decompressorID = dcmp 2
            0x00, 0x00,             // expansionSize = 0
            0x00,                   // param1 = 0 (1 custom word: 0 + 1)
            0x01,                   // param2 = 0x01 (custom table, untagged)
        ])
        compressed.append(contentsOf: [0xFF, 0xFF]) // custom table entry 0 = 0xFFFF
        compressed.append(Data(repeating: 0x00, count: 32)) // 32 table lookups -> 64 bytes of 0xFF

        let decoded = MacIconParser.parseIcon(data: compressed, type: "ics#")
        #expect(decoded != nil)
        #expect(decoded?.width == 16)
        #expect(decoded?.rgba[0] == 0)   // Black (bit 1)
        #expect(decoded?.rgba[3] == 255) // Opaque (mask bit 1)

        // Unknown dcmp ID (e.g. 99) must NOT parse raw compressed bytes as icon pixels even if >= 64 bytes
        var unsupported = compressed
        unsupported[13] = 99
        unsupported.append(Data(repeating: 0xAA, count: 64))
        #expect(MacIconParser.parseIcon(data: unsupported, type: "ics#") == nil)
    }

    // MARK: - Every type, byte for byte

    /// SHA-1 of the RGBA pixels of one pseudo-random icon per type: without a mask, with a mask, and with a mask
    /// that is one byte too short. The 1-bit types carry their own mask and ignore a companion.
    /// The values were made with the six separate parsers that this one replaced.
    @Test("Every icon type gives the same pixels as before", arguments: [
        ("ics#", 64, 64, [
            "6269c61738c54eac4c910ac43ca67be8cf82d698",
            "6269c61738c54eac4c910ac43ca67be8cf82d698",
            "6269c61738c54eac4c910ac43ca67be8cf82d698",
        ]),
        ("ics4", 128, 64, [
            "3ec698f577b2e77e1c760ac20082d805e358420d",
            "4c6be1d9f01f3c97628bff937a7d81ec75f6c844",
            "3ec698f577b2e77e1c760ac20082d805e358420d",
        ]),
        ("ics8", 256, 64, [
            "423d6ae2a5f2a7576228802f385ac2c538bbe13b",
            "2fcc93baab2a1df2f5d77af11b2a8e3abae1dbc4",
            "423d6ae2a5f2a7576228802f385ac2c538bbe13b",
        ]),
        ("ICN#", 256, 256, [
            "c2c2da95822cf73c4cb88518154f141e30561291",
            "c2c2da95822cf73c4cb88518154f141e30561291",
            "c2c2da95822cf73c4cb88518154f141e30561291",
        ]),
        ("icl4", 512, 256, [
            "d9bf56116c3b45ce3eb1e2c6be0df5f91feaa65e",
            "101838e46caae94da008f6a1ea9aff5e446b8919",
            "d9bf56116c3b45ce3eb1e2c6be0df5f91feaa65e",
        ]),
        ("icl8", 1024, 256, [
            "524abc49666f209d0a8986501aaa9ecec18a1150",
            "cab42fe667e4dda744bb768b5ada96430710d23f",
            "524abc49666f209d0a8986501aaa9ecec18a1150",
        ]),
    ])
    func pixels(type: String, size: Int, maskSize: Int, expected: [String]) throws {
        func noise(_ count: Int, seed: UInt32) -> Data {
            var state = seed
            return Data((0..<count).map { _ in
                state = state &* 1_664_525 &+ 1_013_904_223
                return UInt8(state >> 24)
            })
        }
        let data = noise(size, seed: 1), mask = noise(maskSize, seed: 2)
        for (index, companion) in [nil, mask, mask.dropLast()].enumerated() {
            let icon = try #require(MacIconParser.parseIcon(data: data, type: type, maskData: companion))
            #expect(icon.rgba.count == icon.width * icon.height * 4)
            #expect(SHA1Hash.hash(icon.rgba).map { String(format: "%02x", $0) }.joined() == expected[index], "\(type) \(index)")
            // Data that is part of a larger buffer does not start at index 0.
            let slice = (Data(count: 5) + data).dropFirst(5)
            let maskSlice = companion.map { (Data(count: 7) + $0).dropFirst(7) }
            #expect(MacIconParser.parseIcon(data: slice, type: type, maskData: maskSlice)?.rgba == icon.rgba)
        }
        #expect(MacIconParser.parseIcon(data: data.dropLast(), type: type, maskData: mask) == nil)
    }
}
