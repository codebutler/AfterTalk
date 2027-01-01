// ScreenshotCapture+Services.swift
// AfterTalkGUI
//
// Service settings & utility capture sequences (LPR Printing, Retro Proxy, MacIP, Time, Router, TashTalk, Linux FUSE).

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import AfterTalkClient
import SwiftImGui
import CImGui
import AFPProtocol
import AFPServer
import AppleTalkCore
import AppleTalkRouter
import RetroProxy
import ClassicMacArchives
import PAPProtocol
import AirPrintBridge
import Utilities

extension ScreenshotCapture {
    static func runAirPrintCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showMainWindow = false
        appState.appearance.selectScheme(10, persist: false) // Classic Mac OS 9 Lavender
        await waitFrames(250)

        let printing = appState.printSharingService
        let outDir = "/Users/Shared/AfterTalk Prints"

        printing.printerName = "AfterTalk"
        printing.selectedInterface = LToUDPConstants.interfaceString()
        printing.destinationKind = PrintDestinationKind.savePDF.rawValue
        printing.outputDirectory = outDir
        printing.enableLaserWriter = true
        printing.enableImageWriterII = true
        printing.enableImageWriterLQ = true
        printing.enableDeskWriter = true
        printing.enableStyleWriter = false
        printing.imageWriterGreenBar = true
        printing.enableLPR = true
        printing.lprPort = "1515"
        printing.isRunning = true
        printing.boundInterface = LToUDPConstants.interfaceString()
        printing.boundAddress = "65280.1"
        printing.boundLPRAddress = "192.168.1.42:1515"
        printing.activePrinterSummary = "LaserWriter, ImageWriter II, ImageWriter LQ, DeskWriter"

        printing.enableAirPrintBridge = true
        printing.airPrintBindHost = "0.0.0.0"
        printing.airPrintPort = "8631"
        printing.airPrintEnableBonjour = true
        printing.airPrintInterface = LToUDPConstants.interfaceString()
        printing.airPrintZone = "*"
        printing.airPrintPrinters = [
            AirPrintBridgedPrinterConfig(
                displayName: "LaserWriter 16/600 PS",
                appleTalkTarget: "LaserWriter 16/600 PS:LaserWriter",
                printerType: .laserWriter,
                zone: "*",
                address: "65280.42.251",
                colorSupported: false,
                enabled: true
            ),
            AirPrintBridgedPrinterConfig(
                displayName: "Color ImageWriter II",
                appleTalkTarget: "Color ImageWriter II:ImageWriter",
                printerType: .imageWriterII,
                zone: "*",
                address: "65280.43.250",
                colorSupported: true,
                enabled: true
            ),
            AirPrintBridgedPrinterConfig(
                displayName: "HP DeskWriter 660C",
                appleTalkTarget: "HP DeskWriter 660C:DeskWriter",
                printerType: .deskWriter,
                zone: "*",
                address: "65280.44.248",
                colorSupported: true,
                enabled: true
            ),
            AirPrintBridgedPrinterConfig(
                displayName: "ImageWriter LQ",
                appleTalkTarget: "ImageWriter LQ:LQ",
                printerType: .imageWriterLQ,
                zone: "*",
                address: "65280.45.249",
                colorSupported: false,
                enabled: false
            ),
        ]
        printing.selectedAirPrintPrinterIndex = 0
        printing.isAirPrintRunning = true
        printing.airPrintBoundPort = 8631
        printing.airPrintBoundAddress = "192.168.1.42:8631"
        printing.airPrintStatusMessage = "Listening on 192.168.1.42:8631, 3 printers, Bonjour _ipp._tcp"

        printing.receivedJobs = [
            ReceivedPrintJobRecord(
                id: UUID(),
                title: "Boarding Pass",
                fromAddress: "192.168.1.73",
                byteCount: 184_320,
                receivedAt: Date().addingTimeInterval(-18),
                format: "Forwarded",
                detail: "image/urf (1p) -> PostScript -> LaserWriter 16/600 PS",
                outputPath: nil,
                transport: .airPrint,
                printerType: .laserWriter,
                userHost: "iPhone",
                queue: "LaserWriter 16/600 PS"
            ),
            ReceivedPrintJobRecord(
                id: UUID(),
                title: "Birthday Banner",
                fromAddress: "192.168.1.91",
                byteCount: 62_464,
                receivedAt: Date().addingTimeInterval(-95),
                format: "Forwarded",
                detail: "application/pdf (1p) -> ImageWriter II Color -> Color ImageWriter II",
                outputPath: nil,
                transport: .airPrint,
                printerType: .imageWriterII,
                userHost: "iPad Pro",
                queue: "Color ImageWriter II"
            ),
            ReceivedPrintJobRecord(
                id: UUID(),
                title: "Quarterly Report",
                fromAddress: "192.168.1.88",
                byteCount: 24_576,
                receivedAt: Date().addingTimeInterval(-180),
                format: "PDF",
                detail: "Saved Quarterly Report.pdf",
                outputPath: "\(outDir)/Quarterly Report.pdf",
                transport: .lpr,
                printerType: .laserWriter,
                userHost: "alex@mac9",
                queue: "laserwriter"
            ),
            ReceivedPrintJobRecord(
                id: UUID(),
                title: "Recipe Card",
                fromAddress: "192.168.1.50",
                byteCount: 95_232,
                receivedAt: Date().addingTimeInterval(-290),
                format: "Forwarded",
                detail: "image/pwg-raster (1p) -> DeskWriter Color -> HP DeskWriter 660C",
                outputPath: nil,
                transport: .airPrint,
                printerType: .deskWriter,
                userHost: "MacBook Pro",
                queue: "HP DeskWriter 660C"
            ),
            ReceivedPrintJobRecord(
                id: UUID(),
                title: "ClarisWorks Flyer",
                fromAddress: "65280.142",
                byteCount: 28_672,
                receivedAt: Date().addingTimeInterval(-420),
                format: "PDF",
                detail: "Saved ClarisWorks Flyer.pdf",
                outputPath: "\(outDir)/ClarisWorks Flyer.pdf",
                transport: .pap,
                printerType: .laserWriter
            ),
        ]
        printing.selectedJobIndex = 0

