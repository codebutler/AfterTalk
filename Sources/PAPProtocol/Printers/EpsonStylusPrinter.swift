// EpsonStylusPrinter.swift
// PAPProtocol
//
// EPSON Stylus printers that are on the network themselves. ``ESCP2Encoder`` makes their data.
//
// References:
// - *AXIS OfficeBasic User's Manual*, "Choosing a Printer": the NBP type, next to `DeskWriter` for HP inkjets.

import Foundation

extension ClassicPrinterType {
    /// EPSON Stylus with a LocalTalk card or behind a print server. Takes ESC/P 2.
    ///
    /// AfterTalk can't pretend to be one: it can't read ESC/P 2, and what EPSON's Mac driver asks the printer before
    /// it prints is unknown.
    public static let epsonStylus = ClassicPrinterType(
        token: "epson", otherTokens: ["epsonstylus", "epsonlq2", "escp2"],
        displayName: "EPSON Stylus",
        nbpType: "EPSONLQ2",
        kind: .inkjet,
        // 9 points above and 40 below are out of reach (`model_0.xml`, Stylus Color, Gutenprint 5.3.4).
        jobFormat: .raster(RasterPrinterFormat(
            width: ESCP2Encoder.printableWidth, height: 10 * ESCP2Encoder.dpi, dpi: ESCP2Encoder.dpi,
            bandHeight: ESCP2Encoder.bandHeight, sheetEdges: { _ in ESCP2Encoder.dpi * (9 + 40) / 72 },
            text: { ESCP2Encoder.encodeText($0) },
            page: { page, color, _ in ESCP2Encoder.encodeImage(page, color: color) }
        ))
    )
}
