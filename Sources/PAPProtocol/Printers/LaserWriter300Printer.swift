// LaserWriter300Printer.swift
// PAPProtocol
//
// The LaserWriters without PostScript, which only a Mac can share. ``StyleWriterPrinterDriver`` prints to them.
//
// References:
// - `LaserWriter 300` 1.2 on System 7.5.5 (`docs/reverse-engineering/05-printers.md` §4.5).

import Foundation

extension ClassicPrinterType {
    /// Personal LaserWriter LS and 300, and LaserWriter Select 300.
    public static let laserWriter300 = ClassicPrinterType(
        token: "lw300",
        otherTokens: [
            "laserwriter300", "laserwriterls", "laserwriterselect300", "lwselect300", "personallaserwriter300",
            "personallaserwriterls",
        ],
        displayName: "LaserWriter 300",
        nbpType: "LWSelect300",
        kind: .laser, offersColor: false, transport: "adspGrayShare",
        jobFormat: .printFile(.laserWriter300)
    )
}

extension StyleWriterPrintFile.Model {
    /// The pages of `LaserWriter 300` 1.2, 300 dots per inch. Black only.
    public static let laserWriter300 = Self(
        name: "LaserWriter 300",
        pageWidth: StyleWriterPrintFile.pageWidth, pageHeight: 762,
        paper: [-14, -17, 777, 594], paperDots: [-61, -74, 3237, 2475],
        dpi: 300, colorDPI: nil, pixelStep: 25, bandHeight: 50, // 6 points
        mark: .init(offset: 24, bytes: [0x2A, 0x02]), // wDev
        driverName: "LaserWriter 300", driverNBPType: "LWSelect300",
        printRecord: { StyleWriterPrintFile.applePrintRecord(for: $0, device: 0x2A02, bands: [0, 0x0101]) }
    )
}
