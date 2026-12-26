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
    public struct MacIcon: Sendable {
        public let width: Int
        public let height: Int
        public let rgba: Data  // RGBA pixel data (width * height * 4 bytes)

        public init(width: Int, height: Int, rgba: Data) {
            self.width = width
            self.height = height
            self.rgba = rgba
        }

        /// Convert to PNG data
        #if canImport(CoreGraphics)
        public func toPNG() -> Data? {
            guard width > 0, height > 0 else { return nil }
            let (pixelCount, ov1) = width.multipliedReportingOverflow(by: height)
            guard !ov1 else { return nil }
            let (requiredBytes, ov2) = pixelCount.multipliedReportingOverflow(by: 4)
            guard !ov2, rgba.count >= requiredBytes else { return nil }

            let colorSpace = CGColorSpaceCreateDeviceRGB()
            // Straight (non-premultiplied) alpha avoids premultiplied RGB channel artifacts
            let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)

            guard let provider = CGDataProvider(data: rgba as CFData),
                  let cgImage = CGImage(
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bitsPerPixel: 32,
                      bytesPerRow: width * 4,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo,
                      provider: provider,
                      decode: nil,
                      shouldInterpolate: false,
                      intent: .defaultIntent
                  ) else { return nil }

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
        /// Encodes this 32-bit RGBA icon as a standard 8-bit RGBA PNG (ISO/IEC 15948 / RFC 2083)
        /// using pure-Swift uncompressed RFC 1950/1951 zlib stored blocks so PNG export works on
        /// Linux and WASI without CoreGraphics or external C dependencies.
        public func toPNG() -> Data? {
            guard width > 0, height > 0 else { return nil }
            let (pixelCount, ov1) = width.multipliedReportingOverflow(by: height)
            guard !ov1 else { return nil }
            let (requiredBytes, ov2) = pixelCount.multipliedReportingOverflow(by: 4)
            guard !ov2, rgba.count >= requiredBytes else { return nil }

            // PNG 8-byte signature (ISO/IEC 15948 §5.2)
            var out = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

            func appendBE32(_ data: inout Data, _ value: UInt32) {
                data.append(UInt8((value >> 24) & 0xFF))
                data.append(UInt8((value >> 16) & 0xFF))
                data.append(UInt8((value >> 8) & 0xFF))
                data.append(UInt8(value & 0xFF))
            }

            // IEEE 802.3 CRC-32 over chunk type + payload (ISO/IEC 15948 §5.5 / Annex D)
            func pngCRC32(_ type: [UInt8], _ payload: Data) -> UInt32 {
                var crc: UInt32 = 0xFFFF_FFFF
                @inline(__always) func feed(_ byte: UInt8) {
                    crc ^= UInt32(byte)
                    for _ in 0..<8 {
                        crc = (crc & 1) != 0 ? (0xEDB8_8320 ^ (crc >> 1)) : (crc >> 1)
                    }
                }
                for b in type { feed(b) }
                for b in payload { feed(b) }
                return crc ^ 0xFFFF_FFFF
            }

            func appendChunk(_ type: [UInt8], _ payload: Data) {
                appendBE32(&out, UInt32(payload.count))
                out.append(contentsOf: type)
                out.append(payload)
                appendBE32(&out, pngCRC32(type, payload))
            }

            // IHDR: 13-byte image header (ISO/IEC 15948 §11.2.2)
            var ihdr = Data(capacity: 13)
            appendBE32(&ihdr, UInt32(width))
            appendBE32(&ihdr, UInt32(height))
            ihdr.append(8) // bit depth = 8
            ihdr.append(6) // color type = 6 (truecolor + alpha / RGBA)
            ihdr.append(0) // compression method = 0 (deflate)
            ihdr.append(0) // filter method = 0 (adaptive)
            ihdr.append(0) // interlace method = 0 (none)
            appendChunk([0x49, 0x48, 0x44, 0x52], ihdr) // "IHDR"

            // Filtered scanlines: filter type 0 (None) + width * 4 RGBA bytes per row (§9.2)
            let rowBytes = width * 4
            var scanlines = [UInt8]()
            scanlines.reserveCapacity(height * (1 + rowBytes))
            rgba.withUnsafeBytes { raw in
                for y in 0..<height {
                    scanlines.append(0)
                    let start = y * rowBytes
                    scanlines.append(contentsOf: raw[start..<(start + rowBytes)])
                }
            }

            // RFC 1950 zlib stream wrapping RFC 1951 §3.2.4 uncompressed stored blocks (BTYPE=00)
            var zlib = Data(capacity: scanlines.count + (scanlines.count / 65535 + 1) * 5 + 6)
            zlib.append(0x78) // CMF: CM=8 (deflate), CINFO=7 (32K window)
            zlib.append(0x01) // FLG: FCHECK satisfies (0x78*256 + 0x01) % 31 == 0

            var offset = 0
            while offset < scanlines.count {
                let blockLen = min(65535, scanlines.count - offset)
                let isFinal: UInt8 = (offset + blockLen >= scanlines.count) ? 0x01 : 0x00
                zlib.append(isFinal) // BFINAL + BTYPE=00 (stored)
                let len16 = UInt16(blockLen)
                let nlen16 = ~len16
                zlib.append(UInt8(len16 & 0xFF))
                zlib.append(UInt8(len16 >> 8))
                zlib.append(UInt8(nlen16 & 0xFF))
                zlib.append(UInt8(nlen16 >> 8))
                zlib.append(contentsOf: scanlines[offset..<(offset + blockLen)])
                offset += blockLen
            }

            // RFC 1950 §8.2 Adler-32 checksum (big-endian)
            var s1: UInt32 = 1
            var s2: UInt32 = 0
            for b in scanlines {
                s1 = (s1 + UInt32(b)) % 65521
                s2 = (s2 + s1) % 65521
            }
            appendBE32(&zlib, (s2 << 16) | s1)
            appendChunk([0x49, 0x44, 0x41, 0x54], zlib) // "IDAT"

            // IEND: empty trailer chunk (§11.2.5)
            appendChunk([0x49, 0x45, 0x4E, 0x44], Data()) // "IEND"
            return out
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

    /// Extract the best available icon from a resource fork (parses resource fork once and applies companion masks)
    /// Prefers small icons (16x16) and higher color depth
    public static func extractIcon(from resourceFork: Data) -> MacIcon? {
        guard let resources = ResourceFork.parse(resourceFork) else { return nil }
        let customResources = resources.filter { $0.id == customIconResourceID }

        func dataFor(_ type: String) -> Data? {
            let code = FourCharCode(type)
            return customResources.first { $0.type == code }?.data
        }

        let smallMask = dataFor(smallIcon1Bit)
        if let d = dataFor(smallIcon8Bit), let icon = parseIcon(data: d, type: smallIcon8Bit, maskData: smallMask) { return icon }
        if let d = dataFor(smallIcon4Bit), let icon = parseIcon(data: d, type: smallIcon4Bit, maskData: smallMask) { return icon }
        if let d = smallMask, let icon = parseIcon(data: d, type: smallIcon1Bit) { return icon }

        let largeMask = dataFor(largeIcon1Bit)
        if let d = dataFor(largeIcon8Bit), let icon = parseIcon(data: d, type: largeIcon8Bit, maskData: largeMask) { return icon }
        if let d = dataFor(largeIcon4Bit), let icon = parseIcon(data: d, type: largeIcon4Bit, maskData: largeMask) { return icon }
        if let d = largeMask, let icon = parseIcon(data: d, type: largeIcon1Bit) { return icon }

        return nil
    }

    /// Extract a specific icon type from a resource fork (applies companion ics#/ICN# mask if present)
    public static func extractIcon(from resourceFork: Data, type: String) -> MacIcon? {
        guard let resources = ResourceFork.parse(resourceFork) else { return nil }
        let targetCode = FourCharCode(type)
        guard let iconData = resources.first(where: { $0.type == targetCode && $0.id == customIconResourceID })?.data else {
            return nil
        }

        let maskType: String?
        switch type {
        case smallIcon4Bit, smallIcon8Bit: maskType = smallIcon1Bit
        case largeIcon4Bit, largeIcon8Bit: maskType = largeIcon1Bit
        default: maskType = nil
        }

        let maskData: Data? = maskType.flatMap { mt in
            let code = FourCharCode(mt)
            return resources.first(where: { $0.type == code && $0.id == customIconResourceID })?.data
        }
        return parseIcon(data: iconData, type: type, maskData: maskData)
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
        let base = data.startIndex

        let width = 16
        let height = 16
        var rgba = Data(count: width * height * 4)

        for y in 0..<height {
            for x in 0..<width {
                let byteIndex = (y * 2) + (x / 8)
                let bitIndex = 7 - (x % 8)

                let iconByte = data[base + byteIndex]
                let maskByte = data[base + 32 + byteIndex]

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
        let base = data.startIndex

        let width = 32
        let height = 32
        var rgba = Data(count: width * height * 4)

        for y in 0..<height {
            for x in 0..<width {
                let byteIndex = (y * 4) + (x / 8)
                let bitIndex = 7 - (x % 8)

                let iconByte = data[base + byteIndex]
                let maskByte = data[base + 128 + byteIndex]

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
        let base = data.startIndex

        let width = 16
        let height = 16
        var rgba = Data(count: width * height * 4)

        // Mask starts at offset 32 in ics# (second half of 64-byte resource)
        let validMask = (mask != nil && mask!.count >= 64) ? mask : nil
        let maskBase = validMask?.startIndex ?? 0

        for y in 0..<height {
            for x in 0..<width {
                let byteIndex = (y * width + x) / 2
                let isHighNibble = (x % 2) == 0

                let byte = data[base + byteIndex]
                let colorIndex = isHighNibble ? (byte >> 4) : (byte & 0x0F)

                let color = palette4Bit[Int(colorIndex)]
                let pixelIndex = (y * width + x) * 4

                // Apply mask if available
                if let m = validMask {
                    let maskByteIndex = 32 + (y * 2) + (x / 8)
                    let bitIndex = 7 - (x % 8)
                    let maskBit = (m[maskBase + maskByteIndex] >> bitIndex) & 1
                    if maskBit == 1 {
                        rgba[pixelIndex] = color.r
                        rgba[pixelIndex + 1] = color.g
                        rgba[pixelIndex + 2] = color.b
                        rgba[pixelIndex + 3] = 255
                    } else {
                        rgba[pixelIndex] = 0
                        rgba[pixelIndex + 1] = 0
                        rgba[pixelIndex + 2] = 0
                        rgba[pixelIndex + 3] = 0
                    }
                } else {
                    rgba[pixelIndex] = color.r
                    rgba[pixelIndex + 1] = color.g
                    rgba[pixelIndex + 2] = color.b
                    rgba[pixelIndex + 3] = 255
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
        let base = data.startIndex

        let width = 32
        let height = 32
        var rgba = Data(count: width * height * 4)

        // Mask starts at offset 128 in ICN# (second half of 256-byte resource)
        let validMask = (mask != nil && mask!.count >= 256) ? mask : nil
        let maskBase = validMask?.startIndex ?? 0

        for y in 0..<height {
            for x in 0..<width {
                let byteIndex = (y * width + x) / 2
                let isHighNibble = (x % 2) == 0

                let byte = data[base + byteIndex]
                let colorIndex = isHighNibble ? (byte >> 4) : (byte & 0x0F)

                let color = palette4Bit[Int(colorIndex)]
                let pixelIndex = (y * width + x) * 4

                // Apply mask if available
                if let m = validMask {
                    let maskByteIndex = 128 + (y * 4) + (x / 8)
                    let bitIndex = 7 - (x % 8)
                    let maskBit = (m[maskBase + maskByteIndex] >> bitIndex) & 1
                    if maskBit == 1 {
                        rgba[pixelIndex] = color.r
                        rgba[pixelIndex + 1] = color.g
                        rgba[pixelIndex + 2] = color.b
                        rgba[pixelIndex + 3] = 255
                    } else {
                        rgba[pixelIndex] = 0
                        rgba[pixelIndex + 1] = 0
                        rgba[pixelIndex + 2] = 0
                        rgba[pixelIndex + 3] = 0
                    }
                } else {
                    rgba[pixelIndex] = color.r
                    rgba[pixelIndex + 1] = color.g
                    rgba[pixelIndex + 2] = color.b
                    rgba[pixelIndex + 3] = 255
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
        let base = data.startIndex

        let width = 16
        let height = 16
        var rgba = Data(count: width * height * 4)

        // Mask starts at offset 32 in ics# (second half of 64-byte resource)
        let validMask = (mask != nil && mask!.count >= 64) ? mask : nil
        let maskBase = validMask?.startIndex ?? 0

        for y in 0..<height {
            for x in 0..<width {
                let colorIndex = Int(data[base + y * width + x])
                let color = palette8Bit[colorIndex]
                let pixelIndex = (y * width + x) * 4

                // Apply mask if available, otherwise use palette alpha (all entries opaque in clut 8)
                if let m = validMask {
                    let maskByteIndex = 32 + (y * 2) + (x / 8)
                    let bitIndex = 7 - (x % 8)
                    let maskBit = (m[maskBase + maskByteIndex] >> bitIndex) & 1
                    if maskBit == 1 {
                        rgba[pixelIndex] = color.r
                        rgba[pixelIndex + 1] = color.g
                        rgba[pixelIndex + 2] = color.b
                        rgba[pixelIndex + 3] = 255
                    } else {
                        rgba[pixelIndex] = 0
                        rgba[pixelIndex + 1] = 0
                        rgba[pixelIndex + 2] = 0
                        rgba[pixelIndex + 3] = 0
                    }
                } else {
                    rgba[pixelIndex] = color.r
                    rgba[pixelIndex + 1] = color.g
                    rgba[pixelIndex + 2] = color.b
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
        let base = data.startIndex

        let width = 32
        let height = 32
        var rgba = Data(count: width * height * 4)

        // Mask starts at offset 128 in ICN# (second half of 256-byte resource)
        let validMask = (mask != nil && mask!.count >= 256) ? mask : nil
        let maskBase = validMask?.startIndex ?? 0

        for y in 0..<height {
            for x in 0..<width {
                let colorIndex = Int(data[base + y * width + x])
                let color = palette8Bit[colorIndex]
                let pixelIndex = (y * width + x) * 4

                // Apply mask if available, otherwise use palette alpha (all entries opaque in clut 8)
                if let m = validMask {
                    let maskByteIndex = 128 + (y * 4) + (x / 8)
                    let bitIndex = 7 - (x % 8)
                    let maskBit = (m[maskBase + maskByteIndex] >> bitIndex) & 1
                    if maskBit == 1 {
                        rgba[pixelIndex] = color.r
                        rgba[pixelIndex + 1] = color.g
                        rgba[pixelIndex + 2] = color.b
                        rgba[pixelIndex + 3] = 255
                    } else {
                        rgba[pixelIndex] = 0
                        rgba[pixelIndex + 1] = 0
                        rgba[pixelIndex + 2] = 0
                        rgba[pixelIndex + 3] = 0
                    }
                } else {
                    rgba[pixelIndex] = color.r
                    rgba[pixelIndex + 1] = color.g
                    rgba[pixelIndex + 2] = color.b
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

    /// Standard Mac OS 4-bit (16-color) system palette (`clut 4`).
    ///
    /// Verified entry-for-entry against authentic Macintosh Quadra ROM `clut 4` (`quadra.rom`,
    /// SHA-256 `05ad753f...`, data at `0x737D0`), taking the top 8 bits (`>> 8`) of each 16-bit
    /// Color QuickDraw `RGBColor` component.
    private static let palette4Bit: [RGBA] = [
        RGBA(255, 255, 255),  //  0: White        (0xFFFF, 0xFFFF, 0xFFFF)
        RGBA(252, 243,   5),  //  1: Yellow       (0xFC00, 0xF37D, 0x052F)
        RGBA(255, 100,   2),  //  2: Orange       (0xFFFF, 0x648A, 0x028C)
        RGBA(221,   8,   6),  //  3: Red          (0xDD6B, 0x08C2, 0x06A2)
        RGBA(242,   8, 132),  //  4: Magenta      (0xF2D7, 0x0856, 0x84EC)
        RGBA( 70,   0, 165),  //  5: Purple       (0x46E3, 0x0000, 0xA53E)
        RGBA(  0,   0, 212),  //  6: Blue         (0x0000, 0x0000, 0xD400)
        RGBA(  2, 171, 234),  //  7: Cyan         (0x0241, 0xAB54, 0xEAFF)
        RGBA( 31, 183,  20),  //  8: Bright Green (0x1F21, 0xB793, 0x1431)
        RGBA(  0, 100,  17),  //  9: Dark Green   (0x0000, 0x64AF, 0x11B0)
        RGBA( 86,  44,   5),  // 10: Brown        (0x5600, 0x2C9D, 0x0524)
        RGBA(144, 113,  58),  // 11: Tan          (0x90D7, 0x7160, 0x3A34)
        RGBA(192, 192, 192),  // 12: Light Gray   (0xC000, 0xC000, 0xC000)
        RGBA(128, 128, 128),  // 13: Medium Gray  (0x8000, 0x8000, 0x8000)
        RGBA( 64,  64,  64),  // 14: Dark Gray    (0x4000, 0x4000, 0x4000)
        RGBA(  0,   0,   0),  // 15: Black        (0x0000, 0x0000, 0x0000)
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
