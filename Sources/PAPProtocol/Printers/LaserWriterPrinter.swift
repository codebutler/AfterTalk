// LaserWriterPrinter.swift
// PAPProtocol
//
// PostScript LaserWriters, as printers and as virtual ones.
//
// References:
// - Inside AppleTalk, Second Edition (1990), Chapter 14: PostScript printers on AppleTalk (pp. 14-7 to 14-12).
// - `LaserWriter 8` v8.5.1 `STR -4096`: the NBP type. `PrintingLib` `STR# 1013`: the status texts.

extension ClassicPrinterType {
    /// Every printer that knows PostScript, from any maker.
    public static let laserWriter = ClassicPrinterType(
        token: "laserwriter", otherTokens: ["lw", "postscript", "ps"],
        displayName: "LaserWriter",
        nbpType: "LaserWriter", recognizedNBPTypes: ["LaserWriter_CSCP"],
        kind: .laser, pagesPerMinute: 8, offersColor: false,
        jobFormat: .postScript,
        virtual: VirtualPrinter(
            name: "AfterTalk LaserWriter", socket: PAPConstants.defaultSLSSocket, fileExtension: "ps",
            busyStatus: "status: busy; source: AppleTalk", queries: .postScript
        )
    )
}
