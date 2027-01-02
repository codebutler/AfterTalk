import Foundation
import Testing
import TestSupport
import Utilities
@testable import AfterTalkGUI

@Suite("Pictures that are too large")
struct ImageSizeTests {
    /// A PNG file of one color with one bit per pixel. Its rows compress to almost nothing.
    private func png(width: UInt32, height: UInt32) -> Data {
        func bytes(_ value: UInt32) -> [UInt8] { [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) } }
        func chunk(_ type: String, _ body: [UInt8]) -> [UInt8] {
            let content = Array(type.utf8) + body
            var crc: UInt32 = 0xFFFF_FFFF
            for byte in content {
                crc ^= UInt32(byte)
                for _ in 0..<8 { crc = crc & 1 == 1 ? crc >> 1 ^ 0xEDB8_8320 : crc >> 1 }
            }
            return bytes(UInt32(body.count)) + content + bytes(~crc)
        }
        // A zlib stream of stored blocks (RFC 1950, RFC 1951 section 3.2.4) with black rows.
        let rows = [UInt8](repeating: 0, count: Int(min(height, 64)) * (1 + Int((width + 7) / 8)))
        var zlib: [UInt8] = [0x78, 0x01]
        for start in stride(from: 0, to: rows.count, by: 65535) {
            let block = rows[start..<min(start + 65535, rows.count)]
            zlib += [start + 65535 >= rows.count ? 1 : 0, UInt8(block.count & 0xFF), UInt8(block.count >> 8),
                     ~UInt8(block.count & 0xFF), ~UInt8(block.count >> 8)] + block
        }
        // Adler-32 of zeros: the sum of bytes stays 1.
        zlib += bytes(UInt32(rows.count % 65521) << 16 | 1)
        return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
            + chunk("IHDR", bytes(width) + bytes(height) + [1, 0, 0, 0, 0]) + chunk("IDAT", zlib) + chunk("IEND", []))
    }

    @Test("A picture is decoded up to the limit and refused above it, by its header alone")
    func limit() async throws {
        try await onOwnThreads {
            let small = try #require(PlatformBridge.decodePNG(png(width: 40, height: 30)))
            #expect(small.width == 40 && small.height == 30 && small.rgba.count == 40 * 30 * 4)
            #expect(PlatformBridge.decodeImage(png(width: 40, height: 30))?.width == 40)
            for (width, height) in [(8193, 8192), (30_000, 30_000), (1, 100_000_000)] as [(UInt32, UInt32)] {
                // Making the file takes seconds on a slow machine, so it isn't part of the measured time.
                let file = png(width: width, height: height)
                let took = ContinuousClock().measure {
                    #expect(PlatformBridge.decodePNG(file) == nil)
                    #expect(PlatformBridge.decodeImage(file) == nil)
                }
                #expect(took < .seconds(5))
            }
        }
    }
}
