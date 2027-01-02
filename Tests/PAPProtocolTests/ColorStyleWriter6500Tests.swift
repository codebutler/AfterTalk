// ColorStyleWriter6500Tests.swift
// PAPProtocolTests
//
// Printing to a Color StyleWriter 6500: its name type, and the start and the picture of a job.

import Foundation
import TestSupport
import Testing
import Utilities

@testable import PAPProtocol

@Suite("Color StyleWriter 6500")
struct ColorStyleWriter6500Tests {
    @Test("It is found as ColorStyleWriter6000, and AfterTalk can print to it but not pretend to be one")
    func type() {
        #expect(ClassicPrinterType.from(nbpType: "ColorStyleWriter6000") == .colorStyleWriter6500)
        #expect(ClassicPrinterType.from(nbpType: "ColorStyleWriter2400") == .styleWriter)
        #expect(ClassicPrinterType.from(cliToken: "csw6500") == .colorStyleWriter6500)
        #expect(ClassicPrinterType.allSupportedNBPTypes.contains("ColorStyleWriter6000"))
        #expect(PrinterDrivers.driver(forNBPType: "ColorStyleWriter6000") is RasterPAPPrinterDriver)
        #expect(!ClassicPrinterType.hostable.contains(.colorStyleWriter6500))
    }

    @Test("A PostScript file is refused, not printed as its source code", arguments: [ClassicPrinterType.colorStyleWriter4500, .colorStyleWriter6500, .deskWriter])
    func postScript(_ printer: ClassicPrinterType) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).txt")
        try Data("%!PS-Adobe-3.0\nshowpage\n".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(throws: PrintBackendError.self) { try PrintOutputBackend.prepareJob(from: file, for: printer) }
    }

    @Test("A picture starts like a job of Apple's driver, and has four inks at 300 dpi", arguments: [false, true])
    func picture(_ color: Bool) async throws {
        try await onOwnThreads {
            var page = RasterPage(width: 72, height: 36, dpiX: 72, dpiY: 72)
            for y in 0..<36 {
                for x in 0..<72 { page.setPixel(x: x, y: y, color: x < 36 ? RasterColor(r: 255, g: 0, b: 0) : .pureBlack) }
            }
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
            try RasterPageEncoder.encodePNG(page).write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }

            let job = try PrintOutputBackend.prepareJob(from: file, for: .colorStyleWriter6500, colorMode: color)
            #expect(job.starts(with: Data("\u{1B}%-12345X@PJL ENTER LANGUAGE=PCL3GUI\n\u{1B}E\u{1B}&l1H\u{1B}&l0L\u{1B}*t300R".utf8)))
            #expect(job.range(of: Data("\u{1B}*r\(color ? -4 : 1)U".utf8)) != nil)
            #expect(job.suffix(12) == Data("\u{0C}\u{1B}E\u{1B}%-12345X".utf8))

            // One inch by half an inch, at the same size on paper: count the dots, wherever the decoder puts the margin.
            let start = try #require(job.range(of: Data("\u{1B}E".utf8))).lowerBound
            let pages = PCL3Decoder().decode(Data(job[start...].dropLast(9))).pages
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
        }
    }
}