        let fm = FileManager.default
        let lightDir = outputDir.appendingPathComponent("light", isDirectory: true)
        let darkDir = outputDir.appendingPathComponent("dark", isDirectory: true)
        try? fm.createDirectory(at: lightDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: darkDir, withIntermediateDirectories: true)

        for (mode, themeDir) in [(AppearanceMode.light, lightDir), (AppearanceMode.dark, darkDir)] {
            appState.appearance.modeOverride = mode
            appState.appearance.applyMode()
            await waitFrames(250)

            // 1. Settings -> Printing -> Virtual Printers tab
            appState.showPrinters = false
            printing.selectedSettingsTab = 0
            appState.selectedSettingsTab = 3
            appState.showSettings = true
            SetWindowFocus.now(AfterTalkWindowID.settings)
            await waitFrames(300)
            await snap("printing.png", in: themeDir, focusedOnly: true)

            // 2. Settings -> Printing -> AirPrint Bridge tab
            printing.selectedSettingsTab = 1
            SetWindowFocus.now(AfterTalkWindowID.settings)
            await waitFrames(300)
            await snap("printing-airprint.png", in: themeDir, focusedOnly: true)

            // 3. Printing Activity window showing Virtual Printers + AirPrint Bridge + jobs
            appState.showSettings = false
            appState.showPrinters = true
            SetWindowFocus.now(AfterTalkWindowID.printers)
            await waitFrames(300)
            await snap("printing-activity.png", in: themeDir, focusedOnly: true)
        }

