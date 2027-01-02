// ColorStyleWriter4500Tests.swift
// PAPProtocolTests
//
// Printing to a Color StyleWriter 4100 or 4500: the name type that both have, and the start and the picture of a job.

import Foundation
import TestSupport
import Testing
import Utilities

@testable import PAPProtocol

@Suite("Color StyleWriter 4100 and 4500")
struct ColorStyleWriter4500Tests {
    @Test("They are found as ColorStyleWriter4000, and AfterTalk can print to them but not pretend to be one")
    func type() {
        #expect(ClassicPrinterType.from(nbpType: "ColorStyleWriter4000") == .colorStyleWriter4500)
        #expect(ClassicPrinterType.from(cliToken: "csw4500") == .colorStyleWriter4500)
        #expect(ClassicPrinterType.from(cliToken: "csw4100") == .colorStyleWriter4500)
        #expect(ClassicPrinterType.allSupportedNBPTypes.contains("ColorStyleWriter4000"))
        #expect(PrinterDrivers.driver(forNBPType: "ColorStyleWriter4000") is RasterPAPPrinterDriver)
        #expect(!ClassicPrinterType.hostable.contains(.colorStyleWriter4500))
    }

    /// The commands before the picture, as Apple's driver sends them (`05-printers.md` §3.5).
    @Test("A job starts and ends like one of Apple's driver", arguments: [false, true])
    func frame(_ color: Bool) throws {
        let job = VintagePrinterEncoder.encodeImageForColorStyleWriter4500(
            RasterPage(width: 8, height: 1, dpiX: 300, dpiY: 300), color: color, paper: .a4
        )
        var start = Data(count: 646)
        func add(_ text: String, _ bytes: [UInt8] = []) { start += Data(text.utf8) + Data(bytes) }
        add("\u{1B}*o5W", [4, 0x0D, 0, 0x2F, 0x17])
        add("\u{1B}%-12345X@PJL ENTER LANGUAGE=PCLSLEEK\n\u{1B}E\u{1B}&l0L\u{1B}*o5W", [4, 9, 0, 0, 0])
        add("\u{1B}&l1H\u{1B}*o0M\u{1B}&l1M\u{1B}&l26A\u{1B}&l-2H\u{1B}*b2B\u{1B}*o5W", [4, 0x0C, 0, 0, 0])
        add("\u{1B}*o1D\u{1B}&l0E")
        #expect(job.starts(with: start))
        let black: [UInt8] = [2, 0x58, 1, 0x2C, 0, 2], other: [UInt8] = [1, 0x2C, 1, 0x2C, 0, 2]
        let inkData: [UInt8] = color ? [2, 4] + black + other + other + other : [2, 1] + black
        let inks = Data("\u{1B}*g\(inkData.count)W".utf8) + Data(inkData)
        #expect(job.range(of: inks) != nil)
        #expect(job.suffix(22) == Data("\u{1B}*rbC\u{0C}\u{1B}&l1H\u{1B}E\u{1B}%-12345X".utf8))
    }

    @Test("A picture has one ink, or four in color, at 300 dpi", arguments: [false, true])
    func picture(_ color: Bool) async throws {
        try await onOwnThreads {
            var page = RasterPage(width: 72, height: 36, dpiX: 72, dpiY: 72)
            for y in 0..<36 {
                for x in 0..<72 { page.setPixel(x: x, y: y, color: x < 36 ? RasterColor(r: 255, g: 0, b: 0) : .pureBlack) }
            }
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
            try RasterPageEncoder.encodePNG(page).write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }

            let job = try PrintOutputBackend.prepareJob(from: file, for: .colorStyleWriter4500, colorMode: color)
            // One inch by half an inch: count the dots, wherever the decoder puts the margin.
            let pages = PCL3Decoder().decode(job).pages
            #expect(pages.count == 1)
            let printed = try #require(pages.first)
            #expect(printed.dpiX == 300)
            let redInk = RasterColor.multiply(paper: .magenta, ink: .yellow)
            var black = 0, red = 0
            for y in 0..<printed.height {
                for x in 0..<printed.width {
                    let dot = printed.pixel(x: x, y: y)
                    if dot == .black { black += 1 }
                    if dot == redInk { red += 1 }
                }
            }
            // Without color, the red half becomes a pattern of black dots.
            #expect(color ? black == 150 * 150 : black > 150 * 150)
            #expect(red == (color ? 150 * 150 : 0))
            // `ESC * p 0 Y` puts the picture at the top, above the decoder's own margin.
            #expect((0..<printed.width).contains { printed.pixel(x: $0, y: 0) == .black })
        }
    }
}
