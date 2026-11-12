// MacIconParser.swift
// Utilities
//
// Parser for Classic Mac icon formats

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
#if canImport(CoreGraphics)
import CoreGraphics
import ImageIO
#endif

/// Parser for Classic Mac icon formats
///
/// Supported formats:
/// - ics# (16x16, 1-bit with mask, 64 bytes)
/// - ics4 (16x16, 4-bit color, 128 bytes)
/// - ics8 (16x16, 8-bit color, 256 bytes)
/// - ICN# (32x32, 1-bit with mask, 256 bytes)
/// - icl4 (32x32, 4-bit color, 512 bytes)
/// - icl8 (32x32, 8-bit color, 1024 bytes)
public enum MacIconParser {

    /// Parsed icon data
    public struct MacIcon {
        public let width: Int
        public let height: Int
        public let rgba: Data  // RGBA pixel data (width * height * 4 bytes)

        /// Convert to PNG data
        #if canImport(CoreGraphics)
        public func toPNG() -> Data? {
            guard !rgba.isEmpty else { return nil }

            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)

            guard let context = CGContext(
                data: UnsafeMutableRawPointer(mutating: (rgba as NSData).bytes),
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo.rawValue
            ) else { return nil }

            guard let cgImage = context.makeImage() else { return nil }

            let mutableData = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(
                mutableData as CFMutableData,
                "public.png" as CFString,
                1,
                nil
            ) else { return nil }

            CGImageDestinationAddImage(destination, cgImage, nil)
            guard CGImageDestinationFinalize(destination) else { return nil }