        appState.showPrinters = false
        appState.showSettings = false
        await waitFrames(150)
        Application.quit()
    }

    static func runPrintersConsistencyCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showMainWindow = false
        appState.appearance.selectScheme(10, persist: false) // Classic Mac OS 9 Lavender
        await waitFrames(250)

        let printing = appState.printSharingService
        let savedName = printing.printerName
        let savedIface = printing.selectedInterface
        let savedDest = printing.destinationKind
        let savedOutDir = printing.outputDirectory
        let savedLW = printing.enableLaserWriter
        let savedIW2 = printing.enableImageWriterII
        let savedIWLQ = printing.enableImageWriterLQ
        let savedDW = printing.enableDeskWriter
        let savedSW = printing.enableStyleWriter
        let savedGreenBar = printing.imageWriterGreenBar
        let savedEnableLPR = printing.enableLPR
        let savedLPRPort = printing.lprPort
        let savedRunning = printing.isRunning
        let savedBoundIface = printing.boundInterface
        let savedBoundAddr = printing.boundAddress
        let savedBoundLPR = printing.boundLPRAddress
        let savedSummary = printing.activePrinterSummary
        let savedJobs = printing.receivedJobs
        let savedIdx = printing.selectedJobIndex

        let savedMacIPName = appState.macIPGatewayService.gatewayName
        let savedMacIPIface = appState.macIPGatewayService.selectedInterface
        let savedMacIPSubnet = appState.macIPGatewayService.subnetCIDR
        let savedMacIPDNS = appState.macIPGatewayService.dnsServer

        let outDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads")
            .appendingPathComponent("AfterTalk Prints")
            .path

        printing.printerName = "AfterTalk"
        printing.selectedInterface = LToUDPConstants.interfaceString()
        printing.destinationKind = PrintDestinationKind.savePDF.rawValue
        printing.outputDirectory = outDir
        printing.enableLaserWriter = true
        printing.enableImageWriterII = true
        printing.enableImageWriterLQ = true
        printing.enableDeskWriter = true
        printing.enableStyleWriter = false
        printing.imageWriterGreenBar = true
        printing.enableLPR = true
        printing.lprPort = "1515"
        printing.isRunning = true
        printing.boundInterface = LToUDPConstants.interfaceString()
        printing.boundAddress = "65280.1"
        printing.boundLPRAddress = "192.168.1.42:1515"
        printing.activePrinterSummary = "LaserWriter, ImageWriter II, ImageWriter LQ, DeskWriter"
        printing.receivedJobs = [
            ReceivedPrintJobRecord(
                id: UUID(),
                title: "Quarterly Report",
                fromAddress: "192.168.1.88",
                byteCount: 24_576,
                receivedAt: Date().addingTimeInterval(-35),
                format: "PDF",
                detail: "Saved Quarterly Report.pdf",
                outputPath: "\(outDir)/Quarterly Report.pdf",
                transport: .lpr,
                printerType: .laserWriter,
                userHost: "eric@mac9",
                queue: "laserwriter"
            ),
            ReceivedPrintJobRecord(
                id: UUID(),
                title: "MacWrite Banner",
                fromAddress: "65280.42",
                byteCount: 14_208,
                receivedAt: Date().addingTimeInterval(-140),
                format: "PDF",
                detail: "Saved MacWrite Banner.pdf",
                outputPath: "\(outDir)/MacWrite Banner.pdf",
                transport: .pap,
                printerType: .imageWriterII
            ),
            ReceivedPrintJobRecord(
                id: UUID(),
                title: "Color Chart",
                fromAddress: "65280.88",
                byteCount: 48_640,
                receivedAt: Date().addingTimeInterval(-320),
                format: "PDF",
                detail: "Saved Color Chart.pdf",
                outputPath: "\(outDir)/Color Chart.pdf",
                transport: .pap,
                printerType: .deskWriter
            ),
            ReceivedPrintJobRecord(
                id: UUID(),
                title: "Newsletter Draft",
                fromAddress: "65280.19",
                byteCount: 31_744,
                receivedAt: Date().addingTimeInterval(-610),
                format: "PNG",
                detail: "Saved Newsletter Draft.png",
                outputPath: "\(outDir)/Newsletter Draft.png",
                transport: .pap,
                printerType: .imageWriterLQ
            ),
            ReceivedPrintJobRecord(
                id: UUID(),
                title: "SimpleText Notes",
                fromAddress: "65280.142",
                byteCount: 8_192,
                receivedAt: Date().addingTimeInterval(-940),
                format: "PDF",
                detail: "Saved SimpleText Notes.pdf",
                outputPath: "\(outDir)/SimpleText Notes.pdf",
                transport: .pap,
                printerType: .laserWriter
            ),
        ]
        printing.selectedJobIndex = 0

        // 1. Compact Toolbar showing the Printers icon button
        appState.setMainWindowCompact(true, persist: false)
        appState.showMainWindow = true
        SetWindowFocus.now(AfterTalkWindowID.main)
        await waitFrames(350)
        await snap("01-toolbar-printers.png", in: outputDir, focusedOnly: true)
        appState.showMainWindow = false

        // 2. Dedicated Printers window populated with sample print jobs
        appState.showPrinters = true
        SetWindowFocus.now(AfterTalkWindowID.printers)
        await waitFrames(350)
        await snap("02-printers-window.png", in: outputDir, focusedOnly: true)
        appState.showPrinters = false

        // 3. Cleaned-up Settings -> Printing (with Show Printers... button)
        appState.selectedSettingsTab = 3
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(350)
        await snap("03-settings-printing.png", in: outputDir, focusedOnly: true)

        // 4. Cleaned-up Settings -> MacIP (with Show MacIP Leases... button)
        appState.macIPGatewayService.seedDemo(interface: LToUDPConstants.interfaceString())
        appState.selectedSettingsTab = 4
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(350)
        await snap("04-settings-macip.png", in: outputDir, focusedOnly: true)

        // Restore persisted state
        appState.showSettings = false
        appState.macIPGatewayService.clearDemo()
        appState.macIPGatewayService.gatewayName = savedMacIPName
        appState.macIPGatewayService.selectedInterface = savedMacIPIface
        appState.macIPGatewayService.subnetCIDR = savedMacIPSubnet
        appState.macIPGatewayService.dnsServer = savedMacIPDNS

        printing.printerName = savedName
        printing.selectedInterface = savedIface
        printing.destinationKind = savedDest
        printing.outputDirectory = savedOutDir
        printing.enableLaserWriter = savedLW
        printing.enableImageWriterII = savedIW2
        printing.enableImageWriterLQ = savedIWLQ
        printing.enableDeskWriter = savedDW
        printing.enableStyleWriter = savedSW
        printing.imageWriterGreenBar = savedGreenBar
        printing.enableLPR = savedEnableLPR
        printing.lprPort = savedLPRPort
        printing.isRunning = savedRunning
        printing.boundInterface = savedBoundIface
        printing.boundAddress = savedBoundAddr
        printing.boundLPRAddress = savedBoundLPR
        printing.activePrinterSummary = savedSummary
        printing.receivedJobs = savedJobs
        printing.selectedJobIndex = savedIdx
        await waitFrames(150)
        Application.quit()
    }

    static func runClassicPrintersCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showMainWindow = false
        appState.appearance.selectScheme(10, persist: false) // Classic Mac OS 9 Lavender
        await waitFrames(250)

        let printing = appState.printSharingService
        let savedName = printing.printerName
        let savedIface = printing.selectedInterface
        let savedDest = printing.destinationKind
        let savedOutDir = printing.outputDirectory
        let savedLW = printing.enableLaserWriter
        let savedIW2 = printing.enableImageWriterII
        let savedIWLQ = printing.enableImageWriterLQ
        let savedDW = printing.enableDeskWriter
        let savedSW = printing.enableStyleWriter
        let savedGreenBar = printing.imageWriterGreenBar
        let savedEnableLPR = printing.enableLPR
        let savedLPRPort = printing.lprPort
        let savedRunning = printing.isRunning
        let savedBoundLPR = printing.boundLPRAddress
        let savedSummary = printing.activePrinterSummary
        let savedJobs = printing.receivedJobs
        let savedIdx = printing.selectedJobIndex

        // 1. Settings -> Printing (Off, multi-printer selection + green-bar toggle visible)
        printing.printerName = "AfterTalk"
        printing.selectedInterface = LToUDPConstants.interfaceString()
        printing.destinationKind = PrintDestinationKind.savePDF.rawValue
        printing.outputDirectory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads")
            .appendingPathComponent("AfterTalk Prints")
            .path
        printing.enableLaserWriter = true
        printing.enableImageWriterII = true
        printing.enableImageWriterLQ = true
        printing.enableDeskWriter = true
        printing.enableStyleWriter = false
        printing.imageWriterGreenBar = true
        printing.enableLPR = false
        printing.lprPort = "515"
        printing.isRunning = false
        printing.boundLPRAddress = ""
        printing.activePrinterSummary = ""
        printing.receivedJobs = []
        printing.selectedJobIndex = -1
        appState.selectedSettingsTab = 3
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(350)
        await snap("classic-printers-settings-off.png", in: outputDir, focusedOnly: true)

        // 2. Settings -> Printing (Active multi-printer with mixed Recent Print Jobs)
        printing.enableStyleWriter = true
        printing.isRunning = true
        printing.activePrinterSummary = "LaserWriter, ImageWriter II, ImageWriter LQ, DeskWriter, Color StyleWriter"
        printing.receivedJobs = [
            ReceivedPrintJobRecord(
                id: UUID(),
                title: "MacWrite Banner",
                fromAddress: "65280.42",
                byteCount: 14_208,
                receivedAt: Date().addingTimeInterval(-45),
                format: "PDF",
                detail: "Saved MacWrite Banner-20261225-201000.pdf",
                outputPath: nil,
                transport: .pap,
                printerType: .imageWriterII
            ),
            ReceivedPrintJobRecord(
                id: UUID(),
                title: "Color Chart",
                fromAddress: "65280.88",
                byteCount: 48_640,
                receivedAt: Date().addingTimeInterval(-180),
                format: "PDF",
                detail: "Saved Color Chart-20261225-200745.pdf",
                outputPath: nil,
                transport: .pap,
                printerType: .deskWriter
            ),
            ReceivedPrintJobRecord(
                id: UUID(),
                title: "Newsletter Draft",
                fromAddress: "65280.19",
                byteCount: 31_744,
                receivedAt: Date().addingTimeInterval(-360),
                format: "PNG",
                detail: "Saved Newsletter Draft-20261225-200412.png",
                outputPath: nil,
                transport: .pap,
                printerType: .imageWriterLQ
            ),
            ReceivedPrintJobRecord(
                id: UUID(),
                title: "Quarterly Report",
                fromAddress: "65280.142",
                byteCount: 24_576,
                receivedAt: Date().addingTimeInterval(-720),
                format: "PDF",
                detail: "Saved Quarterly Report-20261225-195800.pdf",
                outputPath: nil,
                transport: .pap,
                printerType: .laserWriter
            ),
        ]
        printing.selectedJobIndex = 0
        await waitFrames(300)
        await snap("classic-printers-settings-active.png", in: outputDir, focusedOnly: true)

        printing.printerName = savedName
        printing.selectedInterface = savedIface
        printing.destinationKind = savedDest
        printing.outputDirectory = savedOutDir
        printing.enableLaserWriter = savedLW
        printing.enableImageWriterII = savedIW2
        printing.enableImageWriterLQ = savedIWLQ
        printing.enableDeskWriter = savedDW
        printing.enableStyleWriter = savedSW
        printing.imageWriterGreenBar = savedGreenBar
        printing.enableLPR = savedEnableLPR
        printing.lprPort = savedLPRPort
        printing.isRunning = savedRunning
        printing.boundLPRAddress = savedBoundLPR
        printing.activePrinterSummary = savedSummary
        printing.receivedJobs = savedJobs
        printing.selectedJobIndex = savedIdx
        appState.showSettings = false
        await waitFrames(150)
        Application.quit()
    }

    static func runLPRPrintingCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showMainWindow = false
        appState.appearance.selectScheme(10, persist: false)
        await waitFrames(250)

        let printing = appState.printSharingService
        let savedName = printing.printerName
        let savedIface = printing.selectedInterface
        let savedDest = printing.destinationKind
        let savedOutDir = printing.outputDirectory
        let savedEnableLPR = printing.enableLPR
        let savedLPRPort = printing.lprPort
        let savedRunning = printing.isRunning
        let savedBoundLPR = printing.boundLPRAddress
        let savedJobs = printing.receivedJobs
        let savedIdx = printing.selectedJobIndex

        // 1. Settings -> Printing (Off, LPR enabled on port 515 with privilege hint)
        printing.printerName = "AfterTalk LaserWriter"
        printing.selectedInterface = LToUDPConstants.interfaceString()
        printing.destinationKind = PrintDestinationKind.savePDF.rawValue
        printing.outputDirectory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads")
            .appendingPathComponent("AfterTalk Prints")
            .path
        printing.enableLPR = true
        printing.lprPort = "515"
        printing.isRunning = false
        printing.boundLPRAddress = ""
        printing.receivedJobs = []
        printing.selectedJobIndex = -1
        appState.selectedSettingsTab = 3
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(350)
        await snap("printing-lpr-settings-off.png", in: outputDir, focusedOnly: true)

        // 2. Settings -> Printing (Running on LPR + PAP with Recent Print Jobs showing LPR & PAP)
        printing.lprPort = "1515"
        printing.isRunning = true
        printing.boundLPRAddress = "192.168.1.42:1515"
        printing.receivedJobs = [
            ReceivedPrintJobRecord(
                id: UUID(),
                title: "Quarterly Report",
                fromAddress: "192.168.1.88",
                byteCount: 24_576,
                receivedAt: Date().addingTimeInterval(-90),
                format: "PDF",
                detail: "Saved Quarterly Report-20261225-152000.pdf",
                outputPath: nil,
                transport: .lpr,
                userHost: "eric@mac9",
                queue: "laserwriter"
            ),
            ReceivedPrintJobRecord(
                id: UUID(),
                title: "SimpleText Note",
                fromAddress: "65280.42",
                byteCount: 6_144,
                receivedAt: Date().addingTimeInterval(-420),
                format: "PDF",
                detail: "Saved SimpleText Note-20261225-151430.pdf",
                outputPath: nil,
                transport: .pap
            ),
        ]
        printing.selectedJobIndex = 0
        await waitFrames(300)
        await snap("printing-lpr-settings-active.png", in: outputDir, focusedOnly: true)

        printing.printerName = savedName
        printing.selectedInterface = savedIface
        printing.destinationKind = savedDest
        printing.outputDirectory = savedOutDir
        printing.enableLPR = savedEnableLPR
        printing.lprPort = savedLPRPort
        printing.isRunning = savedRunning
        printing.boundLPRAddress = savedBoundLPR
        printing.receivedJobs = savedJobs
        printing.selectedJobIndex = savedIdx
        appState.showSettings = false
        await waitFrames(150)
        Application.quit()
    }

    static func runProxyCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showMainWindow = false
        appState.appearance.selectScheme(10, persist: false)
        await waitFrames(250)

        // 1. Active Retro/Readability HTTP Proxy + TLS Bridge
        appState.retroProxyService.seedDemo(mode: .retro)
        appState.selectedSettingsTab = 6
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(450)
        await snap("proxy-settings-active.png", in: outputDir, focusedOnly: true)

        // 2. Wayback Machine Date-Pinning mode
        appState.retroProxyService.seedDemo(mode: .wayback)
        await waitFrames(300)
        await snap("proxy-settings-wayback.png", in: outputDir, focusedOnly: true)

        // 3. Dedicated Retro Proxy Log window
        appState.showSettings = false
        appState.retroProxyService.seedDemo(mode: .retro)
        appState.retroProxyService.logFilterIndex = 0
        appState.showRetroProxyLog = true
        SetWindowFocus.now(AfterTalkWindowID.retroProxyLog)
        await waitFrames(400)
        await snap("proxy-connection-log.png", in: outputDir, focusedOnly: true)
        appState.showRetroProxyLog = false

        // 3b. Dedicated Retro TLS Bridge view (HTTP proxy off, TLS bridge active with 5 rules)
        let savedEnableHTTP = appState.retroProxyService.enableHTTPProxy
        appState.retroProxyService.seedDemo(mode: .retro)
        appState.retroProxyService.enableHTTPProxy = false
        appState.retroProxyService.isHTTPRunning = false
        appState.retroProxyService.httpBoundPort = 0
        appState.retroProxyService.httpTotalBytes = 0
        appState.retroProxyService.enableTLSBridge = true
        appState.retroProxyService.isTLSRunning = true
        appState.retroProxyService.tlsRules = [
            TLSBridgePreset.ircLibera.makeRule(enabled: true),
            TLSBridgePreset.imaps.makeRule(enabled: true),
            TLSBridgePreset.pop3s.makeRule(enabled: true),
            TLSBridgePreset.smtpStartTLS.makeRule(enabled: true),
            TLSBridgePreset.nntps.makeRule(enabled: true),
        ]
        appState.retroProxyService.selectedRuleIndex = 3
        appState.retroProxyService.tlsActiveListeners = 5
        appState.retroProxyService.tlsActiveSessions = 3
        appState.retroProxyService.tlsTotalSessions = 14
        appState.retroProxyService.tlsTotalBytes = 528_384
        appState.selectedSettingsTab = 6
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(400)
        await snap("proxy-tls-bridge.png", in: outputDir, focusedOnly: true)
        appState.showSettings = false

        // 3c. Dedicated Proxy Activity window filtered to TLS Bridge sessions
        let now = Date()
        appState.retroProxyService.logEntries = [
            RetroProxyLogEntry(
                id: 4,
                timestamp: now.addingTimeInterval(-4),
                kind: .tlsBridge,
                clientAddress: "192.168.199.10",
                summary: "Libera.Chat IRC (:6667 -> irc.libera.chat:6697)",
                status: "TLS Connected",
                bytesTransferred: 18_420
            ),
            RetroProxyLogEntry(
                id: 3,
                timestamp: now.addingTimeInterval(-19),
                kind: .tlsBridge,
                clientAddress: "192.168.199.11",
                summary: "IMAPS Mail (:1143 -> imap.gmail.com:993)",
                status: "TLS Connected",
                bytesTransferred: 94_208
            ),
            RetroProxyLogEntry(
                id: 2,
                timestamp: now.addingTimeInterval(-47),
                kind: .tlsBridge,
                clientAddress: "192.168.199.11",
                summary: "SMTP STARTTLS (:1587 -> smtp.gmail.com:587)",
                status: "SMTP+TLS Connected",
                bytesTransferred: 6_144
            ),
            RetroProxyLogEntry(
                id: 1,
                timestamp: now.addingTimeInterval(-112),
                kind: .tlsBridge,
                clientAddress: "192.168.199.10",
                summary: "NNTPS (:1119 -> news.eternal-september.org:563)",
                status: "TLS Connected",
                bytesTransferred: 32_768
            ),
        ]
        appState.retroProxyService.logFilterIndex = 2
        appState.showRetroProxyLog = true
        SetWindowFocus.now(AfterTalkWindowID.retroProxyLog)
        await waitFrames(400)
        await snap("proxy-tls-activity.png", in: outputDir, focusedOnly: true)
        appState.showRetroProxyLog = false
        appState.retroProxyService.logFilterIndex = 0
        appState.retroProxyService.enableHTTPProxy = savedEnableHTTP

        // 4. Stopped / Idle state
        appState.retroProxyService.clearDemo()
        appState.retroProxyService.transformModeIndex = 0
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(300)
        await snap("proxy-settings-off.png", in: outputDir, focusedOnly: true)

        appState.showSettings = false
        await waitFrames(150)
        Application.quit()
    }
    static func runMacIPCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showMainWindow = false
        appState.appearance.selectScheme(10, persist: false)
        await waitFrames(250)

        let savedName = appState.macIPGatewayService.gatewayName
        let savedIface = appState.macIPGatewayService.selectedInterface
        let savedSubnet = appState.macIPGatewayService.subnetCIDR
        let savedDNS = appState.macIPGatewayService.dnsServer
        let savedProxyPort = appState.retroProxyService.httpPort
        appState.retroProxyService.httpPort = "\(RetroProxyDefaults.httpPort)"

        appState.macIPGatewayService.seedDemo(interface: LToUDPConstants.interfaceString())
        appState.selectedSettingsTab = 4
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(450)
        await snap("macip-settings-active.png", in: outputDir, focusedOnly: true)

        appState.macIPGatewayService.clearDemo()
        appState.macIPGatewayService.gatewayName = "AfterTalk MacIP"
        appState.macIPGatewayService.selectedInterface = LToUDPConstants.interfaceString()
        appState.macIPGatewayService.subnetCIDR = "192.168.199.0/24"
        appState.macIPGatewayService.dnsServer = "1.1.1.1"
        await waitFrames(300)
        await snap("macip-settings-off.png", in: outputDir, focusedOnly: true)

        appState.macIPGatewayService.gatewayName = savedName
        appState.macIPGatewayService.selectedInterface = savedIface
        appState.macIPGatewayService.subnetCIDR = savedSubnet
        appState.macIPGatewayService.dnsServer = savedDNS
        appState.retroProxyService.httpPort = savedProxyPort
        appState.showSettings = false
        await waitFrames(150)
        Application.quit()
    }

    static func runTimeCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showMainWindow = false
        appState.appearance.selectScheme(10, persist: false)
        await waitFrames(250)

        let savedName = appState.timeServerService.serverName
        let savedIface = appState.timeServerService.selectedInterface
        let savedPort = appState.timeServerService.sntpPortText
        let savedTZ = appState.timeServerService.timeZoneModeIndex
        let savedTL = appState.timeServerService.enableTimeLord
        let savedSNTP = appState.timeServerService.enableSNTP

        appState.timeServerService.seedDemo(interface: LToUDPConstants.interfaceString())
        appState.selectedSettingsTab = 5
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(450)
        await snap("time-settings-active.png", in: outputDir, focusedOnly: true)

        // Dedicated Time Activity monitor window
        appState.showSettings = false
        appState.timeServerService.activityFilterIndex = 0
        appState.showTimeActivity = true
        SetWindowFocus.now(AfterTalkWindowID.timeActivity)
        await waitFrames(350)
        await snap("time-activity.png", in: outputDir, focusedOnly: true)
        appState.showTimeActivity = false

        appState.timeServerService.clearDemo()
        appState.timeServerService.serverName = "AfterTalk"
        appState.timeServerService.selectedInterface = LToUDPConstants.interfaceString()
        appState.timeServerService.sntpPortText = "123"
        appState.timeServerService.timeZoneModeIndex = 0
        appState.timeServerService.enableTimeLord = true
        appState.timeServerService.enableSNTP = true
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(300)
        await snap("time-settings-off.png", in: outputDir, focusedOnly: true)

        appState.timeServerService.serverName = savedName
        appState.timeServerService.selectedInterface = savedIface
        appState.timeServerService.sntpPortText = savedPort
        appState.timeServerService.timeZoneModeIndex = savedTZ
        appState.timeServerService.enableTimeLord = savedTL
        appState.timeServerService.enableSNTP = savedSNTP
        appState.showSettings = false
        await waitFrames(150)
        Application.quit()
    }

    static func runRouterCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showMainWindow = false
        appState.appearance.selectScheme(10, persist: false)
        await waitFrames(250)

        let iface = appState.links.defaultInterface.isEmpty ? "en0" : appState.links.defaultInterface
        appState.routerService.seedDemo(primaryInterface: iface)

        // 1. Router Activity — Ports tab
        appState.routerService.selectedTabIndex = 0
        appState.showRouterActivity = true
        SetWindowFocus.now(AfterTalkWindowID.routerActivity)
        await waitFrames(450)
        await snap("router-ports.png", in: outputDir, focusedOnly: true)

        // 2. Router Activity — Routing Table tab
        appState.routerService.selectedTabIndex = 1
        await waitFrames(300)
        await snap("router-routes.png", in: outputDir, focusedOnly: true)

        // 3. Router Activity — Zones tab
        appState.routerService.selectedTabIndex = 2
        await waitFrames(300)
        await snap("router-zones.png", in: outputDir, focusedOnly: true)

        // 3b. Router Activity — Log tab
        appState.routerService.selectedTabIndex = 3
        await waitFrames(300)
        await snap("router-log.png", in: outputDir, focusedOnly: true)
        appState.routerService.selectedTabIndex = 4
        await waitFrames(300)
        await snap("router-firewall.png", in: outputDir, focusedOnly: true)
        appState.showRouterActivity = false

        // 4. Settings — Router pane showing port configuration (with UDP Ethernet QEMU port selected)
        appState.routerService.selectedPortIndex = 1
        appState.selectedSettingsTab = 12
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(350)
        await snap("settings-router.png", in: outputDir, focusedOnly: true)

        // 4b. Settings — Router pane in editable (stopped) state so the Type combo & UDP Endpoint input are active
        appState.routerService.isRunning = false
        await waitFrames(250)
        await snap("settings-router-editable.png", in: outputDir, focusedOnly: true)
        appState.showSettings = false

        appState.routerService.clearDemo()
        await waitFrames(150)
        Application.quit()
    }


    static func runTashTalkCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showMainWindow = false
        appState.appearance.selectScheme(10, persist: false)
        await waitFrames(250)

        let savedEnableTT = appState.links.enableTashTalk
        let savedPath = appState.links.tashTalkDevice
        let savedCustomPath = appState.links.useCustomTashTalkPath
        let savedDevices = appState.links.serialDevices
        let savedNetworkTab = appState.selectedNetworkSettingsTab

        // 1. Settings -> Network (LocalTalk tab) with detected USB serial adapter enabled (Device Path hidden)
        let demoDevices = [
            SerialPortDevice(path: "/dev/cu.usbserial-FT8A1B2C", name: "cu.usbserial-FT8A1B2C", kind: .usbSerial),
            SerialPortDevice(path: "/dev/cu.usbmodem14101", name: "cu.usbmodem14101", kind: .usbModem),
        ]
        appState.links.serialDevices = demoDevices
        appState.links.tashTalkDevice = demoDevices[0].path
        appState.links.useCustomTashTalkPath = false
        appState.links.enableTashTalk = true
        appState.selectedNetworkSettingsTab = 1
        appState.discovery.nbp.seedDemo(
            entries: [
                DiscoveredServer(object: "Macintosh SE", type: "AFPServer", zone: "LocalTalk", network: 300, node: 42, socket: 254, interface: TashTalkConstants.interfaceString(device: demoDevices[0].path)),
            ],
            statuses: [
                InterfaceBrowseStatus(interface: "en0", state: .browsing),
                InterfaceBrowseStatus(interface: TashTalkConstants.interfaceString(device: demoDevices[0].path), state: .browsing),
            ]
        )
        appState.selectedSettingsTab = 0
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(450)
        await snap("tashtalk-settings-detected.png", in: outputDir, focusedOnly: true)

        // 1b. Settings -> Network (LocalTalk tab) with Custom Path... active (Device Path revealed)
        appState.links.tashTalkDevice = "/dev/cu.tashtalk-link"
        appState.links.useCustomTashTalkPath = true
        await waitFrames(300)
        await snap("tashtalk-settings-custom-path.png", in: outputDir, focusedOnly: true)

        // 2. Settings -> Network (LocalTalk tab) with graceful "No USB serial devices detected" state
        appState.links.serialDevices = []
        appState.links.tashTalkDevice = ""
        appState.links.useCustomTashTalkPath = false
        appState.links.enableTashTalk = false
        appState.discovery.nbp.seedDemo(
            entries: [],
            statuses: [
                InterfaceBrowseStatus(interface: "en0", state: .browsing),
            ]
        )
        await waitFrames(350)
        await snap("tashtalk-settings-empty.png", in: outputDir, focusedOnly: true)
        appState.showSettings = false
        await waitFrames(150)

        // 3. AppleTalk Router with TashTalk LocalTalk port selected in Port Settings editor
        appState.links.serialDevices = demoDevices
        let iface = appState.links.defaultInterface.isEmpty ? "en0" : appState.links.defaultInterface
        appState.routerService.seedDemo(primaryInterface: iface)
        // Add a TashTalk port and select it in the editable stopped state so the full Port Settings editor is visible
        appState.routerService.isRunning = false
        appState.routerService.ports.append(
            RouterPortDraft(
                kind: .tashTalk,
                interface: demoDevices[0].path,
                seedMode: .seed,
                rangeStart: "300",
                rangeEnd: "300",
                zones: "PhoneNET"
            )
        )
        appState.routerService.selectedPortIndex = Int32(appState.routerService.ports.count - 1)
        appState.selectedSettingsTab = 12
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(450)
        await snap("tashtalk-router-port.png", in: outputDir, focusedOnly: true)
        appState.showSettings = false

        // Restore persisted state
        appState.routerService.clearDemo()
        appState.links.serialDevices = savedDevices
        appState.links.tashTalkDevice = savedPath
        appState.links.useCustomTashTalkPath = savedCustomPath
        appState.links.enableTashTalk = savedEnableTT
        appState.selectedNetworkSettingsTab = savedNetworkTab
        await waitFrames(150)
        Application.quit()
    }

    /// Captures macOS Finder Settings tab (regression check) and Linux FUSE Mounts Settings,
    /// AppleTalk Settings, Mounted Volumes, and Volume Select previews.
    static func runFuseSettingsCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showMainWindow = false
        appState.appearance.selectScheme(10, persist: false) // Classic Mac OS 9 Lavender
        await waitFrames(250)

        let savedPlatformOverride = appState.mountUIPlatformOverride
        let savedFuseStatus = appState.fskitService.linuxFuseStatus
        let savedMountBase = appState.fskitService.linuxMountBaseDirectory
        let savedMounts = appState.fskitService.mountedVolumes
        let savedSelectedID = appState.fskitService.selectedMountID
        let savedExtStatus = appState.fskitService.extensionStatus

        // 1. macOS Settings -> Finder tab (confirm no regression on macOS)
        appState.mountUIPlatformOverride = .macOS
        appState.selectedSettingsTab = 1
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(350)
        await snap("01-settings-macos-finder.png", in: outputDir, focusedOnly: true)

        // 2. Linux Settings -> FUSE Mounts tab (Ready state with active fuse.aftertalk mounts)
        appState.mountUIPlatformOverride = .linux
        appState.fskitService.linuxFuseStatus = LinuxFuseStatusInfo(
            fuseDevicePath: "/dev/fuse",
            fuseDeviceExists: true,
            fuseDeviceAccessible: true,
            fusermountPath: "/usr/bin/fusermount3"
        )
        appState.fskitService.extensionStatus = .enabled
        appState.fskitService.linuxMountBaseDirectory = "~/AfterTalk"
        appState.fskitService.mountedVolumes = [
            MountedVolumeEntry(
                id: "/home/eric/AfterTalk/Macintosh HD",
                name: "Macintosh HD",
                sourceURL: "aft://192.168.1.42/Macintosh HD",
                serverHost: "192.168.1.42",
                mountPoint: URL(fileURLWithPath: "/home/eric/AfterTalk/Macintosh HD", isDirectory: true),
                isReadOnly: false,
                totalBytes: 4_294_967_296,
                freeBytes: 2_847_391_744
            ),
            MountedVolumeEntry(
                id: "/home/eric/AfterTalk/Classic Archive",
                name: "Classic Archive",
                sourceURL: "aft://65280.226.251/Classic Archive",
                serverHost: "65280.226.251",
                mountPoint: URL(fileURLWithPath: "/home/eric/AfterTalk/Classic Archive", isDirectory: true),
                isReadOnly: true,
                totalBytes: 1_073_741_824,
                freeBytes: 412_316_860
            ),
        ]
        appState.fskitService.selectedMountID = "/home/eric/AfterTalk/Macintosh HD"
        appState.selectedSettingsTab = 1
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(350)
        await snap("02-settings-linux-fuse-ready.png", in: outputDir, focusedOnly: true)

        // 3. Linux Settings -> FUSE Mounts tab (Unavailable state showing /dev/fuse + fusermount3 guidance)
        appState.fskitService.linuxFuseStatus = LinuxFuseStatusInfo(
            fuseDevicePath: "/dev/fuse",
            fuseDeviceExists: true,
            fuseDeviceAccessible: false,
            fusermountPath: nil
        )
        appState.fskitService.extensionStatus = .notInstalled
        appState.fskitService.mountedVolumes = []
        appState.fskitService.selectedMountID = nil
        await waitFrames(300)
        await snap("03-settings-linux-fuse-unavailable.png", in: outputDir, focusedOnly: true)

        // 4. Linux Settings -> Network (Advanced tab, no macOS Helper / Network Access controls)
        let savedNetworkTab = appState.selectedNetworkSettingsTab
        appState.selectedNetworkSettingsTab = 2
        appState.selectedSettingsTab = 0
        await waitFrames(300)
        await snap("04-settings-linux-appletalk.png", in: outputDir, focusedOnly: true)
        appState.selectedNetworkSettingsTab = savedNetworkTab
        appState.showSettings = false

        // 5. Linux Mounted Volumes window
        appState.fskitService.extensionStatus = .enabled
        appState.fskitService.mountedVolumes = [
            MountedVolumeEntry(
                id: "/home/eric/AfterTalk/Macintosh HD",
                name: "Macintosh HD",
                sourceURL: "aft://192.168.1.42/Macintosh HD",
                serverHost: "192.168.1.42",
                mountPoint: URL(fileURLWithPath: "/home/eric/AfterTalk/Macintosh HD", isDirectory: true),
                isReadOnly: false,
                totalBytes: 4_294_967_296,
                freeBytes: 2_847_391_744
            ),
        ]
        appState.fskitService.selectedMountID = "/home/eric/AfterTalk/Macintosh HD"
        appState.showMountedVolumes = true
        SetWindowFocus.now(AfterTalkWindowID.mountedVolumes)
        await waitFrames(350)
        await snap("05-mounted-volumes-linux.png", in: outputDir, focusedOnly: true)
        appState.showMountedVolumes = false

        // 6. Linux Volume Select dialog ("File Manager (FUSE)")
        let demoClient = AFPClient(transport: DemoNoOpAFPTransport())
        appState.volumeSelectState = VolumeSelectState(
            client: demoClient,
            serverName: "Quadra 800",
            machineType: "Macintosh",
            selection: ServerSelection(name: "Quadra 800", transport: .tcp(host: "192.168.1.42", port: 548)),
            volumes: [("Macintosh HD", false), ("Classic Archive", false)],
            selectedVolumeIndex: 0,
            volumePassword: "",
            openDestination: 1
        )
        SetWindowFocus.now(AfterTalkWindowID.volumeSelect)
        await waitFrames(350)
        await snap("06-volume-select-linux.png", in: outputDir, focusedOnly: true)
        appState.volumeSelectState = nil

        // Restore state cleanly
        appState.mountUIPlatformOverride = savedPlatformOverride
        appState.fskitService.linuxFuseStatus = savedFuseStatus
        appState.fskitService.linuxMountBaseDirectory = savedMountBase
        appState.fskitService.mountedVolumes = savedMounts
        appState.fskitService.selectedMountID = savedSelectedID
        appState.fskitService.extensionStatus = savedExtStatus
        await waitFrames(150)
        PlatformBridge.exitProcess(0)
    }

    /// Captures macOS Settings → Appearance (regression check) and Linux/Omarchy
    /// Settings → Appearance (both active matched accent and no-theme-detected state).
    static func runOmarchyAppearanceCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showMainWindow = false
        appState.appearance.selectScheme(10, persist: false) // Classic Mac OS 9 Lavender
        await waitFrames(250)

        let savedPlatformOverride = appState.mountUIPlatformOverride
        let savedUseSystem = appState.appearance.usesSystemAccent
        let savedAccent = appState.appearance.omarchyThemeAccent

        // 1. macOS Settings -> Appearance (confirm zero regression on macOS)
        appState.mountUIPlatformOverride = .macOS
        appState.appearance.usesSystemAccent = false
        appState.appearance.omarchyThemeAccent = nil
        appState.appearance.applyScheme()
        appState.selectedSettingsTab = 9
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(350)
        await snap("01-settings-appearance-macos.png", in: outputDir, focusedOnly: true)

        // 2. Linux / Omarchy Settings -> Appearance (System variation with Tokyo Night accent)
        appState.mountUIPlatformOverride = .linux
        appState.appearance.omarchyThemeAccent = OmarchyThemeAccent(
            color: RGBColor(red: 0x7A, green: 0xA2, blue: 0xF7),
            source: .colorsToml,
            themeName: "Tokyo Night"
        )
        appState.appearance.usesSystemAccent = true
        appState.appearance.applyScheme()
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(350)
        await snap("02-settings-appearance-omarchy-active.png", in: outputDir, focusedOnly: true)

        // 3. Linux / Omarchy Settings -> Appearance (No Omarchy theme detected)
        appState.appearance.usesSystemAccent = false
        appState.appearance.omarchyThemeAccent = nil
        appState.appearance.applyScheme()
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(300)
        await snap("03-settings-appearance-linux-no-theme.png", in: outputDir, focusedOnly: true)

        appState.showSettings = false
        appState.mountUIPlatformOverride = savedPlatformOverride
        appState.appearance.usesSystemAccent = savedUseSystem
        appState.appearance.omarchyThemeAccent = savedAccent
        appState.appearance.applyScheme()
        await waitFrames(150)
        PlatformBridge.exitProcess(0)
    }
}
