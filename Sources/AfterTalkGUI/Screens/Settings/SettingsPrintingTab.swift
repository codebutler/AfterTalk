// SettingsPrintingTab.swift
// AfterTalkGUI
//
// Settings > Printing, with a tab for each list of printers, and one for all settings.

import Foundation
import AirPrintBridge
import RetroProxy
import AfterTalkClient
import SwiftImGui
import CImGui
import AFPServer
import AppleTalkCore
import AppleTalkP2P
import PAPProtocol

extension SettingsScreen {
    // MARK: - Pane 3: Printing

    @UIBuilder func renderPrintingHeader(width: Float) -> Void {
        let subtitle: String
        let control: SettingsServiceControl

        if printing.isAnyRunning {
            subtitle = runningPrintersSummary
            control = .running { [self] in printing.stopAllPrintServices() }
        } else if printing.isAnyStarting {
            subtitle = runningPrintersSummary
            control = .starting { [self] in printing.stopAllPrintServices() }
        } else {
            subtitle = !printing.statusMessage.isEmpty && printing.statusMessage != "Virtual Printers are off."
                ? printing.statusMessage
                : "Offers printers to vintage Macs, and AppleTalk printers to phones and computers."
            let canStart = printing.canStartVirtualPrinters || printing.canStartAirPrintBridge
            control = .stopped(canStart: canStart) { [self] in
                printing.startEnabledPrintServices(on: appState.serviceNetworks)
            }
        }

        renderPaneHeader(
            id: "printing",
            icon: SystemIconTextures.shared.laserWriter32,
            title: printing.statusTitle,
            subtitle: subtitle,
            width: width,
            monitor: SettingsMonitorAction("Activity...", tooltip: "Open Printing Activity") { [self] in
                appState.openActivityWindow(of: appState.printSharingService)
            },
            serviceControl: control
        )
    }

    private var runningPrintersSummary: String {
        var parts: [String] = []
        if printing.isRunning || printing.isStarting {
            let count = printing.enabledPrinterTypes.count
            if count > 0 { parts.append("\(PlatinumForm.plural(count, "printer")) for vintage Macs") }
            if printing.enableLPR { parts.append("LPR") }
        }
        if printing.isAirPrintRunning || printing.isAirPrintStarting {
            parts.append("\(PlatinumForm.plural(printing.sharedAirPrintPrinters.count, "printer")) over AirPrint")
        }
        parts.append(PlatinumForm.plural(printing.receivedJobs.count, "print job"))
        return parts.joined(separator: ", ") + "."
    }

    @UIBuilder func renderPrintingBody(width: Float) -> Void {
        let tabInnerWidth = max(320, width - 24)

        let tabs = PlatformCapabilities.supportsAirPrintBridge
            ? ["Virtual Printers", "AirPrint", "Settings"] : ["Virtual Printers", "Settings"]
        let tab = tabs[max(0, min(Int(printing.selectedSettingsTab), tabs.count - 1))]

        PlatinumTabView(
            "##settings_printing_tabs",
            tabs: tabs,
            selection: printing.$selectedSettingsTab,
            width: width,
            height: -2
        ) { [self] in
            switch tab {
            case "Virtual Printers":
                renderVirtualPrintersTab(width: tabInnerWidth)
            case "AirPrint":
                renderAirPrintTab(width: tabInnerWidth)
            default:
                renderPrintingSettingsTab(width: tabInnerWidth)
            }
        }
    }

    /// What is wrong with the virtual printers, or "".
    private var virtualPrintersProblem: String {
        printing.errorMessage.isEmpty ? printing.networkWarning : printing.errorMessage
    }

    /// What is wrong with the printers that are offered over AirPrint, or "".
    private var airPrintProblem: String {
        printing.airPrintErrorMessage.isEmpty
            ? NetworkInterfaceDisplay.problems(of: printing.airPrintNetworks) : printing.airPrintErrorMessage
    }

    // MARK: - Virtual Printers

