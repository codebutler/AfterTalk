// LaserWriterUtilityService+Demo.swift
// AfterTalkGUI
//
// A made-up LaserWriter for screenshots.

import Foundation
import PAPProtocol

extension LaserWriterUtilityService {
    /// Seed realistic LaserWriter diagnostics & 35 resident PostScript fonts for offline
    /// headless screenshot capture QA.
    func seedDemoState(printerName: String = "LaserWriter 16/600 PS", address: String = "65280.128.251") {
        let profile = PostScriptPrinterProfile.laserWriter16_600PS
        diagnostics = LaserWriterDiagnostics(
            product: profile.product,
            version: profile.version,
            revision: profile.revision,
            languageLevel: profile.languageLevel,
            pageCount: 14_826,
            vmTotalBytes: 16_777_216,
            vmUsedBytes: 4_194_304,
            vmSaveLevel: 0,
            doStartPage: false,
            printerName: printerName,
            papStatus: "status: idle",
            rawOutput: ""
        )
        fonts = profile.fonts
        doStartPageToggle = false
        activePrinterAddress = address
        consoleOutput = "(LaserWriter 16/600 PS)\n14826\n16777216\n4194304\n0"
        consoleHasError = false
        errorMessage = ""
        statusMessage = "Queried \(printerName) (\(profile.fonts.count) fonts)."
    }
}
