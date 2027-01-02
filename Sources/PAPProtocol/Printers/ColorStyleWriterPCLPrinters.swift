// ColorStyleWriterPCLPrinters.swift
// PAPProtocol
//
// The Color StyleWriters that HP made for Apple. They have a LocalTalk port and take PCL 3 over PAP.
//
// References:
// - `docs/reverse-engineering/05-printers.md` §3.3 and §3.5.
// - `pcl3` 3.3, `pclcap.c`: what the same DeskJets can't reach.

import Foundation

extension ClassicPrinterType {
    /// Apple Color StyleWriter 4100 and 4500, renamed HP DeskJets of the 600 series. Both have the same NBP type.
    public static let colorStyleWriter4500 = ClassicPrinterType(
        token: "csw4500",
        otherTokens: ["csw4100", "colorstylewriter4100", "colorstylewriter4500", "colorstylewriter4000"],
        displayName: "Color StyleWriter 4100/4500",
        nbpType: "ColorStyleWriter4000",
        // The 4100 may hold its black cartridge, the network doesn't say, and a page sent in three colors needs the other.
        kind: .inkjet, offersColor: false,
        // 0.04 inches above and 0.46 below are out of reach, and 0.13 more below in color (`hpdj6xx_and_8xx_sizes` and
        // `hpdj680c_sizes`).
        jobFormat: .raster(RasterPrinterFormat(
            width: 2400, height: 3000, dpi: 300, sheetEdges: { color in 300 * (color ? 63 : 50) / 100 },
            text: { VintagePrinterEncoder.encodeTextForDeskWriter($0) },
            page: { VintagePrinterEncoder.encodeImageForColorStyleWriter4500($0, color: $1, paper: $2) }
        ))
    )

    /// Apple Color StyleWriter 6500, a renamed HP DeskJet of the 800 series.
    public static let colorStyleWriter6500 = ClassicPrinterType(
        token: "csw6500", otherTokens: ["colorstylewriter6500", "colorstylewriter6000"],
        displayName: "Color StyleWriter 6500",
        nbpType: "ColorStyleWriter6000",
        kind: .inkjet,
        // 1 mm above and 11.7 mm below are out of reach, together half an inch, as on the DeskJet 850C.
        jobFormat: .raster(RasterPrinterFormat(
            width: 2400, height: 3000, dpi: 300, sheetEdges: { _ in 300 / 2 },
            text: { VintagePrinterEncoder.encodeTextForDeskWriter($0) },
            page: { VintagePrinterEncoder.encodeImageForColorStyleWriter6500($0, color: $1, paper: $2) }
        ))
    )
}