    @UIBuilder private func renderVirtualPrintersTab(width: Float) -> Void {
        BottomDockedLayout("##virtual_printers_tab", spacing: 8, minContentHeight: 160) { [self] tableHeight in
            ListTable("##virtual_printers_table", columns: 4, size: ImVec2(width, tableHeight)) { [self] in
                renderPrinterColumns()
                let printers = ClassicPrinterType.hostable
                ForEachIndex(printers.indices) { [self] i in
                    let printer = printers[i]
                    ListTableRow(selected: false)
                    TableNextColumn()
                    Checkbox("##virtual_printer_on_\(i)", value: Binding(
                        get: { printing.enabledPrinters.contains(printer) },
                        set: { [self] in
                            printing.togglePrinter(printer, enabled: $0)
                            printing.applyPrinterChange(on: appState.serviceNetworks, turnedOn: $0)
                        }
                    ))
                    TableNextColumn()
                    renderPrinterIcon(printer)
                    Text(printing.chooserName(of: printer))
                    renderPrinterDetails([printer.displayName, virtualPrinterOutput], selected: false)
                }
            }
        } footer: { [self] in
            renderPaneFooter(
                error: virtualPrintersProblem,
                linksPrefix: "Vintage Mac software:",
                links: [
                    ExternalLinkItem(label: "LaserWriter 8", url: "https://macintoshgarden.org/apps/laserwriter-driverssofts"),
                    ExternalLinkItem(label: "ImageWriter", url: "https://macintoshgarden.org/apps/appletalk-imagewriter-701"),
                ]
            )
        }
    }

    // MARK: - AirPrint

    @UIBuilder private func renderAirPrintTab(width: Float) -> Void {
        BottomDockedLayout("##airprint_tab", spacing: 8, minContentHeight: 160) { [self] tableHeight in
            ListTable("##airprint_printers_table", columns: 4, size: ImVec2(width, tableHeight)) { [self] in
                renderPrinterColumns()
                let printers = printing.airPrintPrinters
                ForEachIndex(printers.indices) { [self] i in renderAirPrintRow(i, printers[i]) }
                if printers.isEmpty {
                    TableNextRow()
                    TableNextColumn()
                    TableNextColumn()
                    TextDisabled("No AppleTalk printers found yet.")
                }
            }
        } footer: { [self] in
            renderAirPrintButtons(width: width)
            renderPaneError(airPrintProblem)
            renderAirPrintPrinterModal()
        }
    }

    /// Both lists have the same columns.
    @UIBuilder private func renderPrinterColumns() -> Void {
        TableSetupColumn("On", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 36)
        TableSetupColumn("Printer", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.60)
        TableSetupColumn("Type", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 120)
        TableSetupColumn("Prints To", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.40)
        TableSetupScrollFreeze(cols: 0, rows: 1)
        TableHeadersRow()
    }

    @UIBuilder private func renderPrinterIcon(_ type: ClassicPrinterType) -> Void {
        let rowStartY = UI.cursorPos.y
        SetCursorPosY(rowStartY + 2)
        Image(textureID: SystemIconTextures.shared.printerIcon(for: type, large: false), size: ImVec2(14, 14))
        SameLine(spacing: 5)
        SetCursorPosY(rowStartY)
        AlignTextToFramePadding()
    }

