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
            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue)) { [self] in
                wizard.skip(appState: appState)
            }

            let availW = UI.contentRegionAvail.x

            // 1. Classic Mac OS 9 Installer Header Banner (icon + title + [?] help button)
            renderHeaderBanner(width: availW)

            // 2. Classic Mac OS 9 Installer Body Canvas (tinted surface + subtle watermark)
            let effectiveBodyHeight: Float = (wizard.currentStep == .mcp) ? 356 : bodyHeight
            renderBodyCanvas(width: availW, height: effectiveBodyHeight)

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
        Image(textureID: step.iconTexture(dark: isDark), size: ImVec2(32, 32))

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
        // - Welcome step uses the pale lavender-tinted paper canvas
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
        let borderCol = isDark ? packRGBA(20, 20, 24, 255) : packRGBA(52, 52, 58, 255)

        DrawList(.window) { dl in
            let pMin = origin
            let pMax = ImVec2(origin.x + width, origin.y + height)
            dl.pointee.AddRectFilled(pMin, pMax, bgCol)

            // Bottom separator rule between body canvas and Platinum button strip
            dl.pointee.AddLine(ImVec2(pMin.x, pMax.y - 1), ImVec2(pMax.x, pMax.y - 1), borderCol, 1.0)
        }

        let startLocal = UI.cursorPos
        let padX: Float = 20
        let padY: Float = 14
        let innerW = width - padX * 2
        let innerH = height - padY * 2

        SetCursorPos(ImVec2(startLocal.x + padX, startLocal.y + padY))
        let bodyChildFlags: ImGuiWindowFlags = (wizard.currentStep == .mcp)
            ? ImGuiWindowFlags(
                ImGuiWindowFlags_NoBackground.rawValue |
                ImGuiWindowFlags_NoScrollbar.rawValue |
                ImGuiWindowFlags_NoScrollWithMouse.rawValue
            )
            : ImGuiWindowFlags(ImGuiWindowFlags_NoBackground.rawValue)
        Child(
            "##setup_wizard_body",
            size: ImVec2(innerW, innerH),
            windowFlags: bodyChildFlags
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
            case .remoteHost:
                renderRemoteHostStep(width: innerW)
            }
        }

        SetCursorPos(ImVec2(startLocal.x, startLocal.y + height))
    }

    // MARK: - Step 1: Welcome

    @UIBuilder
    private func renderWelcomeStep(width: Float) -> Void {
        Spacing()
        Text("Welcome to AfterTalk. How would you like to get started?")
            .wrapped()

        Spacing()
        Spacing()

        let localBinding = Binding<Bool>(
            get: { wizard.setupMode == .local },
            set: { if $0 { wizard.setupMode = .local } }
        )
        let remoteBinding = Binding<Bool>(
            get: { wizard.setupMode == .remote },
            set: { if $0 { wizard.setupMode = .remote } }
        )

        RadioButton("Set up on this computer", active: localBinding.value) { [self] in
            wizard.setupMode = .local
        }
        SetCursorPosX(UI.cursorPos.x + 22)
        Caption("Share files, virtual printers, web proxy, and AppleTalk services from this machine.", wrapped: true)

        Spacing()
        Spacing()

        RadioButton("Connect to a remote host", active: remoteBinding.value) { [self] in
            wizard.setupMode = .remote
        }
        SetCursorPosX(UI.cursorPos.x + 22)
        Caption("Control AfterTalk running on a Raspberry Pi, Linux server, or another Mac.", wrapped: true)
    }

    // MARK: - Remote Host Pairing Step

    @UIBuilder
    private func renderRemoteHostStep(width: Float) -> Void {
        PlatinumGroupBox("Pair with Remote Host", width: width) { [self] in
            RemoteAdminKeyInputPanel(
                appState: appState,
                width: width - 20,
                idPrefix: "wiz_remote",
                showConnectButton: false
            )
        }

        if !appState.hostSwitcherError.isEmpty {
            Spacing()
            Text(appState.hostSwitcherError)
                .wrapped()
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
        }
    }

    // MARK: - Step 2: System Integration

    @UIBuilder
    private func renderSystemNetworkStep(width: Float) -> Void {
        let fskit = appState.fskitService
        let isLinux = appState.mountUIPlatform == .linux

        if isLinux {
            Text("Configure Linux disk mounting and command-line integration.")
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
                    let wizard = self.wizard
                    PlatformBridge.chooseOpenURLsAsync(
                        title: "Choose Default Mount Folder",
                        prompt: "Select Folder",
                        canChooseFiles: false,
                        canChooseDirectories: true,
                        allowsMultipleSelection: false
                    ) { urls in
                        if let url = urls.first {
                            wizard.linuxMountBaseDirectory = url.path
                        }
                    }
                }
            }
        } else {
            Text("Install AfterTalk's Helper, Finder Driver, and command-line tool.")
                .wrapped()
            Spacing()

            PlatinumGroupBox("macOS System Integration", width: width) { [self] in
                let innerW = width - 20
                let helperStatus = fskit.helperStatus
                let extStatus = fskit.extensionStatus
                let inApps = fskit.isRunningFromApplications

                if !PlatformBridge.supportsPrivilegedHelper {
                    let btnW: Float = 124
                    Text("AfterTalk Helper: Not Available").alignTextToFramePadding()
                    SameLine(offsetFromStartX: innerW - btnW)
                    BeginDisabled(true) {
                        Button("Install Helper", size: ImVec2(btnW, 0)) {}
                    }
                    Caption(
                        PlatformBridge.isBrowserHosted
                            ? "Not available in the browser demo."
                            : "Only available in the macOS desktop app."
                    )

                    Spacing()

                    Text("Finder Driver: Not Available").alignTextToFramePadding()
                    SameLine(offsetFromStartX: innerW - btnW)
                    BeginDisabled(true) {
                        Button("Enable Driver...", size: ImVec2(btnW, 0)) {}
                    }
                    Caption(
                        PlatformBridge.isBrowserHosted
                            ? "Not available in the browser demo."
                            : "Requires macOS 15.4 or later."
                    )
                } else if !inApps && (helperStatus != .enabled || (extStatus != .enabled && extStatus != .unavailable)) {
                    Text("Move AfterTalk to /Applications to install the Helper and Finder Driver.")
                        .wrapped()
                    Spacing()
                    let moveBtnLabel = "Move to Applications & Restart"
                    let moveBtnW = max(218, ceil(UI.calcTextSize(moveBtnLabel).x + 24))
                    BeginDisabled(!PlatformBridge.supportsPrivilegedHelper) { [self] in
                        Button(moveBtnLabel, size: ImVec2(moveBtnW, 0)) { [self] in
                            appState.moveToApplicationsAndRestart(fromWizard: true)
                        }
                    }
                } else {
                    // Helper row
                    Text("AfterTalk Helper: \(helperStatus.label)").alignTextToFramePadding()
                    if helperStatus == .requiresApproval {
                        let btnW: Float = 158
                        SameLine(offsetFromStartX: innerW - btnW)
                        BeginDisabled(!PlatformBridge.supportsPrivilegedHelper) {
                            Button("Open System Settings...", size: ImVec2(btnW, 0)) {
                                fskit.openSystemExtensionSettings()
                            }
                        }
                    } else if helperStatus != .enabled {
                        let btnW: Float = 124
                        SameLine(offsetFromStartX: innerW - btnW)
                        BeginDisabled(!PlatformBridge.supportsPrivilegedHelper) {
                            Button("Install Helper", size: ImVec2(btnW, 0)) {
                                fskit.registerHelperDaemon()
                            }
                        }
                    }
                    Caption("Ethernet access and Finder mounts.")

                    Spacing()

                    // Finder Driver row
                    Text("Finder Driver: \(extStatus.label)").alignTextToFramePadding()
                    if extStatus != .enabled && extStatus != .unavailable {
                        let btnW: Float = 124
                        SameLine(offsetFromStartX: innerW - btnW)
                        BeginDisabled(!PlatformBridge.supportsPrivilegedHelper) {
                            Button("Enable Driver...", size: ImVec2(btnW, 0)) {
                                fskit.openSystemExtensionSettings()
                            }
                        }
                    }
                    Caption(extStatus == .unavailable ? "Requires macOS 15.4 or later." : "Mount Classic Mac disks in Finder.")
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
                let canInstall = PlatformBridge.supportsDesktopServices && !fskit.needsMoveToApplications
                SameLine(offsetFromStartX: innerW - btnW)
                BeginDisabled(!canInstall) {
                    Button(btnLabel, size: ImVec2(btnW, 0)) {
                        fskit.installCLISymlink()
                    }
                }
            }

            let cliCaption: String = {
                if !PlatformBridge.supportsDesktopServices {
                    return "Not available in the browser demo."
                }
                if cliStatus.isInstalled {
                    return "Ready to use in Terminal and AI assistants."
                }
                if fskit.needsMoveToApplications {
                    return "Move AfterTalk to /Applications first."
                }
                return "Links /usr/local/bin/aft for Terminal and AI assistants."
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
        Spacing()
        Caption("Bridges real Classic Macs on your network with emulators and online peers.", wrapped: true)

        Spacing()
        Spacing()

        RadioButton("No — Emulators or single network only", active: !wizard.draft.enableRouter) { [self] in
            wizard.draft.enableRouter = false
        }
        Spacing()
        RadioButton("Yes — Enable the built-in router", active: wizard.draft.enableRouter) { [self] in
            wizard.draft.enableRouter = true
        }
    }

    // MARK: - Step 4: File Sharing

    @UIBuilder
    private func renderFileSharingStep(width: Float) -> Void {
        Text("Share a folder with your Classic Macs.")
            .wrapped()
        Spacing()

        let enableBinding = Binding<Bool>(
            get: { wizard.draft.enableFileSharing },
            set: { wizard.draft.enableFileSharing = $0 }
        )
        Checkbox("Enable File Sharing", value: enableBinding)

        Spacing()

        BeginDisabled(!wizard.draft.enableFileSharing) { [self] in
            PlatinumGroupBox("Shared Folder", width: width) { [self] in
                let innerW = width - 20
                let labelX = PlatinumForm.labelColumnX(labels: ["Folder:"], startX: 0, gap: 10)
                let chooseW: Float = 82
                let pathW = max(140, innerW - labelX - chooseW - 8)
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
                Text("Folder:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelX)
                SetNextItemWidth(pathW)
                InputText("##wiz_fs_path", text: pathBinding)
                SameLine(spacing: 8)
                Button("Choose...##wiz_fs_choose", size: ImVec2(chooseW, 0)) { [self] in
                    let wizard = self.wizard
                    PlatformBridge.chooseOpenURLsAsync(
                        title: "Choose Folder to Share",
                        prompt: "Select Folder",
                        canChooseFiles: false,
                        canChooseDirectories: true,
                        allowsMultipleSelection: false
                    ) { urls in
                        if let url = urls.first {
                            wizard.draft.sharedFolderPath = url.path
                            wizard.draft.sharedVolumeName = url.lastPathComponent.isEmpty ? "Public" : url.lastPathComponent
                            wizard.draft.sharedFolderExists = true
                        }
                    }
                }
            }
        }
    }

    // MARK: - Step 5: Virtual Printers

    @UIBuilder
    private func renderPrintingStep(width: Float) -> Void {
        Text("Print from any Classic Mac in the Chooser directly to PDF.")
            .wrapped()
        Spacing()

        let enableBinding = Binding<Bool>(
            get: { wizard.draft.enablePrinting },
            set: { wizard.draft.enablePrinting = $0 }
        )
        Checkbox("Enable Virtual Printers", value: enableBinding)

        Spacing()

        BeginDisabled(!wizard.draft.enablePrinting) { [self] in
            PlatinumGroupBox("Saved Prints", width: width) { [self] in
                let innerW = width - 20
                let labelX = PlatinumForm.labelColumnX(labels: ["Save to:"], startX: 0, gap: 10)
                let chooseW: Float = 82
                let pathW = max(140, innerW - labelX - chooseW - 8)
                let outBinding = Binding<String>(
                    get: { wizard.draft.printOutputDirectory },
                    set: { wizard.draft.printOutputDirectory = $0 }
                )
                Text("Save to:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelX)
                SetNextItemWidth(pathW)
                InputText("##wiz_prn_out", text: outBinding)
                SameLine(spacing: 8)
                Button("Choose...##wiz_prn_choose", size: ImVec2(chooseW, 0)) { [self] in
                    let wizard = self.wizard
                    PlatformBridge.chooseOpenURLsAsync(
                        title: "Choose Print Output Folder",
                        prompt: "Select Folder",
                        canChooseFiles: false,
                        canChooseDirectories: true,
                        allowsMultipleSelection: false
                    ) { urls in
                        if let url = urls.first {
                            wizard.draft.printOutputDirectory = url.path
                        }
                    }
                }
                SetCursorPosX(UI.cursorPos.x + labelX)
                Caption("LaserWriter, ImageWriter II/LQ, HP DeskWriter, and Color StyleWriter.", wrapped: true)
            }
        }
    }

    // MARK: - Step 6: Web Proxy

    @UIBuilder
    private func renderRetroProxyStep(width: Float) -> Void {
        Text("Browse modern HTTPS websites from vintage Mac browsers.")
            .wrapped()
        Spacing()

        let enableHTTP = Binding<Bool>(
            get: { wizard.draft.enableHTTPProxy },
            set: { wizard.draft.enableHTTPProxy = $0 }
        )
        Checkbox("Enable Web Proxy", value: enableHTTP)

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

            Spacing()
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
        Text("Share files and printers with trusted friends' Classic Macs over the internet.")
            .wrapped()
        Spacing()

        let enableP2P = Binding<Bool>(
            get: { wizard.draft.enableP2P },
            set: { wizard.draft.enableP2P = $0 }
        )
        Checkbox("Enable Peer Sharing", value: enableP2P)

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
    }

    // MARK: - Step 8: AI Assistants (MCP)

    @UIBuilder
    private func renderMCPStep(width: Float) -> Void {
        Text("Let AI assistants like Claude, Codex, Cursor, and VS Code work with your Classic Macs.")
            .wrapped()
        Spacing()

        let enableMCP = Binding<Bool>(
            get: { wizard.draft.enableMCP },
            set: { wizard.draft.enableMCP = $0 }
        )
        Checkbox("Enable MCP Server", value: enableMCP)

        Spacing()

        let remainingH = max(200, UI.contentRegionAvail.y - 4)
        BeginDisabled(!wizard.draft.enableMCP) { [self] in
            MCPAgentInstructionsView(
                appState: appState,
                width: width,
                fixedHeight: remainingH,
                idPrefix: "wiz_mcp_agent",
                sourceOverride: .setupWizard,
                commandPathOverride: wizard.mcpCommandPath(appState: appState)
            )
        }
    }

    // MARK: - Step 9: Additional Services (Extras — Standard Platinum Multi-Column List)

    @UIBuilder
    private func renderExtrasStep(width: Float) -> Void {
        Text("Select any optional services to enable now.")
            .wrapped()
        Spacing()

        let tableHeight = max(180, UI.contentRegionAvail.y)
        ListFontScope { [self] in
            Table(
                "##wiz_extras_table",
                columns: 3,
                flags: PlatinumForm.tableFlags,
                outerSize: ImVec2(width, tableHeight)
            ) { [self] in
                TableSetupColumn(
                    "Service",
                    flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue),
                    initWidthOrWeight: 224
                )
                TableSetupColumn(
                    "Summary",
                    flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue),
                    initWidthOrWeight: 1.0
                )
                TableSetupColumn(
                    "##wiz_extras_info",
                    flags: ImGuiTableColumnFlags(
                        ImGuiTableColumnFlags_WidthFixed.rawValue |
                        ImGuiTableColumnFlags_NoResize.rawValue
                    ),
                    initWidthOrWeight: 32
                )
                TableSetupScrollFreeze(cols: 0, rows: 1)
                TableHeadersRow()

                renderExtraServiceRow(
                    id: "time",
                    name: "Network Time Server",
                    configSummary: "Syncs Classic Mac clocks",
                    infoTitle: "Network Time Server",
                    infoDetail: "Keeps vintage Mac clocks accurate automatically using TimeLord (for System 6 through Mac OS 8.1) and network time (for Mac OS 8.5 and 9 Date & Time).",
                    checked: Binding<Bool>(
                        get: { wizard.draft.enableTimeServer },
                        set: { wizard.draft.enableTimeServer = $0 }
                    )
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
                    )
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
                    )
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
                    )
                )
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
        }
    }

    @UIBuilder
    private func renderExtraServiceRow(
        id: String,
        name: String,
        configSummary: String,
        infoTitle: String,
        infoDetail: String,
        checked: Binding<Bool>
    ) -> Void {
        TableNextRow()
        TableSetColumnIndex(0)
        Checkbox("\(name)##wiz_extra_\(id)", value: checked)

        TableSetColumnIndex(1)
        if checked.value {
            Text(configSummary).alignTextToFramePadding()
        } else {
            TextDisabled(configSummary).alignTextToFramePadding()
        }

        TableSetColumnIndex(2)
        let infoBtnSize: Float = 20
        let cellW = UI.contentRegionAvail.x
        if cellW > infoBtnSize {
            SetCursorPosX(UI.cursorPos.x + floor((cellW - infoBtnSize) * 0.5))
        }
        WithFont(AppFonts.charcoalSmall ?? AppFonts.charcoal) {
            Button("i##wiz_info_\(id)", size: ImVec2(infoBtnSize, infoBtnSize)) { [self] in
                wizard.showServiceInfo(title: infoTitle, detail: infoDetail)
            }
            .tooltip("About \(name)")
        }
    }

    // MARK: - Step 10: Summary ("Ready to Go" — Standard Platinum Multi-Column List)

    @UIBuilder
    private func renderSummaryStep(width: Float) -> Void {
        Text("Review your choices and click Finish to start AfterTalk.")
            .wrapped()
        Spacing()

        let d = wizard.draft
        let rows: [(service: String, status: String, details: String)] = {
            let rtrDetails = d.enableRouter
                ? "Zone \"\(d.routerZoneName)\" (\(wizard.routerSeedModeLabel))"
                : "—"
            let fsDetails = d.enableFileSharing
                ? "\"\(d.fileSharingServerName)\", sharing \(abbreviateHome(d.sharedFolderPath))"
                : "—"
            let prnDetails = d.enablePrinting
                ? "\(PlatinumForm.plural(d.enabledVirtualPrinterCount, "printer")) (saved as PDF)"
                : "—"
            let proxyOn = d.enableHTTPProxy || d.enableTLSBridge
            let proxyDetails: String = {
                if d.enableHTTPProxy && d.enableTLSBridge {
                    return "\(wizard.formattedProxyEndpoint), Mail & Chat Bridge"
                } else if d.enableHTTPProxy {
                    return wizard.formattedProxyEndpoint
                } else if d.enableTLSBridge {
                    return "Mail & Chat Bridge"
                }
                return "—"
            }()
            let p2pDetails = d.enableP2P
                ? "\"\(d.p2pDisplayName)\" (\(wizard.p2pVisibility.displayLabel))"
                : "—"
            let mcpDetails: String = {
                guard d.enableMCP else { return "—" }
                var parts = ["Ready for Claude / Cursor"]
                if d.mcpEnableLocalHTTP { parts.append("HTTP :\(d.mcpHTTPPort)") }
                if d.mcpReadOnly { parts.append("Read-Only") }
                return parts.joined(separator: ", ")
            }()
            var enabledExtras: [String] = []
            if d.enableTimeServer { enabledExtras.append("Time Server") }
            if d.enableMacIPGateway { enabledExtras.append("MacIP") }
            if d.enableARAPServer { enabledExtras.append("Dial-In") }
            if d.enableNetBootServer { enabledExtras.append("NetBoot") }

            return [
                ("Vintage Mac Router", d.enableRouter ? "On" : "Off", rtrDetails),
                ("File Sharing", d.enableFileSharing ? "On" : "Off", fsDetails),
                ("Virtual Printers", d.enablePrinting ? "On" : "Off", prnDetails),
                ("Web Proxy", proxyOn ? "On" : "Off", proxyDetails),
                ("Peer Sharing", d.enableP2P ? "On" : "Off", p2pDetails),
                ("AI Assistants (MCP)", d.enableMCP ? "On" : "Off", mcpDetails),
                ("Optional Services", enabledExtras.isEmpty ? "Off" : "On", enabledExtras.isEmpty ? "None" : enabledExtras.joined(separator: ", ")),
            ]
        }()

        let tableHeight = max(180, UI.contentRegionAvail.y)
        ListFontScope {
            Table(
                "##wiz_summary_table",
                columns: 3,
                flags: PlatinumForm.tableFlags,
                outerSize: ImVec2(width, tableHeight)
            ) {
                TableSetupColumn(
                    "Service",
                    flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue),
                    initWidthOrWeight: 162
                )
                TableSetupColumn(
                    "Status",
                    flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue),
                    initWidthOrWeight: 54
                )
                TableSetupColumn(
                    "Configuration",
                    flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue),
                    initWidthOrWeight: 1.0
                )
                TableSetupScrollFreeze(cols: 0, rows: 1)
                TableHeadersRow()

                ForEachIndex(rows.indices) { i in
                    let row = rows[i]
                    TableNextRow()
                    TableSetColumnIndex(0)
                    Text(row.service)
                    TableSetColumnIndex(1)
                    if row.status == "On" {
                        Text(row.status)
                    } else {
                        TextDisabled(row.status)
                    }
                    TableSetColumnIndex(2)
                    if row.status == "On" {
                        Text(row.details)
                    } else {
                        TextDisabled(row.details)
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
        }
    }

    // MARK: - Footer Bar

    @UIBuilder
    private func renderFooterBar(width: Float) -> Void {
        let step = wizard.currentStep
        let padX: Float = 16
        let startLocal = UI.cursorPos

        SetCursorPos(ImVec2(startLocal.x + padX, startLocal.y + 4))

        let isFirst = (step == .welcome)
        let isLast = (step == .summary || step == .remoteHost)
        let isRemoteStep = (step == .remoteHost)
        let canConnectRemote = !appState.hostSwitcherKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (appState.hostSwitcherShowAdvancedLAN && !appState.hostSwitcherLANURLDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        let leading: [DialogButton] = isFirst
            ? [
                DialogButton("Skip Setup", minWidth: 92) { [self] in
                    wizard.skip(appState: appState)
                }
            ]
            : []

        if !isFirst {
            let stepNum = isRemoteStep ? 2 : (step.rawValue + 1)
            let totalSteps = isRemoteStep ? 2 : SetupWizardStep.localSteps.count
            GenevaScope {
                Text("Step \(stepNum) of \(totalSteps)")
                    .alignTextToFramePadding()
            }
            SameLine(offsetFromStartX: startLocal.x + padX)
        }

        let primaryTitle = isRemoteStep ? "Connect" : (isLast ? "Finish" : "Continue")
        let primaryEnabled = isRemoteStep ? canConnectRemote : true

        let trailing: [DialogButton] = [
            DialogButton("Go Back", minWidth: 92, enabled: !isFirst) { [self] in
                if let prev = step.previous(mode: wizard.setupMode) {
                    wizard.currentStep = prev
                }
            },
            DialogButton(primaryTitle, minWidth: 92, enabled: primaryEnabled, isDefault: true) { [self] in
                if isRemoteStep {
                    wizard.connectRemoteHostAndFinish(appState: appState)
                } else if let next = step.next(mode: wizard.setupMode) {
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
                Child("##setup_help_text", size: ImVec2(popupW, 0), childFlags: ImGuiChildFlags(ImGuiChildFlags_AutoResizeY.rawValue)) {
                    Caption(wizard.currentStep.helpText, wrapped: true)
                }
                Spacing()
                DialogButtonBar(
                    trailing: [
                        DialogButton("OK", minWidth: 68, isDefault: true) {
                            CloseCurrentPopup.now()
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
                Child("##setup_info_text", size: ImVec2(popupW, 0), childFlags: ImGuiChildFlags(ImGuiChildFlags_AutoResizeY.rawValue)) {
                    Caption(wizard.infoPopupDetail, wrapped: true)
                }
                Spacing()
                DialogButtonBar(
                    trailing: [
                        DialogButton("OK", minWidth: 68, isDefault: true) {
                            CloseCurrentPopup.now()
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
