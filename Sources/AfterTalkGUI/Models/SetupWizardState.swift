// SetupWizardState.swift
// AfterTalkGUI
//
// Observable state and persistence bridge for the Classic Mac OS 9–style
// AfterTalk Setup Assistant (first-time setup wizard).

import Foundation
import AfterTalkClient
import AFPServer
import AppleTalkCore
import AppleTalkP2P
import AppleTalkRouter
import RetroProxy
import SwiftImGui

/// Setup flow chosen on the Welcome step of the AfterTalk Setup Assistant.
enum SetupWizardMode: Int {
    /// Set up AfterTalk services locally on this computer.
    case local = 0
    /// Connect directly to a remote headless AfterTalk host (Raspberry Pi, Linux server, or headless Mac).
    case remote = 1
}

/// Ordered steps in the AfterTalk Setup Assistant.
enum SetupWizardStep: Int, CaseIterable {
    case welcome = 0
    case systemNetwork = 1
    case router = 2
    case fileSharing = 3
    case printing = 4
    case retroProxy = 5
    case p2p = 6
    case mcp = 7
    case extras = 8
    case summary = 9
    case remoteHost = 10

    /// Steps belonging to the normal local setup flow.
    ///
    /// A browser has no Helper, Finder Driver or command-line tool to install, so the web app has no
    /// System Integration step.
    static let localSteps: [SetupWizardStep] = [
        .welcome, .systemNetwork, .router, .fileSharing, .printing, .retroProxy, .p2p, .mcp, .extras, .summary
    ].filter { $0 != .systemNetwork || !PlatformBridge.isBrowserHosted }

    var title: String {
        switch self {
        case .welcome: return "Welcome"
        case .systemNetwork: return "System Integration"
        case .router: return "Vintage Mac Hardware"
        case .fileSharing: return "File Sharing"
        case .printing: return "Virtual Printers"
        case .retroProxy: return "Web Proxy"
        case .p2p: return "Peer Sharing"
        case .mcp: return "AI Assistants (MCP)"
        case .extras: return "Additional Services"
        case .summary: return "Ready to Go"
        case .remoteHost: return "Connect to Remote Host"
        }
    }

    var overviewLabel: String {
        switch self {
        case .welcome: return "Welcome"
        case .systemNetwork: return "Set up system integration"
        case .router: return "Connect real vintage Mac hardware"
        case .fileSharing: return "Turn on File Sharing (~/Public)"
        case .printing: return "Turn on Virtual Printers"
        case .retroProxy: return "Turn on Web Proxy for older browsers"
        case .p2p: return "Join Peer Sharing"
        case .mcp: return "Connect AI assistants (MCP)"
        case .extras: return "Choose optional services"
        case .summary: return "Review and start"
        case .remoteHost: return "Pair with a remote AfterTalk host"
        }
    }

