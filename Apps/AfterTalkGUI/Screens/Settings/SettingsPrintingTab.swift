// SettingsPrintingTab.swift
// AfterTalkGUI
//
// Settings Tab 3: Printing (Multi-Printer Classic AppleTalk PAP + RFC 1179 LPR sharing).
// Supports hosting LaserWriter, ImageWriter II, ImageWriter LQ, HP DeskWriter, and
// Color StyleWriter (GrayShare) simultaneously on distinct ATP/PAP sockets.

import Foundation
import RetroProxy
import AfterTalkClient
import SwiftImGui
import CImGui
import AFPServer
import AppleTalkCore
import AppleTalkP2P
import PAPProtocol

extension SettingsScreen {
    // MARK: - Tab 3: Printing (Virtual Classic AppleTalk Printers)

    @UIBuilder func renderPrintingTab() -> Void {
        let boxInnerWidth: Float = tabInnerWidth - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Base Name:", "Share on:", "Destination:", "Output Folder:", "CUPS Printer:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(120, boxInnerWidth - labelColX)

        // Header with classic LaserWriter icon, status, and Start/Stop button
        Image(textureID: SystemIconTextures.shared.laserWriter32, size: ImVec2(32, 32))
        SameLine(spacing: 12)
        Group {
            if printing.isRunning {
                let activeCount = printing.enabledPrinterTypes.count
                Text(activeCount > 1 ? "Virtual AppleTalk Printers are on." : "Virtual AppleTalk Printer is on.")
                let summary = printing.activePrinterSummary.isEmpty
                    ? printing.enabledPrinterTypes.map(\.displayName).joined(separator: ", ")
                    : printing.activePrinterSummary
                let prefix = summary.isEmpty ? "LPR" : summary
                Caption("Advertising \(prefix) · \(PlatinumForm.plural(printing.receivedJobs.count, "print job")).")
            } else if printing.isStarting {
                Text("Starting Virtual Printers...")
                Caption("Registering AppleTalk printers via NBP...")
            } else {
                Text("Virtual AppleTalk Printers are off.")
                if !printing.statusMessage.isEmpty && printing.statusMessage != "Virtual printers are off." {
                    Caption(printing.statusMessage)
                } else {
                    Caption("Accepts Classic Mac print jobs over PAP (PostScript, ImageWriter, PCL3) or LPR.")
                }
            }
        }

        let printInterfaces = appState.printSharingInterfaces
        let printInterfaceItems = appState.printSharingInterfaceItems
        let effectivePrintInterface: String = {
            if !printing.selectedInterface.isEmpty && printInterfaces.contains(printing.selectedInterface) {
                return printing.selectedInterface
            }
            if !appState.selectedInterfaceName.isEmpty && printInterfaces.contains(appState.selectedInterfaceName) {
                return appState.selectedInterfaceName
            }
            return printInterfaces.first ?? ""
        }()

        let startBtnW: Float = 84
        SameLine(offsetFromStartX: tabInnerWidth - startBtnW)
        if printing.isRunning {
            Button("Stop", size: ImVec2(startBtnW, 0)) { [self] in
                printing.stop()
            }
        } else if printing.isStarting {
            Button("Cancel", size: ImVec2(startBtnW, 0)) { [self] in
                printing.stop()
            }
        } else {
            let hasAnyPrinter = !printing.enabledPrinterTypes.isEmpty || printing.enableLPR
            let canStart = hasAnyPrinter && (!printInterfaces.isEmpty || printing.enableLPR) && printing.currentOutputMode != nil
            BeginDisabled(!canStart) { [self] in
                Button("Start", size: ImVec2(startBtnW, 0)) { [self] in
                    printing.start(
                        availableInterfaces: printInterfaces,
                        useXPC: appState.shouldUseHelper(forInterface: effectivePrintInterface)
                    )
                }
            }
        }

        Spacing()

        let ifaceBinding = Binding<String>(
            get: { effectivePrintInterface },
            set: { newBSD in
                printing.selectedInterface = newBSD
                printing.persistConfig()
            }
        )

        PlatinumGroupBox("Virtual Printers", width: tabInnerWidth) { [self] in
            BeginDisabled(printing.isRunning || printing.isStarting) { [self] in
                let nameBinding = Binding<String>(
                    get: { printing.printerName },
                    set: { printing.printerName = $0; printing.persistConfig() }
                )
                Text("Base Name:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(fieldWidth)
                InputText("##pap_printer_name", text: nameBinding)

                Text("Share on:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                NetworkInterfacePicker(
                    "##pap_iface",
                    items: printInterfaceItems,
                    selectedBSDName: ifaceBinding,
                    width: fieldWidth
                )

                Spacing()

                // 2-column Platinum checkbox grid for simultaneous virtual AppleTalk printer types
                let col2X: Float = boxInnerWidth * 0.50

                let lwBinding = Binding<Bool>(
                    get: { printing.enableLaserWriter },
                    set: { printing.enableLaserWriter = $0; printing.persistConfig() }
                )
                let iw2Binding = Binding<Bool>(
                    get: { printing.enableImageWriterII },
                    set: { printing.enableImageWriterII = $0; printing.persistConfig() }
                )
                let iwlqBinding = Binding<Bool>(
                    get: { printing.enableImageWriterLQ },
                    set: { printing.enableImageWriterLQ = $0; printing.persistConfig() }
                )
                let dwBinding = Binding<Bool>(
                    get: { printing.enableDeskWriter },
                    set: { printing.enableDeskWriter = $0; printing.persistConfig() }
                )
                let swBinding = Binding<Bool>(
                    get: { printing.enableStyleWriter },
                    set: { printing.enableStyleWriter = $0; printing.persistConfig() }
                )
                let greenBarBinding = Binding<Bool>(
                    get: { printing.imageWriterGreenBar },
                    set: { printing.imageWriterGreenBar = $0; printing.persistConfig() }
                )
                let lprBinding = Binding<Bool>(
                    get: { printing.enableLPR },
                    set: { printing.enableLPR = $0; printing.persistConfig() }
                )
                let lprPortBinding = Binding<String>(
                    get: { printing.lprPort },
                    set: { printing.lprPort = String($0.filter(\.isNumber).prefix(5)); printing.persistConfig() }
                )

                Checkbox("LaserWriter (PostScript)", value: lwBinding)
                SameLine(offsetFromStartX: col2X)
                Checkbox("ImageWriter II (8-pin)", value: iw2Binding)

                Checkbox("ImageWriter LQ (24-pin)", value: iwlqBinding)
                SameLine(offsetFromStartX: col2X)
                Checkbox("HP DeskWriter (PCL3)", value: dwBinding)

                Checkbox("Color StyleWriter (GrayShare)", value: swBinding)
                SameLine(offsetFromStartX: col2X)
                Checkbox("LPR (TCP/IP)", value: lprBinding)
                if printing.enableLPR {
                    SameLine(spacing: 8)
                    Text("Port:").alignTextToFramePadding()
                    SameLine(spacing: 4)
                    SetNextItemWidth(54)
                    InputText("##pap_lpr_port", text: lprPortBinding)
                }

                if printing.hasImageWriterEnabled {
                    Spacing()
                    Checkbox("Use classic green-bar tractor-feed paper for ImageWriter output", value: greenBarBinding)
                }
            }

            if printing.isRunning && !printing.boundLPRAddress.isEmpty {
                Caption("LPR active at \(printing.boundLPRAddress) (Mac OS 8.1–9 Desktop Printer Utility)")
            } else if printing.enableLPR {
                if let port = printing.parsedLPRPort, port < 1024 {
                    Caption("LPR port \(port) requires elevated privileges; use e.g. 1515 without root.", wrapped: true)
                } else {
                    Caption("Accepts RFC 1179 LPR jobs from Mac OS 8.1–9 Desktop Printer Utility.", wrapped: true)
                }
            }
        }

        Spacing()

        let destKind = PrintDestinationKind(rawValue: printing.destinationKind) ?? .savePDF
        let destBinding = Binding<Int32>(
            get: { printing.destinationKind },
            set: { newValue in
                printing.destinationKind = newValue
                printing.persistConfig()
                if newValue == PrintDestinationKind.cupsPrinter.rawValue {
                    printing.refreshCUPSPrinters()
                }
            }
        )

        PlatinumGroupBox("Output Destination", width: tabInnerWidth) { [self] in
            BeginDisabled(printing.isRunning || printing.isStarting) { [self] in
                Text("Destination:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                Combo(
                    "##pap_dest",
                    currentItem: destBinding,
                    items: PrintDestinationKind.allCases.map(\.label)
                )
                .itemWidth(fieldWidth)

                if destKind == .cupsPrinter {
                    let refreshW: Float = 74
                    let comboW = max(100, fieldWidth - refreshW - 8)
                    let printers = printing.availableCUPSPrinters
                    let preview = printing.cupsPrinterName.isEmpty
                        ? (printers.isEmpty ? "(No CUPS printers found)" : printers[0])
                        : printing.cupsPrinterName

                    Text("CUPS Printer:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(comboW)
                    Combo("##pap_cups_printer", previewValue: preview) { [self] in
                        if printers.isEmpty {
                            TextDisabled("No local CUPS printers detected")
                        } else {
                            ForEachIndex(printers.indices) { i in
                                let name = printers[i]
                                let selected = (printing.cupsPrinterName == name)
                                Selectable(name, selected: .constant(selected)) {
                                    printing.cupsPrinterName = name
                                    printing.persistConfig()
                                }
                            }
                        }
                    }
                    SameLine(spacing: 8)
                    Button("Refresh", size: ImVec2(refreshW, 0)) { [self] in
                        printing.refreshCUPSPrinters()
                    }
                } else {
                    let chooseW: Float = 80
                    let pathW = max(100, fieldWidth - chooseW - 8)
                    let dirBinding = Binding<String>(
                        get: { printing.outputDirectory },
                        set: { printing.outputDirectory = $0; printing.persistConfig() }
                    )
                    Text("Output Folder:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(pathW)
                    InputText("##pap_out_dir", text: dirBinding)
                    SameLine(spacing: 8)
                    Button("Choose...", size: ImVec2(chooseW, 0)) { [self] in
                        let urls = PlatformBridge.chooseOpenURLs(
                            title: "Choose Print Output Folder",
                            prompt: "Select Folder",
                            canChooseFiles: false,
                            canChooseDirectories: true,
                            allowsMultipleSelection: false
                        )
                        if let url = urls.first {
                            printing.outputDirectory = url.path
                            printing.persistConfig()
                        }
                    }
                }
            }
        }

        Spacing()

        PlatinumGroupBox("Recent Print Jobs", width: tabInnerWidth) { [self] in
            Child("##pap_recent_jobs", size: ImVec2(boxInnerWidth, 96),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
                if printing.receivedJobs.isEmpty {
                    TextDisabled("No print jobs received yet.")
                } else {
                    ListFontScope { [self] in
                        SelectableList(count: printing.receivedJobs.count, selection: printing.$selectedJobIndex) { [self] i in
                            let job = printing.receivedJobs[i]
                            Image(textureID: SystemIconTextures.shared.document16, size: ImVec2(16, 16))
                            SameLine(spacing: 6)
                            let printerLabel = job.printerType.displayName
                            if job.transport == .lpr {
                                let source = job.userHost ?? job.fromAddress
                                let queueName = (job.queue?.isEmpty == false) ? job.queue! : "lp"
                                Text("\(job.title)  —  \(printerLabel) · \(job.format) · LPR (\(source), \(queueName))")
                                    .tooltip("Printer: \(printerLabel) · Transport: LPR · Queue: \(queueName) · From: \(source)\n\(job.detail)")
                            } else {
                                Text("\(job.title)  —  \(printerLabel) · \(job.format) · PAP (\(job.fromAddress))")
                                    .tooltip("Printer: \(printerLabel) · Transport: PAP · From: \(job.fromAddress)\n\(job.detail)")
                            }
                        }
                        .onDoubleClick { [self] i in
                            guard i >= 0, i < printing.receivedJobs.count else { return }
                            printing.selectedJobIndex = Int32(i)
                            printing.openSelectedJob()
                        }
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))

            Spacing()

            let canOpenJob = (printing.selectedJob?.outputPath != nil)
            BeginDisabled(!canOpenJob) { [self] in
                Button("Open File", size: ImVec2(88, 0)) { [self] in
                    printing.openSelectedJob()
                }
            }
            if destKind != .cupsPrinter {
                SameLine(spacing: 8)
                Button("Open Folder", size: ImVec2(96, 0)) { [self] in
                    printing.openOutputFolder()
                }
            }
            SameLine(spacing: 8)
            BeginDisabled(printing.receivedJobs.isEmpty) { [self] in
                Button("Clear", size: ImVec2(68, 0)) { [self] in
                    printing.clearJobHistory()
                }
            }
        }

        Spacing()
        ClassicSoftwareLinks(
            prefix: "Classic Mac drivers:",
            links: [
                ExternalLinkItem(label: "LaserWriter 8", url: "https://macintoshgarden.org/apps/laserwriter-driverssofts"),
                ExternalLinkItem(label: "ImageWriter", url: "https://macintoshgarden.org/apps/appletalk-imagewriter-701"),
            ]
        )

        if !printing.errorMessage.isEmpty {
            Spacing()
            Text(printing.errorMessage)
                .wrapped()
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
        }
    }

}