            return mutableData as Data
        }
        #else
        public func toPNG() -> Data? {
            // PNG not supported on non-Apple platforms without additional libraries
            return nil
        }
        #endif
    }

    /// Custom icon resource ID
    public static let customIconResourceID: Int16 = -16455

    /// Icon type codes
    public static let smallIcon1Bit = "ics#"   // 16x16 1-bit with mask
    public static let smallIcon4Bit = "ics4"   // 16x16 4-bit color
    public static let smallIcon8Bit = "ics8"   // 16x16 8-bit color
    public static let largeIcon1Bit = "ICN#"   // 32x32 1-bit with mask
    public static let largeIcon4Bit = "icl4"   // 32x32 4-bit color
    public static let largeIcon8Bit = "icl8"   // 32x32 8-bit color

    /// Extract the best available icon from a resource fork
    /// Prefers small icons (16x16) and higher color depth
    public static func extractIcon(from resourceFork: Data) -> MacIcon? {
        // Try small icons first (better for terminal), highest color depth first
        if let icon = extractIcon(from: resourceFork, type: smallIcon8Bit) { return icon }
        if let icon = extractIcon(from: resourceFork, type: smallIcon4Bit) { return icon }
        if let icon = extractIcon(from: resourceFork, type: smallIcon1Bit) { return icon }

        // Fall back to large icons
        if let icon = extractIcon(from: resourceFork, type: largeIcon8Bit) { return icon }
        if let icon = extractIcon(from: resourceFork, type: largeIcon4Bit) { return icon }
        if let icon = extractIcon(from: resourceFork, type: largeIcon1Bit) { return icon }

        return nil
    }

    /// Extract a specific icon type from a resource fork
    public static func extractIcon(from resourceFork: Data, type: String) -> MacIcon? {
        guard let iconData = ResourceFork.getResource(from: resourceFork, type: type, id: customIconResourceID) else {
            return nil
        }
        return parseIcon(data: iconData, type: type)
    }

    /// Parse raw icon data of a given type
    public static func parseIcon(data: Data, type: String) -> MacIcon? {
        switch type {
        case smallIcon1Bit:
            return parseIcsHash(data)
        case smallIcon4Bit:
            return parseIcs4(data, mask: nil)
        case smallIcon8Bit:
            return parseIcs8(data, mask: nil)
        case largeIcon1Bit:
            return parseIcnHash(data)
        case largeIcon4Bit:
            return parseIcl4(data, mask: nil)
        case largeIcon8Bit:
            return parseIcl8(data, mask: nil)
        default:
            return nil
        }
    }

    /// Parse raw icon data with an optional mask from the companion B&W icon
    ///
    /// Color icons (ics4, ics8, icl4, icl8) don't have their own transparency data.
    /// The mask comes from the companion B&W icon (ics# or ICN#).
    ///
    /// - Parameters:
    ///   - data: The color icon data
    ///   - type: The icon type (e.g., "ics8", "icl4")
    ///   - maskData: Optional mask data from ics# (16x16) or ICN# (32x32)
    /// - Returns: Parsed icon with transparency applied, or nil if parsing fails
    public static func parseIcon(data: Data, type: String, maskData: Data?) -> MacIcon? {
        switch type {
        case smallIcon1Bit:
            return parseIcsHash(data)
        case smallIcon4Bit:
            return parseIcs4(data, mask: maskData)
        case smallIcon8Bit:
            return parseIcs8(data, mask: maskData)
        case largeIcon1Bit:
            return parseIcnHash(data)
        case largeIcon4Bit:
            return parseIcl4(data, mask: maskData)
        case largeIcon8Bit:
            return parseIcl8(data, mask: maskData)
        default:
            return nil
        }
    }

    // MARK: - 1-Bit Icon Parsers

    /// Parse ics# (16x16, 1-bit with mask)
    private static func parseIcsHash(_ data: Data) -> MacIcon? {
        // 64 bytes: 32 bytes icon + 32 bytes mask
        guard data.count >= 64 else { return nil }

        let width = 16
        let height = 16
        var rgba = Data(count: width * height * 4)

        for y in 0..<height {
            for x in 0..<width {
                let byteIndex = (y * 2) + (x / 8)
                let bitIndex = 7 - (x % 8)

                let iconByte = data[byteIndex]
                let maskByte = data[32 + byteIndex]

                let iconBit = (iconByte >> bitIndex) & 1
                let maskBit = (maskByte >> bitIndex) & 1

                let pixelIndex = (y * width + x) * 4

                if maskBit == 1 {
                    // Opaque pixel
                    let color: UInt8 = iconBit == 1 ? 0 : 255  // Black or white
                    rgba[pixelIndex] = color
                    rgba[pixelIndex + 1] = color
                    rgba[pixelIndex + 2] = color
                    rgba[pixelIndex + 3] = 255
                } else {
                    // Transparent pixel
                    rgba[pixelIndex] = 0
                    rgba[pixelIndex + 1] = 0
                    rgba[pixelIndex + 2] = 0
                    rgba[pixelIndex + 3] = 0
                }
            }
        }

        return MacIcon(width: width, height: height, rgba: rgba)
    }

    /// Parse ICN# (32x32, 1-bit with mask)
    private static func parseIcnHash(_ data: Data) -> MacIcon? {
        // 256 bytes: 128 bytes icon + 128 bytes mask
        guard data.count >= 256 else { return nil }

        let width = 32
        let height = 32
        var rgba = Data(count: width * height * 4)

        for y in 0..<height {
            for x in 0..<width {
                let byteIndex = (y * 4) + (x / 8)
                let bitIndex = 7 - (x % 8)

                let iconByte = data[byteIndex]
                let maskByte = data[128 + byteIndex]

                let iconBit = (iconByte >> bitIndex) & 1
                let maskBit = (maskByte >> bitIndex) & 1

                let pixelIndex = (y * width + x) * 4

                if maskBit == 1 {
                    let color: UInt8 = iconBit == 1 ? 0 : 255
                    rgba[pixelIndex] = color
                    rgba[pixelIndex + 1] = color
                    rgba[pixelIndex + 2] = color
                    rgba[pixelIndex + 3] = 255
                } else {
                    rgba[pixelIndex] = 0
                    rgba[pixelIndex + 1] = 0
                    rgba[pixelIndex + 2] = 0
                    rgba[pixelIndex + 3] = 0
                }
            }
        }

        return MacIcon(width: width, height: height, rgba: rgba)
    }

    // MARK: - 4-Bit Icon Parsers

    /// Parse ics4 (16x16, 4-bit color)
    /// - Parameters:
    ///   - data: The ics4 icon data (128 bytes)
    ///   - mask: Optional mask from ics# (64 bytes, mask is in second half at offset 32)
    private static func parseIcs4(_ data: Data, mask: Data?) -> MacIcon? {
        // 128 bytes = 16 * 16 * 4bits / 8
        guard data.count >= 128 else { return nil }

        let width = 16
        let height = 16
        var rgba = Data(count: width * height * 4)

        // Mask starts at offset 32 in ics# (second half of 64-byte resource)
        let hasMask = mask != nil && mask!.count >= 64

        for y in 0..<height {
            for x in 0..<width {
                let byteIndex = (y * width + x) / 2
                let isHighNibble = (x % 2) == 0

                let byte = data[byteIndex]
                let colorIndex = isHighNibble ? (byte >> 4) : (byte & 0x0F)

                let color = palette4Bit[Int(colorIndex)]
                let pixelIndex = (y * width + x) * 4

                rgba[pixelIndex] = color.r
                rgba[pixelIndex + 1] = color.g
                rgba[pixelIndex + 2] = color.b

                // Apply mask if available
                if hasMask {
                    let maskByteIndex = 32 + (y * 2) + (x / 8)  // Mask starts at offset 32
                    let bitIndex = 7 - (x % 8)
                    let maskBit = (mask![maskByteIndex] >> bitIndex) & 1
                    rgba[pixelIndex + 3] = maskBit == 1 ? 255 : 0
                } else {
                    rgba[pixelIndex + 3] = 255  // Fully opaque if no mask
                }
            }
        }

        return MacIcon(width: width, height: height, rgba: rgba)
    }

    /// Parse icl4 (32x32, 4-bit color)
    /// - Parameters:
    ///   - data: The icl4 icon data (512 bytes)
    ///   - mask: Optional mask from ICN# (256 bytes, mask is in second half at offset 128)
    private static func parseIcl4(_ data: Data, mask: Data?) -> MacIcon? {
        // 512 bytes = 32 * 32 * 4bits / 8
        guard data.count >= 512 else { return nil }

        let width = 32
        let height = 32
        var rgba = Data(count: width * height * 4)

        // Mask starts at offset 128 in ICN# (second half of 256-byte resource)
        let hasMask = mask != nil && mask!.count >= 256

        for y in 0..<height {
            for x in 0..<width {
                let byteIndex = (y * width + x) / 2
                let isHighNibble = (x % 2) == 0

                let byte = data[byteIndex]
                let colorIndex = isHighNibble ? (byte >> 4) : (byte & 0x0F)

                let color = palette4Bit[Int(colorIndex)]
                let pixelIndex = (y * width + x) * 4

                rgba[pixelIndex] = color.r
                rgba[pixelIndex + 1] = color.g
                rgba[pixelIndex + 2] = color.b

                // Apply mask if available
                if hasMask {
                    let maskByteIndex = 128 + (y * 4) + (x / 8)  // Mask starts at offset 128
                    let bitIndex = 7 - (x % 8)
                    let maskBit = (mask![maskByteIndex] >> bitIndex) & 1
                    rgba[pixelIndex + 3] = maskBit == 1 ? 255 : 0
                } else {
                    rgba[pixelIndex + 3] = 255  // Fully opaque if no mask
                }
            }
        }

        return MacIcon(width: width, height: height, rgba: rgba)
    }

    // MARK: - 8-Bit Icon Parsers

    /// Parse ics8 (16x16, 8-bit color)
    /// - Parameters:
    ///   - data: The ics8 icon data (256 bytes)
    ///   - mask: Optional mask from ics# (64 bytes, mask is in second half at offset 32)
    private static func parseIcs8(_ data: Data, mask: Data?) -> MacIcon? {
        // 256 bytes = 16 * 16
        guard data.count >= 256 else { return nil }

        let width = 16
        let height = 16
        var rgba = Data(count: width * height * 4)

        // Mask starts at offset 32 in ics# (second half of 64-byte resource)
        let hasMask = mask != nil && mask!.count >= 64

        for y in 0..<height {
            for x in 0..<width {
                let colorIndex = Int(data[y * width + x])
                let color = palette8Bit[colorIndex]
                let pixelIndex = (y * width + x) * 4

                rgba[pixelIndex] = color.r
                rgba[pixelIndex + 1] = color.g
                rgba[pixelIndex + 2] = color.b

                // Apply mask if available, otherwise use palette alpha (index 255 = transparent)
                if hasMask {
                    let maskByteIndex = 32 + (y * 2) + (x / 8)  // Mask starts at offset 32
                    let bitIndex = 7 - (x % 8)
                    let maskBit = (mask![maskByteIndex] >> bitIndex) & 1
                    rgba[pixelIndex + 3] = maskBit == 1 ? 255 : 0
                } else {
                    rgba[pixelIndex + 3] = color.a
                }
            }
        }

        return MacIcon(width: width, height: height, rgba: rgba)
    }

    /// Parse icl8 (32x32, 8-bit color)
    /// - Parameters:
    ///   - data: The icl8 icon data (1024 bytes)
    ///   - mask: Optional mask from ICN# (256 bytes, mask is in second half at offset 128)
    private static func parseIcl8(_ data: Data, mask: Data?) -> MacIcon? {
        // 1024 bytes = 32 * 32
        guard data.count >= 1024 else { return nil }

        let width = 32
        let height = 32
        var rgba = Data(count: width * height * 4)

        // Mask starts at offset 128 in ICN# (second half of 256-byte resource)
        let hasMask = mask != nil && mask!.count >= 256

        for y in 0..<height {
            for x in 0..<width {
                let colorIndex = Int(data[y * width + x])
                let color = palette8Bit[colorIndex]
                let pixelIndex = (y * width + x) * 4

                rgba[pixelIndex] = color.r
                rgba[pixelIndex + 1] = color.g
                rgba[pixelIndex + 2] = color.b

                // Apply mask if available, otherwise use palette alpha (index 255 = transparent)
                if hasMask {
                    let maskByteIndex = 128 + (y * 4) + (x / 8)  // Mask starts at offset 128
                    let bitIndex = 7 - (x % 8)
                    let maskBit = (mask![maskByteIndex] >> bitIndex) & 1
                    rgba[pixelIndex + 3] = maskBit == 1 ? 255 : 0
                } else {
                    rgba[pixelIndex + 3] = color.a
                }
            }
        }

        return MacIcon(width: width, height: height, rgba: rgba)
    }

    // MARK: - Color Palettes

    private struct RGBA {
        let r: UInt8
        let g: UInt8
        let b: UInt8
        let a: UInt8

        init(_ r: UInt8, _ g: UInt8, _ b: UInt8, _ a: UInt8 = 255) {
            self.r = r
            self.g = g
            self.b = b
            self.a = a
        }
    }

    /// Standard Mac OS 4-bit (16 color) palette
    private static let palette4Bit: [RGBA] = [
        RGBA(255, 255, 255),  // 0: White
        RGBA(252, 243,   5),  // 1: Yellow
        RGBA(255, 100,   2),  // 2: Orange
        RGBA(221,   9,   7),  // 3: Red
        RGBA(242,   8, 132),  // 4: Magenta
        RGBA( 71,   0, 165),  // 5: Purple
        RGBA(  0,   0, 212),  // 6: Blue
        RGBA(  2, 171, 234),  // 7: Cyan
        RGBA(  0, 100,   0),  // 8: Dark Green
        RGBA(  0, 135,   0),  // 9: Green
        RGBA(152,  88,  55),  // 10: Brown
        RGBA(152, 127,  97),  // 11: Tan
        RGBA(199, 199, 199),  // 12: Light Gray
        RGBA(128, 128, 128),  // 13: Medium Gray
        RGBA( 79,  79,  79),  // 14: Dark Gray
        RGBA(  0,   0,   0),  // 15: Black
    ]

    /// Standard Mac OS 8-bit (256 color) palette
    /// This is the System 7/8/9 standard clut (ID 8)
    /// Based on the formula from belkadan.com/blog/2018/01/Color-Palette-8/
    /// Index 0 = white, color cube indices 0-214, then primary shades 215-254, black at 255
    private static let palette8Bit: [RGBA] = {
        var palette = [RGBA](repeating: RGBA(0, 0, 0), count: 256)

        // Indices 0-214: 6x6x6 color cube (215 colors)
        // Formula: r = (5 - (i/36))/5, g = (5 - (i/6%6))/5, b = (5 - (i%6))/5
        // This gives index 0 = white (1,1,1), index 214 = near-black
        for i in 0..<215 {
            let r = UInt8((5 - (i / 36)) * 51)
            let g = UInt8((5 - ((i / 6) % 6)) * 51)
            let b = UInt8((5 - (i % 6)) * 51)
            palette[i] = RGBA(r, g, b)
        }

        // Indices 215-254: Primary color shades (red, green, blue, gray)
        // 10 shades each using values 1-15 excluding multiples of 3 (reversed)
        // Values: 238, 221, 187, 170, 136, 119, 85, 68, 34, 17
        let shadeValues: [UInt8] = [238, 221, 187, 170, 136, 119, 85, 68, 34, 17]

        // 215-224: Red shades
        for i in 0..<10 {
            palette[215 + i] = RGBA(shadeValues[i], 0, 0)
        }
        // 225-234: Green shades
        for i in 0..<10 {
            palette[225 + i] = RGBA(0, shadeValues[i], 0)
        }
        // 235-244: Blue shades
        for i in 0..<10 {
            palette[235 + i] = RGBA(0, 0, shadeValues[i])
        }
        // 245-254: Gray shades
        for i in 0..<10 {
            let gray = shadeValues[i]
            palette[245 + i] = RGBA(gray, gray, gray)
        }
        // 255: Black
        palette[255] = RGBA(0, 0, 0)

        return palette
    }()
}