    var helpText: String {
        switch self {
        case .welcome:
            return "Choose whether to run services on this computer, or connect to AfterTalk on a Raspberry Pi, Linux server, or another Mac. You can switch hosts anytime from AfterTalk > Switch Host."
        case .systemNetwork:
            return "On macOS, the AfterTalk Helper lets AfterTalk talk directly to Macs on your Ethernet network, and the Finder Driver lets shared Classic Mac disks appear on your Desktop. On Linux, shared disks mount into ~/AfterTalk."
        case .router:
            return "If you own real vintage Macs on Ethernet or LocalTalk, turning on the built-in router lets them see your emulators and online peers in the Chooser. Auto mode checks for an existing router first so it won't conflict with your network."
        case .fileSharing:
            return "File Sharing makes a folder on this computer appear in the Chooser on your Classic Macs. Turning on TCP/IP sharing also lets Mac OS 8.5–9 and modern Macs connect. macOS creates ~/Public automatically for every user."
        case .printing:
            return "Virtual printers show up directly in your Classic Mac's Chooser. Anything you print is automatically saved as a PDF in your chosen folder — or you can forward jobs to a real printer later in Settings."
        case .retroProxy:
            return "Older Classic Mac web browsers can't load modern secure (HTTPS) websites on their own. The Web Proxy fetches modern websites for them on this computer and sends clean pages back to your Classic Mac."
        case .p2p:
            return "Peer Sharing lets you securely share files and printers with trusted friends' Classic Macs over the internet without configuring your home router. Discoverable lists you in the Directory, and anyone new must ask your approval before connecting."
        case .mcp:
            return "The MCP server lets AI assistants like Claude, Codex, Cursor, and VS Code inspect your Classic Macs, transfer files, and help control AfterTalk. Click Agent Instructions… for step-by-step setup. Every new assistant requires your one-time approval in Settings > MCP."
        case .extras:
            return "These optional services start off by default. Check any you want running now, or click [i] for more details. You can turn them on anytime later in Settings."
        case .summary:
            return "Clicking Finish saves your choices, starts every enabled service right away, and remembers what is running so it starts again automatically next time you open AfterTalk."
        case .remoteHost:
            return "Run 'aft daemon invite' on your remote host, then paste the key or link into the box. Expand Direct LAN Connection (Advanced) to connect directly over your local network."
        }
    }

    @MainActor
    func iconTexture(dark: Bool = false) -> ImTextureID {
        let icons = SystemIconTextures.shared
        switch self {
        case .welcome: return icons.aftertalk32(dark: dark)
        case .systemNetwork: return icons.finder32
        case .router: return icons.router32
        case .fileSharing: return icons.appleShare32
        case .printing: return icons.laserWriter32
        case .retroProxy: return icons.proxy32
        case .p2p: return icons.peers32
        case .mcp: return icons.mcp32
        case .extras: return icons.suitcase32
        case .summary: return icons.chooser32
        case .remoteHost: return icons.remoteManagement32
        }
    }

    func previous(mode: SetupWizardMode) -> SetupWizardStep? {
        if self == .remoteHost { return .welcome }
        guard let idx = Self.localSteps.firstIndex(of: self), idx > 0 else { return nil }
        return Self.localSteps[idx - 1]
    }

    func next(mode: SetupWizardMode) -> SetupWizardStep? {
        if self == .welcome && mode == .remote { return .remoteHost }
        if self == .remoteHost { return nil }
        guard let idx = Self.localSteps.firstIndex(of: self), idx + 1 < Self.localSteps.count else { return nil }
        return Self.localSteps[idx + 1]
    }
}

/// MainActor state backing `SetupWizardScreen`.
@MainActor
final class SetupWizardState {
    @State var currentStep: SetupWizardStep = .welcome
    @State var setupMode: SetupWizardMode = .local
    @State var draft: SetupWizardDraft = SetupWizardDefaults.makeRecommendedDraft(
        hostName: Host.current().localizedName
    )
    @State var browseScope: AppleTalkBrowseScope = .automatic
    @State var selectedInterface: String = ""
    @State var enableLToUDP: Bool = true
    @State var linuxMountBaseDirectory: String = ""
    @State var detectedLANIP: String = ""
    /// Optional deterministic path override for automated QA screenshots.
    var mcpCommandPathOverride: String?
    @State var showHelpPopover: Bool = false
    @State var showServiceInfoPopup: Bool = false
    @State var infoPopupTitle: String = ""
    @State var infoPopupDetail: String = ""
    @State var proxyCopyFeedback: String = ""
    @State var statusError: String = ""
    @State var sharedFolderOriginNote: String = ""
    /// Setup was finished before, so the draft holds today's settings and finishing keeps every setting
    /// that the assistant does not ask about.
    private(set) var isRerun = false

