// SetupWizardScreen.swift
// AfterTalkGUI
//
// Classic Mac OS 9 Installer / Setup Assistant–inspired first-time setup wizard.
// Follows authentic Mac OS 9 Platinum visual design:
// - Fixed-size Platinum WDEF window ("AfterTalk Setup Assistant")
// - Scheme-tinted top header banner with classic 32x32 icon, Charcoal title, and beveled [?] Help button
// - Subtle periwinkle/Platinum watermarked canvas with crisp Charcoal & Geneva typography
// - Standard Platinum footer bar with `Go Back` and 3px default-ringed `Continue` / `Finish` buttons

import Foundation
import SwiftImGui
import CImGui
import AfterTalkClient
import AppleTalkP2P
import RetroProxy

@MainActor
struct SetupWizardScreen: Screen {
    let appState: AppState

    private var wizard: SetupWizardState { appState.setupWizard }

    private let windowWidth: Float = 620
    private let bannerHeight: Float = 62
    private let bodyHeight: Float = 316

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        let openBinding = Binding<Bool>(
            get: { appState.showSetupWizard },
            set: { newValue in
                if !newValue {
                    wizard.skip(appState: appState)
                }
            }
        )

        Window(
            "AfterTalk Setup Assistant\(AfterTalkWindowID.setupWizard)",
            open: openBinding,
            size: ImVec2(windowWidth, 0),
            sizeCondition: .always,
            flags: windowFlags
        ) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .setupWizard }

            let availW = UI.contentRegionAvail.x

            // 1. Classic Mac OS 9 Installer Header Banner (icon + title + [?] help button)
            renderHeaderBanner(width: availW)

            // 2. Classic Mac OS 9 Installer Body Canvas (tinted surface + subtle watermark)
            renderBodyCanvas(width: availW, height: bodyHeight)

            Spacing()

            // 3. Standard Platinum Footer Bar (`Skip Setup` / step counter + `Go Back` + `Continue`/`Finish`)
            renderFooterBar(width: availW)

            // Help popover triggered by the header [?] button & [i] service info popup
            renderHelpPopup()
            renderServiceInfoPopup()
        }
        .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(0, 0))
    }

    // MARK: - Header Banner

    @UIBuilder
    private func renderHeaderBanner(width: Float) -> Void {
        let step = wizard.currentStep
        let origin = UI.cursorScreenPos
        let isDark = UI.isDarkMode
        let scheme = appState.activeScheme

        // Mac OS 9 Installer header tint: blends active Platinum scheme light stop (c1) into crisp white on the right
        let leftR = isDark ? UInt8(min(255, Int(scheme.c3.0) / 2 + 24)) : UInt8(min(255, Int(scheme.c1.0) + 18))
        let leftG = isDark ? UInt8(min(255, Int(scheme.c3.1) / 2 + 24)) : UInt8(min(255, Int(scheme.c1.1) + 18))
        let leftB = isDark ? UInt8(min(255, Int(scheme.c3.2) / 2 + 30)) : UInt8(min(255, Int(scheme.c1.2) + 22))
        let rightR: UInt8 = isDark ? 42 : 244
        let rightG: UInt8 = isDark ? 42 : 246
        let rightB: UInt8 = isDark ? 48 : 252

        let colLeft = packRGBA(leftR, leftG, leftB, 255)
        let colRight = packRGBA(rightR, rightG, rightB, 255)
        let colTopHighlight = isDark ? packRGBA(82, 82, 92, 255) : packRGBA(255, 255, 255, 220)
        let colBottomRule = isDark ? packRGBA(20, 20, 24, 255) : packRGBA(42, 42, 48, 255)

        DrawList(.window) { dl in
            let pMin = origin
            let pMax = ImVec2(origin.x + width, origin.y + bannerHeight)
            dl.pointee.AddRectFilledMultiColor(pMin, pMax, colLeft, colRight, colRight, colLeft)
            // Subtle classic Mac horizontal pinstripe sheen on upper half
            let stripeCol = isDark ? packRGBA(255, 255, 255, 8) : packRGBA(255, 255, 255, 36)
            var y = pMin.y + 3
            while y < pMax.y - 3 {
                dl.pointee.AddLine(ImVec2(pMin.x, y), ImVec2(pMax.x, y), stripeCol, 1.0)
                y += 3
            }
            dl.pointee.AddLine(ImVec2(pMin.x, pMin.y), ImVec2(pMax.x, pMin.y), colTopHighlight, 1.0)
            dl.pointee.AddLine(ImVec2(pMin.x, pMax.y - 1), ImVec2(pMax.x, pMax.y - 1), colBottomRule, 1.0)
        }

        // Icon (32x32), Title (Charcoal), and beveled [?] Help button
        let startLocal = UI.cursorPos
        SetCursorPos(ImVec2(startLocal.x + 20, startLocal.y + 15))
        Image(textureID: step.iconTexture(), size: ImVec2(32, 32))

        SetCursorPos(ImVec2(startLocal.x + 70, startLocal.y + 22))
        Text(step.title)

        // Beveled Platinum [?] Help button on right edge (matching Mac OS 9 Installer)
        let helpSize: Float = 26
        SetCursorPos(ImVec2(startLocal.x + width - helpSize - 18, startLocal.y + 18))
        Button("?##setup_help_btn", size: ImVec2(helpSize, helpSize)) { [self] in
            wizard.showHelpPopover = true
        }
        .tooltip("About this step")

        // Advance cursor cleanly below the banner
        SetCursorPos(ImVec2(startLocal.x, startLocal.y + bannerHeight))
    }

    // MARK: - Body Canvas

    @UIBuilder
    private func renderBodyCanvas(width: Float, height: Float) -> Void {
        let origin = UI.cursorScreenPos
        let isDark = UI.isDarkMode
        let scheme = appState.activeScheme
        let isWelcome = (wizard.currentStep == .welcome)

        // Authentic Install Mac OS 9 styling:
        // - Welcome step uses the pale lavender-tinted paper canvas + Finder Happy Mac watermark
        // - Configuration steps use a crisp white canvas (dark document surface in Dark Mode)
        let bgCol: ImU32 = {
            if isDark {
                return isWelcome ? packRGBA(36, 36, 44, 255) : packRGBA(34, 34, 38, 255)
            }
            if isWelcome {
                return packRGBA(
                    UInt8(min(255, 224 + Int(scheme.c1.0) / 9)),
                    UInt8(min(255, 226 + Int(scheme.c1.1) / 9)),
                    UInt8(min(255, 232 + Int(scheme.c1.2) / 9)),
                    255
                )
            }
            return packRGBA(255, 255, 255, 255)
        }()
        let wmCol = isDark
            ? packRGBA(255, 255, 255, 13)
            : packRGBA(scheme.c0.0, scheme.c0.1, scheme.c0.2, 46)
        let borderCol = isDark ? packRGBA(20, 20, 24, 255) : packRGBA(52, 52, 58, 255)

        DrawList(.window) { dl in
            let pMin = origin
            let pMax = ImVec2(origin.x + width, origin.y + height)
            dl.pointee.AddRectFilled(pMin, pMax, bgCol)

            // Classic Finder / Happy Mac geometric watermark on the Welcome page (matching Install Mac OS 9)
            if isWelcome {
                dl.pointee.PushClipRect(pMin, pMax, true)
                let cx = pMax.x - 118
                let cy = pMax.y - 114
                dl.pointee.AddRect(
                    ImVec2(cx - 72, cy - 86),
                    ImVec2(cx + 96, cy + 98),
                    wmCol,
                    10.0,
                    0,
                    9.0
                )
                dl.pointee.AddLine(ImVec2(cx + 10, cy - 58), ImVec2(cx - 4, cy + 12), wmCol, 8.0)
                dl.pointee.AddLine(ImVec2(cx - 4, cy + 12), ImVec2(cx + 16, cy + 12), wmCol, 8.0)
                dl.pointee.AddRectFilled(ImVec2(cx - 34, cy - 42), ImVec2(cx - 22, cy - 18), wmCol)
                dl.pointee.AddRectFilled(ImVec2(cx + 42, cy - 42), ImVec2(cx + 54, cy - 18), wmCol)
                dl.pointee.AddBezierQuadratic(
                    ImVec2(cx - 40, cy + 40),
                    ImVec2(cx + 10, cy + 78),
                    ImVec2(cx + 58, cy + 36),
                    wmCol,
                    8.0
                )
                dl.pointee.PopClipRect()
            }

            // Bottom separator rule between body canvas and Platinum button strip
            dl.pointee.AddLine(ImVec2(pMin.x, pMax.y - 1), ImVec2(pMax.x, pMax.y - 1), borderCol, 1.0)
        }

        let startLocal = UI.cursorPos
        let padX: Float = 20
        let padY: Float = 14
        let innerW = width - padX * 2
        let innerH = height - padY * 2

        SetCursorPos(ImVec2(startLocal.x + padX, startLocal.y + padY))
        Child(
            "##setup_wizard_body",
            size: ImVec2(innerW, innerH),
            windowFlags: ImGuiWindowFlags(ImGuiWindowFlags_NoBackground.rawValue)
        ) { [self] in
            switch wizard.currentStep {
            case .welcome:
                renderWelcomeStep(width: innerW)
            case .systemNetwork:
                renderSystemNetworkStep(width: innerW)
            case .router:
                renderRouterStep(width: innerW)
            case .fileSharing:
                renderFileSharingStep(width: innerW)
            case .printing:
                renderPrintingStep(width: innerW)
            case .retroProxy:
                renderRetroProxyStep(width: innerW)
            case .p2p:
                renderP2PStep(width: innerW)
            case .mcp:
                renderMCPStep(width: innerW)
            case .extras:
                renderExtrasStep(width: innerW)
            case .summary:
                renderSummaryStep(width: innerW)
            }
        }

        SetCursorPos(ImVec2(startLocal.x, startLocal.y + height))
    }

    // MARK: - Step 1: Welcome

    @UIBuilder
    private func renderWelcomeStep(width: Float) -> Void {
        Text("Welcome to AfterTalk. This assistant helps you set up file sharing, printing, web browsing, peer-to-peer sharing, and AI tools for your Classic Macs.")
            .wrapped()

        Spacing()

        let overviewSteps: [SetupWizardStep] = [
            .systemNetwork, .router, .fileSharing, .printing, .retroProxy, .p2p, .mcp, .extras
        ]

        ForEachIndex(overviewSteps.indices) { i in
            let s = overviewSteps[i]
            let rowStart = UI.cursorPos
            SetCursorPosX(rowStart.x + 18)
            WithFont(AppFonts.serifItalic ?? AppFonts.charcoal) {
                Text("\(i + 1).")
            }
            SameLine(offsetFromStartX: rowStart.x + 48)
            Text(s.overviewLabel)
        }

        Spacing()
        Text("Good defaults are already selected. Click Continue to begin.")
            .wrapped()
    }

    // MARK: - Step 2: System & Network

    @UIBuilder
    private func renderSystemNetworkStep(width: Float) -> Void {
        let fskit = appState.fskitService
        let isLinux = appState.mountUIPlatform == .linux

        if isLinux {
            Text("AfterTalk can mount Classic Mac shared disks directly into a folder on your Linux desktop and find Macs across your local network.")
                .wrapped()
            Spacing()

            PlatinumGroupBox("Mounted Disks", width: width) { [self] in
                let fuseStatus = fskit.linuxFuseStatus
                Text("Status: \(fuseStatus.overallStatusText)")
                if let hint = fuseStatus.guidanceText {
                    Caption(hint, wrapped: true)
                }
                Spacing()
                let labelX = PlatinumForm.labelColumnX(labels: ["Mount Folder:"], startX: 0, gap: 10)
                let chooseW: Float = 82
                let inputW = max(140, width - 20 - labelX - chooseW - 8)
                let dirBinding = Binding<String>(
                    get: { wizard.linuxMountBaseDirectory },
                    set: { wizard.linuxMountBaseDirectory = $0 }
                )
                Text("Mount Folder:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelX)
                SetNextItemWidth(inputW)
                InputText("##wiz_linux_mount", text: dirBinding)
                SameLine(spacing: 8)
                Button("Choose...##wiz_linux_dir", size: ImVec2(chooseW, 0)) { [self] in
                    let urls = PlatformBridge.chooseOpenURLs(
                        title: "Choose Default Mount Folder",
                        prompt: "Select Folder",
                        canChooseFiles: false,
                        canChooseDirectories: true,
                        allowsMultipleSelection: false
                    )
                    if let url = urls.first {
                        wizard.linuxMountBaseDirectory = url.path
                    }
                }
            }
        } else {
            Text("Install the Helper and Finder Driver so AfterTalk can talk directly to Macs on your Ethernet network and mount shared disks on your Desktop.")
                .wrapped()
            Spacing()

            PlatinumGroupBox("macOS System Integration", width: width) { [self] in
                let innerW = width - 20
                let helperStatus = fskit.helperStatus
                let extStatus = fskit.extensionStatus
                let inApps = fskit.isRunningFromApplications

                if !inApps && (helperStatus != .enabled || (extStatus != .enabled && extStatus != .unavailable)) {
                    Text("AfterTalk must be in /Applications to install the Helper and Finder Driver.")
                        .wrapped()
                    Caption("Moving AfterTalk lets macOS register its Ethernet Helper and Finder Driver. AfterTalk will reopen right back on this step.", wrapped: true)
                    Spacing()
                    let moveBtnLabel = "Move to Applications & Restart"
                    let moveBtnW = max(218, ceil(UI.calcTextSize(moveBtnLabel).x + 24))
                    Button(moveBtnLabel, size: ImVec2(moveBtnW, 0)) { [self] in
                        appState.moveToApplicationsAndRestart(fromWizard: true)
                    }
                } else {
                    // Helper row
                    Text("AfterTalk Helper: \(helperStatus.label)").alignTextToFramePadding()
                    if helperStatus == .requiresApproval {
                        let btnW: Float = 158
                        SameLine(offsetFromStartX: innerW - btnW)
                        Button("Open System Settings...", size: ImVec2(btnW, 0)) {
                            fskit.openSystemExtensionSettings()
                        }
                    } else if helperStatus != .enabled {
                        let btnW: Float = 124
                        SameLine(offsetFromStartX: innerW - btnW)
                        Button("Install Helper", size: ImVec2(btnW, 0)) {
                            fskit.registerHelperDaemon()
                        }
                    }
                    let helperCaption = helperStatus == .requiresApproval
                        ? "Approve AfterTalk Helper in System Settings > Login Items & Extensions."
                        : "Lets AfterTalk connect to Classic Macs over Ethernet and mount disks in Finder."
                    Caption(helperCaption, wrapped: true)

                    Spacing()

                    // Finder Driver row
                    Text("Finder Driver: \(extStatus.label)").alignTextToFramePadding()
                    if extStatus != .enabled && extStatus != .unavailable {
                        let btnW: Float = 124
                        SameLine(offsetFromStartX: innerW - btnW)
                        Button("Enable Driver...", size: ImVec2(btnW, 0)) {
                            fskit.openSystemExtensionSettings()
                        }
                    }
                    let extCaption: String = {
                        if extStatus == .disabled {
                            return "Enable AfterTalk in System Settings > Login Items & Extensions."
                        }
                        if extStatus == .unavailable {
                            return "Mounting disks directly in Finder requires macOS 15.4 or later."
                        }
                        return "Lets Classic Mac shared disks appear directly on your macOS Desktop."
                    }()
                    Caption(extCaption, wrapped: true)
                }

                if !fskit.errorMessage.isEmpty {
                    Spacing()
                    Text(fskit.errorMessage)
                        .wrapped()
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                }
            }
        }

        Spacing()

        PlatinumGroupBox("Command-Line Tool (aft)", width: width) {
            let innerW = width - 20
            let cliStatus = fskit.cliSymlinkStatus
            Text("Status: \(cliStatus.label)").alignTextToFramePadding()

            if !cliStatus.isInstalled {
                let btnLabel = "Install Command..."
                let btnW = max(144, ceil(UI.calcTextSize(btnLabel).x + 24))
                let canInstall = !fskit.needsMoveToApplications
                SameLine(offsetFromStartX: innerW - btnW)
                BeginDisabled(!canInstall) {
                    Button(btnLabel, size: ImVec2(btnW, 0)) {
                        fskit.installCLISymlink()
                    }
                }
            }

            let cliCaption: String = {
                if cliStatus.isInstalled {
                    return "Ready to use from Terminal and AI assistants."
                }
                if fskit.needsMoveToApplications {
                    return "Move AfterTalk to /Applications above first so the /usr/local/bin/aft link stays valid."
                }
                return "Creates a /usr/local/bin/aft symlink so you can run 'aft' in Terminal and AI assistants."
            }()
            Caption(cliCaption, wrapped: true)

            if !fskit.cliInstallError.isEmpty {
                Spacing()
                Text(fskit.cliInstallError)
                    .wrapped()
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
            }
        }
    }

    // MARK: - Step 3: Vintage Mac Hardware (Built-in Router)

    @UIBuilder
    private func renderRouterStep(width: Float) -> Void {
        Text("Do you have any real vintage Mac hardware?")
        Caption("If you have real Classic Macs on your network, AfterTalk's built-in router lets them see your emulators and online peers in the Chooser.", wrapped: true)

        Spacing()

        RadioButton("No — I'm only using emulators or a single network", active: !wizard.draft.enableRouter) { [self] in
            wizard.draft.enableRouter = false
        }
        RadioButton("Yes — Bridge my vintage Macs with the built-in router", active: wizard.draft.enableRouter) { [self] in
            wizard.draft.enableRouter = true
        }

        Spacing()

        BeginDisabled(!wizard.draft.enableRouter) { [self] in
            PlatinumGroupBox("Router Settings", width: width) { [self] in
                let innerW = width - 20
                let labelX = PlatinumForm.labelColumnX(labels: ["Zone Name:"], startX: 0, gap: 10)
                let modeLabelW = UI.calcTextSize("Mode:").x
                let modeComboW: Float = 200
                let zoneW = max(120, innerW - labelX - modeLabelW - modeComboW - 18)

                let zoneBinding = Binding<String>(
                    get: { wizard.draft.routerZoneName },
                    set: { wizard.draft.routerZoneName = $0 }
                )
                let seedBinding = Binding<Int32>(
                    get: { wizard.draft.routerSeedModeIndex },
                    set: { wizard.draft.routerSeedModeIndex = $0 }
                )

                Text("Zone Name:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelX)
                SetNextItemWidth(zoneW)
                InputText("##wiz_rtr_zone", text: zoneBinding)
                SameLine(spacing: 10)
                Text("Mode:").alignTextToFramePadding()
                SameLine(spacing: 6)
                Combo(
                    "##wiz_rtr_mode",
                    currentItem: seedBinding,
                    items: ["Auto (Recommended)", "Create New Network", "Join Existing Router"]
                )
                .itemWidth(modeComboW)

                Caption("Auto mode detects any existing router on your network so it won't cause conflicts.", wrapped: true)

                Spacing()

                let ltoBridgeBinding = Binding<Bool>(
                    get: { wizard.draft.routerBridgeLToUDP },
                    set: { wizard.draft.routerBridgeLToUDP = $0 }
                )
                Checkbox("Bridge emulators and LocalTalk bridges (LocalTalk over UDP)", value: ltoBridgeBinding)

                let hasSerial = !appState.availableSerialDevices.isEmpty
                let tashBinding = Binding<Bool>(
                    get: { wizard.draft.routerBridgeTashTalk },
                    set: { wizard.draft.routerBridgeTashTalk = $0 }
                )
                BeginDisabled(!hasSerial) { [self] in
                    Checkbox("Bridge USB LocalTalk adapter (TashTalk)", value: tashBinding)
                    if hasSerial && wizard.draft.routerBridgeTashTalk {
                        let serialPaths = appState.availableSerialDevices.map(\.path)
                        let preview = wizard.draft.routerTashTalkDevice.isEmpty
                            ? (serialPaths.first ?? "")
                            : wizard.draft.routerTashTalkDevice
                        SameLine(spacing: 10)
                        SetNextItemWidth(max(140, innerW - 260))
                        Combo("##wiz_rtr_serial", previewValue: preview) { [self] in
                            ForEachIndex(serialPaths.indices) { idx in
                                let path = serialPaths[idx]
                                Selectable(path, selected: .constant(wizard.draft.routerTashTalkDevice == path)) {
                                    wizard.draft.routerTashTalkDevice = path
                                }
                            }
                        }
                    } else if !hasSerial {
                        SameLine(spacing: 10)
                        Caption("(No USB adapter detected)").alignTextToFramePadding()
                    }
                }
            }
        }
    }

    // MARK: - Step 4: File Sharing

    @UIBuilder
    private func renderFileSharingStep(width: Float) -> Void {
        Text("Share a folder on this computer with your Classic Macs. File Sharing will start automatically whenever you open AfterTalk.")
            .wrapped()
        Spacing()

        let enableBinding = Binding<Bool>(
            get: { wizard.draft.enableFileSharing },
            set: { wizard.draft.enableFileSharing = $0 }
        )
        Checkbox("Enable File Sharing", value: enableBinding)

        Spacing()

        BeginDisabled(!wizard.draft.enableFileSharing) { [self] in
            PlatinumGroupBox("Shared Folder & Access", width: width) { [self] in
                let innerW = width - 20
                let labelX = PlatinumForm.labelColumnX(labels: ["Server Name:", "Shared Folder:"], startX: 0, gap: 10)
                let fieldW = max(140, innerW - labelX)

                let nameBinding = Binding<String>(
                    get: { wizard.draft.fileSharingServerName },
                    set: { wizard.draft.fileSharingServerName = $0 }
                )
                Text("Server Name:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelX)
                SetNextItemWidth(fieldW)
                InputText("##wiz_fs_name", text: nameBinding)

                let chooseW: Float = 82
                let pathW = max(120, fieldW - chooseW - 8)
                let pathBinding = Binding<String>(
                    get: { wizard.draft.sharedFolderPath },
                    set: { newPath in
                        wizard.draft.sharedFolderPath = newPath
                        let last = URL(fileURLWithPath: newPath).lastPathComponent
                        if !last.isEmpty {
                            wizard.draft.sharedVolumeName = last
                        }
                    }
                )
                Text("Shared Folder:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelX)
                SetNextItemWidth(pathW)
                InputText("##wiz_fs_path", text: pathBinding)
                SameLine(spacing: 8)
                Button("Choose...##wiz_fs_choose", size: ImVec2(chooseW, 0)) { [self] in
                    let urls = PlatformBridge.chooseOpenURLs(
                        title: "Choose Folder to Share",
                        prompt: "Select Folder",
                        canChooseFiles: false,
                        canChooseDirectories: true,
                        allowsMultipleSelection: false
                    )
                    if let url = urls.first {
                        wizard.draft.sharedFolderPath = url.path
                        wizard.draft.sharedVolumeName = url.lastPathComponent.isEmpty ? "Public" : url.lastPathComponent
                        wizard.draft.sharedFolderExists = true
                        wizard.sharedFolderOriginNote = "Will be shared as \"\(wizard.draft.sharedVolumeName)\"."
                    }
                }

                if !wizard.sharedFolderOriginNote.isEmpty {
                    SetCursorPosX(UI.cursorPos.x + labelX)
                    Caption(wizard.sharedFolderOriginNote, wrapped: true)
                }

                Spacing()

                let guestBinding = Binding<Bool>(
                    get: { wizard.draft.fileSharingAllowGuest },
                    set: { wizard.draft.fileSharingAllowGuest = $0 }
                )
                let roBinding = Binding<Bool>(
                    get: { wizard.draft.fileSharingReadOnly },
                    set: { wizard.draft.fileSharingReadOnly = $0 }
                )
                let tcpBinding = Binding<Bool>(
                    get: { wizard.draft.fileSharingEnableTCP },
                    set: { wizard.draft.fileSharingEnableTCP = $0 }
                )
                Checkbox("Allow Guest access", value: guestBinding)
                SameLine(spacing: 24)
                Checkbox("Read-only", value: roBinding)
                Checkbox("Enable TCP/IP sharing (for Mac OS 8.5–9 and modern Macs)", value: tcpBinding)
            }
        }
    }

    // MARK: - Step 5: Virtual Printers

    @UIBuilder
    private func renderPrintingStep(width: Float) -> Void {
        Text("Print from any Classic Mac right from the Chooser. Print jobs are automatically saved as PDFs on this computer.")
            .wrapped()
        Spacing()

        let enableBinding = Binding<Bool>(
            get: { wizard.draft.enablePrinting },
            set: { wizard.draft.enablePrinting = $0 }
        )
        Checkbox("Enable Virtual Printers", value: enableBinding)

        Spacing()

        BeginDisabled(!wizard.draft.enablePrinting) { [self] in
            PlatinumGroupBox("Printers & Output", width: width) { [self] in
                let innerW = width - 20
                let labelX = PlatinumForm.labelColumnX(labels: ["Printer Name:", "Save to Folder:"], startX: 0, gap: 10)
                let fieldW = max(140, innerW - labelX)

                let nameBinding = Binding<String>(
                    get: { wizard.draft.printerBaseName },
                    set: { wizard.draft.printerBaseName = $0 }
                )
                Text("Printer Name:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelX)
                SetNextItemWidth(fieldW)
                InputText("##wiz_prn_name", text: nameBinding)

                Spacing()

                let col2X = innerW * 0.50
                let lwBinding = Binding<Bool>(get: { wizard.draft.enableLaserWriter }, set: { wizard.draft.enableLaserWriter = $0 })
                let iw2Binding = Binding<Bool>(get: { wizard.draft.enableImageWriterII }, set: { wizard.draft.enableImageWriterII = $0 })
                let iwlqBinding = Binding<Bool>(get: { wizard.draft.enableImageWriterLQ }, set: { wizard.draft.enableImageWriterLQ = $0 })
                let dwBinding = Binding<Bool>(get: { wizard.draft.enableDeskWriter }, set: { wizard.draft.enableDeskWriter = $0 })
                let swBinding = Binding<Bool>(get: { wizard.draft.enableStyleWriter }, set: { wizard.draft.enableStyleWriter = $0 })
                let lprBinding = Binding<Bool>(get: { wizard.draft.enableLPR }, set: { wizard.draft.enableLPR = $0 })

                Checkbox("LaserWriter", value: lwBinding)
                SameLine(offsetFromStartX: col2X)
                Checkbox("ImageWriter II", value: iw2Binding)

                Checkbox("ImageWriter LQ", value: iwlqBinding)
                SameLine(offsetFromStartX: col2X)
                Checkbox("HP DeskWriter", value: dwBinding)

                Checkbox("Color StyleWriter", value: swBinding)
                SameLine(offsetFromStartX: col2X)
                Checkbox("TCP/IP Printer (LPR, port \(wizard.draft.lprPort))", value: lprBinding)

                Spacing()

                let chooseW: Float = 82
                let pathW = max(120, fieldW - chooseW - 8)
                let outBinding = Binding<String>(
                    get: { wizard.draft.printOutputDirectory },
                    set: { wizard.draft.printOutputDirectory = $0 }
                )
                Text("Save to Folder:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelX)
                SetNextItemWidth(pathW)
                InputText("##wiz_prn_out", text: outBinding)
                SameLine(spacing: 8)
                Button("Choose...##wiz_prn_choose", size: ImVec2(chooseW, 0)) { [self] in
                    let urls = PlatformBridge.chooseOpenURLs(
                        title: "Choose Print Output Folder",
                        prompt: "Select Folder",
                        canChooseFiles: false,
                        canChooseDirectories: true,
                        allowsMultipleSelection: false
                    )
                    if let url = urls.first {
                        wizard.draft.printOutputDirectory = url.path
                    }
                }
                Caption("Saved as PDFs by default. You can switch to PNG or a real printer in Settings.", wrapped: true)
            }
        }
    }

    // MARK: - Step 6: Web Proxy

    @UIBuilder
    private func renderRetroProxyStep(width: Float) -> Void {
        Text("Browse modern websites from vintage Mac browsers. AfterTalk handles modern security on this computer and sends plain web pages to your Classic Mac.")
            .wrapped()
        Spacing()

        let enableHTTP = Binding<Bool>(
            get: { wizard.draft.enableHTTPProxy },
            set: { wizard.draft.enableHTTPProxy = $0 }
        )
        Checkbox("Enable Web Proxy", value: enableHTTP)

        let enableTLS = Binding<Bool>(
            get: { wizard.draft.enableTLSBridge },
            set: { wizard.draft.enableTLSBridge = $0 }
        )
        SameLine(spacing: 24)
        Checkbox("Enable Mail & Chat Bridge (IRC, Mail)", value: enableTLS)

        Spacing()

        BeginDisabled(!wizard.draft.enableHTTPProxy) { [self] in
            PlatinumGroupBox("Proxy Settings", width: width) { [self] in
                let innerW = width - 20
                let labelX = PlatinumForm.labelColumnX(labels: ["Mode:"], startX: 0, gap: 10)
                let portLabelW = UI.calcTextSize("Port:").x
                let modeW = max(180, innerW - labelX - portLabelW - 88)

                let modeBinding = Binding<Int32>(
                    get: { wizard.draft.proxyTransformModeIndex },
                    set: { wizard.draft.proxyTransformModeIndex = $0 }
                )
                let portBinding = Binding<String>(
                    get: { wizard.draft.proxyPort },
                    set: { wizard.draft.proxyPort = String($0.filter(\.isNumber).prefix(5)) }
                )

                Text("Mode:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelX)
                Combo(
                    "##wiz_proxy_mode",
                    currentItem: modeBinding,
                    items: ["Standard (Modern HTTPS to HTTP)", "Retro (Simplify Pages)", "Wayback Machine"]
                )
                .itemWidth(modeW)

                SameLine(spacing: 12)
                Text("Port:").alignTextToFramePadding()
                SameLine(spacing: 6)
                SetNextItemWidth(64)
                InputText("##wiz_proxy_port", text: portBinding)

                let upgradeBinding = Binding<Bool>(
                    get: { wizard.draft.proxyUpgradeHTTPS },
                    set: { wizard.draft.proxyUpgradeHTTPS = $0 }
                )
                Checkbox("Automatically upgrade links to HTTPS", value: upgradeBinding)
            }
        }

        Spacing()

        PlatinumGroupBox("How to Use on a Classic Mac", width: width) { [self] in
            let endpoint = wizard.formattedProxyEndpoint
            let copyW: Float = 108
            let innerW = width - 20
            Text("Proxy Address: \(endpoint)").alignTextToFramePadding()
            SameLine(offsetFromStartX: innerW - copyW)
            Button("Copy Address", size: ImVec2(copyW, 0)) { [self] in
                wizard.copyProxyEndpoint()
            }

            if !wizard.proxyCopyFeedback.isEmpty {
                Caption(wizard.proxyCopyFeedback)
            } else {
                GenevaScope {
                    Text("• Netscape / Classilla: Edit > Preferences > Advanced > Proxies > Manual")
                    Text("• Internet Explorer 5: Edit > Preferences > Network > Proxies > Web Proxy")
                    Text("• Mac OS 8.5–9: Internet Control Panel > Advanced > Web Proxy")
                }
            }
        }
    }

    // MARK: - Step 7: Peer-to-Peer Sharing

    @UIBuilder
    private func renderP2PStep(width: Float) -> Void {
        Text("Share files and printers with trusted friends' Classic Macs over the internet — encrypted directly between computers, with no router setup required.")
            .wrapped()
        Spacing()

        let enableP2P = Binding<Bool>(
            get: { wizard.draft.enableP2P },
            set: { wizard.draft.enableP2P = $0 }
        )
        Checkbox("Enable Peer-to-Peer Sharing", value: enableP2P)

        Spacing()

        BeginDisabled(!wizard.draft.enableP2P) { [self] in
            PlatinumGroupBox("Your Peer Profile", width: width) { [self] in
                let innerW = width - 20
                let labelX = PlatinumForm.labelColumnX(labels: ["Display Name:", "Visibility:"], startX: 0, gap: 10)
                let fieldW = max(180, innerW - labelX)

                let nameBinding = Binding<String>(
                    get: { wizard.draft.p2pDisplayName },
                    set: { wizard.draft.p2pDisplayName = $0 }
                )

                Text("Display Name:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelX)
                SetNextItemWidth(fieldW)
                InputText("##wiz_p2p_name", text: nameBinding)

                let visBinding = Binding<Int32>(
                    get: { wizard.draft.p2pVisibilityIndex },
                    set: { wizard.draft.p2pVisibilityIndex = $0 }
                )
                Text("Visibility:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelX)
                Combo(
                    "##wiz_p2p_vis",
                    currentItem: visBinding,
                    items: PeerVisibility.allCases.map(\.displayLabel)
                )
                .itemWidth(fieldW)

                SetCursorPosX(UI.cursorPos.x + labelX)
                Caption(wizard.p2pVisibilityDescription, wrapped: true)
            }
        }

        Spacing()
        Caption("Your shared folders stay local-only until you choose to share them with friends in Settings or Peers.", wrapped: true)
    }

    // MARK: - Step 8: AI Assistants (MCP)

    @UIBuilder
    private func renderMCPStep(width: Float) -> Void {
        Text("Let AI assistants like Claude Desktop, Claude Code, and Cursor browse your Classic Macs, transfer files, and help manage AfterTalk. Every new assistant asks for your approval first.")
            .wrapped()
        Spacing()

        let enableMCP = Binding<Bool>(
            get: { wizard.draft.enableMCP },
            set: { wizard.draft.enableMCP = $0 }
        )
        Checkbox("Enable MCP Server", value: enableMCP)

        BeginDisabled(!wizard.draft.enableMCP) { [self] in
            let roBinding = Binding<Bool>(
                get: { wizard.draft.mcpReadOnly },
                set: { wizard.draft.mcpReadOnly = $0 }
            )
            let httpBinding = Binding<Bool>(
                get: { wizard.draft.mcpEnableLocalHTTP },
                set: { wizard.draft.mcpEnableLocalHTTP = $0 }
            )
            SameLine(spacing: 18)
            Checkbox("Read-Only", value: roBinding)
            SameLine(spacing: 18)
            Checkbox("Enable Local HTTP (port \(wizard.draft.mcpHTTPPort))", value: httpBinding)
        }

        Spacing()

        PlatinumGroupBox("How to Connect an AI Assistant", width: width) { [self] in
            let innerW = width - 20
            Caption("Add this to your Claude Desktop or Cursor config (connects to AfterTalk automatically):", wrapped: true)
            Spacing()

            // Crisp document-well monospace snippet using full path to `aft`
            let mcpCmdPath = wizard.mcpCommandPath(appState: appState)
            Child(
                "##wiz_mcp_snippet",
                size: ImVec2(innerW, 108),
                childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue),
                windowFlags: ImGuiWindowFlags(ImGuiWindowFlags_NoScrollbar.rawValue)
            ) {
                MonospaceScope {
                    Text(SetupWizardDefaults.mcpClientConfigJSON(command: mcpCmdPath))
                }
            }
            .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(8, 6))
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)

            Spacing()
            Button("Copy Config JSON", size: ImVec2(148, 0)) { [self] in
                wizard.copyMCPConfig(appState: appState)
            }
            SameLine(spacing: 8)
            Button("Copy Claude Code Command", size: ImVec2(198, 0)) { [self] in
                wizard.copyClaudeCodeCommand(appState: appState)
            }
            if !wizard.mcpCopyFeedback.isEmpty {
                SameLine(spacing: 10)
                Caption(wizard.mcpCopyFeedback).alignTextToFramePadding()
            }
        }
    }

    // MARK: - Step 9: Additional Services (Extras — Install Mac OS 9 Custom Installation Style)

    @UIBuilder
    private func renderExtrasStep(width: Float) -> Void {
        Text("Select any optional services to turn on now. Click [i] for details on any service.")
            .wrapped()
        Spacing()

        let listOriginX = UI.cursorPos.x
        let modeColX = listOriginX + width * 0.54

        // Authentic Mac OS 9 Custom Installation column labels above the white bordered list well
        GenevaScope {
            SetCursorPosX(listOriginX + 24)
            Text("Service")
            SameLine(offsetFromStartX: modeColX)
            Text("Summary")
        }

        Child(
            "##wiz_extras_list",
            size: ImVec2(width, 186),
            childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
        ) { [self] in
            let rowW = UI.contentRegionAvail.x
            let modeOffset = rowW * 0.53
            let infoBtnSize: Float = 20

            renderExtraServiceRow(
                id: "time",
                name: "Network Time Server",
                configSummary: "Syncs Classic Mac clocks",
                infoTitle: "Network Time Server",
                infoDetail: "Keeps vintage Mac clocks accurate automatically using TimeLord (for System 6 through Mac OS 8.1) and network time (for Mac OS 8.5 and 9 Date & Time).",
                checked: Binding<Bool>(
                    get: { wizard.draft.enableTimeServer },
                    set: { wizard.draft.enableTimeServer = $0 }
                ),
                rowWidth: rowW,
                modeOffset: modeOffset,
                infoBtnSize: infoBtnSize
            )

            renderExtraServiceRow(
                id: "macip",
                name: "MacIP Internet Gateway",
                configSummary: "Internet access over AppleTalk",
                infoTitle: "MacIP Internet Gateway",
                infoDetail: "Gives Classic Macs without Ethernet internet access right over AppleTalk, using MacTCP or Open Transport with no special router setup.",
                checked: Binding<Bool>(
                    get: { wizard.draft.enableMacIPGateway },
                    set: { wizard.draft.enableMacIPGateway = $0 }
                ),
                rowWidth: rowW,
                modeOffset: modeOffset,
                infoBtnSize: infoBtnSize
            )

            renderExtraServiceRow(
                id: "arap",
                name: "Dial-In Server (ARAP)",
                configSummary: "Remote Access over serial or TCP",
                infoTitle: "Dial-In Server (AppleTalk Remote Access)",
                infoDetail: "Lets Classic Macs dial into your network using AppleTalk Remote Access over a USB serial cable, modem, or emulator serial link.",
                checked: Binding<Bool>(
                    get: { wizard.draft.enableARAPServer },
                    set: { wizard.draft.enableARAPServer = $0 }
                ),
                rowWidth: rowW,
                modeOffset: modeOffset,
                infoBtnSize: infoBtnSize
            )

            renderExtraServiceRow(
                id: "netboot",
                name: "NetBoot Server",
                configSummary: "Boot PowerPC Macs over Ethernet",
                infoTitle: "NetBoot Server",
                infoDetail: "Starts up PowerPC Macs (iMac G3, G3/G4 towers, iBook, PowerBook) directly over Ethernet by holding N at startup, using disk images stored in ~/NetBoot.",
                checked: Binding<Bool>(
                    get: { wizard.draft.enableNetBootServer },
                    set: { wizard.draft.enableNetBootServer = $0 }
                ),
                rowWidth: rowW,
                modeOffset: modeOffset,
                infoBtnSize: infoBtnSize
            )
        }
        .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(10, 8))
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)

        Spacing()
        Caption("All optional services start off by default and can be configured anytime in Settings.", wrapped: true)
    }

    @UIBuilder
    private func renderExtraServiceRow(
        id: String,
        name: String,
        configSummary: String,
        infoTitle: String,
        infoDetail: String,
        checked: Binding<Bool>,
        rowWidth: Float,
        modeOffset: Float,
        infoBtnSize: Float
    ) -> Void {
        Checkbox("\(name)##wiz_extra_\(id)", value: checked)
        SameLine(offsetFromStartX: modeOffset)
        if checked.value {
            GenevaScope {
                Text(configSummary).alignTextToFramePadding()
            }
        } else {
            GenevaScope {
                TextDisabled(configSummary).alignTextToFramePadding()
            }
        }
        SameLine(offsetFromStartX: rowWidth - infoBtnSize)
        Button("i##wiz_info_\(id)", size: ImVec2(infoBtnSize, infoBtnSize)) { [self] in
            wizard.showServiceInfo(title: infoTitle, detail: infoDetail)
        }
        .tooltip("About \(name)")
        Spacing()
    }

    // MARK: - Step 10: Summary ("Ready to Go")

    @UIBuilder
    private func renderSummaryStep(width: Float) -> Void {
        Text("AfterTalk is ready to save your settings and start the services you chose. Running services will restart automatically the next time you open AfterTalk.")
            .wrapped()
        Spacing()

        PlatinumGroupBox("Summary", width: width) { [self] in
            let labelRightX: Float = 136
            let d = wizard.draft

            GenevaScope {
                let rtrSummary = d.enableRouter
                    ? "On — Zone \"\(d.routerZoneName)\" (\(wizard.routerSeedModeLabel))"
                    : "Off"
                PlatinumKeyValueRow(label: "Vintage Mac Router:", value: rtrSummary, labelRightX: labelRightX)

                let fsSummary = d.enableFileSharing
                    ? "On — \"\(d.fileSharingServerName)\" sharing \(abbreviateHome(d.sharedFolderPath))"
                    : "Off"
                PlatinumKeyValueRow(label: "File Sharing:", value: fsSummary, labelRightX: labelRightX)

                let prnSummary = d.enablePrinting
                    ? "On — \(PlatinumForm.plural(d.enabledVirtualPrinterCount, "printer")) (saved as PDF)"
                    : "Off"
                PlatinumKeyValueRow(label: "Virtual Printers:", value: prnSummary, labelRightX: labelRightX)

                let proxySummary: String = {
                    if d.enableHTTPProxy && d.enableTLSBridge {
                        return "On — \(wizard.formattedProxyEndpoint) + Mail & Chat Bridge"
                    } else if d.enableHTTPProxy {
                        return "On — \(wizard.formattedProxyEndpoint)"
                    } else if d.enableTLSBridge {
                        return "On — Mail & Chat Bridge"
                    }
                    return "Off"
                }()
                PlatinumKeyValueRow(label: "Web Proxy:", value: proxySummary, labelRightX: labelRightX)

                let p2pSummary = d.enableP2P
                    ? "On — \"\(d.p2pDisplayName)\" (\(wizard.p2pVisibility.displayLabel))"
                    : "Off"
                PlatinumKeyValueRow(label: "Peer-to-Peer:", value: p2pSummary, labelRightX: labelRightX)

                let mcpSummary: String = {
                    guard d.enableMCP else { return "Off" }
                    var parts = ["Ready for Claude / Cursor"]
                    if d.mcpEnableLocalHTTP { parts.append("HTTP :\(d.mcpHTTPPort)") }
                    if d.mcpReadOnly { parts.append("Read-Only") }
                    return "On — " + parts.joined(separator: " · ")
                }()
                PlatinumKeyValueRow(label: "AI Assistants (MCP):", value: mcpSummary, labelRightX: labelRightX)

                var enabledExtras: [String] = []
                if d.enableTimeServer { enabledExtras.append("Time Server") }
                if d.enableMacIPGateway { enabledExtras.append("MacIP") }
                if d.enableARAPServer { enabledExtras.append("Dial-In") }
                if d.enableNetBootServer { enabledExtras.append("NetBoot") }
                let extrasSummary = enabledExtras.isEmpty ? "None (can be enabled later in Settings)" : enabledExtras.joined(separator: ", ")
                PlatinumKeyValueRow(label: "Optional Services:", value: extrasSummary, labelRightX: labelRightX)
            }
        }

        Spacing()
        Text("Click Finish to save these settings and open AfterTalk.")
            .wrapped()
    }

    // MARK: - Footer Bar

    @UIBuilder
    private func renderFooterBar(width: Float) -> Void {
        let step = wizard.currentStep
        let padX: Float = 16
        let startLocal = UI.cursorPos

        SetCursorPos(ImVec2(startLocal.x + padX, startLocal.y + 4))

        let isFirst = (step == .welcome)
        let isLast = (step == .summary)

        let leading: [DialogButton] = isFirst
            ? [
                DialogButton("Skip Setup", minWidth: 92) { [self] in
                    wizard.skip(appState: appState)
                }
            ]
            : []

        if !isFirst {
            GenevaScope {
                Text("Step \(step.rawValue + 1) of \(SetupWizardStep.allCases.count)")
                    .alignTextToFramePadding()
            }
            SameLine(offsetFromStartX: startLocal.x + padX)
        }

        let trailing: [DialogButton] = [
            DialogButton("Go Back", minWidth: 92, enabled: !isFirst) { [self] in
                if let prev = step.previous {
                    wizard.currentStep = prev
                }
            },
            DialogButton(isLast ? "Finish" : "Continue", minWidth: 92, isDefault: true) { [self] in
                if let next = step.next {
                    wizard.currentStep = next
                } else {
                    wizard.applyAndFinish(appState: appState)
                }
            }
        ]

        DialogButtonBar(
            leading: leading,
            trailing: trailing,
            width: width - padX * 2,
            spacing: 12
        )

        // Comfortable bottom margin inside zero-padding window
        Dummy(size: ImVec2(0, 10))
    }

    // MARK: - Help Popup

    @UIBuilder
    private func renderHelpPopup() -> Void {
        if wizard.showHelpPopover {
            OpenPopup("##setup_wizard_help")
            let _ = { wizard.showHelpPopover = false }()
        }

        Popup("##setup_wizard_help") { [self] in
            let popupW: Float = 340
            Group { [self] in
                Text(wizard.currentStep.title)
                Separator()
                Spacing()
                let wrapEnd = UI.cursorPos.x + popupW
                let _ = ImGui.PushTextWrapPos(wrapEnd)
                Caption(wizard.currentStep.helpText, wrapped: false)
                let _ = ImGui.PopTextWrapPos()
                Spacing()
                DialogButtonBar(
                    trailing: [
                        DialogButton("OK", minWidth: 68, isDefault: true) {
                            ImGui.CloseCurrentPopup()
                        }
                    ],
                    width: popupW
                )
            }
        }
        .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(12, 10))
    }

    @UIBuilder
    private func renderServiceInfoPopup() -> Void {
        if wizard.showServiceInfoPopup {
            OpenPopup("##setup_wizard_service_info")
            let _ = { wizard.showServiceInfoPopup = false }()
        }

        Popup("##setup_wizard_service_info") { [self] in
            let popupW: Float = 360
            Group { [self] in
                Text(wizard.infoPopupTitle)
                Separator()
                Spacing()
                let wrapEnd = UI.cursorPos.x + popupW
                let _ = ImGui.PushTextWrapPos(wrapEnd)
                Caption(wizard.infoPopupDetail, wrapped: false)
                let _ = ImGui.PopTextWrapPos()
                Spacing()
                DialogButtonBar(
                    trailing: [
                        DialogButton("OK", minWidth: 68, isDefault: true) {
                            ImGui.CloseCurrentPopup()
                        }
                    ],
                    width: popupW
                )
            }
        }
        .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(12, 10))
    }

    // MARK: - Helpers

    private func packRGBA(_ r: UInt8, _ g: UInt8, _ b: UInt8, _ a: UInt8) -> ImU32 {
        ImU32(r) | (ImU32(g) << 8) | (ImU32(b) << 16) | (ImU32(a) << 24)
    }

    private func abbreviateHome(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + String(path.dropFirst(home.count))
        }
        return path
    }
}
