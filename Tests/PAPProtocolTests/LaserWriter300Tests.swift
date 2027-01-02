// LaserWriter300Tests.swift
// PAPProtocolTests
//
// Printing to a LaserWriter 300 that a Mac shares.

import Foundation
import TestSupport
import Testing
import ClassicMacFormats
@testable import AppleTalkCore
@testable import PAPProtocol

@Suite("LaserWriter 300")
struct LaserWriter300Tests {
    /// Two pages with a few shapes, as Apple's `LaserWriter 300` 1.2 sent them between two Macs with System 7.5.5.
    static let recorded = Data(base64Encoded: """
        AAEAAAFQAAAAAAACAAwAAABIAEgAAAAAAvoCQP/y/+8DCQJSKgIFKAP8AQAAAAEsASwAAAAADGcJYAABAQAAZAAAAQEAAQAAAAAAAScP
        AAEAAQDYAjoAAAAAAAAAAEAAAAAAAAAAAAAAAP/D/7YMpQmrAAgAAAAAAAEAAAAAAAAAAAAAAAAAAAAoAAAAAAL6AkAAEQL/DAD/////
        AAAAAAAAAAACQAAAAvoAAAAAAAAAoQDUAAIAAAABAAoAAAAAAtACQAAwAGQAMgCMAJYAMQDIADIA8ACWAFABLAAyAVQAlgAiAZAAMmQo
        AP8AAACEAAAAAAAoAAAAAAL6AkAAEQL/DAD/////AAAAAAAAAAACQAAAAvoAAAAAAAAAoQDUAAIAAAAwAGT98gCM/lYAMQDI/fIA8P5W
        AFABLP3yAVT+VgAiAZD98mQoAP8AAADw
        """, options: .ignoreUnknownCharacters)!

    @Test("It is found as LWSelect300, has its own driver, and AfterTalk can't pretend to be one")
    func type() throws {
        #expect(ClassicPrinterType.from(nbpType: "LWSelect300") == .laserWriter300)
        #expect(ClassicPrinterType.from(cliToken: "lw300") == .laserWriter300)
        #expect(ClassicPrinterType.allSupportedNBPTypes.contains("LWSelect300"))
        #expect(PrinterDrivers.driver(forNBPType: "LWSelect300") is StyleWriterPrinterDriver)
        #expect(!ClassicPrinterType.hostable.contains(.laserWriter300))
    }

    @Test("A file from Apple's driver can be read and written again")
    func recordedFile() throws {
        let file = try #require(StyleWriterPrintFile(dataFork: Self.recorded))
        #expect(file.model == .laserWriter300)
        #expect(file.pages.count == 2)
        // The driver leaves the address of the application's idle procedure in the print record.
        var expected = Self.recorded
        expected.replaceSubrange((12 + 70)..<(12 + 74), with: Data(count: 4))
        #expect(file.dataFork() == expected)
    }

    @Test("A job names Apple's driver and its creator")
    func resources() throws {
        var file = StyleWriterPrintFile(for: .laserWriter300)
        try file.appendText("Hello")
        let forks = try #require(StyleWriterPrintFile.forks(of: file.job(title: "Letter")))
        let name = ResourceFork.getResource(from: forks.resources, type: "PREC", id: 124).map { Data($0) }
        #expect(name == Data([15]) + Data("LaserWriter 300".utf8))
        let application = try #require(ResourceFork.getResource(from: forks.resources, type: "PREC", id: 126).map { Data($0) })
        #expect(application.dropFirst(8).prefix(4) == Data("LWL2".utf8))
    }

    @Test("An image becomes black dots at 300 dpi, also in color, and its pieces meet", arguments: [false, true])
    func image(color: Bool) async throws {
        try await onOwnThreads {
            // A black frame of 102 x 90 points: 425 x 375 dots, in pieces of 50 rows. All edges are on whole dots.
            var image = RasterPage(width: 102, height: 90, dpiX: 72, dpiY: 72)
            for y in 0..<90 {
                for x in 0..<102 { image.setPixel(x: x, y: y, color: (24..<78).contains(x) && (18..<72).contains(y) ? .white : .pureBlack) }
            }
            var file = StyleWriterPrintFile(for: .laserWriter300)
            try file.appendImage(image, isSheet: false, color: color)
            let bytes = [UInt8](file.pages[0])
            #expect(Data(bytes).range(of: Data([0x00, 0x9A, 0x00, 0x00, 0x00, 0xFF])) == nil, "no color pixels")
            let picture = try #require(MacPICTDecoder.decode(file.pages[0]))
            #expect((picture.width, picture.height) == (576, 762))
            for y in 0..<110 {
                for x in 0..<110 {
                    let isBlack = picture.rgba[(y * picture.width + x) * 4] < 128
                    let isInk = x < 102 && y < 90 && !((24..<78).contains(x) && (18..<72).contains(y))
                    #expect(isBlack == isInk, "\(x), \(y)")
                }
            }
        }
    }

    /// The printable area on a US Letter sheet, in dots: columns, then rows.
    @Test("A sheet loses exactly the margins that the printer can't reach", arguments: [
        (StyleWriterPrintFile.Model.laserWriter300, 300, 74..<2474, 61..<3236), (.styleWriter, 360, 89..<2969, 99..<3859),
    ])
    func sheetEdges(_ model: StyleWriterPrintFile.Model, _ dpi: Int, _ columns: Range<Int>, _ rows: Range<Int>) async throws {
        try await onOwnThreads {
            // Black outside of these dots. They are as many as the page has, so a page that is off by one dot has ink.
            #expect(columns.count == 576 * dpi / 72 && rows.count == model.pageHeight * dpi / 72)
            var sheet = RasterPage(width: dpi * 17 / 2, height: dpi * 11, dpiX: dpi, dpiY: dpi)
            for y in 0..<sheet.height {
                for x in 0..<sheet.width where !rows.contains(y) || !columns.contains(x) {
                    sheet.setPixel(x: x, y: y, color: .pureBlack)
                }
            }
            var file = StyleWriterPrintFile(for: model)
            try file.appendImage(sheet, isSheet: true, color: false)
            #expect(file.pages[0].count < 100, "a page without ink")
        }
    }

    @Test("A saved StyleWriter job prints on a LaserWriter 300, and the other way round")
    func adapted() throws {
        var file = StyleWriterPrintFile()
        try file.appendText("Hello")
        let job = try #require(StyleWriterPrintFile.forks(of: file.job(title: "Letter")))
        let laser = StyleWriterPrintFile.forks(job, for: StyleWriterPrintFile.Model.laserWriter300.driver)
        #expect(laser.data.dropFirst(12).prefix(120) == StyleWriterPrintFile.Model.laserWriter300.record)
        #expect(StyleWriterPrintFile(dataFork: laser.data)?.pages == file.pages)
        #expect(StyleWriterPrintFile.names(inResourceFork: laser.resources).title == "Letter")

        let back = StyleWriterPrintFile.forks(laser, for: StyleWriterPrintFile.Model.styleWriter.driver)
        #expect(back.data == job.data)
    }
}