    /// Fills the draft: with recommended defaults the first time (preserving user-specific paths if already
    /// configured), with the current settings once setup was completed.
    func prepare(from appState: AppState) {
        currentStep = .welcome
        setupMode = .local
        mcpCommandPathOverride = nil
        showHelpPopover = false
        proxyCopyFeedback = ""
        statusError = ""

        if appState.links.interfaces.isEmpty {
            appState.refreshInterfaces()
        }
        appState.refreshSerialDevices()
        appState.fskitService.refreshAll()

        let homePath = FileManager.default.homeDirectoryForCurrentUser.path
        let platform = appState.mountUIPlatform
        let sharedRes = SetupWizardDefaults.resolveDefaultSharedFolder(
            homeDirectory: homePath,
            platform: platform
        )
        sharedFolderOriginNote = sharedRes.originNote

        var nextDraft = SetupWizardDefaults.makeRecommendedDraft(
            hostName: Host.current().localizedName,
            homeDirectory: homePath,
            platform: platform
        )

        // Preserve any existing shared volume if the user already configured one before re-running the wizard
        if let firstVol = appState.fileSharingService.volumes.first {
            nextDraft.sharedFolderPath = firstVol.path
            nextDraft.sharedVolumeName = firstVol.name
            var isDir: ObjCBool = false
            nextDraft.sharedFolderExists = FileManager.default.fileExists(atPath: firstVol.path, isDirectory: &isDir) && isDir.boolValue
        }
        if !appState.fileSharingService.serverName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            nextDraft.fileSharingServerName = appState.fileSharingService.serverName
        }

