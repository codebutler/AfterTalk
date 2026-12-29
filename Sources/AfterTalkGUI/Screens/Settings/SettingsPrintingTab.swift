// SettingsPrintingTab.swift
// AfterTalkGUI
//
// Settings Tab 3: Printing with Classic Mac OS 9 CDEF 8 tabs:
// - Virtual Printers: Multi-Printer Classic AppleTalk PAP + RFC 1179 LPR sharing
//   (LaserWriter, ImageWriter II, ImageWriter LQ, HP DeskWriter, Color StyleWriter)
// - AirPrint Bridge:  Share discovered or manually configured AppleTalk printers to
//   modern iOS, iPadOS, and macOS devices over IPP 2.0 + Bonjour (`_ipp._tcp` +
//   `_universal._sub._ipp._tcp`).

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
    // MARK: - Pane 3: Printing (Virtual Classic AppleTalk Printers & AirPrint Bridge)

    private var effectivePrintInterface: String {
        let printInterfaces = appState.printSharingInterfaces
        if !printing.selectedInterface.isEmpty && printInterfaces.contains(printing.selectedInterface) {
            return printing.selectedInterface
        }
        if !appState.selectedInterfaceName.isEmpty && printInterfaces.contains(appState.selectedInterfaceName) {
            return appState.selectedInterfaceName
        }
        return printInterfaces.first ?? ""
    }

    private var effectiveAirPrintInterface: String {
        let printInterfaces = appState.printSharingInterfaces
        if !printing.airPrintInterface.isEmpty && printInterfaces.contains(printing.airPrintInterface) {
            return printing.airPrintInterface
        }
        return effectivePrintInterface
    }

    @UIBuilder func renderPrintingHeader(width: Float) -> Void {
        let printInterfaces = appState.printSharingInterfaces
        let iface = effectivePrintInterface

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
                subtitle = "Virtual: \(PlatinumForm.plural(virtualCount, "printer")) · AirPrint \(addr) (\(PlatinumForm.plural(airPrintCount, "printer"))) · \(jobSuffix)"
            } else if printing.isAirPrintRunning {
                title = "AirPrint Bridge is on."
                let count = printing.sharedAirPrintPrinters.count
                let addr = printing.airPrintBoundAddress.isEmpty ? ":\(printing.airPrintPort)" : printing.airPrintBoundAddress
                subtitle = "Listening on \(addr) · \(PlatinumForm.plural(count, "printer")) · \(jobSuffix)"
            } else {
                let activeCount = printing.enabledPrinterTypes.count
                title = activeCount > 1 ? "Virtual Printers are on." : "Virtual Printer is on."
                let summary = printing.activePrinterSummary.isEmpty
                    ? printing.enabledPrinterTypes.map(\.displayName).joined(separator: ", ")
                    : printing.activePrinterSummary
                subtitle = "Advertising \(summary.isEmpty ? "LPR" : summary) · \(jobSuffix)"
            }
            control = .running { [self] in printing.stopAllPrintServices() }
        } else if printing.isAnyStarting {
            title = printing.isAirPrintStarting && !printing.isStarting
                ? "Starting AirPrint Bridge..."
                : "Starting Printing Services..."
            subtitle = printing.isAirPrintStarting && !printing.isStarting
                ? "Binding IPP 2.0 listener and advertising via Bonjour..."
                : "Registering AppleTalk printers via NBP..."
            control = .starting { [self] in printing.stopAllPrintServices() }
        } else {
            title = printing.selectedSettingsTab == 1
                ? "AirPrint Bridge is off."
                : "Virtual Printers are off."
            if !printing.statusMessage.isEmpty && printing.statusMessage != "Virtual printers are off." {
                subtitle = printing.statusMessage
            } else if printing.selectedSettingsTab == 1 {
                subtitle = "Shares discovered Classic AppleTalk printers to iOS, iPadOS, and macOS over AirPrint/IPP 2.0."
            } else if !printing.receivedJobs.isEmpty {
                subtitle = "\(PlatinumForm.plural(printing.receivedJobs.count, "recent print job")) · PAP, LPR & AirPrint ready."
            } else {
                subtitle = "Accepts Classic Mac print jobs over PAP/LPR or shares AppleTalk printers via AirPrint."
            }
            let canStart = printing.canStartVirtualPrinters(availableInterfaces: printInterfaces)
                || printing.canStartAirPrintBridge(availableInterfaces: printInterfaces)
            control = .stopped(canStart: canStart) { [self] in
                printing.startEnabledPrintServices(
                    availableInterfaces: printInterfaces,
                    useXPC: appState.shouldUseHelper(forInterface: iface)
                )
            }
        }

        renderPaneHeader(
            id: "printing",
            icon: SystemIconTextures.shared.laserWriter32,
            title: title,
            subtitle: subtitle,
            width: width,
            monitor: SettingsMonitorAction("Activity...", tooltip: "Open Printing Activity") { [self] in
                appState.openPrintersWindow()
            },
            serviceControl: control
        )
    }

    @UIBuilder func renderPrintingBody(width: Float) -> Void {
        let tabInnerWidth = max(320, width - 24)

        PlatinumTabView(
            "##settings_printing_tabs",
            tabs: ["Virtual Printers", "AirPrint Bridge"],
            selection: printing.$selectedSettingsTab,
            width: width,
            height: -2
        ) { [self] in
            switch printing.selectedSettingsTab {
            case 0:
                renderVirtualPrintersTab(width: tabInnerWidth)
            default:
                renderAirPrintBridgeTab(width: tabInnerWidth)
            }
        }
    }

    // MARK: - Tab 0: Virtual Classic AppleTalk Printers & LPR

    @UIBuilder private func renderVirtualPrintersTab(width: Float) -> Void {
        let boxInnerWidth: Float = width - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Base Name:", "Share on:", "Destination:", "Output Folder:", "CUPS Printer:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(120, boxInnerWidth - labelColX)
        let printInterfaceItems = appState.printSharingInterfaceItems

        let ifaceBinding = Binding<String>(
            get: { effectivePrintInterface },
            set: { newBSD in
                printing.selectedInterface = newBSD
                printing.persistConfig()
            }
        )

        PlatinumGroupBox("Virtual Printers", width: width) { [self] in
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
                if PlatformCapabilities.isBrowserHosted, let port = printing.parsedLPRPort {
                    Caption("LPR listens on virtual TCP 10.0.2.1:\(port) (Mac OS 8.1–9 Desktop Printer Utility).", wrapped: true)
                } else if let port = printing.parsedLPRPort, port < 1024 {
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
        }

        renderPaneError(printing.errorMessage)

        renderBottomSoftwareLinks(
            prefix: "Classic Mac software:",
            links: [
                ExternalLinkItem(label: "LaserWriter 8", url: "https://macintoshgarden.org/apps/laserwriter-driverssofts"),
                ExternalLinkItem(label: "ImageWriter", url: "https://macintoshgarden.org/apps/appletalk-imagewriter-701"),
            ]
        )
    }

    // MARK: - Tab 1: AirPrint / IPP 2.0 Bridge

    @UIBuilder private func renderAirPrintBridgeTab(width: Float) -> Void {
        let boxInnerWidth: Float = width - 20
        let supported = PlatformCapabilities.supportsAirPrintBridge
        let locked = printing.isAirPrintRunning || printing.isAirPrintStarting || !supported
        let printInterfaces = appState.printSharingInterfaces
        let printInterfaceItems = appState.printSharingInterfaceItems
        let apIface = effectiveAirPrintInterface

        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Listen:", "Interface:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(140, boxInnerWidth - labelColX)

        // Group 1: AirPrint / IPP 2.0 Listener Configuration
        PlatinumGroupBox("AirPrint / IPP 2.0 Bridge", width: width) { [self] in
            BeginDisabled(locked) { [self] in
                let enableBinding = Binding<Bool>(
                    get: { supported && printing.enableAirPrintBridge },
                    set: { printing.enableAirPrintBridge = $0; printing.persistConfig() }
                )
                Checkbox("Enable AirPrint Bridge (expose AppleTalk printers over IPP 2.0 & Bonjour)", value: enableBinding)

                BeginDisabled(!supported || !printing.enableAirPrintBridge) { [self] in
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

                    let ifaceBinding = Binding<String>(
                        get: { apIface },
                        set: { newBSD in
                            printing.airPrintInterface = newBSD
                            printing.persistConfig()
                        }
                    )
                    let zoneBinding = Binding<String>(
                        get: { printing.airPrintZone },
                        set: { printing.airPrintZone = $0; printing.persistConfig() }
                    )
                    let zoneLabelW = UI.calcTextSize("Zone:").x
                    let ifaceW = max(120, fieldWidth - zoneLabelW - 92)

                    Text("Interface:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    NetworkInterfacePicker(
                        "##airprint_iface",
                        items: printInterfaceItems,
                        selectedBSDName: ifaceBinding,
                        width: ifaceW
                    )
                    SameLine(spacing: 10)
                    Text("Zone:").alignTextToFramePadding()
                    SameLine(spacing: 4)
                    SetNextItemWidth(76)
                    InputText("##airprint_zone", text: zoneBinding)
                }
            }

            if !supported {
                Caption("AirPrint Bridge requires the native macOS or Linux desktop app.", wrapped: true)
            } else if printing.isAirPrintRunning {
                Caption(printing.airPrintStatusMessage)
            } else if let port = printing.parsedAirPrintPort, port < 1024 {
                Caption("Port \(port) requires elevated privileges; default 8631 works without root and advertises via Bonjour.", wrapped: true)
            } else {
                Caption("Converts iOS, iPadOS & macOS AirPrint (PDF, Apple URF, PWG-Raster) to PostScript, ImageWriter, or PCL3.", wrapped: true)
            }
        }

        Spacing()

        // Group 2: Per-Printer "Share via AirPrint" Selection Table
        let errorReserve: Float = printing.airPrintErrorMessage.isEmpty ? 0 : 24
        let tableHeight = max(112, (UI.contentRegionAvail.y - 96 - errorReserve).rounded(.down))

        PlatinumGroupBox("AppleTalk Printers (Share via AirPrint)", width: width) { [self] in
            BeginDisabled(!supported || !printing.enableAirPrintBridge) { [self] in
                ListFontScope { [self] in
                    Table(
                        "##airprint_printers_table",
                        columns: 5,
                        flags: PlatinumForm.tableFlags,
                        outerSize: ImVec2(boxInnerWidth, tableHeight)
                    ) { [self] in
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

                                TableNextRow()
                                if isSelected {
                                    TableSetBgColor(
                                        target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                        color: UI.platinumRowHighlightU32()
                                    )
                                }

                                // Col 0: Share via AirPrint checkbox
                                TableNextColumn()
                                BeginDisabled(locked) { [self] in
                                    let shareBinding = Binding<Bool>(
                                        get: { i < printing.airPrintPrinters.count ? printing.airPrintPrinters[i].enabled : false },
                                        set: { printing.toggleAirPrintPrinter(at: i, enabled: $0) }
                                    )
                                    Checkbox("##ap_share_\(i)", value: shareBinding)
                                }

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
                                    .tooltip("\(item.appleTalkTarget) · IPP: /\(item.resourcePath)")

                                // Col 4: Color support checkbox
                                TableNextColumn()
                                BeginDisabled(locked) { [self] in
                                    let colorBinding = Binding<Bool>(
                                        get: { i < printing.airPrintPrinters.count ? printing.airPrintPrinters[i].colorSupported : false },
                                        set: { printing.toggleAirPrintPrinterColor(at: i, color: $0) }
                                    )
                                    Checkbox("##ap_color_\(i)", value: colorBinding)
                                }
                            }
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
                }

                Spacing()

                // Compact inline Add / Remove / Refresh controls
                BeginDisabled(locked) { [self] in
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
                        items: ClassicPrinterType.allCases.map(\.displayName)
                    )
                    .itemWidth(typeW)
                    SameLine(spacing: 6)
                    let canAdd = !printing.airPrintDraftTarget.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    BeginDisabled(!canAdd) { [self] in
                        Button("Add", size: ImVec2(addW, 0)) { [self] in
                            printing.addManualAirPrintPrinter()
                        }
                    }
                    SameLine(spacing: 6)
                    let canRemove = printing.selectedAirPrintPrinterIndex >= 0
                        && Int(printing.selectedAirPrintPrinterIndex) < printing.airPrintPrinters.count
                    BeginDisabled(!canRemove) { [self] in
                        Button("Remove", size: ImVec2(removeW, 0)) { [self] in
                            printing.removeSelectedAirPrintPrinter()
                        }
                    }
                    SameLine(spacing: 6)
                    BeginDisabled(printing.isScanningAirPrintPrinters) { [self] in
                        let scanLabel = printing.isScanningAirPrintPrinters ? "Scanning..." : "Refresh"
                        Button("\(scanLabel)###ap_refresh", size: ImVec2(refreshW, 0)) { [self] in
                            printing.mergeDiscoveredPrinters(appState.discoveredPrinters)
                            printing.refreshAirPrintPrinters(
                                availableInterfaces: printInterfaces,
                                useXPC: appState.shouldUseHelper(forInterface: apIface)
                            )
                        }
                    }
                }
            }
        }

        renderPaneError(printing.airPrintErrorMessage)
    }
}
