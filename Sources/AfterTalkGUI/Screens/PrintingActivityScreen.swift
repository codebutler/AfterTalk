// PrintingActivityScreen.swift
// AfterTalkGUI
//
// Dedicated Classic Mac OS 9 Desktop Printer / PrintMonitor–style Platinum Activity window:
// - Active virtual printers summary (LaserWriter, ImageWriter II, ImageWriter LQ,
//   HP DeskWriter, Color StyleWriter, and RFC 1179 LPR) with Settings... and Start/Stop
// - Full AppleShare IP–style multi-column Geneva table of Recent Print Jobs
//   (Job Name, Printer Type, Transport PAP/LPR, Source/User, Format/Output, Time)
//   with selection, Reveal/Open Output, Open Folder, and Clear History controls.

import Foundation
import CImGui
import SwiftImGui
import PAPProtocol

@MainActor
struct PrintingActivityScreen: Screen {
    let appState: AppState

    private var printing: PrintSharingService { appState.printSharingService }

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    @UIBuilder var body: Void {
        Window("Printing Activity\(AfterTalkWindowID.printers)",
               open: appState.$showPrinters,
               size: ImVec2(760, 440),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(640, 340),
               maxSize: ImVec2(1400, 1000),
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .printers }

            let printInterfaces = appState.printSharingInterfaces
            let effectivePrintInterface: String = {
                if !printing.selectedInterface.isEmpty && printInterfaces.contains(printing.selectedInterface) {
                    return printing.selectedInterface
                }
                if !appState.selectedInterfaceName.isEmpty && printInterfaces.contains(appState.selectedInterfaceName) {
                    return appState.selectedInterfaceName
                }
                return printInterfaces.first ?? ""
            }()
            let destKind = PrintDestinationKind(rawValue: printing.destinationKind) ?? .savePDF

            // Consistent Activity window header: icon + status + Settings... + Start/Stop
            ContentRegion { [self] avail in
                let headerTitle: String
                let headerSubtitle: String
                let headerControl: ServiceHeaderControl

                if printing.isRunning {
                    let activeCount = printing.enabledPrinterTypes.count + (printing.enableLPR ? 1 : 0)
                    headerTitle = activeCount > 1 ? "Virtual Printers are on." : "Virtual Printer is on."
                    let ifaceDetail: String = {
                        if !printing.boundInterface.isEmpty {
                            let label = NetworkInterfaceDisplay.shortLabel(for: printing.boundInterface)
                            return printing.boundAddress.isEmpty ? label : "\(label) (\(printing.boundAddress))"
                        }
                        if !printing.boundLPRAddress.isEmpty {
                            return "LPR \(printing.boundLPRAddress)"
                        }
                        return "AppleTalk PAP"
                    }()
                    headerSubtitle = "\(ifaceDetail) · \(destinationSummary(destKind))"
                    headerControl = .running { [self] in printing.stop() }
                } else if printing.isStarting {
                    headerTitle = "Starting Virtual Printers..."
                    headerSubtitle = "Registering AppleTalk printers via NBP..."
                    headerControl = .starting { [self] in printing.stop() }
                } else {
                    headerTitle = "Virtual Printers are off."
                    if !printing.statusMessage.isEmpty && printing.statusMessage != "Virtual printers are off." {
                        headerSubtitle = printing.statusMessage
                    } else {
                        headerSubtitle = "Start virtual printers here or configure output in Settings → Printing."
                    }
                    let hasAnyPrinter = !printing.enabledPrinterTypes.isEmpty || printing.enableLPR
                    let canStart = hasAnyPrinter && (!printInterfaces.isEmpty || printing.enableLPR) && printing.currentOutputMode != nil
                    headerControl = .stopped(canStart: canStart) { [self] in
                        printing.start(
                            availableInterfaces: printInterfaces,
                            useXPC: appState.shouldUseHelper(forInterface: effectivePrintInterface)
                        )
                    }
                }

                ServiceHeaderBar(
                    id: "printing_act",
                    icon: SystemIconTextures.shared.laserWriter32,
                    title: headerTitle,
                    subtitle: headerSubtitle,
                    width: avail.x,
                    secondaryAction: ServiceHeaderAction("Settings...", tooltip: "Open Printing Settings") { [self] in
                        appState.openPrintingSettingsWindow()
                    },
                    serviceControl: headerControl
                )
            }

            // Active virtual printers status summary box (classic 3x2 Geneva grid)
            ContentRegion { [self] avail in
                let boxWidth = max(300, avail.x)
                let boxInnerWidth = boxWidth - 20
                let col2X = (boxInnerWidth * 0.34).rounded(.down)
                let col3X = (boxInnerWidth * 0.68).rounded(.down)

                PlatinumGroupBox("Virtual Printers", width: boxWidth) { [self] in
                    GenevaScope { [self] in
                        let row1Y = UI.cursorPos.y
                        let originX = UI.cursorPos.x

                        renderPrinterStatusCell(
                            name: "LaserWriter",
                            printerType: .laserWriter,
                            enabled: printing.enableLaserWriter,
                            isRunning: printing.isRunning,
                            activeDetail: "Active"
                        )
                        SameLine(spacing: 0)
                        SetCursorPos(ImVec2(originX + col2X, row1Y))
                        renderPrinterStatusCell(
                            name: "ImageWriter II",
                            printerType: .imageWriterII,
                            enabled: printing.enableImageWriterII,
                            isRunning: printing.isRunning,
                            activeDetail: "Active"
                        )
                        SameLine(spacing: 0)
                        SetCursorPos(ImVec2(originX + col3X, row1Y))
                        renderPrinterStatusCell(
                            name: "ImageWriter LQ",
                            printerType: .imageWriterLQ,
                            enabled: printing.enableImageWriterLQ,
                            isRunning: printing.isRunning,
                            activeDetail: "Active"
                        )

                        let row2Y = UI.cursorPos.y
                        renderPrinterStatusCell(
                            name: "DeskWriter",
                            printerType: .deskWriter,
                            enabled: printing.enableDeskWriter,
                            isRunning: printing.isRunning,
                            activeDetail: "Active"
                        )
                        SameLine(spacing: 0)
                        SetCursorPos(ImVec2(originX + col2X, row2Y))
                        renderPrinterStatusCell(
                            name: "StyleWriter",
                            printerType: .styleWriter,
                            enabled: printing.enableStyleWriter,
                            isRunning: printing.isRunning,
                            activeDetail: "Active"
                        )
                        SameLine(spacing: 0)
                        SetCursorPos(ImVec2(originX + col3X, row2Y))
                        let lprActiveDetail: String = {
                            if !printing.boundLPRAddress.isEmpty {
                                return printing.boundLPRAddress
                            }
                            return "Port \(printing.lprPort)"
                        }()
                        renderPrinterStatusCell(
                            name: "LPR",
                            printerType: nil,
                            enabled: printing.enableLPR,
                            isRunning: printing.isRunning,
                            activeDetail: lprActiveDetail
                        )
                    }
                }
            }

            Spacing()

            // Recent Print Jobs section header
            ContentRegion { [self] avail in
                let originX = UI.cursorPos.x
                let countStr = printing.receivedJobs.isEmpty
                    ? "No Print Jobs."
                    : "\(PlatinumForm.plural(printing.receivedJobs.count, "Print Job"))."
                Text("Recent Print Jobs")
                SameLine(spacing: 0)
                GenevaScope {
                    let textW = UI.calcTextSize(countStr).x
                    SetCursorPosX(max(originX + 200, originX + avail.x - textW))
                    Text(countStr)
                }
            }

            Spacing()

            let showError = !printing.errorMessage.isEmpty
            // `avail.y` already excludes the 15pt Platinum grow gutter via `DecoOuterSizeY2`.
            let bottomReserve: Float = showError ? 63 : 39

            // Main scrollable AppleShare IP–style multi-column table of recent print jobs
            ContentRegion { [self] avail in
                let tableH = max(110, avail.y - bottomReserve)

                if printing.receivedJobs.isEmpty {
                    Child(
                        "##printers_jobs_empty",
                        size: ImVec2(avail.x, tableH),
                        childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
                    ) {
                        TextDisabled("No print jobs received yet.")
                        TextDisabled("Print from a Classic Mac via Chooser (PAP) or Desktop Printer Utility (LPR).")
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                } else {
                    ListFontScope { [self] in
                        Table(
                            "##printers_recent_jobs_table",
                            columns: 6,
                            flags: PlatinumForm.tableFlags,
                            outerSize: ImVec2(avail.x, tableH)
                        ) { [self] in
                            TableSetupColumn("Job Name", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.27)
                            TableSetupColumn("Printer", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 124)
                            TableSetupColumn("Transport", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 68)
                            TableSetupColumn("Source / User", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.21)
                            TableSetupColumn("Format / Output", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.21)
                            TableSetupColumn("Time", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 68)
                            TableSetupScrollFreeze(cols: 0, rows: 1)
                            TableHeadersRow()

                            ForEachIndex(0..<printing.receivedJobs.count) { [self] i in
                                let job = printing.receivedJobs[i]
                                let isSelected = (printing.selectedJobIndex == Int32(i))
                                let textCol = UI.platinumRowTextColor(selected: isSelected)

                                TableNextRow()
                                if isSelected {
                                    TableSetBgColor(
                                        target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                        color: UI.platinumRowHighlightU32()
                                    )
                                }

                                // Column 1: Job Name
                                TableNextColumn()
                                Image(textureID: SystemIconTextures.shared.document16, size: ImVec2(14, 14))
                                SameLine(spacing: 5)
                                let selFlags = ImGuiSelectableFlags(
                                    ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                    ImGuiSelectableFlags_AllowOverlap.rawValue |
                                    ImGuiSelectableFlags_AllowDoubleClick.rawValue
                                )
                                let selBinding = Binding<Bool>(
                                    get: { isSelected },
                                    set: { if $0 { printing.selectedJobIndex = Int32(i) } }
                                )
                                Selectable("\(job.title)##pjob_\(i)", selected: selBinding, flags: selFlags)
                                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                                    .onDoubleClicked { [self] in
                                        printing.selectedJobIndex = Int32(i)
                                        printing.openSelectedJob()
                                    }
                                    .contextMenu { [self] in
                                        let _ = { printing.selectedJobIndex = Int32(i) }()
                                        let hasOutput = (job.outputPath != nil)
                                        MenuItem("Open Output", enabled: hasOutput) {
                                            printing.openSelectedJob()
                                        }
                                        MenuItem("Reveal Output", enabled: hasOutput) {
                                            printing.revealSelectedJob()
                                        }
                                        if destKind != .cupsPrinter {
                                            MenuItem("Open Output Folder") {
                                                printing.openOutputFolder()
                                            }
                                        }
                                        Separator()
                                        MenuItem("Clear History") {
                                            printing.clearJobHistory()
                                        }
                                    }

                                // Column 2: Printer Type
                                TableNextColumn()
                                Image(
                                    textureID: SystemIconTextures.shared.printerIcon(for: job.printerType, large: false),
                                    size: ImVec2(14, 14)
                                )
                                SameLine(spacing: 5)
                                Text(job.printerType.displayName)
                                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                                // Column 3: Transport (PAP / LPR)
                                TableNextColumn()
                                Text(job.transport.rawValue)
                                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                                // Column 4: Source / User
                                TableNextColumn()
                                let sourceText: String = {
                                    if job.transport == .lpr {
                                        return job.userHost ?? job.fromAddress
                                    }
                                    return job.fromAddress
                                }()
                                let sourceTooltip: String = {
                                    if job.transport == .lpr {
                                        let queueName = (job.queue?.isEmpty == false) ? job.queue! : "lp"
                                        return "LPR from \(sourceText) · Queue: \(queueName)"
                                    }
                                    return "AppleTalk PAP from \(job.fromAddress)"
                                }()
                                Text(sourceText)
                                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                                    .tooltip(sourceTooltip)

                                // Column 5: Format / Output
                                TableNextColumn()
                                let formatSummary: String = {
                                    if job.format == "Error" {
                                        return "Error"
                                    }
                                    if job.byteCount > 0 {
                                        return "\(job.format) · \(Formatters.formatSize(Int64(job.byteCount)))"
                                    }
                                    return job.format
                                }()
                                let formatColor: ImVec4 = (!isSelected && job.format == "Error")
                                    ? UI.platinumErrorTextColor
                                    : textCol
                                Text(formatSummary)
                                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), formatColor)
                                    .tooltip(job.detail)

                                // Column 6: Time
                                TableNextColumn()
                                Text(Self.timeFormatter.string(from: job.receivedAt))
                                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                            }
                        }
                        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                        .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                        .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
                    }
                }
            }