        if !appState.printSharingService.outputDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            nextDraft.printOutputDirectory = appState.printSharingService.outputDirectory
        }
        if !appState.printSharingService.printerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            nextDraft.printerBaseName = appState.printSharingService.printerName
        }

        if !appState.p2pService.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            nextDraft.p2pDisplayName = appState.p2pService.displayName
        }
        if !appState.p2pService.zoneName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            nextDraft.p2pZoneName = appState.p2pService.zoneName
        }

        if !appState.links.tashTalkDevice.isEmpty {
            nextDraft.routerTashTalkDevice = appState.links.tashTalkDevice
        } else if let firstSerial = appState.links.serialDevices.first {
            nextDraft.routerTashTalkDevice = firstSerial.path
        }

        isRerun = appState.hasCompletedSetupWizard
        if isRerun {
            Self.fillWithCurrentSettings(&nextDraft, from: appState)
        }

        draft = nextDraft
        browseScope = appState.links.browseScope
        if case .interfaces(let set) = browseScope, let first = set.sorted().first {
            selectedInterface = first
        } else {
            selectedInterface = appState.links.defaultInterface.isEmpty
                ? (appState.links.interfaces.first ?? "")
                : appState.links.defaultInterface
        }
        enableLToUDP = appState.links.enableLToUDP
        linuxMountBaseDirectory = appState.fskitService.linuxMountBaseDirectory
        detectedLANIP = PlatformBridge.primaryLocalIPv4Address()
    }

    /// Replaces the recommendations in `draft` by what is set up now.
    private static func fillWithCurrentSettings(_ draft: inout SetupWizardDraft, from appState: AppState) {
        let router = appState.routerService
        draft.enableRouter = router.isRunning || router.isStarting || router.autoStart
        if let port = router.ports.first(where: { $0.kind == .etherTalk }) ?? router.ports.first {
            draft.routerZoneName = port.zones
            draft.routerSeedModeIndex = switch port.seedMode {
            case .softSeed: 0
            case .seed: 1
            case .nonSeed: 2
            }
        }

        let sharing = appState.fileSharingService
        draft.enableFileSharing = sharing.isRunning || sharing.isStarting || sharing.autoStart
        draft.fileSharingAllowGuest = sharing.allowGuest
        draft.fileSharingReadOnly = sharing.readOnly
        draft.fileSharingEnableTCP = sharing.enableTCP

        let printing = appState.printSharingService
        draft.enablePrinting = printing.isRunning || printing.isStarting || printing.autoStart
        draft.enableLaserWriter = printing.enableLaserWriter
        draft.enableImageWriterII = printing.enableImageWriterII
        draft.enableImageWriterLQ = printing.enableImageWriterLQ
        draft.enableDeskWriter = printing.enableDeskWriter
        draft.enableStyleWriter = printing.enableStyleWriter
        draft.enableLPR = printing.enableLPR
        draft.lprPort = printing.lprPort

        let proxy = appState.retroProxyService
        draft.enableHTTPProxy = proxy.isHTTPRunning || proxy.isHTTPStarting || proxy.autoStartHTTP
        draft.enableTLSBridge = proxy.isTLSRunning || proxy.isTLSStarting || proxy.autoStartTLS
        draft.proxyPort = proxy.httpPort
        draft.proxyTransformModeIndex = proxy.transformModeIndex
        draft.proxyUpgradeHTTPS = proxy.upgradeHTTPToHTTPS
        draft.proxyTranscodeImages = proxy.transcodeModernImages

        draft.enableP2P = appState.p2pService.isEnabled
        draft.p2pVisibilityIndex = appState.p2pService.visibilityIndex

        let mcp = appState.mcpService
        draft.enableMCP = mcp.isEnabled
        draft.mcpReadOnly = mcp.readOnly
        draft.mcpEnableLocalHTTP = mcp.enableLocalHTTP
        draft.mcpHTTPPort = mcp.httpPort

        let time = appState.timeServerService
        draft.enableTimeServer = time.isRunning || time.isStarting || time.autoStart
        let macIP = appState.macIPGatewayService
        draft.enableMacIPGateway = macIP.isRunning || macIP.isStarting || macIP.autoStart
        let arap = appState.arapService
        draft.enableARAPServer = arap.isRunning || arap.isStarting || arap.autoStart
        let netBoot = appState.netBootService
        draft.enableNetBootServer = netBoot.isRunning || netBoot.isStarting || netBoot.autoStart
    }

    /// Seed deterministic values for automated visual QA screenshots without modifying host services.
    func seedForQA(platform: MountPlatformKind = .macOS) {
        currentStep = .welcome
        showHelpPopover = false
        proxyCopyFeedback = ""
        statusError = ""
        let home = platform == .macOS ? "/Users/eric" : "/home/eric"
        let res = SetupWizardDefaults.resolveDefaultSharedFolder(
            homeDirectory: home,
            platform: platform,
            environment: [:],
            directoryExists: { _ in true }
        )
        sharedFolderOriginNote = res.originNote
        draft = SetupWizardDefaults.makeRecommendedDraft(
            hostName: "PowerMac G4",
            homeDirectory: home,
            platform: platform,
            environment: [:],
            directoryExists: { _ in true }
        )
        browseScope = .automatic
        selectedInterface = platform == .macOS ? "en0" : "eth0"
        enableLToUDP = true
        linuxMountBaseDirectory = "\(home)/AfterTalk"
        detectedLANIP = "192.168.1.42"
        mcpCommandPathOverride = platform == .macOS
            ? "/Applications/AfterTalk.app/Contents/MacOS/aft"
            : "/usr/bin/aft"
    }

    var routerSeedMode: RouterSeedMode {
        switch draft.routerSeedModeIndex {
        case 1: return .seed
        case 2: return .nonSeed
        default: return .softSeed
        }
    }

    var routerSeedModeLabel: String {
        switch draft.routerSeedModeIndex {
        case 1: return "Seed"
        case 2: return "Join Existing"
        default: return "Auto"
        }
    }

    var p2pVisibilityDescription: String {
        switch p2pVisibility {
        case .unlisted:
            return "Hidden from the Directory. Friends can still connect using your Peer Code or an invite link."
        case .discoverable:
            return "Listed in the Directory. Anyone new must ask for your approval before connecting."
        case .publicOpen:
            return "Listed in the Directory as open. Guests can connect to public read-only shares right away."
        }
    }

    func showServiceInfo(title: String, detail: String) {
        infoPopupTitle = title
        infoPopupDetail = detail
        showServiceInfoPopup = true
    }

    var formattedProxyEndpoint: String {
        SetupWizardDefaults.proxyEndpoint(hostIP: detectedLANIP, port: draft.proxyPort)
    }

    var p2pVisibility: PeerVisibility {
        let all = PeerVisibility.allCases
        let idx = Int(draft.p2pVisibilityIndex)
        return (idx >= 0 && idx < all.count) ? all[idx] : .discoverable
    }

    var proxyTransformMode: RetroTransformMode {
        let all = RetroTransformMode.allCases
        let idx = Int(draft.proxyTransformModeIndex)
        return (idx >= 0 && idx < all.count) ? all[idx] : .passthrough
    }

    func mcpCommandPath(appState: AppState) -> String {
        if let override = mcpCommandPathOverride, !override.isEmpty {
            return override
        }
        return appState.fskitService.resolvedMCPCommandPath(platform: appState.mountUIPlatform)
    }

    func copyProxyEndpoint() {
        PlatformBridge.copyToClipboard(formattedProxyEndpoint)
        proxyCopyFeedback = "Copied \(formattedProxyEndpoint) to clipboard."
    }

    /// Open the shared Agent Setup Instructions window using the wizard's resolved `aft` path
    /// and draft local HTTP settings.
    func openAgentInstructions(appState: AppState) {
        appState.openMCPAgentInstructions(source: .setupWizard, commandPath: mcpCommandPath(appState: appState))
    }

    /// Apply all choices to AppState + background services, persist settings, and start enabled services.
    func applyAndFinish(appState: AppState) {
        statusError = ""

        // 1. System & Network preferences
        appState.links.browseScope = browseScope
        switch browseScope {
        case .automatic:
            // Keep selectedInterfaceName as the active default interface for single-port services
            if selectedInterface.isEmpty, let first = appState.links.interfaces.first {
                selectedInterface = first
            }
        case .interfaces(let set):
            if let first = set.sorted().first {
                selectedInterface = first
                appState.links.defaultInterface = first
            }
        }
        appState.links.enableLToUDP = enableLToUDP
        appState.links.save()
        if appState.mountUIPlatform == .linux && !linuxMountBaseDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            appState.fskitService.setLinuxMountBaseDirectory(linuxMountBaseDirectory)
        }

        // 1b. AppleTalk Router (Real Vintage Mac Hardware)
        let router = appState.routerService
        if draft.enableRouter && isRerun && !router.ports.isEmpty {
            // The assistant only asks for on or off, so the ports and AURP tunnels set up later stay.
            router.start()
        } else if draft.enableRouter {
            let etherIface: String = {
                let candidate = selectedInterface
                let lower = candidate.lowercased()
                if !candidate.isEmpty
                    && !lower.hasPrefix("ltoudp://")
                    && !lower.hasPrefix("aurp://")
                    && !lower.hasPrefix("tashtalk://") {
                    return candidate
                }
                return appState.links.interfaces.first { iface in
                    let l = iface.lowercased()
                    return !l.isEmpty && !l.hasPrefix("ltoudp://") && !l.hasPrefix("aurp://") && !l.hasPrefix("tashtalk://")
                } ?? "en0"
            }()
            let zone = draft.routerZoneName.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveZone = zone.isEmpty ? "AfterTalk" : zone
            let rangeStart = draft.routerRangeStart.trimmingCharacters(in: .whitespacesAndNewlines)
            let rangeEnd = draft.routerRangeEnd.trimmingCharacters(in: .whitespacesAndNewlines)

            var ports: [RouterPortDraft] = [
                RouterPortDraft(
                    kind: .etherTalk,
                    interface: etherIface,
                    seedMode: routerSeedMode,
                    rangeStart: rangeStart.isEmpty ? "100" : rangeStart,
                    rangeEnd: rangeEnd.isEmpty ? "105" : rangeEnd,
                    zones: effectiveZone
                )
            ]
            if draft.routerBridgeLToUDP && router.platformLabels.supportsLToUDP {
                ports.append(
                    RouterPortDraft(
                        kind: .ltoUDP,
                        interface: "\(LToUDPConstants.defaultMulticastGroup):\(LToUDPConstants.defaultPort)",
                        seedMode: routerSeedMode,
                        rangeStart: "200",
                        rangeEnd: "200",
                        zones: effectiveZone
                    )
                )
            }
            let serialPath = draft.routerTashTalkDevice.trimmingCharacters(in: .whitespacesAndNewlines)
            if draft.routerBridgeTashTalk && !serialPath.isEmpty
                && router.platformLabels.routerPortKinds.contains(.tashTalk) {
                ports.append(
                    RouterPortDraft(
                        kind: .tashTalk,
                        interface: serialPath,
                        seedMode: routerSeedMode,
                        rangeStart: "300",
                        rangeEnd: "300",
                        zones: effectiveZone
                    )
                )
            }
            router.ports = ports
            router.selectedPortIndex = 0
            router.persistPorts()
            if router.isRunning || router.isStarting {
                router.stop(persistStop: false)
            }
            router.start()
        } else if router.isRunning || router.isStarting {
            router.stop(persistStop: true)
        } else {
            router.autoStart = false
        }

        // 2. File Sharing (AppleShare)
        let sharing = appState.fileSharingService
        let earlierVolumes = sharing.volumes
        let cleanServerName = draft.fileSharingServerName.trimmingCharacters(in: .whitespacesAndNewlines)
        sharing.serverName = cleanServerName.isEmpty ? "AfterTalk" : cleanServerName
        if !selectedInterface.isEmpty && (!isRerun || sharing.selectedInterface.isEmpty) {
            sharing.selectedInterface = selectedInterface
        }
        sharing.allowGuest = draft.fileSharingAllowGuest
        sharing.readOnly = draft.fileSharingReadOnly
        sharing.enableTCP = draft.fileSharingEnableTCP
        if !isRerun {
            sharing.enableBonjour = true
            sharing.enableSLP = true
        }

        let trimmedSharePath = draft.sharedFolderPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let isNewShare = !sharing.volumes.contains { $0.path == trimmedSharePath }
        // With file sharing off, going through the assistant again adds no folder to share.
        if !trimmedSharePath.isEmpty && isNewShare && (!isRerun || draft.enableFileSharing) {
            if draft.enableFileSharing {
                try? FileManager.default.createDirectory(
                    at: URL(fileURLWithPath: trimmedSharePath, isDirectory: true),
                    withIntermediateDirectories: true
                )
            }
            let volName = draft.sharedVolumeName.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedVolName = volName.isEmpty
                ? (URL(fileURLWithPath: trimmedSharePath).lastPathComponent.isEmpty ? "Public" : URL(fileURLWithPath: trimmedSharePath).lastPathComponent)
                : volName
            sharing.volumes.insert(SharedVolumeConfig(name: resolvedVolName, path: trimmedSharePath), at: 0)
            sharing.selectedVolumeIndex = 0
        }
        sharing.autoStart = draft.enableFileSharing
        sharing.persistConfig()
        if draft.enableFileSharing {
            let iface = sharing.selectedInterface.isEmpty ? appState.links.defaultInterface : sharing.selectedInterface
            let useXPC = appState.shouldUseHelper(forInterface: iface)
            if sharing.isRunning || sharing.isStarting {
                if sharing.volumes != earlierVolumes {
                    sharing.restart(availableInterfaces: appState.links.interfaces, useXPC: useXPC)
                }
            } else {
                sharing.start(availableInterfaces: appState.links.interfaces, useXPC: useXPC)
            }
        } else if sharing.isRunning || sharing.isStarting {
            sharing.stop(persistStop: true)
        }

        // 3. Virtual Classic AppleTalk Printers
        let printing = appState.printSharingService
        let earlierPrintDirectory = printing.outputDirectory
        let cleanPrinterName = draft.printerBaseName.trimmingCharacters(in: .whitespacesAndNewlines)
        printing.printerName = cleanPrinterName.isEmpty ? "AfterTalk" : cleanPrinterName
        if !selectedInterface.isEmpty && (!isRerun || printing.selectedInterface.isEmpty) {
            printing.selectedInterface = selectedInterface
        }
        printing.enableLaserWriter = draft.enableLaserWriter
        printing.enableImageWriterII = draft.enableImageWriterII
        printing.enableImageWriterLQ = draft.enableImageWriterLQ
        printing.enableDeskWriter = draft.enableDeskWriter
        printing.enableStyleWriter = draft.enableStyleWriter
        printing.enableLPR = draft.enableLPR
        if !draft.lprPort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            printing.lprPort = draft.lprPort
        }
        let trimmedPrintDir = draft.printOutputDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPrintDir.isEmpty {
            printing.outputDirectory = trimmedPrintDir
            if draft.enablePrinting {
                try? FileManager.default.createDirectory(
                    at: URL(fileURLWithPath: trimmedPrintDir, isDirectory: true),
                    withIntermediateDirectories: true
                )
            }
        }
        printing.autoStart = draft.enablePrinting
        printing.persistConfig()
        if draft.enablePrinting {
            let printIfaces = appState.printSharingInterfaces
            let iface = (!printing.selectedInterface.isEmpty && printIfaces.contains(printing.selectedInterface))
                ? printing.selectedInterface
                : (appState.links.defaultInterface.isEmpty ? (printIfaces.first ?? "") : appState.links.defaultInterface)
            if printing.outputDirectory != earlierPrintDirectory && (printing.isRunning || printing.isStarting) {
                printing.stop(persistStop: false)
            }
            printing.start(
                availableInterfaces: printIfaces,
                useXPC: appState.shouldUseHelper(forInterface: iface)
            )
        } else if printing.isRunning || printing.isStarting {
            printing.stop(persistStop: true)
        }

        // 4. Retro Web Proxy & TLS Bridge
        let proxy = appState.retroProxyService
        proxy.httpPort = draft.proxyPort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "1984" : draft.proxyPort
        proxy.transformModeIndex = draft.proxyTransformModeIndex
        proxy.upgradeHTTPToHTTPS = draft.proxyUpgradeHTTPS
        proxy.transcodeModernImages = draft.proxyTranscodeImages
        proxy.autoStartHTTP = draft.enableHTTPProxy
        proxy.autoStartTLS = draft.enableTLSBridge
        proxy.persistConfig()
        if draft.enableHTTPProxy {
            proxy.startHTTPProxy()
        } else if proxy.isHTTPRunning || proxy.isHTTPStarting {
            proxy.stopHTTPProxy(persistStop: true)
        }
        if draft.enableTLSBridge {
            proxy.startTLSBridge()
        } else if proxy.isTLSRunning || proxy.isTLSStarting {
            proxy.stopTLSBridge(persistStop: true)
        }

        // 5. AfterTalk P2P
        let p2p = appState.p2pService
        let cleanP2PName = draft.p2pDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        p2p.displayName = cleanP2PName.isEmpty ? "AfterTalk" : cleanP2PName
        let cleanZone = draft.p2pZoneName.trimmingCharacters(in: .whitespacesAndNewlines)
        p2p.zoneName = cleanZone.isEmpty ? "AfterTalk" : cleanZone
        p2p.visibilityIndex = draft.p2pVisibilityIndex
        p2p.isEnabled = draft.enableP2P
        p2p.persistPreferences()
        if draft.enableP2P {
            p2p.start()
        } else {
            p2p.stop(persistStop: true)
        }

        // 6. MCP Server (AI Agents)
        let mcp = appState.mcpService
        mcp.readOnly = draft.mcpReadOnly
        mcp.enableLocalHTTP = draft.mcpEnableLocalHTTP
        if !draft.mcpHTTPPort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            mcp.httpPort = draft.mcpHTTPPort
        }
        mcp.isEnabled = draft.enableMCP
        mcp.persistConfig()
        if draft.enableMCP {
            // A restart would cut off the assistants that are connected.
            if !isRerun || !mcp.isListening {
                mcp.start(appState: appState, persistStart: true)
            }
        } else {
            mcp.stop(persistStop: true)
        }

        // 7. Additional Services (Extras)
        let timeSrv = appState.timeServerService
        timeSrv.autoStart = draft.enableTimeServer
        timeSrv.persistConfig()
        if draft.enableTimeServer {
            let ifaces = appState.printSharingInterfaces
            let iface = (!timeSrv.selectedInterface.isEmpty && ifaces.contains(timeSrv.selectedInterface))
                ? timeSrv.selectedInterface
                : (appState.links.defaultInterface.isEmpty ? (ifaces.first ?? "") : appState.links.defaultInterface)
            timeSrv.start(
                availableInterfaces: ifaces,
                useXPC: appState.shouldUseHelper(forInterface: iface)
            )
        } else if timeSrv.isRunning || timeSrv.isStarting {
            timeSrv.stop(persistStop: true)
        }

        let macip = appState.macIPGatewayService
        macip.autoStart = draft.enableMacIPGateway
        macip.persistConfig()
        if draft.enableMacIPGateway {
            let ifaces = appState.printSharingInterfaces
            let iface = (!macip.selectedInterface.isEmpty && ifaces.contains(macip.selectedInterface))
                ? macip.selectedInterface
                : (appState.links.defaultInterface.isEmpty ? (ifaces.first ?? "") : appState.links.defaultInterface)
            macip.start(
                availableInterfaces: ifaces,
                useXPC: appState.shouldUseHelper(forInterface: iface)
            )
        } else if macip.isRunning || macip.isStarting {
            macip.stop(persistStop: true)
        }

        let arap = appState.arapService
        arap.autoStart = draft.enableARAPServer
        arap.persistConfig()
        if draft.enableARAPServer {
            arap.start(attachedRouter: appState.routerService.activeRouter)
        } else if arap.isRunning || arap.isStarting {
            arap.stop(persistStop: true)
        }

        let netBoot = appState.netBootService
        netBoot.autoStart = draft.enableNetBootServer
        netBoot.persistConfig()
        if draft.enableNetBootServer {
            netBoot.start()
        } else if netBoot.isRunning || netBoot.isStarting {
            netBoot.stop(persistStop: true)
        }

        // Pin every service enabled in the Setup Assistant onto the floating toolbar
        // so anything enabled during first-run setup stays visible even if later toggled off.
        appState.pinToolbarServices(ToolbarServiceButton.servicesEnabled(in: draft))

        // Mark completed, close wizard, and bring up main AfterTalk windows
        appState.completeSetupWizard()
    }

    func skip(appState: AppState) {
        if currentStep == .remoteHost { appState.remoteHost.cancelHostCheck() }
        appState.completeSetupWizard()
    }

    /// Pairs with the remote host entered on `.remoteHost` (key or Advanced LAN URL),
    /// skips local service startup, and opens AfterTalk directly on the remote host.
    func connectRemoteHostAndFinish(appState: AppState) {
        let connected: Bool
        if appState.remoteHost.showAdvancedLAN && !appState.remoteHost.lanURLDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            connected = appState.remoteHost.connectViaDirectLAN(
                urlString: appState.remoteHost.lanURLDraft,
                adminKey: appState.remoteHost.keyDraft,
                onConnected: { [weak appState] in
                    appState?.completeSetupWizard(startsLocalServices: false)
                }
            )
            return
        } else if !appState.remoteHost.keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            connected = appState.remoteHost.connectWithAdminKey(appState.remoteHost.keyDraft)
        } else {
            appState.remoteHost.errorMessage = "Paste an admin key or link to connect."
            connected = false
        }
        if connected {
            appState.completeSetupWizard(startsLocalServices: false)
        }
    }
}
