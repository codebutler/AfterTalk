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
import AfterTalkChat
import AfterTalkClient
import AppleTalkCore
import AppleTalkP2P
import PAPProtocol
import RetroProxy

/// The Setup Assistant for the first start.
@MainActor
struct SetupWizardScreen: Screen {
    let appState: AppState

    private var wizard: SetupWizardState { appState.setupWizard }

    private let windowWidth: Float = 620
    private let bannerHeight: Float = 62
    private let bodyHeight: Float = 316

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
            style: .dialog,
            open: openBinding,
            size: ImVec2(windowWidth, 0),
            sizeCondition: .always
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

            // Help popover triggered by the header [?] button
            renderHelpPopup()
        }
        .edgeToEdge()
    }

    // MARK: - Header Banner

    @UIBuilder
    private func renderHeaderBanner(width: Float) -> Void {
        let step = wizard.currentStep
        let origin = UI.cursorScreenPos
        let isDark = UI.isDarkMode
        let scheme = appState.appearance.activeScheme

        // Mac OS 9 Installer header tint: blends active Platinum scheme light stop (c1) into crisp white on the right
        let leftR = isDark ? UInt8(min(255, Int(scheme.c3.0) / 2 + 24)) : UInt8(min(255, Int(scheme.c1.0) + 18))
        let leftG = isDark ? UInt8(min(255, Int(scheme.c3.1) / 2 + 24)) : UInt8(min(255, Int(scheme.c1.1) + 18))
        let leftB = isDark ? UInt8(min(255, Int(scheme.c3.2) / 2 + 30)) : UInt8(min(255, Int(scheme.c1.2) + 22))
        let rightR: UInt8 = isDark ? 42 : 244
        let rightG: UInt8 = isDark ? 42 : 246
        let rightB: UInt8 = isDark ? 48 : 252

        let colLeft = IM_COL32(leftR, leftG, leftB, 255)
        let colRight = IM_COL32(rightR, rightG, rightB, 255)
        let colTopHighlight = isDark ? IM_COL32(82, 82, 92, 255) : IM_COL32(255, 255, 255, 220)
        let colBottomRule = isDark ? IM_COL32(20, 20, 24, 255) : IM_COL32(42, 42, 48, 255)

        DrawList(.window) { dl in
            let pMin = origin
            let pMax = ImVec2(origin.x + width, origin.y + bannerHeight)
            dl.pointee.AddRectFilledMultiColor(pMin, pMax, colLeft, colRight, colRight, colLeft)
            // Subtle classic Mac horizontal pinstripe sheen on upper half
            let stripeCol = isDark ? IM_COL32(255, 255, 255, 8) : IM_COL32(255, 255, 255, 36)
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
        let scheme = appState.appearance.activeScheme
        let isWelcome = (wizard.currentStep == .welcome)

        // Authentic Install Mac OS 9 styling:
        // - Welcome step uses the pale lavender-tinted paper canvas
        // - Configuration steps use a crisp white canvas (dark document surface in Dark Mode)
        let bgCol: ImU32 = {
            if isDark {
                return isWelcome ? IM_COL32(36, 36, 44, 255) : IM_COL32(34, 34, 38, 255)
            }
            if isWelcome {
                return IM_COL32(
                    UInt8(min(255, 224 + Int(scheme.c1.0) / 9)),
                    UInt8(min(255, 226 + Int(scheme.c1.1) / 9)),
                    UInt8(min(255, 232 + Int(scheme.c1.2) / 9)),
                    255
                )
            }
            return IM_COL32(255, 255, 255, 255)
        }()
        let borderCol = isDark ? IM_COL32(20, 20, 24, 255) : IM_COL32(52, 52, 58, 255)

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
            case .chat:
                renderChatStep(width: innerW)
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
        Caption("Share files, virtual printers, Retro Proxy, and AppleTalk services from this computer.", wrapped: true)

        Spacing()
        BeginDisabled(!localBinding.value) { [self] in
            renderComputerName(width: width)
        }

        Spacing()
        Spacing()

        RadioButton("Connect to a remote host", active: remoteBinding.value) { [self] in
            wizard.setupMode = .remote
        }
        SetCursorPosX(UI.cursorPos.x + 22)
        Caption("Control AfterTalk running on a Raspberry Pi, Linux server, or another Mac.", wrapped: true)
    }

    /// Comes first, because every service that the next steps turn on uses the name.
    @UIBuilder
    private func renderComputerName(width: Float) -> Void {
        let indent: Float = 22
        SetCursorPosX(UI.cursorPos.x + indent)
        Text("Computer Name:").alignTextToFramePadding()
        SameLine(spacing: 10)
        let fieldX = UI.cursorPos.x
        SetNextItemWidth(min(260, width - fieldX))
        InputTextWithHint("##wiz_computer_name", hint: ComputerName.system, text: Binding(
            get: { wizard.draft.computerName },
            set: { wizard.draft.computerName = $0 }
        ))
        SetCursorPosX(fieldX)
        Caption("Everything you share has this name, and it is your name in chats. People you don't know can see it too.", wrapped: true)
    }

    // MARK: - Remote Host Pairing Step

    @UIBuilder
    private func renderRemoteHostStep(width: Float) -> Void {
        PlatinumGroupBox("Connect to Remote Host", width: width) { [self] in
            RemoteAdminKeyInputPanel(
                appState: appState,
                width: width - 20,
                idPrefix: "wiz_remote",
                showConnectButton: false
            )
        }

        if !appState.remoteHost.pairingStatus.isEmpty {
            Caption(appState.remoteHost.pairingStatus, wrapped: true)
        }
        if !appState.remoteHost.errorMessage.isEmpty {
            Spacing()
            ErrorText(appState.remoteHost.errorMessage)
        }
    }

    // MARK: - Step 2: System Integration

    @UIBuilder
    private func renderSystemNetworkStep(width: Float) -> Void {
        if appState.mountUIPlatform == .linux {
            Text("Configure Linux disk mounting and command-line integration.")
                .wrapped()
            Spacing()

            renderLinuxMounts(width: width)
        } else {
            Text("Install AfterTalk's Helper, Finder Driver, and command-line tool.")
                .wrapped()
            Spacing()

            renderMacIntegration(width: width)
        }

        Spacing()

        renderCommandLineTool(width: width)
    }

    @UIBuilder
    private func renderLinuxMounts(width: Float) -> Void {
        let fskit = appState.fskitService
        PlatinumGroupBox("Mounted Volumes", width: width) { [self] in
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
    }

    @UIBuilder
    private func renderMacIntegration(width: Float) -> Void {
        let fskit = appState.fskitService
        PlatinumGroupBox("macOS System Integration", width: width) { [self] in
            let innerW = width - 20
            let helperStatus = fskit.helperStatus
            let extStatus = fskit.extensionStatus

            if !PlatformBridge.supportsPrivilegedHelper {
                renderMacIntegrationUnavailable(innerW: innerW)
            } else if !fskit.isRunningFromApplications
                && (helperStatus != .enabled || (extStatus != .enabled && extStatus != .unavailable)) {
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
                renderHelper(innerW: innerW)
                Spacing()
                renderFinderDriver(innerW: innerW)
            }

            if let helperError = fskit.helperErrorMessage, !helperError.isEmpty {
                Spacing()
                ErrorText(helperError)
            }
        }
    }

    @UIBuilder
    private func renderMacIntegrationUnavailable(innerW: Float) -> Void {
        let btnW: Float = 124
        Text("AfterTalk Helper: Not Available").alignTextToFramePadding()
        SameLine(offsetFromStartX: innerW - btnW)
        BeginDisabled(true) {
            Button("Install Helper", size: ImVec2(btnW, 0)) {}
        }
        Caption(
            "Only available in the macOS desktop app."
        )

        Spacing()

        Text("Finder Driver: Not Available").alignTextToFramePadding()
        SameLine(offsetFromStartX: innerW - btnW)
        BeginDisabled(true) {
            Button("Enable Driver...", size: ImVec2(btnW, 0)) {}
        }
        Caption(
            "Requires macOS 15.4 or later."
        )
    }

    /// What the helper is doing, with a button at the right if there is something to do about it.
    @UIBuilder
    private func renderHelper(innerW: Float) -> Void {
        let fskit = appState.fskitService
        let helperStatus = fskit.helperStatus
        let helperShortStatus: String = {
            switch helperStatus {
            case .error: return "Unavailable"
            default: return helperStatus.label
            }
        }()
        let helperLine = "AfterTalk Helper: \(helperShortStatus)"
        let helperAction: (label: String, minWidth: Float, run: () -> Void)? = {
            switch helperStatus {
            case .requiresApproval:
                return ("Open System Settings...", 172, { fskit.openSystemExtensionSettings() })
            case .notRegistered, .checking, .error:
                return ("Install Helper", 124, { fskit.registerHelperDaemon() })
            case .enabled, .notFound:
                return nil
            }
        }()
        if let action = helperAction {
            renderStatus(helperLine, button: action.label, minWidth: action.minWidth, innerW: innerW, action: action.run)
        } else {
            Text(helperLine).wrapped()
        }
        let helperCaption: String = {
            switch helperStatus {
            case .requiresApproval:
                return "Approve AfterTalk Helper in System Settings > Login Items & Extensions."
            case .notFound:
                return "The helper service is missing from this build."
            default:
                return "Ethernet access and Finder mounts."
            }
        }()
        Caption(helperCaption, wrapped: true)
    }

    /// The same for the extension that shows disks in Finder.
    @UIBuilder
    private func renderFinderDriver(innerW: Float) -> Void {
        let fskit = appState.fskitService
        let extStatus = fskit.extensionStatus
        let extShortStatus: String = {
            switch extStatus {
            case .error: return "Unavailable"
            default: return extStatus.label
            }
        }()
        let extLine = "Finder Driver: \(extShortStatus)"
        if extStatus != .enabled && extStatus != .unavailable {
            renderStatus(extLine, button: "Enable Driver...", minWidth: 124, innerW: innerW) {
                fskit.openSystemExtensionSettings()
            }
        } else {
            Text(extLine).wrapped()
        }
        let extCaption: String = {
            switch extStatus {
            case .unavailable:
                return "Requires macOS 15.4 or later."
            case .error(let msg):
                return PlatinumForm.friendlyError(msg)
            default:
                return "Show the disks of vintage Macs in Finder."
            }
        }()
        Caption(extCaption, wrapped: true)
    }

    /// Draws a status line with its button at the right, on a line of its own if both don't fit.
    @UIBuilder
    private func renderStatus(
        _ line: String, button label: String, minWidth: Float, innerW: Float, action: @escaping () -> Void
    ) -> Void {
        let btnW = max(minWidth, ceil(UI.calcTextSize(label).x + 24))
        let textW = UI.calcTextSize(line).x
        if textW + 12 <= innerW - btnW {
            Text(line).alignTextToFramePadding()
            SameLine(offsetFromStartX: innerW - btnW)
        } else {
            Text(line).wrapped()
            Dummy(size: ImVec2(0, 0))
            SameLine(offsetFromStartX: innerW - btnW)
        }
        BeginDisabled(!PlatformBridge.supportsPrivilegedHelper) {
            Button(label, size: ImVec2(btnW, 0)) {
                action()
            }
        }
    }

    @UIBuilder
    private func renderCommandLineTool(width: Float) -> Void {
        let fskit = appState.fskitService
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
                ErrorText(fskit.cliInstallError)
            }
        }
    }

    // MARK: - Step 3: Vintage Mac Hardware (Built-in Router)

    @UIBuilder
    private func renderRouterStep(width: Float) -> Void {
        Text("Do you have any real vintage Mac hardware?")
        Spacing()
        Caption("Bridges real vintage Macs on your network with emulators and online peers.", wrapped: true)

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
        Text("Share a folder with your vintage Macs.")
            .wrapped()
        Spacing()

        let enableBinding = Binding<Bool>(
            get: { wizard.draft.enableFileSharing },
            set: { wizard.draft.enableFileSharing = $0 }
        )
        Checkbox("Enable AppleShare", value: enableBinding)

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
                BeginDisabled(!PlatformBridge.supportsSharedFolderPicker) { [self] in
                    Button("Choose...##wiz_fs_choose", size: ImVec2(chooseW, 0)) { [self] in
                        let wizard = self.wizard
                        PlatformBridge.pickSharedFolders(
                            readOnly: wizard.draft.fileSharingReadOnly, allowsMultipleSelection: false
                        ) { picked in
                            guard let folder = picked.first else { return }
                            wizard.draft.sharedFolderPath = folder.path
                            wizard.draft.sharedVolumeName = folder.name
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
        Text("Print from any vintage Mac in the Chooser directly to PDF.")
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
                BeginDisabled(!PlatformBridge.supportsFolderPaths) { [self] in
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
                }
                SetCursorPosX(UI.cursorPos.x + labelX)
                Caption(ClassicPrinterType.hostable.map(\.displayName).joined(separator: ", ") + ".", wrapped: true)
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
        Checkbox("Enable Retro Proxy", value: enableHTTP)

        Spacing()

        PlatinumGroupBox("How to Use on a vintage Mac", width: width) { [self] in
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
        Text("Vintage Macs are more fun with friends. Link up with theirs over the internet to open each other's shared folders, chat, and play network games.")
            .wrapped()
        Spacing()

        let enableP2P = Binding<Bool>(
            get: { wizard.draft.enableP2P },
            set: { wizard.draft.enableP2P = $0 }
        )
        Checkbox("Enable Peer Sharing", value: enableP2P)

        Spacing()

        BeginDisabled(!wizard.draft.enableP2P) { [self] in
            renderFriends(width: width)

            Spacing()

            let labelX = PlatinumForm.labelColumnX(labels: ["Visibility:"], startX: 0, gap: 10)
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
            .itemWidth(max(180, width - labelX))
            SetCursorPosX(UI.cursorPos.x + labelX)
            Caption(wizard.p2pVisibilityDescription, wrapped: true)
        }
    }

    /// The two ways to link up with a friend, both of which can wait.
    @UIBuilder
    private func renderFriends(width: Float) -> Void {
        PlatinumGroupBox("Add Your Friends", width: width) { [self] in
            let innerW = width - 20
            let copyW: Float = 136
            Text("Send a friend an invite link:").alignTextToFramePadding()
            SameLine(offsetFromStartX: innerW - copyW)
            Button(
                wizard.inviteCopied ? "Copied!###wiz_invite" : "Copy Invite Link###wiz_invite", size: ImVec2(copyW, 0)
            ) { [self] in
                wizard.copyInviteLink(appState: appState)
            }
            Caption("They paste it in Settings > Peers > Add Peer... Each link works once, so copy a new one for every friend.", wrapped: true)

            Spacing()

            Text("Or paste a friend's link or code:").alignTextToFramePadding()
            SameLine(spacing: 10)
            SetNextItemWidth(max(140, innerW - UI.cursorPos.x))
            InputTextWithHint("##wiz_friend_code", hint: "aftertalk://peer/... or aft1...", text: wizard.$friendCode, bufferSize: 1024)
            if let problem = wizard.friendCodeProblem(appState: appState) {
                ErrorText(problem)
            } else {
                Caption("No friends with AfterTalk yet? You can do this later in Settings > Peers.", wrapped: true)
            }
        }
    }

    // MARK: - Step 8: Chat

    @UIBuilder
    private func renderChatStep(width: Float) -> Void {
        Text("Chat with people on vintage Macs and with other AfterTalk users.")
            .wrapped()
        Spacing()

        PlatinumGroupBox("Chat Room", width: width) { [self] in
            Checkbox("Open a chat room on my network", value: Binding(
                get: { wizard.draft.enableChatRoom },
                set: { wizard.draft.enableChatRoom = $0 }
            ))
            Caption("Vintage Macs join it with AfterTalk Chat or GlobalTalk Chat.", wrapped: true)
        }

        // The browser has no Lobby yet.
        if !PlatformBridge.isBrowserHosted {
            Spacing()
            PlatinumGroupBox("Lobby", width: width) { [self] in
                let hasPeers = wizard.draft.enableP2P
                BeginDisabled(!hasPeers) { [self] in
                    Checkbox("Show the Lobby", value: Binding(
                        get: { hasPeers && wizard.draft.enableLobby },
                        set: { wizard.draft.enableLobby = $0 }
                    ))
                }
                Caption(
                    hasPeers
                        ? "A room shared over the internet with your peers, and with their peers. While its window is open, everyone "
                            + "in it sees the name \"\(ChatServerConfiguration.nickname(forComputer: wizard.computerName))\", also "
                            + "people you don't know. Macs on your network find the room too."
                        : "The Lobby needs Peer Sharing. Go back one page to turn it on.",
                    wrapped: true
                )
            }
        }
    }

    // MARK: - Step 9: AI Assistants (MCP)

    @UIBuilder
    private func renderMCPStep(width: Float) -> Void {
        Text("Let AI assistants like Claude, Codex, Cursor, and VS Code work with your vintage Macs.")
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
                commandOverride: wizard.mcpCommand(appState: appState)
            )
        }
    }

    // MARK: - Step 10: Additional Services (Extras — Standard Platinum Multi-Column List)

    @UIBuilder
    private func renderExtrasStep(width: Float) -> Void {
        Text("Select any optional services to enable now.")
            .wrapped()
        Spacing()

        let tableHeight = max(180, UI.contentRegionAvail.y)
        ListTable(
            "##wiz_extras_table",
            columns: 2,
            size: ImVec2(width, tableHeight)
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
            TableSetupScrollFreeze(cols: 0, rows: 1)
            TableHeadersRow()

            renderExtraServiceRow(
                id: "time",
                name: "Time Server",
                configSummary: "Sets the clocks of vintage Macs",
                checked: Binding<Bool>(
                    get: { wizard.draft.enableTimeServer },
                    set: { wizard.draft.enableTimeServer = $0 }
                )
            )

            renderExtraServiceRow(
                id: "macip",
                name: "MacIP Internet Gateway",
                configSummary: "Internet access over AppleTalk",
                checked: Binding<Bool>(
                    get: { wizard.draft.enableMacIPGateway },
                    set: { wizard.draft.enableMacIPGateway = $0 }
                )
            )

            renderExtraServiceRow(
                id: "arap",
                name: "Dial-In Server (ARAP)",
                configSummary: "Calls over serial or TCP",
                checked: Binding<Bool>(
                    get: { wizard.draft.enableARAPServer },
                    set: { wizard.draft.enableARAPServer = $0 }
                )
            )

            renderExtraServiceRow(
                id: "netboot",
                name: "NetBoot Server",
                configSummary: "Boot PowerPC Macs over Ethernet",
                checked: Binding<Bool>(
                    get: { wizard.draft.enableNetBootServer },
                    set: { wizard.draft.enableNetBootServer = $0 }
                )
            )
        }
    }

    @UIBuilder
    private func renderExtraServiceRow(
        id: String,
        name: String,
        configSummary: String,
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
    }

    // MARK: - Step 11: Summary ("Ready to Go" — Standard Platinum Multi-Column List)

    @UIBuilder
    private func renderSummaryStep(width: Float) -> Void {
        Text("Review your choices and click Finish to start AfterTalk.")
            .wrapped()
        Spacing()

        let d = wizard.draft
        let rows: [(service: String, status: String, details: String)] = {
            let rtrDetails = d.enableRouter
                ? "Zone \"\(d.routerZoneName.isEmpty ? ComputerName.zone(of: wizard.computerName) : d.routerZoneName)\" (\(wizard.routerSeedModeLabel))"
                : "—"
            let fsDetails = d.enableFileSharing
                ? "\"\(wizard.computerName)\", sharing \(abbreviateHome(d.sharedFolderPath))"
                : "—"
            let prnDetails = d.enablePrinting
                ? "\(PlatinumForm.plural(d.virtualPrinters.count, "printer")) (saved as PDF)"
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
                ? "\"\(wizard.computerName)\" (\(wizard.p2pVisibility.displayLabel))"
                : "—"
            let hasLobby = d.enableP2P && d.enableLobby && !PlatformBridge.isBrowserHosted
            let chatDetails = [d.enableChatRoom ? "Chat room" : nil, hasLobby ? "Lobby" : nil]
                .compactMap { $0 }.joined(separator: ", ")
            let mcpDetails: String = {
                guard d.enableMCP else { return "—" }
                var parts = ["Ready for Claude / Cursor"]
                if d.mcpReadOnly { parts.append("Read-only") }
                return parts.joined(separator: ", ")
            }()
            var enabledExtras: [String] = []
            if d.enableTimeServer { enabledExtras.append("Time Server") }
            if d.enableMacIPGateway { enabledExtras.append("MacIP") }
            if d.enableARAPServer { enabledExtras.append("Dial-In") }
            if d.enableNetBootServer { enabledExtras.append("NetBoot") }

            return [
                ("Vintage Mac Router", d.enableRouter ? "On" : "Off", rtrDetails),
                ("AppleShare", d.enableFileSharing ? "On" : "Off", fsDetails),
                ("Virtual Printers", d.enablePrinting ? "On" : "Off", prnDetails),
                ("Retro Proxy", proxyOn ? "On" : "Off", proxyDetails),
                ("Peer Sharing", d.enableP2P ? "On" : "Off", p2pDetails),
                ("Chat", chatDetails.isEmpty ? "Off" : "On", chatDetails.isEmpty ? "—" : chatDetails),
                ("AI Assistants (MCP)", d.enableMCP ? "On" : "Off", mcpDetails),
                ("Optional Services", enabledExtras.isEmpty ? "Off" : "On", enabledExtras.isEmpty ? "None" : enabledExtras.joined(separator: ", ")),
            ]
        }()

        let tableHeight = max(180, UI.contentRegionAvail.y)
        ListTable(
            "##wiz_summary_table",
            columns: 3,
            size: ImVec2(width, tableHeight)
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
        let canConnectRemote = !appState.remoteHost.keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (appState.remoteHost.showAdvancedLAN && !appState.remoteHost.lanURLDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        let leading: [DialogButton] = isFirst
            ? [
                DialogButton("Skip Setup", minWidth: 92) { [self] in
                    wizard.skip(appState: appState)
                }
            ]
            : []

        if !isFirst {
            let stepNum = isRemoteStep ? 2 : ((SetupWizardStep.localSteps.firstIndex(of: step) ?? 0) + 1)
            let totalSteps = isRemoteStep ? 2 : SetupWizardStep.localSteps.count
            GenevaScope {
                Text("Step \(stepNum) of \(totalSteps)")
                    .alignTextToFramePadding()
            }
            SameLine(offsetFromStartX: startLocal.x + padX)
        }

        let primaryTitle = isRemoteStep ? "Connect" : (isLast ? "Finish" : "Continue")
        let primaryEnabled = isRemoteStep
            ? canConnectRemote : step != .p2p || wizard.friendCodeProblem(appState: appState) == nil

        let trailing: [DialogButton] = [
            DialogButton("Go Back", minWidth: 92, enabled: !isFirst) { [self] in
                if let prev = step.previous(mode: wizard.setupMode) {
                    if isRemoteStep { appState.remoteHost.cancelHostCheck() }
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
            spacing: 12,
            topSpacing: 0,
            bottomInset: 0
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

        Popup("##setup_wizard_help", padding: DialogButtonBar.dialogWindowPadding) { [self] in
            let popupW: Float = 340
            Group { [self] in
                Text(wizard.currentStep.title)
                Separator()
                Spacing()
                Child("##setup_help_text", size: ImVec2(popupW, 0), childFlags: ImGuiChildFlags(ImGuiChildFlags_AutoResizeY.rawValue)) {
                    Caption(wizard.currentStep.helpText, wrapped: true)
                }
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
    }

    // MARK: - Helpers

    private func abbreviateHome(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + String(path.dropFirst(home.count))
        }
        return path
    }
}
