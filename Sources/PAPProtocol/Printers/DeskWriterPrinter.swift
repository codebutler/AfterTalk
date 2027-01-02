// DeskWriterPrinter.swift
// PAPProtocol
//
// The HP DeskWriter, as a printer and as a virtual one.
//
// References:
// - `DW 3.1 (AppleTalk)` (`PRER`/`ZAM `): `STR -4096` has the NBP type, `PDEF 100` reads the status
//   (`docs/reverse-engineering/05-printers.md`).

import Foundation

extension ClassicPrinterType {
    /// HP DeskWriter, the DeskJet for Macs. Takes PCL 3.
    public static let deskWriter = ClassicPrinterType(
        token: "deskwriter", otherTokens: ["dw", "pcl", "pcl3"],
        displayName: "DeskWriter",
        chooserName: "HP DeskWriter",
        nbpType: "DeskWriter",
        kind: .inkjet,
        // 0.1 inches above and 0.57 below are out of reach, as on the DeskJet (`hpdj500_sizes` in `pclcap.c`, `pcl3` 3.3).
        jobFormat: .raster(RasterPrinterFormat(
            width: 1200, height: 1500, dpi: 150, sheetEdges: { _ in 150 * 67 / 100 + 1 },
            text: { VintagePrinterEncoder.encodeTextForDeskWriter($0) },
            page: {
                VintagePrinterEncoder.encodeImageForDeskWriter(
                    $0, colorMode: $1 ? .cmy : .monochrome, compression: .tiffPackBits, dpi: 150,
                    setup: VintagePrinterEncoder.pageSetup($2)
                )
            }
        )),
        virtual: VirtualPrinter(
            name: "AfterTalk DeskWriter", socket: 248, fileExtension: "pcl",
            // No space and a CR: `PDEF 100` `FUN_00000b3c` reads up to the CR, and `FUN_00000dfc` compares the first
            // letter after the colon.
            idleStatus: "status:idle\r", busyStatus: "status:busy\r", queries: .deskWriter,
            decode: { data, _, onPage in (try PCL3Decoder().decode(data, limits: .streaming, onPage: onPage).isTruncated, nil) }
        )
    )
}
