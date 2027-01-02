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

    /// The 4100 holds a black or a color cartridge, so color must never ask for black ink.
    @Test("A picture has one ink, or three in color, at 300 dpi", arguments: [false, true])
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
            #expect(job.starts(with: Data("\u{1B}E\u{1B}&l0L\u{1B}*p0Y\u{1B}*t300R".utf8)))
            #expect(job.range(of: Data("\u{1B}*r\(color ? -3 : 1)U".utf8)) != nil)
            #expect(job.suffix(3) == Data("\u{0C}\u{1B}E".utf8))

            // One inch by half an inch: count the dots, wherever the decoder puts the margin.
            let pages = PCL3Decoder().decode(job).pages
            #expect(pages.count == 1)
            let printed = try #require(pages.first)
            #expect(printed.dpiX == 300)
            let redInk = RasterColor.multiply(paper: .magenta, ink: .yellow)
            let mixedBlack = RasterColor.multiply(paper: redInk, ink: .cyan)
            var black = 0, red = 0
            for y in 0..<printed.height {
                for x in 0..<printed.width {
                    let dot = printed.pixel(x: x, y: y)
                    if dot == (color ? mixedBlack : .black) { black += 1 }
                    if dot == redInk { red += 1 }
                }
            }
            // Without color, the red half becomes a pattern of black dots.
            #expect(color ? black == 150 * 150 : black > 150 * 150)
            #expect(red == (color ? 150 * 150 : 0))
        }
    }
}