    @UIBuilder private func renderPrinterDetails(_ details: [String], selected: Bool) -> Void {
        ForEachIndex(details.indices) { i in
            TableNextColumn()
            Text(details[i])
                .alignTextToFramePadding()
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumRowTextColor(selected: selected))
        }
    }

    /// Where the jobs of the virtual printers go, in a word or two.
    private var virtualPrinterOutput: String {
        switch PrintDestinationKind(rawValue: printing.destinationKind) ?? .savePDF {
        case .savePDF: "PDF"
        case .savePNG: "PNG"
        case .savePostScript: "Raw / PostScript"
        case .cupsPrinter: printing.cupsPrinterName.isEmpty ? "CUPS" : printing.cupsPrinterName
        }
    }

    @UIBuilder private func renderAirPrintRow(_ row: Int, _ printer: AirPrintBridgedPrinterConfig) -> Void {
        let isSelected = printing.selectedAirPrintPrinterIndex == Int32(row)
        ListTableRow(selected: isSelected)

        TableNextColumn()
        Checkbox("##airprint_printer_on_\(row)", value: Binding(
            get: { printer.enabled },
            set: { [self] in
                printing.toggleAirPrintPrinter(at: row, enabled: $0)
                printing.applyAirPrintChange(on: appState.serviceNetworks, turnedOn: $0)
            }
        ))

        TableNextColumn()
        renderPrinterIcon(printer.printerType)
        Selectable(
            "\(printer.displayName)##airprint_printer_\(row)",
            selected: .constant(isSelected),
            flags: ImGuiSelectableFlags(
                ImGuiSelectableFlags_SpanAllColumns.rawValue |
                ImGuiSelectableFlags_AllowOverlap.rawValue |
                ImGuiSelectableFlags_AllowDoubleClick.rawValue
            )
        ) {
            printing.selectedAirPrintPrinterIndex = Int32(row)
        }
        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumRowTextColor(selected: isSelected))
        .styleColor(ImGuiCol(ImGuiCol_Header.rawValue), ImVec4(0, 0, 0, 0))
        .styleColor(ImGuiCol(ImGuiCol_HeaderHovered.rawValue), ImVec4(0, 0, 0, 0))
        .styleColor(ImGuiCol(ImGuiCol_HeaderActive.rawValue), ImVec4(0, 0, 0, 0))
        .onDoubleClicked {
            printing.selectedAirPrintPrinterIndex = Int32(row)
            printing.editSelectedAirPrintPrinter()
        }

        renderPrinterDetails([
            printer.printerType.displayName,
            printer.address.isEmpty ? printer.appleTalkTarget
                : printer.zone == "*" ? printer.address : "\(printer.address) (@\(printer.zone))",
        ], selected: isSelected)
    }

    @UIBuilder private func renderAirPrintButtons(width: Float) -> Void {
        let selected = Int(printing.selectedAirPrintPrinterIndex)
        let canChange = printing.airPrintPrinters.indices.contains(selected)
        ListButtonBar(
            id: "airprint_printers",
            width: width,
            add: .init(tooltip: "Add an AppleTalk printer to offer over AirPrint.") { [self] in
                printing.addAirPrintPrinter()
            },
            edit: .init(enabled: canChange) { [self] in
                printing.editSelectedAirPrintPrinter()
            },
            remove: .init(enabled: canChange) { [self] in
                let wasShared = printing.airPrintPrinters[selected].enabled
                printing.removeSelectedAirPrintPrinter()
                if wasShared { printing.applyAirPrintChange(on: appState.serviceNetworks) }
            },
            others: [
                .init(
                    "Find Printers", enabled: !printing.isScanningAirPrintPrinters,
                    tooltip: "Look for AppleTalk printers on your network to offer over AirPrint."
                ) { [self] in
                    if printing.mergeDiscoveredPrinters(appState.chooserPrinters.printers) {
                        printing.applyAirPrintChange(on: appState.serviceNetworks)
                    }
                    printing.refreshAirPrintPrinters(on: appState.serviceNetworks)
                },
            ]
        )
    }

    @UIBuilder private func renderAirPrintPrinterModal() -> Void {
        let isEditing = printing.airPrintDraft.index != nil
        let title = "\(isEditing ? "Edit" : "Add") AppleTalk Printer###airprint_printer_modal"
        OpenPopupTrigger(title, trigger: printing.$showAirPrintModal)
        PopupModal(title) { [self] in
            let startX = UI.cursorPos.x
            let modalWidth: Float = 416
            let labelX = PlatinumForm.labelColumnX(labels: ["Name:", "Address:", "Type:", "Color:"], startX: startX, gap: 10)
            let fieldWidth = max(180, startX + modalWidth - labelX)
            let types = PrinterDrivers.supportedTypes

            Text("Name:").alignTextToFramePadding()
            SameLine(offsetFromStartX: labelX)
            SetNextItemWidth(fieldWidth)
            InputText("##airprint_modal_name", text: Binding(
                get: { printing.airPrintDraft.name }, set: { printing.airPrintDraft.name = $0 }
            ))

            Text("Address:").alignTextToFramePadding()
            SameLine(offsetFromStartX: labelX)
            SetNextItemWidth(fieldWidth)
            InputTextWithHint("##airprint_modal_target", hint: "name in the Chooser, or net.node.socket", text: Binding(
                get: { printing.airPrintDraft.target }, set: { printing.airPrintDraft.target = $0 }
            ))

            Text("Type:").alignTextToFramePadding()
            SameLine(offsetFromStartX: labelX)
            Combo(
                "##airprint_modal_type",
                currentItem: Binding<Int32>(
                    get: { Int32(types.firstIndex(of: printing.airPrintDraft.type) ?? 0) },
                    set: {
                        let type = types[max(0, min(Int($0), types.count - 1))]
                        guard type != printing.airPrintDraft.type else { return }
                        printing.airPrintDraft.type = type
                        printing.airPrintDraft.color = AirPrintBridgedPrinterConfig.defaultColorSupport(for: type)
                    }
                ),
                items: types.map(\.displayName)
            )
            .itemWidth(fieldWidth)

            Text("Color:").alignTextToFramePadding()
            SameLine(offsetFromStartX: labelX)
            Checkbox("Prints in color", value: Binding(
                get: { printing.airPrintDraft.color }, set: { printing.airPrintDraft.color = $0 }
            ))

            DialogButtonBar(
                trailing: [
                    DialogButton("Cancel", minWidth: 80) {
                        CloseCurrentPopup.now()
                    },
                    DialogButton(
                        isEditing ? "Save" : "Add", minWidth: 80, enabled: printing.airPrintDraft.isComplete, isDefault: true
                    ) { [self] in
                        let isNew = !isEditing
                        if printing.saveAirPrintDraft() {
                            printing.applyAirPrintChange(on: appState.serviceNetworks, turnedOn: isNew)
                        }
                        CloseCurrentPopup.now()
                    },
                ],
                width: modalWidth
            )
        }
    }

    // MARK: - Tab 1: Settings

    @UIBuilder private func renderPrintingSettingsTab(width: Float) -> Void {
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Destination:", "Output Folder:", "CUPS Printer:", "Paper:", "Listen:", "Zone:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(140, width - 20 - labelColX)

        renderPrintOutputSettings(width: width, labelColX: labelColX, fieldWidth: fieldWidth)
        Spacing()
        renderLPRSettings(width: width)
        if PlatformCapabilities.supportsAirPrintBridge {
            Spacing()
            renderAirPrintSettings(width: width, labelColX: labelColX, fieldWidth: fieldWidth)
        }

        renderPaneError(virtualPrintersProblem.isEmpty ? airPrintProblem : virtualPrintersProblem)
    }

    @UIBuilder private func renderPrintOutputSettings(width: Float, labelColX: Float, fieldWidth: Float) -> Void {
        let destKind = PrintDestinationKind(rawValue: printing.destinationKind) ?? .savePDF
        let destBinding = Binding<Int32>(
            get: { printing.destinationKind },
            set: { newValue in
                guard newValue != printing.destinationKind else { return }
                printing.destinationKind = newValue
                printing.persistConfig()
                if newValue == PrintDestinationKind.cupsPrinter.rawValue {
                    printing.refreshCUPSPrinters()
                }
            }
        )

        PlatinumGroupBox("Output Destination", width: width) { [self] in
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
                        : printing.cupsPrinterName + (printers.contains(printing.cupsPrinterName) ? "" : " (unavailable)")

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
                    BeginDisabled(!PlatformBridge.supportsFolderPaths) { [self] in
                        Button("Choose...", size: ImVec2(chooseW, 0)) { [self] in
                            let printing = self.printing
                            PlatformBridge.chooseOpenURLsAsync(
                                title: "Choose Print Output Folder",
                                prompt: "Select Folder",
                                canChooseFiles: false,
                                canChooseDirectories: true,
                                allowsMultipleSelection: false
                            ) { urls in
                                if let url = urls.first {
                                    printing.outputDirectory = url.path
                                    printing.persistConfig()
                                }
                            }
                        }
                    }
                }

                let greenBarBinding = Binding<Bool>(
                    get: { printing.imageWriterGreenBar },
                    set: { printing.imageWriterGreenBar = $0; printing.persistConfig() }
                )
                Text("Paper:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                Checkbox("Use classic green-bar paper for ImageWriters", value: greenBarBinding)
            }
        }
    }

    @UIBuilder private func renderLPRSettings(width: Float) -> Void {
        PlatinumGroupBox("LPR", width: width) { [self] in
            BeginDisabled(printing.isRunning || printing.isStarting) { [self] in
                let lprBinding = Binding<Bool>(
                    get: { printing.enableLPR },
                    set: { printing.enableLPR = $0; printing.persistConfig() }
                )
                let lprPortBinding = Binding<String>(
                    get: { printing.lprPort },
                    set: { printing.lprPort = String($0.filter(\.isNumber).prefix(5)); printing.persistConfig() }
                )
                Checkbox("Accept print jobs over LPR (TCP/IP)", value: lprBinding)
                SameLine(spacing: 14)
                BeginDisabled(!printing.enableLPR) {
                    Text("Port:").alignTextToFramePadding()
                    SameLine(spacing: 6)
                    SetNextItemWidth(60)
                    InputText("##pap_lpr_port", text: lprPortBinding)
                }
            }

            if printing.enableLPR {
                if PlatformCapabilities.isBrowserHosted, let port = printing.parsedLPRPort {
                    Caption("LPR listens on virtual TCP 10.0.2.1:\(port) (Mac OS 8.1–9 Desktop Printer Utility).", wrapped: true)
                } else if let port = printing.parsedLPRPort, port < 1024 {
                    Caption("LPR port \(port) requires elevated privileges; use e.g. 1515 without root.", wrapped: true)
                }
            }
        }
    }

    @UIBuilder private func renderAirPrintSettings(width: Float, labelColX: Float, fieldWidth: Float) -> Void {
        PlatinumGroupBox("AirPrint", width: width) { [self] in
            BeginDisabled(printing.isAirPrintRunning || printing.isAirPrintStarting) { [self] in
                let hostBinding = Binding<String>(
                    get: { printing.airPrintBindHost },
                    set: { printing.airPrintBindHost = $0; printing.persistConfig() }
                )
                let portBinding = Binding<String>(
                    get: { printing.airPrintPort },
                    set: { printing.airPrintPort = String($0.filter(\.isNumber).prefix(5)); printing.persistConfig() }
                )
                let bonjourBinding = Binding<Bool>(
                    get: { printing.airPrintEnableBonjour },
                    set: { printing.airPrintEnableBonjour = $0; printing.persistConfig() }
                )
                let portLabelW = UI.calcTextSize("Port:").x
                let bonjourW: Float = 148
                let hostW = max(100, fieldWidth - portLabelW - 76 - bonjourW)

                Text("Listen:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(hostW)
                InputText("##airprint_bind_host", text: hostBinding)
                SameLine(spacing: 10)
                Text("Port:").alignTextToFramePadding()
                SameLine(spacing: 4)
                SetNextItemWidth(60)
                InputText("##airprint_port", text: portBinding)
                SameLine(spacing: 12)
                Checkbox("Bonjour (_ipp._tcp)", value: bonjourBinding)

                let zoneBinding = Binding<String>(
                    get: { printing.airPrintZone },
                    set: { printing.airPrintZone = $0; printing.persistConfig() }
                )

                Text("Zone:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(hostW)
                InputText("##airprint_zone", text: zoneBinding)
            }

            if let port = printing.parsedAirPrintPort, port < 1024 {
                Caption("Port \(port) requires elevated privileges; default 8631 works without root and advertises via Bonjour.", wrapped: true)
            }
        }
    }
}