            if showError {
                Spacing()
                Text(printing.errorMessage)
                    .wrapped()
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
            }

            Spacing()
            Separator()
            Spacing()

            let canOpenJob = (printing.selectedJob?.outputPath != nil)
            var leadingButtons: [DialogButton] = [
                DialogButton("LaserWriter Utility...", minWidth: 136) { [self] in
                    appState.openLaserWriterUtilityWindow()
                }
            ]
            if destKind != .cupsPrinter {
                leadingButtons.append(
                    DialogButton("Open Folder", minWidth: 96) { [self] in
                        printing.openOutputFolder()
                    }
                )
            }
            DialogButtonBar(
                leading: leadingButtons,
                trailing: [
                    DialogButton("Clear History", minWidth: 96, enabled: !printing.receivedJobs.isEmpty) { [self] in
                        printing.clearJobHistory()
                    },
                    DialogButton("Reveal Output", minWidth: 100, enabled: canOpenJob) { [self] in
                        printing.revealSelectedJob()
                    },
                    DialogButton("Open Output", minWidth: 96, enabled: canOpenJob) { [self] in
                        printing.openSelectedJob()
                    },
                ],
                spacing: 8
            )
        }
    }

    @UIBuilder private func renderPrinterStatusCell(
        name: String,
        printerType: ClassicPrinterType?,
        enabled: Bool,
        isRunning: Bool,
        activeDetail: String
    ) -> Void {
        let iconTex = printerType.map { SystemIconTextures.shared.printerIcon(for: $0, large: false) }
            ?? SystemIconTextures.shared.laserWriter16
        Image(textureID: iconTex, size: ImVec2(14, 14))
        SameLine(spacing: 5)
        if !enabled {
            TextDisabled("\(name): Off")
        } else if isRunning {
            Text("\(name): \(activeDetail)")
        } else {
            Text("\(name): Ready (Off)")
        }
    }

    private func destinationSummary(_ destKind: PrintDestinationKind) -> String {
        switch destKind {
        case .savePDF:
            return "Output: PDF"
        case .savePNG:
            return "Output: PNG"
        case .savePostScript:
            return "Output: Raw / PostScript"
        case .cupsPrinter:
            let name = printing.cupsPrinterName.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? "Output: CUPS" : "CUPS: \(name)"
        }
    }
}
