// SettingsPrintingTab.swift
// AfterTalkGUI
//
// Settings > Printing, in three tabs: the list of virtual printers, the list of AppleTalk printers that are shared
// over AirPrint, and the settings for both.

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
        let title: String
        let subtitle: String
        let control: SettingsServiceControl

        if printing.isAnyRunning {
            let jobSuffix = "\(PlatinumForm.plural(printing.receivedJobs.count, "print job"))."
            if printing.isRunning && printing.isAirPrintRunning {
                title = "Virtual Printers & AirPrint are on."
                let virtualCount = max(printing.enabledPrinterTypes.count, printing.enableLPR ? 1 : 0)
                let airPrintCount = printing.sharedAirPrintPrinters.count
                let addr = printing.airPrintBoundAddress.isEmpty ? ":\(printing.airPrintPort)" : printing.airPrintBoundAddress
                subtitle = "Virtual: \(PlatinumForm.plural(virtualCount, "printer")), AirPrint \(addr) (\(PlatinumForm.plural(airPrintCount, "printer"))), \(jobSuffix)"
            } else if printing.isAirPrintRunning {
                title = "AirPrint Bridge is on."
                let count = printing.sharedAirPrintPrinters.count
                let addr = printing.airPrintBoundAddress.isEmpty ? ":\(printing.airPrintPort)" : printing.airPrintBoundAddress
                subtitle = "Listening on \(addr), \(PlatinumForm.plural(count, "printer")), \(jobSuffix)"
            } else {
                let activeCount = printing.enabledPrinterTypes.count
                title = activeCount > 1 ? "Virtual Printers are on." : "Virtual Printer is on."
                let summary = printing.activePrinterSummary.isEmpty
                    ? printing.enabledPrinterTypes.map(\.displayName).joined(separator: ", ")
                    : printing.activePrinterSummary
                subtitle = "Advertising \(summary.isEmpty ? "LPR" : summary), \(jobSuffix)"
            }
            control = .running { [self] in printing.stopAllPrintServices() }
        } else if printing.isAnyStarting {
            title = printing.isAirPrintStarting && !printing.isStarting
                ? "Starting AirPrint Bridge..."
                : "Starting Virtual Printers and AirPrint..."
            subtitle = printing.isAirPrintStarting && !printing.isStarting
                ? "Binding IPP 2.0 listener and advertising via Bonjour..."
                : "Registering AppleTalk printers via NBP..."
            control = .starting { [self] in printing.stopAllPrintServices() }
        } else {
            title = printing.selectedSettingsTab == 1
                ? "AirPrint Bridge is off."
                : "Virtual Printers are off."
            if !printing.statusMessage.isEmpty && printing.statusMessage != "Virtual Printers are off." {
                subtitle = printing.statusMessage
            } else if printing.selectedSettingsTab == 1 {
                subtitle = "Shares discovered Classic AppleTalk printers to iOS, iPadOS, and macOS over AirPrint/IPP 2.0."
            } else if !printing.receivedJobs.isEmpty {
                subtitle = "\(PlatinumForm.plural(printing.receivedJobs.count, "recent print job")), PAP, LPR & AirPrint ready."
            } else {
                subtitle = "Accepts print jobs of vintage Macs over PAP/LPR or shares AppleTalk printers via AirPrint."
            }
            let canStart = printing.canStartVirtualPrinters
                || printing.canStartAirPrintBridge
            control = .stopped(canStart: canStart) { [self] in
                printing.startEnabledPrintServices(on: appState.serviceNetworks)
            }
        }

        renderPaneHeader(
            id: "printing",
            icon: SystemIconTextures.shared.laserWriter32,
            title: title,
            subtitle: subtitle,
            width: width,
            monitor: SettingsMonitorAction("Activity...", tooltip: "Open Printing Activity") { [self] in
                appState.openActivityWindow(of: appState.printSharingService)
            },
            serviceControl: control
        )
    }

    @UIBuilder func renderPrintingBody(width: Float) -> Void {
        let tabInnerWidth = max(320, width - 24)

        PlatinumTabView(
            "##settings_printing_tabs",
            tabs: ["Virtual Printers", "AirPrint Bridge", "Settings"],
            selection: printing.$selectedSettingsTab,
            width: width,
            height: -2
        ) { [self] in
            switch printing.selectedSettingsTab {
            case 0:
                renderVirtualPrintersTab(width: tabInnerWidth)
            case 1:
                renderAirPrintBridgeTab(width: tabInnerWidth)
            default:
                renderPrintingSettingsTab(width: tabInnerWidth)
            }
        }
    }

    // MARK: - Tab 0: Virtual Printers

    @UIBuilder private func renderVirtualPrintersTab(width: Float) -> Void {
        BottomDockedLayout("##printing_virtual_tab", spacing: 8, minContentHeight: 160) { [self] tableHeight in
            ListTable("##virtual_printers_table", columns: 4, size: ImVec2(width, tableHeight)) { [self] in
                renderVirtualPrinterTable()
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

    private var virtualPrintersProblem: String {
        printing.errorMessage.isEmpty ? printing.networkWarning : printing.errorMessage
    }

    @UIBuilder private func renderVirtualPrinterTable() -> Void {
        TableSetupColumn("On", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 44)
        TableSetupColumn("Printer", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.40)
        TableSetupColumn("Type", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 112)
        TableSetupColumn("Name in Chooser", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.60)
        TableSetupScrollFreeze(cols: 0, rows: 1)
        TableHeadersRow()

        let printers = ClassicPrinterType.hostable
        ForEachIndex(printers.indices) { [self] i in
            let printer = printers[i]
            ListTableRow(selected: false)

            TableNextColumn()
            let onBinding = Binding<Bool>(
                get: { printing.enabledPrinters.contains(printer) },
                set: { [self] in
                    printing.togglePrinter(printer, enabled: $0)
                    printing.applyPrinterChange(on: appState.serviceNetworks)
                }
            )
            Checkbox("##vp_on_\(printer.rawValue)", value: onBinding)

            TableNextColumn()
            let rowStartY = UI.cursorPos.y
            SetCursorPosY(rowStartY + 2)
            Image(textureID: SystemIconTextures.shared.printerIcon(for: printer, large: false), size: ImVec2(14, 14))
            SameLine(spacing: 5)
            SetCursorPosY(rowStartY)
            Text(printer.displayName).alignTextToFramePadding()

            TableNextColumn()
            Text(printer.kind.displayName).alignTextToFramePadding()

            TableNextColumn()
            Text(printing.chooserName(of: printer)).alignTextToFramePadding()
        }
    }

    // MARK: - Tab 1: AirPrint / IPP 2.0 Bridge

    @UIBuilder private func renderAirPrintBridgeTab(width: Float) -> Void {
        let supported = PlatformCapabilities.supportsAirPrintBridge

        BottomDockedLayout("##airprint_pane", spacing: 8, minContentHeight: 160) { [self] tableHeight in
            BeginDisabled(!supported) { [self] in
                ListTable("##airprint_printers_table", columns: 5, size: ImVec2(width, tableHeight)) { [self] in
                    renderAirPrintPrinterTable()
                }
            }
        } footer: { [self] in
            BeginDisabled(!supported) { [self] in
                renderAirPrintPrinterControls(width: width)
            }
            if !supported {
                Caption("AirPrint Bridge requires the native macOS or Linux desktop app.", wrapped: true)
            }
            renderPaneError(airPrintProblem)
        }
    }

    private var airPrintProblem: String {
        printing.airPrintErrorMessage.isEmpty
            ? NetworkInterfaceDisplay.problems(of: printing.airPrintNetworks)
            : printing.airPrintErrorMessage
    }

    @UIBuilder private func renderAirPrintPrinterTable() -> Void {
        TableSetupColumn("Share", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 44)
        TableSetupColumn("Printer Name", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.44)
        TableSetupColumn("Type", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 112)
        TableSetupColumn("AppleTalk Address", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.30)
        TableSetupColumn("Color", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 46)
        TableSetupScrollFreeze(cols: 0, rows: 1)
        TableHeadersRow()

        if printing.airPrintPrinters.isEmpty {
            TableNextRow()
            TableNextColumn()
            TableNextColumn()
            TextDisabled("No printers listed. Click Refresh or add one below.")
            TableNextColumn()
            TableNextColumn()
            TableNextColumn()
        } else {
            ForEachIndex(0..<printing.airPrintPrinters.count) { [self] i in
                let item = printing.airPrintPrinters[i]
                let isSelected = (printing.selectedAirPrintPrinterIndex == Int32(i))
                let rowTextCol = UI.platinumRowTextColor(selected: isSelected)

                ListTableRow(selected: isSelected)

                // Col 0: Share via AirPrint checkbox
                TableNextColumn()
                let shareBinding = Binding<Bool>(
                    get: { i < printing.airPrintPrinters.count ? printing.airPrintPrinters[i].enabled : false },
                    set: { [self] in
                        printing.toggleAirPrintPrinter(at: i, enabled: $0)
                        printing.applyAirPrintChange(on: appState.serviceNetworks)
                    }
                )
                Checkbox("##ap_share_\(i)", value: shareBinding)

                // Col 1: Printer Name + Classic icon
                TableNextColumn()
                let rowStartY = UI.cursorPos.y
                SetCursorPosY(rowStartY + 2)
                Image(
                    textureID: SystemIconTextures.shared.printerIcon(for: item.printerType, large: false),
                    size: ImVec2(14, 14)
                )
                SameLine(spacing: 5)
                SetCursorPosY(rowStartY)
                AlignTextToFramePadding()
                Selectable(
                    "\(item.displayName)##ap_row_\(i)",
                    selected: .constant(isSelected),
                    flags: ImGuiSelectableFlags(
                        ImGuiSelectableFlags_SpanAllColumns.rawValue |
                        ImGuiSelectableFlags_AllowOverlap.rawValue
                    )
                ) {
                    printing.selectedAirPrintPrinterIndex = Int32(i)
                }
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowTextCol)
                .styleColor(ImGuiCol(ImGuiCol_Header.rawValue), ImVec4(0, 0, 0, 0))
                .styleColor(ImGuiCol(ImGuiCol_HeaderHovered.rawValue), ImVec4(0, 0, 0, 0))
                .styleColor(ImGuiCol(ImGuiCol_HeaderActive.rawValue), ImVec4(0, 0, 0, 0))

                // Col 2: Classic Printer Type
                TableNextColumn()
                Text(item.printerType.displayName)
                    .alignTextToFramePadding()
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowTextCol)

                // Col 3: AppleTalk Address / Target
                TableNextColumn()
                let targetLabel: String = {
                    if !item.address.isEmpty {
                        return item.zone == "*" ? item.address : "\(item.address) (@\(item.zone))"
                    }
                    return item.appleTalkTarget
                }()
                Text(targetLabel)
                    .alignTextToFramePadding()
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowTextCol)
                    .tooltip("\(item.appleTalkTarget), IPP: /\(item.resourcePath)")

                // Col 4: Color support checkbox
                TableNextColumn()
                let colorBinding = Binding<Bool>(
                    get: { i < printing.airPrintPrinters.count ? printing.airPrintPrinters[i].colorSupported : false },
                    set: { [self] in
                        printing.toggleAirPrintPrinterColor(at: i, color: $0)
                        if item.enabled { printing.applyAirPrintChange(on: appState.serviceNetworks) }
                    }
                )
                Checkbox("##ap_color_\(i)", value: colorBinding)
            }
        }
    }

    @UIBuilder private func renderAirPrintPrinterControls(width boxInnerWidth: Float) -> Void {
        let nameBinding = Binding<String>(
            get: { printing.airPrintDraftName },
            set: { printing.airPrintDraftName = $0 }
        )
        let targetBinding = Binding<String>(
            get: { printing.airPrintDraftTarget },
            set: { printing.airPrintDraftTarget = $0 }
        )
        let typeBinding = Binding<Int32>(
            get: { printing.airPrintDraftTypeIndex },
            set: { printing.airPrintDraftTypeIndex = $0 }
        )

        let addW: Float = 52
        let removeW: Float = 66
        let refreshW: Float = 76
        let typeW: Float = 114
        let availInput = max(120, boxInnerWidth - addW - removeW - refreshW - typeW - 30)
        let nameW = (availInput * 0.48).rounded(.down)
        let targetW = max(60, availInput - nameW)

        SetNextItemWidth(nameW)
        InputTextWithHint("##ap_draft_name", hint: "Display Name", text: nameBinding)
        SameLine(spacing: 6)
        SetNextItemWidth(targetW)
        InputTextWithHint("##ap_draft_target", hint: "NBP or net.node.sock", text: targetBinding)
        SameLine(spacing: 6)
        Combo(
            "##ap_draft_type",
            currentItem: typeBinding,
            items: PrinterDrivers.supportedTypes.map(\.displayName)
        )
        .itemWidth(typeW)
        SameLine(spacing: 6)
        let canAdd = !printing.airPrintDraftTarget.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        BeginDisabled(!canAdd) { [self] in
            Button("Add", size: ImVec2(addW, 0)) { [self] in
                printing.addManualAirPrintPrinter()
                printing.applyAirPrintChange(on: appState.serviceNetworks)
            }
        }
        SameLine(spacing: 6)
        let canRemove = printing.selectedAirPrintPrinterIndex >= 0
            && Int(printing.selectedAirPrintPrinterIndex) < printing.airPrintPrinters.count
        BeginDisabled(!canRemove) { [self] in
            Button("Remove", size: ImVec2(removeW, 0)) { [self] in
                let wasShared = printing.airPrintPrinters[Int(printing.selectedAirPrintPrinterIndex)].enabled
                printing.removeSelectedAirPrintPrinter()
                if wasShared { printing.applyAirPrintChange(on: appState.serviceNetworks) }
            }
        }
        SameLine(spacing: 6)
        BeginDisabled(printing.isScanningAirPrintPrinters) { [self] in
            let scanLabel = printing.isScanningAirPrintPrinters ? "Scanning..." : "Refresh"
            Button("\(scanLabel)###ap_refresh", size: ImVec2(refreshW, 0)) { [self] in
                printing.mergeDiscoveredPrinters(appState.chooserPrinters.printers)
                printing.refreshAirPrintPrinters(on: appState.serviceNetworks)
            }
        }
    }

    // MARK: - Tab 2: Settings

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
        Spacing()
        renderAirPrintSettings(width: width, labelColX: labelColX, fieldWidth: fieldWidth)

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
        let supported = PlatformCapabilities.supportsAirPrintBridge
        PlatinumGroupBox("AirPrint Bridge", width: width) { [self] in
            BeginDisabled(printing.isAirPrintRunning || printing.isAirPrintStarting || !supported) { [self] in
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

            if supported, let port = printing.parsedAirPrintPort, port < 1024 {
                Caption("Port \(port) requires elevated privileges; default 8631 works without root and advertises via Bonjour.", wrapped: true)
            }
        }
    }
}
